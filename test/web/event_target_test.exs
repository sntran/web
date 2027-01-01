defmodule Web.EventTargetTest do
  # The internal processes of the event targets: the listener process of a
  # port or a channel (`Web.Internal.EventTarget.Runner`), and the store of
  # its listeners (`Web.Internal.EventTarget.Store`).
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Web.AsyncContext.Snapshot
  alias Web.Internal.EventTarget.Dispatch
  alias Web.Internal.EventTarget.Listeners
  alias Web.Internal.EventTarget.Runner
  alias Web.Internal.EventTarget.Store
  alias Web.Test.LazyProcess
  alias Web.Test.ReportForwarder
  alias Web.Test.Signals

  defmodule Target do
    defstruct [:label]
  end

  # An event as "create an event" makes it: it is trusted.
  def build_event(type, detail),
    do: %{Web.CustomEvent.new(type, detail: detail) | is_trusted: true}

  def build_nothing, do: nil
  def build_failure, do: raise("the event cannot be made")

  # A listener process with its store, as `Web.Internal.MessageTarget`
  # starts them.
  defp start_runner do
    gate = :atomics.new(2, signed: false)
    {:ok, runner} = Runner.start_link(gate)
    %{runner: runner, gate: gate, store: Store.start(runner, {:with_owner, gate})}
  end

  defp add(%{store: store}, type, callback, options \\ %{}),
    do: :ok = Web.EventTarget.__add__(store, type, callback, options)

  defp task(system, build, reply_to \\ nil) do
    task = %{build: build, snapshot: Snapshot.new(), target: %Target{}, store: system.store}
    if reply_to, do: Map.put(task, :reply_to, reply_to), else: task
  end

  defp add_note(system, note, options \\ %{}) do
    test = self()
    callback = fn _event -> send(test, note) end
    add(system, "made", callback, options)
    callback
  end

  # Fires an event, and gives the messages that its listeners sent.
  defp notes(system) do
    build = {__MODULE__, :build_event, ["made", 1]}
    :ok = Runner.run_task(system.runner, system.gate, task(system, build, {self(), :notes}))
    received([])
  end

  defp received(notes) do
    receive do
      {:event_done, :notes} -> Enum.reverse(notes)
      note when is_atom(note) -> received([note | notes])
    after
      5_000 -> flunk("the event did not end")
    end
  end

  describe "the listener process" do
    test "a task makes its event in the process, and the listeners get it" do
      test = self()
      system = start_runner()

      add(system, "made", fn event ->
        send(test, {event, self(), Web.Event.current_target(event)})
      end)

      :ok =
        Runner.run_task(
          system.runner,
          system.gate,
          task(system, {__MODULE__, :build_event, ["made", 7]})
        )

      runner = system.runner
      assert_receive {%Web.CustomEvent{type: "made", detail: 7} = event, ^runner, %Target{}}
      # The listener process fires the event: the event stays trusted.
      assert event.is_trusted

      # A task with an address for the answer.
      :ok =
        Runner.run_task(
          system.runner,
          system.gate,
          task(system, {__MODULE__, :build_event, ["made", 8]}, {self(), :one})
        )

      assert_receive {%Web.CustomEvent{detail: 8}, ^runner, _target}
      assert_receive {:event_done, :one}
    end

    test "a task that makes no event, or that fails, has no event" do
      test = self()
      system = start_runner()
      id = ReportForwarder.attach(self())
      on_exit(fn -> ReportForwarder.detach(id) end)
      add(system, "made", fn event -> send(test, event) end)

      :ok =
        Runner.run_task(
          system.runner,
          system.gate,
          task(system, {__MODULE__, :build_nothing, []}, {self(), :none})
        )

      assert_receive {:event_done, :none}

      log =
        capture_log(fn ->
          :ok =
            Runner.run_task(
              system.runner,
              system.gate,
              task(system, {__MODULE__, :build_failure, []}, {self(), :failed})
            )

          assert_receive {:event_done, :failed}
        end)

      # The failure is reported as an exception: see `Web.report_error/1`.
      assert_received {:report, %Web.ErrorEvent{error: %{message: "the event cannot be made"}},
                       _meta}

      assert log =~ "The task of an event failed."
      assert log =~ "the event cannot be made"
      refute_received %Web.CustomEvent{}
      assert Process.alive?(system.runner)
    end

    test "a closed gate stops the events, and a task comes back" do
      test = self()
      system = start_runner()
      add(system, "made", fn event -> send(test, event) end)

      :atomics.put(system.gate, 1, 1)

      :ok =
        Runner.run_task(
          system.runner,
          system.gate,
          task(system, {__MODULE__, :build_event, ["made", 1]}, {self(), :one})
        )

      assert_receive {:event_returned, :one}

      :ok =
        Runner.run_task(
          system.runner,
          system.gate,
          task(system, {__MODULE__, :build_event, ["made", 2]})
        )

      _state = :sys.get_state(system.runner)
      refute_received %Web.CustomEvent{}
    end

    # The process keeps a copy of its listeners after its first event: see
    # `tla/ListenerCopy.tla`.
    test "an event calls the listeners that the target has at that time" do
      system = start_runner()
      first = add_note(system, :first)
      assert notes(system) == [:first]

      _second = add_note(system, :second)
      assert notes(system) == [:first, :second]

      :ok = Web.EventTarget.__remove__(system.store, "made", first, false)
      assert notes(system) == [:second]

      _once = add_note(system, :once, %{once: true})
      assert notes(system) == [:second, :once]
      assert notes(system) == [:second]
    end

    test "an event needs no answer of the store when the listeners did not change" do
      system = start_runner()
      _first = add_note(system, :first)
      assert notes(system) == [:first]

      :ok = :sys.suspend(system.store)
      assert notes(system) == [:first]
      :ok = :sys.resume(system.store)
    end

    test "an event of a different target in a listener calls the listeners of that target" do
      test = self()
      system = start_runner()
      other = Web.EventTarget.new()
      Web.EventTarget.add_event_listener(other, "other", fn _event -> send(test, :other) end)

      add(system, "made", fn _event ->
        send(test, :first)
        Web.EventTarget.dispatch_event(other, Web.Event.new("other"))
      end)

      _last = add_note(system, :last)
      assert notes(system) == [:first, :other, :last]
      assert notes(system) == [:first, :other, :last]
    end

    test "the process takes each other message, and stops after the event that it does" do
      system = start_runner()
      runner = system.runner
      monitor = Process.monitor(runner)
      store_monitor = Signals.monitor(system.store)

      send(runner, :unexpected)
      _state = :sys.get_state(runner)
      assert {:messages, []} = Process.info(runner, :messages)

      Process.unlink(runner)
      :ok = Runner.stop(runner, system.gate)
      assert_receive {:DOWN, ^monitor, :process, ^runner, :normal}
      # The store stops with the listener process.
      assert_receive {:DOWN, ^store_monitor, :process, _store, :normal}
    end
  end

  describe "the store of a port or a channel" do
    test "a listener stays when the process that added it stops" do
      test = self()
      system = start_runner()

      {adder, monitor} =
        spawn_monitor(fn -> add(system, "x", fn -> send(test, :called) end) end)

      assert_receive {:DOWN, ^monitor, :process, ^adder, :normal}

      assert Dispatch.dispatch(
               %Target{},
               Web.Event.new("x"),
               system.store
             )

      assert_received :called
    end

    test "the abort of the signal removes the listener, also after the adder stopped" do
      test = self()
      system = start_runner()
      controller = Web.AbortController.new()

      {adder, monitor} =
        spawn_monitor(fn ->
          add(system, "x", fn -> send(test, :called) end, %{signal: controller.signal})
        end)

      assert_receive {:DOWN, ^monitor, :process, ^adder, :normal}
      :ok = Web.AbortController.abort(controller)

      assert Dispatch.dispatch(
               %Target{},
               Web.Event.new("x"),
               system.store
             )

      refute_received :called
      assert Listeners.entries(:sys.get_state(system.store).listeners) == []
    end

    test "a signal that aborts after the check of the add removes the listener" do
      system = start_runner()
      signal = Signals.aborts_in_add(:aborted)

      add(system, "x", fn -> :ok end, %{signal: signal})
      assert Listeners.entries(:sys.get_state(system.store).listeners) == []

      # A second add of the same listener is not added again, and adds no
      # abort algorithm.
      system = start_runner()
      controller = Web.AbortController.new()
      callback = fn -> :ok end
      add(system, "x", callback, %{signal: controller.signal})
      add(system, "x", callback, %{signal: controller.signal})
      assert [_listener] = Listeners.entries(:sys.get_state(system.store).listeners)
      algorithms = LazyProcess.state(controller.signal).algorithms
      assert [_algorithm] = :gb_trees.values(algorithms)
    end

    # An adder that stops in the add: the signal aborts after the add of
    # the algorithm, and the adder stops before its read of the signal after
    # the add. The store reads the signal at the add, and adds no listener.
    test "a signal that aborts in the add of an adder that stops adds no listener" do
      system = start_runner()
      signal = Signals.aborts_in_add(:ok)
      add? = &match?({:"$gen_call", _from, {:listeners, {:add, "x", _, _, _}}}, &1)

      # The store gets the add while it does not run: the adder waits for
      # the answer, and stops before it.
      :ok = :sys.suspend(system.store)

      {adder, monitor} =
        Signals.after_message(system.store, add?, fn ->
          spawn_monitor(fn -> add(system, "x", fn -> :ok end, %{signal: signal}) end)
        end)

      Process.exit(adder, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^adder, :killed}
      :ok = :sys.resume(system.store)
      assert Listeners.entries(:sys.get_state(system.store).listeners) == []
    end
  end

  describe "the store of the calling process" do
    test "a request to a process that keeps no listeners gives the default" do
      assert Store.request(self(), {:get_handler, "x"}, :none) == :none
    end

    test "a process keeps its listeners, and dispatches with no message" do
      test = self()

      task =
        Task.async(fn ->
          :ok = Store.start_local()
          :ok = Web.EventTarget.__add__(self(), "x", fn -> send(test, {:called, self()}) end, %{})
          assert Dispatch.dispatch(%Target{}, Web.Event.new("x"), self())
          {:messages, messages} = Process.info(self(), :messages)
          messages
        end)

      assert Task.await(task) == []
      assert_received {:called, pid}
      assert pid == task.pid
    end
  end

  test "two functions with different values are two callbacks" do
    test = self()
    make = fn value -> fn -> send(test, value) end end

    target =
      Web.EventTarget.new()
      |> Web.EventTarget.add_event_listener("tick", make.(1))
      |> Web.EventTarget.add_event_listener("tick", make.(2))
      # The same function with the same value is the same callback.
      |> Web.EventTarget.add_event_listener("tick", make.(2))
      |> Web.EventTarget.remove_event_listener("tick", make.(1))

    assert {^target, true} = Web.EventTarget.dispatch_event(target, Web.Event.new("tick"))
    assert_received 2
    refute_received 2
    refute_received 1
  end
end
