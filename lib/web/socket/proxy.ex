defmodule Web.Socket.Proxy do
  @moduledoc false

  # The HTTP proxy of the connections of the library: `Web.fetch/2` of an
  # `http:` or `https:` URL, the shared HTTP/2 connection, and
  # `Web.connect/2`. A proxy is a setting of the user agent: no Standard
  # gives an option for it, and the Fetch Standard forbids the method
  # `CONNECT` in a request. Thus the proxy is the setting
  # `config :web, proxy: ...`, and the library has no public function or
  # option for it.
  #
  # `Web.Dispatcher.HTTP.Conn` and `Web.Socket` call `route/3` and then
  # `connect/4` in the place of
  # `Web.Socket.Transport.connect/3`. The process that connects does the
  # exchange with the proxy, as it does the TLS handshake: the proxy adds no
  # process.
  #
  # ## The setting
  #
  #   * `:system` (the default): the environment variables, as curl, Go,
  #     Deno, and Bun read them: see `system_url/2`. A connection to
  #     `localhost`, to a name that ends in `.localhost`, to 127.0.0.0/8, or
  #     to `::1` never uses a proxy, as in Chrome and Go: see `loopback?/1`.
  #   * `nil`: no proxy.
  #   * a URL: the proxy of each connection.
  #   * a keyword list: `:http`, `:https`, and `:tcp` (`Web.connect/2`)
  #     give the proxy of each kind of connection, and `:no_proxy` gives
  #     the hosts that do not use a proxy.
  #
  # A proxy URL with no scheme has the scheme `http:`, and a URL with no
  # port has the port 80. The library has only the HTTP proxy: a URL with
  # a different scheme makes each connection that needs it fail.
  #
  # Each new connection reads the setting. A connection that is open keeps
  # its path. The parse of a URL or of a list of `no_proxy` is in a cache:
  # see `cached/2`. Thus the check of a connection with no proxy costs a
  # read of the setting, and for `:system` the read of the variables.
  #
  # ## The connections
  #
  #   * A tunnel: the client sends `CONNECT host:port` to the proxy (RFC
  #     9110, section 9.3.6), and a 2xx answer opens the tunnel. Then the
  #     TLS handshake with the host runs in the tunnel. `https:`,
  #     `Web.connect/2`, and `http:` with HTTP/2 use a tunnel.
  #   * A forward connection: `http:` with HTTP/1.1 connects to the proxy,
  #     and each request has the absolute form, with the credentials of the
  #     proxy: see `Web.Dispatcher.HTTP.HTTP1`.
  #
  # The socket reads the answer of the proxy with the option
  # `packet: :http_bin` of `gen_tcp`. The bytes of the host that come after
  # the answer, in the same packet, stay in the socket: the next read gives
  # them.
  #
  # One time limit, the setting `:connect_timeout`, is for the connect to
  # the proxy, the answer to `CONNECT`, and the TLS handshake. The answer
  # also has the limit of a response head, the setting `:headers_timeout`,
  # from the send of `CONNECT`: an interim answer (1xx) or a part of the
  # answer does not start it again. Thus with `connect_timeout: :infinity`,
  # a proxy cannot keep the connection with no answer. The times of the
  # connect include the proxy, and the TLS handshake starts after the
  # answer.
  #
  # ## Errors
  #
  # A failure before the tunnel is open is `{:proxy, reason}`: the reason
  # of the socket for a connect to the proxy that fails, `:timeout` or
  # `:headers_timeout` at the end of a time limit, `{:status, code}`
  # for an answer that is not 2xx, the packet of the parser for an answer
  # that is not HTTP, `{:unsupported_scheme, scheme}`, `:invalid_url`, or
  # `:invalid_setting`. A failure of the TLS handshake in the tunnel has the
  # reason of `:ssl`. No reason has the password of the proxy, and a proxy
  # keeps the header `Proxy-Authorization` in a function: an inspect of it
  # does not show the credentials.

  alias Web.Internal.Address
  alias Web.Internal.Ascii
  alias Web.Socket.Transport

  @typedoc """
  A proxy: its host and its port, and the value of the header
  `Proxy-Authorization` in a function, or `nil` for a proxy with no
  credentials.
  """
  @type t :: %{
          host: String.t(),
          port: :inet.port_number(),
          authorization: (-> String.t()) | nil
        }

  @typedoc "A kind of connection: the scheme of its URL, or `:tcp` for `Web.connect/2`."
  @type kind :: :http | :https | :tcp

  @typedoc "An entry of a `no_proxy` list: see `no_proxy/1`."
  @type entry ::
          {:all, entry_port()}
          | {:name, String.t(), String.t() | nil, entry_port()}
          | {:block, :inet.ip_address(), non_neg_integer(), entry_port()}

  @typep entry_port() :: :inet.port_number() | nil

  defguardp hex?(char) when char in ?0..?9 or char in ?A..?F or char in ?a..?f

  @kinds [:http, :https, :tcp]
  @cache {__MODULE__, :cache}
  # The texts in the cache. A larger cache starts again with no entry.
  @cache_size 16

  @doc """
  The proxy of a connection to the host and the port: `nil` for a direct
  connection, or `{:error, reason}` for a setting that is not correct.
  """
  @spec route(kind(), String.t() | :inet.ip_address(), :inet.port_number()) ::
          t() | nil | {:error, term()}
  def route(kind, host, port),
    do: route(Application.get_env(:web, :proxy, :system), kind, host, port, :os)

  @doc """
  The proxy of a connection for a setting. `env` gives the environment
  variables: `:os` for the variables of the operating system, or a map of
  the names and the values, for the tests.
  """
  @spec route(term(), kind(), String.t() | :inet.ip_address(), :inet.port_number(), :os | map()) ::
          t() | nil | {:error, term()}
  def route(nil, _kind, _host, _port, _env), do: nil

  def route(:system, kind, host, port, env) do
    name = name(host)

    with false <- loopback?(name),
         url when url != nil <- system_url(kind, env),
         false <- no_proxy?(variable(env, "no_proxy", "NO_PROXY"), name, port) do
      proxy(url)
    else
      _direct -> nil
    end
  end

  def route("", _kind, _host, _port, _env), do: nil
  def route(url, _kind, _host, _port, _env) when is_binary(url), do: proxy(url)

  def route(setting, kind, host, port, _env) when is_list(setting) do
    if Enum.all?(setting, &setting_entry?/1) do
      with url when url not in [nil, ""] <- Keyword.get(setting, kind),
           false <- no_proxy?(Keyword.get(setting, :no_proxy), name(host), port) do
        proxy(url)
      else
        _direct -> nil
      end
    else
      {:error, :invalid_setting}
    end
  end

  def route(_setting, _kind, _host, _port, _env), do: {:error, :invalid_setting}

  defp setting_entry?({kind, url}) when kind in @kinds, do: url == nil or is_binary(url)
  defp setting_entry?({:no_proxy, text}) when is_binary(text) or text == nil, do: true
  defp setting_entry?({:no_proxy, list}) when is_list(list), do: Enum.all?(list, &is_binary/1)
  defp setting_entry?(_entry), do: false

  # The variable of each kind of connection, and `all_proxy` for a kind
  # with no variable of its own. A CGI server puts the request header
  # `Proxy` in the variable `HTTP_PROXY` ("httpoxy"): thus `http_proxy`
  # has only its name in lower case. For each other variable, the name in
  # lower case comes first.
  defp system_url(:http, env), do: variable(env, "http_proxy") || all_proxy(env)
  defp system_url(:https, env), do: variable(env, "https_proxy", "HTTPS_PROXY") || all_proxy(env)
  defp system_url(:tcp, env), do: all_proxy(env)

  defp all_proxy(env), do: variable(env, "all_proxy", "ALL_PROXY")

  defp variable(env, lower, upper), do: variable(env, lower) || variable(env, upper)

  # A variable with no value is not set.
  defp variable(env, name) do
    case get(env, name) do
      "" -> nil
      value -> value
    end
  end

  defp get(:os, name), do: System.get_env(name)
  defp get(env, name), do: Map.get(env, name)

  # The host in lower case, with no brackets, and with no dot at its end.
  # A name with a dot at its end is the same host as the name with no dot
  # (a fully qualified name of DNS), thus the rules of the proxy apply to it
  # as to the name with no dot, as in curl.
  defp name(host) when is_tuple(host), do: host |> :inet.ntoa() |> List.to_string()
  defp name(host), do: host |> Address.hostname() |> Ascii.downcase() |> without_root()

  # One dot at the end of a name goes away.
  defp without_root(name) do
    size = byte_size(name) - 1

    case name do
      <<rest::binary-size(^size), ?.>> -> rest
      name -> name
    end
  end

  @doc """
  Tells if a host (in lower case, with no brackets, and with no dot at its
  end) is a host of the machine: `localhost`, a name that ends in
  `.localhost`, 127.0.0.0/8, or `::1`. With the setting `:system`, such a
  host never uses a proxy.
  """
  @spec loopback?(String.t()) :: boolean()
  def loopback?("localhost"), do: true

  def loopback?(name) do
    String.ends_with?(name, ".localhost") or
      case address(name) do
        {127, _b, _c, _d} -> true
        address -> address == {0, 0, 0, 0, 0, 0, 0, 1}
      end
  end

  # The IP address of a host, or `nil` for a name. The text of an IPv4
  # address starts with a digit, and the text of an IPv6 address has a
  # colon: a different name needs no parse.
  defp address(<<char, _rest::binary>> = name) when char in ?0..?9, do: parse_address(name)
  defp address(name), do: if(String.contains?(name, ":"), do: parse_address(name))

  defp parse_address(name) do
    case Address.ip(name) do
      {:ok, address} -> address
      :error -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # no_proxy
  # ---------------------------------------------------------------------------

  defp no_proxy?(nil, _name, _port), do: false

  defp no_proxy?(list, name, port) do
    entries = cached({:no_proxy, list}, fn -> no_proxy(list) end)
    no_proxy_match?(entries, name, port)
  end

  @doc """
  The entries of a `no_proxy` list: a text with entries separated by
  commas, or a list of such texts. The case of a letter has no effect, and
  an entry that is not correct goes away. An entry is:

    * `*`: each host;
    * a name: the host with the name, and each subdomain of it. A name
      that starts with a dot (or with `*.`) is for the subdomains only, as
      in Go. One dot at the end of the name goes away, as in curl;
    * an IP address, or a CIDR block such as `10.0.0.0/8` or `fd00::/8`.
      An IPv6 address can have brackets;
    * and an optional `:port`: the entry is then only for that port.
  """
  @spec no_proxy(String.t() | [String.t()]) :: [entry()]
  def no_proxy(list) when is_list(list), do: Enum.flat_map(list, &no_proxy/1)

  def no_proxy(text) do
    for entry <- String.split(text, ","),
        entry = entry |> String.trim() |> Ascii.downcase(),
        entry = entry(entry),
        entry != nil,
        do: entry
  end

  defp entry(text) do
    case split_port(text) do
      {"*", port} -> {:all, port}
      {host, port} when host != "" -> host_entry(host, port)
      _other -> nil
    end
  end

  defp host_entry(host, port) do
    case block(host) do
      {address, size} -> {:block, address, size, port}
      nil -> name_entry(host, port)
    end
  end

  # The host and the port of an entry. An IPv6 address with no brackets
  # has more than one colon, and no port.
  defp split_port("[" <> rest) do
    case String.split(rest, "]", parts: 2) do
      [host, ""] -> {host, nil}
      [host, ":" <> port] -> with_port(host, port)
      _other -> nil
    end
  end

  defp split_port(text) do
    case String.split(text, ":") do
      [host, port] -> with_port(host, port)
      _no_port -> {text, nil}
    end
  end

  defp with_port(host, text) do
    case Integer.parse(text) do
      {port, ""} when port in 0..65_535 -> {host, port}
      _other -> nil
    end
  end

  # A CIDR block, or an IP address: a block with each bit of the address.
  defp block(host) do
    case String.split(host, "/", parts: 2) do
      [text] ->
        with address when address != nil <- parse_address(text),
             do: {address, bit_size(bits(address))}

      [text, size] ->
        with address when address != nil <- parse_address(text),
             {size, ""} <- Integer.parse(size),
             true <- size >= 0 and size <= bit_size(bits(address)) do
          {address, size}
        else
          _other -> nil
        end
    end
  end

  defp name_entry("*." <> name, port), do: name_entry("." <> name, port)
  # The entry `.` alone is the root of DNS: it matches no host.
  defp name_entry("." <> _rest = suffix, port) do
    case without_root(suffix) do
      "" -> nil
      suffix -> {:name, suffix, nil, port}
    end
  end

  defp name_entry(name, port) do
    name = without_root(name)
    {:name, "." <> name, name, port}
  end

  @doc """
  Tells if an entry of a `no_proxy` list matches the host (in lower case,
  with no brackets, and with no dot at its end) and the port.
  """
  @spec no_proxy_match?([entry()], String.t(), :inet.port_number()) :: boolean()
  def no_proxy_match?(entries, name, port) do
    host = {name, address(name), port}
    Enum.any?(entries, &match_entry?(&1, host))
  end

  defp match_entry?({:all, entry_port}, {_name, _address, port}), do: port?(entry_port, port)

  defp match_entry?({:name, suffix, exact, entry_port}, {name, _address, port}) do
    (name == exact or String.ends_with?(name, suffix)) and port?(entry_port, port)
  end

  defp match_entry?({:block, network, size, entry_port}, {_name, address, port}) do
    port?(entry_port, port) and in_block?(address, network, size)
  end

  defp port?(nil, _port), do: true
  defp port?(entry_port, port), do: entry_port == port

  # A host that is a name is in no block: the library does not look up
  # its addresses for the check, as curl and Go do.
  defp in_block?(address, network, size) when tuple_size(address) == tuple_size(network) do
    <<prefix::bitstring-size(^size), _rest::bitstring>> = bits(address)
    <<network_prefix::bitstring-size(^size), _rest::bitstring>> = bits(network)
    prefix == network_prefix
  end

  defp in_block?(_address, _network, _size), do: false

  defp bits({a, b, c, d}), do: <<a, b, c, d>>
  defp bits(address), do: for(word <- Tuple.to_list(address), into: <<>>, do: <<word::16>>)

  # ---------------------------------------------------------------------------
  # The proxy URL
  # ---------------------------------------------------------------------------

  defp proxy(url), do: cached({:url, url}, fn -> parse(url) end)

  @doc """
  The proxy of a URL. A URL with no scheme has the scheme `http:`. Returns
  `{:error, {:unsupported_scheme, scheme}}` for a different scheme, and
  `{:error, :invalid_url}` for a URL that is not valid. No error has the
  text of the URL: it can have a password.
  """
  @spec parse(String.t()) :: t() | {:error, term()}
  def parse(text) do
    text = if String.contains?(text, "://"), do: text, else: "http://" <> text

    case Web.URL.parse(text) do
      %Web.URL{protocol: "http:"} = url ->
        %{host: url.hostname, port: url_port(url.port), authorization: credentials(url)}

      %Web.URL{protocol: scheme} ->
        {:error, {:unsupported_scheme, String.trim_trailing(scheme, ":")}}

      nil ->
        {:error, :invalid_url}
    end
  end

  defp url_port(""), do: 80
  defp url_port(port), do: String.to_integer(port)

  @doc """
  The value of a header of the Basic scheme for the user and the password
  of a URL, in a function, or `nil` for a URL with no user and no
  password. The URL keeps them percent-encoded: the value has them
  percent-decoded. The proxy (`Proxy-Authorization`) and the opening
  handshake of a WebSocket (`Authorization`) use the value.
  """
  @spec credentials(Web.URL.t()) :: (-> String.t()) | nil
  def credentials(%Web.URL{username: "", password: ""}), do: nil

  def credentials(url) do
    value = "Basic " <> Base.encode64(decode(url.username) <> ":" <> decode(url.password))
    fn -> value end
  end

  # The percent-decode of the URL Standard. The bytes go at the end of
  # the result: the runtime appends to the binary in place, thus the time
  # is linear in the size of the text.
  defp decode(text), do: decode(text, <<>>)

  defp decode(<<?%, high, low, rest::binary>>, result) when hex?(high) and hex?(low),
    do: decode(rest, <<result::binary, String.to_integer(<<high, low>>, 16)>>)

  defp decode(<<char, rest::binary>>, result), do: decode(rest, <<result::binary, char>>)
  defp decode(<<>>, result), do: result

  @doc "The value of the header `Proxy-Authorization` for the proxy, or `nil`."
  @spec authorization(t()) :: String.t() | nil
  def authorization(%{authorization: nil}), do: nil
  def authorization(%{authorization: value}), do: value.()

  # The result of a parse for each text: a URL or a list of `no_proxy`.
  # The texts of the setting and of the variables change rarely, and a
  # read of `:persistent_term` does not copy the value. A new text puts a
  # new map, and the old map goes.
  defp cached(key, fun) do
    cache = :persistent_term.get(@cache, %{})

    case cache do
      %{^key => value} ->
        value

      _missing ->
        value = fun.()
        cache = if map_size(cache) >= @cache_size, do: %{}, else: cache
        :persistent_term.put(@cache, Map.put(cache, key, value))
        value
    end
  end

  # ---------------------------------------------------------------------------
  # The connect
  # ---------------------------------------------------------------------------

  @doc """
  Opens a connection to a host on the route of `route/3`. The options are
  the options of `Web.Socket.Transport.connect/3`, `:forward`, and
  `:headers_timeout`. With `forward: true`, the connection goes to the
  proxy, with no tunnel. `:headers_timeout` is the limit of the answer to
  `CONNECT`: the setting `:headers_timeout` by default.

  With no proxy, the function is `Web.Socket.Transport.connect/3`. Through
  a proxy, the connect to the proxy has the options `:tcp_options` and
  `:send_timeout`, and the TLS handshake in the tunnel has the TLS
  options. The times of the connect start at the connect to the proxy,
  and end after the answer of the proxy and the TLS handshake. With TLS,
  `secure_start` is the start of the handshake.
  """
  @spec connect(
          t() | nil | {:error, term()},
          String.t() | :inet.ip_address(),
          :inet.port_number(),
          keyword()
        ) ::
          {:ok, Transport.socket(), Transport.times()} | {:error, term()}
  def connect(nil, host, port, options), do: Transport.connect(host, port, options)
  def connect({:error, reason}, _host, _port, _options), do: {:error, {:proxy, reason}}

  def connect(proxy, host, port, options) do
    timeout = Keyword.get_lazy(options, :timeout, &Web.Application.connect_timeout/0)
    deadline = deadline(timeout)
    # A setting that is not valid raises before the connect.
    options = Keyword.put_new_lazy(options, :headers_timeout, &Web.Application.headers_timeout/0)

    tcp =
      [tcp_options: Keyword.get(options, :tcp_options, []), timeout: timeout] ++
        Keyword.take(options, [:connect_fun, :send_timeout])

    case Transport.connect(proxy.host, proxy.port, tcp) do
      {:ok, socket, times} ->
        if Keyword.get(options, :forward, false),
          do: {:ok, socket, times},
          else: tunnel(socket, times, {proxy, host, port}, options, deadline)

      {:error, reason} ->
        {:error, {:proxy, reason}}
    end
  end

  defp tunnel(socket, times, target, options, deadline) do
    with :ok <- open_tunnel(socket, target, deadline, options),
         {:ok, socket, secure_start} <- secure(socket, target, options, deadline) do
      {:ok, socket, %{times | connect_end: now(), secure_start: secure_start}}
    else
      {:error, reason} ->
        Transport.close(socket)
        {:error, reason}
    end
  end

  # The request `CONNECT` has the authority form of the host and the port,
  # with brackets for an IPv6 address (RFC 9112, section 3.2.3). The body
  # of a 2xx answer is the tunnel: the fields `Content-Length` and
  # `Transfer-Encoding` of the answer have no effect.
  #
  # A host with CR, LF, NUL, or a space would put lines in the request.
  # The callers give a host of the URL parser, or an IP address: this
  # check is a second guard. The request then does not go.
  defp open_tunnel(socket, {proxy, host, port}, deadline, options) do
    authority = Address.format(host, port)

    request = [
      ["CONNECT ", authority, " HTTP/1.1\r\nHost: ", authority, "\r\n"],
      authorization_line(authorization(proxy)),
      "\r\n"
    ]

    with :ok <- check_host(host),
         :ok <- exchange(socket, request, answer_limit(deadline, options)) do
      :ok
    else
      {:error, reason} -> {:error, {:proxy, reason}}
    end
  end

  defp check_host(host) when is_binary(host) do
    if :binary.match(host, ["\r", "\n", <<0>>, " "]) == :nomatch,
      do: :ok,
      else: {:error, :invalid_host}
  end

  defp check_host(_address), do: :ok

  defp exchange(socket, request, limit) do
    with :ok <- Transport.send(socket, request),
         :ok <- Transport.setopts(socket, packet: :http_bin),
         :ok <- answer(socket, limit),
         do: Transport.setopts(socket, packet: :raw)
  end

  # The time limit of the answer, and the reason at its end: the end of
  # the connect time, or the end of the limit of the head from the send of
  # `CONNECT`. With the same time, the reason is `:headers_timeout`.
  # `:infinity` is larger than each integer in the term order.
  defp answer_limit(deadline, options) do
    time = Keyword.fetch!(options, :headers_timeout)
    Enum.min([{deadline(time), :headers_timeout}, {deadline, :timeout}])
  end

  defp authorization_line(nil), do: []
  defp authorization_line(value), do: ["Proxy-Authorization: ", value, "\r\n"]

  # A 1xx answer is not the final answer: its header fields go, and the
  # next answer comes (RFC 9110, section 15.2). The socket parses one line
  # at a time: the bytes after the end of the header fields stay in it.
  defp answer(socket, limit) do
    case recv(socket, limit) do
      {:ok, {:http_response, _version, status, _reason}} when status in 100..299 ->
        header_end(socket, status, limit)

      {:ok, {:http_response, _version, status, _reason}} ->
        {:error, {:status, status}}

      {:ok, packet} ->
        {:error, packet}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp header_end(socket, status, limit) do
    case recv(socket, limit) do
      {:ok, {:http_header, _number, _name, _reserved, _value}} ->
        header_end(socket, status, limit)

      {:ok, :http_eoh} when status < 200 ->
        answer(socket, limit)

      {:ok, :http_eoh} ->
        :ok

      {:ok, packet} ->
        {:error, packet}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A read in the time that stays. The end of the time gives the reason of
  # the limit. A read with the time 0 gives the line that the socket has,
  # thus the function examines the time before each read: a proxy that
  # sends interim answers or header fields with no gap cannot keep the
  # connect for a long time.
  defp recv(socket, {deadline, reason}) do
    case remaining(deadline) do
      0 -> {:error, reason}
      time -> socket |> Transport.recv(0, time) |> expired(reason)
    end
  end

  defp expired({:error, :timeout}, reason), do: {:error, reason}
  defp expired(result, _reason), do: result

  # The TLS handshake with the host, in the tunnel, in the time that stays.
  defp secure(socket, {_proxy, host, _port}, options, deadline) do
    if Keyword.get(options, :tls, false) do
      start = now()
      name = Keyword.get_lazy(options, :host, fn -> text(host) end)
      options = Keyword.put(options, :timeout, remaining(deadline))

      with {:ok, socket} <- Transport.upgrade(socket, name, options), do: {:ok, socket, start}
    else
      {:ok, socket, 0.0}
    end
  end

  defp text(host) when is_tuple(host), do: host |> :inet.ntoa() |> List.to_string()
  defp text(host), do: host

  defp deadline(:infinity), do: :infinity
  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp now, do: Web.Performance.now()
end
