defmodule Web.TLA.MemoryPipeConformanceTest do
  # Compares a real pipe with no process (`Web.ReadableStream.pipe_through/3`
  # with a source in memory) with the specification `tla/MemoryPipe.tla`.
  #
  # The writes and the close of the sink wait for the commands of the test.
  # The test does each command of a random list on the real streams and on
  # the specification. The steps of the pipe have no command: the real
  # stream does them before its next message, and the test does them in the
  # specification. Then the two states must be the same: the cell of the
  # source, the state and the lock of the destination, and the chunks that
  # the sink got.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.LazyStream
  alias Web.ReadableStream
  alias Web.Test.Poll
  alias Web.Test.SpecModel
  alias Web.WritableStream
  alias Web.WritableStreamDefaultController, as: Controller
  alias Web.WritableStreamDefaultWriter, as: Writer

  # Each command, and its action of the specification.
  @actions %{
    pipe: "PipeStart",
    copy_read: "CopyRead",
    lock: "WriterLock",
    release: "WriterRelease",
    other_event: "OtherEvent",
    done: "WriteDone",
    fail: "WriteFails",
    error: "Error",
    close: "CloseDone",
    close_fails: "CloseFails"
  }

  defp command do
    frequency([
      {5, constant(:pipe)},
      {8, constant(:done)},
      {4, constant(:close)},
      {1, member_of([:copy_read, :lock, :release, :other_event, :fail, :error, :close_fails])}
    ])
  end

  property "the pipe does each step as the specification permits" do
    check all(
            count <- integer(0..3),
            commands <- list_of(command(), min_length: 4, max_length: 16),
            max_runs: 200
          ) do
      run_commands(count, commands)
    end
  end

  # The random lists do not often give these lists.
  test "the pipe does the steps of known lists of commands as the specification permits" do
    for commands <- [
          [:pipe, :done, :done, :close],
          [:pipe, :done, :done, :close_fails],
          [:pipe, :done, :fail],
          [:pipe, :error, :done],
          [:pipe, :error, :fail],
          [:pipe, :copy_read, :lock, :other_event, :done, :lock, :done, :lock, :close, :lock],
          [:error, :pipe],
          [:copy_read, :pipe, :lock, :release],
          [:lock, :pipe, :release, :copy_read]
        ] do
      run_commands(2, commands)
    end
  end

  defp run_commands(count, commands) do
    model = SpecModel.start("MemoryPipe", {"Count = 2", "Count = #{count}"})
    system = start_system(count)
    compare(model, system)

    {_model, system} =
      Enum.reduce(commands, {model, system}, fn command, {model, system} ->
        action = Map.fetch!(@actions, command)

        # A command that the specification does not permit now has no effect.
        if SpecModel.enabled?(model, action) do
          system = run(command, system)
          model = model |> SpecModel.step!(action) |> SpecModel.settle([{"Step", []}])
          {model, compare(model, system)}
        else
          {model, system}
        end
      end)

    Web.Stream.stop(system.destination.controller_pid)
  end

  # ---------------------------------------------------------------------------
  # The real streams
  # ---------------------------------------------------------------------------

  defp start_system(count) do
    test = self()
    ref = make_ref()
    # The functions run in the worker of the stream, and wait there.
    gate = fn message ->
      send(test, {ref, self(), message})

      receive do
        {^ref, :done} -> :ok
        {^ref, :fail} -> raise "the sink failed"
      end
    end

    destination =
      WritableStream.new(%{
        start: fn controller -> send(test, {ref, controller}) end,
        write: fn chunk, _controller -> gate.({:write, chunk}) end,
        close: fn _controller -> gate.(:close) end
      })

    assert_received {^ref, controller}

    %{
      ref: ref,
      source: ReadableStream.from(Enum.to_list(1..count//1)),
      destination: destination,
      controller: controller,
      writer: nil,
      callback: nil,
      written: []
    }
  end

  defp run(:pipe, %{source: %{lazy: lazy}, destination: destination} = system) do
    Web.Stream.pipe_from_memory(destination.controller_pid, lazy)
    system
  end

  defp run(:copy_read, system) do
    assert LazyStream.claim(system.source.lazy, :locked) == :ok
    system
  end

  defp run(:lock, system), do: %{system | writer: WritableStream.get_writer(system.destination)}

  defp run(:release, system) do
    :ok = Writer.release_lock(system.writer)
    %{system | writer: nil}
  end

  defp run(:other_event, system) do
    %{} = WritableStream.__get_slots__(system.destination.controller_pid)
    system
  end

  defp run(:error, system) do
    Controller.error(system.controller, :sink_error)
    system
  end

  defp run(command, system) do
    result = if command in [:done, :close], do: :done, else: :fail
    {worker, message} = system.callback
    send(worker, {system.ref, result})
    written = if command == :done, do: [elem(message, 1) | system.written], else: system.written
    %{system | callback: nil, written: written}
  end

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  # The sink sends each call of its functions. The state of the stream after
  # the end of a function comes a short time later.
  defp compare(model, system) do
    system = callback(system, SpecModel.get(model, "flight"), SpecModel.get(model, "dest"))
    expected = expected(model)
    Poll.eventually(fn -> actual(system) == expected end)
    assert Enum.reverse(system.written) == SpecModel.get(model, "written")
    system
  end

  # The function of the sink that must run now, with its chunk.
  defp callback(%{callback: nil, ref: ref} = system, [chunk], _dest) do
    assert_receive {^ref, worker, {:write, ^chunk}}, 5_000
    %{system | callback: {worker, {:write, chunk}}}
  end

  defp callback(%{callback: nil, ref: ref} = system, [], "closing") do
    assert_receive {^ref, worker, :close}, 5_000
    %{system | callback: {worker, :close}}
  end

  defp callback(system, _flight, _dest), do: system

  defp expected(model) do
    pipe = SpecModel.get(model, "pipe")
    lock = SpecModel.get(model, "lock")

    %{
      cell: SpecModel.get(model, "cell"),
      dest: SpecModel.get(model, "dest"),
      locked: lock != "free",
      pipe: pipe == "on"
    }
  end

  defp actual(system) do
    slots = WritableStream.__get_slots__(system.destination.controller_pid)

    %{
      cell: system.source.lazy |> LazyStream.state() |> to_string(),
      dest: to_string(slots.state),
      locked: WritableStream.locked?(system.destination),
      pipe: slots.memory_pipe != nil
    }
  end
end
