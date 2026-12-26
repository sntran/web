defmodule Web.StreamWorkerTest do
  # The callbacks of a stream run in one worker process, and the internal
  # readers read the chunks in batches.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web, only: [await: 1]

  alias Web.AbortSignal
  alias Web.AsyncContext
  alias Web.Promise
  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultController
  alias Web.ReadableStreamDefaultReader
  alias Web.Test.Poll
  alias Web.TransformStream
  alias Web.TransformStreamDefaultController, as: Controller
  alias Web.WritableStream
  alias Web.WritableStreamDefaultController
  alias Web.WritableStreamDefaultWriter

  # A source that gives the integers from 1 to `count`, and tells the test
  # the process of each pull, and the desired size that the pull sees.
  defp counting_source(test, count) do
    counter = :counters.new(1, [])

    %{
      pull: fn controller ->
        :counters.add(counter, 1, 1)
        index = :counters.get(counter, 1)
        desired = ReadableStreamDefaultController.desired_size(controller)
        send(test, {:pull, self(), index, desired})

        if index <= count do
          ReadableStreamDefaultController.enqueue(controller, index)
        else
          ReadableStreamDefaultController.close(controller)
        end
      end
    }
  end

  defp pulls(acc \\ []) do
    receive do
      {:pull, pid, index, desired} -> pulls([{pid, index, desired} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "the worker" do
    test "runs each callback of a stream in one process" do
      stream = ReadableStream.new(counting_source(self(), 100))

      assert Enum.to_list(stream) == Enum.to_list(1..100)

      workers = pulls() |> Enum.map(fn {pid, _index, _demand} -> pid end) |> Enum.uniq()
      assert [worker] = workers
      refute worker == stream.controller_pid
      refute worker == self()
    end

    test "is killed at a cancel while a pull waits, and a new worker runs the cancel" do
      test = self()

      stream =
        ReadableStream.new(%{
          pull: fn _controller ->
            send(test, {:pull, self()})

            receive do
              :never -> :ok
            end
          end,
          cancel: fn reason -> send(test, {:cancel, self(), reason}) end
        })

      assert_receive {:pull, pull_worker}

      assert :ok = await(ReadableStream.cancel(stream, :stop))
      assert_receive {:cancel, cancel_worker, :stop}

      refute Process.alive?(pull_worker)
      refute cancel_worker == pull_worker
    end

    test "a callback that raises does not stop the stream process" do
      stream = ReadableStream.new(%{pull: fn _controller -> raise "the pull failed" end})

      error = assert_raise RuntimeError, fn -> Enum.to_list(stream) end
      assert error.message == "the pull failed"

      # The stream is errored, and its process answers.
      assert Process.alive?(stream.controller_pid)
      assert ReadableStream.__get_slots__(stream.controller_pid).state == :errored
    end

    test "a worker that stops during a callback makes the stream errored" do
      test = self()

      sink =
        WritableStream.new(%{
          write: fn _chunk, _controller ->
            send(test, {:write, self()})

            receive do
              :never -> :ok
            end
          end
        })

      writer = WritableStream.get_writer(sink)
      write = WritableStreamDefaultWriter.write(writer, "chunk")
      assert_receive {:write, worker}

      Process.exit(worker, :the_worker_stopped)

      assert catch_exit(await(write)) == :the_worker_stopped
      assert WritableStream.__get_slots__(sink.controller_pid).state == :errored
    end
  end

  # The Streams Standard clears the algorithms of a stream that is closed or
  # errored: their state can go away, also when a process has the stream.
  describe "the end of the callbacks" do
    # A callback that tells the test its process.
    defp in_worker(test, fun) do
      fn argument, controller ->
        send(test, {:worker, self()})
        fun.(argument, controller)
      end
    end

    # The process of the first callback, with a monitor.
    defp worker do
      assert_receive {:worker, worker}, 1_000
      {worker, Process.monitor(worker)}
    end

    defp transform(callbacks) do
      transform = Map.get(callbacks, :transform, &Controller.enqueue(&2, &1))
      stream = TransformStream.new(%{callbacks | transform: in_worker(self(), transform)})
      reader = ReadableStream.get_reader(stream.readable)
      writer = WritableStream.get_writer(stream.writable)
      {stream, reader, writer, quiet(WritableStreamDefaultWriter.write(writer, "a"))}
    end

    # A rejection has no report: this promise handles it.
    defp quiet(promise) do
      Promise.then(promise, & &1, & &1)
      promise
    end

    # The worker stopped, and the stream processes did not stop. The monitor
    # can come after the stop: then the reason is `:noproc`.
    defp assert_worker_stops({worker, monitor}, pids) do
      assert_receive {:DOWN, ^monitor, :process, ^worker, reason}, 1_000
      assert reason in [:shutdown, :noproc]
      for pid <- pids, do: assert(Process.alive?(pid))
    end

    defp pids(stream), do: [stream.readable.controller_pid, stream.writable.controller_pid]

    test "the worker of a transform stream stops after each end of the stream" do
      ends = [
        flush: fn _reader, writer -> WritableStreamDefaultWriter.close(writer) end,
        cancel: fn reader, _writer -> ReadableStreamDefaultReader.cancel(reader, :stop) end,
        abort: fn _reader, writer -> WritableStreamDefaultWriter.abort(writer, :stop) end
      ]

      for {_name, end_stream} <- ends do
        {stream, reader, writer, write} = transform(%{transform: &Controller.enqueue(&2, &1)})
        assert {:ok, %{value: "a"}} = ReadableStreamDefaultReader.read_now(reader)
        assert :ok = await(write)
        worker = worker()

        assert :ok = await(end_stream.(reader, writer))
        assert_worker_stops(worker, pids(stream))
      end
    end

    test "the worker of a transform stream stops after an error and a terminate" do
      failures = [
        fn _chunk, _controller -> raise "the transform failed" end,
        fn _chunk, controller -> Controller.error(controller, :failed) end,
        fn _chunk, controller -> Controller.terminate(controller) end
      ]

      for transform <- failures do
        {stream, reader, _writer, _write} = transform(%{transform: transform})
        # The read starts the transform.
        quiet(ReadableStreamDefaultReader.read(reader))
        worker = worker()
        assert_worker_stops(worker, pids(stream))
      end
    end

    test "the worker of a sink stops after a close, an abort, and an error" do
      ends = [
        fn writer, _controller -> await(WritableStreamDefaultWriter.close(writer)) end,
        fn writer, _controller -> await(WritableStreamDefaultWriter.abort(writer, :stop)) end,
        fn _writer, controller -> WritableStreamDefaultController.error(controller, :failed) end
      ]

      for end_stream <- ends do
        test = self()

        write =
          in_worker(test, fn _chunk, controller -> send(test, {:controller, controller}) end)

        stream = WritableStream.new(%{write: write})
        writer = WritableStream.get_writer(stream)
        quiet(WritableStreamDefaultWriter.closed(writer))
        assert _value = await(WritableStreamDefaultWriter.write(writer, "a"))
        assert_received {:controller, controller}
        worker = worker()

        end_stream.(writer, controller)
        assert_worker_stops(worker, [stream.controller_pid])
      end
    end

    test "the worker of a closed source stays while a cancel can come" do
      test = self()

      new_stream = fn ->
        ReadableStream.new(%{
          pull: fn controller ->
            Process.put(:state, :of_the_source)
            send(test, {:worker, self()})
            ReadableStreamDefaultController.enqueue(controller, "a")
            ReadableStreamDefaultController.close(controller)
          end,
          cancel: fn _reason -> send(test, {:cancel, self(), Process.get(:state)}) end
        })
      end

      # A cancel of a stream that closed with a chunk in its queue calls the
      # source, which finds its state.
      stream = new_stream.()
      {pid, _monitor} = worker = worker()
      await_pull(stream)
      assert :ok = await(ReadableStream.cancel(stream, :stop))
      assert_received {:cancel, ^pid, :of_the_source}
      assert_worker_stops(worker, [stream.controller_pid])

      # After the read of the last chunk, no cancel can come.
      stream = new_stream.()
      {pid, _monitor} = worker = worker()
      reader = ReadableStream.get_reader(stream)
      await_pull(stream)
      assert Process.alive?(pid)

      assert {:ok, %{value: "a"}} = ReadableStreamDefaultReader.read_now(reader)
      assert_worker_stops(worker, [stream.controller_pid])
      refute_received {:cancel, _pid, _state}
    end

    # Waits for the result of a `pull` that ends the stream. The end comes
    # before that result, and a cancel stops a callback that has no result.
    defp await_pull(stream) do
      Poll.eventually(fn ->
        slots = slots(stream)
        slots.state in [:closed, :errored] and slots.active_task == nil
      end)
    end

    # A stream with no linger time. The size of each chunk is an error.
    defp no_linger_stream(source) do
      opts = [source: source, size: fn _chunk -> -1 end, linger: 0]
      {:ok, pid} = ReadableStream.start_link(opts)
      %ReadableStream{controller_pid: pid}
    end

    test "a callback that causes the error of its stream continues, and then its worker stops" do
      test = self()

      source = %{
        pull: fn controller ->
          send(test, {:worker, self()})
          error = catch_error(ReadableStreamDefaultController.enqueue(controller, "a"))
          send(test, {:error, error})

          # The callback gets each message of its process.
          receive do
            message -> send(test, {:message, message})
          end
        end
      }

      stream = no_linger_stream(source)
      {pid, _monitor} = worker = worker()
      assert_receive {:error, %Web.RangeError{}}

      # This call comes after the error: the stream sent no message to the
      # worker, and the callback keeps the stream, which has no linger time.
      assert slots(stream).state == :errored
      send(pid, :continue)
      assert_receive {:message, :continue}
      assert_worker_stops(worker, [])
    end

    test "a stream forgets a callback that stopped after the error that it caused" do
      test = self()

      source = %{
        pull: fn controller ->
          send(test, {:worker, self()})
          catch_error(ReadableStreamDefaultController.enqueue(controller, "a"))
          send(test, :failed)
          receive do: (:never -> :ok)
        end
      }

      stream = no_linger_stream(source)
      monitor = Process.monitor(stream.controller_pid)
      {pid, _monitor} = worker()
      assert_receive :failed
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, _pid, _reason}, 1_000
    end

    test "a promise that a callback did not await continues after the stop of the worker" do
      test = self()

      stream =
        TransformStream.new(%{
          transform: in_worker(test, &Controller.enqueue(&2, &1)),
          flush: fn _controller ->
            Promise.new(fn resolve, _reject ->
              send(test, {:promise, self()})
              receive do: (:continue -> resolve.(send(test, :complete)))
            end)

            :ok
          end
        })

      assert ["a"] ==
               ["a"]
               |> ReadableStream.from()
               |> ReadableStream.pipe_through(stream)
               |> Enum.to_list()

      assert_worker_stops(worker(), pids(stream))
      assert_received {:promise, promise}
      send(promise, :continue)
      assert_receive :complete, 1_000
    end

    test "a process that a callback links to its process stops with the worker" do
      test = self()

      stream =
        TransformStream.new(%{
          transform: fn chunk, controller ->
            {:ok, agent} = Agent.start_link(fn -> chunk end)
            send(test, {:agent, agent})
            Controller.enqueue(controller, chunk)
          end
        })

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          stream = ReadableStream.pipe_through(ReadableStream.from(["a"]), stream)
          assert Enum.to_list(stream) == ["a"]
          assert_receive {:agent, agent}
          monitor = Process.monitor(agent)
          assert_receive {:DOWN, ^monitor, :process, ^agent, reason}, 1_000
          assert reason in [:shutdown, :noproc]
        end)

      assert log == ""
    end

    test "an ended stream keeps neither its functions nor its chunks" do
      # Each binary has more than 64 bytes: a process has a reference to it.
      data = :binary.copy("a", 100_000)

      source = %{
        pull: fn controller ->
          ReadableStreamDefaultController.enqueue(controller, :binary.copy(data))
          ReadableStreamDefaultController.close(controller)
        end
      }

      stream = ReadableStream.new(source)
      assert binaries(stream) != []
      assert Enum.to_list(stream) == [data]

      Poll.eventually(fn -> binaries(stream) == [] end)
      assert Process.alive?(stream.controller_pid)
      assert slots(stream).state == :closed
    end

    defp binaries(stream) do
      {:binary, binaries} = Process.info(stream.controller_pid, :binary)
      binaries
    end

    defp slots(stream), do: ReadableStream.__get_slots__(stream.controller_pid)

    test "a transform stream with a signal that aborted before has no callback" do
      reason = :aborted_before

      stream =
        AsyncContext.with_signal(AbortSignal.abort(reason), fn ->
          TransformStream.new(%{transform: fn _chunk, _controller -> flunk("a callback ran") end})
        end)

      writer = WritableStream.get_writer(stream.writable)
      assert catch_exit(await(WritableStreamDefaultWriter.write(writer, "a"))) == reason
    end
  end

  # ReadableStreamDefaultControllerError has an effect on a stream that is
  # readable in the Standard: also on a closed stream with chunks.
  describe "a pull that fails after it closed the stream" do
    defp failed_pull(fun) do
      stream = ReadableStream.new(%{pull: fun})
      await_pull(stream)
      ReadableStreamDefaultReader.read_now(ReadableStream.get_reader(stream))
    end

    test "discards the chunks of the queue" do
      assert {:error, %RuntimeError{message: "failed"}} =
               failed_pull(fn controller ->
                 ReadableStreamDefaultController.enqueue(controller, "a")
                 ReadableStreamDefaultController.close(controller)
                 raise "failed"
               end)

      assert {:error, :killed} =
               failed_pull(fn controller ->
                 ReadableStreamDefaultController.enqueue(controller, "a")
                 ReadableStreamDefaultController.close(controller)
                 Process.exit(self(), :kill)
               end)
    end

    test "has no effect on a stream with no chunks" do
      for fail <- [fn -> raise "failed" end, fn -> Process.exit(self(), :kill) end] do
        assert {:ok, %{done: true}} =
                 failed_pull(fn controller ->
                   ReadableStreamDefaultController.close(controller)
                   fail.()
                 end)
      end
    end
  end

  describe "a batch read" do
    test "gives the chunks of the queue in their sequence" do
      stream =
        ReadableStream.new(
          %{
            start: fn controller ->
              Enum.each(1..10, &ReadableStreamDefaultController.enqueue(controller, &1))
              ReadableStreamDefaultController.close(controller)
            end
          },
          high_water_mark: 0
        )

      reader = ReadableStream.get_reader(stream)

      assert ReadableStreamDefaultReader.read_batch_now(reader, 4) == {:ok, [1, 2, 3, 4]}
      assert ReadableStreamDefaultReader.read_batch_now(reader, 4) == {:ok, [5, 6, 7, 8]}
      assert {:ok, %{value: 9}} = ReadableStreamDefaultReader.read_now(reader)
      assert ReadableStreamDefaultReader.read_batch_now(reader, 4) == {:ok, [10]}
      assert ReadableStreamDefaultReader.read_batch_now(reader, 4) == :done
    end

    test "waits for one chunk when the queue is empty" do
      test = self()

      stream =
        ReadableStream.new(%{
          start: fn controller -> send(test, {:controller, controller}) end
        })

      assert_receive {:controller, controller}
      reader = ReadableStream.get_reader(stream)
      read = Task.async(fn -> ReadableStreamDefaultReader.read_batch_now(reader, 8) end)
      refute Task.yield(read, 50)

      ReadableStreamDefaultController.enqueue(controller, :first)
      assert Task.await(read) == {:ok, [:first]}
    end

    test "changes neither the pulls nor the desired size of the stream" do
      stream = ReadableStream.new(counting_source(self(), 1_000), high_water_mark: 4)
      reader = ReadableStream.get_reader(stream)

      Poll.eventually(fn ->
        ReadableStream.__get_slots__(stream.controller_pid).total_queued_size == 4
      end)

      assert {:ok, [1, 2, 3, 4]} = ReadableStreamDefaultReader.read_batch_now(reader, 8)

      # The stream pulls to its high water mark again, and no more: the
      # batch of 8 does not make the source fill a queue of 8 chunks. A
      # stream with no pull that runs starts no pull before the next read.
      Poll.eventually(fn ->
        slots = ReadableStream.__get_slots__(stream.controller_pid)
        slots.total_queued_size == 4 and not slots.pulling
      end)

      assert ReadableStream.__get_slots__(stream.controller_pid).total_queued_size == 4

      for {_pid, _index, desired} <- pulls(), do: assert(desired in 1..4)
    end

    test "gives the error of the stream, and refuses a process that has no lock" do
      stream =
        ReadableStream.new(%{
          pull: fn controller -> ReadableStreamDefaultController.error(controller, :bad) end
        })

      reader = ReadableStream.get_reader(stream)
      assert ReadableStreamDefaultReader.read_batch_now(reader, 4) == {:error, :bad}

      other = ReadableStream.new()

      assert {:error, %Web.TypeError{}} =
               other.controller_pid
               |> ReadableStream.read_batch(make_ref(), 4)
               |> ReadableStreamDefaultReader.batch_result()
    end

    test "a stream with a byte strategy keeps its limit in bytes" do
      source = %{
        pull: fn controller -> ReadableStreamDefaultController.enqueue(controller, "x") end
      }

      stream = ReadableStream.new(source, Web.ByteLengthQueuingStrategy.new(high_water_mark: 1))

      reader = ReadableStream.get_reader(stream)
      assert {:ok, ["x"]} = ReadableStreamDefaultReader.read_batch_now(reader, 64)

      # The read starts a pull. Wait for the end of the pulls: a stream with
      # no pull that runs starts no pull before the next read.
      Poll.eventually(fn -> not ReadableStream.__get_slots__(stream.controller_pid).pulling end)
      assert ReadableStream.__get_slots__(stream.controller_pid).total_queued_size <= 1
    end
  end

  describe "a stream from an enumerable" do
    test "takes one element of the enumerable for each read" do
      test = self()

      enumerable =
        Stream.map(1..5, fn index ->
          send(test, {:produced, index})
          index
        end)

      reader = ReadableStream.get_reader(ReadableStream.from(enumerable))
      refute_receive {:produced, _index}, 30

      assert {:ok, [1]} = ReadableStreamDefaultReader.read_batch_now(reader, 4)
      assert_received {:produced, 1}
      refute_receive {:produced, _index}, 30
    end

    test "a cancel runs the end of the enumerable" do
      test = self()

      enumerable =
        Stream.resource(
          fn -> 0 end,
          # A slow enumerable: each element takes some time.
          fn index ->
            Process.sleep(20)
            {[index], index + 1}
          end,
          fn _index -> send(test, :enumerable_ended) end
        )

      reader = ReadableStream.get_reader(ReadableStream.from(enumerable))
      assert {:ok, [0]} = ReadableStreamDefaultReader.read_batch_now(reader, 64)

      assert :ok = await(ReadableStreamDefaultReader.cancel(reader, :stop))
      assert_receive :enumerable_ended, 1_000
    end

    test "the enumerator stops when the stream process stops" do
      test = self()

      enumerable =
        Stream.resource(
          fn -> send(test, {:enumerator, self()}) end,
          fn acc -> {[1], acc} end,
          fn _acc -> send(test, :enumerable_ended) end
        )

      # The stream has the high water mark 0: the enumerable starts at the
      # first read.
      stream = ReadableStream.__with_process__(ReadableStream.from(enumerable))
      reader = ReadableStream.get_reader(stream)
      assert {:ok, %{value: 1}} = ReadableStreamDefaultReader.read_now(reader)
      assert_receive {:enumerator, enumerator}
      monitor = Process.monitor(enumerator)

      Process.exit(stream.controller_pid, :kill)

      assert_receive :enumerable_ended, 1_000
      assert_receive {:DOWN, ^monitor, :process, ^enumerator, _reason}, 5_000
    end
  end

  describe "a pipe" do
    test "reads no chunk that the destination does not want" do
      test = self()
      stream = ReadableStream.new(counting_source(test, 1_000))

      sink =
        WritableStream.new(
          %{
            write: fn chunk, _controller ->
              send(test, {:written, chunk})

              receive do
                :continue -> :ok
              end
            end
          },
          high_water_mark: 2
        )

      _pipe = ReadableStream.pipe_to(stream, sink)
      assert_receive {:written, 1}

      # The write of the sink waits. Wait until the source has the chunk for
      # its own limit and no pull runs: then the source has no more work.
      Poll.eventually(fn ->
        slots = ReadableStream.__get_slots__(stream.controller_pid)
        slots.total_queued_size == 1 and not slots.pulling
      end)

      # The pipe has the chunks of one batch at most: two, the limit of the
      # destination. The source has one more chunk for its own limit.
      assert length(pulls()) <= 2 + 1 + 1
    end

    test "sends the writes of a batch, and keeps their sequence" do
      test = self()

      sink =
        WritableStream.new(
          %{
            write: fn chunk, _controller -> send(test, {:written, chunk}) end
          },
          high_water_mark: 16
        )

      assert :ok = await(ReadableStream.pipe_to(ReadableStream.from(1..200), sink))

      for index <- 1..200, do: assert_received({:written, ^index})
    end

    test "rejects when the destination stops during a batch of writes" do
      test = self()
      counter = :counters.new(1, [])

      sink =
        WritableStream.new(
          %{
            write: fn _chunk, _controller ->
              :counters.add(counter, 1, 1)
              send(test, {:writing, self(), :counters.get(counter, 1)})

              # The first write waits for the test. The next writes wait with
              # no end.
              receive do
                :go -> :ok
              end
            end
          },
          high_water_mark: 4
        )

      # The queue of the source has 8 chunks when the first write ends.
      source = ReadableStream.from_enumerable(Stream.cycle([1]), high_water_mark: 8)
      pipe = ReadableStream.pipe_to(source, sink)
      assert_receive {:writing, worker, 1}

      Poll.eventually(fn ->
        ReadableStream.__get_slots__(source.controller_pid).total_queued_size == 8
      end)

      # The second batch has two chunks: the pipe sends their writes and
      # waits for the first of them.
      send(worker, :go)
      assert_receive {:writing, _worker, 2}
      Process.exit(sink.controller_pid, :kill)

      assert %Web.TypeError{} = catch_exit(await(pipe))
    end

    test "gives the first failure of a batch of writes" do
      sink =
        WritableStream.new(
          %{
            write: fn chunk, _controller -> if chunk == 3, do: raise("write #{chunk} failed") end
          },
          high_water_mark: 8
        )

      pipe = ReadableStream.pipe_to(ReadableStream.from(1..20), sink)

      assert %RuntimeError{message: "write 3 failed"} = catch_exit(await(pipe))
    end
  end

  describe "properties" do
    property "an enumeration gives the chunks of an enumerable in their sequence" do
      check all(
              chunks <- list_of(term(), max_length: 300),
              high_water_mark <- integer(0..8),
              max_runs: 100
            ) do
        stream = ReadableStream.from_enumerable(chunks, high_water_mark: high_water_mark)
        assert Enum.to_list(stream) == chunks
      end
    end

    property "batch reads and single reads together keep the sequence" do
      check all(
              count <- integer(0..200),
              sizes <- list_of(integer(0..10), min_length: 1, max_length: 40),
              max_runs: 100
            ) do
        reader = ReadableStream.get_reader(ReadableStream.from_enumerable(1..count//1, []))
        assert read_all(reader, sizes, sizes) == Enum.to_list(1..count//1)
      end
    end
  end

  # Reads all the chunks with the sizes of the list, again and again. A size
  # of 0 is a single read.
  defp read_all(reader, [], all), do: read_all(reader, all, all)

  defp read_all(reader, [size | sizes], all) do
    case read(reader, size) do
      :done ->
        []

      {:ok, chunks} ->
        assert length(chunks) <= max(size, 1)
        chunks ++ read_all(reader, sizes, all)
    end
  end

  defp read(reader, 0) do
    case ReadableStreamDefaultReader.read_now(reader) do
      {:ok, %{done: true}} -> :done
      {:ok, %{value: chunk}} -> {:ok, [chunk]}
    end
  end

  defp read(reader, size), do: ReadableStreamDefaultReader.read_batch_now(reader, size)
end
