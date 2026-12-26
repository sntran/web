defmodule Web.WritableStreamSinkCloseTest do
  # The close of a writable stream by its sink, as `Web.Socket` does at the
  # end of the data of the peer: see `Web.Stream.close_after_write/1` and
  # `tla/SocketClose.tla`. A write in flight completes with the result of
  # the sink. Then the stream closes.
  use ExUnit.Case, async: true
  use ExUnitProperties
  import Web, only: [await: 1]

  alias Web.TypeError
  alias Web.WritableStream
  alias Web.WritableStreamDefaultWriter

  # A sink that tells the test about each write and each close. A write
  # waits until the test sends its result.
  defp held_stream do
    test = self()

    WritableStream.new(%{
      write: fn chunk, _controller ->
        send(test, {:writing, self(), chunk})

        receive do
          {:result, result} -> result
        end
      end,
      close: fn _controller -> send(test, :sink_closed) end,
      abort: fn reason -> send(test, {:sink_aborted, reason}) end
    })
  end

  # The stream handled each message that the test sent to it before this
  # call: the messages of one process come in their order.
  defp slots(stream), do: WritableStream.__get_slots__(stream.controller_pid)

  defp close_after_write(stream) do
    Web.Stream.close_after_write(stream.controller_pid)
    slots(stream)
  end

  defp closed_error?(promise) do
    match?(%TypeError{message: "The stream is closed."}, catch_exit(await(promise)))
  end

  test "a write in flight fulfils, and then the stream closes" do
    stream = held_stream()
    writer = WritableStream.get_writer(stream)

    first = WritableStreamDefaultWriter.write(writer, "first")
    assert_receive {:writing, sink, "first"}
    second = WritableStreamDefaultWriter.write(writer, "second")

    # The stream waits for the write in flight: it is not closed yet, and the
    # close of the sink did not run.
    assert %{state: :writable} = close_after_write(stream)
    refute_received :sink_closed

    send(sink, {:result, :ok})
    assert await(first) == :ok

    # The write in the queue did not start: it rejects with the error of a
    # closed stream.
    assert closed_error?(second)
    refute_received {:writing, _sink, "second"}
    assert_receive :sink_closed
    assert await(WritableStreamDefaultWriter.closed(writer)) == :ok
    assert %{state: :closed} = slots(stream)
    assert closed_error?(WritableStreamDefaultWriter.write(writer, "late"))
  end

  test "a write in flight that fails rejects with its failure, and the stream closes" do
    stream = held_stream()
    writer = WritableStream.get_writer(stream)

    write = WritableStreamDefaultWriter.write(writer, "chunk")
    assert_receive {:writing, sink, "chunk"}
    assert %{state: :writable} = close_after_write(stream)

    send(sink, {:result, Web.Promise.reject(:send_failed)})
    assert catch_exit(await(write)) == :send_failed

    # The sink closed the stream before the failure: the stream is closed,
    # not errored.
    assert await(WritableStreamDefaultWriter.closed(writer)) == :ok
    assert %{state: :closed} = slots(stream)
    assert_received :sink_closed
  end

  test "with no write in flight, the stream closes at once" do
    stream = held_stream()
    writer = WritableStream.get_writer(stream)

    assert %{state: :closed} = close_after_write(stream)
    assert_received :sink_closed
    assert await(WritableStreamDefaultWriter.closed(writer)) == :ok
    assert closed_error?(WritableStreamDefaultWriter.write(writer, "late"))
  end

  test "a close of the writer during the write fulfils when the stream closes" do
    stream = held_stream()
    writer = WritableStream.get_writer(stream)

    write = WritableStreamDefaultWriter.write(writer, "chunk")
    assert_receive {:writing, sink, "chunk"}
    close = WritableStreamDefaultWriter.close(writer)
    assert %{state: :closing} = close_after_write(stream)

    send(sink, {:result, :ok})
    assert await(write) == :ok
    assert await(close) == :ok
    assert %{state: :closed} = slots(stream)
  end

  test "an abort of the writer during the write comes first" do
    stream = held_stream()
    writer = WritableStream.get_writer(stream)

    write = WritableStreamDefaultWriter.write(writer, "chunk")
    assert_receive {:writing, sink, "chunk"}
    assert %{state: :writable} = close_after_write(stream)

    # The abort waits for the write in flight, as the Streams Standard
    # specifies. Then the stream errors, and the sink gets the abort.
    abort = WritableStreamDefaultWriter.abort(writer, :stop)
    assert %{state: :erroring} = slots(stream)

    send(sink, {:result, :ok})
    assert await(write) == :ok
    assert await(abort) == :ok
    assert_receive {:sink_aborted, :stop}
    refute_received :sink_closed
    assert %{state: :errored} = slots(stream)
  end

  test "a stream that is errored stays errored" do
    stream = held_stream()
    writer = WritableStream.get_writer(stream)
    assert await(WritableStreamDefaultWriter.abort(writer, :stop)) == :ok
    assert_receive {:sink_aborted, :stop}

    assert %{state: :errored} = close_after_write(stream)
    refute_received :sink_closed
  end

  property "the write in flight has its own result, and each write in the queue rejects" do
    check all(
            queued <- integer(0..4),
            outcome <- member_of([:ok, :failure])
          ) do
      stream = held_stream()
      writer = WritableStream.get_writer(stream)

      first = WritableStreamDefaultWriter.write(writer, :first)
      assert_receive {:writing, sink, :first}
      writes = for index <- 1..queued//1, do: WritableStreamDefaultWriter.write(writer, index)
      assert %{state: :writable} = close_after_write(stream)

      case outcome do
        :ok ->
          send(sink, {:result, :ok})
          assert await(first) == :ok

        :failure ->
          send(sink, {:result, Web.Promise.reject(:send_failed)})
          assert catch_exit(await(first)) == :send_failed
      end

      assert Enum.all?(writes, &closed_error?/1)
      assert await(WritableStreamDefaultWriter.closed(writer)) == :ok
      assert %{state: :closed} = slots(stream)
      assert_received :sink_closed
      refute_received {:writing, _sink, _chunk}
    end
  end
end
