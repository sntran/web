if Code.ensure_loaded?(Plug.Conn) do
  defmodule Web.Internal.PlugExchange do
    @moduledoc false
    # One exchange of `Web.call/2`: a request of Plug to the callback
    # `fetch/2` of a handler, and the response of the handler. See
    # `tla/ServerExchange.tla`.
    #
    # Three processes do the exchange:
    #
    #   * C, the process of the conn: the process that calls `Web.call/2`.
    #     Only C calls `Plug.Conn`. It reads the body of the request for the
    #     other processes, and sends the response. A server can use one
    #     process for many requests (keep-alive), thus C keeps nothing of the
    #     exchange: all the messages of the exchange go to an alias of C. At
    #     the end, C removes the alias, and the messages that come after it
    #     have no effect.
    #   * W, the watcher. It has the controller of the signal of the
    #     request. When C stops before the end of the exchange, or when C
    #     tells it, W aborts the signal. The signal has a process only when
    #     something waits for the abort: see `Web.AbortSignal`. The abort
    #     listeners run in a new process: W runs no code of the user, thus it
    #     answers each message at once.
    #   * H, the handler process. It makes the request, and calls `fetch/2`.
    #     It owns the streams and the promises of the handler. It sends the
    #     head of the response to C. For a stream body, it reads the chunks,
    #     and sends each chunk to C. It waits for the acknowledgement of C
    #     before the next chunk.
    #
    # W is also the keeper of the event of the handler: it has the promises
    # of `Web.ExtendableEvent.wait_until/2`. The promises stop with their
    # owner H. Thus H does not stop at the end of the exchange: it tells W
    # that it is idle, and W tells it to stop. W does this when the exchange
    # ended, the abort listeners ended, and each promise settled. The event
    # is active until then. C does not wait for the promises: the server can
    # use it for the next request. See `Web.Internal.Lifetime`.
    #
    # C starts H, which waits, and then W, which knows H from its start.
    # Then C tells H to call the handler. Thus W knows H before the handler
    # uses the event or the signal. The three processes have no links. Each
    # one monitors the others that it needs.

    alias Plug.Conn
    alias Plug.Conn.WrapperError
    alias Plug.Parsers.RequestTooLargeError
    alias Web.AbortController
    alias Web.AbortSignal
    alias Web.DOMException
    alias Web.ExtendableEvent
    alias Web.Internal.Address
    alias Web.Internal.Bytes
    alias Web.Internal.LazyStream
    alias Web.Internal.Lifetime
    alias Web.Internal.Secret
    alias Web.ReadableStream
    alias Web.ReadableStreamDefaultReader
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

    # The pump takes the chunks of the stream body in its queue, up to this
    # number, and sends them to C in one message.
    @batch 64

    @default_read_body [length: 65_536, read_length: 65_536]

    @read_before "A plug before the plug Web read the body of the request, for example " <>
                   "Plug.Parsers: the handler cannot read it. Put the plug Web before " <>
                   "Plug.Parsers, or take the parser of this content type (such as :json) " <>
                   "out of the parsers of the endpoint."

    @doc """
    Runs the exchange of `conn` with `handler`, in the process of the conn.
    Returns the conn, halted, with its response sent. When the handler gives
    `nil`, returns the conn for the next plug.

    `limit` is the largest number of bytes of the body of the request that
    the handler can read, or `:infinity`.
    """
    def run(%Conn{} = conn, handler, limit) do
      if String.upcase(conn.method) in @forbidden_methods do
        refuse(conn, 501)
      else
        case request_url(conn) do
          nil -> refuse(conn, 400)
          url -> start(conn, handler, limit, url)
        end
      end
    end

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

    defp start(conn, handler, limit, url) do
      exchange = :erlang.alias([:explicit_unalias])
      {init, conn} = request_init(conn, url)
      c = self()
      context = {[c | Process.get(:"$callers", [])], Logger.metadata()}
      controller = AbortController.new()
      signal = controller.signal
      h = spawn(fn -> handle(c, exchange, handler, init, signal, context) end)
      h_monitor = Process.monitor(h)
      w = spawn(fn -> watch(c, h, exchange, controller, context) end)
      send(h, {exchange, :start, w})

      %{
        conn: conn,
        exchange: exchange,
        w: w,
        h: h,
        h_monitor: h_monitor,
        phase: :head,
        # The error of a read that failed, or `nil`.
        gone: nil,
        # The number of bytes of the body of the request that the reads
        # took, and the largest number. `:infinity` is larger than each
        # integer in the term order.
        size: 0,
        limit: limit
      }
      |> loop()
      |> finish()
    end

    # The loop of C. C serves the reads of the body of the request in each
    # phase: the source of a stream body can read the body of the request.
    # Returns `{:return, s, abort?}` when the conn has its response,
    # `{:next, s}` when the next plug gets the conn, or `{:raise, s, kind,
    # reason, stacktrace}`.
    defp loop(%{exchange: exchange, h_monitor: h_monitor} = s) do
      receive do
        {^exchange, :read, reply} ->
          s |> serve_read(reply) |> continue()

        {^exchange, :head, status, headers, body} ->
          take_head(s, status, headers, body)

        {^exchange, :next} ->
          take_next(s)

        {^exchange, :failure, kind, reason, stacktrace} ->
          fail(s, kind, reason, stacktrace)

        {^exchange, :chunk, data} ->
          s |> take_chunk(data) |> continue()

        {^exchange, :end} ->
          {:return, s, false}

        {^exchange, :error, kind, reason, stacktrace} ->
          fail(s, kind, reason, stacktrace)

        # H stopped. Its messages came before this message.
        {:DOWN, ^h_monitor, :process, _pid, reason} ->
          fail(s, :exit, reason, [])
      end
    end

    defp continue(%{} = s), do: loop(s)
    defp continue(result), do: result

    # After the failure of a read before the head, C sends nothing: the
    # client is gone. It raises the error of the read.
    defp take_head(%{gone: {kind, reason, stacktrace}} = s, _status, _headers, _body),
      do: {:raise, s, kind, reason, stacktrace}

    defp take_head(s, status, headers, body) do
      s.conn
      |> put_headers(headers)
      |> write_head(status, body)
    catch
      kind, reason -> {:raise, s, kind, reason, __STACKTRACE__}
    else
      {:bytes, conn} -> {:return, %{s | conn: conn}, false}
      {:stream, conn} -> loop(%{s | conn: conn, phase: :body})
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

    defp write_head(conn, status, {:bytes, bytes}),
      do: {:bytes, Conn.send_resp(conn, status, bytes)}

    defp write_head(conn, status, :stream), do: {:stream, Conn.send_chunked(conn, status)}

    # The headers of the response take the place of the headers of the conn
    # with the same names. The other headers of the conn stay, for example
    # the headers of a plug that came before.
    defp put_headers(conn, headers) do
      names = Map.new(headers, fn {name, _value} -> {name, true} end)
      kept = Enum.reject(conn.resp_headers, fn {name, _value} -> Map.has_key?(names, name) end)
      %{conn | resp_headers: kept ++ headers}
    end

    defp take_chunk(%{h: h, exchange: exchange} = s, data) do
      case Conn.chunk(s.conn, data) do
        {:ok, conn} ->
          send(h, {exchange, :ack})
          %{s | conn: conn}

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

    # The handler did not handle the error of a body that is too large: the
    # client is at fault. The error of Plug gives the status 413.
    defp fail(%{limit: limit} = s, kind, reason, stacktrace) do
      if limit != :infinity and reason == size_error(limit),
        do: {:raise, s, :error, %RequestTooLargeError{message: reason.message}, stacktrace},
        else: {:raise, s, kind, reason, stacktrace}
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
          answer(reply, {:error, %TypeError{message: @read_before}})
          s

        true ->
          answer(reply, {tag, data})
          s
      end
    end

    # The read of the handler fails, and the client is still there: the
    # handler can send its own response.
    defp too_large(s, reply) do
      answer(reply, {:error, size_error(s.limit)})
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

    # A message to an alias does not have the alias: the answer has it, thus
    # the reader takes only the answer to its read.
    defp answer(reply, answer), do: send(reply, {reply, answer})

    defp read_message(reason), do: "could not read the request body: #{inspect(reason)}"

    # The client is gone, or it sent a body that is not valid. C aborts the
    # signal. During the response, C ends the exchange. Before the head, the
    # code of the handler runs: C waits for the end of that code, and then
    # raises the error of the read.
    defp read_failed(s, reply, kind, reason, stacktrace) do
      answer(reply, {:error, reason})

      case s.phase do
        :head ->
          send(s.w, {s.exchange, :abort})
          %{s | gone: {kind, reason, stacktrace}}

        :body ->
          {:raise, s, kind, reason, stacktrace}
      end
    end

    defp read_body_options do
      Keyword.merge(@default_read_body, Application.get_env(:web, :read_body_options, []))
    end

    # The end of the exchange: C tells W and H, removes its alias and its
    # monitor, and takes the messages of the exchange from its mailbox: the
    # server can use the process of C for the next request of the
    # connection. A read in the mailbox gets its answer from W. When the
    # response is not complete, W aborts the signal.
    defp finish({:return, s, abort?}) do
      end_exchange(s, abort?)
      Conn.halt(s.conn)
    end

    defp finish({:next, s}) do
      end_exchange(s, false)
      s.conn
    end

    defp finish({:raise, s, kind, reason, stacktrace}) do
      end_exchange(s, true)
      WrapperError.reraise(s.conn, kind, reason, stacktrace)
    end

    defp end_exchange(%{exchange: exchange} = s, abort?) do
      send(s.w, {exchange, :ended, abort?})
      send(s.h, {exchange, :ended})
      :erlang.unalias(exchange)
      Process.demonitor(s.h_monitor, [:flush])
      flush(exchange)
    end

    defp flush(exchange) do
      receive do
        message when is_tuple(message) and elem(message, 0) == exchange ->
          flush(exchange)
      after
        0 -> :ok
      end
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
        info: socket_info(conn)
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

    # -------------------------------------------------------------------------
    # W
    # -------------------------------------------------------------------------

    # W has the controller of the signal of the request. Most handlers do not
    # use that signal: then it has no process.
    #
    # The state of H: `:running`, `:idle` (it did all its work), `:stopping`
    # (W told it to stop), or `:stopped`.
    defp watch(c, h, exchange, controller, context) do
      watch_loop(%{
        exchange: exchange,
        context: context,
        controller: controller,
        c_monitor: Process.monitor(c),
        h: h,
        h_monitor: Process.monitor(h),
        h_state: :running,
        # TRUE after the end of the exchange, or the stop of C.
        ended: false,
        aborted: false,
        # The monitor of the process that runs the abort listeners.
        listeners: nil,
        # The references of the promises of the event that did not settle,
        # as the keys.
        promises: %{},
        # The last read of the body of the request, or `nil`.
        read: nil
      })
    end

    # W stops after H, when the exchange ended and no abort listener runs.
    # An H that a process stopped has no promises: they stopped with it.
    defp watch_loop(%{ended: true, listeners: nil} = w) do
      case w do
        %{h_state: :idle, promises: promises} ->
          if promises == %{}, do: stop_handler(w), else: watch_next(w)

        %{h_state: :stopped} ->
          :ok

        _running_or_stopping ->
          watch_next(w)
      end
    end

    defp watch_loop(w), do: watch_next(w)

    defp stop_handler(w) do
      send(w.h, {w.exchange, :stop})
      watch_next(%{w | h_state: :stopping})
    end

    defp watch_next(%{exchange: exchange, c_monitor: c_monitor, h_monitor: h_monitor} = w) do
      %{listeners: listeners, promises: promises} = w

      receive do
        {^exchange, :abort} ->
          w |> abort() |> watch_loop()

        {^exchange, :ended, abort?} ->
          Process.demonitor(c_monitor, [:flush])
          w = if abort?, do: abort(w), else: w
          w |> ended() |> watch_loop()

        {^exchange, :add, reply, promise} ->
          w |> add_promise(reply, promise) |> watch_loop()

        {^exchange, :idle} ->
          watch_loop(%{w | h_state: :idle})

        {^exchange, :read, reply} ->
          w |> watch_read(reply) |> watch_loop()

        {:web_promise, ref, :settled} ->
          watch_loop(%{w | promises: Map.delete(promises, ref)})

        # C stopped before the end of the exchange.
        {:DOWN, ^c_monitor, :process, _pid, _reason} ->
          w |> abort() |> ended() |> watch_loop()

        {:DOWN, ^h_monitor, :process, _pid, _reason} ->
          watch_loop(%{w | h_state: :stopped})

        {:DOWN, ^listeners, :process, _pid, _reason} ->
          watch_loop(%{w | listeners: nil})

        # A promise stopped, for example with its owner.
        {:DOWN, ref, :process, _pid, _reason} ->
          watch_loop(%{w | promises: Map.delete(promises, ref)})
      end
    end

    # The end of the exchange, or the stop of C: C answers no read any more.
    # The body has one read at a time: W keeps the last read, and answers it
    # now. When C answered it before, the answer of W has no effect.
    defp ended(w) do
      if w.read, do: answer(w.read, {:error, :closed})
      %{w | ended: true, read: nil}
    end

    defp watch_read(%{ended: true} = w, reply) do
      answer(reply, {:error, :closed})
      w
    end

    defp watch_read(w, reply), do: %{w | read: reply}

    # The signal is aborted before W continues: thus the handler that finds
    # the end of the exchange reads the signal as aborted. The abort
    # listeners run in a new process, with the context of C. The promises
    # that they make belong to H, as the promises of the handler: thus a
    # listener can give them to the event.
    defp abort(%{aborted: true} = w), do: w

    defp abort(%{context: context, h: h} = w) do
      monitor =
        AbortSignal.__signal_abort_later__(w.controller, DOMException.abort_error(), fn ->
          put_context(context)
          Web.Promise.put_owner(h)
        end)

      %{w | aborted: true, listeners: monitor}
    end

    # The event is active until W tells H to stop.
    defp add_promise(%{h_state: state} = w, reply, promise) when state in [:running, :idle],
      do: %{w | promises: Lifetime.add(w.promises, reply, promise)}

    defp add_promise(w, reply, _promise) do
      Lifetime.refuse(reply)
      w
    end

    defp put_context({callers, metadata}) do
      Process.put(:"$callers", callers)
      Logger.metadata(metadata)
    end

    # -------------------------------------------------------------------------
    # H
    # -------------------------------------------------------------------------

    # When C stops before it starts H, the handler gets no call.
    defp handle(c, exchange, handler, init, signal, context) do
      c_monitor = Process.monitor(c)

      receive do
        {^exchange, :start, w} ->
          put_context(context)
          s = %{exchange: exchange, w: w, c_monitor: c_monitor}
          handle(handler, init, signal, s)

        {:DOWN, ^c_monitor, :process, _pid, _reason} ->
          :ok
      end
    end

    defp handle(handler, init, signal, %{w: w, exchange: exchange} = s) do
      event = ExtendableEvent.__create__("fetch", init.info, {w, exchange})

      outcome =
        try do
          request = request(init, signal, s)
          {:fulfilled, call(handler, request, event)}
        catch
          kind, reason -> {:failure, kind, reason, __STACKTRACE__}
        end

      outcome |> settle() |> respond(s)
      # H did all its work, and the exchange ended. It stays until W tells it
      # to stop, because it owns the promises of the event.
      Lifetime.finish({w, exchange})
    end

    defp call(handler, request, event) when is_atom(handler), do: handler.fetch(request, event)
    defp call(handler, request, event), do: handler.(request, event)

    defp request(init, signal, s) do
      body = if init.body?, do: request_body(s)
      options = [method: init.method, headers: init.headers, signal: signal]
      options = if body, do: options ++ [body: body, duplex: "half"], else: options
      request = Web.Request.new(init.url, options)
      %{request | headers: Web.Headers.__immutable__(request.headers)}
    end

    # The body of the request: a byte stream, as the Fetch Standard
    # specifies. It has no process until a stream read needs one: a body
    # function, such as `Web.Request.text/1`, reads the parts in its own
    # process, with no stream process. Each read of a part asks C for the
    # next part of the body, and waits for the answer, or for the end of the
    # exchange. C reads only for a read of the stream. See
    # `Web.Internal.LazyStream`.
    defp request_body(s) do
      ReadableStream.__byte_enumerable__(
        Stream.resource(fn -> :more end, &next_part(&1, s), fn _state -> :ok end)
      )
    end

    # A part with no bytes gives no chunk: the read asks again, because the
    # reader waits for a chunk. After the end of the body, or after a
    # failure, the stream does not read again.
    defp next_part(:ended, _s), do: {:halt, :ended}

    defp next_part(:more, s) do
      case read_part(s) do
        {:more, ""} ->
          next_part(:more, s)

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

    # The read goes to C, which answers it, and to W, which answers it at the
    # end of the exchange. The first answer removes the alias.
    defp read_part(%{exchange: exchange, w: w}) do
      reply = Process.monitor(w, alias: :reply_demonitor)
      send(w, {exchange, :read, reply})
      send(exchange, {exchange, :read, reply})

      receive do
        {^reply, answer} -> answer
        {:DOWN, ^reply, :process, _pid, _reason} -> {:error, :closed}
      end
    end

    defp error_text(reason) when is_exception(reason), do: Exception.message(reason)
    defp error_text(reason), do: inspect(reason)

    # The outcome of the handler. A promise gives its outcome. The promise is
    # a lifetime promise of the event, as the promise of `respondWith()` in
    # the Service Workers Standard: H also waits for it after the stop of C,
    # and then cancels the body of the late response (see `pump/2`).
    defp settle({:fulfilled, %Web.Promise{state: {status, _value} = outcome}})
         when status in [:fulfilled, :rejected],
         do: outcome

    defp settle({:fulfilled, %Web.Promise{pid: pid} = promise}) when is_pid(pid) do
      ref = Web.Promise.__subscribe__(promise)

      receive do
        {:web_promise, ^ref, outcome} -> outcome
        {:DOWN, ^ref, :process, _pid, _reason} -> Web.Promise.wait(promise)
      end
    end

    defp settle(outcome), do: outcome

    defp respond({:failure, kind, reason, stacktrace}, s) do
      send(s.exchange, {s.exchange, :failure, kind, reason, stacktrace})
      wait_end(s)
    end

    defp respond({:rejected, reason}, s), do: respond({:failure, kind(reason), reason, []}, s)

    # As a listener of `fetch` in a Service Worker that does not call
    # `respondWith()`: the request goes on to its default handling.
    defp respond({:fulfilled, nil}, s) do
      send(s.exchange, {s.exchange, :next})
      wait_end(s)
    end

    defp respond({:fulfilled, %Web.Response{type: "error"}}, s),
      do: respond_error("The handler gave a network error.", s)

    defp respond({:fulfilled, %Web.Response{} = response}, s) do
      case response_body(response.body) do
        {:bytes, bytes} ->
          send_head(response, {:bytes, bytes}, s)
          wait_end(s)

        {:reader, reader} ->
          send_head(response, :stream, s)
          pump(reader, s)

        {:error, message} ->
          respond_error(message, s)
      end
    end

    defp respond({:fulfilled, other}, s) do
      respond_error(
        "The handler must give a Web.Response or nil, got: #{Secret.shown(other)}.",
        s
      )
    end

    defp respond_error(message, s) do
      respond({:failure, :error, %TypeError{message: message}, []}, s)
    end

    defp kind(reason) when is_exception(reason), do: :error
    defp kind(_reason), do: :throw

    defp send_head(response, body, %{exchange: exchange}) do
      headers = Web.Headers.to_list(response.headers)
      send(exchange, {exchange, :head, response.status, headers, body})
    end

    # A body of known bytes goes with the head, with no stream process. A
    # body that a read used, or that has a reader, cannot be sent.
    defp response_body(nil), do: {:bytes, ""}

    defp response_body(%ReadableStream{controller_pid: nil, lazy: %LazyStream{} = lazy} = body) do
      with {:bytes, bytes} <- lazy.source,
           :ok <- LazyStream.claim(lazy, :consumed) do
        {:bytes, bytes}
      else
        _other -> response_reader(body)
      end
    end

    defp response_body(body), do: response_reader(body)

    defp response_reader(body) do
      cond do
        ReadableStream.disturbed?(body) -> {:error, "The body of the response is already used."}
        ReadableStream.__locked__(body) -> {:error, "The body of the response is locked."}
        true -> {:reader, ReadableStream.get_reader(body)}
      end
    end

    # The pump reads the chunks of the stream body, and sends them to C. It
    # waits for the acknowledgement of C before the next read. When the
    # exchange ends first, or C stops, the pump cancels the stream.
    defp pump(reader, s) do
      read = Web.Stream.send_request(reader.controller_pid, {:read_batch, reader.lock, @batch})
      wait_read(read, reader, s)
    end

    defp wait_read(read, reader, s) do
      receive do
        {^read, reply} ->
          Process.demonitor(read, [:flush])
          reply |> ReadableStreamDefaultReader.batch_result() |> pumped(reader, s)

        {:DOWN, ^read, :process, _pid, reason} ->
          stream_error(
            %TypeError{message: "The body of the response stopped: #{inspect(reason)}"},
            s
          )

        message ->
          pump_message(message, reader, s, fn -> wait_read(read, reader, s) end)
      end
    end

    defp pumped({:ok, chunks}, reader, s) do
      case chunk_data(chunks) do
        {:ok, []} ->
          pump(reader, s)

        {:ok, data} ->
          send(s.exchange, {s.exchange, :chunk, data})
          wait_ack(reader, s)

        {:error, error} ->
          cancel(reader, error)
          stream_error(error, s)
      end
    end

    defp pumped(:done, _reader, s) do
      send(s.exchange, {s.exchange, :end})
      wait_end(s)
    end

    defp pumped({:error, reason}, _reader, s), do: stream_error(reason, s)

    defp stream_error(reason, s) do
      send(s.exchange, {s.exchange, :error, kind(reason), reason, []})
      wait_end(s)
    end

    # The chunks as iodata, with no chunk of no bytes.
    defp chunk_data(chunks) do
      Enum.reduce_while(chunks, {:ok, []}, fn chunk, {:ok, data} ->
        case Bytes.to_binary(chunk) do
          {:ok, ""} -> {:cont, {:ok, data}}
          {:ok, bytes} -> {:cont, {:ok, [data | bytes]}}
          :error -> {:halt, {:error, chunk_error(chunk)}}
        end
      end)
      |> case do
        {:ok, data} -> {:ok, if(IO.iodata_length(data) == 0, do: [], else: data)}
        error -> error
      end
    end

    defp chunk_error(chunk) do
      %TypeError{
        message:
          "A chunk of the body of the response must be a Web.Uint8Array, got: " <>
            "#{Secret.shown(chunk)}."
      }
    end

    defp wait_ack(reader, %{exchange: exchange} = s) do
      receive do
        {^exchange, :ack} -> pump(reader, s)
        message -> pump_message(message, reader, s, fn -> wait_ack(reader, s) end)
      end
    end

    # A message of the exchange while the pump reads, or waits: the end of
    # the exchange, or the stop of C, stops the pump. H ignores the other
    # messages.
    defp pump_message(message, reader, %{exchange: exchange, c_monitor: c_monitor}, again) do
      case message do
        {^exchange, :ended} -> cancel(reader)
        {:DOWN, ^c_monitor, :process, _pid, _reason} -> cancel(reader)
        _other -> again.()
      end
    end

    defp cancel(reader), do: cancel(reader, DOMException.abort_error())

    # The pump does not need the outcome: a rejection has no report.
    defp cancel(reader, reason),
      do: reader |> ReadableStreamDefaultReader.cancel(reason) |> Web.Promise.__forget__()

    # H waits for the end of the exchange. Its objects stay until C sent the
    # response.
    defp wait_end(%{exchange: exchange, c_monitor: c_monitor}) do
      receive do
        {^exchange, :ended} -> :ok
        {:DOWN, ^c_monitor, :process, _pid, _reason} -> :ok
      end
    end
  end
end
