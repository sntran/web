defmodule Web.Security.StreamsTest do
  # The reproductions of the findings of the audit of the streams, the
  # promises, and the decoders and encoders of text: one `describe` for each
  # finding.
  #
  # Each test asserts the safe behavior.
  #
  # The tests count the processes of the VM, thus they do not run at the
  # same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.ArrayBuffer
  alias Web.ReadableStream
  alias Web.ReadableStreamAsyncIterator
  alias Web.ReadableStreamBYOBReader
  alias Web.ReadableStreamDefaultController
  alias Web.ReadableStreamDefaultReader
  alias Web.Uint8Array

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # Waits until the process `pid` stops. A process that does not stop in
  # 1000 ms fails the test.
  defp assert_stops(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
  end

  # A stream that gives the chunks of `chunks`, and then closes.
  defp stream_of(chunks) do
    ReadableStream.new(%{
      start: fn controller ->
        Enum.each(chunks, &ReadableStreamDefaultController.enqueue(controller, &1))
        ReadableStreamDefaultController.close(controller)
      end
    })
  end

  # ---------------------------------------------------------------------------
  # New item 1: a read keeps its chunk for the linger time
  # ---------------------------------------------------------------------------

  describe "the chunk of a read (new item 1)" do
    test "the promise of read/1 stops at its first delivery" do
      reader = ReadableStream.get_reader(stream_of(["a", "b"]))
      promise = ReadableStreamDefaultReader.read(reader)

      assert Web.await(promise) == %{value: "a", done: false}
      assert_stops(promise.pid)

      # The promise released its outcome: keep the value, not the promise.
      assert %Web.TypeError{} = catch_exit(Web.await(promise))
      assert Web.await(ReadableStreamDefaultReader.read(reader)) == %{value: "b", done: false}
    end

    test "the promise of a BYOB read stops at its first delivery" do
      stream = ReadableStream.from([<<1, 2, 3>>]) |> byte_stream()
      reader = ReadableStream.get_reader(stream, mode: "byob")
      promise = ReadableStreamBYOBReader.read(reader, Uint8Array.new(ArrayBuffer.new(3)))

      assert %{value: view, done: false} = Web.await(promise)
      assert Uint8Array.to_binary(view) == <<1, 2, 3>>
      assert_stops(promise.pid)
    end

    test "the promise of next/1 of the async iterator stops at its first delivery" do
      iterator = ReadableStream.values(stream_of(["a"]))
      promise = ReadableStreamAsyncIterator.next(iterator)

      assert Web.await(promise) == %{value: "a", done: false}
      assert_stops(promise.pid)
    end

    test "a chained promise takes the chunk, and the read promise stops" do
      reader = ReadableStream.get_reader(stream_of(["a"]))
      promise = ReadableStreamDefaultReader.read(reader)
      chained = Web.Promise.then(promise, fn %{value: value} -> value end)

      assert Web.await(chained) == "a"
      assert_stops(promise.pid)
    end

    test "a loop of reads of small chunks keeps no process for a chunk" do
      chunk = :binary.copy("c", 100)

      stream =
        ReadableStream.new(
          %{
            pull: fn c ->
              for _ <- 1..64, do: ReadableStreamDefaultController.enqueue(c, chunk)
            end
          },
          high_water_mark: 64
        )

      reader = ReadableStream.get_reader(stream)
      before = :erlang.system_info(:process_count)

      pids =
        for _ <- 1..2_000 do
          promise = ReadableStreamDefaultReader.read(reader)
          assert %{value: ^chunk, done: false} = Web.await(promise)
          promise.pid
        end

      Enum.each(pids, &assert_stops/1)
      assert :erlang.system_info(:process_count) - before < 50
    end

    property "a loop of reads gives each chunk, and keeps no read promise" do
      check all(chunks <- list_of(binary(min_length: 1), max_length: 20), max_runs: 50) do
        reader = ReadableStream.get_reader(stream_of(chunks))

        {values, pids} =
          Enum.map_reduce(chunks, [], fn _chunk, pids ->
            promise = ReadableStreamDefaultReader.read(reader)
            %{value: value, done: false} = Web.await(promise)
            {value, [promise.pid | pids]}
          end)

        assert values == chunks
        assert Web.await(ReadableStreamDefaultReader.read(reader)) == %{value: nil, done: true}
        Enum.each(pids, &assert_stops/1)
      end
    end
  end

  # A byte stream with the chunks of `stream`.
  defp byte_stream(stream) do
    reader = ReadableStream.get_reader(stream)

    ReadableStream.new(%{
      type: "bytes",
      pull: fn controller ->
        case Web.await(ReadableStreamDefaultReader.read(reader)) do
          %{done: true} -> Web.ReadableByteStreamController.close(controller)
          %{value: value} -> Web.ReadableByteStreamController.enqueue(controller, value)
        end
      end
    })
  end
end
