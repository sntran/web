defmodule Web.PipeRulesTest do
  # The rules of ReadableStreamPipeTo in the Streams Standard: the
  # propagation of a close and of an error in the two directions, the
  # options `preventClose`, `preventAbort`, and `preventCancel`, the signal,
  # the shutdown, and the flow control. The sink and the source tell the test
  # each call, and the sink waits for the test before it completes a write.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web, only: [await: 1]

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.Internal.ReadableStreamPipe
  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultController, as: Source
  alias Web.Test.Poll
  alias Web.Test.Signals
  alias Web.Test.StreamEngine
  alias Web.TypeError
  alias Web.WritableStream
  alias Web.WritableStreamDefaultController, as: Sink
  alias Web.WritableStreamDefaultWriter, as: Writer

  defp rejection(promise), do: catch_exit(await(promise))

  # A source with no chunks. The test gets its controller.
  defp source(test, extra \\ %{}) do
    stream =
      ReadableStream.new(
        Map.merge(
          %{
            start: fn controller -> send(test, {:source, controller}) end,
            cancel: fn reason -> send(test, {:cancel, reason}) end
          },
          extra
        ),
        high_water_mark: 0
      )

    assert_receive {:source, controller}
    {stream, controller}
  end

  # A sink that waits for `{:result, value}` before it completes a write.
  # The test gets its controller.
  defp sink(test, extra \\ %{}) do
    {high_water_mark, extra} = Map.pop(extra, :high_water_mark, 1)

    stream =
      WritableStream.new(
        Map.merge(
          %{
            start: fn controller -> send(test, {:sink, controller}) end,
            write: fn chunk, _controller ->
              send(test, {:write, self(), chunk})

              receive do
                {:result, {:throw, reason}} -> throw(reason)
                {:result, value} -> value
              end
            end,
            close: fn _controller -> send(test, :close) end,
            abort: fn reason -> send(test, {:abort, reason}) end
          },
          extra
        ),
        high_water_mark: high_water_mark
      )

    assert_receive {:sink, controller}
    # The start callback sends the message before it returns: the stream
    # completes the start after it. A destination that did not start gets
    # an abort that waits for the start, thus the pipe gets the notice of
    # the abort steps at once (see "a destination that did not start").
    Poll.eventually(fn -> slots(stream).active_operation != :start end)
    {stream, controller}
  end

  defp slots(%ReadableStream{controller_pid: pid}), do: ReadableStream.__get_slots__(pid)
  defp slots(%WritableStream{controller_pid: pid}), do: WritableStream.__get_slots__(pid)

  # The process of the pipe holds the reader lock of the source.
  defp pipe_process(source), do: Poll.eventually(fn -> slots(source).reader_pid end)

  # The pipe waits for the promise `ready` of the destination.
  defp waits_for_ready(dest),
    do: Poll.eventually(fn -> not :queue.is_empty(slots(dest).ready_waiters) end)

  # The pipe waits for a read of the source.
  defp waits_for_read(source),
    do: Poll.eventually(fn -> not :queue.is_empty(slots(source).read_requests) end)

  # Waits until the mailbox of the suspended process `pid` has a message for
  # which `fun` gives true.
  defp in_mailbox(pid, fun) do
    Poll.eventually(fn ->
      {:messages, messages} = Process.info(pid, :messages)
      Enum.any?(messages, fun)
    end)
  end

  defp pending?(promise), do: Web.Promise.peek(promise) == :pending

  # The source handled the requests of the test, and the process of the pipe
  # handled the messages of the source. The call to the source comes after
  # the requests of this process, and the messages of the source to the pipe
  # come before its answer.
  defp settled(source, pipe_pid) do
    _ = slots(source)
    idle(pipe_pid)
  end

  # The process of the pipe handled each message that it has: it stopped, or
  # it waits in its loop, or for the answer of an action, with no message. A
  # process that waits for a call to a stream is not idle.
  defp idle(pid) do
    Poll.eventually(fn ->
      case Process.info(pid, [:current_function, :message_queue_len]) do
        nil ->
          true

        [current_function: {ReadableStreamPipe, name, _arity}, message_queue_len: 0] ->
          name in [:loop, :collect, :await_steps]

        _busy ->
          false
      end
    end)
  end

  # A sink whose abort callback tells the test, and returns when the test
  # sends `:return`.
  defp waiting_abort(test) do
    %{
      abort: fn reason ->
        send(test, {:abort, self(), reason})

        receive do
          :return -> :ok
        end
      end
    }
  end

  describe "closing must be propagated backward" do
    test "a destination that is closed cancels the source, and the pipe rejects with a TypeError" do
      test = self()
      {source, _controller} = source(test)
      {dest, _sink} = sink(test)
      writer = WritableStream.get_writer(dest)
      assert :ok = await(Writer.close(writer))
      assert :ok = Writer.release_lock(writer)

      assert %TypeError{} = error = rejection(ReadableStream.pipe_to(source, dest))
      assert_received {:cancel, ^error}
      refute WritableStream.locked?(dest)
      refute ReadableStream.locked?(source)
    end

    test "a close in flight is a close, and preventCancel keeps the source" do
      test = self()
      {source, _controller} = source(test)

      {dest, _sink} =
        sink(test, %{
          close: fn _controller ->
            send(test, {:close, self()})

            receive do
              :continue -> :ok
            end
          end
        })

      writer = WritableStream.get_writer(dest)
      close = Writer.close(writer)
      assert_receive {:close, sink_worker}
      assert :ok = Writer.release_lock(writer)

      pipe = ReadableStream.pipe_to(source, dest, prevent_cancel: true)
      assert %TypeError{} = rejection(pipe)
      refute_received {:cancel, _reason}

      send(sink_worker, :continue)
      assert :ok = await(close)
    end
  end

  describe "errors must be propagated backward" do
    test "an error of the destination cancels the source while no chunk comes" do
      test = self()
      {source, _controller} = source(test)
      {dest, sink} = sink(test)

      pipe = ReadableStream.pipe_to(source, dest)
      waits_for_read(source)

      assert :ok = Sink.error(sink, :boom)
      assert rejection(pipe) == :boom
      assert_received {:cancel, :boom}
    end

    test "with preventCancel, the pipe rejects and keeps the source" do
      test = self()
      {source, _controller} = source(test)
      {dest, sink} = sink(test)

      pipe = ReadableStream.pipe_to(source, dest, prevent_cancel: true)
      waits_for_read(source)

      assert :ok = Sink.error(sink, :boom)
      assert rejection(pipe) == :boom
      refute_received {:cancel, _reason}
      refute ReadableStream.locked?(source)
    end

    test "a rejection of the cancel is the result of the pipe" do
      test = self()
      {source, _controller} = source(test, %{cancel: fn _reason -> throw(:cancel_failed) end})
      {dest, sink} = sink(test)

      pipe = ReadableStream.pipe_to(source, dest)
      waits_for_read(source)

      assert :ok = Sink.error(sink, :boom)
      assert rejection(pipe) == :cancel_failed
    end
  end

  describe "a destination that wants no chunk" do
    test "gets the close of the source" do
      test = self()
      {source, controller} = source(test)
      {dest, _sink} = sink(test, %{high_water_mark: 0})

      pipe = ReadableStream.pipe_to(source, dest)
      waits_for_ready(dest)

      assert :ok = Source.close(controller)
      assert await(pipe) == :ok
      assert_received :close
    end

    test "gets the abort for an error of the source, unless preventAbort" do
      for prevent_abort <- [false, true] do
        test = self()
        {source, controller} = source(test)
        {dest, _sink} = sink(test, %{high_water_mark: 0})

        pipe = ReadableStream.pipe_to(source, dest, prevent_abort: prevent_abort)
        waits_for_ready(dest)

        assert :ok = Source.error(controller, :boom)
        assert rejection(pipe) == :boom

        if prevent_abort,
          do: refute_received({:abort, _reason}),
          else: assert_received({:abort, :boom})
      end
    end
  end

  describe "the result of the pipe" do
    test "is the rejection of the abort of the destination" do
      test = self()
      {source, controller} = source(test)
      {dest, _sink} = sink(test, %{abort: fn _reason -> throw(:abort_failed) end})

      pipe = ReadableStream.pipe_to(source, dest)
      waits_for_read(source)

      assert :ok = Source.error(controller, :boom)
      assert rejection(pipe) == :abort_failed
    end

    test "is the rejection of the close of the destination" do
      test = self()
      {source, controller} = source(test)
      {dest, _sink} = sink(test, %{close: fn _controller -> throw(:close_failed) end})

      pipe = ReadableStream.pipe_to(source, dest)
      waits_for_read(source)

      assert :ok = Source.close(controller)
      assert rejection(pipe) == :close_failed
    end

    test "is the error of a destination that is errored when the source closes" do
      test = self()
      {source, controller} = source(test)
      {dest, sink} = sink(test)

      pipe = ReadableStream.pipe_to(source, dest)
      pipe_pid = pipe_process(source)
      assert :ok = Source.enqueue(controller, "a")
      assert_receive {:write, worker, "a"}
      waits_for_ready(dest)

      # The pipe gets the close of the source before the error of the
      # destination. The destination is errored when the pipe closes it.
      :erlang.suspend_process(pipe_pid)
      assert :ok = Source.close(controller)
      in_mailbox(pipe_pid, &match?({_tag, :ok}, &1))

      send(worker, {:result, :ok})
      Poll.eventually(fn -> slots(dest).pending_write_request == nil end)
      assert :ok = Sink.error(sink, :boom)
      in_mailbox(pipe_pid, &match?({_tag, {:error, {:errored, :boom}}}, &1))
      :erlang.resume_process(pipe_pid)

      assert rejection(pipe) == :boom
      refute_received :close
    end
  end

  describe "the shutdown" do
    test "waits for the writes in progress, and reads no chunk after it starts" do
      test = self()
      {source, controller} = source(test)
      {dest, _sink} = sink(test, %{high_water_mark: 3})

      pipe = ReadableStream.pipe_to(source, dest, prevent_abort: true)
      pipe_pid = pipe_process(source)
      assert :ok = Source.enqueue(controller, "a")
      assert_receive {:write, worker, "a"}
      waits_for_read(source)

      assert :ok = Source.error(controller, :boom)
      settled(source, pipe_pid)
      assert pending?(pipe)

      send(worker, {:result, :ok})
      assert rejection(pipe) == :boom
      refute_received {:abort, _reason}
    end

    test "does not wait for the writes of a destination that is erroring" do
      test = self()
      {source, controller} = source(test)
      {dest, sink} = sink(test)

      pipe = ReadableStream.pipe_to(source, dest)
      pipe_pid = pipe_process(source)
      assert :ok = Source.enqueue(controller, "a")
      assert_receive {:write, worker, "a"}

      assert :ok = Sink.error(sink, :dest_boom)
      Poll.eventually(fn -> slots(dest).state == :erroring end)
      assert :ok = Source.error(controller, :boom)
      settled(source, pipe_pid)

      # The abort of an erroring stream rejects with its stored error when
      # the write is complete.
      send(worker, {:result, :ok})
      assert rejection(pipe) == :dest_boom
      refute_received {:abort, _reason}
    end

    # "If any chunks have been read but not yet written, write them to dest."
    test "writes the chunk of a read in progress, and starts no other read" do
      test = self()
      {source, controller} = source(test)
      {dest, _sink} = sink(test, %{high_water_mark: 3})
      abort_controller = AbortController.new()

      pipe = ReadableStream.pipe_to(source, dest, signal: abort_controller.signal)
      pipe_pid = pipe_process(source)
      assert :ok = Source.enqueue(controller, "a")
      assert_receive {:write, worker, "a"}
      waits_for_read(source)

      assert :ok = AbortController.abort(abort_controller, :stop)
      settled(source, pipe_pid)
      assert :ok = Source.enqueue(controller, "b")
      settled(source, pipe_pid)
      assert :queue.is_empty(slots(source).read_requests)

      send(worker, {:result, :ok})
      assert_receive {:write, worker, "b"}
      assert pending?(pipe)
      send(worker, {:result, :ok})
      assert rejection(pipe) == :stop
      assert_received {:cancel, :stop}
    end

    test "ignores the promise ready that fulfils while it waits for the writes" do
      test = self()
      {source, controller} = source(test)
      {dest, _sink} = sink(test, %{high_water_mark: 2})

      pipe = ReadableStream.pipe_to(source, dest, prevent_abort: true)
      pipe_pid = pipe_process(source)
      assert :ok = Source.enqueue(controller, "a")
      assert_receive {:write, worker, "a"}
      assert :ok = Source.enqueue(controller, "b")
      waits_for_ready(dest)

      assert :ok = Source.error(controller, :boom)
      settled(source, pipe_pid)
      send(worker, {:result, :ok})
      assert_receive {:write, worker, "b"}
      idle(pipe_pid)
      assert pending?(pipe)

      send(worker, {:result, :ok})
      assert rejection(pipe) == :boom
    end
  end

  describe "the flow control" do
    test "reads while the destination wants chunks, with no wait for the writes" do
      test = self()
      {source, controller} = source(test)
      {dest, _sink} = sink(test, %{high_water_mark: 3})
      for chunk <- 1..5, do: Source.enqueue(controller, chunk)

      pipe = ReadableStream.pipe_to(source, dest)
      assert_receive {:write, worker, 1}

      # The writes 2 and 3 wait in the queue of the destination. The pipe
      # reads no more chunks.
      waits_for_ready(dest)
      assert :queue.len(slots(source).queue) == 2
      assert slots(dest).queued_write_count == 2
      send(worker, {:result, :ok})

      for chunk <- 2..5 do
        assert_receive {:write, ^worker, ^chunk}
        send(worker, {:result, :ok})
      end

      assert :ok = Source.close(controller)
      assert await(pipe) == :ok
    end

    property "the destination gets each chunk in sequence, and never more than it wants" do
      check all(
              chunks <- list_of(integer(), max_length: 12),
              high_water_mark <- integer(1..4),
              max_runs: 30
            ) do
        test = self()

        dest =
          WritableStream.new(
            %{
              write: fn chunk, controller ->
                send(test, {:written, chunk, StreamEngine.desired_size(controller)})
              end
            },
            high_water_mark: high_water_mark
          )

        assert :ok = await(ReadableStream.pipe_to(ReadableStream.from(chunks), dest))

        for chunk <- chunks do
          assert_received {:written, ^chunk, desired_size}
          assert desired_size >= 0
        end
      end
    end

    test "a read in progress gives the last chunk after the close of the source" do
      test = self()
      {source, controller} = source(test)
      {dest, _sink} = sink(test)

      pipe = ReadableStream.pipe_to(source, dest)
      assert :ok = Source.enqueue(controller, "a")
      assert_receive {:write, worker, "a"}
      waits_for_ready(dest)

      # The close of the source comes to the pipe before the answer of the
      # read, which has the last chunk.
      :erlang.suspend_process(source.controller_pid)
      ReadableStream.enqueue(source.controller_pid, "b")
      ReadableStream.close(source.controller_pid)
      send(worker, {:result, :ok})
      in_mailbox(source.controller_pid, &match?({:"$gen_call", _from, {:read, _owner}}, &1))
      :erlang.resume_process(source.controller_pid)

      assert_receive {:write, worker, "b"}
      send(worker, {:result, :ok})
      assert await(pipe) == :ok
      assert_received :close
    end
  end

  describe "the signal" do
    test "aborts the destination and cancels the source, and gives the first failure of the actions" do
      test = self()

      {source, _controller} =
        source(test, %{cancel: fn reason -> throw({:cancel_failed, reason}) end})

      {dest, _sink} = sink(test, %{abort: fn reason -> throw({:abort_failed, reason}) end})
      abort_controller = AbortController.new()

      pipe = ReadableStream.pipe_to(source, dest, signal: abort_controller.signal)
      waits_for_read(source)

      assert :ok = AbortController.abort(abort_controller, :stop)
      assert rejection(pipe) == {:abort_failed, :stop}
    end

    test "with no abort of the destination, gives the failure of the cancel" do
      test = self()

      {source, _controller} =
        source(test, %{cancel: fn reason -> throw({:cancel_failed, reason}) end})

      {dest, _sink} = sink(test)
      abort_controller = AbortController.new()

      pipe =
        ReadableStream.pipe_to(source, dest, signal: abort_controller.signal, prevent_abort: true)

      waits_for_read(source)

      assert :ok = AbortController.abort(abort_controller, :stop)
      assert rejection(pipe) == {:cancel_failed, :stop}
      refute_received {:abort, _reason}
    end

    test "aborted before the pipe aborts only a destination that is writable" do
      test = self()
      {source, _controller} = source(test)
      {dest, sink} = sink(test)

      # The destination is erroring: a write is in flight.
      writer = WritableStream.get_writer(dest)
      write = Writer.write(writer, "a")
      assert_receive {:write, worker, "a"}
      assert :ok = Sink.error(sink, :dest_boom)
      assert :ok = Writer.release_lock(writer)

      pipe = ReadableStream.pipe_to(source, dest, signal: AbortSignal.abort(:stop))
      assert rejection(pipe) == :stop
      assert_received {:cancel, :stop}

      send(worker, {:result, :ok})
      assert await(write) == :ok
      refute_received {:abort, _reason}
    end

    test "must be an AbortSignal: a process rejects the pipe with TypeError, with no lock" do
      test = self()
      {source, _controller} = source(test)
      {dest, _sink} = sink(test)
      signal = spawn(fn -> Process.sleep(:infinity) end)

      pipe = ReadableStream.pipe_to(source, dest, signal: signal)
      assert %TypeError{} = rejection(pipe)
      refute ReadableStream.locked?(source)
      refute WritableStream.locked?(dest)
      Process.exit(signal, :kill)
    end

    test "that stops with no abort aborts the pipe with an AbortError" do
      test = self()
      {source, _controller} = source(test)
      {dest, _sink} = sink(test)
      abort_controller = AbortController.new()

      pipe = ReadableStream.pipe_to(source, dest, signal: abort_controller.signal)
      waits_for_read(source)

      Signals.exit_process(abort_controller.signal)
      assert %Web.DOMException{name: "AbortError"} = rejection(pipe)
    end

    test "a message that is not of the signal has no effect" do
      test = self()
      {source, controller} = source(test)
      {dest, _sink} = sink(test)

      abort_controller = AbortController.new()
      pipe = ReadableStream.pipe_to(source, dest, signal: abort_controller.signal)
      pipe_pid = pipe_process(source)
      # The pipe waits for a read in its loop: the two messages come before
      # the result of that read.
      waits_for_read(source)
      send(pipe_pid, {:abort, make_ref(), :other_reason})
      send(pipe_pid, {:abort, :other_token})

      assert :ok = Source.close(controller)
      assert await(pipe) == :ok
    end
  end

  # The abort algorithm of the signal does WritableStreamAbort of the
  # destination, and then ReadableStreamCancel of the source. The sink gets
  # its abort before the source gets its cancel, when the destination can
  # abort at once. See "The abort action of a pipe" in `Web.Stream`.
  describe "the sequence of the actions of the signal" do
    test "the source gets its cancel when the abort callback of the sink returned" do
      test = self()
      {source, _controller} = source(test)
      {dest, _sink} = sink(test, waiting_abort(test))
      abort_controller = AbortController.new()

      pipe = ReadableStream.pipe_to(source, dest, signal: abort_controller.signal)
      pipe_pid = pipe_process(source)
      waits_for_read(source)

      assert :ok = AbortController.abort(abort_controller, :stop)
      assert_receive {:abort, worker, :stop}

      # The pipe waits for the answer of the destination, and it sent no
      # cancel. The call to the source comes after the requests of the pipe.
      idle(pipe_pid)
      assert slots(source).state == :readable
      refute_received {:cancel, _reason}

      send(worker, :return)
      assert_receive {:cancel, :stop}
      assert rejection(pipe) == :stop
    end

    test "the source gets its cancel while the promise of the abort callback is pending" do
      test = self()
      {source, _controller} = source(test)

      abort = fn reason ->
        {promise, resolve, _reject} = Web.Promise.with_resolvers()
        send(test, {:abort, resolve, reason})
        promise
      end

      {dest, _sink} = sink(test, %{abort: abort})

      pipe = ReadableStream.pipe_to(source, dest, signal: AbortSignal.abort(:stop))
      assert_receive {:abort, resolve, :stop}
      assert_receive {:cancel, :stop}
      assert pending?(pipe)

      resolve.(:ok)
      assert rejection(pipe) == :stop
    end

    test "a destination that did not start: the source gets its cancel first" do
      test = self()
      {source, _controller} = source(test)
      {start, resolve, _reject} = Web.Promise.with_resolvers()

      dest =
        WritableStream.new(%{
          start: fn _controller -> start end,
          abort: fn reason -> send(test, {:abort, reason}) end
        })

      pipe = ReadableStream.pipe_to(source, dest, signal: AbortSignal.abort(:stop))
      assert_receive {:cancel, :stop}
      refute_received {:abort, _reason}

      # The abort of the sink waits for the start, as in the Standard.
      resolve.(:ok)
      assert rejection(pipe) == :stop
      assert_received {:abort, :stop}
    end

    test "a destination with a write in flight: the source gets its cancel first" do
      test = self()
      {source, _controller} = source(test)
      {dest, _sink} = sink(test)

      writer = WritableStream.get_writer(dest)
      write = Writer.write(writer, "a")
      assert_receive {:write, worker, "a"}
      assert :ok = Writer.release_lock(writer)

      pipe = ReadableStream.pipe_to(source, dest, signal: AbortSignal.abort(:stop))
      assert_receive {:cancel, :stop}
      refute_received {:abort, _reason}

      # The abort of the sink waits for the write in flight.
      send(worker, {:result, :ok})
      assert await(write) == :ok
      assert rejection(pipe) == :stop
      assert_received {:abort, :stop}
    end

    test "a destination that stops during its abort callback: the pipe cancels the source" do
      test = self()
      {source, _controller} = source(test)
      {dest, _sink} = sink(test, waiting_abort(test))

      pipe = ReadableStream.pipe_to(source, dest, signal: AbortSignal.abort(:stop))
      assert_receive {:abort, _worker, :stop}

      Process.exit(dest.controller_pid, :kill)
      assert_receive {:cancel, :stop}
      assert rejection(pipe) == :stop
    end
  end

  describe "a stream that stops" do
    test "the destination: the pipe cancels the source" do
      test = self()
      {source, _controller} = source(test)
      {dest, _sink} = sink(test)

      pipe = ReadableStream.pipe_to(source, dest)
      waits_for_read(source)

      Process.exit(dest.controller_pid, :kill)
      assert %TypeError{} = error = rejection(pipe)
      assert_received {:cancel, ^error}
    end

    test "the destination while a write waits: the pipe cancels the source" do
      test = self()
      {source, controller} = source(test)
      {dest, _sink} = sink(test)

      pipe = ReadableStream.pipe_to(source, dest)
      assert :ok = Source.enqueue(controller, "a")
      assert_receive {:write, _worker, "a"}

      # The write does not end: the stop of the destination ends it.
      Process.exit(dest.controller_pid, :kill)
      assert %TypeError{} = error = rejection(pipe)
      assert_received {:cancel, ^error}
    end

    test "the destination while the shutdown waits for the writes" do
      test = self()
      {source, controller} = source(test)
      {dest, _sink} = sink(test)

      pipe = ReadableStream.pipe_to(source, dest)
      pipe_pid = pipe_process(source)
      assert :ok = Source.enqueue(controller, "a")
      assert_receive {:write, _worker, "a"}

      assert :ok = Source.error(controller, :boom)
      settled(source, pipe_pid)
      assert pending?(pipe)

      Process.exit(dest.controller_pid, :kill)
      assert rejection(pipe) == :boom
    end

    test "the destination while the close of the source waits for the writes" do
      test = self()
      {source, controller} = source(test)
      {dest, _sink} = sink(test)

      pipe = ReadableStream.pipe_to(source, dest)
      pipe_pid = pipe_process(source)
      assert :ok = Source.enqueue(controller, "a")
      assert_receive {:write, _worker, "a"}

      assert :ok = Source.close(controller)
      settled(source, pipe_pid)
      assert pending?(pipe)

      # A destination that stopped is closed: the pipe has no close to do.
      Process.exit(dest.controller_pid, :kill)
      assert await(pipe) == :ok
      refute_received :close
    end

    test "the destination while the abort of the signal waits for the writes" do
      test = self()
      {source, controller} = source(test)
      {dest, _sink} = sink(test)
      abort_controller = AbortController.new()

      pipe = ReadableStream.pipe_to(source, dest, signal: abort_controller.signal)
      pipe_pid = pipe_process(source)
      assert :ok = Source.enqueue(controller, "a")
      assert_receive {:write, _worker, "a"}

      assert :ok = AbortController.abort(abort_controller, :stop)
      settled(source, pipe_pid)
      assert pending?(pipe)

      # The destination stopped: the pipe only cancels the source.
      Process.exit(dest.controller_pid, :kill)
      assert rejection(pipe) == :stop
      assert_received {:cancel, :stop}
      refute_received {:abort, _reason}
    end

    test "the destination before the close of the source: a stopped destination is closed" do
      test = self()
      {source, controller} = source(test)
      {dest, _sink} = sink(test)

      pipe = ReadableStream.pipe_to(source, dest)
      pipe_pid = pipe_process(source)
      waits_for_read(source)
      idle(pipe_pid)

      # The pipe gets the close of the source before the stop of the
      # destination: it closes a destination that is not there.
      true = :erlang.suspend_process(pipe_pid)
      assert :ok = Source.close(controller)
      _ = slots(source)
      in_mailbox(pipe_pid, &match?({ref, _reply} when is_reference(ref), &1))

      Process.exit(dest.controller_pid, :kill)
      in_mailbox(pipe_pid, &match?({:DOWN, _ref, :process, _pid, :killed}, &1))
      true = :erlang.resume_process(pipe_pid)

      assert await(pipe) == :ok
      refute_received :close
    end

    test "the source: the pipe aborts the destination" do
      test = self()
      {source, _controller} = source(test)
      {dest, _sink} = sink(test)

      pipe = ReadableStream.pipe_to(source, dest)
      waits_for_read(source)

      Process.exit(source.controller_pid, :kill)
      assert %TypeError{} = error = rejection(pipe)
      assert_received {:abort, ^error}
    end
  end

  describe "the start of a pipe" do
    # Step "Set source.[[disturbed]] to true" of ReadableStreamPipeTo.
    test "disturbs the source before `pipe_to/3` returns, also with no read" do
      test = self()
      {source, controller} = source(test)
      # The destination has no space: the pipe reads no chunk.
      {dest, _sink} = sink(test, %{high_water_mark: 0})
      refute ReadableStream.disturbed?(source)
      pipe = ReadableStream.pipe_to(source, dest)
      assert ReadableStream.disturbed?(source)

      Source.close(controller)
      assert :ok = await(pipe)
    end

    # The close of the source comes before the close of the destination in
    # the conditions of ReadableStreamPipeTo.
    test "with a source and a destination that are closed fulfils" do
      test = self()
      {source, controller} = source(test)
      Source.close(controller)
      {dest, _sink} = sink(test)
      assert :ok = await(WritableStream.close(dest))

      assert :ok = await(ReadableStream.pipe_to(source, dest))
    end

    # WritableStreamCloseQueuedOrInFlight, for a destination that is erroring.
    test "with a destination whose close waits for a write in flight cancels the source" do
      test = self()
      {source, _controller} = source(test)
      {dest, sink} = sink(test)
      writer = WritableStream.get_writer(dest)
      _write = Writer.write(writer, "a")
      assert_receive {:write, worker, "a"}
      _close = Writer.close(writer)
      assert :ok = Sink.error(sink, :dest_boom)
      assert :ok = Writer.release_lock(writer)
      assert %{state: :erroring} = slots(dest)

      assert %TypeError{} = error = rejection(ReadableStream.pipe_to(source, dest))
      assert_received {:cancel, ^error}
      send(worker, {:result, :ok})
    end

    # The process of the pipe has the two locks, and a stream stops before
    # its first answer.
    test "with a stream that stopped is a pipe whose stream stopped" do
      test = self()
      {stopped, monitor} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^monitor, :process, ^stopped, :normal}, 5_000

      run = fn source, dest ->
        fn ->
          reader = if is_pid(source), do: reader(source), else: ReadableStream.get_reader(source)
          _writer = if is_struct(dest), do: WritableStream.get_writer(dest, :pipe)
          dest = if is_struct(dest), do: dest.controller_pid, else: dest
          ReadableStreamPipe.run(reader, dest, [], fn -> send(test, :started) end)
        end
        |> Task.async()
        |> Task.await()
      end

      {dest, _sink} = sink(test)
      assert {:error, %TypeError{} = error} = run.(stopped, dest)
      assert_received :started
      assert_received {:abort, ^error}

      {source, _controller} = source(test)
      assert {:error, %TypeError{} = error} = run.(source, stopped)
      assert_received :started
      assert_received {:cancel, ^error}
    end

    defp reader(pid) do
      %Web.ReadableStreamDefaultReader{controller_pid: pid, owner_pid: self(), lock: make_ref()}
    end
  end

  # The sink of a socket closes its stream when the peer closes the
  # connection. The pipe is not the cause of this close.
  describe "a destination that its sink closes" do
    # The pipe is stopped while the two streams change: it gets the close of
    # the destination first, and the source has its last state.
    defp pipe_result(change) do
      test = self()
      {source, controller} = source(test)
      {dest, _sink} = sink(test)

      pipe =
        spawn_link(fn ->
          reader = ReadableStream.get_reader(source)
          _writer = WritableStream.get_writer(dest, :pipe)
          run = ReadableStreamPipe.run(reader, dest.controller_pid, [], fn -> :ok end)
          send(test, {:result, run})
        end)

      # The read of the pipe is in progress.
      Poll.eventually(fn -> not :queue.is_empty(slots(source).read_requests) end)
      true = :erlang.suspend_process(pipe)
      :ok = Web.Stream.close_after_write(dest.controller_pid)
      messages = fn -> pipe |> Process.info(:message_queue_len) |> elem(1) end
      Poll.eventually(fn -> messages.() == 1 end)
      change.(controller)
      true = :erlang.resume_process(pipe)
      assert_receive {:result, result}, 5_000
      refute ReadableStream.locked?(source)
      result
    end

    test "gives an error, and the pipe cancels the source" do
      assert {:error, %TypeError{message: "The destination stream closed" <> _} = error} =
               pipe_result(fn _controller -> :ok end)

      assert_received {:cancel, ^error}
    end

    test "gives no error when the source closed with no more chunks" do
      assert pipe_result(&Source.close/1) == :ok
      refute_received {:cancel, _reason}
    end

    # The sink can close its stream between the first requests of the pipe.
    # The answer `ready` is then not there, and the pipe has no read in
    # progress. The test is the destination: this sequence is thus certain.
    test "gives no error when the source closed before the first read" do
      test = self()
      {source, controller} = source(test)
      dest = spawn_link(fn -> destination(test, :writable) end)

      pipe =
        spawn_link(fn ->
          run = ReadableStreamPipe.run(ReadableStream.get_reader(source), dest, [], fn -> :ok end)
          send(test, {:result, run})
        end)

      assert_receive {:wait_closed, from}, 5_000
      # The pipe waits in its loop.
      Poll.eventually(fn -> Process.info(pipe, :status) == {:status, :waiting} end)
      true = :erlang.suspend_process(pipe)
      GenServer.reply(from, :ok)
      :ok = Source.close(controller)
      true = :erlang.resume_process(pipe)
      assert_receive {:result, :ok}, 5_000
      refute_received {:cancel, _reason}
    end

    defp destination(test, state) do
      receive do
        {:"$gen_call", from, {:pipe_state, :destination}} -> GenServer.reply(from, state)
        {:"$gen_call", from, {:wait_closed, :writer, _pid}} -> send(test, {:wait_closed, from})
        {:"$gen_call", _from, {:ready, _pid}} -> :ok
        {:"$gen_call", from, _close_or_release} -> GenServer.reply(from, :ok)
      end

      destination(test, :closing)
    end

    test "gives an error when the last chunk of the source is lost" do
      assert {:error, %TypeError{}} =
               pipe_result(fn controller ->
                 :ok = Source.enqueue(controller, "last")
                 :ok = Source.close(controller)
               end)

      refute_received {:write, _worker, _chunk}
    end
  end

  describe "a transform stream as the destination" do
    test "with a cancelled readable side cancels the source with the reason" do
      test = self()
      {source, _controller} = source(test)
      transform = Web.TransformStream.new()
      assert :ok = await(ReadableStream.cancel(transform.readable, :gone))

      assert rejection(ReadableStream.pipe_to(source, transform.writable)) == :gone
      assert_received {:cancel, :gone}
    end

    test "of one process, with a cancelled readable side, cancels the source with the reason" do
      # The two sides of a `CompressionStream` are one process: the writable
      # side is errored with the reason of the cancel.
      test = self()
      {source, _controller} = source(test)
      transform = Web.CompressionStream.new("gzip")
      assert :ok = await(ReadableStream.cancel(transform.readable, :gone))

      assert rejection(ReadableStream.pipe_to(source, transform.writable)) == :gone
      assert_received {:cancel, :gone}
    end
  end
end
