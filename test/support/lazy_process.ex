defmodule Web.Test.LazyProcess do
  @moduledoc false

  # The process of an object that has a process only for a use: a governor
  # of `Web.CountingGovernor.new/1`, and a `Web.AbortSignal`.

  alias Web.Internal.LazyStream

  @doc "The process of the object, or `nil` when it has no process now."
  @spec whereis(struct()) :: pid() | nil
  def whereis(%module{ref: ref}), do: LazyStream.whereis({module, ref})

  @doc "The state of the process of the object, or `nil`."
  @spec state(struct()) :: term() | nil
  def state(object) do
    with pid when is_pid(pid) <- whereis(object), do: :sys.get_state(pid)
  catch
    # The process stopped after the look.
    :exit, _reason -> nil
  end

  @doc "Waits until the object has no process."
  @spec await_stop(struct()) :: :ok
  def await_stop(object) do
    with pid when is_pid(pid) <- whereis(object) do
      monitor = Process.monitor(pid)

      receive do
        {:DOWN, ^monitor, :process, ^pid, _reason} -> await_stop(object)
      after
        2_000 -> raise "The process of the object did not stop: #{inspect(:sys.get_state(pid))}"
      end
    end

    :ok
  end
end
