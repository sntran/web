defmodule Web.TLA.AbortPromiseConformanceTest do
  # Compares the promises of the public aborts of a real
  # `Web.WritableStream` with the specification `tla/AbortPromise.tla`.
  #
  # The callers "c1" and "c2" abort the stream one after the other, each in
  # its own process. A stream with a signal has a listener. The listener
  # does nothing, or it aborts the stream again (the caller "l") in the
  # process of the listener or in a process that the listener waits for, or
  # it stops the process of the caller "c2". A process of this library can
  # abort the stream before the callers or after the first caller. The
  # function `start` of the sink is complete at the start, or after the
  # first caller, or never. The test does the same actions on the
  # specification, and compares the promises: two callers give the same
  # promise in the specification when they give the same promise in the
  # real system, and "ok" is a promise that no other caller gives.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web, only: [await: 1]

  alias Web.EventTarget
  alias Web.Test.Signals
  alias Web.Test.SpecModel
  alias Web.WritableStream
  alias Web.WritableStreamDefaultController, as: Controller
  alias Web.WritableStreamDefaultWriter, as: Writer

  property "the promises of the aborts are the promises of the specification" do
    check all(
            signal <- member_of(["yes", "no"]),
            listener <- member_of([:none, :same, :other, :stop]),
            callers <- member_of([["c1"], ["c1", "c2"], ["c2", "c1"]]),
            start <- member_of([:first, :between, :never]),
            library <- member_of([:none, :before, :between]),
            max_runs: 100
          ) do
      run(signal, listener(signal, listener, callers, library), callers, start, library)
    end
  end

  # A stream with no signal has no listener. Only the caller "c2" can stop
  # in the listener. After an abort of this library, a new process runs the
  # listener: the specification does not have that caller.
  defp listener("no", _listener, _callers, _library), do: :none
  defp listener(_signal, :stop, [first | _callers], _library) when first != "c2", do: :none

  defp listener(_signal, listener, _callers, library)
       when listener in [:same, :other] and library != :none,
       do: :none

  defp listener(_signal, listener, _callers, _library), do: listener

  defp run(signal, listener, callers, start, library) do
    model = SpecModel.start("AbortPromise") |> SpecModel.step!("Setup", [signal])
    {stream, resolve} = stream(signal, listener)
    model = if start == :first, do: start(model, stream, resolve), else: model
    model = if library == :before, do: library_abort(model, stream), else: model

    try do
      {model, promises} =
        callers
        |> Enum.with_index()
        |> Enum.reduce({model, %{}}, fn {caller, index}, {model, promises} ->
          {model, promises} = abort(model, stream, caller, listener, promises)
          model = if index == 0, do: between(model, stream, resolve, start, library), else: model
          {model, promises}
        end)

      compare(SpecModel.get(model, "result"), promises)
    after
      for pid <- Process.get(:processes, []), do: Process.exit(pid, :kill)
      Process.delete(:processes)
    end
  end

  defp between(model, stream, resolve, start, library) do
    model = if start == :between, do: start(model, stream, resolve), else: model
    if library == :between, do: library_abort(model, stream), else: model
  end

  # The stream, and the function that resolves the promise of its `start`.
  defp stream(signal, listener) do
    test = self()
    {gate, resolve, _reject} = Web.Promise.with_resolvers()

    start = fn controller ->
      send(test, {:controller, controller})
      gate
    end

    stream = WritableStream.new(%{start: start, write: fn _chunk, _controller -> :ok end})
    assert_receive {:controller, controller}

    if signal == "yes" and listener != :none do
      signal = Controller.signal(controller)
      EventTarget.add_event_listener(signal, "abort", fn -> listen(stream, listener, test) end)
    end

    {stream, resolve}
  end

  defp listen(stream, :same, test), do: send(test, {:listener, WritableStream.abort(stream, :l)})

  defp listen(stream, :other, test) do
    listener = self()
    pid = keep(fn -> send(listener, {:inner, WritableStream.abort(stream, :l)}) end)
    send(test, {:process, pid})
    receive do: ({:inner, promise} -> send(test, {:listener, promise}))
  end

  defp listen(_stream, :stop, _test), do: Signals.kill_self()

  # The settle steps of the specification for the listener of the test.
  defp settle(model, listener) do
    listen = if listener in [:same, :other], do: [{"Listen", []}], else: []

    actions =
      [{"Handle", []}] ++
        listen ++
        for c <- ["c1", "c2", "l"], action <- ["Signaled", "AfterListeners"], do: {action, [c]}

    SpecModel.settle(model, actions)
  end

  # The caller aborts in its own process, and keeps its promises until the
  # end of the test. The caller "c2" can open the window, and stop in the
  # listener.
  defp abort(model, stream, caller, listener, promises) do
    model = SpecModel.step!(model, "Ask", [caller])
    first = SpecModel.settle(model, [{"Handle", []}])

    if listener == :stop and SpecModel.get(first, "pc")[caller] == "listeners" do
      stop(stream, caller)
      model = first |> SpecModel.step!("Stop") |> SpecModel.settle([{"Handle", []}])
      {model, promises}
    else
      test = self()
      pid = keep(fn -> send(test, {:aborted, caller, WritableStream.abort(stream, caller)}) end)
      track(pid)
      assert_receive {:aborted, ^caller, promise}
      {settle(model, listener), promises |> Map.put(caller, promise) |> receive_listener()}
    end
  end

  # The caller stops in the listener. The test waits until the stream
  # handled the stop: the stream handles a usual message after it.
  defp stop(stream, caller) do
    pid = stream.controller_pid
    trace_receive(pid)
    stopped = spawn(fn -> WritableStream.abort(stream, caller) end)
    assert_receive {:trace, ^pid, :receive, {:DOWN, _ref, :process, ^stopped, :killed}}
    :erlang.trace(pid, false, [:receive])
    _state = :sys.get_state(pid)
  end

  # A process of this library aborts the stream, as the abort of a pipe
  # does. The test waits until the stream gets the abort, a priority
  # message: the stream handles it before the later aborts.
  defp library_abort(model, stream) do
    pid = stream.controller_pid
    trace_receive(pid)
    library = spawn(fn -> Web.Stream.terminate_and_wait(pid, :abort, :library) end)
    track(library)

    assert_receive {:trace, ^pid, :receive,
                    {:"$gen_call", _from,
                     {:"$web_fenced", ^library, _fence, {:terminate, :abort, :library}}}}

    :erlang.trace(pid, false, [:receive])
    model |> SpecModel.step!("Library") |> SpecModel.settle([{"Handle", []}])
  end

  defp trace_receive(pid), do: 1 = :erlang.trace(pid, true, [:receive])

  defp receive_listener(promises) do
    receive do
      {:process, pid} -> track(pid)
    after
      0 -> :ok
    end

    receive do
      {:listener, promise} -> Map.put(promises, "l", promise)
    after
      0 -> promises
    end
  end

  defp keep(fun) do
    spawn(fn ->
      fun.()
      receive do: (:exit -> :ok)
    end)
  end

  defp track(pid), do: Process.put(:processes, [pid | Process.get(:processes, [])])

  # The end of start. With an abort request, the stream is errored after
  # the start. With no request, a write is complete after the start.
  defp start(model, stream, resolve) do
    resolve.(:ok)
    writer = WritableStream.get_writer(stream)

    if SpecModel.get(model, "request") do
      _reason = catch_exit(await(Writer.closed(writer)))
    else
      assert await(Writer.write(writer, "a")) == :ok
    end

    Writer.release_lock(writer)
    SpecModel.step!(model, "Start")
  end

  # Two callers give the same promise in the specification when they give
  # the same promise in the real system.
  defp compare(results, promises) do
    given = for {caller, result} <- results, result != "none", do: caller
    assert Enum.sort(Map.keys(promises)) == Enum.sort(given)

    for {caller, promise} <- promises, do: compare(results[caller], caller, promise, promises)

    for {a, pa} <- promises, {b, pb} <- promises, a < b, pa.pid != nil and pa == pb do
      assert results[a] == results[b]
    end
  end

  # "ok" is a promise that no other caller gives.
  defp compare("ok", caller, promise, promises) do
    assert await(promise) == :ok
    made = for {other, made} <- promises, other != caller, made.pid != nil, do: made
    refute promise in made
  end

  defp compare(maker, _caller, promise, promises), do: assert(promise == promises[maker])
end
