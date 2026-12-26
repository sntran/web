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
  # One test sends interim heads with no gap until the request fails. In
  # the specification, the work on each message takes one unit of time,
  # and the server sends the next message in that time: the request fails
  # before a wait, with a message in its mailbox.
  #
  # The last tests examine the steps of the process of the request
  # (`Web.Dispatcher.RequestProcess.next_event/2`) with a network that the
  # test controls: its clock is the clock of the specification.
  #
  # The tests change the settings of the application, thus they do not run
  # at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Dispatcher.RequestProcess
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

  # The server sends interim heads with no gap until the request fails:
  # the limit ends while the process works, and the request fails before
  # its next wait. The client resets the stream, and the connection stays
  # open.
  test "the limit ends while interim heads come with no gap" do
    state = start(@short)
    flood(state, interims())
    assert {:rejected, %TypeError{cause: :headers_timeout}} = Promise.wait(state.promise)
    assert System.monotonic_time(:millisecond) >= state.time

    model = flood_model(state.model)
    assert SpecModel.get(model, "cause") == "headers_timeout"

    id = state.id
    assert_receive {:frame, {:rst_stream, ^id, :cancel}}, 5_000
    state = %{state | model: model}
    assert_same_state(state)
    Server.ping(state.server)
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

  # Sends blocks of interim heads until the request settles. The answer to
  # a PING frame after two blocks shows that the client read them: thus few
  # frames wait in the socket.
  defp flood(state, block) do
    Server.frames(state.server, block)
    Server.frames(state.server, block)
    Server.ping(state.server)
    if Promise.peek(state.promise) == :pending, do: flood(state, block)
  end

  # In the specification: the process takes an interim head, the server
  # sends the next one while the process works, and the work takes one
  # unit of time. At the end of the limit, the process examines the time
  # before its next wait, with a message in its mailbox, and the request
  # fails.
  defp flood_model(model) do
    if SpecModel.enabled?(model, "Expire") do
      assert SpecModel.get(model, "proc") == "ready"
      assert SpecModel.get(model, "mailbox") != []
      model |> SpecModel.step!("Expire") |> SpecModel.settle(@process)
    else
      model
      |> send_interim()
      |> SpecModel.step!("Handle")
      |> send_interim()
      |> SpecModel.step!("Work")
      |> SpecModel.settle([{"Wait", []}])
      |> flood_model()
    end
  end

  defp send_interim(model) do
    if SpecModel.enabled?(model, "ServerSend", ["interim"]),
      do: SpecModel.step!(model, "ServerSend", ["interim"]),
      else: model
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

  # The frames of 100 interim heads on the stream 1. Each field has no
  # index of HPACK: the dynamic tables do not change, thus the test sends
  # the same bytes again.
  defp interims do
    block =
      IO.iodata_to_binary([
        literal(":status", "103"),
        literal("link", "</style.css>; rel=preload; as=style")
      ])

    List.duplicate({:headers, 1, block, false, true, nil, nil}, 100)
  end

  defp literal(name, value), do: [0x00, byte_size(name), name, byte_size(value), value]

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
  # The steps of the process of the request
  # ---------------------------------------------------------------------------

  defmodule Network do
    @moduledoc false

    # A network of `Web.Dispatcher.RequestProcess` that the test controls.
    # The clock and the limit of the head are the values of the
    # specification, in the dictionary of the process. The message
    # `{Network, :interim}` is an interim head: it gives no event. The test
    # does a step only with a message in the mailbox or at the end of the
    # limit, thus a wait before the end of the limit is long.
    @behaviour RequestProcess

    @impl true
    def next do
      case Process.get({__MODULE__, :events}, []) do
        [event | rest] ->
          Process.put({__MODULE__, :events}, rest)
          {:ok, event}

        [] ->
          :none
      end
    end

    @impl true
    def handle({__MODULE__, :interim}), do: :handled
    def handle(_message), do: :unknown

    @impl true
    def wait_time do
      if Process.get({__MODULE__, :clock}) >= Process.get({__MODULE__, :due}),
        do: 0,
        else: 60_000
    end

    @impl true
    def expire do
      Process.put({__MODULE__, :due}, :infinity)
      Process.put({__MODULE__, :events}, [{:error, :headers_timeout}])
      :ok
    end

    @impl true
    def credit(_bytes), do: :ok

    @impl true
    def read, do: :ok

    @impl true
    def finish, do: :ok

    @impl true
    def close, do: :ok
  end

  # The operations of a run: the server sends an interim head, the work on
  # the last message takes one unit of time, or the process does its next
  # step.
  property "the process examines the limit of the head before each wait" do
    check all(operations <- list_of(member_of([:send, :work, :step]), max_length: 30)) do
      run_process(operations)
    end
  end

  # The server sends with no gap: at the end of the limit, an interim head
  # waits in the mailbox. The process fails the request, and does not take
  # the message.
  test "the process fails the request at the limit with a message in its mailbox" do
    model = run_process([:send, :step, :send, :work, :step, :send, :work, :step])
    assert SpecModel.get(model, "cause") == "headers_timeout"
    assert SpecModel.get(model, "mailbox") == ["interim"]
  end

  defp run_process(operations) do
    assert Process.info(self(), :message_queue_len) == {:message_queue_len, 0}
    model = "HeadersTimeout" |> SpecModel.start(@constants) |> SpecModel.step!("Send")
    Process.put({Network, :events}, [])
    Process.put({Network, :due}, SpecModel.get(model, "headDue"))
    Process.put({Network, :clock}, SpecModel.get(model, "clock"))
    model = Enum.reduce(operations, model, &process_operation/2)
    flush_interims()
    model
  end

  defp process_operation(:send, model) do
    if SpecModel.enabled?(model, "ServerSend", ["interim"]) do
      send(self(), {Network, :interim})
      model |> SpecModel.step!("ServerSend", ["interim"]) |> assert_mailbox()
    else
      model
    end
  end

  defp process_operation(:work, model) do
    if SpecModel.enabled?(model, "Work") do
      model = SpecModel.step!(model, "Work")
      Process.put({Network, :clock}, SpecModel.get(model, "clock"))
      model
    else
      model
    end
  end

  # The process examines the time limit before its wait. At the end of
  # the limit, the request fails. Else the process takes the first message
  # of its mailbox. With no message before the end of the limit, the
  # process waits: the test does not do this step.
  defp process_operation(:step, model) do
    cond do
      SpecModel.enabled?(model, "Expire") ->
        assert next_event() == {:error, :headers_timeout}
        model |> SpecModel.step!("Expire") |> assert_mailbox()

      SpecModel.enabled?(model, "Wait") and SpecModel.get(model, "mailbox") != [] ->
        assert next_event() == :network
        model |> SpecModel.step!("Wait") |> SpecModel.step!("Handle") |> assert_mailbox()

      true ->
        model
    end
  end

  defp next_event, do: RequestProcess.next_event(%{network: Network}, :infinity)

  defp assert_mailbox(model) do
    length = length(SpecModel.get(model, "mailbox"))
    assert Process.info(self(), :message_queue_len) == {:message_queue_len, length}
    model
  end

  defp flush_interims do
    receive do
      {Network, :interim} -> flush_interims()
    after
      0 -> :ok
    end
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
