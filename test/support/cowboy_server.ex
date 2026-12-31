defmodule Web.Test.CowboyServer do
  @moduledoc false

  # Starts Cowboy for a test, with the adapter `Plug.Cowboy`. Cowboy runs a
  # plug in a process of the request, and a WebSocket in the process of the
  # connection: Bandit uses one process. See `Web.Test.BanditServer`.

  @doc """
  Starts a server under the supervisor of the test, and returns its id and its
  port. The server listens on 127.0.0.1, on a free port. The options are the
  options of `Plug.Cowboy.child_spec/1`, for example `:scheme` and `:keyfile`.
  """
  @spec serve({module(), term()}, keyword()) :: {term(), :inet.port_number()}
  def serve(plug, options \\ []) do
    ref = {__MODULE__, make_ref()}
    {scheme, options} = Keyword.pop(options, :scheme, :http)

    options =
      [ip: {127, 0, 0, 1}, port: 0, ref: ref, transport_options: [num_acceptors: 1]] ++ options

    spec = Plug.Cowboy.child_spec(scheme: scheme, plug: plug, options: options)
    _server = ExUnit.Callbacks.start_supervised!(%{spec | id: ref})
    {ref, :ranch.get_port(ref)}
  end
end
