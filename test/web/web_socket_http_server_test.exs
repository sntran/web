defmodule Web.WebSocketHTTPServerTest do
  # A WebSocket that a handler accepts, with a true HTTP server: each test runs
  # with Bandit and with Cowboy. The client is the WebSocket client of the
  # library, or a TCP socket. See `web_socket_server_test.exs` for the steps of
  # the server side, and `web_socket_cowboy_test.exs` for the callbacks of
  # Cowboy.
  #
  # The tests change settings of the application, thus they do not run at the
  # same time as other tests.
  use ExUnit.Case,
    async: false,
    parameterize: [%{server: Web.Test.BanditServer}, %{server: Web.Test.CowboyServer}]

  use Web

  import ExUnit.CaptureLog
  import Web.Test.SocketHandlers

  alias Web.Internal.WebSocket.Frame
  alias Web.ReadableStreamDefaultReader, as: Reader
  alias Web.Test.BanditServer
  alias Web.Test.Poll
  alias Web.Test.Processes
  alias Web.TestSupport.CrashReport

  defp set_env(key, value) do
    Application.put_env(:web, key, value)
    on_exit(fn -> Application.delete_env(:web, key) end)
  end

  # Starts the server of the test, and returns its port.
  defp serve(server, handler, options \\ []) do
    {_id, port} = server.serve({Web, handler}, options)
    port
  end

  # The client of the library. Its events come as `{:client, type, event}`.
  defp client(port, protocols \\ []) do
    test = self()
    client = WebSocket.new("ws://localhost:#{port}/chat", protocols)

    for type <- ["open", "message", "close"],
        do: WebSocket.add_event_listener(client, type, &send(test, {:client, type, &1}))

    client
  end

  # A TCP socket after the opening handshake.
  defp open(port, fields \\ []) do
    socket = tcp(port)
    :ok = :gen_tcp.send(socket, handshake(port, fields))
    assert {"HTTP/1.1 101 " <> _head, rest} = response(socket)
    {socket, rest}
  end

  defp bytes(size), do: :binary.copy("a", size)

  # The response to one request, which is refused.
  defp refused(port, fields) do
    socket = tcp(port)
    :ok = :gen_tcp.send(socket, handshake(port, fields))
    {response(socket), socket}
  end

  describe "the messages" do
    test "go from the client to the handler, and back", %{server: server} do
      port = serve(server, accept(["chat.v2"]))
      client = client(port, ["chat.v1", "chat.v2"])

      assert_receive {:client, "open", _event}
      assert_receive {:event, "open", _event}
      assert_receive {:handler, h, socket, _request}
      monitors = Enum.map([h, socket.address], &Process.monitor/1)
      assert WebSocket.protocol(client) == "chat.v2"
      assert WebSocket.extensions(client) == ""

      WebSocket.send(client, "é")
      assert_receive {:event, "message", %{data: "é"}}
      WebSocket.send(socket, "answer")
      assert_receive {:client, "message", %{data: "answer"}}

      WebSocket.close(socket, 3000, "end")
      assert_receive {:client, "close", %{code: 3000, reason: "end", was_clean: true}}
      assert_receive {:event, "close", %{code: 3000, was_clean: true}}
      for monitor <- monitors, do: assert_receive({:DOWN, ^monitor, :process, _pid, _reason})
    end

    # The client does not read, and the handler does not read: each side stops
    # the other one, and then all the messages come.
    test "keep their sequence with backpressure in the two directions", %{server: server} do
      port = serve(server, accept_stream())
      client = WebSocketStream.new("ws://localhost:#{port}/")
      assert_receive {:handler, h, stream, _request}
      %{readable: readable, writable: writable} = await(client.opened)

      messages = for number <- 1..60, do: <<number, bytes(20_000)::binary>>
      test = self()

      # The stream of the server belongs to the process of the handler.
      for {side, source} <- [client: writable, server: await(stream.opened).writable] do
        spawn_link(fn ->
          writer = WritableStream.get_writer(source)

          for message <- messages,
              do: await(Web.WritableStreamDefaultWriter.write(writer, Uint8Array.from(message)))

          send(test, {:written, side})
        end)
      end

      for source <- [readable, await(stream.opened).readable] do
        reader = ReadableStream.get_reader(source)

        for message <- messages do
          assert %{value: value} = await(Reader.read(reader))
          assert Uint8Array.to_binary(value) == message
        end
      end

      for side <- [:client, :server], do: assert_receive({:written, ^side})
      assert Process.alive?(h)
      WebSocketStream.close(client)
      # `closed` settles with no error: the close is clean.
      assert %{close_code: _code} = await(stream.closed)
    end
  end

  describe "the end" do
    test "comes from the client, with its code when the server tells it", %{server: server} do
      port = serve(server, accept())
      client = client(port)
      # The event of the server can come first.
      assert_receive {:client, "open", _event}
      WebSocket.close(client, 3000, "end")
      assert_receive {:event, "close", event}

      {code, reason} = if server == BanditServer, do: {1005, ""}, else: {3000, "end"}
      assert {event.code, event.reason, event.was_clean} == {code, reason, true}
      assert_receive {:client, "close", %{was_clean: true}}
    end

    test "leaves the signal of the request, but the loss of the client aborts it", %{
      server: server
    } do
      test = self()

      handler = fn request, _event ->
        AbortSignal.add_event_listener(request.signal, "abort", fn _event ->
          send(test, :aborted)
        end)

        request |> WebSocket.new() |> listen(test)
      end

      port = serve(server, handler)
      tracked = Processes.track()

      # A process of the server waits for the next request of the first client.
      client = client(port)
      assert_receive {:client, "open", _event}
      WebSocket.close(client, 3000)
      assert_receive {:event, "close", %{was_clean: true}}
      assert_receive {:client, "close", _event}
      Processes.assert_stopped(tracked)
      refute_received :aborted

      {socket, ""} = open(port)
      :ok = :gen_tcp.close(socket)
      assert_receive {:event, "close", %{code: 1006, was_clean: false}}
      assert_receive :aborted
      Processes.assert_stopped(tracked)
    end

    # A process with a link to the process of the handler, such as a Task.
    @tag :capture_log
    test "has the code 1011 after a fault in a process of the handler", %{server: server} do
      test = self()

      port =
        serve(server, fn request, _event ->
          socket = WebSocket.new(request)
          game = spawn_link(fn -> receive do: (:fault -> raise("a fault of the game")) end)
          WebSocket.onopen(socket, fn _event -> send(test, {:game, game}) end)
        end)

      client(port)
      assert_receive {:game, game}
      report = CrashReport.attach(self())
      send(game, :fault)
      assert_receive {:client, "close", %{code: 1011, reason: "", was_clean: true}}
      assert_receive {:crash_report, %{meta: %{pid: ^game}}}
      CrashReport.detach(report)
    end

    test "comes with the stop of the server", %{server: server} do
      {id, port} = server.serve({Web, accept()}, [])
      client(port)
      assert_receive {:client, "open", _event}
      assert_receive {:event, "open", _event}
      :ok = stop_supervised(id)
      assert_receive {:event, "close", %{code: 1006, was_clean: false}}

      # Bandit sends this code at its stop. Cowboy sends no close frame.
      if server == BanditServer,
        do: assert_receive({:client, "close", %{code: 1000, was_clean: true}}),
        else: assert_receive({:client, "close", %{code: 1006, was_clean: false}})
    end
  end

  describe "a request that is refused" do
    test "leaves the connection open for the next one", %{server: server} do
      port = serve(server, accept())

      {{head, body}, socket} = refused(port, [{"origin", "https://evil.example"}])
      assert "HTTP/1.1 403 " <> _head = head
      assert body == "The origin of the page is not permitted."

      :ok = :gen_tcp.send(socket, handshake(port, [{"sec-websocket-version", "8"}]))
      assert {"HTTP/1.1 426 " <> head, _body} = response(socket)
      assert head =~ "sec-websocket-version: 13\r\n"

      :ok = :gen_tcp.send(socket, handshake(port, [{"origin", "http://localhost:#{port}"}]))
      assert {"HTTP/1.1 101 " <> _head, ""} = response(socket)
      assert_receive {:event, "open", _event}

      :ok = :gen_tcp.send(socket, Frame.encode(1, "text"))
      assert_receive {:event, "message", %{data: "text"}}
      :gen_tcp.close(socket)
      assert_receive {:event, "close", %{code: 1006, was_clean: false}}
    end

    test "gets the status 400 for a field with a bad syntax", %{server: server} do
      port = serve(server, accept())

      for value <- [";;", "", "a b", "a; b c", "a; =c", "a; b=\"c"] do
        {{"HTTP/1.1 400 " <> _head, body}, _socket} =
          refused(port, [{"sec-websocket-extensions", value}])

        assert body == "The field Sec-WebSocket-Extensions of the request is not valid."
      end

      {_socket, ""} = open(port, [{"sec-websocket-extensions", "a; b=\"c\", permessage-deflate"}])
      assert_receive {:event, "open", _event}
    end
  end

  describe "a client that breaks a rule" do
    test "gets the code 1007 for a text that is not UTF-8", %{server: server} do
      port = serve(server, accept())
      {socket, ""} = open(port)
      assert_receive {:event, "open", _event}

      log =
        capture_log(fn ->
          :ok = :gen_tcp.send(socket, <<1::1, 0::3, 1::4, 1::1, 1::7, 0::32, 255>>)
          assert_receive {:event, "error", _event}
          assert_receive {:event, "close", %{code: 1006}}
        end)

      assert {:ok, <<0x88, 2, 1007::16>>} = :gen_tcp.recv(socket, 4, 5_000)
      refute log =~ "FunctionClauseError"
    end

    test "gets the code 1009 for a message that is too large", %{server: server} do
      set_env(:web_socket_max_message_size, 1000)
      port = serve(server, accept())

      # One frame, whose bytes do not come, and a message of two fragments.
      fragment = [<<0xFE, 900::16, 0::32>>, bytes(900)]

      for frames <- [<<0x82, 0xFE, 2000::16, 0::32>>, [0x02, fragment, 0x80, fragment]] do
        {socket, ""} = open(port)
        assert_receive {:event, "open", _event}

        capture_log(fn ->
          :ok = :gen_tcp.send(socket, frames)
          assert_receive {:event, "error", _event}
          assert_receive {:event, "close", %{code: 1006, was_clean: false}}
        end)

        assert {:ok, <<0x88, 2, 1009::16>>} = :gen_tcp.recv(socket, 4, 5_000)
      end
    end

    test "can send a message with the largest size", %{server: server} do
      port = serve(server, handler: accept(), web_socket_max_message_size: 1000)
      {socket, ""} = open(port)
      :ok = :gen_tcp.send(socket, Frame.encode(2, bytes(1000)))
      assert_receive {:event, "message", %{data: %Blob{size: 1000}}}
      assert_receive {:handler, _h, _socket, _request}
    end
  end

  describe "a client that is silent" do
    test "gets a ping, and then the end", %{server: server} do
      set_env(:web_socket_idle_timeout, 200)
      port = serve(server, accept())
      {socket, rest} = open(port)
      ping = rest <> if(rest == "", do: elem(:gen_tcp.recv(socket, 2, 5_000), 1), else: "")
      assert <<0x89, 0, _more::binary>> = ping
      assert_receive {:event, "close", %{code: 1006, was_clean: false}}
    end

    test "gets the end of its handler with the option of the plug", %{server: server} do
      port = serve(server, handler: accept(), web_socket_idle_timeout: 200)
      {_socket, _rest} = open(port)
      assert_receive {:event, "close", %{code: 1006, was_clean: false}}
    end
  end

  describe "the memory" do
    defp heap(pid), do: pid |> Process.info(:total_heap_size) |> elem(1)

    # The size of the heap with no garbage.
    defp live(pid) do
      true = :erlang.garbage_collect(pid)
      heap(pid)
    end

    # A connection waits most of the time. Each of its processes then keeps
    # little more than its own data.
    test "goes back to the system while the connection waits", %{server: server} do
      port = serve(server, accept())
      {socket, ""} = open(port)
      assert_receive {:event, "open", _event}
      assert_receive {:handler, h, %{address: engine}, _request}

      # The process of the handler waits until the end of the connection.
      assert Poll.eventually(fn -> Process.info(h, :status) == {:status, :waiting} end)
      assert heap(h) <= 2 * live(h)

      # After some messages: the process of the connection when the client
      # answers a ping, and the engine after a time with no message.
      %{conn: %{socket: c, ref: ref}} = :sys.get_state(engine)
      sizes = for pid <- [c, engine], do: {pid, live(pid)}

      for number <- 1..50 do
        text = "message #{number}"
        :ok = :gen_tcp.send(socket, Frame.encode(1, text))
        assert_receive {:event, "message", %{data: ^text}}
      end

      send(c, {ref, :ping})
      assert {:ok, <<0x89, 0>>} = :gen_tcp.recv(socket, 2, 5_000)
      :ok = :gen_tcp.send(socket, Frame.encode(10, ""))
      for {pid, size} <- sizes, do: assert(Poll.eventually(fn -> heap(pid) <= 2 * size end))
      :ok = :gen_tcp.send(socket, Frame.encode(1, "last"))
      assert_receive {:event, "message", %{data: "last"}}
    end
  end
end
