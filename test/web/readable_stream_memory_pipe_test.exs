defmodule Web.ReadableStreamMemoryPipeTest do
  # `Web.ReadableStream.pipe_through/3` with a source that has its chunks in
  # memory: see "A pipe with no process" in `Web.Stream`. The pipe has the
  # same results as the usual pipe, and starts no process.
  use ExUnit.Case, async: true
  use ExUnitProperties
  use Web, except: [File]

  alias Web.CompressionStream
  alias Web.DecompressionStream
  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultController
  alias Web.ReadableStreamDefaultReader, as: Reader
  alias Web.Response
  alias Web.Test.Poll
  alias Web.TransformStream
  alias Web.Uint8Array
  alias Web.WritableStream

  # A callback that gives its output with its result.
  defmodule Doubler do
    use Web.Stream

    @impl Web.Stream
    def start(_pid, _opts), do: {:producer_consumer, []}

    @impl Web.Stream
    def write(chunk, _ctrl, seen), do: {:ok, [chunk | seen], chunk * 2}

    @impl Web.Stream
    def flush(_ctrl, seen), do: {:ok, seen, {:all, Enum.reverse(seen)}}
  end

  defp memory_pipe(%{controller_pid: pid}), do: ReadableStream.__get_slots__(pid).memory_pipe

  # An enumerable that is not a list gets the usual pipe.
  defp usual(chunks), do: chunks |> Stream.map(& &1) |> ReadableStream.from()

  defp collect(stream) do
    {:ok, Enum.map(stream, &to_string/1)}
  rescue
    error -> {:error, error.__struct__, Exception.message(error)}
  end

  describe "the result of the pipe" do
    property "a list has the same result as the usual pipe, for each codec" do
      check all(
              chunks <- list_of(one_of([binary(), string(:ascii, length: 300)]), max_length: 6),
              format <- member_of(["gzip", "deflate", "deflate-raw", "brotli", "zstd"]),
              max_runs: 60
            ) do
        views = Enum.map(chunks, &Uint8Array.from/1)

        [memory, usual] =
          for source <- [ReadableStream.from(views), usual(views)] do
            compressed = ReadableStream.pipe_through(source, CompressionStream.new(format))
            Enum.map_join(compressed, &to_string/1)
          end

        assert memory == usual

        assert [Uint8Array.from(memory)]
               |> ReadableStream.from()
               |> ReadableStream.pipe_through(DecompressionStream.new(format))
               |> Enum.map_join(&to_string/1) == Enum.join(chunks)
      end
    end

    property "a transformer gets each chunk, and its error goes to the reader" do
      check all(
              chunks <- list_of(member_of([1, 2, 3, :raise]), max_length: 5),
              readable <- integer(0..2),
              writable <- integer(1..3),
              max_runs: 60
            ) do
        transformer = %{
          transform: fn chunk, controller ->
            if chunk == :raise, do: raise(ArgumentError, "a chunk")

            for _copy <- 1..chunk,
                do: Web.TransformStreamDefaultController.enqueue(controller, chunk)
          end,
          flush: &Web.TransformStreamDefaultController.enqueue(&1, :end)
        }

        [memory, usual] =
          for source <- [ReadableStream.from(chunks), usual(chunks)] do
            stream =
              TransformStream.new(transformer,
                readable_strategy: %Web.CountQueuingStrategy{high_water_mark: readable},
                writable_strategy: %Web.CountQueuingStrategy{high_water_mark: writable}
              )

            source |> ReadableStream.pipe_through(stream) |> collect()
          end

        assert memory == usual

        if :raise not in chunks do
          copies = Enum.flat_map(chunks, &List.duplicate(to_string(&1), &1))
          assert memory == {:ok, copies ++ ["end"]}
        end
      end
    end

    test "a body of bytes gives one chunk, and a body with no bytes gives none" do
      for {body, text} <- [{"hello", "hello"}, {"", ""}, {Uint8Array.from("view"), "view"}] do
        compressed =
          Response.new(body).body |> ReadableStream.pipe_through(CompressionStream.new("gzip"))

        assert compressed |> Enum.map_join(&to_string/1) |> :zlib.gunzip() == text
      end
    end

    test "a chunk that is not bytes puts the compression in the errored state" do
      cs = CompressionStream.new("gzip")
      source = ReadableStream.from([:atom, "bytes"])
      compressed = ReadableStream.pipe_through(source, cs)

      assert {:error, Web.TypeError, message} = collect(compressed)
      assert message =~ "CompressionStream"
      refute ReadableStream.locked?(source)
      refute WritableStream.locked?(cs.writable)
      assert Enum.to_list(source) == []
    end
  end

  describe "the locks of the pipe" do
    test "the pipe holds the two locks until its end" do
      cs = CompressionStream.new("gzip")
      source = ReadableStream.from(["one", "two"])
      compressed = ReadableStream.pipe_through(source, cs)

      assert compressed == cs.readable
      assert %{chunks: ["two"]} = memory_pipe(compressed)
      assert ReadableStream.locked?(source)
      assert ReadableStream.disturbed?(source)
      assert WritableStream.locked?(cs.writable)
      assert_raise Web.TypeError, fn -> ReadableStream.get_reader(source) end
      assert_raise Web.TypeError, fn -> WritableStream.get_writer(cs.writable) end
      assert %Web.TypeError{} = catch_exit(await(WritableStream.abort(cs.writable)))

      assert compressed |> Enum.map_join(&to_string/1) |> :zlib.gunzip() == "onetwo"

      assert memory_pipe(compressed) == nil
      refute ReadableStream.locked?(source)
      assert ReadableStream.disturbed?(source)
      refute WritableStream.locked?(cs.writable)
      assert Enum.to_list(source) == []
    end

    # An event between the request of a step and the step can change the
    # state. The state function gets such a step here.
    test "a step that comes when the pipe is not ready changes nothing" do
      stream = %Web.Stream{module: Doubler, type: :producer_consumer, impl_state: []}
      assert Web.Stream.writable(:internal, :memory_pipe_step, stream) == :keep_state_and_data
    end

    test "a cancel of the readable side ends the pipe" do
      cs = CompressionStream.new("gzip")
      source = ReadableStream.from(["one", "two"])
      reader = source |> ReadableStream.pipe_through(cs) |> ReadableStream.get_reader()
      assert :ok = await(Reader.cancel(reader, :stop))

      refute ReadableStream.locked?(source)
      refute WritableStream.locked?(cs.writable)
      assert Enum.to_list(source) == []
    end

    test "the lock of the pipe does not keep a stream whose owner stopped" do
      test = self()
      source = ReadableStream.from(["one", "two"])

      {owner, monitor} =
        spawn_monitor(fn ->
          compressed = ReadableStream.pipe_through(source, CompressionStream.new("gzip"))
          send(test, {:stream, compressed.controller_pid, memory_pipe(compressed)})
          exit(:shutdown)
        end)

      assert_receive {:stream, stream, %{}}, 5_000
      assert_receive {:DOWN, ^monitor, :process, ^owner, :shutdown}, 5_000
      Poll.eventually(fn -> not ReadableStream.locked?(source) end)
      monitor = Process.monitor(stream)
      assert_receive {:DOWN, ^monitor, :process, ^stream, _reason}, 5_000
      assert Enum.to_list(source) == []
    end
  end

  describe "the usual pipe" do
    test "a source that is not a list in memory, or an option, gets the usual pipe" do
      controller = Web.AbortController.new()

      for {source, options} <- [
            {usual(["one"]), []},
            {ReadableStream.from(["one"]), [signal: controller.signal]},
            {ReadableStream.new(%{
               start: fn controller ->
                 ReadableStreamDefaultController.enqueue(controller, "one")
                 ReadableStreamDefaultController.close(controller)
               end
             }), []}
          ] do
        compressed =
          ReadableStream.pipe_through(source, CompressionStream.new("gzip"), options)

        assert memory_pipe(compressed) == nil
        assert compressed |> Enum.map_join(&to_string/1) |> :zlib.gunzip() == "one"
      end
    end

    test "a body with a signal gets the usual pipe, which sees an abort" do
      controller = Web.AbortController.new()

      body =
        Web.AsyncContext.with_signal(controller.signal, fn -> Response.new("the body").body end)

      Web.AbortController.abort(controller, :stop)
      compressed = ReadableStream.pipe_through(body, CompressionStream.new("gzip"))
      assert memory_pipe(compressed) == nil
      assert catch_exit(await(Reader.read(ReadableStream.get_reader(compressed)))) == :stop
    end

    # See "The lock rule of the two sides" in `Web.Stream`.
    test "a side of a transform stream that asks for its end does not take the source" do
      test = self()

      {owner, monitor} =
        spawn_monitor(fn ->
          send(test, {:stream, TransformStream.__new__(%{}, [], [], linger: 0)})
          receive(do: (:stop -> :ok))
        end)

      assert_receive {:stream, %{readable: readable, writable: writable}}, 5_000
      true = :erlang.suspend_process(readable.controller_pid)
      send(owner, :stop)
      assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}, 5_000

      Poll.eventually(fn ->
        WritableStream.__get_slots__(writable.controller_pid).transform.ending
      end)

      source = ReadableStream.from(["one"])
      refute Web.Stream.pipe_from_memory(writable.controller_pid, source.lazy)
      assert Enum.to_list(source) == ["one"]
      true = :erlang.resume_process(readable.controller_pid)
    end

    test "an improper list gives the error of its enumeration" do
      compressed =
        [1 | 2] |> ReadableStream.from() |> ReadableStream.pipe_through(TransformStream.new())

      assert memory_pipe(compressed) == nil
      assert {:error, FunctionClauseError, _message} = collect(compressed)
    end

    test "a source that a read used gives its state" do
      locked = ReadableStream.from(["one"])
      _reader = ReadableStream.get_reader(locked)

      assert_raise Web.TypeError, "ReadableStream is already locked", fn ->
        ReadableStream.pipe_through(locked, CompressionStream.new("gzip"))
      end

      consumed = ReadableStream.from(["one"])
      assert Enum.to_list(consumed) == ["one"]
      compressed = ReadableStream.pipe_through(consumed, CompressionStream.new("gzip"))
      assert compressed |> Enum.map_join(&to_string/1) |> :zlib.gunzip() == ""
    end

    test "a destination that is locked does not take the source" do
      cs = CompressionStream.new("gzip")
      _writer = WritableStream.get_writer(cs.writable)
      source = ReadableStream.from(["one"])

      assert_raise Web.TypeError, "WritableStream is already locked", fn ->
        ReadableStream.pipe_through(source, cs)
      end

      refute ReadableStream.locked?(source)
      refute ReadableStream.disturbed?(source)
      assert Enum.to_list(source) == ["one"]
    end

    test "a destination that closed cancels the source" do
      cs = CompressionStream.new("gzip")
      assert :ok = await(ReadableStream.cancel(cs.readable))
      source = ReadableStream.from(["one"])
      assert cs.readable == ReadableStream.pipe_through(source, cs)

      Poll.eventually(fn -> not ReadableStream.locked?(source) end)
      assert Enum.to_list(source) == []
    end
  end

  describe "the output of a callback" do
    test "the output goes to the reader before the write is complete" do
      {:ok, pid} = Web.Stream.start_link(Doubler, high_water_mark: 1)

      pair = %{
        readable: %ReadableStream{controller_pid: pid},
        writable: %WritableStream{controller_pid: pid}
      }

      assert [1, 2, 3]
             |> ReadableStream.from()
             |> ReadableStream.pipe_through(pair)
             |> Enum.to_list() ==
               [2, 4, 6, {:all, [1, 2, 3]}]
    end

    test "a size of the output that is not valid is the error of the stream" do
      {:ok, pid} =
        Web.Stream.start_link(Doubler, high_water_mark: 1, readable_size: fn _ -> -1 end)

      writer = WritableStream.get_writer(%WritableStream{controller_pid: pid})

      write = Web.WritableStreamDefaultWriter.write(writer, 1)
      assert %Web.RangeError{} = catch_exit(await(write))
      assert ReadableStream.__get_slots__(pid).state == :errored
    end
  end
end
