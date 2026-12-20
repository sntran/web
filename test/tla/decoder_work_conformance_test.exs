defmodule Web.TLA.DecoderWorkConformanceTest do
  # Compares the work of the content decoder of a request,
  # `Web.Dispatcher.HTTP.Exchange`, with the specification
  # `tla/DecoderWork.tla`.
  #
  # The test process is the process of the request: it calls the functions
  # of the exchange, as `Web.Dispatcher.HTTP` does, and it handles the
  # messages of its mailbox in their sequence. The body has the codings
  # `br, br`: the first decoder gives many bytes that the second decoder
  # drops, after the end of its stream. Thus a chunk of a few bytes needs
  # many pulls, and gives no output. A server of the test sends each chunk
  # when the test asks.
  #
  # The test makes a random list of steps. It does each step on the
  # exchange and on the specification, and it compares the messages of the
  # mailbox, the flag of the exchange, the mode of the socket, and the
  # pulls that the decoder needs.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Dispatcher.HTTP.Conn
  alias Web.Dispatcher.HTTP.Exchange
  alias Web.Internal.ContentDecoder
  alias Web.Test.SpecModel
  alias Web.TestBrotliWriter, as: B

  @decode {Exchange, :decode}

  # One pull gives 4 pieces of 64 KiB to the second decoder.
  @pull_bytes 262_144
  @max_work 6
  @constants [{"Chunks = 2", "Chunks = 4"}, {"MaxWork = 4", "MaxWork = #{@max_work}"}]

  defp command do
    one_of([
      tuple({constant("ServerSend"), integer(1..@max_work)}),
      constant("Handle"),
      constant("Handle"),
      constant("Handle"),
      constant("Read"),
      constant("Abort")
    ])
  end

  property "the exchange gives the work of its decoder to its mailbox as the specification permits" do
    check all(commands <- list_of(command(), max_length: 40), max_runs: 100) do
      server = start_server()
      start_exchange(server)

      try do
        Enum.reduce(commands, SpecModel.start("DecoderWork", @constants), fn command, model ->
          model = run(command, model, server)
          assert_same_state(model)
          model
        end)
      after
        Exchange.close()
        send(server.pid, :stop)
        flush()
      end
    end
  end

  # The run can end with messages in the mailbox.
  defp flush do
    receive do
      _message -> flush()
    after
      0 -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # The body
  # ---------------------------------------------------------------------------

  # The first bytes of the body: the window, and a meta-block with no
  # compression that holds the stream of the second decoder. That stream is
  # empty and ends. Thus the second decoder drops each byte after it.
  defp preamble do
    inner = B.bytes([B.window(16), B.last_empty()])
    B.bytes([B.window(16), B.header(false, byte_size(inner), true), :align, {:bytes, inner}])
  end

  # A chunk whose decode needs `work` pulls: a meta-block of zeros, and a
  # meta-block of one byte with no compression. The second meta-block ends
  # at a byte boundary, thus the chunk ends at a byte boundary.
  defp chunk(work) do
    size = (work - 1) * @pull_bytes + div(@pull_bytes, 2)
    {literal, _literals} = B.simple([0], 256)
    {command, commands} = B.simple([399], 704)
    {distance, distances} = B.simple([16], 64)

    B.bytes([
      B.header(false, size),
      B.one_of_each(literal, command, distance),
      [B.symbol(commands, 399), {size - 1 - 2118, 24}, B.symbol(distances, 16), {0, 1}],
      B.header(false, 1, true),
      :align,
      {:bytes, <<0>>}
    ])
  end

  # The pulls that the decoder needs: each pull with the result `:yield`
  # is one unit of work, and the last pull is one unit. The decoder has no
  # side effect: the test pulls a copy.
  defp pulls(decoder, count \\ 0) do
    case ContentDecoder.pull(decoder) do
      {:yield, decoder} -> pulls(decoder, count + 1)
      {:more, _decoder} -> count
    end
  end

  # A copy of the decoder after its work.
  defp idle(decoder) do
    case ContentDecoder.pull(decoder) do
      {:yield, decoder} -> idle(decoder)
      {:more, decoder} -> decoder
    end
  end

  # ---------------------------------------------------------------------------
  # The server, and the start of the exchange
  # ---------------------------------------------------------------------------

  defp start_server do
    test = self()

    pid =
      spawn_link(fn ->
        {:ok, listener} =
          :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

        {:ok, port} = :inet.port(listener)
        send(test, {:port, port})
        {:ok, socket} = :gen_tcp.accept(listener)
        {:ok, _request} = :gen_tcp.recv(socket, 0)
        serve(socket, test)
      end)

    receive do
      {:port, port} -> %{pid: pid, port: port}
    end
  end

  defp serve(socket, test) do
    receive do
      {:send, data} ->
        :ok = :gen_tcp.send(socket, data)
        send(test, :sent)
        serve(socket, test)

      :stop ->
        :gen_tcp.close(socket)
    end
  end

  # One chunk of the chunked coding of HTTP/1.1.
  defp server_send(server, data) do
    send(server.pid, {:send, [Integer.to_string(byte_size(data), 16), "\r\n", data, "\r\n"]})
    assert_receive :sent, 2_000
  end

  # The request starts, and the exchange handles the head of the response
  # and the preamble of the body. Then the exchange asks for the first
  # chunk: the initial state of the specification.
  defp start_exchange(server) do
    request = Web.Request.new("http://localhost:#{server.port}/")
    :ok = Exchange.start(request)
    handle_until(fn -> exchange().phase == :open end)

    head =
      "HTTP/1.1 200 OK\r\ncontent-encoding: br, br\r\ntransfer-encoding: chunked\r\n\r\n"

    send(server.pid, {:send, head})
    assert_receive :sent, 2_000
    receive_socket_message() |> Exchange.handle()
    assert {:ok, {:head, :body, 200, _headers, nil, :http1}} = Exchange.next()

    server_send(server, preamble())
    :handled = Exchange.handle(receive_socket_message())
    assert Exchange.next() == :none
  end

  # The grant of the pool, or the connection.
  defp handle_until(done?) do
    unless done?.() do
      receive do
        message -> :handled = Exchange.handle(message)
      end

      handle_until(done?)
    end
  end

  defp receive_socket_message do
    receive do
      {:tcp, _socket, _data} = message -> message
    after
      2_000 -> flunk("the socket gave no message")
    end
  end

  # ---------------------------------------------------------------------------
  # One step, on the exchange and on the specification
  # ---------------------------------------------------------------------------

  # The server sends a chunk. A test step sends one chunk at a time: the
  # socket gives one message for each chunk, as in the specification.
  defp run({"ServerSend", work}, model, server) do
    if SpecModel.enabled?(model, "ServerSend", [work]) and SpecModel.get(model, "kernel") == [] do
      data = chunk(work)
      # The chunk needs `work` pulls on a decoder with no work.
      assert pulls(ContentDecoder.push(idle(exchange().decoder), data)) == work - 1
      server_send(server, data)
      model |> SpecModel.step!("ServerSend", [work]) |> deliver()
    else
      model
    end
  end

  # The process handles the first message of its mailbox.
  defp run("Handle", model, _server) do
    if SpecModel.enabled?(model, "Handle") do
      receive do
        {:tcp, _socket, _data} = message ->
          :handled = Exchange.handle(message)
          assert Exchange.next() == :none

        @decode ->
          :handled = Exchange.handle(@decode)

        # A reader takes the bytes that it has: the decoder pulls.
        :read ->
          Exchange.credit(0)

        :abort ->
          Exchange.close()
      end

      model |> SpecModel.step!("Handle") |> deliver()
    else
      model
    end
  end

  defp run("Read", model, _server) do
    if SpecModel.enabled?(model, "Read") do
      send(self(), :read)
      SpecModel.step!(model, "Read")
    else
      model
    end
  end

  defp run("Abort", model, _server) do
    if SpecModel.enabled?(model, "Abort") do
      send(self(), :abort)
      SpecModel.step!(model, "Abort")
    else
      model
    end
  end

  # When the socket is active and has a chunk, it gives the message. The
  # message goes back to the end of the mailbox, as in the specification.
  defp deliver(model) do
    if SpecModel.enabled?(model, "Deliver") do
      assert_receive {:tcp, _socket, _data} = message, 2_000
      send(self(), message)
      SpecModel.step!(model, "Deliver")
    else
      model
    end
  end

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  defp assert_same_state(model) do
    {:messages, messages} = Process.info(self(), :messages)
    assert Enum.map(messages, &kind/1) == Enum.map(SpecModel.get(model, "mailbox"), &hd/1)

    unless SpecModel.get(model, "stopped") do
      state = exchange()
      decoding = Process.get({Exchange, :decoding})
      assert decoding == SpecModel.get(model, "decoding")

      # The specification counts the units of work. The decoder after a
      # yield needs one pull less than the units that it has.
      assert pulls(state.decoder) == max(SpecModel.get(model, "work") - 1, 0)

      socket = Conn.get_socket(state.conn)
      {:ok, [active: active]} = :inet.getopts(socket, [:active])
      assert active == :once == SpecModel.get(model, "active")
    end
  end

  defp kind({:tcp, _socket, _data}), do: "data"
  defp kind(@decode), do: "decode"
  defp kind(:read), do: "read"
  defp kind(:abort), do: "abort"

  defp exchange, do: Process.get({Exchange, :state})
end
