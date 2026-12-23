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
    #   * W, the watcher. It owns the signal of the request, and it has its
    #     controller. When C stops before the end of the exchange, or when C
    #     tells it, W aborts the signal. The abort listeners run in W.
    #   * H, the handler process. It makes the request, and calls `fetch/2`.
    #     It owns the streams and the promises of the handler. It sends the
    #     head of the response to C. For a stream body, it reads the chunks,
    #     and sends each chunk to C. It waits for the acknowledgement of C
    #     before the next chunk.
    #
    # C starts W and H, and makes the controller of the signal with W as its
    # owner. Thus no process waits for the start of another process. The
    # three processes have no links. Each one monitors the others that it
    # needs.

    alias Plug.Conn
    alias Plug.Conn.WrapperError
    alias Web.AbortController
    alias Web.DOMException
    alias Web.Internal.Address
    alias Web.Internal.Bytes
    alias Web.Internal.LazyStream
    alias Web.Internal.Secret
    alias Web.ReadableStream
    alias Web.ReadableStreamDefaultReader
    alias Web.TypeError
    alias Web.URL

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

    @doc """
    Runs the exchange of `conn` with `handler`, in the process of the conn.
    Returns the conn, with its response sent.
    """
    def run(%Conn{} = conn, handler) when is_atom(handler) do
      if String.upcase(conn.method) in @forbidden_methods do
        refuse(conn, 501)
      else
        case request_url(conn) do
          nil -> refuse(conn, 400)
          url -> start(conn, handler, url)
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
    defp request_url(%Conn{host: host} = conn) do
      if host != "" and not String.contains?(host, @host_ends) do
        host =
          if String.contains?(host, ":") and not String.starts_with?(host, "["),
            do: "[#{host}]",
            else: host

        URL.parse(Conn.request_url(%{conn | host: host}))
      end
    end

    # -------------------------------------------------------------------------
    # C
    # -------------------------------------------------------------------------

    defp start(conn, handler, url) do
      exchange = :erlang.alias([:explicit_unalias])
      {init, conn} = request_init(conn, url)
      c = self()
      context = {[c | Process.get(:"$callers", [])], Logger.metadata()}
      w = spawn(fn -> watch(c, exchange, context) end)
      controller = Web.Promise.with_owner(w, &AbortController.new/0)
      h = spawn(fn -> handle(c, exchange, handler, init, controller.signal, context) end)
      h_monitor = Process.monitor(h)
      send(w, {exchange, :watch, controller, h})

      %{
        conn: conn,
        exchange: exchange,
        w: w,
        h: h,
        h_monitor: h_monitor,
        phase: :head,
        gone: nil
      }
      |> loop()
      |> finish()
    end

    # The loop of C. C serves the reads of the body of the request in each
    # phase: the source of a stream body can read the body of the request.
    # Returns `{:return, s, abort?}` when the conn has its response, or
    # `{:raise, s, kind, reason, stacktrace}`.
    defp loop(%{exchange: exchange, h_monitor: h_monitor} = s) do
      receive do
        {^exchange, :read, reply} ->
          s |> serve_read(reply) |> continue()

        {^exchange, :head, status, headers, body} ->
          take_head(s, status, headers, body)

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

    defp fail(s, kind, reason, stacktrace), do: {:raise, s, kind, reason, stacktrace}

    # A read of the conn for a pull of the body of the request. After the
    # end of the body, or after a failure, the stream of the body does not
    # pull again.
    defp serve_read(s, reply) do
      case Conn.read_body(s.conn, read_body_options()) do
        {:ok, data, conn} ->
          answer(reply, {:ok, data})
          %{s | conn: conn}

        {:more, data, conn} ->
          answer(reply, {:more, data})
          %{s | conn: conn}

        {:error, :timeout} ->
          read_failed(s, reply, :error, %Plug.TimeoutError{}, [])

        {:error, reason} ->
          read_failed(s, reply, :error, %Plug.BadRequestError{message: read_message(reason)}, [])
      end
    catch
      kind, reason -> read_failed(s, reply, kind, reason, __STACKTRACE__)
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
    # connection. A read in the mailbox gets no answer: H stops at the end,
    # and the read then fails. When the response is not complete, W aborts
    # the signal.
    defp finish({:return, s, abort?}) do
      end_exchange(s, abort?)
      Conn.halt(s.conn)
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
        {:ok, _data, conn} -> {false, conn}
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

    # W monitors C first. C sends the controller and H before it sends each
    # other message to W, and the stop of C comes after its messages: thus
    # W gets the controller, or C stopped before it sent it. In that case, H
    # stops when it sees the stop of C, and W does not know H.
    defp watch(c, exchange, {callers, metadata}) do
      Process.put(:"$callers", callers)
      Logger.metadata(metadata)

      watch_loop(%{
        exchange: exchange,
        controller: nil,
        c_monitor: Process.monitor(c),
        h_monitor: nil,
        ended: false,
        h: :unknown
      })
    end

    # W stops when the exchange ended, and H stopped.
    defp watch_loop(%{ended: true, h: h}) when h != :running, do: :ok

    defp watch_loop(%{exchange: exchange, c_monitor: c_monitor, h_monitor: h_monitor} = w) do
      receive do
        {^exchange, :watch, controller, h} ->
          watch_loop(%{w | controller: controller, h_monitor: Process.monitor(h), h: :running})

        {^exchange, :abort} ->
          AbortController.abort(w.controller)
          watch_loop(w)

        {^exchange, :ended, abort?} ->
          if abort?, do: AbortController.abort(w.controller)
          Process.demonitor(c_monitor, [:flush])
          watch_loop(%{w | ended: true})

        # C stopped before the end of the exchange.
        {:DOWN, ^c_monitor, :process, _pid, _reason} ->
          if w.controller, do: AbortController.abort(w.controller)
          watch_loop(%{w | ended: true})

        {:DOWN, ^h_monitor, :process, _pid, _reason} ->
          watch_loop(%{w | h: :stopped})
      end
    end

    # -------------------------------------------------------------------------
    # H
    # -------------------------------------------------------------------------

    defp handle(c, exchange, handler, init, signal, {callers, metadata}) do
      Process.put(:"$callers", callers)
      Logger.metadata(metadata)
      s = %{exchange: exchange, c: c, h: self(), c_monitor: Process.monitor(c)}

      outcome =
        try do
          request = request(init, signal, s)
          {:fulfilled, handler.fetch(request, init.info)}
        catch
          kind, reason -> {:failure, kind, reason, __STACKTRACE__}
        end

      outcome |> settle(s) |> respond(s)
    end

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
    # next part of the body, and waits for the answer, or for the stop of C
    # or H. C reads only for a read of the stream. See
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

        {:error, reason} ->
          raise TypeError, "The body of the request is not complete: #{error_text(reason)}"
      end
    end

    defp read_part(%{exchange: exchange} = s) do
      c_monitor = Process.monitor(s.c)
      h_monitor = Process.monitor(s.h)
      reply = :erlang.alias([:reply])
      send(exchange, {exchange, :read, reply})

      answer =
        receive do
          {^reply, answer} -> answer
          {:DOWN, ^c_monitor, :process, _pid, _reason} -> {:error, :closed}
          {:DOWN, ^h_monitor, :process, _pid, _reason} -> {:error, :closed}
        end

      :erlang.unalias(reply)
      Process.demonitor(c_monitor, [:flush])
      Process.demonitor(h_monitor, [:flush])
      answer
    end

    defp error_text(reason) when is_exception(reason), do: Exception.message(reason)
    defp error_text(reason), do: inspect(reason)

    # The outcome of the handler. A promise gives its outcome. When C stops
    # first, H stops.
    defp settle({:fulfilled, %Web.Promise{state: {status, _value} = outcome}}, _s)
         when status in [:fulfilled, :rejected],
         do: outcome

    defp settle({:fulfilled, %Web.Promise{pid: pid} = promise}, s) when is_pid(pid) do
      ref = Web.Promise.__subscribe__(promise)
      c_monitor = s.c_monitor

      receive do
        {:web_promise, ^ref, outcome} -> outcome
        {:DOWN, ^ref, :process, _pid, _reason} -> Web.Promise.wait(promise)
        {:DOWN, ^c_monitor, :process, _pid, _reason} -> :gone
      end
    end

    defp settle(outcome, _s), do: outcome

    defp respond(:gone, _s), do: :ok

    defp respond({:failure, kind, reason, stacktrace}, s) do
      send(s.exchange, {s.exchange, :failure, kind, reason, stacktrace})
      wait_end(s)
    end

    defp respond({:rejected, reason}, s), do: respond({:failure, kind(reason), reason, []}, s)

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
      respond_error("The handler must give a Web.Response, got: #{Secret.shown(other)}.", s)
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
          ReadableStreamDefaultReader.cancel(reader, error)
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

    defp cancel(reader) do
      _promise = ReadableStreamDefaultReader.cancel(reader, DOMException.abort_error())
      :ok
    end

    # H waits for the end of the exchange, and stops. Its objects stay until
    # C sent the response.
    defp wait_end(%{exchange: exchange, c_monitor: c_monitor}) do
      receive do
        {^exchange, :ended} -> :ok
        {:DOWN, ^c_monitor, :process, _pid, _reason} -> :ok
      end
    end
  end
end
