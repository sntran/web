defmodule Web.WritableStreamTest do
  use ExUnit.Case, async: true
  import Web, only: [await: 1]
  import Web.Test.Dynamic, only: [dynamic: 1]
  use ExUnitProperties

  alias Web.Test.StreamEngine
  alias Web.TypeError
  alias Web.WritableStream
  alias Web.WritableStreamDefaultController
  alias Web.WritableStreamDefaultWriter

  test "new/1 validates the underlying sink type" do
    assert_raise TypeError, ~r/underlying sink must be a map/, fn ->
      WritableStream.new(dynamic(:not_a_map))
    end
  end

  test "controller helpers expose desired size and can error the stream" do
    parent = self()

    stream =
      WritableStream.new(%{
        start: fn controller ->
          send(
            parent,
            {:controller_size, StreamEngine.desired_size(controller)}
          )

          WritableStreamDefaultController.error(controller, :boom)
        end
      })

    assert_receive {:controller_size, 1}
    assert_wait(fn -> WritableStream.__get_slots__(stream.controller_pid).state == :errored end)
    assert StreamEngine.desired_size(stream) == nil
  end

  test "successful start callbacks leave the stream writable" do
    parent = self()

    stream =
      WritableStream.new(%{
        start: fn controller ->
          send(parent, {:start_ok, StreamEngine.desired_size(controller)})
          :ok
        end
      })

    assert_receive {:start_ok, 1}
    assert_wait(fn -> WritableStream.__get_slots__(stream.controller_pid).state == :writable end)
  end

  test "default sink callbacks fall back to ok" do
    stream = WritableStream.new()
    writer = WritableStream.get_writer(stream)

    assert :ok = await(WritableStreamDefaultWriter.write(writer, "noop"))
    assert :ok = await(WritableStreamDefaultWriter.close(writer))
    assert :ok = WritableStreamDefaultWriter.release_lock(writer)

    abort_stream = WritableStream.new()
    abort_writer = WritableStream.get_writer(abort_stream)

    assert :ok = await(WritableStreamDefaultWriter.abort(abort_writer, :no_abort_callback))

    # A release of a lock that is released already has no effect, as in the
    # Streams Standard.
    assert :ok = WritableStreamDefaultWriter.release_lock(abort_writer)
    assert :ok = WritableStreamDefaultWriter.release_lock(abort_writer)
  end

  test "the functions that take the pid of a stream" do
    stream =
      WritableStream.new(%{
        write: fn _chunk, _controller -> :ok end
      })

    assert :ok = StreamEngine.lock_writer(stream.controller_pid)
    assert :ok = StreamEngine.write(stream.controller_pid, self(), "chunk")
    assert :ok = StreamEngine.ready(stream.controller_pid, self())

    assert :ok =
             Web.Promise.await(StreamEngine.terminate(stream.controller_pid, :close, nil))

    assert :ok = StreamEngine.release_writer(stream.controller_pid)
    assert :ok = StreamEngine.release_writer(stream.controller_pid)

    abort_stream = WritableStream.new(%{})
    assert :ok = StreamEngine.lock_writer(abort_stream.controller_pid)

    assert :ok =
             Web.Promise.await(
               StreamEngine.terminate(abort_stream.controller_pid, :abort, :pid_abort)
             )

    assert WritableStream.__get_slots__(abort_stream.controller_pid).state == :errored
  end

  test "write/2 waits for a slow sink and ready/1 resolves when backpressure clears" do
    parent = self()

    stream =
      WritableStream.new(%{
        write: fn chunk, _controller ->
          send(parent, {:sink_write, self(), chunk})

          receive do
            :continue -> :ok
          end
        end
      })

    writer = WritableStream.get_writer(stream)
    write_task = Task.async(fn -> await(WritableStreamDefaultWriter.write(writer, "chunk-1")) end)

    assert_receive {:sink_write, sink_task_pid, "chunk-1"}
    assert StreamEngine.backpressure?(stream) == true
    assert WritableStreamDefaultWriter.desired_size(writer) == 0
    assert Task.yield(write_task, 50) == nil

    ready_task = Task.async(fn -> await(WritableStreamDefaultWriter.ready(writer)) end)
    assert Task.yield(ready_task, 50) == nil

    send(sink_task_pid, :continue)

    assert {:ok, :ok} = Task.yield(write_task, 1_000)
    assert {:ok, :ok} = Task.yield(ready_task, 1_000)
    assert StreamEngine.backpressure?(stream) == false
    assert WritableStreamDefaultWriter.desired_size(writer) == 1
  end

  test "queued writes drain before close and a second close sees the closing state" do
    parent = self()
    owner_pid = self()

    stream =
      WritableStream.new(%{
        write: fn chunk, _controller ->
          send(parent, {:sink_write, self(), chunk})

          receive do
            {:continue, ^chunk} -> :ok
          end
        end,
        close: fn _controller ->
          send(parent, :sink_closed)
          :ok
        end
      })

    pid = stream.controller_pid
    assert :ok = StreamEngine.lock_writer(pid)

    write_a = Task.async(fn -> StreamEngine.write(pid, owner_pid, "a") end)
    assert_receive {:sink_write, sink_a, "a"}

    write_b = Task.async(fn -> StreamEngine.write(pid, owner_pid, "b") end)

    assert_wait(fn ->
      WritableStream.__get_slots__(pid).queued_write_requests
      |> :queue.len()
      |> Kernel.==(1)
    end)

    close_task = Task.async(fn -> StreamEngine.close(pid, owner_pid) end)

    assert_wait(fn ->
      slots = WritableStream.__get_slots__(pid)
      slots.state == :closing and not is_nil(slots.pending_close_request)
    end)

    assert {:error, :closing} = StreamEngine.close(pid, owner_pid)

    send(sink_a, {:continue, "a"})
    assert {:ok, :ok} = Task.yield(write_a, 1_000)

    assert_receive {:sink_write, sink_b, "b"}
    send(sink_b, {:continue, "b"})

    assert {:ok, :ok} = Task.yield(write_b, 1_000)
    assert_receive :sink_closed
    assert {:ok, :ok} = Task.yield(close_task, 1_000)
  end

  test "an error waits for the write in flight, and then rejects the writes ready and close" do
    parent = self()
    owner_pid = self()

    stream =
      WritableStream.new(%{
        write: fn chunk, _controller ->
          send(parent, {:sink_write, self(), chunk})

          receive do
            :continue -> :ok
          end
        end
      })

    pid = stream.controller_pid
    assert :ok = StreamEngine.lock_writer(pid)

    write_a = Task.async(fn -> StreamEngine.write(pid, owner_pid, "a") end)
    assert_receive {:sink_write, sink_pid, "a"}

    write_b = Task.async(fn -> StreamEngine.write(pid, owner_pid, "b") end)

    assert_wait(fn ->
      WritableStream.__get_slots__(pid).queued_write_requests
      |> :queue.len()
      |> Kernel.==(1)
    end)

    ready_task = Task.async(fn -> StreamEngine.ready(pid, owner_pid) end)
    assert_wait(fn -> :queue.len(WritableStream.__get_slots__(pid).ready_waiters) == 1 end)

    # A close fulfils the promise `ready`, as WritableStreamClose specifies.
    close_task = Task.async(fn -> StreamEngine.close(pid, owner_pid) end)
    assert {:ok, :ok} = Task.yield(ready_task, 1_000)

    assert_wait(fn ->
      slots = WritableStream.__get_slots__(pid)
      slots.state == :closing and not is_nil(slots.pending_close_request)
    end)

    WritableStream.error(pid, :boom)

    # The stream is erroring: the promise `ready` rejects immediately, and
    # the write in flight continues, as the Streams Standard specifies.
    assert {:error, {:errored, :boom}} = StreamEngine.ready(pid, owner_pid)
    assert WritableStream.__get_slots__(pid).state == :erroring
    assert StreamEngine.desired_size(pid) == nil
    assert Task.yield(write_a, 0) == nil

    send(sink_pid, :continue)

    # The sink returned normally: the write fulfils. Then the error is
    # complete, and the requests that wait reject.
    assert {:ok, :ok} = Task.yield(write_a, 1_000)
    assert {:ok, {:error, {:errored, :boom}}} = Task.yield(write_b, 1_000)
    assert {:ok, {:error, {:errored, :boom}}} = Task.yield(close_task, 1_000)
    assert WritableStream.__get_slots__(pid).state == :errored
  end

  test "a writable stream cannot have two active writers at once" do
    stream = WritableStream.new()
    writer = WritableStream.get_writer(stream)

    assert_raise TypeError, "WritableStream is already locked", fn ->
      WritableStream.get_writer(stream)
    end

    assert :ok = WritableStreamDefaultWriter.release_lock(writer)

    second_writer = WritableStream.get_writer(stream)
    assert %WritableStreamDefaultWriter{} = second_writer
  end

  test "writer-facing errors cover released closing closed and errored states" do
    released_stream = WritableStream.new()
    released_writer = WritableStream.get_writer(released_stream)
    assert :ok = WritableStreamDefaultWriter.release_lock(released_writer)

    assert %TypeError{message: "This writer is no longer locked."} =
             catch_exit(await(WritableStreamDefaultWriter.write(released_writer, "late")))

    assert %TypeError{message: "This writer is no longer locked."} =
             catch_exit(await(WritableStreamDefaultWriter.ready(released_writer)))

    assert %TypeError{message: "This writer is no longer locked."} =
             catch_exit(await(WritableStreamDefaultWriter.close(released_writer)))

    assert %TypeError{message: "This writer is no longer locked."} =
             catch_exit(await(WritableStreamDefaultWriter.abort(released_writer, :late)))

    assert %TypeError{message: "This writer is no longer locked."} =
             catch_exit(await(WritableStreamDefaultWriter.closed(released_writer)))

    assert :ok = WritableStreamDefaultWriter.release_lock(released_writer)

    parent = self()

    closing_stream =
      WritableStream.new(%{
        write: fn chunk, _controller ->
          send(parent, {:closing_write, self(), chunk})

          receive do
            :continue -> :ok
          end
        end
      })

    closing_writer = WritableStream.get_writer(closing_stream)

    write_task =
      Task.async(fn -> await(WritableStreamDefaultWriter.write(closing_writer, "first")) end)

    assert_receive {:closing_write, sink_pid, "first"}

    # The test process sends the close request before the next write. Thus
    # the stream handles the close first.
    close_promise = WritableStreamDefaultWriter.close(closing_writer)

    assert %TypeError{message: "The stream is closing."} =
             catch_exit(await(WritableStreamDefaultWriter.write(closing_writer, "second")))

    assert %TypeError{message: "The stream is closing."} =
             catch_exit(await(WritableStreamDefaultWriter.close(closing_writer)))

    send(sink_pid, :continue)
    assert {:ok, :ok} = Task.yield(write_task, 1_000)
    assert :ok = await(close_promise)

    # A second close is an error, as in the Streams Standard.
    assert %TypeError{message: "The stream is closed."} =
             catch_exit(await(WritableStreamDefaultWriter.close(closing_writer)))

    assert :ok = await(WritableStreamDefaultWriter.closed(closing_writer))

    assert %TypeError{message: "The stream is closed."} =
             catch_exit(await(WritableStreamDefaultWriter.write(closing_writer, "after-close")))

    assert :ok = await(WritableStreamDefaultWriter.abort(closing_writer, :ignored_after_close))
    assert :ok = WritableStreamDefaultWriter.release_lock(closing_writer)

    errored_stream = WritableStream.new()
    errored_writer = WritableStream.get_writer(errored_stream)
    assert :ok = await(WritableStreamDefaultWriter.abort(errored_writer, :boom))

    # A write, the promise `ready`, and the promise `closed` reject with the
    # error of the stream, as in the Streams Standard.
    assert catch_exit(await(WritableStreamDefaultWriter.write(errored_writer, "late"))) == :boom
    assert catch_exit(await(WritableStreamDefaultWriter.ready(errored_writer))) == :boom
    assert catch_exit(await(WritableStreamDefaultWriter.closed(errored_writer))) == :boom

    assert %TypeError{message: "The stream is errored."} =
             catch_exit(await(WritableStreamDefaultWriter.close(errored_writer)))

    # An abort of an errored stream has no effect.
    assert :ok = await(WritableStreamDefaultWriter.abort(errored_writer, :again))
    assert :ok = WritableStreamDefaultWriter.release_lock(errored_writer)
  end

  test "abort/2 settles after the abort callback of the sink is complete" do
    parent = self()

    stream =
      WritableStream.new(%{
        abort: fn reason ->
          send(parent, {:abort_started, self(), reason})

          # The callback continues when the test tells it to continue. Thus
          # the test examines the stream while the callback runs.
          receive do: (:finish_abort -> :ok)
          send(parent, {:abort_finished, reason})
          :ok
        end
      })

    writer = WritableStream.get_writer(stream)

    abort_task =
      Task.async(fn -> await(WritableStreamDefaultWriter.abort(writer, :slow_boom)) end)

    assert_receive {:abort_started, sink_pid, :slow_boom}
    assert Task.yield(abort_task, 50) == nil
    assert Process.alive?(stream.controller_pid)

    slots = WritableStream.__get_slots__(stream.controller_pid)
    assert slots.state == :errored
    assert slots.error_reason == :slow_boom
    assert slots.active_operation == :abort
    assert is_reference(slots.task_ref)

    assert StreamEngine.desired_size(stream) == nil

    # A write to the errored stream rejects with the reason of the abort.
    assert catch_exit(await(WritableStreamDefaultWriter.write(writer, "late"))) == :slow_boom

    assert %TypeError{message: "The stream is errored."} =
             catch_exit(await(WritableStreamDefaultWriter.close(writer)))

    refute_receive {:abort_finished, :slow_boom}, 100
    send(sink_pid, :finish_abort)
    assert_receive {:abort_finished, :slow_boom}
    assert {:ok, :ok} = Task.yield(abort_task, 500)

    assert_wait(fn ->
      slots = WritableStream.__get_slots__(stream.controller_pid)
      is_nil(slots.active_operation) and is_nil(slots.task_ref)
    end)
  end

  test "an abort callback that throws rejects the abort, and keeps the reason of the stream" do
    raised_stream =
      WritableStream.new(%{
        abort: fn _reason ->
          raise "abort failed"
        end
      })

    raised_writer = WritableStream.get_writer(raised_stream)

    assert %RuntimeError{message: "abort failed"} =
             catch_exit(await(WritableStreamDefaultWriter.abort(raised_writer, :boom)))

    assert_wait(fn ->
      slots = WritableStream.__get_slots__(raised_stream.controller_pid)
      slots.state == :errored and slots.error_reason == :boom and is_nil(slots.active_operation)
    end)

    assert catch_exit(await(WritableStreamDefaultWriter.write(raised_writer, "late"))) == :boom

    thrown_stream =
      WritableStream.new(%{
        abort: fn _reason ->
          throw(:abort_thrown)
        end
      })

    thrown_writer = WritableStream.get_writer(thrown_stream)

    assert catch_exit(await(WritableStreamDefaultWriter.abort(thrown_writer, :boom))) ==
             :abort_thrown

    assert_wait(fn ->
      slots = WritableStream.__get_slots__(thrown_stream.controller_pid)
      slots.state == :errored and slots.error_reason == :boom and is_nil(slots.active_operation)
    end)

    assert %TypeError{message: "The stream is errored."} =
             catch_exit(await(WritableStreamDefaultWriter.close(thrown_writer)))
  end

  test "start and write callback failures move the stream into errored" do
    # A value that the function `start` throws is thrown by the constructor,
    # as in the Streams Standard.
    assert_raise RuntimeError, "start failed", fn ->
      WritableStream.new(%{start: fn _controller -> raise "start failed" end})
    end

    assert catch_throw(WritableStream.new(%{start: fn _controller -> throw(:start_thrown) end})) ==
             :start_thrown

    # A promise from `start` that rejects puts the stream in the errored state.
    rejected_start_stream =
      WritableStream.new(%{start: fn _controller -> Web.Promise.reject(:start_rejected) end})

    assert_wait(fn ->
      WritableStream.__get_slots__(rejected_start_stream.controller_pid).state == :errored
    end)

    raised_write_stream =
      WritableStream.new(%{
        write: fn _chunk, _controller ->
          raise "write failed"
        end
      })

    raised_writer = WritableStream.get_writer(raised_write_stream)

    assert %RuntimeError{message: "write failed"} =
             catch_exit(await(WritableStreamDefaultWriter.write(raised_writer, "boom")))

    thrown_write_stream =
      WritableStream.new(%{
        write: fn _chunk, _controller ->
          throw(:write_thrown)
        end
      })

    thrown_writer = WritableStream.get_writer(thrown_write_stream)

    assert :write_thrown =
             catch_exit(await(WritableStreamDefaultWriter.write(thrown_writer, "boom")))
  end

  test "writer locks clear when the owner dies and task down messages are handled" do
    writer_lock_stream = WritableStream.new()
    parent = self()

    spawn(fn ->
      assert :ok = StreamEngine.lock_writer(writer_lock_stream.controller_pid)
      send(parent, :writer_locked)
    end)

    assert_receive :writer_locked

    assert_wait(fn ->
      WritableStream.__get_slots__(writer_lock_stream.controller_pid).writer_pid == nil
    end)

    # The write does not end in the test. Thus the task of the write stays
    # active.
    slow_write = fn _chunk, _controller ->
      send(parent, {:writing, self()})
      Process.sleep(5_000)
    end

    slow_stream = WritableStream.new(%{write: slow_write})

    # The stream starts the task before it handles a later message. Thus the
    # next call gets the reference of the task. The stream handles the
    # messages of the test in the sequence that the test sends them.
    assert :ok = StreamEngine.lock_writer(slow_stream.controller_pid)
    spawn(fn -> StreamEngine.write(slow_stream.controller_pid, parent, "x") end)
    assert_receive {:writing, _worker}

    normal_ref = WritableStream.__get_slots__(slow_stream.controller_pid).task_ref
    send(slow_stream.controller_pid, {:DOWN, normal_ref, :process, self(), :normal})

    assert WritableStream.__get_slots__(slow_stream.controller_pid).state == :writable
    :gen_statem.stop(slow_stream.controller_pid)

    abnormal_stream = WritableStream.new(%{write: slow_write})

    assert :ok = StreamEngine.lock_writer(abnormal_stream.controller_pid)
    spawn(fn -> StreamEngine.write(abnormal_stream.controller_pid, parent, "x") end)
    assert_receive {:writing, _worker}

    abnormal_ref = WritableStream.__get_slots__(abnormal_stream.controller_pid).task_ref
    send(abnormal_stream.controller_pid, {:DOWN, abnormal_ref, :process, self(), :kaboom})

    assert WritableStream.__get_slots__(abnormal_stream.controller_pid).state == :errored
  end

  test "unknown casts do not crash writable streams in any state" do
    stream = WritableStream.new()
    :gen_statem.cast(stream.controller_pid, :unknown)

    parent = self()
    owner_pid = self()

    closing_stream =
      WritableStream.new(%{
        write: fn _chunk, _controller ->
          send(parent, {:closing_state, self()})

          receive do
            :continue -> :ok
          end
        end
      })

    _writer = WritableStream.get_writer(closing_stream)

    write_task =
      Task.async(fn ->
        StreamEngine.write(closing_stream.controller_pid, owner_pid, "chunk")
      end)

    assert_receive {:closing_state, sink_pid}

    close_task =
      Task.async(fn -> StreamEngine.close(closing_stream.controller_pid, owner_pid) end)

    assert_wait(fn ->
      WritableStream.__get_slots__(closing_stream.controller_pid).state == :closing
    end)

    :gen_statem.cast(closing_stream.controller_pid, :unknown)

    # The abort waits for the write in flight: the stream is erroring.
    abort_task =
      Task.async(fn ->
        StreamEngine.abort(closing_stream.controller_pid, owner_pid, :closing_abort)
      end)

    assert_wait(fn ->
      WritableStream.__get_slots__(closing_stream.controller_pid).state == :erroring
    end)

    :gen_statem.cast(closing_stream.controller_pid, :unknown)
    send(sink_pid, :continue)
    assert {:ok, :ok} = Task.yield(abort_task, 1_000)

    assert_wait(fn ->
      WritableStream.__get_slots__(closing_stream.controller_pid).state == :errored
    end)

    :gen_statem.cast(closing_stream.controller_pid, :unknown)
    assert {:ok, :ok} = Task.yield(write_task, 1_000)
    assert {:ok, {:error, {:errored, :closing_abort}}} = Task.yield(close_task, 1_000)

    errored_stream = WritableStream.new()
    errored_writer = WritableStream.get_writer(errored_stream)
    assert :ok = await(WritableStreamDefaultWriter.abort(errored_writer, :boom))

    assert_wait(fn ->
      WritableStream.__get_slots__(errored_stream.controller_pid).state == :errored
    end)

    :gen_statem.cast(errored_stream.controller_pid, :unknown)
  end

  test "race to abort does not crash and concurrent writes do not hang" do
    stream =
      WritableStream.new(%{
        # A slow sink: the abort comes while the writes wait in the queue.
        write: fn _chunk, _controller ->
          Process.sleep(50)
          :ok
        end
      })

    writer = WritableStream.get_writer(stream)

    write_tasks =
      Enum.map(1..10, fn idx ->
        Task.async(fn ->
          attempt_write(writer, "chunk-#{idx}")
        end)
      end)

    abort_task =
      Task.async(fn ->
        try do
          await(WritableStreamDefaultWriter.abort(writer, :race_abort))
          :ok
        catch
          :exit, _ -> :ok
        end
      end)

    write_results = Task.yield_many(write_tasks, 2_000)

    assert Enum.all?(write_results, fn
             {_task, {:ok, :ok}} -> true
             {_task, {:ok, {:rejected, :race_abort}}} -> true
             _ -> false
           end)

    assert Enum.any?(write_results, fn
             {_task, {:ok, {:rejected, :race_abort}}} -> true
             _ -> false
           end)

    assert {:ok, :ok} = Task.yield(abort_task, 2_000)
    assert_wait(fn -> WritableStream.__get_slots__(stream.controller_pid).state == :errored end)
    # The writer keeps its lock on the errored stream, as in the Streams
    # Standard.
    assert StreamEngine.writer_locked?(stream.controller_pid) == true
    assert Process.alive?(stream.controller_pid)

    # A write to the errored stream rejects with the reason of the abort.
    late_write_task = Task.async(fn -> attempt_write(writer, "late") end)
    assert {:ok, {:rejected, :race_abort}} = Task.yield(late_write_task, 1_000)
  end

  property "writing a list of chunks to a synchronous sink preserves order" do
    check all(chunks <- StreamData.list_of(StreamData.binary(min_length: 0), max_length: 8)) do
      parent = self()

      stream =
        WritableStream.new(%{
          write: fn chunk, _controller ->
            send(parent, {:written, chunk})
            :ok
          end,
          close: fn _controller ->
            send(parent, :closed)
            :ok
          end
        })

      writer = WritableStream.get_writer(stream)

      Enum.each(chunks, fn chunk ->
        assert :ok = await(WritableStreamDefaultWriter.write(writer, chunk))
      end)

      assert :ok = await(WritableStreamDefaultWriter.close(writer))

      received =
        Enum.map(chunks, fn _ ->
          receive do
            {:written, chunk} -> chunk
          after
            1_000 -> flunk("expected chunk write")
          end
        end)

      assert received == chunks
      assert_receive :closed
      assert StreamEngine.desired_size(stream) == 0
      assert :ok = WritableStreamDefaultWriter.release_lock(writer)
    end
  end

  property "lock acquisition and release round trips cleanly" do
    check all(iterations <- StreamData.integer(1..5)) do
      stream = WritableStream.new()

      Enum.each(1..iterations, fn _ ->
        refute WritableStream.locked?(stream)
        writer = WritableStream.get_writer(stream)
        assert WritableStream.locked?(stream)
        assert :ok = WritableStreamDefaultWriter.release_lock(writer)
        refute WritableStream.locked?(stream)
      end)
    end
  end

  defp attempt_write(writer, chunk) do
    await(WritableStreamDefaultWriter.write(writer, chunk))
    :ok
  catch
    :exit, %TypeError{message: msg} -> {:type_error, msg}
    :exit, reason -> {:rejected, reason}
  end

  defp assert_wait(fun, attempts \\ 20)

  defp assert_wait(fun, attempts) when attempts > 0 do
    if fun.() do
      assert true
    else
      Process.sleep(25)
      assert_wait(fun, attempts - 1)
    end
  end

  defp assert_wait(_fun, 0) do
    flunk("condition was not met in time")
  end
end
