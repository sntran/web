defmodule Web.Test.Cost do
  @moduledoc false

  # The cost of a function as a number of reductions, with no clock. A new
  # process runs the function: its heap starts with the same size in each
  # run, thus its garbage collections and its count are the same in each
  # run, also on a busy machine. A copy of a binary and a garbage
  # collection add reductions: thus the count grows with the bytes that the
  # function copies.

  @doc "The reductions of a new process that runs `fun`."
  @spec reductions((-> term())) :: non_neg_integer()
  def reductions(fun) do
    parent = self()
    tag = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        {:reductions, before} = Process.info(self(), :reductions)
        _result = fun.()
        {:reductions, later} = Process.info(self(), :reductions)
        send(parent, {tag, later - before})
      end)

    receive do
      {^tag, count} ->
        Process.demonitor(monitor, [:flush])
        count

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        exit(reason)
    end
  end
end
