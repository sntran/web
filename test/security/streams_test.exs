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

  import ExUnit.CaptureLog

  alias Web.ArrayBuffer
  alias Web.AsyncIterator
  alias Web.Promise
  alias Web.PromiseRejectionEvent
  alias Web.ReadableStream
  alias Web.ReadableStreamAsyncIterator
  alias Web.ReadableStreamBYOBReader
  alias Web.ReadableStreamDefaultController
  alias Web.ReadableStreamDefaultReader
  alias Web.Test.ReportForwarder
  alias Web.TextDecoder
  alias Web.Uint8Array
  alias Web.WritableStream
  alias Web.WritableStreamDefaultWriter

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # Waits until the process `pid` stops. A process that does not stop in
  # 1000 ms fails the test.
  defp assert_stops(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
  end

  # Sets the linger time of the promises for the test.
  defp put_linger(linger), do: put_setting(:linger, linger)

  # Sets the setting `key` of `:web` for the test.
  defp put_setting(key, value) do
    previous = Application.fetch_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:web, key, value)
        :error -> Application.delete_env(:web, key)
      end
    end)
  end

  # The entries of the released locks that the stream `pid` keeps, after it
  # handled the DOWN of each promise that stopped. Each call of
  # `:sys.get_state/1` waits for the stream to handle the messages before it.
  defp released_entries(pid, attempts \\ 1_000) do
    {_state, data} = :sys.get_state(pid)

    entries =
      map_size(data.closed_promises) + map_size(data.released_writer_promises) +
        map_size(data.released_monitors)

    if entries == 0 or attempts == 0, do: entries, else: released_entries(pid, attempts - 1)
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

    # Only a read stops at its first delivery. The promise of a write keeps
    # its outcome for the linger time, as each other promise. The time of a
    # stop after the delivery is not known, thus the test examines the
    # options of the promises.
    test "only the promise of a read has no linger time" do
      writer = WritableStream.get_writer(WritableStream.new(%{}))
      reader = ReadableStream.get_reader(stream_of(["a"]))

      [write_options, read_options] =
        promise_options(fn ->
          assert Web.await(WritableStreamDefaultWriter.write(writer, "a")) == :ok
          assert Web.await(ReadableStreamDefaultReader.read(reader)).value == "a"
        end)

      refute Keyword.has_key?(write_options, :linger)
      assert read_options[:linger] == 0
    end
  end

  # The options of each `Web.Promise.__new__/2` call of `fun`, in sequence.
  # The tracer cannot trace its own calls: `fun` runs in a task.
  defp promise_options(fun) do
    mfa = {Promise, :__new__, 2}
    :erlang.trace_pattern(mfa, true, [:global])
    :erlang.trace(:all, true, [:call, {:tracer, self()}])

    task =
      try do
        task = Task.async(fun)
        Task.await(task)
        task
      after
        :erlang.trace(:all, false, [:call])
        :erlang.trace_pattern(mfa, false, [:global])
      end

    ref = :erlang.trace_delivered(:all)
    assert_receive {:trace_delivered, :all, ^ref}
    traced_options(task.pid, [])
  end

  # The calls of the process `pid`.
  defp traced_options(pid, options) do
    receive do
      {:trace, ^pid, :call, {Promise, :__new__, [_executor, opts]}} ->
        traced_options(pid, [opts | options])

      {:trace, _other, :call, {Promise, :__new__, _args}} ->
        traced_options(pid, options)
    after
      0 -> Enum.reverse(options)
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

  # ---------------------------------------------------------------------------
  # M-17: released readers and writers keep their promises in the stream
  # ---------------------------------------------------------------------------

  describe "the promises of a released lock (audit M-17)" do
    test "a released reader gets the same promise closed while the promise lives" do
      reader = ReadableStream.get_reader(ReadableStream.new(%{}))
      closed = ReadableStreamDefaultReader.closed(reader)
      :ok = ReadableStreamDefaultReader.release_lock(reader)

      assert ReadableStreamDefaultReader.closed(reader) == closed
      assert %Web.TypeError{} = catch_exit(Web.await(closed))
    end

    test "a released promise that no process awaits stops after its linger time" do
      put_linger(0)
      stream = ReadableStream.new(%{})
      reader = ReadableStream.get_reader(stream)
      closed = ReadableStreamDefaultReader.closed(reader)
      :ok = ReadableStreamDefaultReader.release_lock(reader)

      assert_stops(closed.pid)
      assert released_entries(stream.controller_pid) == 0

      # A later request gets a new rejected promise, not a promise that
      # stopped.
      later = ReadableStreamDefaultReader.closed(reader)
      assert later.pid == nil

      assert %Web.TypeError{message: "This reader is no longer locked."} =
               catch_exit(Web.await(later))
    end

    test "10,000 lock cycles leave no entry in the stream" do
      put_linger(0)
      readable = ReadableStream.new(%{})
      writable = WritableStream.new(%{})

      pids =
        for _ <- 1..10_000, reduce: [] do
          pids ->
            reader = ReadableStream.get_reader(readable)
            closed = ReadableStreamDefaultReader.closed(reader)
            :ok = ReadableStreamDefaultReader.release_lock(reader)
            writer = WritableStream.get_writer(writable)
            writer_closed = WritableStreamDefaultWriter.closed(writer)
            :ok = WritableStreamDefaultWriter.release_lock(writer)
            [closed.pid, writer_closed.pid | pids]
        end

      Enum.each(pids, &assert_stops/1)
      assert released_entries(readable.controller_pid) == 0
      assert released_entries(writable.controller_pid) == 0
    end

    # A write that does not end keeps the backpressure: then the promise
    # `ready` is pending at the release. Without a write, `ready` is
    # fulfilled: the release replaces it, as the Standard specifies, and the
    # stream keeps no entry for it.
    property "the release rejects the pending promises, and they stop with no await" do
      check all(
              cycles <- list_of(tuple({boolean(), boolean(), boolean()}), max_length: 12),
              max_runs: 50
            ) do
        put_linger(0)

        sink = %{
          write: fn _chunk, _controller -> Web.Promise.new(fn _resolve, _reject -> :ok end) end
        }

        writable = WritableStream.new(sink)

        pids =
          Enum.flat_map(cycles, fn {ready?, closed?, write?} ->
            writer = WritableStream.get_writer(writable)
            if write?, do: WritableStreamDefaultWriter.write(writer, "x")
            ready = if ready? and write?, do: WritableStreamDefaultWriter.ready(writer)
            closed = if closed?, do: WritableStreamDefaultWriter.closed(writer)
            :ok = WritableStreamDefaultWriter.release_lock(writer)

            # No process awaits the promise: its linger time of 0 ms can be
            # complete at the look.
            for %Web.Promise{pid: pid} = promise <- [ready, closed] do
              assert Web.Promise.peek(promise) in [
                       {:rejected, %Web.TypeError{message: "This writer is no longer locked."}},
                       :released
                     ]

              pid
            end
          end)

        Enum.each(pids, &assert_stops/1)
        assert released_entries(writable.controller_pid) == 0
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Second-pass Informational 2: the lock of a reader is a pid
  # ---------------------------------------------------------------------------

  # The requests that a process can send with the pid of the reader.
  defp forged_requests(reader_pid) do
    [
      {:read, reader_pid},
      {:read_batch, reader_pid, 64},
      {:byob_read, reader_pid, Uint8Array.new(ArrayBuffer.new(1)), 1},
      {:release_lock, :reader, reader_pid}
    ]
  end

  describe "a request that names the process of a reader (second-pass Informational 2)" do
    test "takes no chunk, and does not release the lock" do
      stream = stream_of(["a", "b"])
      reader = ReadableStream.get_reader(stream)
      pid = stream.controller_pid

      task =
        Task.async(fn ->
          for request <- forged_requests(self()) ++ forged_requests(reader.owner_pid) do
            :gen_statem.call(pid, request)
          end
        end)

      assert Enum.all?(Task.await(task), &(&1 in [:ok, {:error, :not_locked_by_reader}]))
      assert ReadableStream.locked?(stream)
      assert Web.await(ReadableStreamDefaultReader.read(reader)) == %{value: "a", done: false}
    end

    test "with the pid of the reader in its from takes no chunk" do
      stream = stream_of(["a"])
      reader = ReadableStream.get_reader(stream)
      tag = make_ref()

      # The reply goes to the reader: the test is that process.
      send(stream.controller_pid, {:"$gen_call", {self(), tag}, {:read, self()}})
      assert_receive {^tag, {:error, :not_locked_by_reader}}
      assert Web.await(ReadableStreamDefaultReader.read(reader)) == %{value: "a", done: false}
    end

    property "a reader gets each chunk while a different process sends requests with its pid" do
      check all(
              chunks <- list_of(binary(min_length: 1), min_length: 1, max_length: 10),
              forged <- list_of(integer(0..3), max_length: 20),
              max_runs: 50
            ) do
        stream = stream_of(chunks)
        reader = ReadableStream.get_reader(stream)
        pid = stream.controller_pid
        requests = forged_requests(self())

        forger =
          Task.async(fn ->
            for index <- forged, do: :gen_statem.call(pid, Enum.at(requests, index))
          end)

        values =
          for _chunk <- chunks do
            %{value: value, done: false} = Web.await(ReadableStreamDefaultReader.read(reader))
            value
          end

        assert Enum.all?(Task.await(forger), &(&1 in [:ok, {:error, :not_locked_by_reader}]))
        assert values == chunks
        assert ReadableStream.locked?(stream)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Promises: an exit signal or a message of a different process
  # ---------------------------------------------------------------------------

  # A new cell traps exits, and starts its executor, before it reads its
  # first message. A peek returns when the cell read it.
  defp started(promise) do
    _status = Web.Promise.peek(promise)
    promise
  end

  # The executor of a promise. The cell has one link: its executor.
  defp executor_of(%Web.Promise{pid: pid} = promise) do
    started(promise)
    {:links, [executor]} = Process.info(pid, :links)
    executor
  end

  # Waits until the process `pid` has no link to `other`. The process removes
  # the link when it gets the exit signal of `other`.
  defp await_unlinked(pid, other) do
    {:links, links} = Process.info(pid, :links)
    if other in links, do: await_unlinked(pid, other), else: :ok
  end

  # The stray messages and exit signals that a different process can send.
  defp stray(:exit_normal, promise), do: Process.exit(promise.pid, :normal)
  defp stray(:exit_reason, promise), do: Process.exit(promise.pid, :stray)
  defp stray(:subscribe, promise), do: send(promise.pid, {:subscribe, :not_a_reference})
  defp stray(:peek, promise), do: send(promise.pid, {:peek, "not a reference"})

  defp stray(:outcome, promise),
    do: send(executor_of(promise), {:web_promise, make_ref(), {:fulfilled, :forged}})

  defp stray(:down, promise),
    do: send(executor_of(promise), {:DOWN, make_ref(), :process, self(), :forged})

  @strays [:exit_normal, :exit_reason, :subscribe, :peek, :outcome, :down]

  describe "an exit signal or a message of a different process (new item 4)" do
    test "a pending promise does not stop at an exit signal that it can trap" do
      {promise, resolve, _reject} = Web.Promise.with_resolvers()
      started(promise)
      for reason <- [:normal, :stray, {:shutdown, :stray}], do: Process.exit(promise.pid, reason)

      resolve.(:value)
      assert Web.await(promise) == :value
    end

    test "a pending promise does not stop when a process that linked to it stops" do
      {promise, resolve, _reject} = Web.Promise.with_resolvers()
      # The cell traps exit signals from its start.
      started(promise)

      {linker, ref} =
        spawn_monitor(fn ->
          Process.link(promise.pid)
          exit(:crash)
        end)

      assert_receive {:DOWN, ^ref, :process, ^linker, :crash}
      await_unlinked(promise.pid, linker)

      resolve.(:value)
      assert Web.await(promise) == :value
    end

    test "a promise does not stop at a subscription or a peek with no reference" do
      {promise, resolve, _reject} = Web.Promise.with_resolvers()
      send(promise.pid, {:subscribe, :not_a_reference})
      send(promise.pid, {:peek, "not a reference"})

      resolve.(:value)
      assert Web.await(promise) == :value
    end

    test "a combinator does not take a message that a different process sends to it" do
      {input, resolve, _reject} = Web.Promise.with_resolvers()
      all = Web.Promise.all([input])
      executor = executor_of(all)

      send(executor, {:web_promise, make_ref(), {:fulfilled, :forged}})
      send(executor, {:DOWN, make_ref(), :process, self(), :forged})
      send(executor, :other)

      resolve.(:value)
      assert Web.await(all) == [:value]
    end

    property "a combinator gives the values of its inputs after stray messages and signals" do
      check all(
              values <- list_of(integer(), min_length: 1, max_length: 5),
              strays <- list_of(member_of(@strays), max_length: 12),
              max_runs: 100
            ) do
        inputs = Enum.map(values, fn _value -> Web.Promise.with_resolvers() end)
        Enum.each(inputs, &started(elem(&1, 0)))
        all = started(Web.Promise.all(Enum.map(inputs, &elem(&1, 0))))

        for kind <- strays do
          stray(kind, all)
          {input, _resolve, _reject} = Enum.random(inputs)
          if kind not in [:outcome, :down], do: stray(kind, input)
        end

        for {{_input, resolve, _reject}, value} <- Enum.zip(inputs, values), do: resolve.(value)
        assert Web.await(all) == values
      end
    end
  end

  # ---------------------------------------------------------------------------
  # M-15: each decoder is a process
  # ---------------------------------------------------------------------------

  # The state process of a decoder, or nil.
  defp decoder_pid(decoder), do: GenServer.whereis(TextDecoder.State.name(decoder.ref))

  # The input of one call of a concurrent caller: ASCII text with
  # `stream: true`, or the end of the data. The text of ASCII bytes is the
  # same bytes in each state of a UTF-8 decoder.
  defp decoder_call do
    one_of([
      tuple({constant(:stream), string(:ascii, max_length: 4)}),
      constant(:final)
    ])
  end

  defp decode_call(decoder, {:stream, text}),
    do: {text, TextDecoder.decode(decoder, text, %{stream: true})}

  defp decode_call(decoder, :final), do: {"", TextDecoder.decode(decoder)}

  describe "the process of a text decoder (audit M-15)" do
    test "a decoder with no stream option starts no process" do
      before = :erlang.system_info(:process_count)

      for _round <- 1..20_000 do
        decoder = TextDecoder.new()
        assert TextDecoder.decode(decoder, "message") == "message"
        assert TextDecoder.decode(decoder, <<0xE2, 0x82>>, %{stream: true}) == ""
        assert TextDecoder.decode(decoder, <<0xAC>>) == "€"
      end

      assert :erlang.system_info(:process_count) - before < 50
    end

    test "a stream keeps one process until the call with no stream option" do
      decoder = TextDecoder.new()
      assert decoder_pid(decoder) == nil

      assert TextDecoder.decode(decoder, <<0xE2, 0x82>>, %{stream: true}) == ""
      pid = decoder_pid(decoder)
      assert is_pid(pid)

      # A copy of the decoder in a different process uses the same state.
      assert Task.await(Task.async(fn -> TextDecoder.decode(decoder, <<0xAC>>) end)) == "€"
      assert_stops(pid)
      assert decoder_pid(decoder) == nil
    end

    test "a call gives Web.TypeError when a process stops the state process during the call" do
      decoder = TextDecoder.new()
      assert TextDecoder.decode(decoder, <<0xE2>>, %{stream: true}) == ""
      pid = decoder_pid(decoder)

      :ok = :sys.suspend(pid)
      test = self()

      spawn(fn ->
        result =
          try do
            {:ok, TextDecoder.decode(decoder, <<0x82, 0xAC>>)}
          rescue
            error in Web.TypeError -> {:raise, error}
          end

        send(test, {:decoded, result})
      end)

      await_message(pid)
      Process.exit(pid, :kill)

      assert_receive {:decoded, {:raise, %Web.TypeError{message: message}}}, 1_000
      assert message =~ "The TextDecoder is not available."
    end

    test "the state process ignores a message that it does not know" do
      decoder = TextDecoder.new()
      assert TextDecoder.decode(decoder, <<0xE2, 0x82>>, %{stream: true}) == ""
      send(decoder_pid(decoder), :unknown_message)
      assert TextDecoder.decode(decoder, <<0xAC>>) == "€"
    end

    test "a decoder gives Web.TypeError after the stop of its owner" do
      test = self()
      owner = spawn(fn -> send(test, {:decoder, TextDecoder.new()}) end)
      assert_receive {:decoder, decoder}
      assert_stops(owner)

      for options <- [%{stream: true}, %{}] do
        assert_raise Web.TypeError, ~r/not available/, fn ->
          TextDecoder.decode(decoder, <<0xE2>>, options)
        end
      end

      assert decoder_pid(decoder) == nil
    end

    property "callers that use one decoder at the same time get the text of their bytes" do
      check all(
              lists <-
                list_of(list_of(decoder_call(), max_length: 8), min_length: 2, max_length: 4),
              max_runs: 100
            ) do
        decoder = TextDecoder.new()

        tasks =
          Enum.map(lists, fn calls ->
            Task.async(fn ->
              receive do
                :go -> :ok
              end

              Enum.map(calls, &decode_call(decoder, &1))
            end)
          end)

        Enum.each(tasks, &send(&1.pid, :go))

        for results <- Task.await_many(tasks), {expected, text} <- results do
          assert text == expected
        end

        assert TextDecoder.decode(decoder) == ""
        assert decoder_pid(decoder) == nil
      end
    end
  end

  # Waits until the process `pid` has a message.
  defp await_message(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, 0} -> await_message(pid)
      {:message_queue_len, _count} -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # M-16: a BYOB read with a large min
  # ---------------------------------------------------------------------------

  alias Web.ReadableByteStreamController
  alias Web.ReadableStreamBYOBRequest

  # Counts the calls of `Web.ArrayBuffer.replace/3`, the write of bytes
  # into a buffer, in all the processes while `fun` runs. Each call copies
  # all the bytes of the buffer.
  defp count_buffer_writes(fun) do
    mfa = {ArrayBuffer, :replace, 3}
    :erlang.trace_pattern(mfa, true, [:global])
    :erlang.trace(:all, true, [:call, {:tracer, self()}])

    try do
      fun.()
    after
      :erlang.trace(:all, false, [:call])
      :erlang.trace_pattern(mfa, false, [:global])
    end

    ref = :erlang.trace_delivered(:all)
    assert_receive {:trace_delivered, :all, ^ref}
    count_traces(0)
  end

  defp count_traces(count) do
    receive do
      {:trace, _pid, :call, {ArrayBuffer, :replace, _args}} -> count_traces(count + 1)
    after
      0 -> count
    end
  end

  # A byte stream whose pull calls `fill` with the controller.
  defp pulled_byte_stream(fill) do
    ReadableStream.new(%{type: "bytes", pull: fill}, high_water_mark: 0)
  end

  defp read_all(stream, size) do
    reader = ReadableStream.get_reader(stream, mode: "byob")
    view = Uint8Array.new(ArrayBuffer.new(:binary.copy(<<0x2A>>, size)))

    %{value: value, done: false} =
      Web.await(ReadableStreamBYOBReader.read(reader, view, min: size))

    Uint8Array.to_binary(value)
  end

  # One fill of a pull: the four ways of a source to give bytes.
  defp fill_with(controller, :enqueue, piece),
    do: ReadableByteStreamController.enqueue(controller, piece)

  defp fill_with(controller, :respond_bytes, piece),
    do:
      ReadableStreamBYOBRequest.respond(
        ReadableByteStreamController.byob_request(controller),
        piece
      )

  defp fill_with(controller, :new_view, piece) do
    request = ReadableByteStreamController.byob_request(controller)
    view = ReadableStreamBYOBRequest.view(request)
    {_result, view} = Uint8Array.set_from_hex(view, Base.encode16(piece))
    new_view = Uint8Array.new(view.buffer, view.byte_offset, byte_size(piece))
    ReadableStreamBYOBRequest.respond_with_new_view(request, new_view)
  end

  # The source writes no byte: the stream takes the bytes that the view of
  # the reader had (0x2A).
  defp fill_with(controller, :respond_count, piece) do
    request = ReadableByteStreamController.byob_request(controller)
    ReadableStreamBYOBRequest.respond(request, byte_size(piece))
  end

  defp expected_bytes(:respond_count, piece), do: :binary.copy(<<0x2A>>, byte_size(piece))
  defp expected_bytes(_kind, piece), do: piece

  describe "a BYOB read with a large min (audit M-16)" do
    test "a read of 1 MB in chunks of 1,000 bytes from enqueue writes the buffer one time" do
      piece = :binary.copy("x", 1_000)
      stream = pulled_byte_stream(&ReadableByteStreamController.enqueue(&1, piece))

      assert count_buffer_writes(fn ->
               assert read_all(stream, 1_000_000) == :binary.copy("x", 1_000_000)
             end) == 1
    end

    test "a read of 1 MB in responses of 1,000 bytes writes the buffer one time" do
      piece = :binary.copy("y", 1_000)
      stream = pulled_byte_stream(&fill_with(&1, :respond_bytes, piece))

      assert count_buffer_writes(fn ->
               assert read_all(stream, 1_000_000) == :binary.copy("y", 1_000_000)
             end) == 1
    end

    test "the view of the request has the bytes of the fills before it" do
      test = self()

      stream =
        pulled_byte_stream(fn controller ->
          request = ReadableByteStreamController.byob_request(controller)
          view = ReadableStreamBYOBRequest.view(request)
          send(test, {:view, view.byte_offset, Uint8Array.to_binary(Uint8Array.new(view.buffer))})
          ReadableByteStreamController.enqueue(controller, "ab")
        end)

      assert read_all(stream, 4) == "abab"
      assert_received {:view, 0, <<0x2A, 0x2A, 0x2A, 0x2A>>}
      assert_received {:view, 2, <<"ab", 0x2A, 0x2A>>}
    end

    test "a source that writes over the filled bytes changes them, as in the Standard" do
      stream =
        pulled_byte_stream(fn controller ->
          request = ReadableByteStreamController.byob_request(controller)
          view = ReadableStreamBYOBRequest.view(request)

          if view.byte_offset == 0 do
            ReadableByteStreamController.enqueue(controller, "ab")
          else
            # The source writes "Z" over the first filled byte, and "cd" in
            # the view of the request.
            {_result, whole} = Uint8Array.set_from_hex(Uint8Array.new(view.buffer), "5A")
            new_view = Uint8Array.new(whole.buffer, view.byte_offset, 2)
            {_result, new_view} = Uint8Array.set_from_hex(new_view, Base.encode16("cd"))
            ReadableStreamBYOBRequest.respond_with_new_view(request, new_view)
          end
        end)

      assert read_all(stream, 4) == "Zbcd"
    end

    property "a read with min gets the bytes of each fill, in order" do
      check all(
              fills <-
                list_of(
                  tuple(
                    {member_of([:enqueue, :respond_bytes, :new_view, :respond_count]),
                     binary(min_length: 1, max_length: 6)}
                  ),
                  min_length: 1,
                  max_length: 12
                ),
              max_runs: 100
            ) do
        size = fills |> Enum.map(fn {_kind, piece} -> byte_size(piece) end) |> Enum.sum()
        queue = :counters.new(1, [])
        fills_tuple = List.to_tuple(fills)

        stream =
          pulled_byte_stream(fn controller ->
            index = :counters.get(queue, 1)
            :counters.add(queue, 1, 1)
            {kind, piece} = elem(fills_tuple, index)
            fill_with(controller, kind, piece)
          end)

        expected = Enum.map_join(fills, fn {kind, piece} -> expected_bytes(kind, piece) end)
        assert read_all(stream, size) == expected
      end
    end
  end

  # ---------------------------------------------------------------------------
  # L-34: the pending reads
  # ---------------------------------------------------------------------------

  # The work (reductions) of the stream process for `count` pending BYOB
  # reads that each get one byte. A step that copies the list of the pending
  # reads makes the work grow with the square of `count`.
  defp byob_work(count) do
    test = self()

    stream =
      ReadableStream.new(
        %{type: "bytes", start: fn controller -> send(test, {:controller, controller}) end},
        high_water_mark: 0
      )

    assert_receive {:controller, controller}
    reader = ReadableStream.get_reader(stream, mode: "byob")
    {:reductions, before} = Process.info(stream.controller_pid, :reductions)

    reads =
      for _read <- 1..count,
          do: ReadableStreamBYOBReader.read(reader, Uint8Array.new(ArrayBuffer.new(1)))

    for _chunk <- 1..count, do: ReadableByteStreamController.enqueue(controller, "x")
    assert Enum.all?(reads, &(Web.await(&1).done == false))
    {:reductions, done} = Process.info(stream.controller_pid, :reductions)
    done - before
  end

  # The work of the process of an async iterator helper for `count` calls
  # of `next()` that wait at the same time. The source does not end, thus
  # the helper stays after the calls.
  defp helper_work(kind, count) do
    source = AsyncIterator.from(Stream.iterate(0, &(&1 + 1)))

    helper =
      case kind do
        :map ->
          AsyncIterator.map(source, &(&1 * 2))

        :filter ->
          AsyncIterator.filter(source, &(rem(&1, 2) == 0))

        :buffered ->
          AsyncIterator.buffered(source, count)

        :limit ->
          AsyncIterator.limit(source, count)

        # One inner iterator gives all the values.
        :flat_map ->
          AsyncIterator.flat_map(AsyncIterator.from([0]), &Stream.iterate(&1, fn x -> x + 1 end))
      end

    {:reductions, before} = Process.info(helper.pid, :reductions)
    calls = for _call <- 1..count, do: AsyncIterator.next(helper)
    assert Enum.all?(calls, &(Web.await(&1).done == false))
    {:reductions, done} = Process.info(helper.pid, :reductions)
    done - before
  end

  describe "the pending reads (audit L-34)" do
    test "each pending BYOB read costs the same work" do
      small = byob_work(1_000)
      large = byob_work(4_000)
      assert large < 6 * small, "1,000 reads: #{small}, 4,000 reads: #{large}"
    end

    # Before, `map` with 16,000 calls that waited took 45 s, and
    # `buffered(16_000)` took 55 s: each call and each result walked the
    # lists of the calls and of the jobs.
    test "each call of next/1 of an async iterator helper costs the same work" do
      for kind <- [:map, :filter, :buffered, :limit, :flat_map] do
        small = helper_work(kind, 1_000)
        large = helper_work(kind, 4_000)
        assert large < 6 * small, "#{kind}: 1,000 calls: #{small}, 4,000 calls: #{large}"
      end
    end
  end

  # ---------------------------------------------------------------------------
  # L-35: a queue total beyond the range of a double
  # ---------------------------------------------------------------------------

  # A readable stream with two chunks of `size` in its queue, and its
  # controller.
  defp sized_readable(sizes, hwm) do
    test = self()

    stream =
      ReadableStream.new(
        %{
          start: fn controller ->
            results =
              for {_size, index} <- Enum.with_index(sizes) do
                try do
                  ReadableStreamDefaultController.enqueue(controller, index)
                rescue
                  error in [Web.RangeError, Web.TypeError] -> error
                end
              end

            send(test, {:started, controller, results})
          end
        },
        size: fn index -> Enum.at(sizes, index) end,
        high_water_mark: hwm
      )

    assert_receive {:started, controller, results}
    {stream, controller, results}
  end

  # The double of a number, or :infinity: the reference for the sizes.
  defp reference_double(number) do
    :erlang.float(number)
  rescue
    ArgumentError -> :infinity
  end

  defp reference_sum(:infinity, _size), do: :infinity
  defp reference_sum(_total, :infinity), do: :infinity

  defp reference_sum(total, size) do
    total + size
  rescue
    ArithmeticError -> :infinity
  end

  defp reference_desired(:infinity, :infinity), do: :nan
  defp reference_desired(:infinity, _total), do: :infinity
  defp reference_desired(_hwm, :infinity), do: :neg_infinity
  defp reference_desired(hwm, total), do: hwm - total

  describe "a queue total above the range of a double (audit L-35)" do
    test "two sizes of 1.0e308 give a total of Infinity, and the stream stays readable" do
      {stream, controller, results} = sized_readable([1.0e308, 1.0e308], 1)
      assert results == [:ok, :ok]
      assert ReadableStreamDefaultController.desired_size(controller) == :neg_infinity

      reader = ReadableStream.get_reader(stream)
      assert Web.await(ReadableStreamDefaultReader.read(reader)) == %{value: 0, done: false}
      assert Web.await(ReadableStreamDefaultReader.read(reader)) == %{value: 1, done: false}
      # Infinity minus a size is Infinity, as in DequeueValue.
      assert ReadableStreamDefaultController.desired_size(controller) == :neg_infinity
    end

    test "an integer size above the range of a double is Infinity: RangeError" do
      {stream, _controller, [result]} = sized_readable([Integer.pow(10, 400)], 1)
      assert %Web.RangeError{} = result
      reader = ReadableStream.get_reader(stream)

      assert {:rejected, %Web.RangeError{}} =
               Web.Promise.wait(ReadableStreamDefaultReader.read(reader))
    end

    test "a high water mark above the range of a double is Infinity" do
      {_stream, controller, _results} = sized_readable([1], Integer.pow(10, 400))
      assert ReadableStreamDefaultController.desired_size(controller) == :infinity

      {_stream, controller, _results} = sized_readable([1.0e308, 1.0e308], :infinity)
      assert ReadableStreamDefaultController.desired_size(controller) == :nan
    end

    test "a writable stream with two sizes of 1.0e308 stays writable" do
      stream =
        WritableStream.new(%{write: fn _chunk, _controller -> :ok end},
          size: fn _ -> 1.0e308 end,
          high_water_mark: 1
        )

      writer = WritableStream.get_writer(stream)
      writes = for chunk <- [:a, :b], do: WritableStreamDefaultWriter.write(writer, chunk)
      assert Enum.map(writes, &Web.await/1) == [:ok, :ok]
    end

    test "a byte stream with the high water mark :infinity pulls" do
      test = self()

      stream =
        ReadableStream.new(
          %{type: "bytes", pull: fn controller -> send(test, {:pull, controller}) end},
          high_water_mark: :infinity
        )

      assert_receive {:pull, _controller}
      assert Process.alive?(stream.controller_pid)
    end

    property "the desired size is the high water mark less the sum of the sizes as doubles" do
      size =
        one_of([
          integer(0..1_000),
          float(min: 0.0, max: 1.0e308),
          member_of([1.0e308, 1.7e308, Integer.pow(2, 53) + 1, Integer.pow(10, 400)])
        ])

      check all(
              sizes <- list_of(size, min_length: 1, max_length: 6),
              hwm <- one_of([integer(0..10), constant(:infinity), constant(Integer.pow(10, 400))]),
              max_runs: 200
            ) do
        {_stream, controller, results} = sized_readable(sizes, hwm)
        doubles = Enum.map(sizes, &reference_double/1)

        # The chunks before the first size of Infinity go to the queue. That
        # size errors the stream: its desired size is nil.
        {accepted, rest} = Enum.split_while(doubles, &(&1 != :infinity))
        assert Enum.take(results, length(accepted)) == List.duplicate(:ok, length(accepted))

        expected =
          if rest == [] do
            total = Enum.reduce(accepted, 0, &reference_sum(&2, &1))
            reference_desired(reference_double(hwm) |> infinity_hwm(hwm), total)
          end

        actual = ReadableStreamDefaultController.desired_size(controller)

        if is_number(expected),
          do: assert_in_delta(actual, expected, abs(expected) * 1.0e-12 + 1.0e-9),
          else: assert(actual == expected)
      end
    end
  end

  defp infinity_hwm(_double, :infinity), do: :infinity
  defp infinity_hwm(double, _hwm), do: double

  # ---------------------------------------------------------------------------
  # L-36: the options of a pipe as a map
  # ---------------------------------------------------------------------------

  # Runs `fun` in a task. A call that does not return in 2,000 ms fails the
  # test: before the fix, a pipe with a map of options did not return.
  defp returns(fun) do
    task = Task.async(fun)
    assert {:ok, result} = Task.yield(task, 2_000) || Task.shutdown(task, :brutal_kill)
    result
  end

  # A destination that records its close.
  defp recording_writable do
    test = self()

    WritableStream.new(%{
      write: fn chunk, _controller -> send(test, {:written, chunk}) end,
      close: fn _controller -> send(test, :closed) end
    })
  end

  describe "the options of a pipe (audit L-36)" do
    test "pipe_to/3 takes a map of options" do
      destination = recording_writable()

      result =
        returns(fn ->
          Web.await(ReadableStream.pipe_to(stream_of(["a"]), destination, %{prevent_close: true}))
        end)

      assert result == :ok
      assert_received {:written, "a"}
      refute_received :closed
    end

    test "pipe_through/3 takes a map of options" do
      transform = Web.TransformStream.new()

      readable =
        returns(fn ->
          ReadableStream.pipe_through(stream_of(["a"]), transform, %{prevent_close: false})
        end)

      reader = ReadableStream.get_reader(readable)
      assert Web.await(ReadableStreamDefaultReader.read(reader)) == %{value: "a", done: false}
    end

    test "nil options are the default options" do
      destination = recording_writable()

      assert returns(fn ->
               Web.await(ReadableStream.pipe_to(stream_of(["a"]), destination, nil))
             end) ==
               :ok

      assert_received {:written, "a"}
      assert_receive :closed, 1_000
    end

    test "options that are not a dictionary give Web.TypeError, and lock no stream" do
      for options <- ["prevent_close", [1, 2], 42] do
        source = stream_of(["a"])
        destination = recording_writable()

        assert {:rejected, %Web.TypeError{}} =
                 returns(fn ->
                   Web.Promise.wait(ReadableStream.pipe_to(source, destination, options))
                 end)

        assert_raise Web.TypeError, fn ->
          ReadableStream.pipe_through(source, Web.TransformStream.new(), options)
        end

        refute ReadableStream.locked?(source)
        refute WritableStream.locked?(destination)
      end
    end

    property "a map and a keyword list of options give the same pipe" do
      check all(
              prevent_close <- boolean(),
              extra <- member_of([[], [unknown: true]]),
              chunks <- list_of(binary(max_length: 3), max_length: 4),
              max_runs: 50
            ) do
        options = [prevent_close: prevent_close] ++ extra

        for form <- [options, Map.new(options)] do
          destination = recording_writable()

          result =
            returns(fn ->
              Web.await(ReadableStream.pipe_to(stream_of(chunks), destination, form))
            end)

          assert result == :ok
          for chunk <- chunks, do: assert_received({:written, ^chunk})

          if prevent_close,
            do: refute_received(:closed),
            else: assert_receive(:closed, 1_000)
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # L-30: settled promises that no process awaits
  # ---------------------------------------------------------------------------

  describe "the setting :unawaited_promise_timeout (audit L-30)" do
    setup do
      ReportForwarder.attach(self())
      on_exit(fn -> ReportForwarder.detach(self()) end)
    end

    test "the promises of fire-and-forget code in a long process stop after the time" do
      put_setting(:unawaited_promise_timeout, 20)

      # The audit: 20,000 calls of `then/3` that no process awaits stayed
      # until their owner stopped.
      pids =
        for value <- 1..1_000 do
          %Promise{pid: pid} = Promise.then(Promise.resolve(value), &(&1 + 1))
          pid
        end

      for pid <- pids, do: assert_stops(pid)
    end

    test "a rejection that no code handled has its report at the stop" do
      put_setting(:unawaited_promise_timeout, 20)
      reason = make_ref()

      capture_log(fn ->
        %Promise{pid: pid} = Promise.new(fn _resolve, reject -> reject.(reason) end)
        assert_stops(pid)
        assert_receive {:report, %PromiseRejectionEvent{reason: ^reason}, _metadata}, 1_000
      end)
    end

    test "an await after the time exits with Web.TypeError" do
      put_setting(:unawaited_promise_timeout, 20)
      promise = Promise.new(fn resolve, _reject -> resolve.(:value) end)
      assert_stops(promise.pid)
      assert {:rejected, %Web.TypeError{}} = Promise.wait(promise)
    end

    test "a promise that a process got keeps its linger time" do
      put_setting(:unawaited_promise_timeout, 300)
      put_linger(:infinity)
      {promise, resolve, _reject} = Promise.with_resolvers()
      pid = promise.pid
      :erlang.trace(pid, true, [:receive])

      try do
        resolve.(:value)
        assert Web.await(promise) == :value

        # The timer of the setting started at the settlement. Its message
        # comes, and has no effect after the delivery.
        assert_receive {:trace, ^pid, :receive, {:unawaited, _token}}, 2_000
        assert Promise.peek(promise) == {:fulfilled, :value}
      after
        :erlang.trace(pid, false, [:receive])
      end
    end

    test "a value that is not a positive integer or :infinity raises ArgumentError" do
      for value <- [0, -1, 2.5, :never] do
        put_setting(:unawaited_promise_timeout, value)

        assert_raise ArgumentError, ~r/:unawaited_promise_timeout/, fn ->
          Promise.new(fn resolve, _reject -> resolve.(:value) end)
        end
      end
    end

    property "each settled promise that no process awaits stops, with a report only for a rejection that no code handled" do
      check all(
              time <- integer(1..20),
              kinds <- list_of(member_of([:fulfilled, :rejected, :caught]), max_length: 6),
              max_runs: 25
            ) do
        put_setting(:unawaited_promise_timeout, time)
        put_linger(time)
        run = make_ref()

        capture_log(fn ->
          pids = Enum.flat_map(kinds, &unawaited_promises(&1, run))
          for pid <- pids, do: assert_stops(pid)

          for kind <- kinds, kind == :rejected do
            assert_receive {:report, %PromiseRejectionEvent{reason: {^run, :rejected}}, _}, 1_000
          end

          refute_received {:report, %PromiseRejectionEvent{reason: {^run, _}}, _}
        end)
      end
    end
  end

  # The processes of the promises of one kind, that no process awaits.
  defp unawaited_promises(:fulfilled, run) do
    [Promise.new(fn resolve, _reject -> resolve.({run, :fulfilled}) end).pid]
  end

  defp unawaited_promises(:rejected, run) do
    [Promise.new(fn _resolve, reject -> reject.({run, :rejected}) end).pid]
  end

  # The chained promise of `catch/2` handles the rejection.
  defp unawaited_promises(:caught, run) do
    rejected = Promise.new(fn _resolve, reject -> reject.({run, :caught}) end)
    [rejected.pid, Promise.catch(rejected, & &1).pid]
  end
end
