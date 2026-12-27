defmodule Web.RejectionReasonTest do
  # The reason of a rejection for code of the user that fails. A `raise`, and
  # an error of Erlang, give the exception that `rescue` gives. A `throw`, an
  # `exit`, and the reason of an `AbortSignal` give their value.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.AbortSignal
  alias Web.AsyncIterator
  alias Web.CountingGovernor
  alias Web.Governor
  alias Web.LockManager
  alias Web.Promise
  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultReader
  alias Web.Response
  alias Web.SuppressedError
  alias Web.TestSupport.Disposable
  alias Web.TransformStream
  alias Web.WritableStream
  alias Web.WritableStreamDefaultWriter

  # The compiler does not know the value: a call that always fails has no
  # warning.
  defp dynamic(value), do: Process.get(make_ref(), value)

  defp only_one(1), do: :ok

  # The failures of the code of the user. Each one gets a term.
  defp failures do
    [
      raise: fn term -> raise "failure #{inspect(term)}" end,
      badkey: fn term -> Map.fetch!(dynamic(%{}), {:key, term}) end,
      badmap: fn term -> Map.put(dynamic({:no_map, term}), :key, 1) end,
      badmatch: fn term -> {:match, _value} = dynamic({:other, term}) end,
      badarith: fn _term -> 1 / dynamic(0) end,
      badarg: fn _term -> hd(dynamic([])) end,
      function_clause: fn _term -> only_one(dynamic(2)) end,
      case_clause: fn term -> case(dynamic({:other, term}), do: (:none -> :ok)) end,
      undef: fn term -> dynamic(:web_no_module).no_function(term) end,
      erlang: fn term -> :erlang.error({:custom, term}) end,
      throw: fn term -> throw(term) end,
      throw_like_error: fn term -> throw({:badkey, term}) end,
      exit: fn term -> exit(term) end,
      exit_like_error: fn _term -> exit(:badarith) end,
      abort: fn term -> AbortSignal.throw_if_aborted(AbortSignal.abort({:reason, term})) end,
      abort_like_error: fn _term ->
        AbortSignal.throw_if_aborted(AbortSignal.abort(dynamic(:badarg)))
      end,
      abort_error: fn _term -> AbortSignal.throw_if_aborted(AbortSignal.abort()) end
    ]
  end

  # The value that a `rescue`, or else a `catch`, gets.
  defp caught(fun) do
    {:returned, fun.()}
  rescue
    error -> error
  catch
    _kind, value -> value
  end

  defp reason(promise) do
    {:rejected, reason} = Promise.wait(promise)
    reason
  end

  defp read(stream), do: ReadableStreamDefaultReader.read(ReadableStream.get_reader(stream))

  defp written(sink) do
    writer = WritableStream.get_writer(WritableStream.new(sink))
    {writer, WritableStreamDefaultWriter.write(writer, "chunk")}
  end

  # The places of the library that call code of the user. Each one calls
  # `fun`, and gives the reason of the rejection.
  defp places do
    [
      executor: fn fun -> reason(Promise.new(fn _resolve, _reject -> fun.() end)) end,
      then: fn fun -> reason(Promise.then(Promise.resolve(1), fn _value -> fun.() end)) end,
      catch: fn fun -> reason(Promise.catch(Promise.reject(1), fn _reason -> fun.() end)) end,
      finally: fn fun -> reason(Promise.finally(Promise.resolve(1), fun)) end,
      try: fn fun -> reason(Promise.try(fun)) end,
      governor: fn fun -> reason(Governor.with(CountingGovernor.new(1), fun)) end,
      lock: fn fun ->
        name = "rejection-reason-#{inspect(make_ref())}"
        reason(LockManager.request(name, fn _lock -> fun.() end))
      end,
      pull: fn fun -> reason(read(ReadableStream.new(%{pull: fn _controller -> fun.() end}))) end,
      cancel: fn fun ->
        reason(ReadableStream.cancel(ReadableStream.new(%{cancel: fn _reason -> fun.() end})))
      end,
      from: fn fun ->
        reason(read(ReadableStream.from(Stream.map([1], fn _value -> fun.() end))))
      end,
      write: fn fun ->
        {_writer, promise} = written(%{write: fn _chunk, _controller -> fun.() end})
        reason(promise)
      end,
      close: fn fun ->
        {writer, promise} = written(%{close: fn _controller -> fun.() end})
        assert {:fulfilled, _value} = Promise.wait(promise)
        reason(WritableStreamDefaultWriter.close(writer))
      end,
      abort: fn fun ->
        reason(WritableStream.abort(WritableStream.new(%{abort: fn _reason -> fun.() end})))
      end,
      transform: fn fun ->
        transform = TransformStream.new(%{transform: fn _chunk, _controller -> fun.() end})
        writer = WritableStream.get_writer(transform.writable)
        promise = WritableStreamDefaultWriter.write(writer, "chunk")
        reason = reason(read(transform.readable))
        assert reason(promise) == reason
        reason
      end,
      flush: fn fun ->
        transform = TransformStream.new(%{flush: fn _controller -> fun.() end})
        promise = WritableStream.close(transform.writable)
        reason = reason(read(transform.readable))
        assert reason(promise) == reason
        reason
      end,
      body: fn fun ->
        body = ReadableStream.new(%{pull: fn _controller -> fun.() end})
        reason(Response.text(Response.new(body)))
      end,
      async_iterator: fn fun ->
        iterator = AsyncIterator.map(AsyncIterator.from([1]), fn _value -> fun.() end)
        reason(AsyncIterator.next(iterator))
      end
    ]
  end

  for name <- ~w(executor then catch finally try governor lock pull cancel from write close
                 abort transform flush body async_iterator)a do
    test "#{name}: each failure gives the value that rescue or catch gives" do
      place = Keyword.fetch!(places(), unquote(name))

      for {failure, fail} <- failures() do
        term = {:term, make_ref()}
        fun = fn -> fail.(term) end
        assert {failure, place.(fun)} == {failure, caught(fun)}
      end
    end
  end

  test "each place has a test" do
    names = for {name, _place} <- places(), do: name

    for name <- names do
      test_name = :"test #{name}: each failure gives the value that rescue or catch gives"
      assert function_exported?(__MODULE__, test_name, 1)
    end
  end

  test "an error of Erlang is an exception, with its stacktrace" do
    promise = Promise.new(fn _resolve, _reject -> Map.fetch!(dynamic(%{a: 1}), :user) end)

    {reason, stacktrace} =
      try do
        Web.await(promise)
      catch
        :exit, reason -> {reason, __STACKTRACE__}
      end

    assert reason == %KeyError{key: :user, term: %{a: 1}}
    assert Enum.any?(stacktrace, &match?({__MODULE__, _function, _arity, _location}, &1))
  end

  test "a value of the abort of a signal is not an error" do
    for value <- [:badarg, {:badkey, :user}, "text", 7, nil] do
      signal = AbortSignal.abort(value)
      expected = AbortSignal.reason(signal)
      assert reason(Promise.try(fn -> AbortSignal.throw_if_aborted(signal) end)) == expected
    end
  end

  property "a promise rejects with the value that rescue or catch gives" do
    check all(
            name <- member_of(Keyword.keys(failures())),
            term <- term()
          ) do
      fun = fn -> failures()[name].(term) end
      expected = caught(fun)
      assert reason(Promise.try(fun)) == expected
      assert reason(Promise.new(fn _resolve, _reject -> fun.() end)) == expected
    end
  end

  property "the two errors of using are the values that rescue or catch gives" do
    check all(
            block <- member_of(Keyword.keys(failures())),
            disposal <- member_of(Keyword.keys(failures())),
            term <- term()
          ) do
      block = fn -> failures()[block].({:block, term}) end
      disposal = fn -> failures()[disposal].({:disposal, term}) end
      resource = Disposable.new(:resource, disposal)

      error =
        assert_raise SuppressedError, fn -> Web.Symbol.run_using(resource, block) end

      assert error.suppressed == caught(block)
      assert error.error == caught(disposal)
    end
  end
end
