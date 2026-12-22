defmodule Web.Socket.Transport do
  @moduledoc false

  # The TCP and TLS client of the library. `Web.Socket` (`Web.connect/2`)
  # and the HTTP client of `Web.fetch/2` open and use their sockets with
  # these functions. This module and `Web.Socket.TLS` are
  # the one place of the library that looks up a name, connects, does the
  # TLS handshake, and calls `:gen_tcp`, `:ssl`, and `:inet` for a client
  # socket.
  #
  # The module is a set of functions on a socket of `:gen_tcp` or of `:ssl`.
  # It has no process and no state: the process that calls a function owns
  # the socket. Each function gives the reason of Erlang/OTP for an error.
  #
  # ## The connect
  #
  # `connect/3` connects to an IP address, or to a name:
  #
  #   * the module looks up the IPv4 addresses of a name, and connects to
  #     each address in sequence, as `:gen_tcp.connect/4` does. A connect
  #     that fails with an error of the system goes to the next address;
  #     the time limit, and a failure of the TLS handshake (`:closed` or a
  #     tuple) stop.
  #   * when the name has no IPv4 address, or no IPv4 address accepts the
  #     connection, the module looks up the IPv6 addresses of the name, and
  #     connects to each one in sequence. `:gen_tcp.connect/4` does not do
  #     this step.
  #   * one time limit is for the look-ups and the connects, with the TLS
  #     handshake. Erlang/OTP uses the time for a look-up only with the
  #     look-up method `dns`, and a look-up that does not complete in the
  #     time gives `:nxdomain`.
  #   * when each connect fails, the error is the error of the last connect
  #     to an IPv4 address. A name with no IPv4 address gives the error of
  #     the last connect to an IPv6 address, or the error of the look-up.
  #
  # `:gen_tcp` looks up the name itself when the system or the options
  # select a family, a module, or a local address: see `lookup?/1`.
  #
  # ## The socket options
  #
  # A socket is binary, raw, and passive: no option changes this. It has
  # two more options, unless the caller gives them:
  #
  #   * `buffer: 65_536`: a message of the socket has 64 KiB at most. The
  #     default buffer of `:gen_tcp` gives messages of approximately 9 KiB:
  #     a read of 64 MiB on a `Web.connect/2` socket gave 426 MiB/s with
  #     the default, and 1466 MiB/s with this buffer.
  #   * `nodelay: true`: the socket sends each write at once. Without the
  #     option, a write waits for the acknowledgement of the write before
  #     it (the algorithm of Nagle), and the peer can hold that
  #     acknowledgement for 40 ms. Two writes and then a read are frequent:
  #     the head and the body of a request, each part of a stream body, or
  #     the last message of the TLS handshake and then the first data. Two
  #     writes and one read on a `Web.connect/2` socket took 44 ms without
  #     the option, and 0.2 ms with it.
  #
  # ## The time limits
  #
  # The connect has the time of the setting `config :web, connect_timeout`
  # (see `Web.Application.connect_timeout/0`), and the TLS handshake of
  # `upgrade/3` has 5 seconds. A caller can give a different time.
  #
  # A send has no time limit, unless the caller gives the option
  # `:send_timeout` to `connect/3`. The socket then has the options
  # `send_timeout` and `send_timeout_close: true` of `:gen_tcp`, also under
  # TLS: a send that the peer does not take in the time gives
  # `{:error, :timeout}`, and the socket closes. The HTTP client gives the
  # setting `config :web, send_timeout` (see
  # `Web.Application.send_timeout/0`). A socket of `Web.connect/2` has no
  # limit: a peer that reads slowly is normal for a stream of bytes, and the
  # worker of its writable stream sends the bytes, not the process of the
  # socket.

  alias Web.Internal.Address
  alias Web.Socket.TLS

  # The time for the TLS handshake of `upgrade/3`.
  @handshake_timeout 5_000
  @defaults [buffer: 65_536, nodelay: true]
  @socket_options [mode: :binary, packet: :raw, active: false]

  @type socket :: :gen_tcp.socket() | :ssl.sslsocket()

  @typedoc """
  The times of a connect, as times of `Web.Performance.now/0`: the look-up
  of the name, the connect that gave the socket, and the start of the TLS
  handshake (0.0 with no TLS). With no look-up of the module, the times of
  the look-up are the start of the connect. `:ssl` connects and does the
  handshake in one call, thus the handshake starts at the start of the
  connect.
  """
  @type times :: %{
          lookup_start: float(),
          lookup_end: float(),
          connect_start: float(),
          connect_end: float(),
          secure_start: float()
        }

  defguardp is_tls(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket

  @doc """
  Opens a connection to a host: a name, the text of an IP address (an IPv6
  address can have the brackets of a URL), or an address tuple. The
  options:

    * `:tls` - `true` for a TLS connection. The default is `false`;
    * `:host` - the host of the connection for TLS, when the first
      argument is one address of it. The default is the first argument;
    * `:server_name`, `:alpn`, and `:tls_options` - the TLS options of the
      caller: see `Web.Socket.TLS.options/2`;
    * `:tcp_options` - options of `:gen_tcp` of the caller. They come
      first in the options of the connect, as `:gen_tcp` needs for the
      option `:inet_backend`. With TLS, a TLS option replaces the same
      option of them;
    * `:timeout` - the time for the look-ups and the connects, in
      milliseconds. The default is the setting `:connect_timeout`;
    * `:send_timeout` - the time limit of each send, in milliseconds, or
      `:infinity`. The default is no limit. A `send_timeout` in
      `:tcp_options` or `:tls_options` comes first;
    * `:connect_fun` and `:ssl_connect_fun` - a function in the place of
      `:gen_tcp.connect/4` and of `:ssl.connect/4`, for the tests of the
      library. The function gets a name as `:gen_tcp.connect/4` does: the
      module does no look-up.
  """
  @spec connect(String.t() | :inet.ip_address(), :inet.port_number(), keyword()) ::
          {:ok, socket(), times()} | {:error, term()}
  def connect(host, port, options \\ []) do
    timeout = Keyword.get_lazy(options, :timeout, &Web.Application.connect_timeout/0)

    with {:ok, plan} <- plan(host, port, options), do: connect_plan(host, plan, timeout)
  end

  defp connect_plan(host, plan, timeout) do
    case address(host) do
      {:ok, address} ->
        connect_each([address], plan, timeout, :infinity, nil)

      :error ->
        if lookup?(plan),
          do: connect_name(String.to_charlist(host), plan, timeout),
          else: connect_each([String.to_charlist(host)], plan, timeout, :infinity, nil)
    end
  end

  # The connect function and its options. A connect function of a test
  # does the look-up, as the function of Erlang/OTP does.
  defp plan(host, port, options) do
    tcp_options = Keyword.get(options, :tcp_options, [])

    if Keyword.get(options, :tls, false) do
      host = Keyword.get_lazy(options, :host, fn -> text(host) end)

      with {:ok, tls_options} <- tls_options(host, options) do
        {:ok,
         %{
           port: port,
           secure?: true,
           test?: Keyword.has_key?(options, :ssl_connect_fun),
           connect: Keyword.get(options, :ssl_connect_fun, &:ssl.connect/4),
           options: put_defaults(Keyword.merge(tcp_options, tls_options), send_options(options))
         }}
      end
    else
      {:ok,
       %{
         port: port,
         secure?: false,
         test?: Keyword.has_key?(options, :connect_fun),
         connect: Keyword.get(options, :connect_fun, &:gen_tcp.connect/4),
         options: put_defaults(tcp_options ++ @socket_options, send_options(options))
       }}
    end
  end

  # The TLS options. `Web.Socket.TLS.options/2` raises an `ArgumentError`
  # for an option that the library refuses, and for a setting
  # `:tls_options` that is not a keyword list. The error is the error of
  # the connect: the caller gets it, and the process that connects does
  # not stop with a crash report. For example, the promise of
  # `Web.fetch/2` rejects with the error as its cause.
  defp tls_options(host, options) do
    {:ok, TLS.options(host, options)}
  rescue
    error in ArgumentError -> {:error, error}
  end

  # The buffer and `nodelay` of the module, and the options of the time
  # limit of a send, when the caller does not give them. The options of
  # the caller stay first.
  defp put_defaults(options, send_options) do
    defaults = @defaults ++ send_options
    options ++ Enum.reject(defaults, fn {key, _value} -> List.keymember?(options, key, 0) end)
  end

  defp send_options(options) do
    case Keyword.fetch(options, :send_timeout) do
      {:ok, timeout} -> [send_timeout: timeout, send_timeout_close: true]
      :error -> []
    end
  end

  defp address(host) when is_tuple(host), do: {:ok, host}
  defp address(host), do: Address.ip(host)

  defp text(host) when is_tuple(host), do: host |> :inet.ntoa() |> List.to_string()
  defp text(host), do: host

  # The look-up of the module gives the addresses of `:gen_tcp` when the
  # system and the options select the defaults: the back end `inet` of
  # `:gen_tcp`, and the module `inet_tcp`. An option of the family, of the
  # module, or of the local address can change them: then `:gen_tcp` looks
  # up the name itself.
  defp lookup?(%{test?: true}), do: false

  defp lookup?(plan) do
    Application.get_env(:kernel, :inet_backend, :inet) == :inet and
      Keyword.get(:inet.get_rc(), :tcp, :inet_tcp) == :inet_tcp and
      not Enum.any?(plan.options, &family_option?/1)
  end

  defp family_option?({key, _value}), do: key in [:tcp_module, :ip, :ifaddr, :inet_backend]
  defp family_option?(option), do: option in [:inet, :inet6, :local]

  # The IPv4 addresses of the name, and then its IPv6 addresses.
  defp connect_name(name, plan, timeout) do
    deadline = deadline(timeout)

    case lookup(name, :inet, deadline) do
      {:ok, addresses, times} ->
        case connect_each(addresses, plan, timeout, deadline, times) do
          {:error, reason} = error when is_atom(reason) and reason not in [:timeout, :closed] ->
            connect_inet6(name, plan, timeout, deadline, error, error)

          result ->
            result
        end

      error ->
        connect_inet6(name, plan, timeout, deadline, error, nil)
    end
  end

  # `fallback` is the error with no IPv6 address, and `preferred` is the
  # error of a connect to an IPv4 address: it is the error also when each
  # connect to an IPv6 address fails. After the time limit, the module
  # does not look up the IPv6 addresses.
  defp connect_inet6(name, plan, timeout, deadline, fallback, preferred) do
    with false <- remaining(:infinity, deadline) == 0,
         {:ok, addresses, times} <- lookup(name, :inet6, deadline) do
      addresses |> connect_each(plan, timeout, deadline, times) |> prefer(preferred)
    else
      _no_time_or_no_address -> fallback
    end
  end

  defp prefer({:error, _reason}, {:error, _ipv4} = preferred), do: preferred
  defp prefer(result, _preferred), do: result

  defp lookup(name, family, deadline) do
    start = now()

    case :inet.getaddrs(name, family, remaining(:infinity, deadline)) do
      {:ok, addresses} ->
        case Enum.reject(addresses, &mapped?/1) do
          [] -> {:error, :nxdomain}
          addresses -> {:ok, addresses, {start, now()}}
        end

      # `:gen_tcp.connect/4` exits for a name that is not valid.
      {:error, :einval} ->
        exit(:badarg)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # An IPv6 address of the form `::ffff:a.b.c.d` is an IPv4 address: the
  # look-up of the IPv4 addresses gave it before.
  defp mapped?({0, 0, 0, 0, 0, 0xFFFF, _high, _low}), do: true
  defp mapped?(_address), do: false

  # The connects to the addresses, in sequence. The start of the
  # connection is the time of the last try. With no time, the module
  # starts no connect: a connect with a time limit of 0 can pass or fail
  # on the local machine, and the result must not change from run to run.
  defp connect_each(addresses, plan, timeout, deadline, lookup) do
    case remaining(timeout, deadline) do
      0 -> {:error, :timeout}
      time -> connect_each(addresses, plan, timeout, deadline, lookup, time)
    end
  end

  defp connect_each([address | rest], plan, timeout, deadline, lookup, time) do
    connect_start = now()
    options = if plan.secure?, do: TLS.for_peer(plan.options, address), else: plan.options

    case plan.connect.(address, plan.port, options, time) do
      {:ok, socket} ->
        connect_end = now()
        {lookup_start, lookup_end} = lookup || {connect_start, connect_start}

        {:ok, socket,
         %{
           lookup_start: lookup_start,
           lookup_end: lookup_end,
           connect_start: connect_start,
           connect_end: connect_end,
           secure_start: if(plan.secure?, do: connect_start, else: 0.0)
         }}

      {:error, reason}
      when rest != [] and is_atom(reason) and reason not in [:timeout, :closed] ->
        connect_each(rest, plan, timeout, deadline, lookup)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp deadline(:infinity), do: :infinity
  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  # The time that stays. With no deadline, a step has the time of the
  # caller.
  defp remaining(timeout, :infinity), do: timeout
  defp remaining(_timeout, deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp now, do: Web.Performance.now()

  @doc """
  Starts TLS on an open TCP socket, as `startTls()`, or in a tunnel
  through a proxy. `host` is the host of the connection. The options are
  `:server_name`, `:alpn`, and `:tls_options` (see
  `Web.Socket.TLS.options/2`), and `:timeout`: the time for the handshake
  in milliseconds, 5 seconds by default. The check of the certificate is
  against the host, also through a proxy: see `Web.Socket.TLS.for_socket/1`.
  """
  @spec upgrade(:gen_tcp.socket(), String.t(), keyword()) ::
          {:ok, :ssl.sslsocket()} | {:error, term()}
  def upgrade(socket, host, options \\ []) do
    timeout = Keyword.get(options, :timeout, @handshake_timeout)

    with {:ok, tls_options} <- tls_options(host, options),
         do: :ssl.connect(socket, TLS.for_socket(tls_options), timeout)
  end

  @doc "Tells if the socket is a TLS socket."
  @spec tls?(term()) :: boolean()
  def tls?(socket), do: is_tls(socket)

  @doc "Sends the bytes."
  @spec send(socket(), iodata()) :: :ok | {:error, term()}
  def send(socket, data) when is_tls(socket), do: :ssl.send(socket, data)
  def send(socket, data), do: :gen_tcp.send(socket, data)

  @doc """
  Receives bytes from a socket in the passive mode: `length` bytes, or the
  bytes that are available when `length` is 0.
  """
  @spec recv(socket(), non_neg_integer(), timeout()) :: {:ok, binary()} | {:error, term()}
  def recv(socket, length, timeout \\ :infinity)
  def recv(socket, length, timeout) when is_tls(socket), do: :ssl.recv(socket, length, timeout)
  def recv(socket, length, timeout), do: :gen_tcp.recv(socket, length, timeout)

  @doc """
  Sets options of the socket. `active: :once` asks the socket for its next
  message: `{:tcp, socket, data}`, `{:tcp_closed, socket}`, or
  `{:tcp_error, socket, reason}`, and for a TLS socket `{:ssl, socket,
  data}`, `{:ssl_closed, socket}`, or `{:ssl_error, socket, reason}`.
  """
  @spec setopts(socket(), keyword()) :: :ok | {:error, term()}
  def setopts(socket, options) when is_tls(socket), do: :ssl.setopts(socket, options)
  def setopts(socket, options), do: :inet.setopts(socket, options)

  @doc "Gets options of the socket."
  @spec getopts(socket(), [atom()]) :: {:ok, keyword()} | {:error, term()}
  def getopts(socket, names) when is_tls(socket), do: :ssl.getopts(socket, names)
  def getopts(socket, names), do: :inet.getopts(socket, names)

  @doc "Closes one direction of the connection: `:write` sends the end of the data."
  @spec shutdown(socket(), :read | :write | :read_write) :: :ok | {:error, term()}
  def shutdown(socket, how) when is_tls(socket), do: :ssl.shutdown(socket, how)
  def shutdown(socket, how), do: :gen_tcp.shutdown(socket, how)

  @doc """
  Gives the socket to another process, with its messages in the mailbox of
  this process. `:gen_tcp` moves the messages. `:ssl` does not: the
  function moves them. A message of an error or of a close of a TLS socket
  stops the change with that error. A socket that gives its next message
  (`active: :once`) gives it to the new process.

  With the mode `:passive`, the caller knows that the socket is passive
  from its connect: the mailbox has no message of it, and the function
  does not ask a TLS socket for its mode.
  """
  @spec controlling_process(socket(), pid(), :passive | :any) :: :ok | {:error, term()}
  def controlling_process(socket, pid, mode \\ :any)

  def controlling_process(socket, pid, :passive) when is_tls(socket),
    do: :ssl.controlling_process(socket, pid)

  def controlling_process(socket, pid, :any) when is_tls(socket) do
    with {:ok, [active: active]} <- :ssl.getopts(socket, [:active]),
         :ok <- if(active == false, do: :ok, else: :ssl.setopts(socket, active: false)),
         :ok <- forward(socket, pid),
         :ok <- :ssl.controlling_process(socket, pid) do
      if active == :once, do: :ssl.setopts(socket, active: :once), else: :ok
    end
  end

  def controlling_process(socket, pid, _mode), do: :gen_tcp.controlling_process(socket, pid)

  defp forward(socket, pid) do
    receive do
      {:ssl, ^socket, _data} = message ->
        Kernel.send(pid, message)
        forward(socket, pid)

      {:ssl_error, ^socket, reason} ->
        {:error, reason}

      {:ssl_closed, ^socket} ->
        {:error, :closed}
    after
      0 -> :ok
    end
  end

  @doc """
  Closes the socket.

  A TLS socket sends its close alert and then closes: the function does not
  wait for the close alert of the peer. `:ssl.close/1` only waits 5 seconds
  for a peer that does not answer the close, for example an HTTP/2 server
  after its GOAWAY frame. `:ssl.shutdown/2` of the two directions sends the
  alert, and `:ssl.close/1` after it does not wait.

  The socket is passive before the shutdown. An active socket can tell its
  owner the close of the shutdown (`{:ssl_closed, socket}`) before
  `:ssl.close/1`: thus the close leaves no message of the socket, as
  `:ssl.close/1` only.
  """
  @spec close(socket()) :: :ok | {:error, term()}
  def close(socket) when is_tls(socket) do
    _passive = :ssl.setopts(socket, active: false)
    _closed = :ssl.shutdown(socket, :read_write)
    :ssl.close(socket)
  end

  def close(socket), do: :gen_tcp.close(socket)

  @doc "The local address and port of the socket."
  @spec sockname(socket()) :: {:ok, {:inet.ip_address(), :inet.port_number()}} | {:error, term()}
  def sockname(socket) when is_tls(socket), do: :ssl.sockname(socket)
  def sockname(socket), do: :inet.sockname(socket)

  @doc "The address and port of the peer of the socket."
  @spec peername(socket()) :: {:ok, {:inet.ip_address(), :inet.port_number()}} | {:error, term()}
  def peername(socket) when is_tls(socket), do: :ssl.peername(socket)
  def peername(socket), do: :inet.peername(socket)

  @doc """
  The TLS handshake of a server, on a socket of `:ssl.transport_accept/1`.
  The socket stays passive.
  """
  @spec handshake(:ssl.sslsocket(), timeout()) :: {:ok, :ssl.sslsocket()} | {:error, term()}
  def handshake(socket, timeout), do: :ssl.handshake(socket, timeout)

  @doc """
  The protocol that the Application-Layer Protocol Negotiation of the TLS
  handshake selected, or `nil`: a TCP socket, a server that selected no
  protocol, or a closed socket.
  """
  @spec alpn(socket()) :: String.t() | nil
  def alpn(socket) when is_tls(socket) do
    case :ssl.negotiated_protocol(socket) do
      {:ok, protocol} -> protocol
      {:error, _not_negotiated} -> nil
    end
  end

  def alpn(_socket), do: nil
end
