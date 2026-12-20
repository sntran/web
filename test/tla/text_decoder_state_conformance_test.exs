defmodule Web.TLA.TextDecoderStateConformanceTest do
  # Compares the state process of a real `Web.TextDecoder` with the
  # specification `tla/TextDecoderState.tla`.
  #
  # An owner process makes the decoder. Two caller processes decode with
  # copies of it. The test makes a random list of operations. It does each
  # operation on the real decoder and on the specification, and it compares
  # the result of each call, the text of each call, and the state process.
  #
  # The operations of the specification are calls with these bytes:
  #
  #   * "bytes": the first byte of a character of three bytes, with
  #     `stream: true`. The decoder keeps the byte.
  #   * "empty": no bytes, with `stream: true`. The state does not change.
  #   * "final": no bytes, with no `stream` option. A kept byte gives
  #     U+FFFD, and the decoder starts again.
  #
  # Thus a call gives U+FFFD if, and only if, the decoder kept a byte before
  # the call, and the call is "bytes" or "final". The test calculates the
  # text from the variable truth of the specification.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Test.SpecModel
  alias Web.TextDecoder

  @callers [:c1, :c2]
  @replacement "\uFFFD"

  defp command do
    frequency([
      {8, tuple({constant(:call), member_of(@callers), member_of(["bytes", "empty", "final"])})},
      {1, constant(:owner_stop)}
    ])
  end

  property "the decoder does each step as the specification permits" do
    check all(commands <- list_of(command(), max_length: 16), max_runs: 150) do
      system = start_system()

      try do
        Enum.reduce(commands, start_model(), fn command, model ->
          model = run(command, model, system)
          assert_same_state(model, system)
          model
        end)
      after
        stop_system(system)
      end
    end
  end

  defp start_model, do: SpecModel.start("TextDecoderState", {"MaxCalls = 2", "MaxCalls = 20"})

  # ---------------------------------------------------------------------------
  # The real system: an owner that makes the decoder, and two callers
  # ---------------------------------------------------------------------------

  defp start_system do
    test = self()

    owner =
      spawn(fn ->
        send(test, {:decoder, self(), TextDecoder.new()})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:decoder, ^owner, decoder}

    # The messages of the callers have the reference of this run. Thus a
    # message of a run that failed does not go to the next run.
    run = make_ref()
    callers = Map.new(@callers, fn name -> {name, spawn(fn -> caller(name, {test, run}) end)} end)
    %{run: run, owner: owner, decoder: decoder, callers: callers}
  end

  defp stop_system(system) do
    Process.exit(system.owner, :kill)
    Enum.each(system.callers, fn {_name, pid} -> Process.exit(pid, :kill) end)
    TextDecoder.dispose(system.decoder)
  end

  defp caller(name, {test, run} = target) do
    receive do
      {:decode, decoder, op} ->
        result =
          try do
            {:ok, decode(decoder, op)}
          rescue
            Web.TypeError -> :error
          end

        send(test, {:result, run, name, result})
        caller(name, target)
    end
  end

  defp decode(decoder, "bytes"), do: TextDecoder.decode(decoder, <<0xE2>>, %{stream: true})
  defp decode(decoder, "empty"), do: TextDecoder.decode(decoder, "", %{stream: true})
  defp decode(decoder, "final"), do: TextDecoder.decode(decoder)

  defp state_pid(system), do: GenServer.whereis(TextDecoder.State.name(system.decoder.ref))

  # ---------------------------------------------------------------------------
  # One operation, on the real decoder and on the specification
  # ---------------------------------------------------------------------------

  # The call runs to its end before the next operation. Thus the steps of
  # the call in the specification are one path: the test does them until
  # the call has its result.
  defp run({:call, caller, op}, model, system) do
    truth = SpecModel.get(model, "truth")
    send(system.callers[caller], {:decode, system.decoder, op})
    run = system.run
    assert_receive {:result, ^run, ^caller, result}, 5_000

    model =
      model
      |> SpecModel.step!("Call", [caller, op])
      |> SpecModel.settle([
        {"Lookup", [caller]},
        {"StartProcess", [caller]},
        {"Handle", [caller]}
      ])

    case SpecModel.get(model, "pc")[to_string(caller)] do
      "done" -> assert result == {:ok, expected_text(op, truth)}
      "error" -> assert result == :error
    end

    SpecModel.step!(model, "Return", [caller])
  end

  # The owner stops. The state process gets the message DOWN, and stops.
  # The test waits for the two stops: a call after this step finds the
  # owner stopped, as in the specification.
  defp run(:owner_stop, model, system) do
    if SpecModel.enabled?(model, "OwnerStop") do
      monitors = Enum.reject([system.owner, state_pid(system)], &is_nil/1)
      monitors = Enum.map(monitors, &Process.monitor/1)
      send(system.owner, :stop)
      for monitor <- monitors, do: assert_receive({:DOWN, ^monitor, :process, _pid, _}, 5_000)

      model = SpecModel.step!(model, "OwnerStop")

      if SpecModel.enabled?(model, "OwnerDown"),
        do: SpecModel.step!(model, "OwnerDown"),
        else: model
    else
      model
    end
  end

  defp expected_text(op, "kept") when op in ["bytes", "final"], do: @replacement
  defp expected_text(_op, _truth), do: ""

  # ---------------------------------------------------------------------------
  # The comparison of the two states
  # ---------------------------------------------------------------------------

  defp assert_same_state(model, system) do
    state = SpecModel.to_map(model)
    refute state["wrong"], "a call applied to an old state: #{inspect(state)}"

    # The decoder has a live process if, and only if, the specification has
    # one. A process that stopped is not live: the registry removes it
    # later, as the step Clean does.
    assert is_pid(state_pid(system)) == (state["entry"] == "live"),
           "the process is #{inspect(state_pid(system))}, in #{inspect(state)}"
  end
end
