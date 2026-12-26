defmodule Web.Internal.Listener do
  @moduledoc false

  # The TCP and TLS listener of `Web.child_spec/1`, for the callback
  # `connect/2` of a handler. See `tla/ServerListener.tla`.
  #
  # The listener is a supervisor with these children, in this order:
  #
  #   * the supervisor of the connections. Each connection has a process:
  #     see `Web.Internal.Listener.Connection`;
  #   * the owner of the listen socket: see `Web.Internal.Listener.Socket`;
  #   * the acceptors: see `Web.Internal.Listener.Acceptor`.
  #
  # A supervisor stops its children in the reverse order. Thus the acceptors
  # stop first, then the listen socket closes, and then the processes of the
  # connections stop: each socket closes with its process. With the strategy
  # `:rest_for_one`, a new listen socket gets new acceptors.

  use Supervisor

  alias Web.Internal.Listener.Acceptor
  alias Web.Internal.Listener.Socket
  alias Web.Socket.Transport

  @options [:handler, :port, :hostname, :tls, :acceptors, :allow_half_open, :name]

  @doc """
  Validates the options of `Web.child_spec/1`. Raises `ArgumentError` for
  an option that is not valid.
  """
  @spec options!(keyword()) :: map()
  def options!(options) when is_list(options) do
    unless Keyword.keyword?(options), do: invalid!(options)

    case Keyword.keys(options) -- @options do
      [] -> :ok
      unknown -> raise ArgumentError, "Unknown options of Web.child_spec/1: #{inspect(unknown)}."
    end

    %{
      handler: handler!(Keyword.get(options, :handler)),
      port: port!(Keyword.get(options, :port)),
      hostname: hostname!(Keyword.get(options, :hostname, "0.0.0.0")),
      tls: tls!(Keyword.get(options, :tls)),
      acceptors: acceptors!(Keyword.get(options, :acceptors, 10)),
      allow_half_open: boolean!(:allow_half_open, Keyword.get(options, :allow_half_open, false)),
      name: Keyword.get(options, :name)
    }
  end

  def options!(options), do: invalid!(options)

  defp invalid!(options) do
    raise ArgumentError,
          "The options of Web.child_spec/1 must be a keyword list, got: #{inspect(options)}."
  end

  defp handler!(handler) when is_atom(handler) and handler != nil do
    if Code.ensure_loaded?(handler) and function_exported?(handler, :connect, 2),
      do: handler,
      else: handler_error!(handler)
  end

  defp handler!(handler), do: handler_error!(handler)

  defp handler_error!(handler) do
    raise ArgumentError,
          "The option :handler of Web.child_spec/1 must be a module with the callback " <>
            "connect/2, got: #{inspect(handler)}."
  end

  defp port!(port) when is_integer(port) and port in 0..65_535, do: port

  defp port!(port) do
    raise ArgumentError,
          "The option :port of Web.child_spec/1 must be an integer from 0 to 65535, " <>
            "got: #{inspect(port)}."
  end

  defp hostname!(hostname) when is_binary(hostname), do: hostname

  defp hostname!(hostname) do
    raise ArgumentError,
          "The option :hostname of Web.child_spec/1 must be a string, got: #{inspect(hostname)}."
  end

  defp tls!(nil), do: nil

  defp tls!(tls) when is_list(tls) do
    if Keyword.keyword?(tls), do: tls, else: tls_error!(tls)
  end

  defp tls!(tls), do: tls_error!(tls)

  defp tls_error!(tls) do
    raise ArgumentError,
          "The option :tls of Web.child_spec/1 must be a keyword list of options of :ssl, " <>
            "got: #{inspect(tls)}."
  end

  defp acceptors!(count) when is_integer(count) and count > 0, do: count

  defp acceptors!(count) do
    raise ArgumentError,
          "The option :acceptors of Web.child_spec/1 must be a positive integer, " <>
            "got: #{inspect(count)}."
  end

  defp boolean!(_name, value) when is_boolean(value), do: value

  defp boolean!(name, value) do
    raise ArgumentError,
          "The option #{inspect(name)} of Web.child_spec/1 must be a boolean, " <>
            "got: #{inspect(value)}."
  end

  @doc """
  Starts the listener with the options of `options!/1`.
  """
  @spec start_link(map()) :: Supervisor.on_start()
  def start_link(%{name: nil} = options), do: Supervisor.start_link(__MODULE__, options)
  def start_link(options), do: Supervisor.start_link(__MODULE__, options, name: options.name)

  @impl true
  def init(options) do
    listener = self()

    acceptors =
      for index <- 1..options.acceptors do
        Supervisor.child_spec({Acceptor, {listener, options}}, id: {Acceptor, index})
      end

    children = [{DynamicSupervisor, strategy: :one_for_one}, {Socket, options} | acceptors]
    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc """
  The supervisor of the connections, and the listen socket. An acceptor
  calls this function after its start.
  """
  @spec parts(pid()) :: {pid(), Transport.socket()}
  def parts(listener) do
    children = Supervisor.which_children(listener)

    {DynamicSupervisor, connections, _type, _modules} =
      List.keyfind(children, DynamicSupervisor, 0)

    {Socket, owner, _type, _modules} = List.keyfind(children, Socket, 0)
    {connections, Socket.socket(owner)}
  end

  @doc """
  The local address and port of the listen socket. A listener of the port
  0 gets a free port.
  """
  @spec sockname(pid() | atom()) :: {:ok, {:inet.ip_address(), :inet.port_number()}}
  def sockname(listener) do
    {_connections, socket} = listener |> GenServer.whereis() |> parts()
    Transport.sockname(socket)
  end
