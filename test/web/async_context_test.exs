defmodule Web.AsyncContextTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web, only: [await: 1]

  alias Web.{AbortController, Promise, ReadableStream, Response, TransformStream, WritableStream}
  alias Web.AsyncContext
  alias Web.AsyncContext.{Snapshot, Variable}
  alias Web.ReadableStreamDefaultController
  alias Web.ReadableStreamDefaultReader
  alias Web.WritableStreamDefaultWriter

  doctest Web.AsyncContext
  doctest Web.AsyncContext.Variable
  doctest Web.AsyncContext.Snapshot

  # ===========================================================================
  # Variable — basic API
  # ===========================================================================

  describe "Variable.new/1" do
    test "creates a named variable" do
      var = Variable.new(name: "test_var")
      assert var.name == "test_var"
      assert var.key != Variable.new(name: "test").key
    end

    test "supports a default value" do
      var = Variable.new(name: "with_default", default_value: :fallback)
      assert var.default_value == :fallback
    end

    test "default is nil when not specified" do
      var = Variable.new(name: "no_default")
      assert var.default_value == nil
    end

    test "with no options, the name is the empty string and the default value is nil" do
      var = Variable.new()
      assert {var.name, var.default_value, Variable.get(var)} == {"", nil, nil}
    end

    test "the name becomes a string" do
      assert Variable.new(name: :trace).name == "trace"
      assert Variable.new(name: 7).name == "7"
    end
  end

  describe "Variable.get/1" do
    test "returns default when unset" do
      var = Variable.new(name: "unset_var", default_value: 42)
      assert Variable.get(var) == 42
    end

    test "returns nil when unset with no default" do
      var = Variable.new(name: "nil_var")
      assert Variable.get(var) == nil
    end
  end

  describe "Variable.run/4" do
    test "gives the arguments to the function, as run(value, fn, ...args)" do
      var = Variable.new(name: "with_args")
      assert Variable.run(var, 10, fn a, b -> Variable.get(var) + a + b end, [1, 2]) == 13
      assert Variable.get(var) == nil
    end

    test "sets value within scope" do
      var = Variable.new(name: "scoped")
      result = Variable.run(var, :hello, fn -> Variable.get(var) end)
      assert result == :hello
    end

    test "restores previous value after scope" do
      var = Variable.new(name: "restore_test")

      Variable.run(var, :outer, fn ->
        assert Variable.get(var) == :outer

        Variable.run(var, :inner, fn ->
          assert Variable.get(var) == :inner
        end)

        assert Variable.get(var) == :outer
      end)
    end

    test "restores original (unset) state after scope" do
      var = Variable.new(name: "unset_restore", default_value: :default_val)

      Variable.run(var, :temp, fn ->
        assert Variable.get(var) == :temp
      end)

      assert Variable.get(var) == :default_val
    end

    test "restores value even on exception" do
      var = Variable.new(name: "exception_test")

      Variable.run(var, :safe, fn ->
        assert_raise RuntimeError, fn ->
          Variable.run(var, :unsafe, fn ->
            raise "boom"
          end)
        end

        assert Variable.get(var) == :safe
      end)
    end
  end

  describe "a variable of an application" do
    # A variable that the process of the compiler made.
    defmodule Context do
      @user Variable.new(name: "user", default_value: "a guest")

      def run(user, fun), do: Variable.run(@user, user, fun)
      def user, do: Variable.get(@user)
    end

    test "an attribute of a module can have it, and each process can use it" do
      assert Context.user() == "a guest"

      assert Context.run("Ann", fn ->
               Web.await(Web.Promise.new(fn resolve, _reject -> resolve.(Context.user()) end))
             end) == "Ann"

      snapshot = Context.run("Sam", &Snapshot.new/0)
      assert Snapshot.run(snapshot, &Context.user/0) == "Sam"
      assert Task.await(Task.async(fn -> Snapshot.run(snapshot, &Context.user/0) end)) == "Sam"
      assert Context.user() == "a guest"
    end

    test "two variables with the same name are different" do
      one = Variable.new(name: "same")
      two = Variable.new(name: "same")
      assert Variable.run(one, 1, fn -> {Variable.get(one), Variable.get(two)} end) == {1, nil}
    end

    test "a process has no data of a variable after the function" do
      before = Process.get()
      variable = Variable.new(name: "short", default_value: 0)
      assert Process.get() == before
      snapshot = Variable.run(variable, 1, &Snapshot.new/0)
      assert Snapshot.run(snapshot, fn -> Variable.get(variable) end) == 1
      assert catch_throw(Variable.run(variable, 1, fn -> throw(:a_fault) end)) == :a_fault
      assert Process.get() == before
    end

    # The steps of a program, with the values that it must see. The model has the
    # map of the values, as the proposal.
    property "each step sees the values of its own context" do
      # The process of the test makes the variables, and other processes use them.
      variables = for n <- 0..2, do: Variable.new(default_value: {:default, n})

      check all(steps <- steps_of(4), max_runs: 200) do
        assert run_steps(steps, variables, nil) == expected(steps, %{}, %{})
      end
    end

    defp steps_of(0), do: constant([])

    defp steps_of(depth) do
      nested = steps_of(depth - 1)

      list_of(
        one_of([
          constant(:get),
          tuple({constant(:run), integer(0..2), integer(0..9), nested}),
          tuple({constant(:promise), nested}),
          # The nested steps run in the snapshot of the start of the program.
          tuple({constant(:snapshot), nested})
        ]),
        max_length: 3
      )
    end

    defp run_steps(steps, variables, first) do
      first = first || Snapshot.new()
      Enum.map(steps, &run_step(&1, variables, first))
    end

    defp run_step(:get, variables, _first), do: Enum.map(variables, &Variable.get/1)

    defp run_step({:run, n, value, steps}, variables, first) do
      Variable.run(Enum.at(variables, n), value, fn -> run_steps(steps, variables, first) end)
    end

    defp run_step({:promise, steps}, variables, first) do
      Web.await(
        Web.Promise.new(fn resolve, _ -> resolve.(run_steps(steps, variables, first)) end)
      )
    end

    defp run_step({:snapshot, steps}, variables, first),
      do: Snapshot.run(first, fn -> run_steps(steps, variables, first) end)

    defp expected(steps, values, first), do: Enum.map(steps, &expected_step(&1, values, first))

    defp expected_step(:get, values, _first),
      do: for(n <- 0..2, do: Map.get(values, n, {:default, n}))

    defp expected_step({:run, n, value, steps}, values, first),
      do: expected(steps, Map.put(values, n, value), first)

    defp expected_step({:promise, steps}, values, first), do: expected(steps, values, first)
    defp expected_step({:snapshot, steps}, _values, first), do: expected(steps, first, first)
  end

  # ===========================================================================
  # Snapshot — take/run
  # ===========================================================================

  describe "Snapshot.new/0" do
    test "captures logger metadata" do
      :logger.update_process_metadata(%{request_id: "snap-test"})
      snap = Snapshot.new()
      assert snap.logger_metadata[:request_id] == "snap-test"
    after
      :logger.set_process_metadata(%{})
    end

    test "captures registered variables" do
      var = Variable.new(name: "snap_var")

      Variable.run(var, "captured", fn ->
        snap = Snapshot.new()
        assert Map.has_key?(snap.variables, var.key)
        assert snap.variables[var.key] == "captured"
      end)
    end

    test "captures $callers" do
      Process.put(:"$callers", [self()])
      snap = Snapshot.new()
      assert snap.callers == [self()]
    after
      Process.delete(:"$callers")
    end

    test "captures ambient signal" do
      controller = AbortController.new()

      AsyncContext.with_signal(controller.signal, fn ->
        snap = Snapshot.new()
        assert snap.ambient_signal == controller.signal
      end)

      Web.AbortController.abort(controller)
    end

    # As a `Task`: thus a library that reads `$callers`, such as Mox, finds the
    # process that started the work.
    test "the callers have the process that took the snapshot" do
      test = self()
      callers = fn -> Process.get(:"$callers") end
      in_task = fn -> Task.await(Task.async(callers)) end

      assert Web.await(Web.Promise.new(fn resolve, _reject -> resolve.(callers.()) end)) ==
               [test]

      promise = Web.Promise.then(Web.Promise.resolve(1), fn _value -> in_task.() end)
      assert [_promise, ^test] = Web.await(promise)

      stream =
        Web.ReadableStream.new(%{
          pull: fn controller ->
            Web.ReadableStreamDefaultController.enqueue(controller, in_task.())
            Web.ReadableStreamDefaultController.close(controller)
          end
        })

      assert [in_stream] = Enum.to_list(stream)
      assert List.last(in_stream) == test

      _timer = Web.set_timeout(fn -> send(test, {:callers, callers.()}) end, 0)
      assert_receive {:callers, [^test]}

      # A process is not its own caller.
      assert Snapshot.run(Snapshot.new(), callers) == nil
    end

    test "the callers do not grow with the length of a chain of promises" do
      test = self()

      last =
        Enum.reduce(1..50, Web.Promise.resolve([]), fn _step, promise ->
          Web.Promise.then(promise, fn _value ->
            Web.Promise.resolve(Process.get(:"$callers"))
          end)
        end)

      assert Web.await(last) == [test]

      # Each step starts the next one.
      assert steps(50) == [test]
    end

    defp steps(0), do: Process.get(:"$callers")

    defp steps(count),
      do: Web.await(Web.Promise.new(fn resolve, _reject -> resolve.(steps(count - 1)) end))

    test "empty context produces clean snapshot" do
      snap = Snapshot.new()
      assert snap.variables == %{}
      assert snap.callers == [self()]
    end
  end

  describe "Snapshot.run/3 with arguments" do
    test "gives the arguments to the function, as run(fn, ...args)" do
      var = Variable.new(name: "snapshot_args")
      snap = Variable.run(var, :inside, &Snapshot.new/0)

      assert Snapshot.run(snap, fn a, b -> {Variable.get(var), a, b} end, [1, 2]) ==
               {:inside, 1, 2}

      assert Variable.get(var) == nil
    end
  end

  describe "Snapshot.wrap/1" do
    test "the function runs in the context of the time of wrap/1, with its arguments" do
      var = Variable.new(name: "wrap_var")

      wrapped =
        Variable.run(var, "A", fn -> Snapshot.wrap(fn x -> {Variable.get(var), x} end) end)

      assert {:arity, 1} = Function.info(wrapped, :arity)
      assert wrapped.(1) == {"A", 1}
      assert Variable.run(var, "B", fn -> wrapped.(2) end) == {"A", 2}
      assert Variable.get(var) == nil
    end

    test "the function keeps the context in a different process" do
      var = Variable.new(name: "wrap_process")

      wrapped =
        Variable.run(var, :from_caller, fn -> Snapshot.wrap(fn -> Variable.get(var) end) end)

      assert Task.await(Task.async(wrapped)) == :from_caller
    end

    test "the context is restored also when the function raises" do
      var = Variable.new(name: "wrap_raise")
      wrapped = Variable.run(var, :wrapped, fn -> Snapshot.wrap(fn -> raise "boom" end) end)

      Variable.run(var, :outside, fn ->
        assert_raise RuntimeError, wrapped
        assert Variable.get(var) == :outside
      end)
    end

    test "accepts 0 to 20 arguments" do
      arguments = Enum.map_join(1..20, ", ", &"a#{&1}")
      {fun, _binding} = Code.eval_string("fn #{arguments} -> [#{arguments}] end")
      wrapped = Snapshot.wrap(fun)
      assert apply(wrapped, Enum.to_list(1..20)) == Enum.to_list(1..20)
      assert Snapshot.wrap(fn -> :zero end).() == :zero

      # The evaluator of Erlang makes 20 arguments at most.
      too_long = fn _a1,
                    _a2,
                    _a3,
                    _a4,
                    _a5,
                    _a6,
                    _a7,
                    _a8,
                    _a9,
                    _a10,
                    _a11,
                    _a12,
                    _a13,
                    _a14,
                    _a15,
                    _a16,
                    _a17,
                    _a18,
                    _a19,
                    _a20,
                    _a21 ->
        :ok
      end

      assert_raise ArgumentError, ~r/0 to 20 arguments/, fn -> Snapshot.wrap(too_long) end
    end
  end

  describe "Snapshot.run/2" do
    test "re-enters logger metadata inside a new process" do
      :logger.update_process_metadata(%{trace_id: "t-123"})
      snap = Snapshot.new()

      task =
        Task.async(fn ->
          Snapshot.run(snap, fn ->
            :logger.get_process_metadata()
          end)
        end)

      meta = Task.await(task)
      assert meta[:trace_id] == "t-123"
    after
      :logger.set_process_metadata(%{})
    end

    test "re-enters variables inside a new process" do
      var = Variable.new(name: "cross_process")

      Variable.run(var, "propagated", fn ->
        snap = Snapshot.new()

        task =
          Task.async(fn ->
            Snapshot.run(snap, fn ->
              Variable.get(var)
            end)
          end)

        assert Task.await(task) == "propagated"
      end)
    end

    test "re-enters $callers inside a new process" do
      Process.put(:"$callers", [self()])
      snap = Snapshot.new()

      task =
        Task.async(fn ->
          Snapshot.run(snap, fn ->
            Process.get(:"$callers")
          end)
        end)

      assert Task.await(task) == [self()]
    after
      Process.delete(:"$callers")
    end

    test "allows nested snapshots after re-entry" do
      var1 = Variable.new(name: "v1")
      var2 = Variable.new(name: "v2")

      Variable.run(var1, "a", fn ->
        Variable.run(var2, "b", fn ->
          snap = Snapshot.new()

          task =
            Task.async(fn ->
              Snapshot.run(snap, fn ->
                inner_snap = Snapshot.new()
                {inner_snap.variables[var1.key], inner_snap.variables[var2.key]}
              end)
            end)

          assert Task.await(task) == {"a", "b"}
        end)
      end)
    end

    test "restores previous variable values after the run scope" do
      var = Variable.new(name: "snapshot_scope")

      Variable.run(var, :outer, fn ->
        snap = Variable.run(var, :inner, fn -> Snapshot.new() end)

        Snapshot.run(snap, fn ->
          assert Variable.get(var) == :inner
        end)

        assert Variable.get(var) == :outer
      end)
    end

    test "restores previous logger metadata after the run scope" do
      :logger.update_process_metadata(%{scope: "inner"})
      snap = Snapshot.new()
      :logger.set_process_metadata(%{scope: "outer"})

      Snapshot.run(snap, fn ->
        assert :logger.get_process_metadata()[:scope] == "inner"
      end)

      assert :logger.get_process_metadata()[:scope] == "outer"
    after
      :logger.set_process_metadata(%{})
    end
  end

  describe "internal async-context helpers" do
    test "with_signal restores the previous ambient signal when nested" do
      outer = AbortController.new()
      inner = AbortController.new()

      AsyncContext.with_signal(outer.signal, fn ->
        AsyncContext.with_signal(inner.signal, fn ->
          assert Snapshot.new().ambient_signal == inner.signal
        end)

        assert Snapshot.new().ambient_signal == outer.signal
      end)

      assert Snapshot.new().ambient_signal == nil

      Web.AbortController.abort(outer)
      Web.AbortController.abort(inner)
    end

    test "restore puts the values of the snapshot in the current process" do
      caller = :erlang.list_to_pid(~c"<0.1.0>")
      var = Variable.new(name: "restore_internal")

      snap =
        Variable.run(var, :captured, fn ->
          :logger.update_process_metadata(%{restore_meta: true})
          Process.put(:"$callers", [caller])
          Snapshot.new()
        end)

      Snapshot.restore(snap)

      assert Variable.get(var) == :captured
      assert :logger.get_process_metadata()[:restore_meta] == true
      assert Process.get(:"$callers") == [caller]
    after
      :ok = Variable.__swap__(%{})
      :logger.set_process_metadata(%{})
      Process.delete(:"$callers")
    end
  end

  # ===========================================================================
  # Promise — context propagation
  # ===========================================================================

  describe "Promise context propagation" do
    test "logger metadata flows into Promise.new/1" do
      :logger.update_process_metadata(%{promise_trace: "p-1"})

      promise =
        Promise.new(fn resolve, _reject ->
          meta = :logger.get_process_metadata()
          resolve.(meta[:promise_trace])
        end)

      assert await(promise) == "p-1"
    after
      :logger.set_process_metadata(%{})
    end

    test "variables flow into Promise.new/1" do
      var = Variable.new(name: "promise_var")

      Variable.run(var, "promise_value", fn ->
        promise =
          Promise.new(fn resolve, _reject ->
            resolve.(Variable.get(var))
          end)

        assert await(promise) == "promise_value"
      end)
    end

    test "$callers flow into Promise.new/1" do
      promise =
        Promise.new(fn resolve, _reject ->
          callers = Process.get(:"$callers", [])
          resolve.(callers)
        end)

      callers = await(promise)
      assert is_list(callers)
    end

    test "context propagates through chained Promise.new calls" do
      var = Variable.new(name: "chain_var")

      result =
        Variable.run(var, "chain", fn ->
          :logger.update_process_metadata(%{chain_id: "c-1"})

          promise =
            Promise.new(fn resolve, _reject ->
              resolve.({Variable.get(var), :logger.get_process_metadata()[:chain_id]})
            end)

          await(promise)
        end)

      assert result == {"chain", "c-1"}
    after
      :logger.set_process_metadata(%{})
    end
  end

  # ===========================================================================
  # Stream — context propagation
  # ===========================================================================

  describe "Stream context propagation" do
    test "logger metadata flows into ReadableStream pull callback" do
      :logger.update_process_metadata(%{stream_trace: "s-1"})

      stream =
        ReadableStream.new(%{
          pull: fn ctrl ->
            meta = :logger.get_process_metadata()
            ReadableStreamDefaultController.enqueue(ctrl, meta[:stream_trace])
            ReadableStreamDefaultController.close(ctrl)
          end
        })

      reader = ReadableStream.get_reader(stream)
      %{value: chunk} = await(ReadableStreamDefaultReader.read(reader))
      assert chunk == "s-1"
      ReadableStreamDefaultReader.release_lock(reader)
    after
      :logger.set_process_metadata(%{})
    end

    test "variables flow into ReadableStream pull callback" do
      var = Variable.new(name: "stream_var")

      Variable.run(var, "stream_value", fn ->
        stream =
          ReadableStream.new(%{
            pull: fn ctrl ->
              ReadableStreamDefaultController.enqueue(ctrl, Variable.get(var))
              ReadableStreamDefaultController.close(ctrl)
            end
          })

        reader = ReadableStream.get_reader(stream)
        %{value: chunk} = await(ReadableStreamDefaultReader.read(reader))
        assert chunk == "stream_value"
        ReadableStreamDefaultReader.release_lock(reader)
      end)
    end

    test "logger metadata flows into WritableStream write callback" do
      :logger.update_process_metadata(%{write_trace: "w-1"})
      test_pid = self()

      stream =
        WritableStream.new(%{
          write: fn chunk, _ctrl ->
            meta = :logger.get_process_metadata()
            send(test_pid, {:write_meta, chunk, meta[:write_trace]})
          end
        })

      writer = WritableStream.get_writer(stream)
      await(WritableStreamDefaultWriter.write(writer, "data"))
      await(WritableStreamDefaultWriter.close(writer))

      assert_receive {:write_meta, "data", "w-1"}, 5000
    after
      :logger.set_process_metadata(%{})
    end

    test "logger metadata flows into TransformStream transform callback" do
      :logger.update_process_metadata(%{transform_trace: "t-1"})

      transform =
        TransformStream.new(%{
          transform: fn chunk, ctrl ->
            meta = :logger.get_process_metadata()
            ReadableStreamDefaultController.enqueue(ctrl, {chunk, meta[:transform_trace]})
          end
        })

      # Write to the writable side
      writer = WritableStream.get_writer(transform.writable)
      WritableStreamDefaultWriter.write(writer, "input")
      WritableStreamDefaultWriter.close(writer)

      # Read from the readable side
      reader = ReadableStream.get_reader(transform.readable)
      %{value: chunk} = await(ReadableStreamDefaultReader.read(reader))
      assert chunk == {"input", "t-1"}
      ReadableStreamDefaultReader.release_lock(reader)
    after
      :logger.set_process_metadata(%{})
    end

    test "variables flow into TransformStream flush callback" do
      var = Variable.new(name: "flush_var")
      test_pid = self()

      Variable.run(var, "flush_val", fn ->
        transform =
          TransformStream.new(%{
            transform: fn chunk, ctrl ->
              ReadableStreamDefaultController.enqueue(ctrl, chunk)
            end,
            flush: fn ctrl ->
              send(test_pid, {:flush_ctx, Variable.get(var)})
              ReadableStreamDefaultController.close(ctrl)
            end
          })

        writer = WritableStream.get_writer(transform.writable)
        WritableStreamDefaultWriter.write(writer, "x")
        WritableStreamDefaultWriter.close(writer)

        reader = ReadableStream.get_reader(transform.readable)
        assert %{value: "x"} = await(ReadableStreamDefaultReader.read(reader))
        assert %{done: true} = await(ReadableStreamDefaultReader.read(reader))
        ReadableStreamDefaultReader.release_lock(reader)

        assert_receive {:flush_ctx, "flush_val"}, 5000
      end)
    end
  end

  # ===========================================================================
  # Ambient signal — auto-cancellation
  # ===========================================================================

  # The code of the enumerable of `ReadableStream.from/1` runs in a process of
  # the stream, or in the process of a body function.
  describe "the context of ReadableStream.from/1" do
    test "each process that runs the enumerable has the context of the caller" do
      var = Variable.new(name: "from_var")
      test = self()

      new = fn ->
        ReadableStream.from(
          Stream.map(["a", "b"], fn chunk ->
            send(test, {:context, Variable.get(var), Process.get(:"$callers")})
            chunk
          end)
        )
      end

      read = fn stream ->
        reader = ReadableStream.get_reader(stream)
        assert %{value: "a"} = await(ReadableStreamDefaultReader.read(reader))
        assert %{value: "b"} = await(ReadableStreamDefaultReader.read(reader))
      end

      sink = fn -> WritableStream.new(%{write: fn _chunk, _controller -> :ok end}) end

      signal = AbortController.new().signal
      # The stream has its process from the start.
      with_signal = fn -> AsyncContext.with_signal(signal, new) end

      for {make, use} <- [
            {new, read},
            {with_signal, read},
            {new, &await(Response.text(Response.new(&1)))},
            {new, &await(ReadableStream.pipe_to(&1, sink.()))},
            {new, &(&1 |> ReadableStream.tee() |> hd() |> read.())}
          ] do
        Process.put(:"$callers", [:marker])
        stream = Variable.run(var, "value", make)
        Process.delete(:"$callers")
        use.(stream)

        for _chunk <- ["a", "b"] do
          assert_receive {:context, "value", callers}, 5_000
          assert :marker in callers
        end
      end
    end
  end

  describe "ambient signal auto-cancellation" do
    test "stream auto-cancels when ambient signal fires" do
      controller = AbortController.new()

      stream =
        AsyncContext.with_signal(controller.signal, fn ->
          ReadableStream.new(%{
            pull: fn ctrl ->
              ReadableStreamDefaultController.enqueue(ctrl, "chunk")
            end
          })
        end)

      reader = ReadableStream.get_reader(stream)
      _ = await(ReadableStreamDefaultReader.read(reader))

      # Now abort
      Web.AbortController.abort(controller, :cancelled)
      # The reader is closed when the stream handled the abort.
      _closed = Promise.wait(ReadableStreamDefaultReader.closed(reader))

      # Stream should be cancelled — subsequent reads return done or reject
      result =
        try do
          await(ReadableStreamDefaultReader.read(reader))
        catch
          :exit, _ -> :errored
        end

      assert match?(%{done: true}, result) or result == :errored

      try do
        ReadableStreamDefaultReader.release_lock(reader)
      rescue
        _ -> :ok
      end
    end

    test "stream auto-cancels when created with already-aborted signal" do
      signal = Web.AbortSignal.abort(:already_gone)

      stream =
        AsyncContext.with_signal(signal, fn ->
          ReadableStream.new(%{
            pull: fn ctrl ->
              ReadableStreamDefaultController.enqueue(ctrl, "should_not_get")
            end
          })
        end)

      reader = ReadableStream.get_reader(stream)
      # The reader is closed when the stream handled the abort.
      _closed = Promise.wait(ReadableStreamDefaultReader.closed(reader))

      result =
        try do
          await(ReadableStreamDefaultReader.read(reader))
        catch
          :exit, _ -> :errored
        end

      assert match?(%{done: true}, result) or result == :errored

      try do
        ReadableStreamDefaultReader.release_lock(reader)
      rescue
        _ -> :ok
      end
    end

    test "no auto-cancel without ambient signal" do
      stream =
        ReadableStream.new(%{
          pull: fn ctrl ->
            ReadableStreamDefaultController.enqueue(ctrl, "ok")
          end
        })

      reader = ReadableStream.get_reader(stream)
      %{value: chunk} = await(ReadableStreamDefaultReader.read(reader))
      assert chunk == "ok"
      ReadableStreamDefaultReader.release_lock(reader)
    end
  end

  # ===========================================================================
  # Property-based tests — context integrity across deep chains
  # ===========================================================================

  describe "property: context integrity across deep Promise.then chains" do
    property "unique context value is preserved through nested then chains" do
      check all(
              depth <- integer(1..10),
              ctx_value <- string(:alphanumeric, min_length: 1, max_length: 32)
            ) do
        var = Variable.new(name: "prop_var")

        result =
          Variable.run(var, ctx_value, fn ->
            initial = Promise.resolve(0)

            final =
              Enum.reduce(1..depth, initial, fn _i, acc ->
                Promise.then(acc, fn val ->
                  assert Variable.get(var) == ctx_value
                  val + 1
                end)
              end)

            await(final)
          end)

        assert result == depth
      end
    end

    property "logger metadata is preserved through Promise chains" do
      check all(
              depth <- integer(1..8),
              trace_id <- string(:alphanumeric, min_length: 4, max_length: 16)
            ) do
        :logger.update_process_metadata(%{prop_trace: trace_id})

        final_promise =
          Enum.reduce(1..depth, Promise.resolve(nil), fn _i, acc ->
            Promise.then(acc, fn _ ->
              :logger.get_process_metadata()[:prop_trace]
            end)
          end)

        result = await(final_promise)
        assert result == trace_id
        :logger.set_process_metadata(%{})
      end
    end

    property "context survives Promise.new spawning" do
      check all(ctx_value <- string(:alphanumeric, min_length: 1, max_length: 32)) do
        var = Variable.new(name: "spawn_prop")

        result =
          Variable.run(var, ctx_value, fn ->
            promise =
              Promise.new(fn resolve, _reject ->
                resolve.(Variable.get(var))
              end)

            await(promise)
          end)

        assert result == ctx_value
      end
    end
  end

  # ===========================================================================
  # Property-based tests — TransformStream deep pipelines
  # ===========================================================================

  describe "property: context integrity through TransformStream" do
    property "variable flows through transform callbacks" do
      check all(
              value <- string(:alphanumeric, min_length: 1, max_length: 16),
              chunks <-
                list_of(string(:alphanumeric, min_length: 1), min_length: 1, max_length: 5)
            ) do
        var = Variable.new(name: "transform_prop")

        Variable.run(var, value, fn ->
          transform =
            TransformStream.new(%{
              transform: fn chunk, ctrl ->
                ctx = Variable.get(var)
                ReadableStreamDefaultController.enqueue(ctrl, {chunk, ctx})
              end
            })

          writer = WritableStream.get_writer(transform.writable)

          for chunk <- chunks do
            WritableStreamDefaultWriter.write(writer, chunk)
          end

          WritableStreamDefaultWriter.close(writer)

          reader = ReadableStream.get_reader(transform.readable)

          results =
            Enum.map(chunks, fn _chunk ->
              %{value: val} = await(ReadableStreamDefaultReader.read(reader))
              val
            end)

          %{done: true} = await(ReadableStreamDefaultReader.read(reader))
          ReadableStreamDefaultReader.release_lock(reader)

          for {result, chunk} <- Enum.zip(results, chunks) do
            assert result == {chunk, value}
          end
        end)
      end
    end
  end

  # ===========================================================================
  # Concurrency stress test — isolation verification
  # ===========================================================================

  describe "concurrency: context isolation under load" do
    @tag timeout: 60_000
    test "1000 concurrent streams do not cross-pollinate context" do
      tasks =
        for i <- 1..1000 do
          Task.async(fn ->
            var = Variable.new(name: "isolation_#{i}")
            unique_value = "ctx-#{i}-#{:rand.uniform(1_000_000)}"

            Variable.run(var, unique_value, fn ->
              :logger.update_process_metadata(%{isolation_id: unique_value})

              promise =
                Promise.new(fn resolve, _reject ->
                  ctx = Variable.get(var)
                  meta = :logger.get_process_metadata()
                  resolve.({ctx, meta[:isolation_id]})
                end)

              {ctx, meta_id} = await(promise)

              assert ctx == unique_value,
                     "Variable leaked: expected #{unique_value}, got #{ctx}"

              assert meta_id == unique_value,
                     "Logger metadata leaked: expected #{unique_value}, got #{meta_id}"

              :ok
            end)
          end)
        end

      results = Task.await_many(tasks, 30_000)
      assert Enum.all?(results, &(&1 == :ok))
    end

    @tag timeout: 60_000
    test "1000 concurrent ReadableStreams with unique context" do
      tasks =
        for i <- 1..1000 do
          Task.async(fn ->
            var = Variable.new(name: "stream_iso_#{i}")
            unique_value = "stream-#{i}-#{:rand.uniform(1_000_000)}"

            Variable.run(var, unique_value, fn ->
              stream =
                ReadableStream.new(%{
                  pull: fn ctrl ->
                    ReadableStreamDefaultController.enqueue(ctrl, Variable.get(var))
                    ReadableStreamDefaultController.close(ctrl)
                  end
                })

              reader = ReadableStream.get_reader(stream)
              %{value: chunk} = await(ReadableStreamDefaultReader.read(reader))
              ReadableStreamDefaultReader.release_lock(reader)

              assert chunk == unique_value,
                     "Stream context leaked: expected #{unique_value}, got #{chunk}"

              :ok
            end)
          end)
        end

      results = Task.await_many(tasks, 30_000)
      assert Enum.all?(results, &(&1 == :ok))
    end
  end

  # ===========================================================================
  # Edge cases
  # ===========================================================================

  describe "edge cases" do
    test "Variable.run with nil value" do
      var = Variable.new(name: "nil_val", default_value: :not_nil)
      result = Variable.run(var, nil, fn -> Variable.get(var) end)
      assert result == nil
    end

    test "multiple variables captured in same snapshot" do
      v1 = Variable.new(name: "multi_1")
      v2 = Variable.new(name: "multi_2")
      v3 = Variable.new(name: "multi_3")

      Variable.run(v1, "a", fn ->
        Variable.run(v2, "b", fn ->
          Variable.run(v3, "c", fn ->
            snap = Snapshot.new()

            task =
              Task.async(fn ->
                Snapshot.run(snap, fn ->
                  {Variable.get(v1), Variable.get(v2), Variable.get(v3)}
                end)
              end)

            assert Task.await(task) == {"a", "b", "c"}
          end)
        end)
      end)
    end

    test "snapshot does not capture unset variables" do
      var = Variable.new(name: "unset_snap")
      snap = Snapshot.new()
      refute Map.has_key?(snap.variables, var.key)
      _ = var
    end

    test "ambient signal nil by default in snapshot" do
      snap = Snapshot.new()
      assert snap.ambient_signal == nil
    end
  end

  # ===========================================================================
  # Shape verification — every read yields %{value, done} (WHATWG §3.5)
  # ===========================================================================

  describe "property: ReadableStreamReadResult shape" do
    property "ReadableStream read always yields %{value, done} map" do
      check all(chunks <- list_of(term(), min_length: 1, max_length: 10)) do
        stream =
          ReadableStream.new(%{
            start: fn ctrl ->
              Enum.each(chunks, &Web.ReadableStreamDefaultController.enqueue(ctrl, &1))
              Web.ReadableStreamDefaultController.close(ctrl)
            end
          })

        reader = ReadableStream.get_reader(stream)

        for chunk <- chunks do
          result = await(ReadableStreamDefaultReader.read(reader))
          assert %{value: ^chunk, done: false} = result
          assert is_map_key(result, :value)
          assert is_map_key(result, :done)
        end

        done_result = await(ReadableStreamDefaultReader.read(reader))
        assert %{value: nil, done: true} = done_result
        ReadableStreamDefaultReader.release_lock(reader)
      end
    end

    property "TransformStream read yields %{value, done} map" do
      check all(
              chunks <-
                list_of(string(:alphanumeric, min_length: 1), min_length: 1, max_length: 5)
            ) do
        ts = TransformStream.new(%{})
        writer = WritableStream.get_writer(ts.writable)

        # The writes are not awaited: a write to a transform stream waits
        # until a process reads the readable side.
        for chunk <- chunks do
          Web.WritableStreamDefaultWriter.write(writer, chunk)
        end

        Web.WritableStreamDefaultWriter.close(writer)

        reader = ReadableStream.get_reader(ts.readable)

        for chunk <- chunks do
          result = await(ReadableStreamDefaultReader.read(reader))
          assert %{value: ^chunk, done: false} = result
        end

        assert %{value: nil, done: true} = await(ReadableStreamDefaultReader.read(reader))
        ReadableStreamDefaultReader.release_lock(reader)
      end
    end
  end

  # ===========================================================================
  # Backpressure: the strategy of the readable side
  # ===========================================================================

  describe "TransformStream readable strategy" do
    test "the readable strategy controls the high water mark of the readable side" do
      strategy = Web.CountQueuingStrategy.new(high_water_mark: 4)
      ts = TransformStream.new(%{}, [high_water_mark: 1], strategy)

      pid = ts.readable.controller_pid
      writer = WritableStream.get_writer(ts.writable)

      # Write 4 chunks — should all fit within the readable queue
      for i <- 1..4 do
        assert :ok = await(Web.WritableStreamDefaultWriter.write(writer, "chunk-#{i}"))
      end

      # Readable queue should be at capacity (4 items)
      slots = ReadableStream.__get_slots__(pid)
      assert :queue.len(slots.queue) == 4

      # Reading should free capacity and allow more writes
      reader = ReadableStream.get_reader(ts.readable)
      %{value: "chunk-1"} = await(ReadableStreamDefaultReader.read(reader))
      %{value: "chunk-2"} = await(ReadableStreamDefaultReader.read(reader))
      %{value: "chunk-3"} = await(ReadableStreamDefaultReader.read(reader))
      %{value: "chunk-4"} = await(ReadableStreamDefaultReader.read(reader))

      ReadableStreamDefaultReader.release_lock(reader)
      await(Web.WritableStreamDefaultWriter.close(writer))
    end

    test "the writer gets backpressure when the readable side is full" do
      pull_count = :counters.new(1, [])

      strategy = Web.CountQueuingStrategy.new(high_water_mark: 2)

      ts =
        TransformStream.new(
          %{
            transform: fn chunk, ctrl ->
              :counters.add(pull_count, 1, 1)
              Web.ReadableStreamDefaultController.enqueue(ctrl, chunk)
            end
          },
          [high_water_mark: 1],
          strategy
        )

      writer = WritableStream.get_writer(ts.writable)

      # Write 2 chunks — fills readable queue to HWM
      await(Web.WritableStreamDefaultWriter.write(writer, "a"))
      await(Web.WritableStreamDefaultWriter.write(writer, "b"))

      # The readable side is full. The third write waits, and the writer gets
      # backpressure, as the Streams Standard specifies.
      third = Web.WritableStreamDefaultWriter.write(writer, "c")
      ready = Web.WritableStreamDefaultWriter.ready(writer)

      # This process sent the write and the request of `ready` before this
      # call. Thus the stream handled them. The write is in flight, and
      # waits for the end of the backpressure with no transform.
      slots = WritableStream.__get_slots__(ts.writable.controller_pid)
      assert {:write, _from} = slots.active_operation
      assert slots.active_task == nil
      assert Promise.peek(third) == :pending
      assert Promise.peek(ready) == :pending
      assert :counters.get(pull_count, 1) == 2

      # A read lets the third write continue.
      reader = ReadableStream.get_reader(ts.readable)
      %{value: "a"} = await(ReadableStreamDefaultReader.read(reader))
      assert await(third) == :ok
      assert await(ready) == :ok

      %{value: "b"} = await(ReadableStreamDefaultReader.read(reader))
      %{value: "c"} = await(ReadableStreamDefaultReader.read(reader))

      ReadableStreamDefaultReader.release_lock(reader)
      await(Web.WritableStreamDefaultWriter.close(writer))

      # All 3 transforms should have been invoked
      assert :counters.get(pull_count, 1) == 3
    end
  end
end
