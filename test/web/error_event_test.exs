defmodule Web.ErrorEventTest do
  # The steps "report an exception" of the HTML Standard: `Web.report_error/1`,
  # a listener that fails, and the events `Web.ErrorEvent` and
  # `Web.PromiseRejectionEvent`. With no host, a report goes to `Logger`;
  # with a host, the host fires the event at its global object.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import ExUnit.CaptureLog

  alias Web.ErrorEvent
  alias Web.Event
  alias Web.EventTarget
  alias Web.Internal.EventLoop
  alias Web.Internal.EventTarget.Dispatch
  alias Web.PromiseRejectionEvent
  alias Web.Test.ReportForwarder

  doctest Web.ErrorEvent
  doctest Web.PromiseRejectionEvent

  setup do
    id = ReportForwarder.attach(self())
    on_exit(fn -> ReportForwarder.detach(id) end)
    :ok
  end

  describe "ErrorEvent.new/2" do
    test "has the defaults of ErrorEventInit" do
      event = ErrorEvent.new("error")

      assert %ErrorEvent{type: "error", message: "", filename: "", lineno: 0, colno: 0} = event
      assert %ErrorEvent{error: nil, is_trusted: false, bubbles: false, cancelable: false} = event
      assert Event.event_phase(event) == 0
    end

    test "takes the members of ErrorEventInit" do
      error = %RuntimeError{message: "boom"}

      event =
        ErrorEvent.new(:failure,
          message: "boom",
          filename: <<"a", 0xFF, "b.exs">>,
          lineno: 4_294_967_297,
          colno: -2.7,
          error: error,
          cancelable: true
        )

      assert %ErrorEvent{type: "failure", message: "boom", filename: "a�b.exs"} = event
      assert %ErrorEvent{lineno: 1, colno: 4_294_967_294, error: ^error} = event
      assert event.cancelable
    end

    test "raises TypeError for a member of a wrong type" do
      assert_raise Web.TypeError, ~r/message must be a string/, fn ->
        ErrorEvent.new("error", message: :boom)
      end

      assert_raise Web.TypeError, ~r/filename must be a string/, fn ->
        ErrorEvent.new("error", filename: nil)
      end

      assert_raise Web.TypeError, ~r/lineno must be a number/, fn ->
        ErrorEvent.new("error", lineno: "7")
      end
    end

    property "a line and a column become an unsigned long" do
      check all(number <- one_of([integer(), float(min: -1.0e12, max: 1.0e12)])) do
        event = ErrorEvent.new("error", lineno: number, colno: number)
        expected = number |> trunc() |> Integer.mod(4_294_967_296)
        assert {event.lineno, event.colno} == {expected, expected}
      end
    end

    test "a target dispatches it" do
      test = self()
      target = EventTarget.new()

      EventTarget.add_event_listener(target, "error", fn event ->
        send(test, {:listener, event.message, event.error, event.target == target})
      end)

      event = ErrorEvent.new("error", message: "m", error: 1)
      assert {^target, true} = EventTarget.dispatch_event(target, event)

      assert_received {:listener, "m", 1, true}
    end
  end

  describe "PromiseRejectionEvent.new/2" do
    test "takes the members of PromiseRejectionEventInit" do
      promise = Web.Promise.resolve(1)
      event = PromiseRejectionEvent.new("unhandledrejection", promise: promise, reason: :no)

      assert %PromiseRejectionEvent{type: "unhandledrejection", promise: ^promise} = event
      assert %PromiseRejectionEvent{reason: :no, is_trusted: false} = event
    end

    test "the member promise is required" do
      assert_raise Web.TypeError, ~r/promise of PromiseRejectionEventInit is required/, fn ->
        PromiseRejectionEvent.new("unhandledrejection", reason: :no)
      end
    end
  end

  describe "report_error/1 with no host" do
    test "writes an exception to Logger, with the event and crash_reason" do
      error = %RuntimeError{message: "boom #{inspect(make_ref())}"}

      log =
        capture_log(fn ->
          line = __ENV__.line + 1
          assert Web.report_error(error) == :ok
          send(self(), {:line, line})
          assert_received {:report, %ErrorEvent{error: ^error} = event, meta}
          assert_received {:line, ^line}

          assert %ErrorEvent{type: "error", is_trusted: true, cancelable: true} = event
          assert event.message == "(RuntimeError) " <> error.message
          assert event.filename == Path.relative_to_cwd(__ENV__.file)
          assert event.lineno == line
          assert event.colno == 0
          assert meta.pid == self()
          assert {^error, [{__MODULE__, _function, _arity, _location} | _]} = meta.crash_reason
        end)

      assert log =~ "[error] Code reported an exception."
      assert log =~ "** (RuntimeError) " <> error.message
    end

    test "writes a value that is not an exception as a throw" do
      value = {:not_an_exception, make_ref()}

      log =
        capture_log(fn ->
          :ok = Web.report_error(value)
          assert_received {:report, %ErrorEvent{error: ^value} = event, meta}
          assert event.message == "(throw) " <> inspect(value)
          assert {{:nocatch, ^value}, [_frame | _frames]} = meta.crash_reason
        end)

      assert log =~ "** (throw) " <> inspect(value)
    end
  end

  describe "report_error/2" do
    # A function with a known place, for the first frame of a stacktrace.
    defp fail(error), do: raise(error)
    @fail_line __ENV__.line - 1

    defp caught(fun) do
      fun.()
    rescue
      error -> {error, __STACKTRACE__}
    end

    test "with a stacktrace, the report has the place of the error" do
      error = %RuntimeError{message: "boom #{inspect(make_ref())}"}
      {^error, stacktrace} = caught(fn -> fail(error) end)

      log =
        capture_log(fn ->
          assert Web.report_error(error, stacktrace) == :ok
          assert_received {:report, %ErrorEvent{error: ^error} = event, meta}
          assert event.message == "(RuntimeError) " <> error.message
          assert event.filename == Path.relative_to_cwd(__ENV__.file)
          assert event.lineno == @fail_line
          assert meta.crash_reason == {error, stacktrace}
        end)

      assert log =~ "[error] Code reported an exception."
      assert log =~ Exception.format(:error, error, stacktrace)
      assert log =~ "error_event_test.exs:#{@fail_line}: "
    end

    test "a frame with no file is not the place, and an empty stacktrace has none" do
      value = {:reported, make_ref()}

      # The first frame is a built-in function of Erlang.
      {%ArgumentError{}, stacktrace} =
        caught(fn -> :erlang.binary_to_atom(Process.get(:none, 1)) end)

      assert [{:erlang, _function, _arguments, _location} | _frames] = stacktrace

      capture_log(fn ->
        :ok = Web.report_error(value, stacktrace)
        assert_received {:report, %ErrorEvent{error: ^value} = event, meta}
        assert event.message == "(throw) " <> inspect(value)
        assert event.filename == Path.relative_to_cwd(__ENV__.file)
        assert event.lineno > 0
        assert meta.crash_reason == {{:nocatch, value}, stacktrace}

        :ok = Web.report_error(value, [])
        assert_received {:report, %ErrorEvent{error: ^value} = event, meta}
        assert {event.filename, event.lineno} == {"", 0}
        assert meta.crash_reason == {{:nocatch, value}, []}
      end)
    end

    test "keeps each frame of the stacktrace, also a frame of the library" do
      value = {:reported, make_ref()}
      stacktrace = [{Web, :atob, 1, [file: ~c"lib/web.ex", line: 7]}, {Process, :info, 2, []}]

      capture_log(fn ->
        :ok = Web.report_error(value, stacktrace)
        assert_received {:report, %ErrorEvent{error: ^value} = event, meta}
        assert {event.filename, event.lineno} == {"lib/web.ex", 7}
        assert meta.crash_reason == {{:nocatch, value}, stacktrace}
      end)
    end

    test "with nil, the report has the place of the call" do
      value = {:reported, make_ref()}

      capture_log(fn ->
        line = __ENV__.line + 1
        :ok = Web.report_error(value, nil)
        assert_received {:report, %ErrorEvent{error: ^value, lineno: ^line}, _meta}
      end)
    end

    test "a stacktrace that is not a list is an error" do
      [stacktrace] = Enum.shuffle([:not_a_stacktrace])
      assert_raise FunctionClauseError, fn -> Web.report_error(:value, stacktrace) end
    end

    test "with a host, the event has the place of the error" do
      test = self()
      :ok = EventLoop.enter(self(), fn event -> send(test, {:fired, event}) end)
      {error, stacktrace} = caught(fn -> fail(%RuntimeError{message: "boom"}) end)

      assert Web.report_error(error, stacktrace) == :ok
      assert_received {:fired, %ErrorEvent{error: ^error, lineno: @fail_line} = event}
      assert event.filename == Path.relative_to_cwd(__ENV__.file)
    end

    test "use Web imports it with one and with two arguments" do
      value = {:reported, make_ref()}

      capture_log(fn ->
        assert {:ok, _binding} =
                 {:ok,
                  Code.eval_string(
                    "use Web; report_error(value); report_error(value, [])",
                    value: value
                  )}

        assert_received {:report, %ErrorEvent{error: ^value}, _meta}
        assert_received {:report, %ErrorEvent{error: ^value, filename: ""}, _meta}
      end)
    end
  end

  describe "a listener that fails" do
    test "is reported, and the other listeners run" do
      test = self()
      target = EventTarget.new()
      ref = make_ref()

      EventTarget.add_event_listener(target, "ping", fn _event ->
        raise "listener #{inspect(ref)}"
      end)

      EventTarget.add_event_listener(target, "ping", fn _event -> throw({:thrown, ref}) end)
      EventTarget.add_event_listener(target, "ping", fn _event -> exit({:exit, ref}) end)
      EventTarget.add_event_listener(target, "ping", fn _event -> send(test, :last) end)

      log =
        capture_log(fn ->
          assert {^target, true} = EventTarget.dispatch_event(target, Event.new("ping"))
          assert_received :last

          message = "listener #{inspect(ref)}"

          assert_received {:report, %ErrorEvent{error: %RuntimeError{message: ^message} = error},
                           meta}

          assert {^error, [_frame | _frames]} = meta.crash_reason

          assert_received {:report, %ErrorEvent{error: {:thrown, ^ref}}, meta}
          assert {{:nocatch, {:thrown, ^ref}}, _stacktrace} = meta.crash_reason

          assert_received {:report, %ErrorEvent{error: {:exit, ^ref}} = event, meta}
          assert event.message == "(exit) " <> inspect({:exit, ref})
          assert {{:exit, ^ref}, _stacktrace} = meta.crash_reason
        end)

      assert log =~ ~s(A listener of the event "ping" failed.)
    end

    test "has the location of the first frame with a file" do
      target = EventTarget.new()
      value = "not an atom #{inspect(make_ref())}"

      # A built-in function of Erlang fails: its frame has no file.
      listener = fn _event ->
        _atom = :erlang.binary_to_existing_atom(value)
        :ok
      end

      line = __ENV__.line - 4
      EventTarget.add_event_listener(target, "ping", listener)

      capture_log(fn ->
        assert {^target, true} = EventTarget.dispatch_event(target, Event.new("ping"))

        # The listener runs in the test process.
        test = self()
        assert_received {:report, %ErrorEvent{} = event, %{pid: ^test} = meta}
        assert {_error, [{:erlang, _function, [^value], _location} | _]} = meta.crash_reason
        assert event.filename == Path.relative_to_cwd(__ENV__.file)
        assert event.lineno == line
      end)
    end
  end

  describe "report_error/1 with a host" do
    # The test process is the event loop and the global object. The host
    # fires the event at its global object in the calling process.
    test "fires error at the global object before it returns, and writes no log" do
      test = self()
      global = EventTarget.new()

      EventTarget.add_event_listener(global, "error", fn event ->
        send(test, {:listener, self(), event})
        Event.prevent_default(event)
      end)

      fire = fn event -> Dispatch.dispatch(global, event, global.pid, trusted: true) end
      :ok = EventLoop.enter(self(), fire)
      error = {:reported, make_ref()}

      log =
        capture_log(fn ->
          assert Web.report_error(error) == :ok
          assert_received {:listener, ^test, %ErrorEvent{error: ^error} = event}
          assert event.is_trusted
          assert Event.default_prevented?(event)
          assert event.target == global
        end)

      refute_received {:report, %ErrorEvent{error: ^error}, _meta}
      refute log =~ inspect(error)
    end

    test "an exception of a listener of error goes to Logger" do
      test = self()
      global = EventTarget.new()
      ref = make_ref()

      EventTarget.add_event_listener(global, "error", fn event ->
        send(test, {:listener, event.error})
        Web.report_error({:inner, ref})
        raise "the listener #{inspect(ref)} failed"
      end)

      fire = fn event -> Dispatch.dispatch(global, event, global.pid, trusted: true) end
      :ok = EventLoop.enter(self(), fire)

      log =
        capture_log(fn ->
          assert Web.report_error({:outer, ref}) == :ok
          assert_received {:listener, {:outer, ^ref}}
          refute_received {:listener, _error}
          assert_received {:report, %ErrorEvent{error: {:inner, ^ref}}, _meta}
          message = "the listener #{inspect(ref)} failed"
          assert_received {:report, %ErrorEvent{error: %RuntimeError{message: ^message}}, _meta}
        end)

      assert log =~ "the listener #{inspect(ref)} failed"

      # The error reporting mode ends with the report.
      capture_log(fn ->
        assert Web.report_error({:again, ref}) == :ok
        assert_received {:listener, {:again, ^ref}}
      end)
    end

    test "a host with no fire gets the report in Logger" do
      :ok = EventLoop.enter(self())
      error = {:no_fire, make_ref()}

      capture_log(fn ->
        :ok = Web.report_error(error)
        assert_received {:report, %ErrorEvent{error: ^error}, _meta}
      end)
    end
  end
end
