defmodule Web.TestProxy do
  @moduledoc false

  # An HTTP proxy for the tests, on `gen_tcp`. It listens on 127.0.0.1, and
  # serves each connection in its own process:
  #
  #   * `CONNECT host:port`: the proxy connects to the host, sends the
  #     answer, and then relays the bytes in the two directions.
  #   * a request in the absolute form (`GET http://host:port/path`): the
  #     proxy connects to the host, and sends the request to it. It reads
  #     each next request of the connection, and the bytes of the responses
  #     go back to the client. A request body must have a
  #     `Content-Length`.
  #
  # The proxy records the head of each request that it gets: see
  # `heads/1`. A record comes before the proxy acts on the request. The
  # options:
  #
  #   * `:credentials` - `"user:password"`: a request with no correct header
  #     `Proxy-Authorization` gets 407, and the connection closes;
  #   * `:refuse` - `true`: each request gets 403, and the connection
  #     closes;
  #   * `:routes` - a map of `"host:port"` to `{address, port}`: the place
  #     that the proxy connects to for the host and the port;
  #   * `:answer` - the bytes of the answer to `CONNECT`, in the place of a
  #     200 answer. `:none` gives no answer, and `:close` closes the
  #     connection with no answer;
  #   * `:greeting` - `true`: the proxy waits for the first bytes of the
  #     host, and sends them with the answer to `CONNECT` in one write;
  #   * `:port` - the port of the proxy. The default is a free port.
  #
  # After an answer that ends its work, the proxy sends the end of its data
  # and reads the connection until the client closes it. Thus the close
  # sends no reset that can drop the answer.

  use GenServer

  @doc "Starts a proxy, linked to the caller. Returns its process, port, and URL."
  @spec start(keyword()) :: %{pid: pid(), port: :inet.port_number(), url: String.t()}
  def start(options \\ []) do
    {:ok, pid} = GenServer.start_link(__MODULE__, options)
    port = GenServer.call(pid, :port)
    %{pid: pid, port: port, url: "http://127.0.0.1:#{port}"}
  end

  @doc "The heads of the requests that the proxy got, in sequence."
  @spec heads(%{pid: pid()}) :: [String.t()]
  def heads(%{pid: pid}), do: GenServer.call(pid, :heads)

  @impl true
  def init(options) do
    listen = [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}, backlog: 128]
    {:ok, listener} = :gen_tcp.listen(Keyword.get(options, :port, 0), listen)
    {:ok, port} = :inet.port(listener)
    server = self()
    acceptor = spawn_link(fn -> accept(listener, server, options) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)
    {:ok, %{port: port, heads: []}}
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}
  def handle_call(:heads, _from, state), do: {:reply, Enum.reverse(state.heads), state}

  def handle_call({:head, head}, _from, state),
    do: {:reply, :ok, %{state | heads: [head | state.heads]}}

  defp accept(listener, server, options) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        pid = spawn_link(fn -> serve(server, options) end)
        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, {:socket, socket})
        accept(listener, server, options)

      {:error, _reason} ->
        :ok
    end
  end

  defp serve(server, options) do
    receive do
      {:socket, client} ->
        with {:ok, head, rest} <- read_head(client, "") do
          :ok = GenServer.call(server, {:head, head})
          request = parse(head)

          case check(request, options) do
            :ok -> dispatch(client, request, head, rest, server, options)
            {:error, answer} -> finish(client, answer)
          end
        end

        :gen_tcp.close(client)
    end
  end

  defp read_head(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        {:ok, head <> "\r\n\r\n", rest}

      [_partial] ->
        with {:ok, data} <- :gen_tcp.recv(socket, 0), do: read_head(socket, buffer <> data)
    end
  end

  defp parse(head) do
    [line | lines] = String.split(head, "\r\n", trim: true)
    [method, target, _version] = String.split(line, " ", parts: 3)

    headers =
      for line <- lines, [name, value] <- [String.split(line, ":", parts: 2)] do
        {String.downcase(name), String.trim(value)}
      end

    %{method: method, target: target, headers: headers}
  end

  defp check(request, options) do
    expected = options[:credentials] && "Basic " <> Base.encode64(options[:credentials])

    cond do
      options[:refuse] ->
        {:error, "HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\n\r\n"}

      expected != nil and header(request, "proxy-authorization") != expected ->
        {:error,
         "HTTP/1.1 407 Proxy Authentication Required\r\n" <>
           "proxy-authenticate: Basic realm=\"test\"\r\ncontent-length: 0\r\n\r\n"}

      true ->
        :ok
    end
  end

  defp header(request, name) do
    case List.keyfind(request.headers, name, 0) do
      {^name, value} -> value
      nil -> nil
    end
  end

  defp dispatch(client, %{method: "CONNECT"} = request, _head, rest, _server, options) do
    case {options[:answer], open(request.target, options)} do
      {:none, _target} ->
        drain(client)

      {:close, _target} ->
        :ok

      {answer, {:ok, target}} ->
        answer = answer || "HTTP/1.1 200 Connection established\r\n\r\n"
        _sent = :gen_tcp.send(client, [answer | greeting(target, options)])
        _sent = :gen_tcp.send(target, rest)
        relay(client, target, :tunnel)

      {_answer, {:error, _reason}} ->
        finish(client, "HTTP/1.1 502 Bad Gateway\r\ncontent-length: 0\r\n\r\n")
    end
  end

  defp dispatch(client, request, head, rest, server, options) do
    %URI{host: host, port: port} = URI.parse(request.target)

    case open("#{host}:#{port}", options) do
      {:ok, target} ->
        state = %{server: server, options: options, mode: {:body, content_length(request)}}
        _sent = :gen_tcp.send(target, head)
        relay(client, target, forward(state, rest, target, client))

      {:error, _reason} ->
        finish(client, "HTTP/1.1 502 Bad Gateway\r\ncontent-length: 0\r\n\r\n")
    end
  end

  # The address of the host, from the routes or from the name.
  defp open(authority, options) do
    routes = options |> Keyword.get(:routes, %{}) |> Map.new()
    {address, port} = Map.get_lazy(routes, authority, fn -> split_authority(authority) end)
    :gen_tcp.connect(address, port, [:binary, active: false], 5_000)
  end

  defp split_authority("[" <> rest) do
    [host, port] = String.split(rest, "]:")
    {:ok, address} = :inet.parse_address(String.to_charlist(host))
    {address, String.to_integer(port)}
  end

  defp split_authority(authority) do
    [host, port] = String.split(authority, ":")
    {String.to_charlist(host), String.to_integer(port)}
  end

  defp greeting(target, options) do
    with true <- options[:greeting] == true,
         {:ok, data} <- :gen_tcp.recv(target, 0, 5_000) do
      [data]
    else
      _none -> []
    end
  end

  defp content_length(request) do
    case header(request, "content-length") do
      nil -> 0
      value -> String.to_integer(value)
    end
  end

  # The bytes of the client on a connection of requests in the absolute
  # form: the end of a body, then the head of the next request.
  defp forward(state, "", _target, _client), do: state

  defp forward(%{mode: {:body, size}} = state, data, target, client) do
    take = min(size, byte_size(data))
    _sent = :gen_tcp.send(target, binary_part(data, 0, take))
    rest = binary_part(data, take, byte_size(data) - take)
    mode = if size == take, do: {:head, ""}, else: {:body, size - take}
    forward(%{state | mode: mode}, rest, target, client)
  end

  defp forward(%{mode: {:head, buffer}} = state, data, target, client) do
    case :binary.split(buffer <> data, "\r\n\r\n") do
      [head, rest] ->
        head = head <> "\r\n\r\n"
        :ok = GenServer.call(state.server, {:head, head})
        request = parse(head)

        case check(request, state.options) do
          :ok ->
            _sent = :gen_tcp.send(target, head)
            state = %{state | mode: {:body, content_length(request)}}
            forward(state, rest, target, client)

          {:error, answer} ->
            :gen_tcp.close(target)
            finish(client, answer)
            :closed
        end

      [partial] ->
        %{state | mode: {:head, partial}}
    end
  end

  defp relay(_client, _target, :closed), do: :ok

  defp relay(client, target, state) do
    _armed = :inet.setopts(client, active: :once)
    _armed = :inet.setopts(target, active: :once)

    receive do
      {:tcp, ^client, data} when state == :tunnel ->
        :gen_tcp.send(target, data)
        relay(client, target, state)

      {:tcp, ^client, data} ->
        relay(client, target, forward(state, data, target, client))

      {:tcp, ^target, data} ->
        :gen_tcp.send(client, data)
        relay(client, target, state)

      {:tcp_closed, ^target} ->
        _passive = :inet.setopts(client, active: false)
        finish(client, "")

      {:tcp_closed, ^client} ->
        :gen_tcp.close(target)

      {:tcp_error, _socket, _reason} ->
        :gen_tcp.close(target)
    end
  end

  # The last bytes of the proxy, the end of its data, and a read to the
  # close of the client.
  defp finish(client, answer) do
    :gen_tcp.send(client, answer)
    :gen_tcp.shutdown(client, :write)
    drain(client)
  end

  defp drain(client) do
    case :gen_tcp.recv(client, 0) do
      {:ok, _data} -> drain(client)
      {:error, _closed} -> :ok
    end
  end
end
