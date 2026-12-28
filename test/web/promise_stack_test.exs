defmodule Web.PromiseStackTest do
  # An exception in an executor, or in a callback, rejects the promise with
  # the exception. The promise keeps the stacktrace of the exception: an
  # await exits with the same reason, with the stacktrace of the exception
  # and then the stacktrace of the await. The reason is the same as with no
  # stacktrace: `catch_exit/1` gives the exception.
  use ExUnit.Case, async: true

  import Web, only: [await: 1]

  alias Web.Promise

  defp fail!(message), do: raise(ArgumentError, message)

  # The reason and the stacktrace of the exit of an await.
  defp await_exit(promise) do
    await(promise)
    flunk("the promise did not reject")
  catch
    :exit, reason -> {reason, __STACKTRACE__}
  end

  defp failing(message), do: Promise.new(fn _resolve, _reject -> fail!(message) end)

  # The frame of `fail!/1` is the first frame, and the frames of the await
  # come after the frames of the executor.
  defp assert_place(stacktrace) do
    assert [{__MODULE__, :fail!, 1, location} | _rest] = stacktrace
    assert location[:file] == ~c"test/web/promise_stack_test.exs"
    assert Enum.any?(stacktrace, &match?({__MODULE__, :await_exit, 1, _location}, &1))
  end

  describe "an await of a rejection from an exception" do
    test "exits with the exception, and the place of the exception" do
      {reason, stacktrace} = await_exit(failing("executor"))
      assert reason == %ArgumentError{message: "executor"}
      assert_place(stacktrace)
    end

    test "gives the same reason to catch_exit/1" do
      assert catch_exit(await(failing("same"))) == %ArgumentError{message: "same"}
    end

    test "of a promise from try/2 has the place" do
      promise = Promise.try(fn -> fail!("try") end)
      assert promise.pid == nil
      {%ArgumentError{message: "try"}, stacktrace} = await_exit(promise)
      assert_place(stacktrace)
    end

    test "of a rejection with no exception has no other place" do
      promise = Promise.new(fn _resolve, reject -> reject.(:no) end)
      {:no, stacktrace} = await_exit(promise)
      refute Enum.any?(stacktrace, &match?({__MODULE__, :fail!, 1, _location}, &1))
    end
  end

  describe "the place of an exception" do
    test "passes through then/3, catch/2, and finally/2 with no callback for it" do
      promise =
        failing("chain")
        |> Promise.then(&{:never, &1})
        |> Promise.catch(nil)
        |> Promise.finally(fn -> :ok end)
        |> Promise.finally(nil)

      {%ArgumentError{message: "chain"}, stacktrace} = await_exit(promise)
      assert_place(stacktrace)
    end

    test "is the place in a callback that raises" do
      fulfilled = Promise.resolve(1) |> Promise.then(fn _value -> fail!("on_fulfilled") end)
      {%ArgumentError{message: "on_fulfilled"}, stacktrace} = await_exit(fulfilled)
      assert_place(stacktrace)

      rejected = Promise.reject(:no) |> Promise.catch(fn _reason -> fail!("on_rejected") end)
      {%ArgumentError{message: "on_rejected"}, stacktrace} = await_exit(rejected)
      assert_place(stacktrace)

      finally = Promise.resolve(1) |> Promise.finally(fn -> fail!("on_finally") end)
      {%ArgumentError{message: "on_finally"}, stacktrace} = await_exit(finally)
      assert_place(stacktrace)

      finally = Promise.resolve(1) |> Promise.finally(fn -> failing("promise of on_finally") end)
      {%ArgumentError{message: "promise of on_finally"}, stacktrace} = await_exit(finally)
      assert_place(stacktrace)
    end

    test "stays when a callback handles the rejection" do
      assert await(failing("handled") |> Promise.catch(&{:handled, &1})) ==
               {:handled, %ArgumentError{message: "handled"}}
    end

    test "passes to a promise that resolves with the promise" do
      inner = failing("inner")
      outer = Promise.new(fn resolve, _reject -> resolve.(inner) end)
      {%ArgumentError{message: "inner"}, stacktrace} = await_exit(outer)
      assert_place(stacktrace)

      settled = Promise.try(fn -> fail!("settled inner") end)
      outer = Promise.new(fn resolve, _reject -> resolve.(settled) end)
      {%ArgumentError{message: "settled inner"}, stacktrace} = await_exit(outer)
      assert_place(stacktrace)
    end

    test "passes to the first rejection of all/1 and the outcome of race/1" do
      {pending, _resolve, _reject} = Promise.with_resolvers()

      {%ArgumentError{message: "all"}, stacktrace} =
        await_exit(Promise.all([pending, failing("all")]))

      assert_place(stacktrace)

      {%ArgumentError{message: "race"}, stacktrace} =
        await_exit(Promise.race([pending, failing("race")]))

      assert_place(stacktrace)

      # A combinator that knows its outcome at once.
      settled = Promise.try(fn -> fail!("at once") end)
      {%ArgumentError{message: "at once"}, stacktrace} = await_exit(Promise.all([settled]))
      assert_place(stacktrace)
    end

    test "is not the place of an AggregateError of any/1" do
      {%Web.AggregateError{errors: [%ArgumentError{}]}, stacktrace} =
        await_exit(Promise.any([failing("any")]))

      refute Enum.any?(stacktrace, &match?({__MODULE__, :fail!, 1, _location}, &1))
    end

    test "passes to a combinator of a promise that settles later" do
      {gate, open, _reject} = Promise.with_resolvers()
      later = Promise.then(gate, fn _value -> fail!("later") end)
      combined = Promise.all([later, Promise.resolve(1)])
      open.(:go)
      {%ArgumentError{message: "later"}, stacktrace} = await_exit(combined)
      assert_place(stacktrace)

      # The promise settles at once with a value: a fulfilled outcome has no
      # stack.
      assert await(Promise.race([Promise.then(Promise.resolve(1), &(&1 + 1))])) == 2
    end
  end

  describe "a promise of a fetch" do
    # The promise of the process of a fetch answers a subscription for the
    # stack with no stack.
    setup do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      :ok = :gen_tcp.close(listener)
      %{url: "http://127.0.0.1:#{port}/"}
    end

    test "rejects with no place of an exception", %{url: url} do
      {%Web.TypeError{}, stacktrace} = await_exit(Web.fetch(url))
      refute Enum.any?(stacktrace, &match?({__MODULE__, :fail!, 1, _location}, &1))
    end

    test "passes its rejection to a promise that resolves with it", %{url: url} do
      outer = Promise.new(fn resolve, _reject -> resolve.(Web.fetch(url)) end)
      assert %Web.TypeError{cause: :econnrefused} = catch_exit(await(outer))
    end

    test "passes its rejection to all/1 and race/1", %{url: url} do
      assert %Web.TypeError{cause: :econnrefused} =
               catch_exit(await(Promise.all([Web.fetch(url)])))

      assert %Web.TypeError{cause: :econnrefused} =
               catch_exit(await(Promise.race([Web.fetch(url)])))
    end
  end
end
