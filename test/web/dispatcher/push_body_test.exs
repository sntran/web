defmodule Web.Dispatcher.PushBodyTest do
  # The read of a held body with no stream process: see
  # `Web.Dispatcher.RequestProcess.push_body/1`. A `Web.EventSource` reads
  # its body so.
  use ExUnit.Case, async: true

  alias Web.Dispatcher.RequestProcess
  alias Web.Internal.LazyStream
  alias Web.Test.EventStreamServer, as: Server

  setup do
    %{url: "http://127.0.0.1:#{Server.start(self())}/body"}
  end

  # Fetches the URL, and gives the connection and the held body of the
  # response.
  defp held_body(url, init \\ []) do
    promise = Web.fetch(url, init)
    assert_receive {:event_stream_request, conn, _request}
    :ok = Server.respond(conn, 200, [])
    :ok = Server.chunk(conn, "first")
    {:fulfilled, response} = Web.Promise.wait(promise)
    %Web.ReadableStream{lazy: %LazyStream{source: {:held, holder}} = lazy} = response.body
    assert LazyStream.take(lazy) == :held
    {conn, lazy, holder}
  end

  test "the reader gets the bytes, each piece, and the end", %{url: url} do
    {conn, lazy, _holder} = held_body(url)
    tag = RequestProcess.push_body(lazy)
    assert_receive {^tag, {:data, "first"}}

    :ok = Server.chunk(conn, "second")
    assert_receive {^tag, {:data, "second"}}
    assert RequestProcess.credit_body(lazy, 11) == :ok

    :ok = Server.finish(conn)
    assert_receive {^tag, :done}
  end

  test "the bytes of a body larger than 64 KiB come when the reader gives them back",
       %{url: url} do
    {conn, lazy, _holder} = held_body(url)
    tag = RequestProcess.push_body(lazy)
    piece = String.duplicate("x", 16_384)
    for _index <- 1..12, do: :ok = Server.chunk(conn, piece)
    :ok = Server.finish(conn)
    assert read_all(tag, lazy, 0) == 5 + 12 * 16_384
  end

  defp read_all(tag, lazy, size) do
    receive do
      {^tag, {:data, bytes}} ->
        :ok = RequestProcess.credit_body(lazy, byte_size(bytes))
        read_all(tag, lazy, size + byte_size(bytes))

      {^tag, :done} ->
        size
    end
  end

  test "a network error in the body gives the error", %{url: url} do
    {conn, lazy, _holder} = held_body(url)
    tag = RequestProcess.push_body(lazy)
    assert_receive {^tag, {:data, "first"}}
    :ok = Server.drop(conn)
    assert_receive {^tag, {:error, %Web.TypeError{}}}
  end

  test "an abort of the signal of the request gives the abort reason", %{url: url} do
    controller = Web.AbortController.new()
    {_conn, lazy, _holder} = held_body(url, signal: controller.signal)
    tag = RequestProcess.push_body(lazy)
    assert_receive {^tag, {:data, "first"}}
    Web.AbortController.abort(controller, :stop)
    assert_receive {^tag, {:error, :stop}}
  end

  # The body ended before the reader: the process gives the end at once,
  # and does not wait for a piece.
  test "a reader after an abort gets the abort reason", %{url: url} do
    controller = Web.AbortController.new()
    promise = Web.fetch(url, signal: controller.signal)
    assert_receive {:event_stream_request, conn, _request}
    :ok = Server.respond(conn, 200, [])
    {:fulfilled, response} = Web.Promise.wait(promise)
    %Web.ReadableStream{lazy: lazy} = response.body
    assert LazyStream.take(lazy) == :held

    Web.AbortController.abort(controller, :stop)
    tag = RequestProcess.push_body(lazy)
    assert_receive {^tag, {:error, :stop}}

    # The process did not fail: it keeps the outcome of its promise.
    assert {:fulfilled, ^response} = Web.Promise.wait(promise)
  end

  test "the connection closes when the reader stops", %{url: url} do
    test = self()
    {conn, lazy, _holder} = held_body(url)

    reader =
      spawn(fn ->
        send(test, {:tag, RequestProcess.push_body(lazy)})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:tag, _tag}
    send(reader, :stop)
    assert_receive {:event_stream_closed, ^conn}
  end

  test "the reader gets the stop of the process of the request", %{url: url} do
    {_conn, lazy, holder} = held_body(url)
    tag = RequestProcess.push_body(lazy)
    assert_receive {^tag, {:data, "first"}}
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^tag, :process, ^holder, :killed}
  end
end
