defmodule Web.Test.Pools do
  @moduledoc false

  # A pool of a test for an origin, with a size and an idle time: see
  # `Web.Dispatcher.HTTP.Pool.start_link/3`. The name of a pool is its
  # origin. A pool of a different test can have the same origin: after the
  # end of that test, its pool stays for the idle time, and the operating
  # system can give the free port to the server of this test. The server
  # of that pool is gone, thus that pool stops first. The stop has the
  # reason `:normal`: a process that has a link to that pool does not stop.

  alias Web.Dispatcher.HTTP.Pool

  @spec start_link({:http | :https, String.t(), :inet.port_number()}, pos_integer(), timeout()) ::
          {:ok, pid()}
  def start_link(origin, size, idle_timeout) do
    case Pool.start_link(origin, size, idle_timeout) do
      {:ok, pool} ->
        {:ok, pool}

      {:error, {:already_started, other}} ->
        stop(other)
        start_link(origin, size, idle_timeout)
    end
  end

  # The pool can stop by itself before the stop.
  defp stop(pool) do
    GenServer.stop(pool)
  catch
    :exit, _gone -> :ok
  end
end
