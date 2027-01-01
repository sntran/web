defmodule Web.ServerPlugIdleTest do
  # The stream of a response can wait for its next chunk for a long time, such
  # as a stream of server-sent events. Its processes then hibernate.
  use ExUnit.Case, async: true
  use Web

  import Web.Test.Poll, only: [eventually: 2]

  alias Web.Test.BanditServer

  # The process of the connection tells the test its pid, and then if the
  # message of Plug is in its mailbox.
  defmodule Connection do
    @moduledoc false
    def init({test, handler}), do: {test, Web.init(handler)}

    def call(conn, {test, options}) do
      send(test, {:process, self(), garbage()})
      conn = Web.call(conn, options)
      send(test, {:mailbox, Process.info(self(), :messages)})
      conn
    end

    # The memory of a process that did some work.
    def garbage, do: 1..5_000 |> Enum.map(&{&1, &1}) |> length()
  end

  # The test gives each chunk of the response.
  defp handler(test) do
    fn _request, _event ->
      send(test, {:process, self(), Connection.garbage()})

      pull = fn controller ->
        send(test, {:pull, self()})

        receive do
          nil -> ReadableStreamDefaultController.close(controller)
          text -> ReadableStreamDefaultController.enqueue(controller, text)
        end
      end

      body = ReadableStream.new(%{pull: pull}, high_water_mark: 0)
      send(test, {:process, body.controller_pid})
      Response.new(body)
    end
  end

  # A process that hibernates has one heap with no free memory.
  defp hibernates?(process) do
    {_item, sizes} = Process.info(process, :garbage_collection_info)
    used = sizes[:heap_size] + sizes[:stack_size]
    sizes[:old_heap_block_size] == 0 and sizes[:heap_block_size] - used < 8
  end

  defp give(text) do
    assert_receive {:pull, source}, 5_000
    send(source, text)
  end

  defp request(handler) do
    options = [plug: {Connection, {self(), handler}}, port: 0, startup_log: false]
    {:ok, server} = start_supervised({BanditServer, options})
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    Web.fetch("http://localhost:#{port}/")
  end

  test "a connection that waits for its response hibernates" do
    test = self()

    response =
      request(fn _request, _event ->
        send(test, {:handler, self()})
        receive(do: (:continue -> Response.new("late")))
      end)

    assert_receive {:process, connection, 5_000}
    assert_receive {:handler, handler}, 5_000
    eventually(fn -> hibernates?(connection) end, message: fn -> inspect(connection) end)
    send(handler, :continue)
    assert await(Response.text(await(response))) == "late"

    # The message of Plug came after that time.
    assert_receive {:mailbox, {:messages, messages}}, 5_000
    assert {:plug_conn, :sent} in messages
  end

  test "the processes of an idle stream hibernate, and continue with the next chunk" do
    response = request(handler(self()))
    give("one")
    reader = ReadableStream.get_reader(await(response).body)
    assert %{value: one} = await(ReadableStreamDefaultReader.read(reader))
    assert to_string(one) == "one"

    assert_receive {:process, connection, 5_000}
    assert_receive {:process, handler, 5_000}
    assert_receive {:process, stream}

    for process <- [connection, handler, stream],
        do: eventually(fn -> hibernates?(process) end, message: fn -> inspect(process) end)

    give("two")
    assert %{value: two} = await(ReadableStreamDefaultReader.read(reader))
    assert to_string(two) == "two"
    give(nil)
    assert %{done: true} = await(ReadableStreamDefaultReader.read(reader))

    # Plug gets its message back.
    assert_receive {:mailbox, {:messages, messages}}, 5_000
    assert {:plug_conn, :sent} in messages
  end
end
