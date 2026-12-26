defmodule Web.WritableStreamAbortPromiseTest do
  # WritableStreamAbort gives the promise of [[pendingAbortRequest]] to each
  # abort that comes while the request is pending. See "The abort of a
  # writable stream by a public function" in `Web.Stream`, and
  # `tla/AbortPromise.tla`.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web, only: [await: 1]

  alias Web.EventTarget
  alias Web.Test.Signals
  alias Web.WritableStream
  alias Web.WritableStreamDefaultController, as: Controller
  alias Web.WritableStreamDefaultWriter, as: Writer

  defp rejection(promise), do: catch_exit(await(promise))

  # A stream whose function `start` returns a promise that the test resolves
  # with the function `resolve`. Until then, an abort request is pending.
  defp unstarted(sink \\ %{}) do
    test = self()
    {start, resolve, _reject} = Web.Promise.with_resolvers()

    start = fn controller ->
      send(test, {:controller, controller})
      start
    end

    stream = WritableStream.new(Map.put(sink, :start, start))
    assert_receive {:controller, controller}
    {stream, controller, resolve}
  end

  # A stream with a writer, after the end of start: the write of the test
  # is complete after the start.
  defp started do
    test = self()
    start = fn controller -> send(test, {:controller, controller}) end
    stream = WritableStream.new(%{start: start, write: fn _chunk, _controller -> :ok end})
    assert_receive {:controller, controller}
    writer = WritableStream.get_writer(stream)
    assert await(Writer.write(writer, "a")) == :ok
    {controller, writer}
  end

  defp listen(controller, fun),
    do: EventTarget.add_event_listener(Controller.signal(controller), "abort", fun)

  describe "an abort while an abort request is pending" do
    # WPT `aborting.any.js`: "when calling abort() twice on the same stream,
    # both should give the same promise that fulfills with undefined".
    test "of the stream: the two aborts give the same promise" do
      {stream, _controller, resolve} = unstarted()
      abort = WritableStream.abort(stream, :e)
      assert WritableStream.abort(stream, :e) == abort

      resolve.(:ok)
      assert await(abort) == :ok
    end

    # WPT `aborting.any.js`: "WritableStream if sink's abort throws, the
    # promise returned by multiple writer.abort()s is the same and rejects".
    test "of a writer: the two aborts give the same promise" do
      {stream, _controller, resolve} = unstarted(%{abort: fn _reason -> throw(:error1) end})
      writer = WritableStream.get_writer(stream)
      abort = Writer.abort(writer, :e)
      assert Writer.abort(writer, :e) == abort

      resolve.(:ok)
      assert rejection(abort) == :error1
    end

    test "after the start: the request is complete, and the next abort gives a new promise" do
      {_controller, writer} = started()
      abort = Writer.abort(writer, :e)
      next = Writer.abort(writer, :e)
      assert next != abort
      assert await(abort) == :ok
      assert await(next) == :ok
    end

    test "of the stream while a writer has the lock: the abort rejects with its own promise" do
      {stream, _controller, resolve} = unstarted()
      writer = WritableStream.get_writer(stream)
      abort = Writer.abort(writer, :e)
      locked = WritableStream.abort(stream, :e)
      assert locked != abort
      assert %Web.TypeError{} = rejection(locked)

      resolve.(:ok)
      assert await(abort) == :ok
    end

    test "the caller stops the promise that it does not give" do
      {stream, _controller, resolve} = unstarted()
      abort = WritableStream.abort(stream, :e)

      trace_spawns()
      assert WritableStream.abort(stream, :e) == abort
      :erlang.trace(self(), false, [:procs])

      # The caller made one promise: its process stopped.
      assert_receive {:spawned, promise_pid}
      refute Process.alive?(promise_pid)

      resolve.(:ok)
      assert await(abort) == :ok
    end

    # The stream aborts with no caller when the caller stops in a listener
    # of the signal: that request has no promise.
    test "after the stop of the caller in a listener: the next aborts give one promise" do
      {stream, controller, resolve} = unstarted()
      pid = stream.controller_pid
      listen(controller, fn -> Signals.kill_self() end)

      trace_receive(pid)
      caller = spawn(fn -> WritableStream.abort(stream, :c) end)
      assert_receive {:trace, ^pid, :receive, {:DOWN, _ref, :process, ^caller, :killed}}
      :erlang.trace(pid, false, [:receive])
      # The stream handles a usual message after the stop of the caller.
      _state = :sys.get_state(pid)

      abort = WritableStream.abort(stream, :e)
      assert WritableStream.abort(stream, :e) == abort
      resolve.(:ok)
      assert await(abort) == :ok
    end
  end

  test "an abort of a stream that stopped gives its own promise" do
    stream = WritableStream.new(%{})
    pid = stream.controller_pid
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}

    task = Task.async(fn -> await(WritableStream.abort(stream, :e)) end)
    assert Task.yield(task, 5_000) == {:ok, :ok}
  end

  describe "an abort of a listener of the signal" do
    test "in the process of the caller: the caller gives the promise of the listener" do
      test = self()
      {stream, controller, resolve} = unstarted()
      listen(controller, fn -> send(test, {:listener, WritableStream.abort(stream, :l)}) end)

      abort = WritableStream.abort(stream, :e)
      assert_received {:listener, ^abort}

      resolve.(:ok)
      assert await(abort) == :ok
    end

    test "in a process that the caller waits for: the caller gives the promise of the listener" do
      test = self()
      {stream, controller, resolve} = unstarted()

      listen(controller, fn ->
        task = Task.async(fn -> WritableStream.abort(stream, :l) end)
        send(test, {:listener, Task.await(task)})
      end)

      abort = WritableStream.abort(stream, :e)
      assert_received {:listener, ^abort}

      resolve.(:ok)
      assert await(abort) == :ok
    end

    test "after the start: the request is complete, and the caller gives a new promise" do
      test = self()
      {controller, writer} = started()
      listen(controller, fn -> send(test, {:listener, Writer.abort(writer, :l)}) end)

      abort = Writer.abort(writer, :e)
      assert_received {:listener, listener}
      assert abort != listener
      assert await(abort) == :ok
      assert await(listener) == :ok
    end
  end

  # The test gets a message for each message that the stream gets.
  defp trace_receive(pid), do: 1 = :erlang.trace(pid, true, [:receive])

  # The test gets `{:spawned, pid}` for each process that it starts. A
  # process cannot trace itself, thus a process of the test forwards the
  # messages.
  defp trace_spawns do
    test = self()

    tracer = spawn_link(fn -> forward_spawns(test) end)
    1 = :erlang.trace(test, true, [:procs, {:tracer, tracer}])
  end

  defp forward_spawns(test) do
    receive do
      {:trace, ^test, :spawn, pid, _call} -> send(test, {:spawned, pid})
      _other -> :ok
    end

    forward_spawns(test)
  end

  property "aborts at the same time give one promise" do
    check all(
            count <- integer(2..5),
            signal? <- boolean(),
            started? <- boolean(),
            max_runs: 50
          ) do
      {stream, controller, resolve} = unstarted()
      if signal?, do: listen(controller, fn -> :ok end)
      if started?, do: start(stream, resolve)
      test = self()

      callers =
        for i <- 1..count do
          spawn_link(fn ->
            receive do: (:go -> send(test, {:aborted, i, WritableStream.abort(stream, i)}))
            receive do: (:never -> :ok)
          end)
        end

      Enum.each(callers, &send(&1, :go))

      promises =
        for i <- 1..count do
          assert_receive {:aborted, ^i, promise}
          promise
        end

      # The aborts give the promise of the abort request. After the start,
      # the request is complete at once: each abort gives a new promise.
      if started? do
        made = Enum.filter(promises, & &1.pid)
        assert Enum.uniq(made) == made
      else
        assert [_promise] = Enum.uniq(promises)
      end

      resolve.(:ok)
      for promise <- promises, do: assert(await(promise) == :ok)
      Enum.each(callers, &Process.unlink/1)
      Enum.each(callers, &Process.exit(&1, :kill))
    end
  end

  # The end of start. A write is complete after the start: then the stream
  # handled the end of start.
  defp start(stream, resolve) do
    resolve.(:ok)
    writer = WritableStream.get_writer(stream)
    assert await(Writer.write(writer, "a")) == :ok
    Writer.release_lock(writer)
  end
end
