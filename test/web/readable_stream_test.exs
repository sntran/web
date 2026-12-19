defmodule Web.ReadableStreamTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web, only: [await: 1]

  alias Web.ReadableByteStreamController
  alias Web.ReadableStream
  alias Web.ReadableStreamBYOBReader
  alias Web.ReadableStreamDefaultController
  alias Web.ReadableStreamDefaultReader
  alias Web.Test.StreamEngine
  alias Web.TypeError

  setup do
    {:ok, pid} = ReadableStream.start_link(high_water_mark: 2)
    stream = %ReadableStream{controller_pid: pid}
    %{stream: stream, controller_pid: pid}
  end

  describe "ReadableStream" do
    test "get_reader locked", %{stream: stream} do
      ReadableStream.get_reader(stream)
      assert_raise TypeError, ~r/already locked/, fn -> ReadableStream.get_reader(stream) end
    end

    test "Enumerable protocols methods", %{stream: stream} do
      # These 3 lines are the fallbacks in lib/web/readable_stream.ex
      assert {:error, _} = Enumerable.Web.ReadableStream.count(stream)
      assert {:error, _} = Enumerable.Web.ReadableStream.member?(stream, "a")
      assert {:error, _} = Enumerable.Web.ReadableStream.slice(stream)
    end

    test "Enumerable reduce variants", %{stream: stream, controller_pid: pid} do
      ReadableStream.enqueue(pid, "a")
      ReadableStream.close(pid)
      assert Enum.to_list(stream) == ["a"]
    end

    test "Enumerable exception cleanup", %{stream: stream, controller_pid: pid} do
      ReadableStream.enqueue(pid, "a")

      assert_raise RuntimeError, fn ->
        Enum.each(stream, fn _ -> raise "error" end)
      end

      # The release of the lock is a call. Thus the stream has no reader
      # when the enumeration returns.
      assert ReadableStream.__get_slots__(pid).reader_pid == nil
    end

    test "Enumerable halt", %{stream: stream, controller_pid: pid} do
      ReadableStream.enqueue(pid, "a")
      ReadableStream.enqueue(pid, "b")
      assert Enum.take(stream, 1) == ["a"]
      # The halt is a call that removes the reader.
      assert ReadableStream.__get_slots__(pid).reader_pid == nil
    end

    test "Enumerable suspend", %{stream: stream, controller_pid: pid} do
      ReadableStream.enqueue(pid, "a")
      ReadableStream.enqueue(pid, "b")
      ReadableStream.close(pid)

      {:suspended, "a", next} =
        Enumerable.reduce(stream, {:cont, ""}, fn
          x, "" -> {:suspend, x}
          x, acc -> {:cont, acc <> x}
        end)

      assert {:done, "ab"} = next.({:cont, "a"})
    end

    test "a halt after the reducer released the lock", %{stream: stream, controller_pid: pid} do
      ReadableStream.enqueue(pid, "a")

      assert Enum.reduce_while(stream, 0, fn _chunk, _acc ->
               ReadableStream.release_lock(pid)
               {:halt, :stopped}
             end) == :stopped
    end

    test "an enumeration raises the error of a stream that fails during the reduce", %{
      stream: stream,
      controller_pid: pid
    } do
      ReadableStream.enqueue(pid, "a")

      error =
        assert_raise TypeError, "The stream is errored.", fn ->
          Enum.each(stream, fn _chunk -> ReadableStream.error(pid, :failed) end)
        end

      assert error.cause == :failed
      refute ReadableStream.locked?(stream)
    end

    test "a reducer that throws or exits releases the lock", %{
      stream: stream,
      controller_pid: pid
    } do
      ReadableStream.enqueue(pid, "a")
      ReadableStream.enqueue(pid, "b")

      assert catch_throw(Enum.each(stream, fn _chunk -> throw(:stop) end)) == :stop
      refute ReadableStream.locked?(stream)

      assert catch_exit(Enum.each(stream, fn _chunk -> exit(:stop) end)) == :stop
      refute ReadableStream.locked?(stream)
    end
  end

  describe "ReadableStream process" do
    test "new/2 refuses an underlying source that is not a map" do
      for source <- [self(), fn _controller -> :ok end, {Kernel, :send, [self()]}, %URI{}, nil] do
        assert_raise Web.TypeError, ~r/Invalid underlying source/, fn ->
          ReadableStream.new(source)
        end
      end
    end

    test "various sources" do
      parent = self()

      # PID source
      {:ok, p1} = ReadableStream.start_link(source: parent)
      receive do: ({:pull, ^p1} -> :ok)
      assert :ok = Web.Promise.await(ReadableStream.__cancel__(p1, :r1))
      receive do: ({:web_stream_cancel, ^p1, :r1} -> :ok)

      # Function source
      {:ok, p2} = ReadableStream.start_link(source: fn x -> send(parent, {:f, x}) end)
      receive do: ({:f, %Web.ReadableStreamDefaultController{pid: ^p2}} -> :ok)
      assert :ok = Web.Promise.await(ReadableStream.__cancel__(p2, :r2))
      receive do: ({:f, :r2} -> :ok)

      # MFA source
      {:ok, p3} = ReadableStream.start_link(source: {Kernel, :send, [parent]})
      receive do: (%Web.ReadableStreamDefaultController{pid: ^p3} -> :ok)
      assert :ok = Web.Promise.await(ReadableStream.__cancel__(p3, :r3))
      receive do: (:r3 -> :ok)

      # Nil source
      {:ok, p4} = ReadableStream.start_link(source: nil)
      ReadableStream.enqueue(p4, "a")
      assert :ok = Web.Promise.await(ReadableStream.__cancel__(p4, :r4))
    end

    test "new/2 honors byte-length strategies for desired size" do
      stream = ReadableStream.new(%{}, Web.ByteLengthQueuingStrategy.new(high_water_mark: 5))

      ReadableStream.enqueue(stream.controller_pid, "ab")

      assert ReadableStream.get_desired_size(stream.controller_pid) == 3
    end

    test "new/2 takes only the members of UnderlyingSource from the source" do
      source_strategy = Web.ByteLengthQueuingStrategy.new(high_water_mark: 7)

      # The keys :high_water_mark and :strategy of a source have no effect,
      # as each key that is not a member of the dictionary. A source with no
      # pull function does not change the queue: the size is stable.
      idle_stream = ReadableStream.new(%{high_water_mark: 7, strategy: source_strategy})
      assert ReadableStream.get_desired_size(idle_stream.controller_pid) == 1

      source_stream =
        ReadableStream.new(%{
          high_water_mark: 7,
          pull: fn controller ->
            ReadableStreamDefaultController.enqueue(controller, "abc")
            ReadableStreamDefaultController.close(controller)
          end
        })

      assert Enum.join(source_stream, "") == "abc"
    end

    test "new/2 defaults byte streams to byte-length accounting and supports BYOB readers" do
      stream = ReadableStream.new(%{type: "bytes"})

      ReadableStream.enqueue(stream.controller_pid, "ab")

      assert ReadableStream.__get_slots__(stream.controller_pid).stream_type == :bytes
      # A byte stream has the high water mark 0, as the Streams Standard
      # specifies, and its queue counts bytes.
      assert ReadableStream.get_desired_size(stream.controller_pid) == -2

      reader = ReadableStream.get_reader(stream, mode: "byob")
      assert %ReadableStreamBYOBReader{} = reader
      assert :ok = ReadableStreamBYOBReader.release_lock(reader)
    end

    test "byte sources receive a ReadableByteStreamController" do
      parent = self()

      stream =
        ReadableStream.new(%{
          type: "bytes",
          pull: fn controller ->
            send(parent, controller)
            ReadableByteStreamController.close(controller)
          end
        })

      assert Enum.to_list(stream) == []
      assert_receive %ReadableByteStreamController{pid: pid}, 1_000
      assert pid == stream.controller_pid
    end

    test "get_reader/2 rejects BYOB mode for default streams" do
      stream = ReadableStream.new()

      assert_raise TypeError, ~r/not a byte stream/, fn ->
        ReadableStream.get_reader(stream, mode: "byob")
      end
    end

    test "get_reader/2 accepts only the mode byob, as the Streams Standard" do
      stream = ReadableStream.new()

      for mode <- ["default", "nope", :byob, 1] do
        assert_raise TypeError, ~r/Invalid reader mode/, fn ->
          ReadableStream.get_reader(stream, mode: mode)
        end
      end

      refute ReadableStream.locked?(stream)
      assert %ReadableStreamDefaultReader{} = ReadableStream.get_reader(stream, mode: nil)
    end

    test "get_reader/2 raises already locked for BYOB mode when a byte stream is locked" do
      stream = ReadableStream.new(%{type: "bytes"})
      _reader = ReadableStream.get_reader(stream)

      assert_raise TypeError, ~r/already locked/, fn ->
        ReadableStream.get_reader(stream, mode: "byob")
      end
    end

    test "DOWN monitoring" do
      {:ok, pid} = ReadableStream.start_link()
      stream = %ReadableStream{controller_pid: pid}
      parent = self()

      spawn(fn ->
        ReadableStream.get_reader(stream)
        send(parent, :locked)
      end)

      receive do: (:locked -> :ok)

      # The stream gets the DOWN message of the reader from the runtime. No
      # message to the test tells when the stream handled it.
      eventually(fn -> ReadableStream.__get_slots__(pid).reader_pid == nil end)
      assert ReadableStream.__get_slots__(pid).reader_pid == nil

      # Send a DOWN message with a ref that doesn't match
      send(pid, {:DOWN, make_ref(), :process, self(), :normal})
    end

    test "unknown generic", %{controller_pid: pid} do
      :gen_statem.cast(pid, :unknown)
      send(pid, :unknown)

      ReadableStream.close(pid)
      send(pid, :unknown)
    end

    test "unlocked actions", %{controller_pid: pid} do
      assert {:error, :not_locked_by_reader} = StreamEngine.read(pid)

      # A release by a process that has no lock has no effect, as in the
      # Streams Standard.
      assert :ok = ReadableStream.release_lock(pid)
    end

    test "disturbed?/1, locked?/1, and read_all/1 helpers" do
      stream =
        ReadableStream.new(%{
          start: fn controller ->
            Web.ReadableStreamDefaultController.enqueue(controller, "he")
            Web.ReadableStreamDefaultController.enqueue(controller, "llo")
            Web.ReadableStreamDefaultController.close(controller)
          end
        })

      assert ReadableStream.disturbed?(stream) == false
      assert ReadableStream.locked?(stream) == false
      reader = ReadableStream.get_reader(stream)
      assert ReadableStream.locked?(stream) == true
      assert await(Web.ReadableStreamDefaultReader.read(reader)) == %{value: "he", done: false}
      assert ReadableStream.disturbed?(stream) == true
      assert :ok = Web.ReadableStreamDefaultReader.release_lock(reader)

      stream =
        ReadableStream.new(%{
          start: fn controller ->
            Web.ReadableStreamDefaultController.enqueue(controller, "hello")
            Web.ReadableStreamDefaultController.close(controller)
          end
        })

      assert "hello" = Enum.join(stream, "")
      assert ReadableStream.disturbed?(stream) == true
    end

    test "from/1 normalizes enumerables using pull" do
      stream = ReadableStream.from(["a", "b", "c"])
      assert "abc" = Enum.join(stream, "")
    end

    test "from/1 halts suspended stream resources on cancel" do
      parent = self()

      resource =
        Stream.resource(
          fn -> 0 end,
          fn counter ->
            {[Integer.to_string(counter)], counter + 1}
          end,
          fn _counter ->
            send(parent, :resource_halted)
          end
        )

      stream = ReadableStream.from(resource)

      assert ["0"] = Enum.take(stream, 1)
      assert :ok = await(ReadableStream.cancel(stream, :stop))
      assert_receive :resource_halted, 1_000
    end

    test "a cancel before the first pull does not start the enumerable" do
      parent = self()

      resource =
        Stream.resource(
          fn -> send(parent, :resource_started) end,
          fn acc -> {["a"], acc} end,
          fn _acc -> send(parent, :resource_halted) end
        )

      # With the limit 0, the stream does not pull before a read.
      stream = ReadableStream.from_enumerable(resource, high_water_mark: 0)

      assert :ok = await(ReadableStream.cancel(stream, :stop))
      refute_receive :resource_started, 50
      refute_received :resource_halted
    end

    test "from/1 swallows continuation halt exceptions on cancel" do
      stream =
        ReadableStream.from(
          Stream.resource(fn -> :ok end, fn acc -> {["a"], acc} end, fn _acc -> raise "boom" end)
        )

      assert ["a"] = Enum.take(stream, 1)
      assert :ok = await(ReadableStream.cancel(stream, :stop))
    end

    test "from/1 swallows continuation halt throws on cancel" do
      stream =
        ReadableStream.from(
          Stream.resource(fn -> :ok end, fn acc -> {["a"], acc} end, fn _acc -> throw(:boom) end)
        )

      assert ["a"] = Enum.take(stream, 1)
      assert :ok = await(ReadableStream.cancel(stream, :stop))
    end

    # ReadableStream.from(asyncIterable) of the Streams Standard.
    test "from/1 takes an iterable, and refuses a value that is not one" do
      params = Web.URLSearchParams.new(%{"a" => "1"})
      assert [{"a", "1"}] = params |> ReadableStream.from() |> Enum.to_list()

      for value <- ["text", nil, Web.Blob.new(["a"]), Web.ArrayBuffer.new("a")] do
        assert_raise Web.TypeError, fn -> ReadableStream.from(value) end
      end

      source = ReadableStream.from([1, 2])
      copy = ReadableStream.from(source)
      assert copy != source
      assert Enum.to_list(copy) == [1, 2]
    end

    test "the internal from gives the bytes of URLSearchParams, Blob, ArrayBuffer, and Uint8Array" do
      params = Web.URLSearchParams.new(%{"a" => "1", "b" => "2"})
      assert "a=1&b=2" = params |> ReadableStream.__from__() |> Web.TestBytes.join()

      blob = Web.Blob.new(["he", "ll", "o"])
      assert "hello" = blob |> ReadableStream.__from__() |> Web.TestBytes.join()

      # A stream of bytes gives each chunk as a Uint8Array.
      buffer = Web.ArrayBuffer.new("hello")

      assert [%Web.Uint8Array{byte_length: 5} = chunk] =
               buffer |> ReadableStream.__from__() |> Enum.to_list()

      assert to_string(chunk) == "hello"

      bytes = Web.Uint8Array.new(Web.ArrayBuffer.new("hello"), 1, 3)
      assert [^bytes] = bytes |> ReadableStream.__from__() |> Enum.to_list()

      nested_blob = Web.Blob.new(["a", Web.Blob.new(["b", "c"]), "d"])

      assert ["a", "b", "c", "d"] =
               nested_blob |> ReadableStream.__from__() |> Web.TestBytes.binaries()
    end

    test "the internal from streams blob parts lazily across multiple pull cycles" do
      parts = Enum.map(1..1_000, &Integer.to_string/1)
      blob = Web.Blob.new(parts)
      stream = ReadableStream.__from__(blob)
      reader = ReadableStream.get_reader(stream)

      assert :queue.len(ReadableStream.__get_slots__(stream.controller_pid).queue) <= 1

      read_binary = fn ->
        assert %{value: value, done: false} = await(ReadableStreamDefaultReader.read(reader))
        Web.TestBytes.binary(value)
      end

      assert read_binary.() == "1"
      assert read_binary.() == "2"

      remaining =
        Enum.map(3..1_000, fn expected ->
          assert read_binary.() == Integer.to_string(expected)
        end)

      assert length(remaining) == 998
      assert await(ReadableStreamDefaultReader.read(reader)) == %{value: nil, done: true}
      assert :ok = ReadableStreamDefaultReader.release_lock(reader)
    end

    test "the internal from traverses nested blobs lazily without preloading controller queue" do
      chunk_a = :binary.copy("a", 64_000)
      chunk_b = :binary.copy("b", 64_000)
      chunk_c = :binary.copy("c", 64_000)

      blob =
        Web.Blob.new([
          Web.Blob.new([
            Web.Blob.new([chunk_a]),
            Web.Blob.new([chunk_b])
          ]),
          Web.Blob.new([chunk_c])
        ])

      stream = ReadableStream.__from__(blob)
      reader = ReadableStream.get_reader(stream)

      assert :queue.len(ReadableStream.__get_slots__(stream.controller_pid).queue) <= 1
      assert %{value: value, done: false} = await(ReadableStreamDefaultReader.read(reader))
      assert Web.TestBytes.binary(value) == chunk_a
      assert :queue.len(ReadableStream.__get_slots__(stream.controller_pid).queue) <= 1
      assert %{value: value, done: false} = await(ReadableStreamDefaultReader.read(reader))
      assert Web.TestBytes.binary(value) == chunk_b
      assert :queue.len(ReadableStream.__get_slots__(stream.controller_pid).queue) <= 1
      assert %{value: value, done: false} = await(ReadableStreamDefaultReader.read(reader))
      assert Web.TestBytes.binary(value) == chunk_c
      assert await(ReadableStreamDefaultReader.read(reader)) == %{value: nil, done: true}
      assert :ok = ReadableStreamDefaultReader.release_lock(reader)
    end

    test "from/1 normalizes Stream structs and rejects unsupported values" do
      stream_struct = Stream.map(["a"], & &1)

      assert %ReadableStream{} = ReadableStream.from(stream_struct)
      assert "a" = stream_struct |> ReadableStream.from() |> Enum.join("")
      assert "" = [] |> ReadableStream.from() |> Enum.join("")

      assert %ReadableStream{} =
               ReadableStream.from(fn acc, fun -> Enumerable.List.reduce(["a"], acc, fun) end)

      assert_raise TypeError, ~r/Cannot make a ReadableStream/, fn -> ReadableStream.from(123) end
    end

    test "from/1 wraps enumerable functions in a readable stream with tee support" do
      enumerable = fn acc, fun -> Enumerable.List.reduce(["a", "b"], acc, fun) end
      stream = ReadableStream.from(enumerable)

      assert ReadableStream.disturbed?(stream) == false

      [left, right] = ReadableStream.tee(stream)

      left_task = Task.async(fn -> Enum.join(left, "") end)
      right_task = Task.async(fn -> Enum.join(right, "") end)

      assert "ab" = Task.await(left_task, 5_000)
      assert "ab" = Task.await(right_task, 5_000)
    end

    test "from/1 enumerable cancellation and nil-source cancel paths do not crash" do
      stream = ReadableStream.from(1..10)
      assert :ok = Web.Promise.await(ReadableStream.__cancel__(stream.controller_pid, :stop_now))

      {:ok, nil_pid} = ReadableStream.start_link(source: nil)
      assert :ok = Web.Promise.await(ReadableStream.__cancel__(nil_pid, :noop))
      assert ReadableStream.__get_slots__(nil_pid).state == :closed
    end

    test "the internal from stops the lazy parts queue of a blob at a cancel" do
      stream = ReadableStream.__from__(Web.Blob.new(["a", "b", "c"]))

      assert :ok = Web.Promise.await(ReadableStream.__cancel__(stream.controller_pid, :stop_now))

      assert ReadableStream.__get_slots__(stream.controller_pid).state == :closed
    end

    test "default controller error helper transitions stream to errored" do
      stream = ReadableStream.new()
      controller = %ReadableStreamDefaultController{pid: stream.controller_pid}

      ReadableStreamDefaultController.error(controller, :controller_boom)

      assert ReadableStream.__get_slots__(stream.controller_pid).state == :errored
    end

    test "tee/1 raises when called on a locked struct stream" do
      stream = ReadableStream.new()
      _reader = ReadableStream.get_reader(stream)

      assert_raise TypeError, ~r/already locked/, fn ->
        ReadableStream.tee(stream)
      end
    end

    test "tee/1 propagates errored state to its branches" do
      {:ok, pid} = ReadableStream.start_link()
      stream = %ReadableStream{controller_pid: pid}
      ReadableStream.error(pid, :boom)

      [left, right] = ReadableStream.tee(stream)

      assert_raise TypeError, "The stream is errored.", fn -> Enum.to_list(left) end
      assert_raise TypeError, "The stream is errored.", fn -> Enum.to_list(right) end
    end

    test "tee/1 marks the source as disturbed" do
      stream = ReadableStream.__from__("hello")
      assert ReadableStream.disturbed?(stream) == false

      _branches = ReadableStream.tee(stream)

      # The tee process reads the source after the branches pull.
      eventually(fn -> ReadableStream.disturbed?(stream) end)
      assert ReadableStream.disturbed?(stream) == true
    end

    test "pull tasks cover normal and errored completion paths" do
      parent = self()

      {:ok, ok_pid} =
        ReadableStream.start_link(
          source: %{
            pull: fn _controller ->
              send(parent, :pull_completed)
              :ok
            end
          }
        )

      send(ok_pid, {:internal, :maybe_pull})
      assert_receive :pull_completed
      wait_for_stream_state(ok_pid, :readable)

      {:ok, error_pid} =
        ReadableStream.start_link(
          source: %{
            pull: fn _controller ->
              raise "pull failed"
            end
          }
        )

      send(error_pid, {:internal, :maybe_pull})
      wait_for_stream_state(error_pid, :errored)
    end

    test "start callbacks that throw make the constructor throw, and start no stream" do
      test = self()

      thrown =
        catch_throw(
          ReadableStream.new(%{
            start: fn controller ->
              send(test, {:controller, controller})
              throw(:start_thrown)
            end
          })
        )

      assert thrown == :start_thrown
      assert_receive {:controller, controller}
      refute Process.alive?(controller.pid)
    end

    test "start callbacks run in the process that makes the stream, before new returns" do
      test = self()

      stream =
        ReadableStream.new(%{
          start: fn controller ->
            send(test, {:start, self()})
            # The controller is usable: the desired size is the limit.
            send(test, {:size, ReadableStreamDefaultController.desired_size(controller)})
            ReadableStreamDefaultController.enqueue(controller, :first)
          end,
          pull: fn controller -> ReadableStreamDefaultController.close(controller) end
        })

      assert_received {:start, ^test}
      assert_received {:size, 1}
      assert Enum.to_list(stream) == [:first]
    end

    test "start callbacks that return a promise hold the first pull until it fulfils" do
      test = self()
      {started, resolve, _reject} = Web.Promise.with_resolvers()

      stream =
        ReadableStream.new(%{
          start: fn _controller -> started end,
          pull: fn controller ->
            send(test, :pulled)
            ReadableStreamDefaultController.enqueue(controller, :chunk)
            ReadableStreamDefaultController.close(controller)
          end
        })

      refute_receive :pulled, 50
      resolve.(:ok)
      assert Enum.to_list(stream) == [:chunk]
      assert_received :pulled
    end

    test "start callbacks that return a promise that rejects put the stream in the errored state" do
      stream = ReadableStream.new(%{start: fn _controller -> Web.Promise.reject(:failed) end})
      reader = ReadableStream.get_reader(stream)

      assert catch_exit(await(ReadableStreamDefaultReader.read(reader))) == :failed
    end

    test "task down paths handle normal and abnormal exits" do
      test = self()

      # The pull does not end in the test. Thus the task of the pull stays
      # active.
      sleeper = fn _controller ->
        send(test, {:pulling, self()})
        Process.sleep(5_000)
      end

      # The stream starts the task before it handles a later message. Thus
      # the next call gets the reference of the task. The stream handles the
      # messages of the test in the sequence that the test sends them.
      {:ok, normal_pid} = ReadableStream.start_link(source: %{pull: sleeper})
      send(normal_pid, {:internal, :maybe_pull})
      assert_receive {:pulling, _worker}
      normal_ref = ReadableStream.__get_slots__(normal_pid).task_ref
      send(normal_pid, {:DOWN, normal_ref, :process, self(), :normal})
      assert ReadableStream.__get_slots__(normal_pid).state == :readable

      {:ok, abnormal_pid} = ReadableStream.start_link(source: %{pull: sleeper})
      send(abnormal_pid, {:internal, :maybe_pull})
      assert_receive {:pulling, _worker}
      abnormal_ref = ReadableStream.__get_slots__(abnormal_pid).task_ref
      send(abnormal_pid, {:DOWN, abnormal_ref, :process, self(), :kaboom})
      assert ReadableStream.__get_slots__(abnormal_pid).state == :errored
    end

    test "fulfillment", %{controller_pid: pid} do
      parent = self()

      spawn_link(fn ->
        ReadableStream.__get_reader__(pid)
        res = StreamEngine.read(pid)
        send(parent, {:res, res})
      end)

      wait_for_read_request(pid)
      ReadableStream.enqueue(pid, "v")
      receive do: ({:res, {:ok, "v"}} -> :ok)
    end

    test "edge cases" do
      # disturbed and desired size
      {:ok, p3} = ReadableStream.start_link(high_water_mark: 5)
      assert ReadableStream.__get_slots__(p3).disturbed == false
      assert ReadableStream.get_desired_size(p3) == 5
      ReadableStream.enqueue(p3, "a")
      assert ReadableStream.__get_slots__(p3).disturbed == false
      assert ReadableStream.get_desired_size(p3) == 4

      # HWM else branch coverage (read when queue still >= hwm)
      {:ok, p4} = ReadableStream.start_link(high_water_mark: 1)
      ReadableStream.enqueue(p4, "a")
      ReadableStream.enqueue(p4, "b")
      ReadableStream.__get_reader__(p4)
      # queue was 2, now 1. 1 < 1 is false.
      StreamEngine.read(p4)

      # One pending request on close
      {:ok, p5} = ReadableStream.start_link()
      parent = self()

      spawn_link(fn ->
        ReadableStream.__get_reader__(p5)
        send(parent, :locked)
        send(parent, {:r1, StreamEngine.read(p5)})
      end)

      receive do: (:locked -> :ok)
      wait_for_read_request(p5)
      ReadableStream.close(p5)
      assert_receive {:r1, :done}

      # One pending request on error
      {:ok, p6} = ReadableStream.start_link()

      spawn_link(fn ->
        ReadableStream.__get_reader__(p6)
        send(parent, :locked_too)
        send(parent, {:r3, StreamEngine.read(p6)})
      end)

      receive do: (:locked_too -> :ok)
      wait_for_read_request(p6)
      ReadableStream.error(p6, :boom)
      assert_receive {:r3, {:error, {:errored, :boom}}}
    end

    test "closed enqueue" do
      {:ok, pid} = ReadableStream.start_link()
      ReadableStream.close(pid)
      ReadableStream.enqueue(pid, "ignored")
      assert :queue.is_empty(ReadableStream.__get_slots__(pid).queue)
    end
  end

  describe "Reader" do
    test "errors", %{stream: stream, controller_pid: pid} do
      reader = ReadableStream.get_reader(stream)

      # Errored with reason — promise rejects with the stored error
      ReadableStream.error(pid, :fail)
      ReadableStream.__get_slots__(pid)

      assert :fail = catch_exit(await(ReadableStreamDefaultReader.read(reader)))
    end

    test "PID mismatch", %{controller_pid: pid} do
      r = %ReadableStreamDefaultReader{controller_pid: pid}

      assert %TypeError{message: "This reader is no longer locked."} =
               catch_exit(await(ReadableStreamDefaultReader.read(r)))

      # A release by a reader that has no lock has no effect.
      assert :ok = ReadableStreamDefaultReader.release_lock(r)
    end

    test "cancel", %{stream: stream} do
      reader = ReadableStream.get_reader(stream)
      assert :ok = await(ReadableStreamDefaultReader.cancel(reader))
    end

    test "The Finite Counter" do
      use Web
      {:ok, counter} = Agent.start_link(fn -> 1 end)

      stream =
        new(ReadableStream, %{
          pull: fn controller ->
            count = Agent.get_and_update(counter, fn c -> {c, c + 1} end)

            if count <= 5 do
              ReadableStreamDefaultController.enqueue(controller, "#{count}")
            else
              ReadableStreamDefaultController.close(controller)
            end
          end
        })

      assert Enum.to_list(stream) == ["1", "2", "3", "4", "5"]
      Agent.stop(counter)
    end

    test "The Crash Test" do
      use Web

      stream =
        new(ReadableStream, %{
          pull: fn _controller ->
            raise "Ouch!"
          end
        })

      # The stream goes to the errored state, and the enumeration raises the
      # error of the source.
      assert_raise RuntimeError, "Ouch!", fn ->
        Enum.to_list(stream)
      end
    end

    test "The Tee Test" do
      use Web
      {:ok, pid} = ReadableStream.start_link(high_water_mark: 10)
      stream = %ReadableStream{controller_pid: pid}

      ReadableStream.enqueue(pid, 1)
      ReadableStream.enqueue(pid, 2)
      ReadableStream.enqueue(pid, 3)
      ReadableStream.close(pid)

      [branch_a, branch_b] = ReadableStream.tee(stream)

      left_task = Task.async(fn -> Enum.to_list(branch_a) end)
      right_task = Task.async(fn -> Enum.to_list(branch_b) end)

      assert [1, 2, 3] = Task.await(left_task, 5_000)
      assert [1, 2, 3] = Task.await(right_task, 5_000)
    end

    test "Tee Independence and Cancellation" do
      use Web
      parent = self()

      source = %{
        pull: fn controller ->
          send(parent, :pull_called)
          ReadableStreamDefaultController.enqueue(controller, "data")
        end,
        cancel: fn _reason ->
          send(parent, :original_cancelled)
        end
      }

      stream = new(ReadableStream, source)

      [branch_a, branch_b] = ReadableStream.tee(stream)

      # Cancel branch A
      reader_a = ReadableStream.get_reader(branch_a)
      ReadableStreamDefaultReader.cancel(reader_a, :reason_a)

      # Branch B should still be able to get data
      reader_b = ReadableStream.get_reader(branch_b)
      # The read waits for the chunk.
      assert await(ReadableStreamDefaultReader.read(reader_b)) == %{value: "data", done: false}
      assert_receive :pull_called

      # The cancel of one branch has no effect on the source.
      refute_receive :original_cancelled, 50

      # Cancel branch B. The two branches are now cancelled, thus the source
      # is cancelled, as the Streams Standard specifies.
      ReadableStreamDefaultReader.cancel(reader_b, :reason_b)
      assert_receive :original_cancelled
    end

    test "tee branch cancellation during flow keeps other branch and source active" do
      use Web
      parent = self()
      # The counter is not a process: the tee can pull after the end of the
      # test, and a pull then finds no stopped process.
      counter = :atomics.new(1, [])

      source = %{
        pull: fn controller ->
          index = :atomics.add_get(counter, 1, 1) - 1

          if index < 6 do
            send(parent, {:source_pull, index})
            ReadableStreamDefaultController.enqueue(controller, index)
          else
            ReadableStreamDefaultController.close(controller)
          end
        end
      }

      stream = new(ReadableStream, source)
      [left, right] = ReadableStream.tee(stream)

      left_reader = ReadableStream.get_reader(left)
      right_reader = ReadableStream.get_reader(right)

      assert await(ReadableStreamDefaultReader.read(left_reader)) == %{value: 0, done: false}
      assert await(ReadableStreamDefaultReader.read(right_reader)) == %{value: 0, done: false}

      # The promise of this cancel stays pending until the second branch is
      # cancelled or the stream ends, as in the Streams Standard.
      left_cancel = ReadableStreamDefaultReader.cancel(left_reader)

      assert await(ReadableStreamDefaultReader.read(right_reader)) == %{value: 1, done: false}
      assert Web.Promise.peek(left_cancel) == :pending
      assert await(ReadableStreamDefaultReader.read(right_reader)) == %{value: 2, done: false}
      assert await(ReadableStreamDefaultReader.read(right_reader)) == %{value: 3, done: false}

      assert_receive {:source_pull, _}, 1_000
      assert_receive {:source_pull, _}, 1_000
      assert_receive {:source_pull, _}, 1_000

      assert :atomics.get(counter, 1) > 3
      assert :ok = ReadableStreamDefaultReader.release_lock(right_reader)
    end

    test "Tee locking", %{stream: stream} do
      ReadableStream.tee(stream)
      assert_raise TypeError, ~r/already locked/, fn -> ReadableStream.get_reader(stream) end
      assert_raise TypeError, ~r/already locked/, fn -> ReadableStream.tee(stream) end
    end

    test "Task Leak Test" do
      use Web
      parent = self()
      {:ok, counter} = Agent.start_link(fn -> nil end)

      stream =
        new(ReadableStream, %{
          pull: fn _controller ->
            task_pid = self()
            Agent.update(counter, fn _ -> task_pid end)
            send(parent, :pull_started)
            # Very slow pull
            Process.sleep(5000)
          end
        })

      # Trigger first pull
      ReadableStream.get_reader(stream)
      assert_receive :pull_started, 1000

      task_pid = Agent.get(counter, & &1)
      assert Process.alive?(task_pid)
      task_monitor = Process.monitor(task_pid)

      # Cancel stream
      assert :ok = Web.Promise.await(ReadableStream.__cancel__(stream.controller_pid, :abort))

      # Task should be shut down
      assert_receive {:DOWN, ^task_monitor, :process, ^task_pid, _reason}
      refute Process.alive?(task_pid)
      Agent.stop(counter)
    end

    test "Branch Survival" do
      use Web

      source = %{
        pull: fn controller ->
          ReadableStreamDefaultController.enqueue(controller, "data")
        end
      }

      [branch_a, branch_b] = ReadableStream.new(source) |> ReadableStream.tee()

      # Cancel A
      reader_a = ReadableStream.get_reader(branch_a)
      ReadableStreamDefaultReader.cancel(reader_a)

      # B should still work
      reader_b = ReadableStream.get_reader(branch_b)
      assert await(ReadableStreamDefaultReader.read(reader_b)) == %{value: "data", done: false}
    end

    test "tee/1 allows 16 chunks to queue on the fast branch" do
      check all(chunk_count <- StreamData.integer(16..16), max_runs: 10) do
        {:ok, counter} = Agent.start_link(fn -> 1 end)

        try do
          source = %{
            pull: fn controller ->
              index = Agent.get_and_update(counter, fn n -> {n, n + 1} end)

              if index <= chunk_count do
                ReadableStreamDefaultController.enqueue(controller, index)
              else
                ReadableStreamDefaultController.close(controller)
              end
            end
          }

          stream = ReadableStream.new(source)
          [fast_branch, slow_branch] = ReadableStream.tee(stream)

          expected = Enum.to_list(1..chunk_count)
          test = self()
          ref = make_ref()

          # The slow branch takes one chunk. Then it waits for the test
          # before it takes the next chunk.
          slow_task =
            Task.async(fn ->
              Enum.map(slow_branch, fn chunk ->
                send(test, {:slow_branch, ref, chunk})
                receive do: (:continue -> chunk)
              end)
            end)

          assert_receive {:slow_branch, ^ref, 1}

          # The fast branch gets all the chunks while the slow branch waits:
          # the chunks queue on the slow branch.
          fast_task = Task.async(fn -> Enum.to_list(fast_branch) end)
          assert {:ok, ^expected} = Task.yield(fast_task, 10_000)
          refute_received {:slow_branch, ^ref, 2}

          for _chunk <- expected, do: send(slow_task.pid, :continue)
          assert Task.await(slow_task, 10_000) == expected
        after
          if Process.alive?(counter), do: Agent.stop(counter)
        end
      end
    end
  end

  describe "coverage gaps" do
    # --- pull callbacks that return a Promise (lines 64, 83) ---

    test "pull callback returning a Promise is awaited before continuing" do
      {:ok, pid} =
        ReadableStream.start_link(
          source: %{
            pull: fn ctrl ->
              # Returning a Promise from a pull callback exercises line 64
              Web.Promise.new(fn resolve, _reject ->
                Web.ReadableStreamDefaultController.enqueue(ctrl, "from_promise")
                Web.ReadableStreamDefaultController.close(ctrl)
                resolve.(:ok)
              end)
            end
          }
        )

      stream = %ReadableStream{controller_pid: pid}
      assert "from_promise" == Enum.join(stream, "")
    end

    test "function source pull returning a Promise is awaited (line 83)" do
      # Function source (not %{pull: fn}) that returns a Promise
      {:ok, pid} =
        ReadableStream.start_link(
          source: fn ctrl ->
            Web.Promise.new(fn resolve, _reject ->
              Web.ReadableStreamDefaultController.enqueue(ctrl, "fn_promise")
              Web.ReadableStreamDefaultController.close(ctrl)
              resolve.(:ok)
            end)
          end
        )

      stream = %ReadableStream{controller_pid: pid}
      assert "fn_promise" == Enum.join(stream, "")
    end

    # --- non-cancel terminate (line 101) ---

    test "terminate/2 is called with non-cancel reason on Web.Stream.terminate(:error)" do
      parent = self()

      {:ok, pid} =
        ReadableStream.start_link(
          source: %{
            cancel: fn reason -> send(parent, {:terminated, reason}) end
          }
        )

      Web.Stream.terminate(pid, :error, :force_terminate)
      assert_receive {:terminated, {:error, :force_terminate}}, 500
    end

    # --- disturbed?/1, locked?/1 catch-all clauses ---

    test "disturbed?/1 returns false for nil, binary, list, and unknown types" do
      assert ReadableStream.disturbed?(nil) == false
      assert ReadableStream.disturbed?("binary") == false
      assert ReadableStream.disturbed?(["list"]) == false
      # Catch-all clause (line 371): non-stream, non-pid, non-binary, non-nil
      assert ReadableStream.disturbed?(:some_atom) == false
    end

    test "the lock of a body is false for nil, binary, list, and unknown types" do
      assert ReadableStream.__locked__(nil) == false
      assert ReadableStream.__locked__("binary") == false
      assert ReadableStream.__locked__(["list"]) == false
      assert ReadableStream.__locked__(:some_atom) == false
    end

    # --- cancel/2 struct overload (line 453) ---

    test "cancel/2 accepts a %ReadableStream{} struct directly" do
      {:ok, pid} = ReadableStream.start_link()
      stream = %ReadableStream{controller_pid: pid}
      result = ReadableStream.cancel(stream, :test_cancel)
      assert :ok == Web.Promise.await(result)
    end

    # --- await_stream_state retry loop (lines 741-742) ---

    test "cancel/2 waits until stream is closed before resolving" do
      # Ensure the retry loop (Process.sleep + recursive call) is exercised
      # by providing a slow-to-close stream
      {:ok, pid} = ReadableStream.start_link()
      stream = %ReadableStream{controller_pid: pid}
      ReadableStream.enqueue(pid, "a")
      cancel_promise = ReadableStream.cancel(stream, :slow_cancel)
      assert :ok == Web.Promise.await(cancel_promise)
    end

    # --- safe_get_slots dead-pid catch (line 749) ---

    test "cancel/2 resolves even when stream pid is already dead" do
      {:ok, pid} = ReadableStream.start_link()
      stream = %ReadableStream{controller_pid: pid}
      # Use a non-linked shutdown to kill the stream cleanly
      # The stop returns when the process stopped.
      :gen_statem.stop(pid)
      refute Process.alive?(pid)
      cancel_promise = ReadableStream.cancel(stream, :already_dead)
      assert :ok == Web.Promise.await(cancel_promise)
    end

    # --- desired_size/1 (ReadableStreamDefaultController line 61) ---

    test "desired_size/1 returns positive size for new controller" do
      pid =
        ReadableStream.new(%{
          start: fn controller ->
            size = Web.ReadableStreamDefaultController.desired_size(controller)
            assert is_integer(size)
            Web.ReadableStreamDefaultController.close(controller)
          end
        }).controller_pid

      # The function `start` runs before `new` returns, and its close is a
      # call.
      assert ReadableStream.__get_slots__(pid).state == :closed
    end
  end

  defp wait_for_stream_state(pid, expected_state) do
    eventually(fn -> ReadableStream.__get_slots__(pid).state == expected_state end)
    assert ReadableStream.__get_slots__(pid).state == expected_state
  end

  # Waits until the stream keeps a read that waits for a chunk. The read
  # comes from a different process, thus the test cannot put it in a
  # sequence with its own messages.
  defp wait_for_read_request(pid) do
    eventually(fn -> not :queue.is_empty(ReadableStream.__get_slots__(pid).read_requests) end)
  end

  # Examines the condition until it is true, with a limit of 2 seconds for
  # a busy machine. Use it only when no message tells that a different
  # process did its step.
  defp eventually(condition, attempts \\ 200) do
    cond do
      condition.() ->
        :ok

      attempts > 1 ->
        Process.sleep(10)
        eventually(condition, attempts - 1)

      true ->
        flunk("The condition did not become true in the time limit.")
    end
  end
end