end

defmodule Web.Internal.Listener.Socket do
  @moduledoc false

  # The owner of the listen socket. The listen socket closes when this
  # process stops.

  use GenServer

  @doc false
  def start_link(options), do: GenServer.start_link(__MODULE__, options)

  @doc """
  The listen socket.
  """
  def socket(owner), do: GenServer.call(owner, :socket)

  @impl true
  def init(options) do
    with {:ok, address} <- address(options.hostname),
         {:ok, socket} <- listen(options, address) do
      {:ok, socket}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:socket, _from, socket), do: {:reply, socket, socket}

  # An IP address, or the first address of a name: IPv4 first.
  defp address(hostname) do
    name = String.to_charlist(hostname)

    with {:error, _not_an_address} <- :inet.parse_strict_address(name),
         {:error, _no_ipv4} <- :inet.getaddr(name, :inet) do
      :inet.getaddr(name, :inet6)
    end
  end

  defp listen(options, address) do
    socket_options =
      [:binary, active: false, packet: :raw, reuseaddr: true, backlog: 1024, ip: address] ++
        family(address)

    case options.tls do
      nil -> :gen_tcp.listen(options.port, socket_options)
      tls -> :ssl.listen(options.port, socket_options ++ tls)
    end
  end

  defp family(address) when tuple_size(address) == 8, do: [:inet6]
  defp family(_address), do: [:inet]
end

defmodule Web.Internal.Listener.Acceptor do
  @moduledoc false

  # An acceptor of the listener. It accepts a connection, starts the
  # process of the connection, and gives the transport to it. When the give
  # fails, the acceptor closes the transport: the process of the connection
  # stopped. See `tla/ServerListener.tla`.

  use Task, restart: :permanent

  alias Web.Internal.Listener
  alias Web.Internal.Listener.Connection
  alias Web.Socket.Transport

  @doc false
  def start_link({listener, options}), do: Task.start_link(__MODULE__, :run, [listener, options])

  @doc false
  def run(listener, options) do
    {connections, socket} = Listener.parts(listener)
    accept(socket, connections, options)
  end

  @doc """
  Accepts the connections of `socket`. When the listen socket closes, the
  acceptor stops: the listener stops, or it has a new listen socket. Each
  other error stops the acceptor with that error, and the supervisor
  starts it again.
  """
  @spec accept(Transport.socket(), pid(), map()) :: no_return()
  def accept(socket, connections, options) do
    case accept_transport(socket, options) do
      {:ok, transport} ->
        {:ok, pid} = DynamicSupervisor.start_child(connections, {Connection, {self(), options}})
        give(transport, pid)
        accept(socket, connections, options)

      {:error, :closed} ->
        exit({:shutdown, :closed})

      {:error, reason} ->
        exit(reason)
    end
  end

  defp accept_transport(socket, %{tls: nil}), do: :gen_tcp.accept(socket)
  defp accept_transport(socket, _options), do: :ssl.transport_accept(socket)

  @doc """
  Gives `transport` to the process of a connection. When the process
  stopped, the give fails, and the function closes `transport`: Erlang/OTP
  does not close it. The transport is passive: a socket of
  `:ssl.transport_accept/1` cannot give its options before the handshake.
  """
  @spec give(Transport.socket(), pid()) :: :ok | {:error, term()}
  def give(transport, pid) do
    case Transport.controlling_process(transport, pid, :passive) do
      :ok ->
        send(pid, {Connection, :go, self(), transport})
        :ok

      {:error, _reason} ->
        Transport.close(transport)
    end
  end
