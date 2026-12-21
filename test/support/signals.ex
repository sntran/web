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
  Runs `fun`, and returns its result when the process `pid` handled a
  message for which `match` gives true, or stopped.

  A trace of the messages of `pid` tells when such a message comes in the
  queue of `pid`. The request of `:sys.get_state/1` that follows comes
  after it in the queue: thus when that request returns, `pid` handled the
  message. No time limit and no sleep is necessary.
  """
  @spec after_message(pid(), (term() -> boolean()), (-> result)) :: result when result: term()
  def after_message(pid, match, fun) do
    1 = :erlang.trace(pid, true, [:receive, :procs])
    result = fun.()
    await_trace(pid, match)
    stop_trace(pid)

    try do
      _state = :sys.get_state(pid)
    catch
      :exit, _reason -> :stopped
    end

    result
  end

  defp await_trace(pid, match) do
    receive do
      {:trace, ^pid, :receive, message} ->
        if match.(message), do: :ok, else: await_trace(pid, match)

      {:trace, ^pid, :exit, _reason} ->
        :ok
    after
      2_000 -> raise "the process #{inspect(pid)} did not get the message"
    end
  end

  # Stops the trace, and removes the trace messages that remain.
  defp stop_trace(pid) do
    try do
      :erlang.trace(pid, false, [:receive, :procs])
    rescue
      # The process stopped.
      ArgumentError -> :ok
    end

    ref = :erlang.trace_delivered(pid)

    receive do
      {:trace_delivered, ^pid, ^ref} -> flush_trace(pid)
    end
  end

  defp flush_trace(pid) do
    receive do
      message
      when tuple_size(message) >= 4 and elem(message, 0) == :trace and elem(message, 1) == pid ->
        flush_trace(pid)
    after
      0 -> :ok
    end
  end

  @doc """
  A pid of a process on a different node, which is not connected: a test
  can give it to a read that must not send a message to it. The pid is in
  the external term format (`NEW_PID_EXT`).
  """
  @spec remote_pid() :: pid()
  def remote_pid do
    node = "elsewhere@127.0.0.1"
    :erlang.binary_to_term(<<131, 88, 119, byte_size(node), node::binary, 1::32, 0::32, 1::32>>)
  end

  @doc """
  Runs `fun`, and returns its result and the messages that the calling
  process sent while `fun` ran, as `{to, message}`. A trace of the sends of
  the process gives them: a different process gets the trace messages.
  """
  @spec sent_by((-> result)) :: {result, [{term(), term()}]} when result: term()
  def sent_by(fun) do
    tracer = spawn_link(&collect_sends/0)
    1 = :erlang.trace(self(), true, [:send, {:tracer, tracer}])

    result =
      try do
        fun.()
      after
        1 = :erlang.trace(self(), false, [:send])
      end

    ref = :erlang.trace_delivered(self())

    receive do
      {:trace_delivered, _pid, ^ref} -> :ok
    end

    send(tracer, {:sent, self()})

    receive do
      {:sent, ^tracer, sent} -> {result, sent}
    end
  end

  defp collect_sends(sent \\ []) do
    receive do
      {:trace, _pid, :send, message, to} ->
        collect_sends([{to, message} | sent])

      {:trace, _pid, :send_to_non_existing_process, message, to} ->
        collect_sends([{to, message} | sent])

      {:sent, from} ->
        send(from, {:sent, self(), Enum.reverse(sent)})
    end
  end

  @doc """
  The signals that depend on the signal of the process `pid`, in their
  sequence, from the state of the process.
  """
  @spec dependents(pid()) :: [Web.AbortSignal.t()]
  def dependents(pid),
    do: for({signal, _key} <- :gb_trees.values(:sys.get_state(pid).dependents), do: signal)
end
