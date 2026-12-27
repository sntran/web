defmodule Web.Test.QuickJS.Server do
  @moduledoc false

  # The server of WPT of a run of the QuickJS runner: the parts of
  # `wptserve` (`tools/wptserve/wptserve/` and `tools/serve/serve.py`) that
  # the files of the runner use. The `fetch` of a file of the suites of
  # Fetch, the File API, Resource Timing, and the Performance Timeline goes
  # to `Web.fetch/2` of the library, and the library fetches from this
  # server over HTTP/1.1. See `server/4` in the bridge.
  #
  #   * The host names of WPT (`web-platform.test`, its subdomains, and the
  #     host `not-web-platform.test`) are the loopback address: see
  #     `hosts!/0`.
  #   * Two HTTP ports (`ports[http][0]` and `ports[http][1]`) that the
  #     system gives. The server has no HTTPS: the HTTPS ports close each
  #     connection, thus a fetch of an HTTPS URL gets a network error.
  #   * The WebSocket ports of `pywebsocket3`: `ports[ws][0]`, and
  #     `ports[wss][0]` with TLS. See `Web.Test.QuickJS.Server.WebSocket`.
  #     The server has no HTTP/2 and no HTTP/3: the ports `h2` and
  #     `websocket-h3-https` are the HTTPS port that closes each
  #     connection.
  #   * A path that ends with `.py` goes to the handler of that file in
  #     Elixir: see `Web.Test.QuickJS.Handlers`. A path that ends with
  #     `.asis` is a file with the whole response. Each other path is a file
  #     of WPT at the pinned commit, from the cache of the tests
  #     (`Web.Platform.Test.tree_file/1`), with its `.headers` files, the
  #     substitution of a `.sub.` file, and the pipes of the query: see
  #     `Web.Test.QuickJS.Server.Pipes`. The rewrites of `serve.py` apply
  #     first: see `rewrite/1`.
  #   * The stash of `wptserve` (`stash_put/4` and `stash_take/3`) has the
  #     values of the handlers, with the keys of the tests.
  #   * The HTTP ports are also a proxy for each host, as in `wptserve`: a
  #     request in the absolute form (`GET http://host:port/path`) gets the
  #     resource of its path, and `CONNECT host:port` gets the status 200.
  #     The next requests of the connection then go to this server. The
  #     server has no TLS: the requests in the tunnel are HTTP. The bridge
  #     uses the server as the proxy of a file with `META: pac`: see
  #     `Web.Test.QuickJS.PAC`.
  #
  # The server writes its responses as `wptserve` does: the status line
  # has the message of the handler, the server adds only `Server`, `Date`,
  # and `Content-Length` for a body of bytes, and a body with no length
  # ends when the server closes the connection. Bandit and Plug cannot do
  # all of this, thus the server is on `:gen_tcp`.
  #
  # One server for each run of a file: its processes are processes of the
  # run, and they stop with the run. The rest check of the bridge sees a
  # request while the server does its work. A handler that waits, such as
  # `trickle.py`, is a request in progress: see `idle?/1`. The bridge can
  # hold the requests for a time: see `hold/1`.

  alias Web.Platform.Test, as: WPT
  alias Web.Test.QuickJS.Handlers
  alias Web.Test.QuickJS.Server.Pipes
  alias Web.Test.QuickJS.Server.Request
  alias Web.Test.QuickJS.Server.Response
  alias Web.Test.QuickJS.Server.Substitution
  alias Web.Test.QuickJS.Server.WebSocket

  defstruct [:host, :ports, :config, :stash, :busy, :acceptors, :read]

  @host "web-platform.test"
  @alt_host "not-web-platform.test"

  # The subdomains of `tools/serve/serve.py`, with the ASCII form of the two
  # names that are not ASCII.
  @subdomains [
    {"www", "www"},
    {"www1", "www1"},
    {"www2", "www2"},
    {"天気の良い日", "xn--n8j6ds53lwwkrqhv28a"},
    {"élève", "xn--lve-6lad"}
  ]

  # The largest head of a request: the request line and the headers.
  @max_head 1_048_576

  @doc """
  Starts a server on the loopback address. The processes of the server get
  the group leader of the caller. The caller owns the stash: the stash goes
  away when the caller stops.

  The option `:read` is the function that reads a file of the tree: it
  gives `{:ok, bytes}` or `:error` for a path from the root of WPT. The
  default is `read_file/1`, the files of WPT at the pinned commit.
  """
  def start(options \\ []) do
    hosts!()

    busy = :atomics.new(1, signed: true)
    stash = :ets.new(__MODULE__, [:set, :public])
    read = Keyword.get(options, :read, &read_file/1)
    server = %__MODULE__{host: @host, stash: stash, busy: busy, acceptors: [], read: read}

    {http, http_port} = listen(:http)
    {http2, http2_port} = listen(:http)
    {https, https_port} = listen(:closed)
    {ws, ws_port} = listen(:ws)
    {wss, wss_port} = listen(:wss)

    ports = %{
      "http" => [http_port, http2_port],
      "https" => [https_port, https_port],
      "https-public" => [https_port],
      "ws" => [ws_port],
      "wss" => [wss_port],
      "h2" => [https_port],
      "websocket-h3-https" => [https_port]
    }

    server = %{server | ports: ports, config: config(ports)}
    acceptors = for listener <- [http, http2, https, ws, wss], do: accept(listener, server)
    %{server | acceptors: acceptors}
  end

  @doc "The origin of the server: `http://web-platform.test:<port>`."
  def origin(%__MODULE__{host: host, ports: %{"http" => [port | _rest]}}),
    do: "http://#{host}:#{port}"

  @doc "Stops the server: its listeners and its connections."
  def stop(%__MODULE__{acceptors: acceptors}) do
    for pid <- acceptors do
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
      end
    end

    :ok
  end

  @doc """
  The errors of the handlers of the server, in their sequence. A test of WPT
  sees only the status 500: the errors tell the cause of its failure.
  """
  def errors(%__MODULE__{stash: stash}) do
    stash
    |> :ets.match_object({{:error, :_}, :_})
    |> Enum.sort()
    |> Enum.map(fn {_key, text} -> text end)
  end

  @doc """
  True when the server has no request in progress. A request is in
  progress from its head to the end of its response, also while its
  handler waits.
  """
  def idle?(%__MODULE__{busy: busy}), do: :atomics.get(busy, 1) == 0

  @doc """
  Holds each request that comes after this call, until `release/1`: the
  server reads the head of the request, then waits before it handles the
  request. A held request is a request in progress (`idle?/1`).

  The bridge holds the requests of a new `EventSource` until the task of
  JavaScript that made it ends. In a browser, the events of the response
  come in later tasks: the listeners that the task adds get them.
  """
  def hold(%__MODULE__{stash: stash}) do
    :ets.insert(stash, {:hold})
    :ok
  end

  @doc "Ends the hold of `hold/1`: each held request continues."
  def release(%__MODULE__{stash: stash}) do
    :ets.delete(stash, :hold)

    # A request takes its own key when it sees no hold: the request that
    # this function takes gets the message.
    for {{:held, pid} = key} <- :ets.match_object(stash, {{:held, :_}}),
        :ets.take(stash, key) != [],
        do: send(pid, :release)

    :ok
  end

  @doc false
  # The request of the calling process waits while the server holds the
  # requests. The process gets `:release` only if `release/1` took its key.
  # The WebSocket ports call it before the opening handshake.
  def await_release(%__MODULE__{stash: stash}) do
    key = {:held, self()}
    :ets.insert(stash, {key})

    if :ets.member(stash, :hold) or :ets.take(stash, key) == [] do
      receive do
        :release -> :ok
      end
    end

    :ok
  end

  @doc """
  The configuration of the substitution (`Substitution.template/3`): the
  host, the domains, the hosts, and the ports.
  """
  def config(ports) do
    domains = domains(@host)

    %{
      "host" => @host,
      "domains" => domains,
      "hosts" => %{"" => domains, "alt" => domains(@alt_host)},
      "ports" => ports
    }
  end

  defp domains(host) do
    Map.new([{"", host} | for({name, ascii} <- @subdomains, do: {name, "#{ascii}.#{host}"})])
  end

  @doc """
  The host names of the server: the host, the alternate host, and their
  subdomains.
  """
  def host_names do
    for host <- [@host, @alt_host], name <- Map.values(domains(host)), do: name
  end

  @doc """
  Gives the host names of WPT the address 127.0.0.1 in the hosts table of
  `:inet_db`, and puts the method `file` first in the lookup order. The
  method `file` also reads the hosts file of the system, as the native
  lookup does. One time for the VM: a second call changes nothing.

  A machine can have a proxy in its environment variables, for example
  `HTTPS_PROXY`. The library uses it, but the server of a run is on this
  machine. Thus the function also adds the hosts of WPT to the variable
  `no_proxy` of the VM.
  """
  def hosts! do
    names = Enum.map(host_names(), &String.to_charlist/1)
    :ok = :inet_db.add_host({127, 0, 0, 1}, names)
    no_proxy!()

    case :inet_db.res_option(:lookup) do
      [:file | _rest] -> :ok
      lookup -> :ok = :inet_db.set_lookup([:file | lookup -- [:file]])
    end
  end

  # An entry of the list is also for each subdomain of its host.
  defp no_proxy! do
    list = System.get_env("no_proxy") || System.get_env("NO_PROXY") || ""
    entries = String.split(list, ",", trim: true)
    hosts = [@host, @alt_host]

    unless hosts -- entries == [],
      do: System.put_env("no_proxy", Enum.join(Enum.uniq(entries ++ hosts), ","))
  end

  # ---------------------------------------------------------------------------
  # The stash
  # ---------------------------------------------------------------------------

  @doc """
  Puts a value in the stash, as `request.server.stash.put`: the key is a
  UUID, and the path is the path of the request by default. A key has one
  value: a second put of the same key is an error.
  """
  def stash_put(%Request{server: server} = request, key, value, path \\ nil) do
    entry = {{path || request.path, uuid!(key)}, value}

    unless :ets.insert_new(server.stash, entry),
      do: raise(ArgumentError, "the stash has a value for the key #{key}")

    :ok
  end

  @doc """
  Takes a value from the stash, as `request.server.stash.take`: the value
  goes out of the stash. Returns `nil` for a key with no value.
  """
  def stash_take(%Request{server: server} = request, key, path \\ nil) do
    case :ets.take(server.stash, {path || request.path, uuid!(key)}) do
      [{_key, value}] -> value
      [] -> nil
    end
  end

  # The forms of a UUID of Python: with or without hyphens, braces, or the
  # prefix `urn:uuid:`, in either case.
  defp uuid!(key) do
    hex =
      key
      |> String.downcase()
      |> String.replace_prefix("urn:uuid:", "")
      |> String.replace(["{", "}", "-"], "")

    if String.match?(hex, ~r/\A[0-9a-f]{32}\z/),
      do: hex,
      else: raise(ArgumentError, "the stash key #{inspect(key)} is not a UUID")
  end

  # ---------------------------------------------------------------------------
  # The connections
  # ---------------------------------------------------------------------------

  defp listen(kind) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        nodelay: true,
        backlog: 128,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listener)
    {{kind, listener}, port}
  end

  # The acceptor owns its listener: the listener closes when the acceptor
  # stops. Each connection is linked to its acceptor, thus it stops with
  # it.
  defp accept({kind, listener}, server) do
    pid = spawn(fn -> accept_loop(kind, listener, server) end)
    :ok = :gen_tcp.controlling_process(listener, pid)
    pid
  end

  defp accept_loop(kind, listener, server) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        connection(kind, socket, server)
        accept_loop(kind, listener, server)

      # coveralls-ignore-next-line
      {:error, _reason} ->
        :ok
    end
  end

  # A port of HTTPS: the server has no TLS, thus it closes the connection.
  defp connection(:closed, socket, _server), do: :gen_tcp.close(socket)

  defp connection(kind, socket, server) when kind in [:ws, :wss] do
    pid = spawn_link(fn -> receive(do: (:go -> WebSocket.serve(kind, socket, server))) end)
    :ok = :gen_tcp.controlling_process(socket, pid)
    send(pid, :go)
  end

  defp connection(:http, socket, server) do
    pid = spawn_link(fn -> receive(do: (:go -> serve(socket, server, ""))) end)
    :ok = :gen_tcp.controlling_process(socket, pid)
    send(pid, :go)
  end

  # One request after the other, as HTTP/1.1 keeps the connection.
  defp serve(socket, server, buffer) do
    case read_head(socket, buffer) do
      {:ok, head, rest} ->
        :atomics.add(server.busy, 1, 1)

        result =
          try do
            await_release(server)
            respond(socket, server, head, rest)
          after
            :atomics.sub(server.busy, 1, 1)
          end

        case result do
          {:keep, rest} -> serve(socket, server, rest)
          :close -> close(socket)
        end

      :closed ->
        :gen_tcp.close(socket)
    end
  end

  defp respond(socket, server, head, rest) do
    case parse_head(head) do
      {:ok, %Request{method: "CONNECT"}} ->
        tunnel(socket, rest)

      {:ok, request} ->
        respond_body(socket, server, request, rest)

      :error ->
        socket
        |> Response.new("GET")
        |> Response.set_error(400, "The request is not valid.")
        |> Map.put(:close, true)
        |> Response.write()

        :close
    end
  end

  # The proxy: `handle_connect` of `wptserve` writes the status 200 with the
  # headers `Server` and `Date`, and keeps the connection. The host of the
  # request has no effect: this server reads the next requests of the
  # connection, as it does on a server of `wptserve` with no TLS after the
  # `CONNECT`.
  defp tunnel(socket, rest) do
    _response = socket |> Response.new("CONNECT") |> Response.write_status_headers()
    {:keep, rest}
  end

  defp respond_body(socket, server, request, rest) do
    case read_body(socket, request, rest) do
      {:ok, body, rest} ->
        request = %{request | body: body, server: server, url: url(request, server)}
        response = handle(request, Response.new(socket, request.method))
        if keep?(request, response), do: {:keep, rest}, else: :close

      :error ->
        :close
    end
  end

  # The server closes its side first, then reads until the client closes:
  # a close with bytes that the server did not read sends a reset, and the
  # reset can drop the end of the response.
  defp close(socket) do
    :gen_tcp.shutdown(socket, :write)
    drain(socket)
  end

  defp drain(socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, _bytes} -> drain(socket)
      {:error, _reason} -> :gen_tcp.close(socket)
    end
  end

  defp keep?(request, response) do
    connection = String.downcase(Request.header(request, "connection", ""))

    not response.close and request.protocol == "HTTP/1.1" and
      not String.contains?(connection, "close")
  end

  defp read_head(socket, buffer) do
    case :binary.match(buffer, "\r\n\r\n") do
      {at, 4} ->
        <<head::binary-size(^at), _end::binary-4, rest::binary>> = buffer
        {:ok, head, rest}

      :nomatch when byte_size(buffer) > @max_head ->
        :closed

      :nomatch ->
        case :gen_tcp.recv(socket, 0) do
          {:ok, bytes} -> read_head(socket, buffer <> bytes)
          {:error, _reason} -> :closed
        end
    end
  end

  # The request line and the headers. A header value has no white space at
  # its start, as in `wptserve`.
  defp parse_head(head) do
    [line | lines] = String.split(head, "\r\n")

    with [method, target, protocol] <- String.split(line, " "),
         true <- protocol in ["HTTP/1.0", "HTTP/1.1"],
         {:ok, headers} <- parse_headers(lines) do
      path = path(target)

      {:ok,
       %Request{method: method, target: target, path: path, protocol: protocol, headers: headers}}
    else
      _other -> :error
    end
  end

  # The path of the target. A request to a proxy has its target in the
  # absolute form, as in `GET http://host:port/path HTTP/1.1`.
  defp path("http://" <> _rest = target), do: URI.parse(target).path || "/"
  defp path(target), do: target |> String.split("?", parts: 2) |> hd()

  defp parse_headers(lines) do
    Enum.reduce_while(lines, {:ok, []}, fn line, {:ok, headers} ->
      case String.split(line, ":", parts: 2) do
        [name, value] when name != "" ->
          {:cont, {:ok, headers ++ [{name, String.replace(value, ~r/\A[ \t]+/, "")}]}}

        _other ->
          {:halt, :error}
      end
    end)
  end

  # The URL of the request, from the header `Host`, as `wptserve` makes it.
  # A target in the absolute form is the URL.
  defp url(%Request{target: "http://" <> _rest = target}, _server), do: target

  defp url(request, server) do
    {host, port} =
      case Request.header(request, "host") do
        nil ->
          {"127.0.0.1", hd(server.ports["http"])}

        host ->
          case String.split(host, ":", parts: 2) do
            [host, port] -> {host, port}
            [host] -> {host, hd(server.ports["http"])}
          end
      end

    "http://#{host}:#{port}#{request.target}"
  end

  # The body of a request: `Content-Length` bytes, or the chunks of
  # `Transfer-Encoding: chunked`.
  defp read_body(socket, request, buffer) do
    cond do
      chunked?(request) ->
        read_chunks(socket, buffer, [])

      length = Request.header(request, "content-length") ->
        case Integer.parse(length) do
          {length, ""} when length >= 0 -> read_bytes(socket, buffer, length)
          _other -> :error
        end

      true ->
        {:ok, "", buffer}
    end
  end

  defp chunked?(request) do
    request
    |> Request.header("transfer-encoding", "")
    |> String.downcase()
    |> String.contains?("chunked")
  end

  defp read_bytes(_socket, buffer, length) when byte_size(buffer) >= length do
    <<body::binary-size(^length), rest::binary>> = buffer
    {:ok, body, rest}
  end

  defp read_bytes(socket, buffer, length) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, bytes} -> read_bytes(socket, buffer <> bytes, length)
      {:error, _reason} -> :error
    end
  end

  defp read_chunks(socket, buffer, chunks) do
    with {:ok, line, rest} <- read_line(socket, buffer),
         {size, _extension} <-
           line |> String.split(";") |> hd() |> String.trim() |> Integer.parse(16) do
      read_chunk(socket, rest, size, chunks)
    else
      _other -> :error
    end
  end

  defp read_chunk(socket, buffer, 0, chunks), do: read_trailers(socket, buffer, chunks)

  defp read_chunk(socket, buffer, size, chunks) do
    with {:ok, chunk, rest} <- read_bytes(socket, buffer, size + 2) do
      read_chunks(socket, rest, [binary_part(chunk, 0, size) | chunks])
    end
  end

  defp read_trailers(socket, buffer, chunks) do
    case read_line(socket, buffer) do
      {:ok, "", rest} -> {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary(), rest}
      {:ok, _trailer, rest} -> read_trailers(socket, rest, chunks)
      :error -> :error
    end
  end

  defp read_line(socket, buffer) do
    case :binary.match(buffer, "\r\n") do
      {at, 2} ->
        <<line::binary-size(^at), _crlf::binary-2, rest::binary>> = buffer
        {:ok, line, rest}

      :nomatch ->
        case :gen_tcp.recv(socket, 0) do
          {:ok, bytes} -> read_line(socket, buffer <> bytes)
          {:error, _reason} -> :error
        end
    end
  end

  # ---------------------------------------------------------------------------
  # The handlers
  # ---------------------------------------------------------------------------

  # The response of the request, as the router of `wptserve` makes it. An
  # error of a handler is the status 500, as in `wptserve`: the message
  # tells the error.
  defp handle(request, response) do
    path = request.path |> Substitution.percent_decode() |> String.trim_leading("/")
    path = if request.method == "GET", do: rewrite(path), else: path

    response =
      try do
        route(path, request, response)
      rescue
        error -> failed(request, response, Exception.message(error))
      catch
        kind, reason -> failed(request, response, "#{kind}: #{inspect(reason)}")
      end

    if response.content_written, do: response, else: Response.write(response)
  end

  defp failed(request, response, message) do
    key = {:error, System.unique_integer([:monotonic])}
    :ets.insert(request.server.stash, {key, "#{request.method} #{request.path}: #{message}"})

    if response.content_written,
      do: %{response | close: true},
      else: Response.set_error(response, 500, message)
  end

  @rewrites %{"resources/WebIDLParser.js" => "resources/webidl2/lib/webidl2.js"}

  @doc """
  The path of a file of WPT after the rewrites of `tools/serve/serve.py`:
  a GET of an old path gives the file of the new path.
  """
  def rewrite(path), do: Map.get(@rewrites, path, path)

  defp route(path, request, response) do
    cond do
      String.contains?(path, "..") -> Response.set_error(response, 404)
      String.ends_with?(path, ".py") -> python(path, request, response)
      String.ends_with?(path, ".asis") -> as_is(path, request, response)
      true -> file(path, request, response)
    end
  end

  # A Python handler of WPT: the module of the runner has a clause for each
  # file. The pipes of the query apply after the handler, as in
  # `PythonScriptHandler` of `wptserve`.
  defp python(path, request, response) do
    response =
      case Handlers.handle(path, request, response) do
        :not_found ->
          Response.set_error(response, 404, "The runner has no handler for #{path}.")

        %Response{} = response ->
          response

        {%Response{} = response, nil} ->
          response

        {%Response{} = response, result} ->
          response |> returned(result) |> pipes("", request)
      end

    if response.content_written, do: response, else: pipes(response, path, request)
  end

  # The value that a function handler of `wptserve` returns: the content,
  # `{headers, content}`, or `{status, headers, content}`.
  defp returned(response, {status, headers, content}),
    do: response |> put_status(status) |> returned({headers, content})

  defp returned(response, {headers, content}),
    do: %{Response.update_headers(response, headers) | content: content}

  defp returned(response, content), do: %{response | content: content}

  defp put_status(response, {code, message}), do: Response.status(response, code, message)
  defp put_status(response, code), do: Response.status(response, code)

  defp pipes(%Response{content_written: true} = response, _path, _request), do: response

  defp pipes(response, path, request),
    do: Pipes.wrap(path, request.url, response, context(request))

  @doc false
  # The context of the substitution for a request.
  def context(%Request{} = request) do
    %{
      config: request.server.config,
      url: request.url,
      headers: request.headers,
      file: request.server.read
    }
  end

  # `AsIsHandler` of `wptserve`: the bytes of the file are the whole response,
  # with its status line and its headers. The connection then closes.
  defp as_is(path, request, response) do
    case request.server.read.(path) do
      {:ok, bytes} ->
        {_ok, response} = Response.write_raw(response, bytes)
        %{response | close: true}

      :error ->
        Response.set_error(response, 404)
    end
  end

  # A file of WPT, with the headers of its `.headers` files, and its pipes.
  defp file(path, request, response) do
    case request.server.read.(path) do
      {:ok, bytes} ->
        headers = file_headers(path, request)

        headers =
          if Enum.any?(headers, &content_type?/1),
            do: headers,
            else: [{"Content-Type", content_type(path)} | headers]

        %{Response.update_headers(response, headers) | content: {:file, bytes}}
        |> pipes(path, request)

      :error ->
        page(path, request, response)
    end
  end

  # The page that WPT makes for a `.any.js` file. A test that gets its own page
  # needs only the status of the response.
  defp page(path, request, response) do
    script = String.replace_suffix(path, ".any.html", ".any.js")

    if script != path and match?({:ok, _bytes}, request.server.read.(script)) do
      %{
        Response.update_headers(response, [{"Content-Type", content_type(path)}])
        | content: "<!doctype html>\n<title>#{script}</title>\n"
      }
    else
      Response.set_error(response, 404)
    end
  end

  defp content_type?({name, _value}), do: String.downcase(name) == "content-type"

  # The headers of `__dir__.headers` in the directory of the file, then of
  # `<file>.headers`. A `.sub.headers` file gets the substitution.
  defp file_headers(path, request) do
    dir = Path.dirname(path)
    headers_of(Path.join(dir, "__dir__"), request) ++ headers_of(path, request)
  end

  defp headers_of(path, request) do
    text =
      case request.server.read.(path <> ".sub.headers") do
        {:ok, bytes} ->
          Substitution.template(bytes, context(request), "none")

        :error ->
          case request.server.read.(path <> ".headers") do
            {:ok, bytes} -> bytes
            :error -> ""
          end
      end

    for line <- String.split(text, ~r/\r\n|\n|\r/), line != "" do
      case String.split(line, ":", parts: 2) do
        [name, value] -> {String.trim(name), String.trim(value)}
        [name] -> {String.trim(name), ""}
      end
    end
  end

  @doc """
  A file of WPT at the pinned commit, from the cache of the tests:
  `{:ok, bytes}`, or `:error` when WPT has no such file.

  A file that is not in the cache comes from the network, in a process
  that is not a process of the run: the download can start a process that
  all the tests share (the governor of the downloads), and the bridge
  stops the processes of the run at the end of the run. The request waits
  for the download, thus the server is not idle.
  """
  def read_file(path) do
    case outside_run(fn -> WPT.tree_file(path) end) do
      nil -> :error
      local -> File.read(local)
    end
  end

  defp outside_run(function) do
    caller = self()
    ref = make_ref()

    pid =
      spawn(fn ->
        receive do
          :go ->
            result =
              try do
                {:ok, function.()}
              rescue
                error -> {:error, error}
              catch
                kind, reason -> {:error, RuntimeError.exception("#{kind}: #{inspect(reason)}")}
              end

            send(caller, {ref, result})
        end
      end)

    Process.group_leader(pid, Process.whereis(:user) || Process.whereis(:init))
    send(pid, :go)

    receive do
      {^ref, {:ok, value}} -> value
      {^ref, {:error, error}} -> raise error
    end
  end

  @types %{
    ".json" => "application/json",
    ".wasm" => "application/wasm",
    ".xht" => "application/xhtml+xml",
    ".xhtm" => "application/xhtml+xml",
    ".xhtml" => "application/xhtml+xml",
    ".xml" => "application/xml",
    ".avif" => "image/avif",
    ".bmp" => "image/bmp",
    ".gif" => "image/gif",
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".png" => "image/png",
    ".svg" => "image/svg+xml",
    ".css" => "text/css",
    ".event_stream" => "text/event-stream",
    ".htm" => "text/html",
    ".html" => "text/html",
    ".js" => "text/javascript",
    ".mjs" => "text/javascript",
    ".txt" => "text/plain",
    ".md" => "text/plain",
    ".vtt" => "text/vtt",
    ".mp3" => "audio/mpeg",
    ".mp4" => "video/mp4",
    ".webm" => "video/webm",
    ".wav" => "audio/x-wav"
  }

  # The type of a file from its extension, as `guess_content_type` of
  # `wptserve` (`constants.py`).
  defp content_type(path), do: Map.get(@types, Path.extname(path), "application/octet-stream")
end
