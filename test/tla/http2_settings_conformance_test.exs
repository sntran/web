defmodule Web.TLA.Http2SettingsConformanceTest do
  # Compares the start of the HTTP/2 connection,
  # `Web.Dispatcher.HTTP.HTTP2`, with the specification
  # `tla/Http2Settings.tla`: the time limit for the acknowledgement of
  # SETTINGS, the value of SETTINGS_NO_RFC7540_PRIORITIES, and the
  # PRIORITY_UPDATE frame.
  #
  # The test process owns the connection, and it is the server: it gives
  # the frames of the server to the connection as messages of the socket,
  # and it reads the frames of the client from the other end of the socket.
  # The test makes a random list of steps. It does each step on the
  # connection and on the specification, and it compares the state, the
  # error, and the frames that the client sent.
  #
  # One time of the specification is one hour of the clock of the
  # connection. The test does not wait. A step of the clock moves the time
  # limit of the connection one hour to the past: for the connection, this
  # is the same as a clock that is one hour later. A run takes much less
  # than one hour.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.HTTP2.Frame
  alias Web.Socket.Transport
  alias Web.Test.SpecModel

  @unit 3_600_000
  @no_limit -1
  @lengths [@no_limit, 0, 1, 2, 3]

  @constants [
    {"MaxTime = 2", "MaxTime = 6"},
    {"Lengths = {-1, 0, 1}", "Lengths = {-1, 0, 1, 2, 3}"}
  ]

  setup do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    %{listener: listener, port: port}
  end

  # ---------------------------------------------------------------------------
  # The steps
  # ---------------------------------------------------------------------------

  defp frame do
    frequency([
      {4, constant("settings")},
      {2, constant("settings_0")},
      {2, constant("settings_1")},
      {1, constant("settings_2")},
      {3, constant("ack")},
      {1, constant("priority_update")},
      {4, constant("ping")}
    ])
  end

  defp message, do: tuple({constant(:message), list_of(frame(), min_length: 1, max_length: 4)})

  # The first message of the server starts with a SETTINGS frame in most
  # runs: each other first frame is a connection error.
  defp first_message do
    settings = member_of(["settings", "settings_0", "settings_1"])

    frequency([
      {8,
       map({settings, list_of(frame(), max_length: 3)}, fn {first, rest} ->
         {:message, [first | rest]}
       end)},
      {1, message()}
    ])
  end

  defp command, do: frequency([{2, constant(:tick)}, {5, message()}])

  # The connect takes some time, then the client sends its SETTINGS frame.
  defp script do
    gen all(
          connect <- list_of(constant(:tick), max_length: 2),
          length <- member_of(@lengths),
          wait <- list_of(constant(:tick), max_length: 3),
          first <- first_message(),
          commands <- list_of(command(), max_length: 12)
        ) do
      connect ++ [{:start, length}] ++ wait ++ [first | commands]
    end
  end

  property "the connection does the rules of SETTINGS as the specification permits", context do
    check all(commands <- script(), max_runs: 300) do
      state = %{model: SpecModel.start("Http2Settings", @constants), conn: nil, server: nil}

      state =
        Enum.reduce_while(commands, state, fn command, state ->
          state = run(command, state, context)
          assert_same_state(state)

          if SpecModel.get(state.model, "state") == "closed",
            do: {:halt, state},
            else: {:cont, state}
        end)

      finish(state)
    end
  end

  # ---------------------------------------------------------------------------
  # The connection and the server
  # ---------------------------------------------------------------------------

  defp now, do: System.monotonic_time(:millisecond)

  # The client sent no other frame: the next frame is the PING of this
  # check.
  defp finish(%{conn: nil}), do: :ok

  defp finish(state) do
    if SpecModel.get(state.model, "state") != "closed" do
      assert {:ok, _conn, _ref} = HTTP2.ping(state.conn, "the mark")
      assert sent(state.server, 1) == [{:ping, false, "the mark"}]
    end

    :gen_tcp.close(state.server)
    HTTP2.close(state.conn)
  end

  # A frame of the specification as a frame of the server.
  defp frame("settings"), do: {:settings, [max_concurrent_streams: 10]}
  defp frame("settings_0"), do: {:settings, [no_rfc7540_priorities: false]}
  defp frame("settings_1"), do: {:settings, [no_rfc7540_priorities: true]}
  # The codec does not encode the value 2.
  defp frame("settings_2"), do: <<6::24, 4, 0, 0::32, 9::16, 2::32>>
  defp frame("ack"), do: :settings_ack
  defp frame("priority_update"), do: {:unknown, 0x10, 0, 0, <<1::32, "u=1">>}
  defp frame("ping"), do: {:ping, false, "12345678"}

  # The answer of the client to a frame that it used.
  defp answer("ping"), do: [{:ping, true, "12345678"}]
  defp answer("settings" <> _value), do: [:settings_ack]
  defp answer(_frame), do: []

  # The frames of the server come to the connection as one message of its
  # socket.
  defp push(conn, frames) do
    bytes =
      Enum.map(frames, fn
        bytes when is_binary(bytes) -> bytes
        frame -> Frame.encode(frame)
      end)

    HTTP2.stream(conn, {:tcp, conn.socket, IO.iodata_to_binary(bytes)})
  end

  # The next frames that the client sent.
  defp sent(server, count) do
    for _index <- 1..count//1 do
      {:ok, <<length::24, _rest::binary>> = header} = :gen_tcp.recv(server, 9, 1_000)
      {:ok, payload} = if length == 0, do: {:ok, ""}, else: :gen_tcp.recv(server, length, 1_000)
      {:ok, frame, ""} = Frame.decode(header <> payload, 16_777_215)
      frame
    end
  end

  # Each frame that the client sent before it closed the socket.
  defp sent_to_close(server, frames \\ []) do
    case :gen_tcp.recv(server, 9, 1_000) do
      {:ok, <<length::24, _rest::binary>> = header} ->
        {:ok, payload} = if length == 0, do: {:ok, ""}, else: :gen_tcp.recv(server, length, 1_000)
        {:ok, frame, ""} = Frame.decode(header <> payload, 16_777_215)
        sent_to_close(server, [frame | frames])

      {:error, :closed} ->
        Enum.reverse(frames)
    end
  end

  # ---------------------------------------------------------------------------
  # One step, on the connection and on the specification
  # ---------------------------------------------------------------------------

  # The time goes on by one unit. Before the SETTINGS frame of the client,
  # the connection does not exist.
  defp run(:tick, state, _context) do
    if SpecModel.enabled?(state.model, "Tick") do
      %{state | model: SpecModel.step!(state.model, "Tick"), conn: later(state.conn)}
    else
      state
    end
  end

  defp run({:start, length}, state, context) do
    timeout = if length == @no_limit, do: :infinity, else: length * @unit
    {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, context.port)
    {:ok, server} = :gen_tcp.accept(context.listener, 1_000)
    options = [mode: :passive, transport_opts: [timeout: timeout]]
    {:ok, conn} = HTTP2.initiate(:http, socket, "localhost", context.port, options)
    {:ok, _preface} = :gen_tcp.recv(server, 24, 1_000)
    assert [{:settings, _settings}, {:window_update, 0, _increment}] = sent(server, 2)
    %{state | model: SpecModel.step!(state.model, "Start", [length]), conn: conn, server: server}
  end

  defp run({:message, frames}, state, _context) do
    model = SpecModel.step!(state.model, "Message", [frames])
    answers = Enum.flat_map(frames, &answer/1)

    case {SpecModel.get(model, "error"), push(state.conn, Enum.map(frames, &frame/1))} do
      {"none", {:ok, conn, []}} ->
        assert sent(state.server, length(answers)) == answers
        %{state | model: model, conn: conn}

      # Each frame of the message got its answer before the GOAWAY frame.
      {"settings_timeout", {:error, conn, {:http2, {:settings_timeout, text}}, []}} ->
        assert sent_to_close(state.server) == answers ++ [{:goaway, 0, :settings_timeout, text}]
        %{state | model: model, conn: conn}

      # The client used the frames before the frame of the error.
      {"protocol_error", {:error, conn, {:http2, {:protocol_error, text}}, []}} ->
        sent = sent_to_close(state.server)
        assert List.last(sent) == {:goaway, 0, :protocol_error, text}
        assert List.starts_with?(answers, Enum.drop(sent, -1))
        %{state | model: model, conn: conn}
    end
  end

  # The connection one unit of time later.
  defp later(%HTTP2{settings_deadline: deadline} = conn) when is_integer(deadline),
    do: %{conn | settings_deadline: deadline - @unit}

  defp later(conn), do: conn

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  defp assert_same_state(%{conn: nil} = state),
    do: assert(SpecModel.get(state.model, "state") == "connecting")

  defp assert_same_state(%{conn: conn} = state) do
    model = SpecModel.to_map(state.model)
    assert Atom.to_string(conn.state) == model["state"]
    assert conn.state == :closed or HTTP2.open?(conn)

    assert HTTP2.get_server_setting(conn, :no_rfc7540_priorities) == (model["kept"] == "1")

    if model["state"] != "closed", do: assert_same_limit(conn.settings_deadline, model)
  end

  defp assert_same_limit(nil, model), do: assert(model["deadline"] == @no_limit)

  # The time limit of the connection, from the clock of the test: the
  # run started less than one unit of time before.
  defp assert_same_limit(deadline, model) do
    units = model["deadline"] - model["clock"]
    assert model["deadline"] != @no_limit
    assert (deadline - now()) in ((units - 1) * @unit + 1)..(units * @unit)
  end
end
