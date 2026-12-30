defmodule Web.Test.WebSock do
  @moduledoc false

  # The process of a connection, one step at a time. It calls the plug `Web`
  # with a conn of `Plug.Test`, and then the callbacks of the upgrade, as
  # Bandit does: the behaviour `WebSock`. The test is the client.
  #
  #     sock = WebSock.start(fn request, _event -> WebSocket.new(request) end)
  #     WebSock.open(sock)
  #     WebSock.frame(sock, {"text", opcode: :text})
  #     assert_receive {:sock, ^sock, {:push, {:text, "answer"}}}
  #
  # The process sends these messages to the test, as `{:sock, sock, message}`:
  #
  #   * `{:conn, conn}`: the conn that the plug gave;
  #   * `{:options, options}`: the options of the upgrade for the server;
  #   * `{:raised, exception}`: the plug raised. Then the process continues,
  #     as a connection that gets a different request;
  #   * `{:push, message}`: a message of the server for the client;
  #   * `{:close, detail}`: the close frame of the server;
  #   * `{:returned, pending}`: `handle_in/2` returned. `pending` is the number
  #     of frames of the client that the server did not give to a callback.
  #
  # A frame waits in the mailbox while a callback runs, as the bytes of the
  # client in the socket.

  alias Plug.Conn.WrapperError

  @doc """
  Starts the process, and calls the plug `Web` with `handler`. The options:
  `:headers` (more fields of the request, or `nil` for no field), `:conn` (a
  function that changes the conn), and `:url`.
  """
  def start(handler, options \\ []) do
    test = self()
    spawn(fn -> call(test, handler, options) end)
  end

  @doc "The fields of an opening handshake."
  def headers do
    %{
      "connection" => "keep-alive, Upgrade",
      "upgrade" => "websocket",
      "sec-websocket-version" => "13",
      "sec-websocket-key" => Base.encode64("0123456789abcdef")
    }
  end

  @doc "The server sent the response 101: the callback `init/1`."
  def open(sock), do: send(sock, :open)

  @doc "A frame of the client: the callback `handle_in/2`."
  def frame(sock, frame), do: send(sock, {:frame, frame})

  @doc "The close frame of the client."
  def close(sock), do: send(sock, :client_close)

  @doc "The end of the connection, with a reason of the callback `terminate/2`."
  def lose(sock, reason), do: send(sock, {:lose, reason})

  defp call(test, handler, options) do
    conn = conn(options)

    try do
      Web.call(conn, Web.init(handler))
    rescue
      error in WrapperError ->
        tell(test, {:raised, error.reason})
        Process.sleep(:infinity)
    else
      conn ->
        tell(test, {:conn, conn})
        upgraded(test, if(conn.state == :upgraded, do: Plug.Test.sent_upgrades(conn), else: []))
    end
  end

  defp conn(options) do
    fields = Map.merge(headers(), Map.new(Keyword.get(options, :headers, [])))
    conn = Plug.Test.conn(:get, Keyword.get(options, :url, "http://app.example/chat"))

    conn =
      for {name, value} <- fields, value != nil, reduce: conn do
        conn -> %{conn | req_headers: conn.req_headers ++ [{name, value}]}
      end

    Keyword.get(options, :conn, & &1).(conn)
  end

  defp upgraded(_test, []), do: Process.sleep(:infinity)

  defp upgraded(test, [{:websocket, {module, state, options}}]) do
    tell(test, {:options, options})

    receive do
      :open -> state |> module.init() |> continue(%{test: test, module: module})
    end
  end

  defp continue({:ok, state}, s), do: loop(state, s)

  defp continue({:push, messages, state}, s) do
    push(messages, s)
    loop(state, s)
  end

  defp continue({:stop, :normal, detail, state}, s), do: stop(detail, [], state, s)

  defp continue({:stop, :normal, detail, messages, state}, s),
    do: stop(detail, messages, state, s)

  defp push(messages, s), do: messages |> List.wrap() |> Enum.each(&tell(s.test, {:push, &1}))

  defp stop(detail, messages, state, s) do
    push(messages, s)
    s.module.terminate(:normal, state)
    tell(s.test, {:close, detail})
    closing()
  end

  # The server sent its close frame: it waits for the end of the connection.
  defp closing do
    receive do
      :client_close -> exit({:shutdown, :local_closed})
      {:lose, _reason} -> exit({:shutdown, :peer_closed})
    end
  end

  defp loop(state, s) do
    receive do
      {:frame, frame} ->
        result = s.module.handle_in(frame, state)
        tell(s.test, {:returned, pending()})
        continue(result, s)

      :client_close ->
        s.module.terminate(:remote, state)
        exit({:shutdown, :local_closed})

      {:lose, reason} ->
        s.module.terminate(reason, state)
        exit({:shutdown, :peer_closed})

      message ->
        message |> s.module.handle_info(state) |> continue(s)
    end
  end

  defp pending do
    {:messages, messages} = Process.info(self(), :messages)
    Enum.count(messages, &match?({:frame, _frame}, &1))
  end

  defp tell(test, message), do: send(test, {:sock, self(), message})
end