end

defmodule Web.Internal.Listener.Connection do
  @moduledoc false

  # The process of a connection. It waits for the transport from the
  # acceptor, makes a `Web.Socket` with it, and calls `connect/2` of the
  # handler after `opened`. Then it waits for `closed`, or for a failure of
  # the handler: a failure goes to the report of an exception. The process
  # then closes the socket, and waits for the promises of the event of the
  # handler: see `Web.Internal.Lifetime`. The socket also closes when this
  # process stops, because this process holds it. See
  # `tla/ServerListener.tla`.

  use Task, restart: :temporary

  alias Web.ExtendableEvent
  alias Web.Internal.Lifetime
  alias Web.Internal.Report
  alias Web.Promise

  @doc false
  def start_link({acceptor, options}),
    do: Task.start_link(__MODULE__, :run, [acceptor, options])

  @doc false
  def run(acceptor, options) do
    monitor = Process.monitor(acceptor)

    receive do
      {__MODULE__, :go, ^acceptor, transport} ->
        Process.demonitor(monitor, [:flush])
        serve(transport, options)

      # The acceptor stopped before it gave the transport: no transport
      # comes.
      {:DOWN, ^monitor, :process, _pid, _reason} ->
        :ok
    end
  end

  defp serve(transport, options) do
    socket = Web.Socket.__accept__(transport, %{allow_half_open: options.allow_half_open})

    case Promise.wait(socket.opened) do
      {:fulfilled, info} -> call(options.handler, socket, info)
      {:rejected, _reason} -> :ok
    end
  end

  defp call(handler, socket, info) do
    keeper = Lifetime.start()
    event = ExtendableEvent.__create__("connect", info, keeper)

    result =
      try do
        {:returned, handler.connect(socket, event)}
      catch
        kind, reason -> {:failure, kind, reason, __STACKTRACE__}
      end

    case wait(result, socket) do
      {:failure, kind, reason, stacktrace} ->
        Report.exception(kind, reason, stacktrace, "connect/2 of #{inspect(handler)} failed")

      :closed ->
        :ok
    end

    # The promises of the event can keep this process: the socket does not
    # wait for its stop.
    _closed = Web.Socket.close(socket)
    Lifetime.finish(keeper)
  end

  # Waits for `closed`, and for the promise of the handler. When `closed`
  # comes first, the connection ends: a later failure of the promise has no
  # report.
  defp wait({:failure, _kind, _reason, _stacktrace} = failure, _socket), do: failure

  defp wait({:returned, %Promise{state: {status, _value} = outcome}}, socket)
       when status in [:fulfilled, :rejected],
       do: settled(outcome, Promise.__subscribe__(socket.closed))

  defp wait({:returned, %Promise{} = promise}, socket) do
    closed = Promise.__subscribe__(socket.closed)
    await(closed, Promise.__subscribe__(promise), promise)
  end

  defp wait({:returned, _value}, socket),
    do: await(Promise.__subscribe__(socket.closed), nil, nil)

  defp await(closed, ref, promise) do
    receive do
      {:web_promise, ^ref, outcome} ->
        settled(outcome, closed)

      # The promise stopped: it has the outcome of `Web.Promise.wait/1`.
      {:DOWN, ^ref, :process, _pid, _reason} ->
        promise |> Promise.wait() |> settled(closed)

      {:web_promise, ^closed, _outcome} ->
        :closed

      {:DOWN, ^closed, :process, _pid, _reason} ->
        :closed
    end
  end

  defp settled({:rejected, reason}, _closed), do: {:failure, kind(reason), reason, []}
  defp settled({:fulfilled, _value}, closed), do: await(closed, nil, nil)

  defp kind(reason) when is_exception(reason), do: :error
  defp kind(_reason), do: :throw
end
