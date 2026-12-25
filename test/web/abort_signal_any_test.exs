defmodule Web.AbortSignalAnyTest do
  # The reason and the sources of the signal of `Web.AbortSignal.any/1`
  # (audit M-11), as the DOM Standard specifies them:
  #
  #   * "create a dependent abort signal": a source that is aborted when
  #     `any/1` starts gives an aborted signal, with the reason of the first
  #     aborted signal in the list. The new signal depends on the sources of
  #     each signal of `any/1`, and on each source only one time.
  #   * "signal abort": the abort of a source aborts the signal with the
  #     reason of that source. Thus the signal has the reason of the first
  #     abort in time, and a later abort does not change it.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.EventTarget
  alias Web.Test.LazyProcess
  alias Web.Test.Signals

  # The sources, the sequence of their aborts, the sequence of the list of
  # `any/1`, the number of signals of the list in a signal of `any/1` in
  # the list, a source two times in the list, the number of aborts before
  # `any/1`, and a listener.
  defp case_data do
    gen all(
          count <- integer(2..5),
          aborts <- permutation(count),
          list <- permutation(count),
          inner <- integer(0..count),
          again <- boolean(),
          before <- integer(0..count),
          listener <- boolean()
        ) do
      %{
        count: count,
        aborts: aborts,
        list: list,
        inner: inner,
        again: again,
        before: before,
        listener: listener
      }
    end
  end

  # The numbers 0 to count - 1 in a random sequence: the sequence of
  # random keys.
  defp permutation(count) do
    map(list_of(integer(), length: count), fn keys ->
      keys |> Enum.with_index() |> Enum.sort() |> Enum.map(&elem(&1, 1))
    end)
  end

  property "the signal of any/1 has the reason of the first abort, from the root sources" do
    check all(data <- case_data()) do
      test = self()
      controllers = for _ <- 1..data.count, do: AbortController.new()
      {early, late} = Enum.split(data.aborts, data.before)
      Enum.each(early, &abort(controllers, &1))

      # The first signals of the list go in a signal of `any/1`.
      items = Enum.map(data.list, &{:source, &1})

      items =
        case Enum.split(items, data.inner) do
          {inner, rest} when length(inner) >= 2 -> [{:any, inner} | rest]
          _one_or_none -> items
        end

      items = if data.again, do: items ++ [{:source, hd(data.list)}], else: items

      signal = make(items, controllers)

      if data.listener do
        EventTarget.add_event_listener(signal, "abort", fn -> send(test, :event) end)
      end

      case expected_at_start(items, MapSet.new(early)) do
        {:aborted, index} ->
          # A source aborted before any/1: the signal is aborted at once.
          assert signal.aborted
          assert AbortSignal.reason(signal) == {:reason, index}

        nil ->
          refute AbortSignal.aborted?(signal)

          # The signal depends on each root source one time.
          assert Enum.sort(AbortSignal.__sources__(signal)) ==
                   Enum.sort(Enum.map(controllers, & &1.signal))

          if data.listener do
            for controller <- controllers do
              assert [_dependent] = Signals.dependents(controller.signal)
            end
          end

          Enum.each(late, &abort(controllers, &1))
          [first | _later] = late
          assert AbortSignal.aborted?(signal)
          assert AbortSignal.reason(signal) == {:reason, first}
          assert AbortSignal.reason(signal) == {:reason, first}
          assert catch_error(AbortSignal.throw_if_aborted(signal)) == {:reason, first}

          if data.listener do
            assert_received :event
            refute_received :event
          end
      end
    end
  end

  # With a different sequence for each signal, two aborts at the same time
  # could wait for each other: see the bug "unsorted_adds" of
  # `tla/LazyAny.tla`.
  test "the process of a signal adds itself to its sources in the same sequence for each list" do
    {:ok, added} = Agent.start_link(fn -> [] end)
    sources = for _source <- 1..4, do: AbortController.new().signal

    for source <- sources do
      Signals.fake_process(source, fn {:add_dependent, _pid, _key, _sequence} ->
        Agent.update(added, &[source.ref | &1])
      end)
    end

    for list <- [sources, Enum.reverse(sources)] do
      {:ok, subscription} = AbortSignal.subscribe(AbortSignal.any(list))
      assert Agent.get_and_update(added, &{Enum.reverse(&1), []}) == Enum.sort(refs(sources))
      :ok = AbortSignal.unsubscribe(subscription)
    end
  end

  defp refs(signals), do: Enum.map(signals, & &1.ref)

  test "a fetch with a signal of any/1 rejects with the reason of the first abort" do
    [first, second] = [AbortController.new(), AbortController.new()]
    signal = AbortSignal.any([first.signal, second.signal])
    :ok = AbortController.abort(second, :second)
    :ok = AbortController.abort(first, :first)

    # The check of the fetch reads the sources, with no process.
    assert catch_throw(AbortSignal.check!(signal)) == {:abort, :second}
    assert catch_exit(Web.await(Web.fetch("https://example.com/", signal: signal))) == :second
    assert LazyProcess.whereis(signal) == nil
  end

  describe "sources on a different node" do
    @describetag :cluster

    test "are read with a call, and the process of the signal takes the reason of the abort" do
      {peer, node} = Web.TestCluster.start_peer()

      # Agents on the second node make the controllers, and keep them.
      [first, second] =
        for _ <- 1..2 do
          {:ok, owner} = :erpc.call(node, Agent, :start, [AbortController, :new, []])
          :erpc.call(node, Agent, :get, [owner, Function, :identity, []])
        end

      signal = AbortSignal.any([first.signal, second.signal])
      test = self()
      EventTarget.add_event_listener(signal, "abort", fn -> send(test, :event) end)
      {:ok, subscription} = AbortSignal.subscribe(signal)
      refute AbortSignal.aborted?(signal)

      # The process of the signal does not read the sources: it takes the
      # reason of the source that marks it.
      :ok = AbortController.abort(second, :why)
      assert_received :event
      assert AbortSignal.receive_abort(subscription, 0, true) == {:error, :aborted, :why}
      assert AbortSignal.aborted?(signal)

      # A read of a source reads its state on its node.
      assert AbortSignal.reason(second.signal) == :why
      assert AbortSignal.reason(signal) == :why

      :ok = :peer.stop(peer)
    end
  end

  defp abort(controllers, index),
    do: :ok = AbortController.abort(Enum.at(controllers, index), {:reason, index})

  defp make(items, controllers) do
    items
    |> Enum.map(fn
      {:source, index} -> Enum.at(controllers, index).signal
      {:any, inner} -> make(inner, controllers)
    end)
    |> AbortSignal.any()
  end

  # The steps "create a dependent abort signal", step 2: the first signal
  # of the list that is aborted gives its reason. A signal of any/1 in the
  # list has the reason of the first aborted signal of its own list.
  defp expected_at_start(items, aborted) do
    Enum.find_value(items, fn
      {:source, index} -> if MapSet.member?(aborted, index), do: {:aborted, index}
      {:any, inner} -> expected_at_start(inner, aborted)
    end)
  end
end
