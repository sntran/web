defmodule Web.TLA.HeadersTimeoutConformanceTest do
  # Compares the time limit of the response head of a request on the
  # shared HTTP/2 connection (the setting `headers_timeout`, see
  # `Web.Dispatcher.HTTP.Exchange`) with the specification
  # `tla/HeadersTimeout.tla`.
  #
  # The test is the server: see `Web.Test.HTTP2ScriptServer`. It makes a
  # random list of the messages of the server, and sends each message that
  # the specification permits: an interim head (103), a part of the final
  # head (a HEADERS or CONTINUATION frame with no END_HEADERS flag), the
  # end of the final head, a part of the body, the end of the body, and a
  # refusal of the stream (RST_STREAM REFUSED_STREAM). It does the same
  # step on the specification. Then it compares the request with the
  # specification: the phase, the stream, and the limit of the head in the
  # process of the request.
  #
  # The specification counts the time in units, and the steps of a run
  # take no unit: the limit of the head in the process keeps the time of
  # the send of the request. The steps do not wait for a time. Some runs
  # have a short limit and few steps: at their end, a request that waits
  # for its head waits for the end of the limit, and the specification
  # takes the time to the end of the limit. A slow machine can make such a
  # run fail: run it again alone.
  #
  # The tests change the settings of the application, thus they do not run
  # at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Test.HTTP2ScriptServer, as: Server
  alias Web.Test.SpecModel

  # The limit of a run that waits for its end, and of a run that does not.
  @short 600
  @long 60_000

  # The steps of a run that waits for the end of the limit.
  @short_steps 6

  @constants [
    {"RecvLimit = 2", "RecvLimit = 10"},
    {"MaxSends = 3", "MaxSends = 30"},
    {"Retries = 1", "Retries = 2"}
  ]

  # The steps of the process of the request and of the connection with no
  # command: the process takes a message, examines the time limits before
  # its next wait, and the connection closes the stream.
  @process [{"Handle", []}, {"Wait", []}, {"Close", []}]

  # The fields of the final head: the block is longer than the parts that
  # a run can send.
  @final [{":status", "200"}, {"x-pad", String.duplicate("abcdefghij", 6)}]

  setup do
    # The functions for the end of a test run in the opposite sequence: the
    # pools start again after the settings are restored.
    on_exit(&restart_pools/0)
    set_env(:http_protocols, [:http2])
    set_env(:proxy, nil)
    set_env(:refused_retry_delay, 0)
    set_env(:receive_timeout, @long)
    set_env(:headers_timeout, @long)
    restart_pools()
    on_exit(fn -> for server <- Process.get(:servers, []), do: stop_server(server) end)
    :ok
  end

  defp set_env(key, value) do
    previous = Application.fetch_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:web, key, previous)
        :error -> Application.delete_env(:web, key)
      end
    end)
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # ---------------------------------------------------------------------------
  # The runs
  # ---------------------------------------------------------------------------

  defp message do
    frequency([
      {3, constant("interim")},
      {4, constant("piece")},
      {3, constant("final")},
      {3, constant("data")},
      {1, constant("end")},
      {2, constant("refuse")}
    ])
  end

  property "the request does the steps that the specification permits" do
    check all(
            wait? <- frequency([{1, constant(true)}, {3, constant(false)}]),
            messages <- list_of(message(), max_length: 25),
            max_runs: 30
          ) do
      if wait? do
        state = run_all(start(@short), Enum.take(messages, @short_steps))
        state |> wait() |> finish()
      else
        state = run_all(start(@long), messages)
        finish(state)
      end
    end
  end

  # The random steps come to these states only some times.
  test "the limit ends while interim heads come" do
    state = run_all(start(@short), ["interim", "interim", "interim"])
    state = wait(state)
    assert SpecModel.get(state.model, "cause") == "headers_timeout"
    finish(state)
  end

  test "the limit ends while the final head comes in parts" do
    state = run_all(start(@short), ["interim", "piece", "piece", "piece"])
    assert SpecModel.get(state.model, "server") == "block"
    state = wait(state)
    assert SpecModel.get(state.model, "cause") == "headers_timeout"
    finish(state)
  end

  test "the limit ends after two refusals: the new attempts keep its time" do
    state = run_all(start(@short), ["refuse", "refuse", "interim", "piece"])
    assert state.id == 5
    state = wait(state)
    assert SpecModel.get(state.model, "retries") == 2
    finish(state)
  end

  test "the final head ends the limit, and the body completes" do
    state = run_all(start(@long), ["interim", "piece", "final", "data", "data", "end"])
    assert SpecModel.get(state.model, "phase") == "done"
    finish(state)
  end

  defp run_all(state, messages) do
    Enum.reduce(messages, state, fn message, state ->
      if SpecModel.enabled?(state.model, "ServerSend", [message]) do
        # A limit that starts again after this has a new time.
        next_millisecond()
        state = send_message(state, message)

        model =
          state.model |> SpecModel.step!("ServerSend", [message]) |> SpecModel.settle(@process)

        state = %{state | model: model}
        assert_same_state(state)
        state
      else
        state
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # The start, the wait, and the end
  # ---------------------------------------------------------------------------

  # A new server, and a request with the limit `limit` on the stream 1:
  # the action Send of the specification.
  defp start(limit) do
    # A run that failed can leave its server: it stops.
    for server <- Process.get(:servers, []), do: stop_server(server)
    {server, port} = Server.start()
    Process.put(:servers, [server])
    # A new connection has a new decoder of HPACK.
    Process.delete(:encoder)

    Application.put_env(:web, :headers_timeout, limit)
    before = System.monotonic_time(:millisecond)
    promise = fetch("http://localhost:#{port}/")
    assert_receive {:frame, {:window_update, 0, _increment}}, 5_000
    assert_receive {:frame, :settings_ack}, 5_000
    assert_receive {:frame, {:headers, 1, _block, true, true, _priority, _padding}}, 5_000
    Server.settle(server, port, [promise])
    after_send = System.monotonic_time(:millisecond)

    # The limit started when the request went on the network.
    assert {:until, time} = head(promise)
    assert time >= before + limit and time <= after_send + limit

    model =
      "HeadersTimeout"
      |> SpecModel.start(@constants)
      |> SpecModel.step!("Send")
      |> SpecModel.settle(@process)

    state = %{
      server: server,
      port: port,
      promise: promise,
      id: 1,
      time: time,
      block: nil,
      sent: 0,
      model: model
    }

    assert_same_state(state)
    state
  end

  # The request waits for its head: the test waits for the end of the
  # limit. The specification takes the time to the end of the limit, and
  # the request fails. The client resets the stream.
  defp wait(state) do
    if SpecModel.get(state.model, "phase") == "head" do
      assert {:rejected, %TypeError{cause: :headers_timeout}} = Promise.wait(state.promise)
      assert System.monotonic_time(:millisecond) >= state.time

      model =
        state.model
        |> SpecModel.settle([{"Tick", []}])
        |> SpecModel.step!("Expire")
        |> SpecModel.settle(@process)

      id = state.id
      assert_receive {:frame, {:rst_stream, ^id, :cancel}}, 5_000
      state = %{state | model: model}
      assert_same_state(state)
      state
    else
      state
    end
  end

  # The server stops. A request that did not complete then fails: the test
  # takes its result.
  defp finish(state) do
    stop_server(state.server)
    Process.put(:servers, [])
    _outcome = Promise.wait(state.promise)
    :ok
  end

  defp stop_server(server) do
    Process.unlink(server)
    monitor = Process.monitor(server)
    Process.exit(server, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^server, _reason}, 5_000
    flush()
  end

  defp flush do
    receive do
      {:frame, _frame} -> flush()
      :client_closed -> flush()
    after
      0 -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # The messages of the server
  # ---------------------------------------------------------------------------

  defp send_message(state, "interim") do
    interim = block([{":status", "103"}, {"link", "</a>; rel=preload"}])
    Server.frames(state.server, [{:headers, state.id, interim, false, true, nil, nil}])
    settle(state)
  end

  # A part of the final head: one byte of its block. No frame of a
  # different kind can come before the end of the block, thus the test
  # examines the block of the connection, and not the answer to a PING
  # frame.
  defp send_message(state, "piece") do
    {block, frame} =
      case state.block do
        nil ->
          block = block(@final)
          {block, {:headers, state.id, binary_part(block, 0, 1), false, false, nil, nil}}

        block ->
          {block, {:continuation, state.id, binary_part(block, state.sent, 1), false}}
      end

    Server.frames(state.server, [frame])
    await_block(state, binary_part(block, 0, state.sent + 1))
    Promise.peek(state.promise)
    %{state | block: block, sent: state.sent + 1}
  end

  defp send_message(%{block: nil} = state, "final") do
    Server.frames(state.server, [{:headers, state.id, block(@final), false, true, nil, nil}])
    settle(state)
  end

  defp send_message(state, "final") do
    rest = binary_part(state.block, state.sent, byte_size(state.block) - state.sent)
    Server.frames(state.server, [{:continuation, state.id, rest, true}])
    settle(%{state | block: nil, sent: 0})
  end

  defp send_message(state, "data") do
    Server.frames(state.server, Server.data(state.id, "d", false))
    settle(state)
  end

  defp send_message(state, "end") do
    Server.frames(state.server, Server.data(state.id, "e", true))
    settle(state)
  end

  # The request goes again on the next stream, with no wait.
  defp send_message(state, "refuse") do
    Server.frames(state.server, [{:rst_stream, state.id, :refused_stream}])
    id = state.id + 2
    assert_receive {:frame, {:headers, ^id, _block, true, true, _priority, _padding}}, 5_000
    settle(%{state | id: id})
  end

  defp settle(state) do
    Server.settle(state.server, state.port, [state.promise])
    state
  end

  # Examines the connection until its header block has the bytes `part`.
  defp await_block(state, part) do
    id = state.id

    case :sys.get_state(Server.connection(state.port)).conn.block do
      {^id, false, ^part} -> :ok
      _other -> await_block(state, part)
    end
  end

  # A header block, with the encoder of the test. The test sends each head
  # of the connection with this encoder: the dynamic table of the client
  # then has the same entries.
  defp block(fields) do
    encoder = Process.get(:encoder) || HPACK.encoder()
    {block, encoder} = HPACK.encode(fields, encoder)
    Process.put(:encoder, encoder)
    IO.iodata_to_binary(block)
  end

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  # The limit of the head in the process of the request: see
  # `Web.Dispatcher.HTTP.Exchange`.
  defp head(promise), do: Server.exchange(promise, :head)

  defp stream_open?(state) do
    Map.has_key?(:sys.get_state(Server.connection(state.port)).conn.streams, state.id)
  end

  # After the final head, the process collects the body for a short time
  # before the promise settles: see `Web.Dispatcher.RequestProcess`. The
  # test waits for the promise.
  defp assert_same_state(state) do
    model = SpecModel.to_map(state.model)

    case model["phase"] do
      "head" ->
        assert Promise.peek(state.promise) == :pending
        # The limit keeps the time of the send.
        assert head(state.promise) == {:until, state.time}
        assert stream_open?(state)

      "body" ->
        assert {:fulfilled, %Response{status: 200}} = Promise.wait(state.promise)
        assert head(state.promise) == :off
        assert stream_open?(state)

      "done" ->
        assert {:fulfilled, %Response{status: 200}} = Promise.wait(state.promise)
        assert head(state.promise) in [:off, :undefined]
        refute stream_open?(state)

      "failed" ->
        assert model["cause"] == "headers_timeout"
        assert {:rejected, %TypeError{cause: :headers_timeout}} = Promise.wait(state.promise)
        refute stream_open?(state)
        assert :sys.get_state(Server.connection(state.port)).entries == %{}
    end
  end

  # Waits until the clock of milliseconds changes, with no wait for a
  # different process.
  defp next_millisecond, do: next_millisecond(System.monotonic_time(:millisecond))

  defp next_millisecond(now) do
    if System.monotonic_time(:millisecond) == now, do: next_millisecond(now), else: :ok
  end
end
