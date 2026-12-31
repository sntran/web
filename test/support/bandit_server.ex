defmodule Web.Test.BanditServer do
  @moduledoc false

  # Starts Bandit for a test.
  #
  # A ThousandIsland acceptor starts after its server: it asks the listener
  # for the socket (the call `acceptor_info`), and then it waits for a
  # connection. A server that stops in that time stops its listener first:
  # the call of the acceptor fails, and the log gets a crash report
  # ("Task ... terminating"). Thus:
  #
  #   * The server has one acceptor (100 is the default of ThousandIsland):
  #     fewer processes start and stop. The option `:num_acceptors` of
  #     `:thousand_island_options` sets a different number.
  #   * `start_link/1` returns only when each acceptor of the server waits
  #     for a connection: each acceptor sent the telemetry event
  #     `[:thousand_island, :acceptor, :start]`, which comes after its call
  #     `acceptor_info`.
  #
  # The server listens on 127.0.0.1, not on each address of the machine.
  # The option `:ip` sets a different address, for example the IPv6
  # loopback address. Bandit gives it to the listener of ThousandIsland.

  @event [:thousand_island, :acceptor, :start]

  @doc """
  The child specification of `start_link/1`, for `start_supervised/2`.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(options) do
    %{Bandit.child_spec(options) | start: {__MODULE__, :start_link, [options]}}
  end

  @doc """
  Starts Bandit with `options`, linked to the caller, and returns when each
  acceptor waits for a connection. The server listens on 127.0.0.1 when
  `options` has no `:ip`. The result is the result of `Bandit.start_link/1`.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(options) do
    options = Keyword.put_new(options, :ip, {127, 0, 0, 1})
    island = Keyword.get(options, :thousand_island_options, [])
    acceptors = Keyword.get(island, :num_acceptors, 1)
    island = Keyword.put(island, :num_acceptors, acceptors)
    options = Keyword.put(options, :thousand_island_options, island)

    # The handler sends the event of each acceptor of each server to the
    # alias. After `unalias/1`, no event comes: the caller has no message.
    tag = Process.alias()
    id = {__MODULE__, tag}
    :ok = :telemetry.attach(id, @event, &__MODULE__.started/4, tag)

    try do
      with {:ok, server} <- Bandit.start_link(options) do
        Enum.each(acceptor_pids(server), &await_start(tag, &1))
        {:ok, server}
      end
    after
      :telemetry.detach(id)
      Process.unalias(tag)
      flush(tag)
    end
  end

  @doc """
  Starts a server under the supervisor of the test, and returns its id and its
  port. The server listens on a free port. See `Web.Test.CowboyServer.serve/2`.
  """
  @spec serve({module(), term()}, keyword()) :: {term(), :inet.port_number()}
  def serve(plug, options \\ []) do
    id = {__MODULE__, make_ref()}
    spec = child_spec([plug: plug, port: 0, startup_log: false] ++ options)
    server = ExUnit.Callbacks.start_supervised!(%{spec | id: id})
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    {id, port}
  end

  @doc false
  # The handler of the telemetry event: it runs in the acceptor.
  def started(_event, _measurements, _metadata, tag), do: send(tag, {tag, self()})

  # The acceptors of the server: the pool of acceptors has a supervisor for
  # each acceptor.
  defp acceptor_pids(server) do
    for {:acceptor_pool_supervisor, pool, _type, _modules} <- Supervisor.which_children(server),
        {_id, supervisor, _type, _modules} <- Supervisor.which_children(pool),
        {:acceptor, acceptor, _type, _modules} <- Supervisor.which_children(supervisor),
        do: acceptor
  end

  defp await_start(tag, acceptor) do
    receive do
      {^tag, ^acceptor} -> :ok
    after
      5_000 -> raise "the acceptor #{inspect(acceptor)} did not start"
    end
  end

  # The events of the acceptors of other servers.
  defp flush(tag) do
    receive do
      {^tag, _acceptor} -> flush(tag)
    after
      0 -> :ok
    end
  end
end
