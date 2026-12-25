defmodule Web.Test.Signals do
  @moduledoc false

  alias Web.Internal.AbortStore
  alias Web.Internal.LazyStream
  alias Web.Test.LazyProcess
  alias Web.Test.Poll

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
  A reference of a different node, which is not connected: a test can give
  a signal with it to a read that must not send a message. The reference is
  in the external term format (`NEWER_REFERENCE_EXT`).
  """
  @spec remote_ref() :: reference()
  def remote_ref do
    node = "elsewhere@127.0.0.1"

    :erlang.binary_to_term(
      <<131, 90, 2::16, 119, byte_size(node), node::binary, 1::32, 1::32, 2::32>>
    )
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
  The processes of the signals that depend on `signal`, in their sequence,
  from the state of its process.
  """
  @spec dependents(Web.AbortSignal.t()) :: [pid()]
  def dependents(signal) do
    case LazyProcess.state(signal) do
      nil -> []
      state -> for {pid, _key} <- :gb_trees.values(state.dependents), do: pid
    end
  end

  @doc """
  Stops the process of `signal` with `reason`, when an operation started it.
  """
  @spec exit_process(Web.AbortSignal.t(), term()) :: :ok
  def exit_process(signal, reason \\ :kill) do
    Poll.eventually(fn -> LazyProcess.whereis(signal) != nil end,
      message: "the signal has no process"
    )

    true = Process.exit(LazyProcess.whereis(signal), reason)
    :ok
  end

  @doc """
  Starts a process with the role of the process of `signal`, with a link.
  It answers the keep of each operation. `fun` gets each other call, and
  gives the answer, or `:stop`: the process then stops with the reason
  `:normal` before the answer.
  """
  @spec fake_process(Web.AbortSignal.t(), (term() -> term() | :stop)) :: pid()
  def fake_process(signal, fun) do
    register_process(signal, fn -> fake_loop(fun) end)
  end

  @doc """
  Starts a process that runs `fun`, with a link, as the process of `signal`
  in the registry.
  """
  @spec register_process(Web.AbortSignal.t(), (-> term())) :: pid()
  def register_process(%Web.AbortSignal{ref: ref}, fun) do
    test = self()

    pid =
      spawn_link(fn ->
        key = {Web.AbortSignal, ref}
        {:ok, _registry} = Registry.register(LazyStream.registry(), key, nil)
        send(test, {:registered, self()})
        fun.()
      end)

    receive do
      {:registered, ^pid} -> pid
    end
  end

  @doc """
  A signal that is not aborted at a first read, and that aborts in the add
  of an abort algorithm, before the answer `reply` of its process.
  """
  @spec aborts_in_add(:ok | :aborted) :: Web.AbortSignal.t()
  def aborts_in_add(reply) do
    %{signal: signal, key: key} = Web.AbortController.new()

    _pid =
      fake_process(signal, fn {:add_algorithm, _algorithm, _owner, _token} ->
        {:ok, _process} = AbortStore.abort(signal.ref, key, :late, self())
        reply
      end)

    signal
  end

  defp fake_loop(fun) do
    receive do
      {:"$gen_call", from, {:keep, _keeper, _token}} ->
        GenServer.reply(from, :ok)
        fake_loop(fun)

      {:"$gen_call", from, request} ->
        case fun.(request) do
          :stop ->
            :ok

          reply ->
            GenServer.reply(from, reply)
            fake_loop(fun)
        end

      _message ->
        fake_loop(fun)
    end
  end
end
