defmodule Web.ReadableStreamFromIteratorTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web, only: [await: 1]

  alias Web.AsyncIterator
  alias Web.Internal.AsyncStep
  alias Web.Promise
  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultController, as: Controller
  alias Web.ReadableStreamDefaultReader, as: Reader
  alias Web.Test.ScriptedIterator, as: Script
  alias Web.TypeError

  # `ReadableStream.from/1` of an async iterator: ReadableStreamFromIterable
  # of the Streams Standard. In most tests, the test process serves the
  # iterator: see `Web.Test.ScriptedIterator`.

  defp scripted_stream do
    stream = Script.new() |> ReadableStream.from()
    {stream, ReadableStream.get_reader(stream)}
  end

  defp settle(stream), do: Script.settle([stream.controller_pid])

  test "each read calls next one time, and the stream does not read before a read" do
    {stream, reader} = scripted_stream()
    settle(stream)
    Script.refute_step()

    read = Reader.read(reader)
    Script.give(Script.assert_next(), :a)
    assert await(read) == %{value: :a, done: false}

    settle(stream)
    Script.refute_step()

    read = Reader.read(reader)
    Script.give(Script.assert_next(), :b)
    assert await(read) == %{value: :b, done: false}
  end

  test "a result with done closes the stream, and the stream does not call return" do
    {stream, reader} = scripted_stream()
    read = Reader.read(reader)
    Script.finish(Script.assert_next())

    assert await(read) == %{value: nil, done: true}
    assert await(Reader.closed(reader)) == :ok

    settle(stream)
    Script.refute_return()
  end

  test "a cancel calls return with the reason, and waits for its result" do
    {stream, reader} = scripted_stream()
    cancel = Reader.cancel(reader, :why)
    assert_receive {:"$web_async_iterator", {:return, :why}, target}

    settle(stream)
    assert Promise.peek(cancel) == :pending

    Script.finish(target)
    assert await(cancel) == :ok
  end

  test "a cancel rejects with the reason of a return that rejects" do
    {_stream, reader} = scripted_stream()
    cancel = Reader.cancel(reader, :why)
    Script.fail(Script.assert_return(), :no_close)

    assert catch_exit(await(cancel)) == :no_close
  end

  test "a cancel rejects with a TypeError for a result of return that is not a map" do
    {_stream, reader} = scripted_stream()
    cancel = Reader.cancel(reader, :why)
    AsyncStep.reply(Script.assert_return(), {:fulfilled, :not_an_object})

    assert %TypeError{message: "The result of return() is not an object: :not_an_object"} =
             catch_exit(await(cancel))
  end

  test "a rejection of next puts the stream in the errored state with its reason" do
    {_stream, reader} = scripted_stream()
    read = Reader.read(reader)
    Script.fail(Script.assert_next(), :boom)

    assert catch_exit(await(read)) == :boom
    assert catch_exit(await(Reader.closed(reader))) == :boom
  end

  test "a result of next that is not a map puts the stream in the errored state" do
    {_stream, reader} = scripted_stream()
    read = Reader.read(reader)
    AsyncStep.reply(Script.assert_next(), {:fulfilled, 42})

    assert %TypeError{message: "The result of next() is not an object: 42"} =
             catch_exit(await(read))

    assert %TypeError{} = catch_exit(await(Reader.closed(reader)))
  end

  # The iterator of an enumerable has no source to close: its return only
  # ends the iterator, as a missing method `return` of JavaScript does.
  test "a cancel ends an iterator of AsyncIterator.from/1" do
    iterator = AsyncIterator.from([1, 2, 3])
    reader = iterator |> ReadableStream.from() |> ReadableStream.get_reader()

    assert await(Reader.read(reader)) == %{value: 1, done: false}
    assert await(Reader.cancel(reader, :stop)) == :ok
    assert await(AsyncIterator.next(iterator)) == %{value: nil, done: true}
  end

  # As for an enumerable: a stop of the process that holds the lock cancels
  # the stream, thus the iterator can release its resources.
  test "a stop of the process of the reader cancels the stream, and calls return" do
    test = self()
    stream = ReadableStream.from(Script.new())

    {pid, monitor} =
      spawn_monitor(fn ->
        _reader = ReadableStream.get_reader(stream)
        send(test, :locked)

        receive do
          :stop -> :ok
        end
      end)

    assert_receive :locked
    send(pid, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}

    assert_receive {:"$web_async_iterator", {:return, {:reader_down, :normal}}, target}
    Script.finish(target)
  end

  test "takes the async iterator of a stream, and a cancel cancels that stream" do
    test = self()

    source =
      ReadableStream.new(%{
        start: fn controller ->
          Controller.enqueue(controller, 1)
          Controller.enqueue(controller, 2)
        end,
        cancel: fn reason -> send(test, {:cancel, reason}) end
      })

    reader =
      source |> ReadableStream.values() |> ReadableStream.from() |> ReadableStream.get_reader()

    assert await(Reader.read(reader)) == %{value: 1, done: false}
    assert await(Reader.cancel(reader, :stop)) == :ok
    assert_receive {:cancel, :stop}
    refute ReadableStream.locked?(source)
  end

  property "the stream gives the values of the iterator, and then closes" do
    check all(values <- list_of(term(), max_length: 8)) do
      assert values |> AsyncIterator.from() |> ReadableStream.from() |> Enum.to_list() == values
    end
  end
end
