defmodule Web.ReadableStreamFromDirectTest do
  # The stream of `ReadableStream.from/1` with an enumerable has no process
  # until a read needs one. An enumeration and a body function read all of
  # it in one process: they run the enumerable in that process. See
  # `tla/LazyStream.tla`, and `test/tla/lazy_stream_conformance_test.exs`
  # for the steps of the copies of a stream.
  use ExUnit.Case, async: true
  use ExUnitProperties
  use Web

  alias Web.Internal.LazyStream

  # Each element tells the test the process that took it.
  defp reporting(elements) do
    test = self()

    Stream.map(elements, fn element ->
      send(test, {:element, self(), element})
      element
    end)
  end

  # The elements of `enumerable`, with a message to the test at the start
  # and at the stop.
  defp resource(enumerable) do
    test = self()

    Stream.transform(
      enumerable,
      fn -> send(test, :started) end,
      fn element, acc -> {[element], acc} end,
      fn _acc -> send(test, :stopped) end
    )
  end

  # An enumerable that tells the test its start, and then waits for `:go`.
  defp gated(elements) do
    test = self()

    Stream.resource(
      fn ->
        send(test, {:running, self()})

        receive do
          :go -> elements
        end
      end,
      fn
        [] -> {:halt, []}
        [element | rest] -> {[element], rest}
      end,
      fn _rest -> :ok end
    )
  end

  # An enumerable that fails at its element `at`: a raise, a throw, or an
  # exit. The value `{:abort, reason}` is also the form of an abort in the
  # library: a throw of it must stay a failure of the enumerable.
  defp failing(elements, {kind, at}) do
    elements
    |> Stream.with_index()
    |> Stream.map(fn
      {_element, ^at} -> fail(kind)
      {element, _index} -> element
    end)
  end

  defp fail(:raise), do: raise("source failure")
  defp fail(:throw), do: throw(:source_failure)
  defp fail(:exit), do: exit(:source_failure)
  defp fail(:throw_abort), do: throw({:abort, :source_failure})

  # The result of `fun`, or the failure that it raised.
  defp outcome(fun) do
    {:ok, fun.()}
  rescue
    error -> {:raised, error}
  catch
    :exit, reason -> {:exited, reason}
  end

  describe "an enumeration" do
    test "runs the enumerable in the process of the enumeration, with no stream process" do
      stream = ReadableStream.from(reporting(["a", "b"]))
      test = self()

      assert Enum.to_list(stream) == ["a", "b"]
      assert_received {:element, ^test, "a"}
      assert_received {:element, ^test, "b"}
      assert stream.controller_pid == nil
      assert LazyStream.__stream__(stream.lazy) == nil
    end

    test "locks the stream during the read, and closes it at the end" do
      stream = ReadableStream.from(["a", "b"])
      refute ReadableStream.locked?(stream)

      assert Enum.map(stream, &{&1, ReadableStream.locked?(stream)}) == [{"a", true}, {"b", true}]
      refute ReadableStream.locked?(stream)
      assert ReadableStream.disturbed?(stream)
      assert Enum.to_list(stream) == []
    end

    test "a different process finds the lock during the read" do
      stream = ReadableStream.from(gated(["a"]))
      task = Task.async(fn -> Enum.to_list(stream) end)
      %{pid: pid} = task
      assert_receive {:running, ^pid}

      assert ReadableStream.locked?(stream)

      assert_raise TypeError, "ReadableStream is already locked", fn ->
        ReadableStream.get_reader(stream)
      end

      send(pid, :go)
      assert Task.await(task) == ["a"]
      refute ReadableStream.locked?(stream)
    end

    test "a process that stops during the read leaves the stream locked" do
      stream = ReadableStream.from(gated(["a"]))
      {pid, monitor} = spawn_monitor(fn -> Enum.to_list(stream) end)
      assert_receive {:running, ^pid}

      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}

      assert ReadableStream.locked?(stream)

      assert_raise TypeError, "ReadableStream is already locked", fn ->
        ReadableStream.get_reader(stream)
      end
    end

    test "a halt stops the enumerable, as a cancel does" do
      stream = ReadableStream.from(resource(["a", "b", "c"]))
      keys = Process.get_keys()

      assert Enum.take(stream, 1) == ["a"]
      assert_received :stopped
      # The enumeration keeps no value in the process dictionary.
      assert Process.get_keys() == keys
      refute ReadableStream.locked?(stream)
      assert ReadableStream.disturbed?(stream)
    end

    test "a suspended enumeration reads the enumerable, and its halt stops it" do
      stream = ReadableStream.from(resource([1, 2, 3]))
      assert Enum.zip(stream, [:a, :b]) == [{1, :a}, {2, :b}]
      assert_received :stopped
      refute ReadableStream.locked?(stream)

      stream = ReadableStream.from(resource([1, 2]))
      assert Enum.zip(stream, [:a, :b, :c]) == [{1, :a}, {2, :b}]
      assert_received :stopped
      refute ReadableStream.locked?(stream)
    end

    test "a failure of the enumerable is the error of the stream, as with a process" do
      for kind <- [:raise, :throw, :exit, :throw_abort] do
        source = failing(["a", "b"], {kind, 1})
        stream = ReadableStream.from(source)

        direct = outcome(fn -> Enum.to_list(stream) end)
        process = outcome(fn -> Enum.to_list(ReadableStream.from_enumerable(source, [])) end)

        assert direct == process
        assert {:raised, _error} = direct
        refute ReadableStream.locked?(stream)
      end
    end

    test "a failure of the enumerable in its stop after a halt has no effect, as with a process" do
      for failure <- [fn -> raise "stop failure" end, fn -> throw(:stop_failure) end] do
        source = Stream.resource(fn -> 0 end, &{[&1], &1 + 1}, fn _n -> failure.() end)

        assert Enum.take(ReadableStream.from(source), 2) == [0, 1]
        assert Enum.zip(ReadableStream.from(source), [:a]) == [{0, :a}]
        assert Enum.take(ReadableStream.from_enumerable(source, []), 2) == [0, 1]
      end
    end

    test "a failure of the function of the enumeration stays as it is" do
      stream = ReadableStream.from(resource([1]))

      assert_raise ArgumentError, "consumer failure", fn ->
        Enum.each(stream, fn _element -> raise ArgumentError, "consumer failure" end)
      end

      assert_received :stopped
      refute ReadableStream.locked?(stream)

      assert catch_throw(Enum.each(ReadableStream.from([1]), fn _ -> throw(:mine) end)) == :mine
      assert catch_exit(Enum.each(ReadableStream.from([1]), fn _ -> exit(:mine) end)) == :mine
    end

    test "of a stream that a cancel closed gives no element, and the enumerable does not start" do
      stream = ReadableStream.from(resource(["a"]))
      assert await(ReadableStream.cancel(stream, :stop)) == :ok

      assert Enum.to_list(stream) == []
      refute_received :started
    end

    test "of a stream with a process reads that process" do
      stream = ReadableStream.from(reporting(["a"]))
      [first, second] = ReadableStream.tee(stream)

      assert Enum.to_list(first) == ["a"]
      assert Enum.to_list(second) == ["a"]
      assert_received {:element, pid, "a"}
      refute pid == self()
    end
  end

  describe "a read that needs a process" do
    test "a reader starts the stream process, which runs the enumerable" do
      stream = ReadableStream.from(reporting(["a"]))
      reader = ReadableStream.get_reader(stream)

      assert await(ReadableStreamDefaultReader.read(reader)) == %{value: "a", done: false}
      assert await(ReadableStreamDefaultReader.read(reader)) == %{value: nil, done: true}
      assert_received {:element, pid, "a"}
      refute pid == self()
    end

    test "the stream process belongs to the process that started it" do
      test = self()
      stream = ReadableStream.from(["a", "b"])

      # The process reads one chunk, releases the lock, and stays.
      {owner, monitor} =
        spawn_monitor(fn ->
          reader = ReadableStream.get_reader(stream)
          send(test, {:read, await(ReadableStreamDefaultReader.read(reader))})
          :ok = ReadableStreamDefaultReader.release_lock(reader)
          send(test, :released)

          receive do
            :never -> :ok
          end
        end)

      assert_receive {:read, %{value: "a", done: false}}
      assert_receive :released
      assert {:process, pid} = LazyStream.state(stream.lazy)
      stream_monitor = Process.monitor(pid)

      # The stream process monitors its owner. A failure of its owner stops
      # it at once: no process holds its lock.
      assert {:monitored_by, monitors} = Process.info(owner, :monitored_by)
      assert pid in monitors

      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}
      assert_receive {:DOWN, ^stream_monitor, :process, ^pid, _reason}, 2_000
    end

    test "a pipe starts the stream process" do
      test = self()

      sink =
        WritableStream.new(%{write: fn chunk, _controller -> send(test, {:wrote, chunk}) end})

      assert await(ReadableStream.pipe_to(ReadableStream.from(["a", "b"]), sink)) == :ok
      assert_received {:wrote, "a"}
      assert_received {:wrote, "b"}
    end

    test "the dispatcher of a fetch with a signal gets a stream with its process at once" do
      controller = AbortController.new()

      stream =
        Web.AsyncContext.with_signal(controller.signal, fn -> ReadableStream.from(["a"]) end)

      assert is_pid(stream.controller_pid)
      assert Enum.to_list(stream) == ["a"]
    end
  end

  describe "a body function" do
    test "reads the enumerable in the process of the promise, and keeps the lock" do
      response = Response.new(ReadableStream.from(reporting(["he", "llo"])))

      assert await(Response.text(response)) == "hello"
      assert_received {:element, pid, "he"}
      refute pid == self()
      assert ReadableStream.locked?(response.body)
      assert ReadableStream.disturbed?(response.body)
      assert response.body.controller_pid == nil
    end

    test "gives the value of each body function" do
      chunks = fn -> ReadableStream.from([~s({"a":), Uint8Array.from("1}")]) end

      assert await(Response.json(Response.new(chunks.()))) == %{"a" => 1}
      assert Uint8Array.to_binary(await(Response.bytes(Response.new(chunks.())))) == ~s({"a":1})

      assert ArrayBuffer.data(await(Response.array_buffer(Response.new(chunks.())))) ==
               ~s({"a":1})

      assert Blob.to_binary(await(Response.blob(Response.new(chunks.())))) == ~s({"a":1})
    end

    test "a chunk that is not bytes rejects with TypeError, and stops the enumerable" do
      response = Response.new(ReadableStream.from(resource(["a", 1, "b"])))

      assert %TypeError{message: "Body stream chunk must be binary, Uint8Array, or iodata"} =
               catch_exit(await(Response.text(response)))

      assert_receive :stopped
    end

    # "Read all bytes" of the Streams Standard does not cancel the stream at
    # a chunk that is not bytes: the stream process keeps its enumerable.
    test "a chunk that is not bytes from a stream process rejects with TypeError" do
      response = Response.new(ReadableStream.from_enumerable(["a", 1, "b"], []))

      assert %TypeError{message: "Body stream chunk must be binary, Uint8Array, or iodata"} =
               catch_exit(await(Response.text(response)))
    end

    test "a failure of the enumerable rejects with the error of the stream, as with a process" do
      for kind <- [:raise, :throw, :exit, :throw_abort] do
        source = failing(["a", "b"], {kind, 1})

        direct =
          outcome(fn -> await(Response.text(Response.new(ReadableStream.from(source)))) end)

        process =
          outcome(fn ->
            await(Response.text(Response.new(ReadableStream.from_enumerable(source, []))))
          end)

        assert direct == process
        assert {:exited, _reason} = direct
      end
    end
  end

  # The body of a request of the plug `Web`: a byte stream, as the Fetch
  # Standard specifies, with no process until a stream read needs one.
  describe "a byte stream of an enumerable" do
    test "an enumeration gives each chunk as a Uint8Array, with no stream process" do
      stream = ReadableStream.__byte_enumerable__(reporting(["ab", "c"]))
      test = self()

      chunks = Enum.to_list(stream)
      assert Enum.all?(chunks, &match?(%Uint8Array{}, &1))
      assert Enum.map(chunks, &Uint8Array.to_binary/1) == ["ab", "c"]
      assert_received {:element, ^test, "ab"}
      assert stream.controller_pid == nil
      assert LazyStream.__stream__(stream.lazy) == nil
    end

    test "a body function reads the enumerable in the process of the promise" do
      response = Response.new(ReadableStream.__byte_enumerable__(reporting(["ab", "c"])))

      assert await(Response.text(response)) == "abc"
      assert_received {:element, pid, "ab"}
      refute pid == self()
      assert response.body.controller_pid == nil
      assert LazyStream.__stream__(response.body.lazy) == nil
    end

    test "a BYOB reader starts a byte stream process, which runs the enumerable" do
      stream = ReadableStream.__byte_enumerable__(reporting(["abc"]))
      reader = ReadableStream.get_reader(stream, mode: "byob")

      assert %{done: false, value: view} =
               await(ReadableStreamBYOBReader.read(reader, Uint8Array.new(ArrayBuffer.new(2))))

      assert Uint8Array.to_binary(view) == "ab"
      assert_received {:element, pid, "abc"}
      refute pid == self()

      assert %{done: false, value: view} =
               await(ReadableStreamBYOBReader.read(reader, Uint8Array.new(ArrayBuffer.new(2))))

      assert Uint8Array.to_binary(view) == "c"

      # The read waits for the end of the enumerable: the close ends it.
      assert %{done: true, value: view} =
               await(ReadableStreamBYOBReader.read(reader, Uint8Array.new(ArrayBuffer.new(2))))

      assert Uint8Array.byte_length(view) == 0
    end

    test "a default reader of the stream process gets each chunk as a Uint8Array" do
      reader = ReadableStream.get_reader(ReadableStream.__byte_enumerable__(["ab"]))

      assert %{done: false, value: %Uint8Array{} = chunk} =
               await(ReadableStreamDefaultReader.read(reader))

      assert Uint8Array.to_binary(chunk) == "ab"
      assert %{done: true} = await(ReadableStreamDefaultReader.read(reader))
    end

    test "with an ambient signal, the stream process starts at once, as a byte stream" do
      controller = AbortController.new()

      stream =
        Web.AsyncContext.with_signal(controller.signal, fn ->
          ReadableStream.__byte_enumerable__(["a"])
        end)

      assert is_pid(stream.controller_pid)
      reader = ReadableStream.get_reader(stream, mode: "byob")

      assert %{done: false, value: view} =
               await(ReadableStreamBYOBReader.read(reader, Uint8Array.new(ArrayBuffer.new(1))))

      assert Uint8Array.to_binary(view) == "a"
    end
  end

  describe "the property" do
    # A stream with no process and a stream with a process give the same
    # elements and the same errors. The enumerable starts one time at
    # most, and stops after its start. A raise in a suspended enumeration
    # calls the stop function of `Stream.transform/4` 2 times, also with no
    # stream.
    property "a stream of from/1 gives the results of a stream with a process" do
      check all(
              elements <- list_of(string(:alphanumeric, max_length: 3), max_length: 5),
              failure <-
                one_of([
                  constant(:none),
                  tuple({member_of([:raise, :throw, :exit, :throw_abort]), integer(0..5)})
                ]),
              read <-
                one_of([
                  constant(:to_list),
                  constant(:text),
                  tuple({member_of([:take, :zip]), integer(0..6)})
                ])
            ) do
        source = if failure == :none, do: elements, else: failing(elements, failure)

        direct = read_outcome(read, ReadableStream.from(resource(source)))
        messages = lifecycle()
        process = read_outcome(read, ReadableStream.from_enumerable(source, []))

        assert direct == process

        assert messages == [] or
                 (hd(messages) == :started and Enum.count(messages, &(&1 == :started)) == 1 and
                    :stopped in messages)
      end
    end
  end

  defp read_outcome(:to_list, stream), do: outcome(fn -> Enum.to_list(stream) end)

  defp read_outcome(:text, stream),
    do: outcome(fn -> await(Response.text(Response.new(stream))) end)

  defp read_outcome({:take, count}, stream), do: outcome(fn -> Enum.take(stream, count) end)

  defp read_outcome({:zip, count}, stream),
    do: outcome(fn -> Enum.zip(stream, List.duplicate(:x, count)) end)

  # The messages of the start and of the stop of the enumerable. The
  # process of a promise sends them before the promise settles.
  defp lifecycle do
    receive do
      message when message in [:started, :stopped] -> [message | lifecycle()]
    after
      0 -> []
    end
  end
end

defmodule Web.ReadableStreamFromDirectLimitTest do
  # The setting `:max_body_size` is global: the module does not run at the
  # same time as other tests.
  use ExUnit.Case, async: false
  use Web

  setup do
    previous = Application.get_env(:web, :max_body_size)
    Application.put_env(:web, :max_body_size, 4)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, :max_body_size),
        else: Application.put_env(:web, :max_body_size, previous)
    end)
  end

  test "a body larger than max_body_size rejects, and stops the enumerable" do
    test = self()

    source =
      Stream.resource(fn -> 0 end, &{["ab"], &1 + 1}, fn _n -> send(test, :stopped) end)

    assert %TypeError{cause: {:max_body_size, 4}} =
             catch_exit(await(Response.text(Response.new(ReadableStream.from(source)))))

    assert_receive :stopped
  end
end
