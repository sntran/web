defmodule Web.StreamLifetimeTest do
  # These tests set the linger time for the application. Thus they cannot
  # run at the same time as other tests. They count only the processes that
  # the test made: see `Web.Test.Processes`.
  use ExUnit.Case, async: false

  use Web

  alias Web.Test.Poll
  alias Web.Test.Processes
  alias Web.Test.Signals
  alias Web.Test.StreamEngine

  @linger 100
  @count 200

  setup do
    previous = Application.get_env(:web, :linger)
    Application.put_env(:web, :linger, @linger)

    on_exit(fn ->
      if previous == nil do
        Application.delete_env(:web, :linger)
      else
        Application.put_env(:web, :linger, previous)
      end
    end)
  end

  defp assert_down(pid, timeout \\ 2_000) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, timeout
  end

  defp refute_down(pid, time) do
    ref = Process.monitor(pid)
    refute_receive {:DOWN, ^ref, :process, ^pid, _reason}, time
    Process.demonitor(ref, [:flush])
  end

  # Runs `fun` in a process that stops immediately, and returns its result.
  defp in_short_process(fun) do
    parent = self()
    pid = spawn(fn -> send(parent, {:result, self(), fun.()}) end)
    assert_receive {:result, ^pid, result}
    assert_down(pid)
    result
  end

  describe "a readable stream" do
    test "stops after the linger time when it is read to the end" do
      stream = ReadableStream.__with_process__(ReadableStream.from(["a", "b"]))
      assert Enum.to_list(stream) == ["a", "b"]

      assert Process.alive?(stream.controller_pid)
      assert_down(stream.controller_pid)
    end

    test "stays while its owner is alive and its chunks are not read" do
      stream = ReadableStream.__from__("hello")
      refute_down(stream.controller_pid, 4 * @linger)
      assert Web.TestBytes.join(stream) == "hello"
    end

    test "gives safe results after it stopped" do
      stream = ReadableStream.__with_process__(ReadableStream.from(["a"]))
      assert Enum.to_list(stream) == ["a"]
      assert_down(stream.controller_pid)

      refute ReadableStream.locked?(stream)
      assert ReadableStream.disturbed?(stream)
      assert await(ReadableStream.cancel(stream)) == :ok
      assert ReadableStream.get_desired_size(stream.controller_pid) == nil
      assert ReadableStream.release_lock(stream.controller_pid, make_ref()) == :ok

      assert_raise TypeError, ~r/The stream is not available/, fn ->
        ReadableStream.get_reader(stream)
      end

      assert_raise TypeError, ~r/The stream is not available/, fn ->
        ReadableStream.get_reader(stream, mode: "byob")
      end

      assert_raise TypeError, ~r/The stream is not available/, fn ->
        Enum.to_list(stream)
      end
    end

    test "rejects a second read of a body after it stopped" do
      response = Response.new("hello")
      assert await(Response.text(response)) == "hello"
      # A body in memory has no process: the read takes its bytes.
      assert response.body.controller_pid == nil

      assert %TypeError{message: "body already used"} =
               catch_exit(await(Response.text(response)))

      assert %TypeError{message: "body already used"} =
               catch_exit(await(Response.array_buffer(response)))
    end

    test "cancels and stops when the enumeration halts" do
      parent = self()

      stream =
        ReadableStream.new(%{
          pull: fn controller -> ReadableStreamDefaultController.enqueue(controller, "x") end,
          cancel: fn reason -> send(parent, {:cancelled, reason}) end
        })

      assert Enum.take(stream, 2) == ["x", "x"]
      assert_receive {:cancelled, :halted}
      assert_down(stream.controller_pid)
    end

    test "stops the enumerable of from/1 when the enumeration halts" do
      parent = self()

      enumerable =
        Stream.resource(
          fn -> 0 end,
          fn count -> {[count], count + 1} end,
          fn _count -> send(parent, :enumerable_closed) end
        )

      stream = ReadableStream.__with_process__(ReadableStream.from(enumerable))

      assert Enum.take(stream, 3) == [0, 1, 2]
      assert_receive :enumerable_closed
      assert_down(stream.controller_pid)
    end

    test "cancels and stops when its owner stops and no process reads it" do
      parent = self()

      stream =
        in_short_process(fn ->
          ReadableStream.new(%{
            pull: fn controller -> ReadableStreamDefaultController.enqueue(controller, "x") end,
            cancel: fn reason -> send(parent, {:cancelled, reason}) end
          })
        end)

      assert_receive {:cancelled, {:owner_down, :normal}}, 2_000
      assert_down(stream.controller_pid)
    end

    test "continues when a different process reads it in the linger time" do
      response = in_short_process(fn -> Response.new("handed over") end)
      assert await(Response.text(response)) == "handed over"
    end

    test "continues while a different process holds the reader lock" do
      parent = self()

      stream =
        in_short_process(fn ->
          ReadableStream.new(%{
            pull: fn controller -> ReadableStreamDefaultController.enqueue(controller, "x") end,
            cancel: fn reason -> send(parent, {:cancelled, reason}) end
          })
        end)

      reader_process =
        spawn(fn ->
          reader = ReadableStream.get_reader(stream)
          send(parent, {:read, await(ReadableStreamDefaultReader.read(reader))})
          Process.sleep(:infinity)
        end)

      assert_receive {:read, %{value: "x", done: false}}
      refute_down(stream.controller_pid, 4 * @linger)

      # The process that holds the lock stops, and no owner is alive.
      Process.exit(reader_process, :kill)
      assert_receive {:cancelled, {:owner_down, :normal}}, 2_000
      assert_down(stream.controller_pid)
    end

    test "gives the chunks that are not read to a reader after its owner stops" do
      stream = in_short_process(fn -> ReadableStream.from(["a", "b", "c"]) end)
      assert Enum.to_list(stream) == ["a", "b", "c"]
    end

    test "cancels with no linger time when its owner stops with a failure" do
      parent = self()

      owner =
        spawn(fn ->
          stream =
            ReadableStream.__new__(
              %{cancel: fn reason -> send(parent, {:cancelled, reason}) end},
              [linger: 60_000],
              []
            )

          send(parent, {:stream, stream})
          Process.sleep(:infinity)
        end)

      assert_receive {:stream, stream}
      Process.exit(owner, :kill)

      assert_receive {:cancelled, {:owner_down, :killed}}, 1_000
      assert_down(stream.controller_pid, 1_000)
    end

    test "continues for the process that holds the lock when its owner stops with a failure" do
      parent = self()

      owner =
        spawn(fn ->
          stream =
            ReadableStream.__new__(
              %{
                pull: fn controller ->
                  ReadableStreamDefaultController.enqueue(controller, "x")
                end,
                cancel: fn reason -> send(parent, {:cancelled, reason}) end
              },
              [linger: 60_000],
              []
            )

          send(parent, {:stream, stream})
          Process.sleep(:infinity)
        end)

      assert_receive {:stream, stream}
      reader = ReadableStream.get_reader(stream)
      Process.exit(owner, :kill)

      refute_receive {:cancelled, _reason}, 2 * @linger
      assert await(ReadableStreamDefaultReader.read(reader)) == %{value: "x", done: false}

      # No owner is alive. Thus the stream cancels when the lock is released.
      ReadableStreamDefaultReader.release_lock(reader)
      assert_receive {:cancelled, {:owner_down, :killed}}, 1_000
      assert_down(stream.controller_pid, 1_000)
    end

    test "has no link to the process that made it" do
      parent = self()

      creator =
        spawn(fn ->
          send(parent, {:stream, ReadableStream.new(%{})})
          Process.sleep(:infinity)
        end)

      assert_receive {:stream, stream}
      Process.exit(stream.controller_pid, :kill)
      assert_down(stream.controller_pid)

      refute_down(creator, @linger)
      Process.exit(creator, :kill)
    end
  end

  # The linger time 0: a stream that no process keeps stops at once. After
  # the last chunk, a reader needs one more read, and a slow reader does it
  # much later: for example, a server that writes the last chunk to a slow
  # client before the next read. See `tla/StreamLifetime.tla`.
  describe "a complete stream with a reader lock" do
    setup do
      Application.put_env(:web, :linger, 0)
      :ok
    end

    defp gated_stream(test) do
      ReadableStream.new(%{start: fn controller -> send(test, {:controller, controller}) end})
    end

    test "stays until the reader gets done" do
      stream =
        ReadableStream.new(%{
          start: fn controller ->
            ReadableStreamDefaultController.enqueue(controller, "a")
            ReadableStreamDefaultController.close(controller)
          end
        })

      reader = ReadableStream.get_reader(stream)
      assert %{done: false, value: "a"} = await(ReadableStreamDefaultReader.read(reader))

      # The stream does the timer step of a linger time 0 before the next
      # call.
      assert {:closed, %{end_read: false}} = :sys.get_state(stream.controller_pid)
      assert %{done: true} = await(ReadableStreamDefaultReader.read(reader))
      assert_down(stream.controller_pid)
    end

    # A reader that took the last chunk, and that then cancels, does not read
    # the end.
    test "stops after a cancel of the reader that did not get the end" do
      stream =
        ReadableStream.new(%{
          start: fn controller ->
            ReadableStreamDefaultController.enqueue(controller, "a")
            ReadableStreamDefaultController.close(controller)
          end
        })

      reader = ReadableStream.get_reader(stream)
      assert %{done: false, value: "a"} = await(ReadableStreamDefaultReader.read(reader))
      assert {:closed, %{end_read: false}} = :sys.get_state(stream.controller_pid)
      assert await(ReadableStreamDefaultReader.cancel(reader)) == :ok
      assert_down(stream.controller_pid)

      stream = gated_stream(self())
      assert_receive {:controller, controller}
      reader = ReadableStream.get_reader(stream)
      ReadableStreamDefaultController.error(controller, :source_failure)

      assert catch_exit(await(ReadableStreamDefaultReader.cancel(reader))) == :source_failure
      assert_down(stream.controller_pid)
    end

    test "stays until the reader gets the error" do
      stream = gated_stream(self())
      assert_receive {:controller, controller}
      reader = ReadableStream.get_reader(stream)
      ReadableStreamDefaultController.error(controller, :source_failure)

      assert {:errored, %{end_read: false}} = :sys.get_state(stream.controller_pid)
      assert catch_exit(await(ReadableStreamDefaultReader.read(reader))) == :source_failure
      assert_down(stream.controller_pid)
    end

    test "stops when a read that waits gets done at the close" do
      stream = gated_stream(self())
      assert_receive {:controller, controller}
      reader = ReadableStream.get_reader(stream)
      read = ReadableStreamDefaultReader.read(reader)

      Poll.eventually(fn ->
        {_state, data} = :sys.get_state(stream.controller_pid)
        not :queue.is_empty(data.read_requests)
      end)

      ReadableStreamDefaultController.close(controller)
      assert %{done: true} = await(read)
      assert_down(stream.controller_pid)
    end

    # A cancel keeps the lock, as in the Streams Standard, but the process
    # that cancelled does not wait for the end.
    test "stops after a cancel of the reader" do
      stream = gated_stream(self())
      reader = ReadableStream.get_reader(stream)
      await(ReadableStreamDefaultReader.cancel(reader, :not_needed))
      assert_down(stream.controller_pid)
    end
  end

  describe "a stream with the option :unread_timeout" do
    defp counting_source(parent) do
      %{
        pull: fn controller -> ReadableStreamDefaultController.enqueue(controller, "x") end,
        cancel: fn reason -> send(parent, {:cancelled, reason}) end
      }
    end

    test "goes to the errored state and stops when no process reads it" do
      stream = ReadableStream.__new__(counting_source(self()), [unread_timeout: 50], [])

      assert_receive {:cancelled, %TypeError{message: message}}, 2_000
      assert message =~ "The stream was not read in 50 ms"
      assert_down(stream.controller_pid)

      assert_raise TypeError, ~r/The stream is not available/, fn -> Enum.take(stream, 1) end
    end

    test "discards its chunks and stops when it is closed and no process reads it" do
      stream = ReadableStream.from_enumerable(["a", "b"], unread_timeout: 50, high_water_mark: 5)
      assert_down(stream.controller_pid)
    end

    test "continues when a process started to read it" do
      stream = ReadableStream.__new__(counting_source(self()), [unread_timeout: 50], [])
      reader = ReadableStream.get_reader(stream)
      assert await(ReadableStreamDefaultReader.read(reader)) == %{value: "x", done: false}

      refute_receive {:cancelled, _reason}, 200
      assert await(ReadableStreamDefaultReader.read(reader)) == %{value: "x", done: false}
    end

    test "continues while a process holds its lock" do
      stream = ReadableStream.__new__(counting_source(self()), [unread_timeout: 50], [])
      _reader = ReadableStream.get_reader(stream)

      refute_receive {:cancelled, _reason}, 200
      assert Process.alive?(stream.controller_pid)
    end
  end

  describe "an errored stream" do
    test "stops after the linger time, also with chunks in its queue" do
      stream =
        ReadableStream.new(%{
          start: fn controller ->
            ReadableStreamDefaultController.enqueue(controller, "not read")
            ReadableStreamDefaultController.error(controller, :source_failure)
          end
        })

      assert_down(stream.controller_pid)
    end
  end

  describe "from/1" do
    # An enumeration reads a stream with no process in the process of the
    # enumeration. The stream process reads the same enumerables.
    test "accepts an enumerable that halts itself" do
      for from <- [&ReadableStream.from/1, &ReadableStream.from_enumerable(&1, [])] do
        assert Enum.to_list(from.(Stream.take([1, 2, 3], 2))) == [1, 2]
        assert Enum.to_list(from.(Stream.take([1, 2, 3], 0))) == []
        assert Enum.to_list(from.(Stream.take_while([1, 2, 3], &(&1 < 3)))) == [1, 2]

        infinite = Stream.repeatedly(fn -> "x" end)
        assert Enum.to_list(from.(Stream.take(infinite, 3))) == ["x", "x", "x"]
      end
    end

    test "accepts the chunks nil and :done" do
      assert Enum.to_list(ReadableStream.from([nil, :done, "a"])) == [nil, :done, "a"]
    end

    test "puts the stream in the errored state when the enumerable raises" do
      import ExUnit.CaptureLog

      enumerable =
        Stream.map([1, 2], fn
          1 -> 1
          2 -> raise "enumerable failure"
        end)

      stream = ReadableStream.from(enumerable)
      reader = ReadableStream.get_reader(stream)

      capture_log(fn ->
        assert await(ReadableStreamDefaultReader.read(reader)) == %{value: 1, done: false}

        assert %RuntimeError{message: "enumerable failure"} =
                 catch_exit(await(ReadableStreamDefaultReader.read(reader)))
      end)
    end
  end

  describe "from/1 with an enumerable that exits" do
    test "puts the stream in the errored state with the exit reason" do
      import ExUnit.CaptureLog

      stream = ReadableStream.from(Stream.map([1], fn _ -> exit(:enumerable_exit) end))
      reader = ReadableStream.get_reader(stream)

      capture_log(fn ->
        assert :enumerable_exit = catch_exit(await(ReadableStreamDefaultReader.read(reader)))
      end)
    end
  end

  describe "a pipe" do
    # A source that has no end, and tells the test when it is cancelled.
    defp endless_source(parent) do
      %{
        pull: fn controller -> ReadableStreamDefaultController.enqueue(controller, "x") end,
        cancel: fn reason -> send(parent, {:cancelled, reason}) end
      }
    end

    test "ends when its owner stops with a failure and its source has no end" do
      parent = self()

      owner =
        spawn(fn ->
          source = ReadableStream.new(endless_source(parent))
          sink = WritableStream.new(%{write: fn _chunk, _controller -> :ok end})
          ReadableStream.pipe_to(source, sink)
          send(parent, {:streams, source, sink})
          Process.sleep(:infinity)
        end)

      assert_receive {:streams, source, sink}
      Process.exit(owner, :kill)

      assert_receive {:cancelled, _reason}, 2_000
      assert_down(sink.controller_pid)
      assert_down(source.controller_pid)
    end

    test "ends after the linger time when its owner stops and no process reads its result" do
      parent = self()

      {source, result} =
        in_short_process(fn ->
          source = ReadableStream.new(endless_source(parent))

          # The transform discards each chunk. Thus the pipe gets no backpressure.
          discard = TransformStream.new(%{transform: fn _chunk, _controller -> :ok end})
          {source, ReadableStream.pipe_through(source, discard)}
        end)

      assert_receive {:cancelled, _reason}, 2_000
      assert_down(result.controller_pid)
      assert_down(source.controller_pid)
    end

    test "continues when a different process reads its result" do
      result =
        in_short_process(fn ->
          ReadableStream.from(["a", "b", "c"])
          |> ReadableStream.pipe_through(TransformStream.new(%{}))
        end)

      reader = ReadableStream.get_reader(result)

      # This is a negative check on a time limit: the stream must not stop
      # after the linger time. Thus the test waits for more than that time.
      refute_down(result.controller_pid, 4 * @linger)

      assert await(ReadableStreamDefaultReader.read(reader)) == %{value: "a", done: false}
      ReadableStreamDefaultReader.release_lock(reader)
      assert Enum.to_list(result) == ["b", "c"]
    end

    test "continues while the owner of its destination is alive" do
      parent = self()

      source = in_short_process(fn -> ReadableStream.from(1..50) end)

      sink =
        WritableStream.new(%{
          # A slow sink: the pipe continues for more than the linger time.
          write: fn chunk, _controller ->
            Process.sleep(10)
            send(parent, {:written, chunk})
          end
        })

      assert await(ReadableStream.pipe_to(source, sink)) == :ok
      assert_received {:written, 50}
    end

    test "rejects when the readable stream stopped" do
      source = ReadableStream.__with_process__(ReadableStream.from(["a"]))
      assert Enum.to_list(source) == ["a"]
      assert_down(source.controller_pid)

      sink = WritableStream.new()

      assert %TypeError{message: message} =
               catch_exit(await(ReadableStream.pipe_to(source, sink)))

      assert message =~ "The stream is not available"
    end

    test "rejects when the writable stream stopped" do
      sink = WritableStream.new()
      assert await(WritableStream.close(sink)) == :ok
      assert_down(sink.controller_pid)

      source = ReadableStream.from(["a"])

      assert %TypeError{message: message} =
               catch_exit(await(ReadableStream.pipe_to(source, sink)))

      assert message =~ "The stream is not available"
    end
  end

  describe "a transform stream" do
    test "keeps its readable side while a different process holds the writer of its writable side" do
      transform = in_short_process(fn -> TransformStream.new() end)
      writer = WritableStream.get_writer(transform.writable)

      # The two sides are two processes. The lock of the writable side keeps
      # the readable side also. This is a negative check on a time limit:
      # the readable side must not stop after the linger time. Thus the test
      # waits for more than that time.
      refute_down(transform.readable.controller_pid, 4 * @linger)

      write = WritableStreamDefaultWriter.write(writer, :chunk)
      reader = ReadableStream.get_reader(transform.readable)
      assert await(ReadableStreamDefaultReader.read(reader)) == %{value: :chunk, done: false}
      assert await(write) == :ok
    end
  end

  describe "a text decoder" do
    test "stops its state process when its owner stops" do
      # A call with `stream: true` that keeps bytes starts the process.
      {decoder, pid} =
        in_short_process(fn ->
          decoder = TextDecoder.new()
          "" = TextDecoder.decode(decoder, <<0xE2>>, %{stream: true})
          {decoder, TextDecoder.State.whereis(decoder.ref)}
        end)

      assert_down(pid)

      assert_raise TypeError, ~r/The TextDecoder is not available/, fn ->
        TextDecoder.decode(decoder, "a")
      end

      assert TextDecoder.dispose(decoder) == :ok

      # `dispose/1` can find the process just before its stop. The stop of
      # a process that stopped is not an error.
      assert TextDecoder.State.stop(pid) == :ok
    end

    test "stops its state process when its stream is cancelled" do
      processes = Processes.track()

      for _ <- 1..@count do
        stream = TextDecoderStream.new()
        assert await(ReadableStream.cancel(stream.readable, :not_necessary)) == :ok
      end

      Processes.assert_stopped(processes)
    end
  end

  describe "a writable stream" do
    test "stops after the linger time when it is closed, also with a writer lock" do
      stream = WritableStream.new(%{write: fn _chunk, _controller -> :ok end})
      writer = WritableStream.get_writer(stream)

      assert await(WritableStreamDefaultWriter.write(writer, "x")) == :ok
      assert await(WritableStreamDefaultWriter.close(writer)) == :ok
      assert_down(stream.controller_pid)
    end

    test "gives safe results after it stopped" do
      stream = WritableStream.new()
      writer = WritableStream.get_writer(stream)
      assert await(WritableStreamDefaultWriter.close(writer)) == :ok
      assert_down(stream.controller_pid)

      refute WritableStream.locked?(stream)
      assert StreamEngine.desired_size(stream) == nil
      assert WritableStreamDefaultWriter.desired_size(writer) == nil
      assert WritableStreamDefaultWriter.release_lock(writer) == :ok
      assert await(WritableStream.close(stream)) == :ok
      assert await(WritableStream.abort(stream, :late)) == :ok
      assert StreamEngine.ready(stream.controller_pid, self()) == {:error, :released}

      assert %TypeError{message: message} =
               catch_exit(await(WritableStreamDefaultWriter.write(writer, "late")))

      assert message =~ "The stream is not available"

      assert_raise TypeError, ~r/The stream is not available/, fn ->
        WritableStream.get_writer(stream)
      end
    end

    test "aborts and stops when its owner stops" do
      parent = self()

      stream =
        in_short_process(fn ->
          WritableStream.new(%{abort: fn reason -> send(parent, {:aborted, reason}) end})
        end)

      assert_receive {:aborted, {:owner_down, :normal}}, 2_000
      assert_down(stream.controller_pid)
    end

    test "stays while its owner is alive" do
      stream = WritableStream.new()
      refute_down(stream.controller_pid, 4 * @linger)
    end
  end

  describe "a transferred stream" do
    # The original stream belongs to the test. The new stream belongs to the
    # process that calls `structured_clone/2`.
    defp transfer_in_short_process(stream) do
      in_short_process(fn -> Web.structured_clone(stream, transfer: [stream]) end)
    end

    test "cancels the original readable stream when its owner stops" do
      parent = self()

      original =
        ReadableStream.new(%{cancel: fn reason -> send(parent, {:cancelled, reason}) end})

      stream = transfer_in_short_process(original)

      assert_receive {:cancelled, {:owner_down, :normal}}, 2_000
      assert_down(stream.controller_pid)
    end

    test "aborts the original writable stream when its owner stops" do
      parent = self()
      original = WritableStream.new(%{abort: fn reason -> send(parent, {:aborted, reason}) end})
      stream = transfer_in_short_process(original)

      assert_receive {:aborted, {:owner_down, :normal}}, 2_000
      assert_down(stream.controller_pid)
    end

    test "that stops sends the abort that waits for a write of the original stream" do
      parent = self()

      original =
        WritableStream.new(%{
          write: fn _chunk, _controller ->
            send(parent, {:write, self()})
            receive(do: (:go -> :ok))
          end,
          abort: fn reason -> send(parent, {:aborted, reason}) end
        })

      stream =
        in_short_process(fn ->
          stream = Web.structured_clone(original, transfer: [original])
          writer = WritableStream.get_writer(stream)
          await(WritableStreamDefaultWriter.write(writer, "slow"))
          WritableStreamDefaultWriter.abort(writer, "stop")
          WritableStreamDefaultWriter.release_lock(writer)
          stream
        end)

      assert_receive {:write, sink}
      assert_down(stream.controller_pid)
      refute_receive {:aborted, _reason}, 2 * @linger

      send(sink, :go)
      assert_receive {:aborted, "stop"}, 2_000
    end

    test "that a message port gives to a different process belongs to that process" do
      %{port1: port1, port2: port2} = MessageChannel.new()
      parent = self()
      MessagePort.onmessage(port2, fn event -> send(parent, {:stream, event.data}) end)

      original = ReadableStream.from(["kept"])
      writable = WritableStream.new()
      transform = TransformStream.new()
      message = [original, writable, transform]

      sender =
        spawn(fn ->
          %{port1: moved} = Web.structured_clone(%{port1: port1}, transfer: [port1])
          :ok = MessagePort.post_message(moved, message, message)
        end)

      assert_down(sender)
      assert_receive {:stream, [stream, new_writable, new_transform]}, 2_000
      # The server of the port keeps the streams until the delivery.
      MessagePort.close(port2)
      assert_down(port2.address)

      for pid <- [
            stream.controller_pid,
            new_writable.controller_pid,
            new_transform.readable.controller_pid,
            new_transform.writable.controller_pid
          ] do
        refute_down(pid, 4 * @linger)
      end

      assert Enum.to_list(stream) == ["kept"]
    end
  end

  describe "a callback of a stream" do
    test "gives its thrown value to the cancel promise, and the stream closes" do
      stream = ReadableStream.new(%{cancel: fn _reason -> raise "no cancel" end})

      assert %RuntimeError{message: "no cancel"} =
               catch_exit(await(ReadableStream.cancel(stream, :not_necessary)))

      assert Process.alive?(stream.controller_pid)
      assert ReadableStream.__get_slots__(stream.controller_pid).state == :closed
    end

    test "gives its thrown value to the close promise, and the stream is errored" do
      stream = WritableStream.new(%{close: fn _controller -> throw(:no_close) end})

      assert catch_exit(await(WritableStream.close(stream))) == :no_close
      assert Process.alive?(stream.controller_pid)
      assert WritableStream.__get_slots__(stream.controller_pid).state == :errored
    end

    test "does not stop the stream when the owner stops and the cancel callback fails" do
      test = self()

      for fail <- [fn _reason -> raise "no cancel" end, fn _reason -> throw(:no_cancel) end] do
        owner =
          spawn(fn ->
            send(test, {:stream, ReadableStream.new(%{cancel: fail})})

            receive do
              :stop -> :ok
            end
          end)

        # The monitor comes before the stop of the owner: the stream can stop
        # soon after its owner.
        assert_receive {:stream, stream}
        monitor = Signals.monitor(stream.controller_pid)
        send(owner, :stop)
        assert_receive {:DOWN, ^monitor, :process, _pid, :normal}, 2_000
      end
    end

    test "makes promises and streams that the stream owns" do
      parent = self()

      stream =
        ReadableStream.new(%{
          start: fn controller ->
            send(parent, {:owner, Web.Promise.owner()})
            ReadableStreamDefaultController.close(controller)
          end
        })

      assert_receive {:owner, owner}
      assert owner == stream.controller_pid
    end
  end

  describe "a process that stays alive" do
    test "does not keep the streams that it read to the end" do
      processes = Processes.track()

      for _ <- 1..@count do
        assert Enum.to_list(ReadableStream.from(["a", "b"])) == ["a", "b"]
      end

      Processes.assert_stopped(processes)
    end

    test "does not keep the response bodies that it read" do
      processes = Processes.track()

      for _ <- 1..@count do
        assert await(Response.text(Response.new("hello"))) == "hello"
      end

      Processes.assert_stopped(processes)
    end

    test "does not keep a pipeline that it read to the end" do
      processes = Processes.track()

      for _ <- 1..@count do
        result =
          ["a", "b"]
          |> ReadableStream.from()
          |> ReadableStream.pipe_through(TextEncoderStream.new())
          |> ReadableStream.pipe_through(TextDecoderStream.new())
          |> Enum.join()

        assert result == "ab"
      end

      Processes.assert_stopped(processes)
    end

    test "does not keep the two branches of a clone that it read" do
      processes = Processes.track()

      for _ <- 1..@count do
        {first, second} = Response.clone(Response.new("hello"))
        assert await(Response.text(first)) == "hello"
        assert await(Response.text(second)) == "hello"
      end

      Processes.assert_stopped(processes)
    end

    test "does not keep a stream that it read in part" do
      processes = Processes.track()

      for _ <- 1..@count do
        stream = ReadableStream.from(Stream.repeatedly(fn -> "x" end))
        assert Enum.take(stream, 2) == ["x", "x"]
      end

      Processes.assert_stopped(processes)
    end

    test "does not keep the writable streams that it closed" do
      processes = Processes.track()

      for _ <- 1..@count do
        stream = WritableStream.new(%{write: fn _chunk, _controller -> :ok end})
        writer = WritableStream.get_writer(stream)
        assert await(WritableStreamDefaultWriter.write(writer, "x")) == :ok
        assert await(WritableStreamDefaultWriter.close(writer)) == :ok
      end

      Processes.assert_stopped(processes)
    end
  end

  describe "a process that stops" do
    test "does not leave the response bodies that it did not read" do
      processes = Processes.track()

      for _ <- 1..@count do
        in_short_process(fn -> Response.new("not read") end)
      end

      Processes.assert_stopped(processes)
    end

    test "does not leave the streams that it read in part" do
      processes = Processes.track()

      for _ <- 1..@count do
        in_short_process(fn ->
          reader =
            ReadableStream.get_reader(ReadableStream.from(Stream.repeatedly(fn -> "x" end)))

          await(ReadableStreamDefaultReader.read(reader))
        end)
      end

      Processes.assert_stopped(processes)
    end
  end
end
