defmodule Web.WebSocketCowboyTest do
  # The callbacks of a WebSocket for the server Cowboy: see
  # `Web.Internal.WebSocket.Cowboy`. The tests that run with each server are in
  # `web_socket_http_server_test.exs`.
  use ExUnit.Case, async: true
  use ExUnitProperties
  use Web

  import Web.Test.SocketHandlers

  alias Web.Internal.WebSocket.Accept
  alias Web.Internal.WebSocket.Cowboy
  alias Web.Internal.WebSocket.Deflate
  alias Web.Internal.WebSocket.Frame
  alias Web.Internal.WebSocket.Server
  alias Web.Test.CowboyServer
  alias Web.Test.Processes
  alias Web.Test.WebSock

  @ssl Path.expand("../support/ssl", __DIR__)

  defp serve(handler, options \\ []) do
    {_id, port} = CowboyServer.serve({Web, handler}, options)
    port
  end

  # A TCP socket after the opening handshake.
  defp open(port) do
    socket = tcp(port)
    :ok = :gen_tcp.send(socket, handshake(port))
    assert {"HTTP/1.1 101 " <> _head, ""} = response(socket)
    assert_receive {:event, "open", _event}
    assert_receive {:handler, _h, server, _request}
    {socket, server}
  end

  defp close_frame(code, reason \\ ""),
    do: Frame.encode(Frame.opcode(:close), <<code::16, reason::binary>>)

  # ---------------------------------------------------------------------------
  # The closing handshake with a true server
  # ---------------------------------------------------------------------------

  describe "the close of the handler" do
    test "waits for the close frame of the client, and then closes the connection" do
      {socket, server} = open(serve(accept()))
      WebSocket.close(server, 3000, "end")
      assert {:ok, <<0x88, 5, 3000::16, "end">>} = :gen_tcp.recv(socket, 7, 5_000)
      # The connection stays open: a message of the client has no effect.
      :ok = :gen_tcp.send(socket, Frame.encode(1, "late"))
      assert {:error, :timeout} = :gen_tcp.recv(socket, 0, 50)
      refute_received {:event, _type, _event}

      :ok = :gen_tcp.send(socket, close_frame(3000, "the end"))
      assert_receive {:event, "close", event}
      assert {event.code, event.reason, event.was_clean} == {3000, "the end", true}
      assert {:error, :closed} = :gen_tcp.recv(socket, 0, 5_000)
      refute_received {:event, _type, _event}
    end

    test "finds the close frame after a frame that Cowboy did not read to its end" do
      {socket, server} = open(serve(accept()))
      message = IO.iodata_to_binary(Frame.encode(2, :crypto.strong_rand_bytes(5000)))
      <<start::binary-size(3000), rest::binary>> = message
      :ok = :gen_tcp.send(socket, start)
      WebSocket.close(server, 3000)
      assert {:ok, <<0x88, 2, 3000::16>>} = :gen_tcp.recv(socket, 4, 5_000)

      # The close frame comes in two parts.
      <<first::binary-size(5), last::binary>> = IO.iodata_to_binary(close_frame(3000))
      :ok = :gen_tcp.send(socket, [rest, first])
      :ok = :gen_tcp.send(socket, last)
      assert_receive {:event, "close", %{code: 3000, was_clean: true}}
    end

    # The client closes at the same time, with its own code, and then it ends
    # the connection.
    test "takes a different code at the end of the connection" do
      {socket, server} = open(serve(accept()))
      WebSocket.close(server, 3000)
      assert {:ok, <<0x88, 2, 3000::16>>} = :gen_tcp.recv(socket, 4, 5_000)
      :ok = :gen_tcp.send(socket, close_frame(1001, "away"))
      :ok = :gen_tcp.close(socket)
      assert_receive {:event, "close", %{code: 1001, reason: "away", was_clean: true}}
    end

    test "is not clean when the client goes away, or gives no close frame" do
      port = serve(handler: accept(), web_socket_idle_timeout: 400)

      for finish <- [&:gen_tcp.close/1, &:gen_tcp.send(&1, Frame.encode(1, "text"))] do
        {socket, server} = open(port)
        WebSocket.close(server, 3000)
        assert {:ok, <<0x88, 2, 3000::16>>} = :gen_tcp.recv(socket, 4, 5_000)
        :ok = finish.(socket)
        assert_receive {:event, "close", %{code: 1006, was_clean: false}}
      end
    end

    test "is clean with TLS also" do
      options = [
        scheme: :https,
        certfile: Path.join(@ssl, "test_server_cert.pem"),
        keyfile: Path.join(@ssl, "test_server_key.pem")
      ]

      port = serve(accept(), options)
      tls = [:binary, active: false, verify: :verify_none]
      {:ok, socket} = :ssl.connect(~c"127.0.0.1", port, tls)
      :ok = :ssl.send(socket, handshake(port))
      assert {:ok, "HTTP/1.1 101 " <> _head} = :ssl.recv(socket, 0, 5_000)
      assert_receive {:handler, _h, server, _request}
      assert_receive {:event, "open", _event}
      :ok = :ssl.send(socket, Frame.encode(1, "text"))
      assert_receive {:event, "message", %{data: "text"}}

      WebSocket.close(server, 3000)
      assert {:ok, <<0x88, 2, 3000::16>>} = :ssl.recv(socket, 4, 5_000)
      :ok = :ssl.send(socket, Frame.encode(1, "late"))
      :ok = :ssl.send(socket, close_frame(3000))
      assert_receive {:event, "close", %{code: 3000, was_clean: true}}
    end
  end

  # ---------------------------------------------------------------------------
  # The upgrade
  # ---------------------------------------------------------------------------

  # The plug `Web`, and then a function with the conn.
  defmodule After do
    @moduledoc false
    def init({options, fun}), do: {Web.init(options), fun}
    def call(conn, {options, fun}), do: conn |> Web.call(options) |> fun.()
  end

  describe "the upgrade" do
    # Cowboy examines the fields after the return of the plug. It refuses white
    # space at the "=", which RFC 6455 permits (section 9.1).
    test "that Cowboy refuses after the plug closes the socket after a time" do
      options = [handler: accept(), web_socket_idle_timeout: 100]
      {_id, port} = CowboyServer.serve({Web, options})
      tracked = Processes.track()
      socket = tcp(port)
      request = handshake(port, [{"sec-websocket-extensions", "a; b = c"}])

      # The connection continues with the next request.
      for _number <- 1..2 do
        :ok = :gen_tcp.send(socket, request)
        assert {"HTTP/1.1 400 " <> _head, ""} = response(socket)
        assert_receive {:event, "error", _event}
        assert_receive {:event, "close", %{code: 1006, was_clean: false}}
      end

      # The process of the connection stops with its client.
      :ok = :gen_tcp.close(socket)
      Processes.assert_stopped(tracked)
    end

    @tag :capture_log
    test "with a failure of a later plug closes the socket after a time" do
      options = [handler: accept(), web_socket_idle_timeout: 100]
      failure = fn _conn -> raise "a failure of a later plug" end
      {_id, port} = CowboyServer.serve({After, {options, failure}})
      tracked = Processes.track()
      socket = tcp(port)
      :ok = :gen_tcp.send(socket, handshake(port))
      assert {"HTTP/1.1 500 " <> _head, ""} = response(socket)
      assert_receive {:event, "close", %{code: 1006, was_clean: false}}

      # The process of the connection writes its log before its stop.
      :ok = :gen_tcp.close(socket)
      Processes.assert_stopped(tracked)
    end
  end

  # Cowboy has its own parsers for the fields of the handshake, and it runs
  # them after the plug. A field that the library accepts must pass them, other
  # than one with white space at the "=" (see "the upgrade").
  describe "the fields of the handshake" do
    defp field do
      token = StreamData.member_of(["a", "upgrade", "websocket", "x-1", "Upgrade", "permessage"])

      other =
        StreamData.member_of([" ", "\t", ",", ", ", ";", "; ", "=", "\"", "\\", "é", "/", ""])

      [{3, token}, {4, other}]
      |> StreamData.frequency()
      |> StreamData.list_of(max_length: 9)
      |> StreamData.map(&IO.iodata_to_binary/1)
    end

    defp accepted?(fields) do
      request = Request.new("http://localhost/", headers: Map.merge(WebSock.headers(), fields))
      Accept.handshake!(%{request | upgrade: {make_ref(), :"HTTP/1.1", self(), []}}, [])
      true
    rescue
      TypeError -> false
    end

    property "that the library accepts pass the checks of Cowboy" do
      check all(
              name <- StreamData.member_of(["connection", "upgrade", "sec-websocket-extensions"]),
              value <- field(),
              max_runs: 2000
            ) do
        value = if name == "connection", do: value <> ",upgrade", else: value
        value = if name == "upgrade", do: value <> ",websocket", else: value

        # A value with a bad syntax raises.
        if accepted?(%{name => value}) and not (value =~ ~r/[ \t]=|=[ \t]/),
          do: assert([_ | _] = :cowboy_req.parse_header(name, %{headers: %{name => value}}))
      end
    end

    property "are accepted when Cowboy accepts a list of extensions" do
      token = StreamData.member_of(["a", "b-1", "permessage-deflate"])

      param =
        StreamData.one_of([
          token,
          StreamData.map({token, token}, fn {name, value} -> "#{name}=#{value}" end),
          StreamData.map({token, token}, fn {name, value} -> "#{name}=\"#{value}\"" end),
          StreamData.map(token, &"#{&1}=\"\\a\"")
        ])

      extension =
        StreamData.map({token, StreamData.list_of(param, max_length: 3)}, fn {name, params} ->
          Enum.join([name | params], " ; ")
        end)

      check all(list <- StreamData.list_of(extension, min_length: 1, max_length: 3)) do
        value = Enum.join(list, " , ")
        assert length(:cow_http_hd.parse_sec_websocket_extensions(value)) == length(list)
        assert Deflate.valid_offer?(value)
        assert Deflate.valid_offer?(String.replace(value, "=", " =\t"))
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The callbacks, in the test process
  # ---------------------------------------------------------------------------

  # The test process is the process of the connection, the engine, and the
  # watcher.
  defp state(options \\ []) do
    upgrade =
      Map.merge(
        %{engine: self(), ref: make_ref(), limit: 1000, idle_timeout: 100},
        Map.new(options)
      )

    Server.new(upgrade, %{w: self(), h: self(), exchange: make_ref(), body: :none})
  end

  describe "the callbacks" do
    test "give the commands of Cowboy" do
      %{ref: ref} = state = state()
      assert {[], state} = Cowboy.websocket_init(state)
      assert_receive {^ref, {:opened, _pid, _keeper}}
      assert {[], state} = Cowboy.websocket_handle({:text, "a"}, state)
      assert {[], state} = Cowboy.websocket_handle({:binary, "b"}, state)

      # A ping and a pong with bytes, and with no bytes.
      assert {[], state} = Cowboy.websocket_handle(:ping, state)
      assert {[], state} = Cowboy.websocket_handle({:ping, "c"}, state)
      assert {[{:ping, ""}], state} = Cowboy.websocket_info({ref, :ping}, state)
      assert {[], %{pinged?: false} = state} = Cowboy.websocket_handle(:pong, state)

      send = {:send, {:text, "answer"}, {:reply, {self(), make_ref()}}}
      assert {[text: "answer"], state} = Cowboy.websocket_info({ref, send}, state)
      assert {[], state} = Cowboy.websocket_info({ref, :read}, state)
      assert_received {^ref, {:message, 1, "a"}}

      assert {[{:close, 3000, "end"}], %{code: 3000}} =
               Cowboy.websocket_info({ref, {:close, {3000, "end"}}}, state)

      # The stop of the engine.
      down = {:DOWN, state.monitor, :process, self(), :killed}
      assert {[{:close, 1011, ""}], %{code: 1011}} = Cowboy.websocket_info(down, state)
    end

    test "send the messages that a wait holds before the close frame" do
      %{ref: ref} = state = state()
      {[], state} = Cowboy.websocket_init(state)
      send(self(), {ref, {:send, {:text, "1"}, {:reply, {self(), make_ref()}}}})
      send(self(), {ref, {:close, {3000, ""}}})
      large = {:binary, :binary.copy("a", 1000)}

      full = %{state | size: 70_000}
      assert {commands, _state} = Cowboy.websocket_handle(large, full)
      assert commands == [{:text, "1"}, {:close, 3000, ""}]
    end

    test "give the options for Cowboy" do
      assert Cowboy.options(state()) == %{
               idle_timeout: 100,
               compress: false,
               max_frame_size: 1000,
               validate_utf8: true
             }

      assert %{max_frame_size: :infinity} = Cowboy.options(state(limit: :infinity))
    end

    test "tell the end of the connection" do
      abort = {:abort, DOMException.abort_error()}

      for {reason, cause, ended} <- [
            {:remote, {:remote, 1005, ""}, nil},
            {{:remote, 3000, "end"}, {:remote, 3000, "end"}, nil},
            {{:error, :closed}, :lost, abort},
            {:shutdown, :lost, abort},
            {{:error, :badframe}, :failed, abort},
            {:timeout, :failed, abort}
          ] do
        %{ref: ref, event: %{exchange: exchange}} = state = state()
        assert :ok = Cowboy.terminate(reason, %{}, state)
        assert_received {^ref, {:end, [], ^cause}}
        # For the watcher, and for the handler process.
        assert_received {^exchange, :ended, ^ended}
        assert_received {^exchange, :ended, %DOMException{name: "AbortError"}}
      end
    end
  end

  # The messages of the socket are in the mailbox before the call.
  defp stop(state, code \\ 3000, messages) do
    %{ref: ref} = state = %{state | code: code}
    Enum.each(messages, &send(self(), &1))
    :ok = Cowboy.terminate(:stop, %{}, state)
    assert_received {^ref, {:end, [], {:local, ^code}}}

    receive do
      {^ref, {:end, [], {:remote, code, reason}}} -> {code, reason}
    after
      0 -> nil
    end
  end

  defp data(bytes), do: {:tcp, :socket, IO.iodata_to_binary(bytes)}

  describe "the wait for the close frame" do
    test "ends with the usual answer, with its code or with no code" do
      noise = :binary.copy(<<0>>, 1000)
      long = String.duplicate("a", 123)

      for {bytes, close} <- [
            {close_frame(3000, "a"), {3000, "a"}},
            {Frame.encode(8, ""), {1005, ""}},
            {[noise, close_frame(3000, long)], {3000, long}}
          ] do
        assert stop(state(), [data(bytes), data("later")]) == close
        # The wait did not take the message after the answer.
        assert_received {:tcp, :socket, "later"}
      end
    end

    test "ends with the connection or after its time, and then takes a different code" do
      frame = data(close_frame(1001))
      assert stop(state(idle_timeout: 60_000), [frame, {:tcp_closed, :socket}]) == {1001, ""}
      assert stop(state(), [frame]) == {1001, ""}
      assert stop(state(), []) == nil
      assert stop(state(idle_timeout: 60_000), [{:ssl_closed, :socket}]) == nil
      assert stop(state(idle_timeout: 60_000), [{:tcp_error, :socket, :etimedout}]) == nil
    end

    test "does not take bytes that are not a close frame of a client" do
      for bytes <- [
            # No mask, a code that is not permitted, a reason that is not UTF-8,
            # a payload of one byte, and a frame that is not complete.
            <<0x88, 2, 3000::16, 0::32>>,
            close_frame(1005),
            close_frame(3000, <<255>>),
            Frame.encode(8, "a"),
            [<<0x88, 0x84, 0::32>>, <<3000::16>>],
            # A message after the frame.
            [close_frame(3000), Frame.encode(1, "a")]
          ] do
        assert {bytes, stop(state(idle_timeout: 2), [data(bytes)])} == {bytes, nil}
      end
    end

    # With this key, the last 9 bytes of the frame are also a close frame, with the
    # code 3084.
    test "takes the frame with the code of the server, else the longest one" do
      {key, reason} = {<<0, 0, 234, 224>>, "aaaaaaaa\u{10FFFF}bcdefghij"}
      payload = <<3000::16, reason::binary>>
      frame = [<<0x88, 0x80 + byte_size(payload)>>, key, Frame.mask(payload, key)]
      assert <<0x88, 0x83, _key::32, _payload::24>> = binary_slice(data(frame) |> elem(2), -9..-1)

      assert stop(state(), [data(frame)]) == {3000, reason}
      assert stop(state(), 1001, [data(frame), {:tcp_closed, :socket}]) == {3000, reason}
      assert stop(state(), 3084, [data(frame)]) == {3084, "\f"}
    end

    # The bytes 0x88 and 0x80 before the last 4 bytes of a read are a close frame with
    # no code: the wait then ends. The property is for the other bytes.
    property "finds the close frame after all bytes, in each division of the bytes" do
      check all(
              noise <- StreamData.binary(max_length: 300),
              reason <- StreamData.string(:printable, max_length: 30),
              cuts <- StreamData.list_of(StreamData.integer(1..60), max_length: 12)
            ) do
        bytes = noise <> IO.iodata_to_binary(close_frame(3000, reason))

        if :binary.match(bytes, <<0x88, 0x80>>) == :nomatch,
          do: assert({3000, ^reason} = stop(state(), Enum.map(divide(bytes, cuts), &data/1)))

        flush()
      end
    end

    defp flush do
      receive do
        _message -> flush()
      after
        0 -> :ok
      end
    end

    defp split(bytes, size),
      do: {binary_part(bytes, 0, size), binary_part(bytes, size, byte_size(bytes) - size)}

    defp divide("", _cuts), do: []
    defp divide(bytes, []), do: [bytes]

    defp divide(bytes, [cut | cuts]) do
      {part, rest} = split(bytes, min(cut, byte_size(bytes)))
      [part | divide(rest, cuts)]
    end
  end
end
