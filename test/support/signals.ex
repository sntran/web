defmodule Web.Test.Signals do
  @moduledoc false

  # Erlang keeps the sequence of the signals from one process to one
  # process. It does not keep a sequence between the signals of two
  # different processes. Thus a test that monitors a process, and then
  # makes a different process stop it (for example, the test stops the
  # owner of that process), can get DOWN with the reason `:noproc`: the
  # monitored process got the signal of the other process first, and it
  # stopped before it handled the monitor.
  #
  # A request of `Process.info/2` comes after the monitor, because the two
  # come from the same process. Thus when `Process.info/2` returns, the
  # monitor is in place.

  @doc """
  Monitors `pid`, and returns when `pid` has the monitor. Returns the
  reference of the monitor.
  """
  @spec monitor(pid()) :: reference()
  def monitor(pid) do
    ref = Process.monitor(pid)
    _monitors = Process.info(pid, :monitored_by)
    ref
  end

  # From Elixir 1.21, `Process.exit(self(), :kill)` sends the signal and
  # returns: the process can do more steps before it gets the signal. For
  # example, a listener that calls it returns, and the abort continues.
  # `:erlang.exit/2` handles a signal to the calling process before it
  # returns.

  @doc """
  Stops the calling process with the reason `:killed` before it returns.
  """
  @spec kill_self() :: no_return()
  def kill_self, do: :erlang.exit(self(), :kill)

  @doc """
  The signals that depend on the signal of the process `pid`, in their
  sequence, from the state of the process.
  """
  @spec dependents(pid()) :: [Web.AbortSignal.t()]
  def dependents(pid), do: for({signal, _key} <- :sys.get_state(pid).dependents, do: signal)
end
