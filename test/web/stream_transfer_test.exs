defmodule Web.StreamTransferTest do
  # The transfer of a stream: a `Web.ReadableStream`, a `Web.WritableStream`,
  # or a `Web.TransformStream` in the transfer list of
  # `Web.structured_clone/2` and of `Web.MessagePort.post_message/3`. See
  # `Web.Internal.StreamTransfer`, "Transferred streams" in `Web.Stream`, and
  # `tla/StreamTransfer.tla`.
  use ExUnit.Case, async: true
  use Web

  alias Web.Internal.StreamTransfer
  alias Web.ReadableStreamDefaultController, as: Controller
  alias Web.ReadableStreamDefaultReader, as: Reader
  alias Web.WritableStreamDefaultController, as: SinkController
  alias Web.WritableStreamDefaultWriter, as: Writer

  @gone "The original stream of the transfer stopped."

  defp transfer(stream), do: Web.structured_clone(stream, transfer: [stream])
  defp rejection(promise), do: catch_exit(await(promise))
  defp read(reader), do: await(Reader.read(reader))

  defp data_clone_error(fun) do
    error = assert_raise DOMException, fun
    assert error.name == "DataCloneError"
    error.message
  end

  # The result of `promise` when it settles within `time`, or `:waits`.
  defp settled(promise, time \\ 2_000) do
    task = Task.async(fn -> Web.Promise.wait(promise) end)

    case Task.yield(task, time) || Task.shutdown(task) do
      {:ok, outcome} -> outcome
      nil -> :waits
    end
  end

  # A sink that tells the test each event. A write of the chunk `:hold`
  # waits for the message `:go`.
  defp recording_sink(test, extra \\ %{}) do
    Map.merge(
      %{
        write: fn chunk, _controller ->
          send(test, {:write, self(), chunk})
          if chunk == :hold, do: receive(do: (:go -> :ok))
        end,
        close: fn _controller -> send(test, :close) end,
        abort: fn reason -> send(test, {:abort, reason}) end
      },
      extra
    )
  end

  describe "the transfer list" do
    test "a locked stream cannot be transferred, and nothing in the list moves" do
      buffer = ArrayBuffer.new("abc")
      readable = ReadableStream.new()
      _reader = ReadableStream.get_reader(readable)
      writable = WritableStream.new()
      _writer = WritableStream.get_writer(writable)

      assert data_clone_error(fn ->
               Web.structured_clone(readable, transfer: [buffer, readable])
             end) == "A Web.ReadableStream that is locked cannot be transferred."

      assert data_clone_error(fn -> transfer(writable) end) ==
               "A Web.WritableStream that is locked cannot be transferred."

      refute ArrayBuffer.detached?(buffer)
    end

    test "a stream that is not in the list cannot be cloned" do
      for stream <- [ReadableStream.new(), WritableStream.new(), TransformStream.new()] do
        assert data_clone_error(fn -> Web.structured_clone(%{"stream" => stream}) end) ==
                 "A #{inspect(stream.__struct__)} cannot be cloned. Put it in the transfer list."

        refute StreamTransfer.locked?(stream)
      end
    end

    test "a stream that stopped cannot be transferred, and the streams before it are not locked" do
      first = ReadableStream.new()
      stopped = ReadableStream.new()
      ref = Process.monitor(stopped.controller_pid)
      Process.exit(stopped.controller_pid, :kill)
      assert_receive {:DOWN, ^ref, :process, _pid, :killed}

      transform = TransformStream.new()

      assert data_clone_error(fn ->
               Web.structured_clone(nil, transfer: [first, transform, stopped])
             end) == "A Web.ReadableStream that is locked cannot be transferred."

      refute ReadableStream.locked?(first)
      refute ReadableStream.locked?(transform.readable)
      refute WritableStream.locked?(transform.writable)
    end

    test "a stream with no process transfers" do
      body = Response.new("all the bytes").body
      assert body.controller_pid == nil

      %{"body" => stream} = Web.structured_clone(%{"body" => body}, transfer: [body])

      assert ReadableStream.locked?(body)
      assert Web.TestBytes.join(stream) == "all the bytes"
    end

    test "a buffer, a port, and a stream keep their places in the message" do
      test = self()
      %{port1: port1, port2: port2} = MessageChannel.new()
      MessagePort.onmessage(port1, fn event -> send(test, {:back, event.data}) end)
      %{port1: from, port2: to} = MessageChannel.new()
      MessagePort.onmessage(to, fn event -> send(test, {:event, event}) end)

      buffer = ArrayBuffer.new("bytes")
      stream = ReadableStream.from(["chunk"])
      message = %{"buffer" => buffer, "port" => port2, "stream" => stream}
      :ok = MessagePort.post_message(from, message, [buffer, port2, stream])

      assert_receive {:event, %{data: data, ports: [port]}}
      assert data["port"] == port
      assert ArrayBuffer.data(data["buffer"]) == "bytes"
      assert ArrayBuffer.detached?(buffer)
      assert Enum.to_list(data["stream"]) == ["chunk"]

      :ok = MessagePort.post_message(port, "back")
      assert_receive {:back, "back"}
    end
  end

  describe "a ReadableStream" do
    test "the new stream gives a clone of each chunk, and the original stream is locked" do
      buffer = ArrayBuffer.new("abc")

      original =
        ReadableStream.new(%{
          start: fn controller ->
            Controller.enqueue(controller, %{"buffer" => buffer, "list" => [1, 2]})
            Controller.enqueue(controller, "last")
            Controller.close(controller)
          end
        })

      stream = transfer(original)

      assert ReadableStream.locked?(original)
      refute ReadableStream.locked?(stream)

      reader = ReadableStream.get_reader(stream)
      assert %{value: %{"buffer" => copy, "list" => [1, 2]}, done: false} = read(reader)
      assert ArrayBuffer.data(copy) == "abc"
      assert copy.id != buffer.id
      refute ArrayBuffer.detached?(buffer)
      assert read(reader) == %{value: "last", done: false}
      assert read(reader) == %{value: nil, done: true}
    end

    test "the transfer reads one chunk ahead, and a pull takes it" do
      test = self()
      pulls = :counters.new(1, [])

      original =
        ReadableStream.new(
          %{
            pull: fn controller ->
              :counters.add(pulls, 1, 1)
              count = :counters.get(pulls, 1)
              Controller.enqueue(controller, count)
              send(test, {:pull, count})
            end
          },
          high_water_mark: 0
        )

      reader = original |> transfer() |> ReadableStream.get_reader()
      assert_receive {:pull, 1}
      refute_receive {:pull, 2}, 100

      assert read(reader) == %{value: 1, done: false}
      assert_receive {:pull, 2}
      refute_receive {:pull, 3}, 100
    end

    test "a chunk that cannot be cloned errors the two sides" do
      test = self()

      original =
        ReadableStream.new(%{
          start: fn controller -> Controller.enqueue(controller, test) end,
          cancel: fn reason -> send(test, {:cancel, reason}) end
        })

      reader = original |> transfer() |> ReadableStream.get_reader()

      assert %DOMException{name: "DataCloneError", message: "A pid cannot be cloned."} =
               rejection(Reader.read(reader))

      assert_receive {:cancel, %DOMException{name: "DataCloneError"}}
    end

    test "an error of the original stream comes with a clone of its reason" do
      buffer = ArrayBuffer.new("why")
      test = self()

      for {reason, check} <- [
            {%{"buffer" => buffer}, &(ArrayBuffer.data(&1["buffer"]) == "why")},
            {test, &match?(%DOMException{name: "DataCloneError"}, &1)}
          ] do
        original =
          ReadableStream.new(%{start: fn controller -> Controller.error(controller, reason) end})

        reader = original |> transfer() |> ReadableStream.get_reader()
        assert check.(rejection(Reader.read(reader)))
      end

      refute ArrayBuffer.detached?(buffer)
    end

    test "a cancel sends a clone of the reason to the original stream, and does not wait" do
      test = self()

      original =
        ReadableStream.new(%{
          cancel: fn reason ->
            send(test, {:cancel, self(), reason})
            receive(do: (:go -> :ok))
          end
        })

      reader = original |> transfer() |> ReadableStream.get_reader()
      buffer = ArrayBuffer.new("reason")
      cancel = Reader.cancel(reader, %{"buffer" => buffer})

      assert_receive {:cancel, worker, %{"buffer" => copy}}
      assert ArrayBuffer.data(copy) == "reason"
      assert copy.id != buffer.id
      assert {:fulfilled, _value} = settled(cancel)
      assert read(reader) == %{value: nil, done: true}
      send(worker, :go)
    end

    test "a cancel with a reason that cannot be cloned rejects, and cancels the original stream" do
      test = self()
      original = ReadableStream.new(%{cancel: fn reason -> send(test, {:cancel, reason}) end})
      reader = original |> transfer() |> ReadableStream.get_reader()

      assert %DOMException{name: "DataCloneError"} = rejection(Reader.cancel(reader, test))
      assert_receive {:cancel, %DOMException{name: "DataCloneError"}}
    end

    test "the stop of the original stream errors the new stream" do
      original = ReadableStream.new()
      reader = original |> transfer() |> ReadableStream.get_reader()
      read = Reader.read(reader)

      Process.exit(original.controller_pid, :kill)

      assert %TypeError{message: @gone} = rejection(read)
    end

    test "after the stop of the original stream, the new stream gives the chunk that it holds" do
      test = self()

      original =
        ReadableStream.new(
          %{
            pull: fn controller ->
              Controller.enqueue(controller, "held")
              send(test, :enqueued)
            end
          },
          high_water_mark: 0
        )

      reader = original |> transfer() |> ReadableStream.get_reader()
      assert_receive :enqueued
      Process.exit(original.controller_pid, :kill)

      assert read(reader) == %{value: "held", done: false}
      assert %TypeError{message: @gone} = rejection(Reader.read(reader))
    end

    test "goes through a message port, and the receiver reads it after the sender stopped" do
      %{port1: port1, port2: port2} = MessageChannel.new()
      test = self()
      MessagePort.onmessage(port2, fn event -> send(test, {:stream, event.data}) end)

      # The sender can stop before a later call of `Process.monitor/1`, and
      # the reason of DOWN is then `:noproc`. Thus `spawn_monitor/1` starts
      # the process and its monitor in one step.
      {sender, ref} =
        spawn_monitor(fn ->
          stream = ReadableStream.from(["a", "b"])
          :ok = MessagePort.post_message(port1, stream, [stream])
        end)

      assert_receive {:DOWN, ^ref, :process, ^sender, :normal}
      assert_receive {:stream, %ReadableStream{} = stream}
      assert Enum.to_list(stream) == ["a", "b"]
    end
  end

  describe "a WritableStream" do
    test "the writes reach the original stream as clones, in their sequence, and then the close" do
      original = WritableStream.new(recording_sink(self()))
      stream = transfer(original)

      assert WritableStream.locked?(original)
      refute WritableStream.locked?(stream)

      buffer = ArrayBuffer.new("abc")
      writer = WritableStream.get_writer(stream)
      assert Writer.desired_size(writer) == 1
      Writer.write(writer, %{"buffer" => buffer})
      Writer.write(writer, "second")
      assert {:fulfilled, _value} = settled(Writer.close(writer))

      assert_receive {:write, _worker, %{"buffer" => copy}}
      assert ArrayBuffer.data(copy) == "abc"
      assert copy.id != buffer.id
      refute ArrayBuffer.detached?(buffer)
      assert_receive {:write, _worker, "second"}
      assert_receive :close
    end

    test "a write waits until the original stream is ready, and not for its write" do
      original = WritableStream.new(recording_sink(self()))
      writer = original |> transfer() |> WritableStream.get_writer()

      assert {:fulfilled, _value} = settled(Writer.write(writer, :hold))
      assert_receive {:write, sink, :hold}

      second = Writer.write(writer, "second")
      assert settled(second, 100) == :waits
      refute_receive {:write, _worker, "second"}, 50

      send(sink, :go)
      assert {:fulfilled, _value} = settled(second)
      assert_receive {:write, _worker, "second"}
    end

    test "a chunk that cannot be cloned rejects the write, and aborts the original stream" do
      test = self()
      original = WritableStream.new(recording_sink(test))
      writer = original |> transfer() |> WritableStream.get_writer()

      assert %DOMException{name: "DataCloneError"} = rejection(Writer.write(writer, test))
      assert %DOMException{name: "DataCloneError"} = rejection(Writer.closed(writer))
      assert_receive {:abort, %DOMException{name: "DataCloneError"}}
    end

    test "an abort comes to the original stream after its writes, with a clone of the reason" do
      original = WritableStream.new(recording_sink(self()), high_water_mark: 2)
      writer = original |> transfer() |> WritableStream.get_writer()

      Writer.write(writer, :hold)
      assert_receive {:write, sink, :hold}
      # The original stream has this chunk in its queue: the abort waits for it.
      assert {:fulfilled, _value} = settled(Writer.write(writer, "queued"))
      buffer = ArrayBuffer.new("reason")
      abort = Writer.abort(writer, %{"buffer" => buffer})
      assert {:fulfilled, _value} = settled(abort)
      refute_receive {:abort, _reason}, 100

      send(sink, :go)
      assert_receive {:write, _worker, "queued"}
      assert_receive {:abort, %{"buffer" => copy}}
      assert ArrayBuffer.data(copy) == "reason"
      assert copy.id != buffer.id
    end

    test "an abort after a chunk that cannot be cloned keeps the DataCloneError for the original stream" do
      test = self()
      original = WritableStream.new(recording_sink(test), high_water_mark: 2)
      writer = original |> transfer() |> WritableStream.get_writer()

      Writer.write(writer, :hold)
      assert_receive {:write, first, :hold}
      assert {:fulfilled, _value} = settled(Writer.write(writer, :hold))
      bad = Writer.write(writer, test)
      abort = Writer.abort(writer, "reason")

      send(first, :go)
      assert %DOMException{name: "DataCloneError"} = rejection(bad)
      assert {:fulfilled, _value} = settled(abort)
      assert_receive {:write, second, :hold}
      refute_received {:abort, _reason}

      send(second, :go)
      assert_receive {:abort, %DOMException{name: "DataCloneError"}}
    end

    test "an abort with a reason that cannot be cloned rejects, and aborts the original stream" do
      test = self()
      original = WritableStream.new(recording_sink(test))
      writer = original |> transfer() |> WritableStream.get_writer()

      assert %DOMException{name: "DataCloneError"} = rejection(Writer.abort(writer, test))
      assert_receive {:abort, %DOMException{name: "DataCloneError"}}
    end

    test "an error of the original stream comes with a clone of its reason" do
      test = self()

      for {reason, check} <- [
            {%{"code" => 7}, &(&1 == %{"code" => 7})},
            {test, &match?(%DOMException{name: "DataCloneError"}, &1)}
          ] do
        original =
          WritableStream.new(%{start: fn controller -> send(test, {:controller, controller}) end})

        writer = original |> transfer() |> WritableStream.get_writer()
        assert_receive {:controller, controller}
        SinkController.error(controller, reason)

        assert check.(rejection(Writer.closed(writer)))
      end
    end

    test "a write that waits for an errored original stream ends, and sends no chunk" do
      test = self()

      original =
        WritableStream.new(recording_sink(test, %{start: &send(test, {:controller, &1})}))

      writer = original |> transfer() |> WritableStream.get_writer()
      assert_receive {:controller, controller}

      Writer.write(writer, :hold)
      assert_receive {:write, sink, :hold}
      second = Writer.write(writer, "second")
      SinkController.error(controller, "stop")
      send(sink, :go)

      assert {:fulfilled, _value} = settled(second)
      assert rejection(Writer.closed(writer)) == "stop"
      refute_receive {:write, _worker, "second"}, 50
    end

    test "the stop of the original stream errors the new stream, and a write that waits ends" do
      original = WritableStream.new(recording_sink(self()))
      writer = original |> transfer() |> WritableStream.get_writer()

      Writer.write(writer, :hold)
      assert_receive {:write, _sink, :hold}
      second = Writer.write(writer, "second")
      Process.exit(original.controller_pid, :kill)

      assert {:fulfilled, _value} = settled(second)
      assert %TypeError{message: @gone} = rejection(Writer.closed(writer))
    end

    test "the stop of the original stream errors a new stream with no write" do
      original = WritableStream.new()
      writer = original |> transfer() |> WritableStream.get_writer()
      Process.exit(original.controller_pid, :kill)

      assert %TypeError{message: @gone} = rejection(Writer.closed(writer))
    end
  end

  describe "a TransformStream" do
    test "transfers its two streams: the chunks go through the original transformer" do
      original =
        TransformStream.new(%{
          transform: fn chunk, controller ->
            Web.TransformStreamDefaultController.enqueue(controller, String.upcase(chunk))
          end
        })

      %{"stream" => stream} = Web.structured_clone(%{"stream" => original}, transfer: [original])

      assert ReadableStream.locked?(original.readable)
      assert WritableStream.locked?(original.writable)

      writer = WritableStream.get_writer(stream.writable)
      Writer.write(writer, "hello")
      Writer.close(writer)
      assert Enum.to_list(stream.readable) == ["HELLO"]
    end

    test "a locked side stops the transfer, and the other side stays unlocked" do
      for side <- [:readable, :writable] do
        original = TransformStream.new()

        if side == :readable,
          do: ReadableStream.get_reader(original.readable),
          else: WritableStream.get_writer(original.writable)

        assert data_clone_error(fn -> transfer(original) end) ==
                 "A Web.TransformStream that is locked cannot be transferred."

        if side == :readable,
          do: refute(WritableStream.locked?(original.writable)),
          else: refute(ReadableStream.locked?(original.readable))
      end
    end

    test "a transfer that fails on the writable side gives the lock of the readable side back" do
      original = TransformStream.new()
      _writer = WritableStream.get_writer(original.writable)

      assert StreamTransfer.transfer(original, self()) == :error
      refute ReadableStream.locked?(original.readable)
    end

    test "a list with a transform stream and one of its streams is not correct" do
      original = TransformStream.new()

      for list <- [[original, original.readable], [original.writable, original]] do
        assert data_clone_error(fn -> Web.structured_clone(nil, transfer: list) end) ==
                 "The transfer list has a TransformStream and one of its streams."
      end

      refute StreamTransfer.locked?(original)
    end
  end
end
