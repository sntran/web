defmodule Web.TLA.EnqueueSizeConformanceTest do
  # Compares the enqueue of a real `Web.ReadableStream` with a size function
  # with the specification `tla/EnqueueSize.tla`.
  #
  # The process P enqueues the chunk "a". Its size function does the
  # commands of the test, and then gives the size, or P stops. While it
  # runs, the test makes a tee, or P reads with a reader of the user. Then
  # the test enqueues the chunk "b" and closes the stream. The test does the
  # same actions on the specification, and compares the chunks that the
  # reader gets with the chunks of the specification.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web, only: [await: 1]

  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultController, as: Controller
  alias Web.ReadableStreamDefaultReader, as: Reader
  alias Web.Test.SpecModel

  property "the chunks of the reader are the chunks of the specification" do
    check all(
            kind <- member_of(["tee", "user"]),
            start <- member_of([[], ["x"]]),
            finish <- member_of([:return, :stop, :stop_early]),
            max_runs: 60
          ) do
      # A reader of the user is a reader of P: the test does not stop P
      # after its read.
      finish = if kind == "user" and finish == :stop, do: :return, else: finish
      run(kind, start, finish)
    end
  end

  defp run(kind, start, finish) do
    model = SpecModel.start("EnqueueSize") |> SpecModel.step!("Setup", [kind, start])
    {stream, controller} = readable()
    for chunk <- start, do: :ok = Controller.enqueue(controller, chunk)

    test = self()

    sizer =
      spawn(fn ->
        send(test, {:enqueued, Controller.enqueue(controller, "a")})
        receive do: (:exit -> :ok)
      end)

    assert_receive {:sizing, ^sizer}
    model = model |> SpecModel.step!("Enqueue") |> SpecModel.step!("Handle")

    try do
      {model, reader} =
        if finish == :stop_early do
          Process.exit(sizer, :kill)
          {SpecModel.step!(model, "Stop"), nil}
        else
          {model, reader} = make_reader(kind, model, stream, sizer)
          {finish(finish, model, sizer), reader}
        end

      model = model |> handle_all() |> SpecModel.step!("Later") |> handle_all()
      :ok = Controller.enqueue(controller, "b")
      Controller.close(controller)

      assert real_chunks(reader, stream) == model_chunks(model)
    after
      send(sizer, :exit)
    end
  end

  # The size of "a" does the commands of the test. The other chunks have the
  # size 1.
  defp readable do
    test = self()
    size = fn chunk -> if chunk == "a", do: size(test), else: 1 end
    stream = ReadableStream.new(%{start: fn c -> send(test, {:controller, c}) end}, size: size)
    assert_receive {:controller, controller}
    {stream, controller}
  end

  defp size(test) do
    send(test, {:sizing, self()})
    commands()
  end

  defp commands do
    receive do
      {:run, fun, ref, from} ->
        send(from, {ref, fun.()})
        commands()

      :return ->
        1
    end
  end

  # P does `fun` in its size function, and gives the result.
  defp run_in(sizer, fun) do
    ref = make_ref()
    send(sizer, {:run, fun, ref, self()})
    assert_receive {^ref, result}
    result
  end

  # The test makes the tee: thus the tee does not stop with P. The size
  # function of a tee waits for the first chunk of a branch when the queue
  # had a chunk.
  defp make_reader("tee", model, stream, sizer) do
    trace_receive(stream)
    [left, _right] = branches = ReadableStream.tee(stream)
    assert_receive_read(stream)
    model = Enum.reduce(["MakeReader", "TeeReads", "Handle"], model, &SpecModel.step!(&2, &1))

    if SpecModel.get(model, "start") != [],
      do: assert(run_in(sizer, fn -> Enum.take(left, 1) end) == ["x"])

    {model, {:tee, branches}}
  end

  # P reads with a reader of the user: P sends the read itself.
  defp make_reader("user", model, stream, sizer) do
    reader = ReadableStream.get_reader(stream)
    read = run_in(sizer, fn -> Reader.read(reader) end)
    model = model |> SpecModel.step!("MakeReader") |> SpecModel.step!("Handle")
    {model, {:user, reader, read}}
  end

  defp finish(:return, model, sizer) do
    send(sizer, :return)
    assert_receive {:enqueued, :ok}
    SpecModel.step!(model, "Sized")
  end

  defp finish(:stop, model, sizer) do
    Process.exit(sizer, :kill)
    model = SpecModel.step!(model, "Stop")
    if SpecModel.enabled?(model, "Down"), do: SpecModel.step!(model, "Down"), else: model
  end

  defp handle_all(model), do: SpecModel.settle(model, [{"Handle", []}])

  # The chunk that the reader got, and then the chunks of the stream. The
  # size function took the first chunk of the left branch of a tee that
  # found a chunk: the right branch has each chunk.
  defp real_chunks({:tee, [_left, right]}, _stream), do: to_list(right)

  defp real_chunks({:user, reader, read}, stream) do
    %{value: chunk, done: false} = await(read)
    Reader.release_lock(reader)
    [chunk | to_list(stream)]
  end

  defp real_chunks(nil, stream), do: {:no_reader, to_list(stream)}

  defp model_chunks(model) do
    case SpecModel.get(model, "got") do
      "none" -> {:no_reader, SpecModel.get(model, "queue")}
      chunk -> [chunk | SpecModel.get(model, "queue")]
    end
  end

  # The chunks of a stream. A stream that does not end fails the test.
  defp to_list(stream) do
    task = Task.async(fn -> Enum.to_list(stream) end)

    case Task.yield(task, 5_000) || Task.shutdown(task) do
      {:ok, chunks} -> chunks
      nil -> flunk("The stream did not end.")
    end
  end

  # The calling process gets a message for each message that the stream
  # gets.
  defp trace_receive(stream), do: 1 = :erlang.trace(stream.controller_pid, true, [:receive])

  # Waits until the stream gets a read of an algorithm of the library.
  defp assert_receive_read(stream) do
    pid = stream.controller_pid
    assert_receive {:trace, ^pid, :receive, {:"$gen_call", _from, {:read, _reader}}}
    :erlang.trace(pid, false, [:receive])
  end
end
