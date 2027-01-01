if Code.ensure_loaded?(Plug.Conn) do
  defmodule Web.Internal.PlugExchange do
    @moduledoc false
    # One exchange of `Web.call/2`: a request of Plug to the callback
    # `fetch/2` of a handler, and the response of the handler. See
    # `Web.Internal.FetchEvent` for the processes, and
    # `tla/ServerExchange.tla`.
    #
    # This module has the part of C, the process of the conn: the process
    # that calls `Web.call/2`. Only C calls `Plug.Conn`. It reads the body of
    # the request for the other processes, and sends the response. A server
    # can use one process for many requests (keep-alive), thus C keeps
    # nothing of the exchange at the end.

    alias Plug.Conn
    alias Plug.Conn.WrapperError
    alias Plug.Parsers.RequestTooLargeError
    alias Web.DOMException
    alias Web.Internal.Address
    alias Web.Internal.FetchEvent
    alias Web.Internal.WebSocket.Accept
    alias Web.Internal.WebSocket.Cowboy
    alias Web.Internal.WebSocket.Server
    alias Web.ReadableStream
    alias Web.TypeError
    alias Web.URL
    alias Web.URL.Encoding

    # The forbidden methods of the Fetch Standard: a request cannot have
    # them.
    @forbidden_methods ["CONNECT", "TRACE", "TRACK"]

    # The characters that end the host in a URL, or that the URL parser
    # removes. A host of the conn with one of them gives a URL with a
    # different host, path, or query than the conn.
    @host_ends ["/", "?", "#", "@", "\\", " ", "\t", "\n", "\r"]

    @default_read_body [length: 65_536, read_length: 65_536]

    # The time with no message after which C hibernates.
    @idle 1_000

    # The adapters of the servers that call the callbacks of the behaviour
    # `WebSock` after `Plug.Conn.upgrade_adapter/3`. Cowboy has different
    # callbacks: see `Web.Internal.WebSocket.Cowboy`.
    @web_sock_adapters [Bandit.Adapter, Plug.Adapters.Test.Conn]

    @read_before "A plug before the plug Web read the body of the request, for example " <>
                   "Plug.Parsers: the handler cannot read it. Put the plug Web before " <>
                   "Plug.Parsers, or take the parser of this content type (such as :json) " <>
                   "out of the parsers of the endpoint."

    @no_handler "The plug Web has no handler. Name it in the options of the plug, for " <>
                  "example `plug Web, MyApp`, or in the setting :service_worker of :web."

    @doc """
    Runs the exchange of `conn` with `handler`, in the process of the conn.
    Returns the conn, halted, with its response sent. When the handler gives
    `nil`, returns the conn for the next plug.

    `options` has `:max_body_size`, the largest number of bytes of the body of
    the request that the handler can read, or `:infinity`, and `:web_socket`,
    the options for the WebSockets: see `Web.Application.web_socket/2`. With the
    handler `nil`, the service worker of the setting `:service_worker` gets the
    request.
    """
    def run(%Conn{} = conn, handler, options) do
      handler = handler!(handler)

      if String.upcase(conn.method) in @forbidden_methods do
        refuse(conn, 501)
      else
        case request_url(conn) do
          nil -> refuse(conn, 400)
          url -> start(conn, handler, options, url)
        end
      end
    end

    # The handler, and the context of its code. A request of the code of the
    # service worker goes to the network: see
    # `Web.Dispatcher.HTTP.ServiceWorker`.
    defp handler!(nil) do
      handler = Web.Application.service_worker() || raise ArgumentError, @no_handler
      {handler, FetchEvent.worker_context(FetchEvent.context())}
    end

    defp handler!(handler), do: {handler, FetchEvent.context()}

    # A response with no call of the handler. A forbidden method gets 501,
    # not 405: a 405 must name the methods of the resource (RFC 9110,
    # section 15.5.6), and only the handler knows them.
    defp refuse(conn, status), do: conn |> Conn.send_resp(status, "") |> Conn.halt()

    # The URL of the request, or `nil` when the client is at fault. The host
    # of the conn comes from the client: a host that is empty (an HTTP/1.0
    # request with no field `Host`), that has a character of `@host_ends`,
    # or that the URL parser refuses, gives `nil`. An IPv6 address of
    # `Plug.Test` has no brackets.
    #
    # The URL parser also changes some paths: it takes the segments `..` and
    # `%2e%2e` away, a `\\` is a `/`, and a `#` ends the path. Plug does not.
    # Such a request gives `nil`: a plug before or after this one, for
    # example a check of `/admin`, must see the same path as the handler.
    defp request_url(%Conn{host: host} = conn) do
      if host != "" and not String.contains?(host, @host_ends) do
        host =
          if String.contains?(host, ":") and not String.starts_with?(host, "["),
            do: "[#{host}]",
            else: host

        url = URL.parse(Conn.request_url(%{conn | host: host}))
        if url && same_target?(conn, url), do: url
      end
    end

    # TRUE when the URL has the path and the query of the conn. The URL
    # parser can percent-encode a character: that does not change them. A
    # `#` in the path or in the query starts the fragment, and changes them.
    defp same_target?(conn, url) do
      query = if conn.query_string == "", do: "", else: "?" <> conn.query_string

      same_text?(conn.request_path, URL.pathname(url)) and same_text?(query, URL.search(url))
    end

    defp same_text?(text, text), do: true

    defp same_text?(text, url_text),
      do: Encoding.percent_decode(text) == Encoding.percent_decode(url_text)

    # -------------------------------------------------------------------------
    # C
    # -------------------------------------------------------------------------

    defp start(conn, {handler, context}, options, url) do
      {init, conn} = request_init(conn, url)

      event =
        FetchEvent.start(%{
          handler: handler,
          request: &request(init, options.web_socket, &1, &2),
          info: socket_info(conn),
          head: &{&1.status, Web.Headers.to_list(&1.headers)},
          context: context
        })

      %{
        conn: conn,
        event: event,
        phase: :head,
        # The error of a read that failed, or `nil`.
        gone: nil,
        # The number of bytes of the body of the request that the reads
        # took, and the largest number. `:infinity` is larger than each
        # integer in the term order.
        size: 0,
        limit: options.max_body_size
      }
      |> loop()
      |> finish()
    end

    # The loop of C. C serves the reads of the body of the request in each
    # phase: the source of a stream body can read the body of the request.
    # Returns `{:return, s, abort?}` when the conn has its response,
    # `{:next, s}` when the next plug gets the conn, `{:upgrade, s}` when the
    # connection is a WebSocket after the return of the plug, or `{:raise, s,
    # kind, reason, stacktrace}`.
    #
    # After a short time with no message, C hibernates: the stream of a
    # response can wait for its next chunk for a long time.
    defp loop(%{event: event} = s, idle \\ @idle) do
      %{exchange: exchange, h_monitor: h_monitor, read: read} = event

      receive do
        # The stream body of the response.
        {[:alias | ^read], reply} ->
          take_body(s, reply)

        {^exchange, :read, reply} ->
          s |> serve_read(reply) |> continue()

        {^exchange, :head, {status, headers}, body} ->
          take_head(s, status, headers, body)

        {^exchange, :next} ->
          take_next(s)

        {^exchange, :upgrade, upgrade} ->
          take_upgrade(s, upgrade)

        {^exchange, :failure, kind, reason, stacktrace} ->
          fail(s, kind, reason, stacktrace)

        # H stopped. Its messages came before this message.
        {:DOWN, ^h_monitor, :process, _pid, reason} ->
          fail(s, :exit, reason, [])

        {:DOWN, ^read, :process, _pid, reason} ->
          fail_body(s, FetchEvent.body_stopped(reason))
      after
        idle ->
          hibernate()
          loop(s, :infinity)
      end
    end

    # Plug keeps the message `{:plug_conn, :sent}` in the mailbox of C after
    # the head of the response. A process with a message does not hibernate:
    # C takes the message for that time.
    defp hibernate do
      sent? =
        receive do
          {:plug_conn, :sent} -> true
        after
          0 -> false
        end

      :erlang.hibernate()
      if sent?, do: send(self(), {:plug_conn, :sent})
    end

    defp continue(%{} = s), do: loop(s)
    defp continue(result), do: result

    # After the failure of a read before the head, C sends nothing: the
    # client is gone. It raises the error of the read.
    defp take_head(%{gone: {kind, reason, stacktrace}} = s, _status, _headers, _body),
      do: {:raise, s, kind, reason, stacktrace}

    defp take_head(s, status, headers, body) do
      :ok = check_status(s.conn, status)

      s.conn
      |> put_headers(headers)
      |> write_head(status, body)
    catch
      kind, reason -> {:raise, s, kind, reason, __STACKTRACE__}
    else
      {:bytes, conn} ->
        {:return, %{s | conn: conn}, false}

      {:stream, reader, conn} ->
        loop(%{s | conn: conn, phase: :body, event: FetchEvent.read_body(s.event, reader)})
    end

    # A `Web.Response` can have each status from 200 to 599, and Plug knows
    # only the statuses with a registered text, and those of its setting
    # `:statuses`. HTTP/1 sends the text, and the servers ask Plug for it: the
    # error of Plug tells the setting. This check comes before the server
    # starts the response. Without it, the client of a stream body gets no
    # response: Bandit marks the response as sent before it asks for the text.
    # HTTP/2 has no text.
    defp check_status(conn, status) do
      if Conn.get_http_protocol(conn) in [:"HTTP/1.0", :"HTTP/1.1"],
        do: _text = Conn.Status.reason_phrase(status)

      :ok
    end

    # The handler gave no response: the conn goes to the next plug. After the
    # failure of a read, there is no client. After a read, the next plug
    # cannot get the complete body: this is an error, as for a `fetch` of a
    # request with a used body. With no error, the next plug would get a body
    # that looks complete.
    defp take_next(%{gone: {kind, reason, stacktrace}} = s),
      do: {:raise, s, kind, reason, stacktrace}

    defp take_next(%{size: size} = s) when size > 0 do
      message =
        "The handler gave nil after a read of the body of the request: " <>
          "the next plug cannot read the body."

      {:raise, s, :error, %TypeError{message: message}, []}
    end

    defp take_next(s), do: {:next, s}

    # The handler gave a WebSocket of the request. The server sends the
    # response 101 after the return of the plug, and then the process of the
    # connection runs the callbacks of `Web.Internal.WebSocket.Server`: the
    # exchange continues until the end of the connection. When the server
    # cannot do the upgrade, C tells the engine of the socket: C can continue
    # with the next request of the connection, thus its stop does not tell it.
    # See `tla/WebSocketUpgrade.tla`.
    defp take_upgrade(s, upgrade) do
      state = Server.new(upgrade, s.event)
      {pid, arguments} = callbacks!(s.conn.adapter, state)

      {pid,
       s.conn
       |> put_protocol(upgrade.protocol)
       |> Conn.upgrade_adapter(:websocket, arguments)}
    catch
      kind, reason ->
        send(upgrade.engine, {upgrade.ref, :failed})
        {:raise, s, kind, reason, __STACKTRACE__}
    else
      {pid, conn} ->
        FetchEvent.upgraded(s.event, upgrade.engine)
        send(upgrade.engine, {upgrade.ref, {:upgrade, pid}})
        {:upgrade, %{s | conn: conn}}
    end

    # The process of the connection, and the callbacks for the server.
    defp callbacks!({adapter, _state}, state) when adapter in @web_sock_adapters,
      do: {self(), {Server, state, Server.options(state)}}

    # Cowboy runs a plug in a process of the request. The field `:pid` is the
    # process of the connection.
    defp callbacks!({Plug.Cowboy.Conn, %{pid: pid}}, state),
      do: {pid, {Cowboy, state, Cowboy.options(state)}}

    defp callbacks!({adapter, _state}, _server) do
      raise TypeError,
            "A handler can accept a WebSocket only with the servers Bandit and Cowboy, " <>
              "got the adapter: #{inspect(adapter)}."
    end

    defp put_protocol(conn, ""), do: conn

    defp put_protocol(conn, protocol),
      do: Conn.put_resp_header(conn, "sec-websocket-protocol", protocol)

    defp write_head(conn, status, {:bytes, bytes}),
      do: {:bytes, Conn.send_resp(conn, status, bytes || "")}

    defp write_head(conn, status, {:stream, reader}),
      do: {:stream, reader, Conn.send_chunked(conn, status)}

    # The headers of the response take the place of the headers of the conn
    # with the same names. The other headers of the conn stay, for example
    # the headers of a plug that came before.
    defp put_headers(conn, headers) do
      names = Map.new(headers, fn {name, _value} -> {name, true} end)
      kept = Enum.reject(conn.resp_headers, fn {name, _value} -> Map.has_key?(names, name) end)
      %{conn | resp_headers: kept ++ headers}
    end

    defp take_body(s, reply) do
      case FetchEvent.chunk(s.event, reply) do
        {:chunk, data, event} -> %{s | event: event} |> take_chunk(data) |> continue()
        {:end, event} -> {:return, %{s | event: event}, false}
        {:error, reason, event} -> fail_body(%{s | event: event}, reason)
      end
    end

    # The stream body errored.
    defp fail_body(s, reason) when is_exception(reason), do: fail(s, :error, reason, [])
    defp fail_body(s, reason), do: fail(s, :throw, reason, [])

    defp take_chunk(s, data) do
      case Conn.chunk(s.conn, data) do
        {:ok, conn} ->
          %{s | conn: conn, event: FetchEvent.read_next(s.event)}

        # The client is gone.
        {:error, _reason} ->
          {:return, s, true}
      end
    catch
      kind, reason -> {:raise, s, kind, reason, __STACKTRACE__}
    end

    # The handler failed, or H stopped. C raises the error: the server
    # handles it as the failure of a plug. Before the head, it sends a
    # response of status 500. After the head, the response has no end.
    defp fail(%{gone: {kind, reason, stacktrace}} = s, _kind, _reason, _stacktrace),
      do: {:raise, s, kind, reason, stacktrace}

    # The handler did not handle the error of a request that is not a
    # handshake of a WebSocket, or of a body that is too large: the client is
    # at fault. The first one has its own response, with the fields of RFC
    # 6455 and RFC 9110. The error of Plug gives the status 413.
    defp fail(%{limit: limit} = s, kind, reason, stacktrace) do
      refusal = if s.phase == :head, do: Accept.refusal(reason)

      cond do
        refusal != nil ->
          {:return, %{s | conn: send_refusal(s.conn, refusal)}, false}

        limit != :infinity and reason == size_error(limit) ->
          {:raise, s, :error, %RequestTooLargeError{message: reason.message}, stacktrace}

        true ->
          {:raise, s, kind, reason, stacktrace}
      end
    end

    defp send_refusal(conn, {status, headers, text}) do
      conn
      |> put_headers([{"content-type", "text/plain; charset=utf-8"} | headers])
      |> Conn.send_resp(status, text)
    end

    # A read of the conn for a pull of the body of the request. After the
    # end of the body, or after a failure, the stream of the body does not
    # pull again. A body whose `Content-Length` is larger than the limit
    # fails at its first read, and the conn gives no bytes of it.
    defp serve_read(%{size: 0} = s, reply) do
      if content_length(s.conn) > s.limit, do: too_large(s, reply), else: read_conn(s, reply)
    end

    defp serve_read(s, reply), do: read_conn(s, reply)

    defp read_conn(s, reply) do
      case Conn.read_body(s.conn, read_body_options()) do
        {:ok, data, conn} ->
          take_data(s, reply, conn, :ok, data)

        {:more, data, conn} ->
          take_data(s, reply, conn, :more, data)

        {:error, :timeout} ->
          read_failed(s, reply, :error, %Plug.TimeoutError{}, [])

        {:error, reason} ->
          read_failed(s, reply, :error, %Plug.BadRequestError{message: read_message(reason)}, [])
      end
    catch
      kind, reason -> read_failed(s, reply, kind, reason, __STACKTRACE__)
    end

    defp take_data(s, reply, conn, tag, data) do
      s = %{s | conn: conn, size: s.size + byte_size(data)}

      cond do
        s.size > s.limit ->
          too_large(s, reply)

        tag == :ok and s.size == 0 and read_before?(conn) ->
          FetchEvent.answer(reply, {:error, %TypeError{message: @read_before}})
          s

        true ->
          FetchEvent.answer(reply, {tag, data})
          s
      end
    end

    # The read of the handler fails, and the client is still there: the
    # handler can send its own response.
    defp too_large(s, reply) do
      FetchEvent.answer(reply, {:error, size_error(s.limit)})
      s
    end

    defp size_error(limit) do
      %TypeError{
        message:
          "The body of the request is larger than the option :max_body_size " <>
            "of the plug Web (#{limit} bytes).",
        cause: {:max_body_size, limit}
      }
    end

    # TRUE when a plug before this one read the body, thus the conn gives no
    # bytes: the request has a body, or the plug `Plug.Parsers` made fields
    # from it. Without this check, the handler would get an empty body that
    # looks complete.
    defp read_before?(conn), do: content_length(conn) > 0 or parsed?(conn)

    defp parsed?(%Conn{body_params: params}), do: not is_struct(params) and params != %{}

    # The server examines the value: a value that is not a number is only
    # possible in a test.
    defp content_length(conn) do
      with [value | _rest] <- Conn.get_req_header(conn, "content-length"),
           {length, ""} <- Integer.parse(value) do
        length
      else
        _no_length -> 0
      end
    end

    defp read_message(reason), do: "could not read the request body: #{inspect(reason)}"

    # The client is gone, or it sent a body that is not valid. C aborts the
    # signal. During the response, C ends the exchange. Before the head, the
    # code of the handler runs: C waits for the end of that code, and then
    # raises the error of the read.
    defp read_failed(s, reply, kind, reason, stacktrace) do
      FetchEvent.answer(reply, {:error, reason})

      case s.phase do
        :head ->
          :ok = FetchEvent.abort(s.event)
          %{s | gone: {kind, reason, stacktrace}}

        :body ->
          {:raise, s, kind, reason, stacktrace}
      end
    end

    defp read_body_options do
      Keyword.merge(@default_read_body, Application.get_env(:web, :read_body_options, []))
    end

    # The end of the exchange. The server can use the process of C for the
    # next request of the connection. A read in the mailbox gets its answer
    # from W. When the response is not complete, W aborts the signal.
    defp finish({:return, s, abort?}) do
      end_exchange(s, abort?)
      Conn.halt(s.conn)
    end

    # The exchange ends with the WebSocket: see `take_upgrade/2`.
    defp finish({:upgrade, s}), do: Conn.halt(s.conn)

    defp finish({:next, s}) do
      end_exchange(s, false)
      s.conn
    end

    defp finish({:raise, s, kind, reason, stacktrace}) do
      end_exchange(s, true)
      WrapperError.reraise(s.conn, kind, reason, stacktrace)
    end

    defp end_exchange(s, abort?) do
      abort = if abort?, do: {:abort, DOMException.abort_error()}
      FetchEvent.stop(s.event, abort)
    end

    # -------------------------------------------------------------------------
    # The request
    # -------------------------------------------------------------------------

    defp request_init(conn, url) do
      {body?, conn} = body?(conn)

      init = %{
        method: conn.method,
        url: url,
        headers: request_headers(conn.req_headers),
        body?: body?,
        http_version: Conn.get_http_protocol(conn)
      }

      {init, conn}
    end

    # The fields `Cookie` become one field, with "; " between the values, as
    # HTTP/2 does (RFC 9113, section 8.2.3). `Web.Headers` puts ", " between
    # the values of a name, and ", " can be in the value of a cookie.
    defp request_headers(headers) do
      case for {"cookie", value} <- headers, do: value do
        [_first, _second | _rest] = cookies ->
          Enum.reject(headers, &match?({"cookie", _value}, &1)) ++
            [{"cookie", Enum.join(cookies, "; ")}]

        _one_or_none ->
          headers
      end
    end

    # A request of the method GET or HEAD has no body, as in the Fetch
    # Standard. An HTTP/1 request has a body only with the header
    # `content-length` or `transfer-encoding` (RFC 9112, section 6.3). A
    # conn of HTTP/1 with no such header can have a body all the same, as
    # the conn of `Plug.Test`: a read of no bytes tells it. That read does
    # not wait, because the server has no body to wait for. Returns the
    # result and the conn.
    defp body?(conn) do
      cond do
        String.upcase(conn.method) in ["GET", "HEAD"] -> {false, conn}
        Conn.get_req_header(conn, "content-length") == ["0"] -> {false, conn}
        Conn.get_req_header(conn, "content-length") != [] -> {true, conn}
        Conn.get_req_header(conn, "transfer-encoding") != [] -> {true, conn}
        Conn.get_http_protocol(conn) in [:"HTTP/1.0", :"HTTP/1.1"] -> unframed_body?(conn)
        true -> {true, conn}
      end
    end

    defp unframed_body?(conn) do
      case Conn.read_body(conn, length: 0) do
        {:more, _data, conn} -> {true, conn}
        {:ok, _data, conn} -> {parsed?(conn), conn}
        {:error, _reason} -> {false, conn}
      end
    end

    # The `SocketInfo` of the connection. The `alpn` is `"h2"` for HTTP/2
    # with TLS. Plug does not give the protocol of the ALPN of HTTP/1.1.
    defp socket_info(conn) do
      %{
        remote_address: remote_address(conn.remote_ip, Conn.get_peer_data(conn)),
        local_address: format(Conn.get_sock_data(conn)),
        alpn: alpn(conn)
      }
    end

    # The address of the client is `conn.remote_ip`: a plug before this one
    # can set it, for example from the header `Forwarded` of a proxy. When
    # it is not the address of the peer, the port of the client is not
    # known, and the address has no port.
    defp remote_address(ip, %{address: ip} = peer), do: format(peer)

    defp remote_address(ip, _peer) when is_tuple(ip) and tuple_size(ip) in [4, 8],
      do: ip |> :inet.ntoa() |> List.to_string()

    defp remote_address(_ip, peer), do: format(peer)

    defp format(%{address: address, port: port})
         when is_tuple(address) and tuple_size(address) in [4, 8],
         do: Address.format(address, port)

    defp format(_data), do: nil

    defp alpn(%Conn{scheme: :https} = conn) do
      if Conn.get_http_protocol(conn) == :"HTTP/2", do: "h2"
    end

    defp alpn(_conn), do: nil

    # The request for the handler, in H.
    defp request(init, web_socket, signal, keeper) do
      body = if init.body?, do: request_body(keeper)
      options = [method: init.method, headers: init.headers, signal: signal]
      options = if body, do: options ++ [body: body, duplex: "half"], else: options
      request = Web.Request.new(init.url, options)

      %{
        request
        | headers: Web.Headers.__immutable__(request.headers),
          upgrade: {elem(keeper, 1), init.http_version, self(), web_socket}
      }
    end

    # The body of the request: a byte stream, as the Fetch Standard
    # specifies. It has no process until a stream read needs one: a body
    # function, such as `Web.Request.text/1`, reads the parts in its own
    # process, with no stream process. Each read of a part asks C for the
    # next part of the body, and waits for the answer, or for the end of the
    # exchange. C reads only for a read of the stream. See
    # `Web.Internal.LazyStream`.
    defp request_body(keeper) do
      ReadableStream.__byte_enumerable__(
        Stream.resource(fn -> :more end, &next_part(&1, keeper), fn _state -> :ok end)
      )
    end

    # A part with no bytes gives no chunk: the read asks again, because the
    # reader waits for a chunk. After the end of the body, or after a
    # failure, the stream does not read again.
    defp next_part(:ended, _keeper), do: {:halt, :ended}

    defp next_part(:more, keeper) do
      case FetchEvent.read(keeper) do
        {:more, ""} ->
          next_part(:more, keeper)

        {:more, data} ->
          {[data], :more}

        {:ok, ""} ->
          {:halt, :ended}

        {:ok, data} ->
          {[data], :ended}

        # A body that is too large, or that a different plug read.
        {:error, %TypeError{} = error} ->
          raise error

        {:error, reason} ->
          raise TypeError, "The body of the request is not complete: #{error_text(reason)}"
      end
    end

    defp error_text(reason) when is_exception(reason), do: Exception.message(reason)
    defp error_text(reason), do: inspect(reason)
  end
end
