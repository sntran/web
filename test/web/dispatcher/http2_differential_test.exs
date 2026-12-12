defmodule Web.Dispatcher.HTTP.HTTP2DifferentialTest do
  # A differential test of the connection of HTTP/2 against `Mint.HTTP2`,
  # which is a dependency of the tests only. One script of calls of the
  # client and of frames of the server goes to the two connections. The
  # results of the calls, the events, the state that a caller can see, and
  # the frames that the client sent must be equal.
  #
  # A request has a number in a script: 1 for the first request that the
  # connection accepted, 2 for the second one, and so on. The stream of
  # request `n` has the identifier `2n - 1` in the library and `2n + 1`
  # in Mint, which does not use the stream 1.
  #
  # The last group of tests shows each known difference, with its section
  # of RFC 9113. The scripts of the property do not have these cases.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Dispatcher.HTTP.HTTP2.Frame
  alias Web.Socket.Transport

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  @max_window 2_147_483_647
  @settings [enable_push: false, initial_window_size: 4_194_304, max_header_list_size: 262_144]

  # The error codes of section 7. A reason with a code and a text has a
  # different text in the two clients.
  @codes [
    :no_error,
    :protocol_error,
    :internal_error,
    :flow_control_error,
    :settings_timeout,
    :stream_closed,
    :frame_size_error,
    :refused_stream,
    :cancel,
    :compression_error,
    :connect_error,
    :enhance_your_calm,
    :inadequate_security,
    :http_1_1_required
  ]

  setup do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    %{listener: listener, port: port}
  end

  # ---------------------------------------------------------------------------
  # The two clients
  # ---------------------------------------------------------------------------

  # The two modules have functions with the same names and the same
  # arguments. The clients are in the passive mode: the test gives each
  # message of the socket to `stream/2`.
  #
  # A known difference: Mint has no time limit for the acknowledgement of
  # its SETTINGS frame (section 6.5.3). The connection of the library has
  # no limit here: a script does not depend on the clock. A test of the
  # known difference sets `:settings_timeout`.
  defp connect(HTTP2, port) do
    {:ok, socket, _times} = Transport.connect({127, 0, 0, 1}, port)
    timeout = Process.get(:settings_timeout, :infinity)
    options = [mode: :passive, transport_opts: [timeout: timeout]]
    {:ok, conn} = HTTP2.initiate(:http, socket, "localhost", port, options)
    conn
  end

  defp connect(Mint.HTTP2, port) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    options = [mode: :passive, client_settings: @settings]
    {:ok, conn} = Mint.HTTP2.initiate(:http, socket, "localhost", port, options)
    conn
  end

  defp first_stream(HTTP2), do: 1
  defp first_stream(Mint.HTTP2), do: 3

  # The stream identifier of a request number, and the opposite.
  defp stream(0, _module), do: 0
  defp stream(number, module), do: first_stream(module) + 2 * (number - 1)

  defp number(id, module), do: div(id - first_stream(module), 2) + 1

  # ---------------------------------------------------------------------------
  # The run of a script
  # ---------------------------------------------------------------------------

  # Gives the result of each step: the result of the call, the state that
  # a caller can see, and the frames that the client sent in the step.
  defp run(module, script, context) do
    conn = connect(module, context.port)
    {:ok, server} = :gen_tcp.accept(context.listener, 1_000)
    {:ok, @preface} = :gen_tcp.recv(server, byte_size(@preface), 1_000)
    Process.put({:decoder, module}, HPACK.decoder())

    state = %{
      module: module,
      conn: conn,
      # The request of a number, and the name of a reference in an event.
      requests: %{},
      names: %{},
      pings: 0,
      # The requests whose body is open.
      streaming: [],
      # The server sent a GOAWAY frame.
      goaway?: false,
      # The encoder of the header blocks of the server.
      encoder: HPACK.encoder(),
      # The socket of the server, and the bytes that it read.
      server: server,
      bytes: "",
      closed?: false
    }

    {[{:settings, _settings} | _window], state} = sent(state)
    {results, state} = Enum.map_reduce(script, state, &step/2)
    {:ok, conn} = module.close(state.conn)
    :gen_tcp.close(module.get_socket(conn))
    :gen_tcp.close(server)
    results
  end

  defp compare(script, context) do
    library = run(HTTP2, script, context)
    reference = run(Mint.HTTP2, script, context)

    # The first step with a difference is the cause of a failure.
    for {step, results} <- Enum.zip(script, Enum.zip(library, reference)) do
      assert {step, elem(results, 0)} == {step, elem(results, 1)}
    end

    library
  end

  # A known difference: Mint has no body of a known length that goes in
  # pieces. The equal request of Mint is a body from a stream, with the
  # field `content-length` from the caller.
  defp request(Mint.HTTP2, conn, method, path, headers, {:stream, length}) do
    headers =
      if List.keymember?(headers, "content-length", 0),
        do: headers,
        else: [{"content-length", Integer.to_string(length)} | headers]

    Mint.HTTP2.request(conn, method, path, headers, :stream)
  end

  defp request(module, conn, method, path, headers, body),
    do: module.request(conn, method, path, headers, body)

  defp step({:request, method, path, headers, body}, state) do
    case request(state.module, state.conn, method, path, headers, body) do
      {:ok, conn, ref} ->
        number = map_size(state.requests) + 1
        open? = body == :stream or match?({:stream, _length}, body)
        streaming = if open?, do: [number | state.streaming], else: state.streaming

        state = %{
          state
          | conn: conn,
            requests: Map.put(state.requests, number, ref),
            names: Map.put(state.names, ref, number),
            streaming: streaming
        }

        view(:ok, state)

      {:error, conn, reason} ->
        view({:error, reason(reason)}, %{state | conn: conn})
    end
  end

  defp step({:body, number, chunk}, state) do
    case state.module.stream_request_body(state.conn, ref(state, number), chunk) do
      {:ok, conn} ->
        streaming = if chunk == :eof, do: state.streaming -- [number], else: state.streaming
        view(:ok, %{state | conn: conn, streaming: streaming})

      {:error, conn, reason} ->
        view({:error, reason(reason)}, %{state | conn: conn})
    end
  end

  defp step({:cancel, number}, state) do
    case state.module.cancel_request(state.conn, ref(state, number)) do
      {:ok, conn} ->
        view(:ok, %{state | conn: conn, streaming: state.streaming -- [number]})

      {:error, conn, reason} ->
        view({:error, reason(reason)}, %{state | conn: conn})
    end
  end

  defp step({:ping, opaque}, state) do
    case state.module.ping(state.conn, opaque) do
      {:ok, conn, ref} ->
        name = {:ping, state.pings + 1}
        names = Map.put(state.names, ref, name)
        view(:ok, %{state | conn: conn, names: names, pings: state.pings + 1})

      {:error, conn, reason} ->
        view({:error, reason(reason)}, %{state | conn: conn})
    end
  end

  # The frames of the server, in two messages of the socket when `split`
  # is not 0.
  defp step({:frames, templates, split}, state) do
    {frames, encoder} =
      Enum.flat_map_reduce(templates, state.encoder, &frames(&1, &2, state.module))

    goaway? = state.goaway? or Enum.any?(frames, &match?({:goaway, _last, _code, _debug}, &1))
    state = %{state | encoder: encoder, goaway?: goaway?}
    bytes = frames |> Enum.map(&Frame.encode/1) |> IO.iodata_to_binary()
    {first, second} = :erlang.split_binary(bytes, rem(split, byte_size(bytes)))
    deliver([first, second], state)
  end

  defp step({:bytes, bytes}, state), do: deliver([bytes], state)

  defp step(:closed, state) do
    socket = state.module.get_socket(state.conn)
    {result, state} = receive_message({:tcp_closed, socket}, state)
    view(result, state)
  end

  # A connection that is closed gets no more data from its socket. After
  # a GOAWAY frame with an error code, each message gives the error, and
  # the connection stays open for the frames of the server.
  defp deliver(parts, state) do
    {result, state} =
      Enum.reduce(parts, {:not_open, state}, fn part, {result, state} ->
        if part != "" and state.module.open?(state.conn, :read) do
          socket = state.module.get_socket(state.conn)
          {next, state} = receive_message({:tcp, socket, part}, state)
          {join(result, next), state}
        else
          {result, state}
        end
      end)

    view(result, state)
  end

  # The result of two messages: the events of the two, and the first error.
  defp join(:not_open, result), do: result
  defp join({:ok, events}, {:ok, more}), do: {:ok, events ++ more}
  defp join({:ok, events}, {:error, reason, more}), do: {:error, reason, events ++ more}

  defp join({:error, reason, events}, next),
    do: {:error, reason, events ++ elem(next, tuple_size(next) - 1)}

  defp receive_message(message, state) do
    case state.module.stream(state.conn, message) do
      {:ok, conn, events} ->
        {events, state} = events(events, %{state | conn: conn})
        {{:ok, events}, state}

      {:error, conn, reason, events} ->
        {events, state} = events(events, %{state | conn: conn})
        {{:error, reason(reason), events}, closed(state)}
    end
  end

  # The state after an error of the connection. Mint does not close the
  # socket when the first frame of the server is a GOAWAY frame: the
  # test closes it.
  defp closed(state) do
    if state.module.open?(state.conn, :read) do
      state
    else
      :gen_tcp.close(state.module.get_socket(state.conn))
      %{state | streaming: []}
    end
  end

  # A reference that the connection does not know, for a number that is
  # not a request of the script.
  defp ref(state, number), do: Map.get_lazy(state.requests, number, &make_ref/0)

  # The events with the numbers of the requests in the place of their
  # references. Mint gives the trailers of a response as an event, and
  # the library does not: the result does not have them.
  defp events(events, state) do
    events =
      events
      |> without_trailers(Process.get(:all_events, false))
      |> Enum.map(fn
        {:error, ref, reason} -> {:error, state.names[ref], reason(reason)}
        {type, ref} -> {type, state.names[ref]}
        {type, ref, value} -> {type, state.names[ref], value}
      end)
      |> Enum.chunk_by(&match?({:error, _number, {:http2, :unprocessed}}, &1))
      |> Enum.flat_map(&sort_unprocessed/1)

    ended =
      for {type, number} when type in [:done, :error] <-
            Enum.map(events, &{elem(&1, 0), elem(&1, 1)}),
          do: number

    {events, %{state | streaming: state.streaming -- ended}}
  end

  # The requests that a GOAWAY frame stops come in a different sequence
  # in the two clients.
  defp sort_unprocessed([{:error, _number, {:http2, :unprocessed}} | _rest] = events),
    do: Enum.sort(events)

  defp sort_unprocessed(events), do: events

  defp without_trailers(events, true), do: events

  defp without_trailers(
         [{:status, ref, _s} = status, {:headers, ref, _h} = headers | rest],
         false
       ),
       do: [status, headers | without_trailers(rest, false)]

  defp without_trailers([{:headers, _ref, _trailers} | rest], false),
    do: without_trailers(rest, false)

  defp without_trailers([event | rest], false), do: [event | without_trailers(rest, false)]
  defp without_trailers([], false), do: []

  # The result of a step, the state that a caller can see after it, and
  # the frames that the client sent in it.
  defp view(result, state) do
    %{module: module, conn: conn} = state

    windows =
      for number <- Enum.sort(state.streaming) do
        # The library gives 0 for a window that is negative.
        {number, max(module.get_window_size(conn, {:request, state.requests[number]}), 0)}
      end

    view = %{
      write: module.open?(conn, :write),
      read: module.open?(conn, :read),
      requests: if(module.open?(conn, :read), do: module.open_request_count(conn), else: 0),
      connection_window: max(module.get_window_size(conn, :connection), 0),
      windows: windows
    }

    {frames, state} = sent(state)
    {{result, view, normal_frames(frames, state)}, state}
  end

  # The cause of an error in the form of the library. Mint has structs.
  defp reason(%Mint.HTTPError{reason: reason}), do: {:http2, detail(reason)}
  defp reason(%Mint.TransportError{reason: reason}), do: reason
  defp reason({:http2, reason}), do: {:http2, detail(reason)}
  defp reason(reason), do: reason

  defp detail({code, text}) when code in @codes and is_binary(text), do: code
  # The library gives 0 for a window that is negative.
  defp detail({:exceeds_window_size, level, window}),
    do: {:exceeds_window_size, level, max(window, 0)}

  # The default field `user-agent` has a different length in the two clients.
  defp detail({:max_header_list_size_exceeded, _size, max}),
    do: {:max_header_list_size_exceeded, max}

  # A known difference: the library gives `:refused` for a request that a
  # connection gives back when the server accepted no stream of that
  # connection. Mint gives `:unprocessed`. The test of the known difference
  # sets `:refusals` to see the error of the library.
  defp detail(:refused), do: if(Process.get(:refusals, false), do: :refused, else: :unprocessed)

  defp detail(reason), do: reason

  # ---------------------------------------------------------------------------
  # The frames of the server
  # ---------------------------------------------------------------------------

  # A template has the number of a request in the place of a stream
  # identifier.
  defp frames({:headers, number, fields, end_stream?}, encoder, module) do
    {block, encoder} = HPACK.encode(fields, encoder)

    {[
       {:headers, stream(number, module), IO.iodata_to_binary(block), end_stream?, true, nil, nil}
     ], encoder}
  end

  # A header block in a HEADERS frame and a CONTINUATION frame.
  defp frames({:split_headers, number, fields, end_stream?}, encoder, module) do
    {block, encoder} = HPACK.encode(fields, encoder)
    block = IO.iodata_to_binary(block)
    {first, second} = :erlang.split_binary(block, div(byte_size(block), 2))
    id = stream(number, module)

    {[{:headers, id, first, end_stream?, false, nil, nil}, {:continuation, id, second, true}],
     encoder}
  end

  # The head of a response and a part of its body.
  defp frames({:exchange, number, fields, data, end_stream?}, encoder, module) do
    {head, encoder} =
      frames({:headers, number, [{":status", "200"} | fields], false}, encoder, module)

    {head ++ [{:data, stream(number, module), data, end_stream?, nil}], encoder}
  end

  # A header block that has no end.
  defp frames({:open_headers, number, fields}, encoder, module) do
    {block, encoder} = HPACK.encode(fields, encoder)

    {[{:headers, stream(number, module), IO.iodata_to_binary(block), false, false, nil, nil}],
     encoder}
  end

  defp frames({:data, number, data, end_stream?, padding}, encoder, module),
    do: {[{:data, stream(number, module), data, end_stream?, padding}], encoder}

  defp frames({:rst_stream, number, code}, encoder, module),
    do: {[{:rst_stream, stream(number, module), code}], encoder}

  defp frames({:window_update, number, increment}, encoder, module),
    do: {[{:window_update, stream(number, module), increment}], encoder}

  # Two increments of the largest value: the second one is always above
  # the largest window.
  defp frames({:window_overflow, number}, encoder, module) do
    frame = {:window_update, stream(number, module), @max_window}
    {[frame, frame], encoder}
  end

  defp frames({:goaway, number, code, debug}, encoder, module),
    do: {[{:goaway, stream(number, module), code, debug}], encoder}

  defp frames({:priority, number}, encoder, module),
    do: {[{:priority, stream(number, module), {false, 0, 15}}], encoder}

  defp frames({:unknown, number}, encoder, module),
    do: {[{:unknown, 0x20, 0, stream(number, module), "unknown"}], encoder}

  defp frames({:continuation, number}, encoder, module),
    do: {[{:continuation, stream(number, module), "", true}], encoder}

  defp frames({:push_promise, number}, encoder, module) do
    {block, encoder} = HPACK.encode([{":method", "GET"}], encoder)
    {[{:push_promise, stream(number, module), 2, IO.iodata_to_binary(block), true, nil}], encoder}
  end

  # A frame of the connection: SETTINGS, its acknowledgment, and PING.
  defp frames(frame, encoder, _module), do: {[frame], encoder}

  # ---------------------------------------------------------------------------
  # The frames of the client
  # ---------------------------------------------------------------------------

  # The frames that the client sent since the last call. The test writes
  # a frame of an unknown type to the socket of the client as a mark:
  # the server reads frames until the mark comes. A client that closed
  # its socket sends no more frames.
  defp sent(%{closed?: true} = state), do: {[], state}

  defp sent(state) do
    mark = {:unknown, 0xEE, 0, 0, "mark"}

    case :gen_tcp.send(state.module.get_socket(state.conn), Frame.encode(mark)) do
      :ok -> read(state, mark, [])
      {:error, _reason} -> read(state, :closed, [])
    end
  end

  defp read(state, mark, frames) do
    case Frame.decode(state.bytes, 16_777_215) do
      {:ok, ^mark, rest} ->
        {Enum.reverse(frames), %{state | bytes: rest}}

      {:ok, frame, rest} ->
        read(%{state | bytes: rest}, mark, [frame | frames])

      :more ->
        case :gen_tcp.recv(state.server, 0, 1_000) do
          {:ok, data} ->
            read(%{state | bytes: state.bytes <> data}, mark, frames)

          {:error, :closed} when mark == :closed ->
            {Enum.reverse(frames), %{state | closed?: true}}
        end
    end
  end

  # The frames with the numbers of the requests in the place of the
  # stream identifiers. The parts that are different in the two clients
  # for a known cause are not in the result:
  #
  # - the WINDOW_UPDATE frames: the clients give the windows back at
  #   different times
  # - the field `user-agent`, and the sequence of the fields of a request
  # - the sizes of the DATA frames of a body, and a DATA frame with no
  #   data and no END_STREAM flag
  # - the last stream and the text of a GOAWAY frame
  # - the RST_STREAM frames after a GOAWAY frame of the server: Mint
  #   sends none
  defp normal_frames(frames, state) do
    frames
    |> Enum.reject(&match?({:window_update, _id, _increment}, &1))
    |> join_blocks()
    |> Enum.map(&normal(&1, state.module))
    |> join_data()
    |> Enum.reject(&dropped?(&1, state))
  end

  defp dropped?({:data, _number, "", false}, _state), do: true
  defp dropped?({:rst_stream, _number, _code}, state), do: resets?(state)
  defp dropped?(_frame, _state), do: false

  # A test of a known difference sets `:all_frames` to see these frames.
  defp resets?(state), do: state.goaway? and not Process.get(:all_frames, false)

  defp join_blocks([
         {:headers, id, fragment, end_stream?, false, nil, nil},
         {:continuation, id, more, done?} | rest
       ]),
       do: join_blocks([{:headers, id, fragment <> more, end_stream?, done?, nil, nil} | rest])

  defp join_blocks([frame | rest]), do: [frame | join_blocks(rest)]
  defp join_blocks([]), do: []

  # The header blocks of a client go through one decoder, which is in
  # the process dictionary: a block changes the table of the decoder.
  defp normal({:headers, id, block, end_stream?, true, nil, nil}, module) do
    {:ok, fields, decoder} = HPACK.decode(block, Process.get({:decoder, module}))
    Process.put({:decoder, module}, decoder)
    fields = fields |> Enum.reject(&match?({"user-agent", _value}, &1)) |> Enum.sort()
    {:headers, number(id, module), fields, end_stream?}
  end

  defp normal({:data, id, data, end_stream?, nil}, module),
    do: {:data, number(id, module), data, end_stream?}

  defp normal({:rst_stream, id, code}, module), do: {:rst_stream, number(id, module), code}
  defp normal({:goaway, _last, code, _debug}, _module), do: {:goaway, code}
  defp normal(frame, _module), do: frame

  defp join_data([{:data, number, data, false}, {:data, number, more, end_stream?} | rest]),
    do: join_data([{:data, number, data <> more, end_stream?} | rest])

  defp join_data([frame | rest]), do: [frame | join_data(rest)]
  defp join_data([]), do: []

  # ---------------------------------------------------------------------------
  # The generators of a script
  # ---------------------------------------------------------------------------

  # The start of most scripts is the SETTINGS frame of the server and a
  # request: the frames of the steps that follow have an open stream.
  defp script do
    settings = {:frames, [{:settings, []}], 0}

    gen all(
          start <-
            frequency([
              {8, map(request_step(), &[settings, &1])},
              {1, constant([settings])},
              {1, constant([])}
            ]),
          steps <- list_of(raw_step(), max_length: 16),
          stream_updates? <- boolean()
        ) do
      resolve(start ++ steps, stream_updates?)
    end
  end

  # A step has an integer in the place of the number of a request. The
  # integer becomes the number of a request that the script has, and
  # sometimes the number of a request that it does not have.
  #
  # A known difference: Mint does not change the window of a stream
  # whose request body ended when SETTINGS_INITIAL_WINDOW_SIZE changes.
  # The difference shows only when a script has the largest value of the
  # setting and also a WINDOW_UPDATE frame of a stream. A script has one
  # of the two: `stream_updates?` tells which.
  defp resolve(steps, stream_updates?) do
    start = %{count: 0, goaway?: false, started?: false, body?: false, negative?: false}

    {steps, _state} =
      Enum.flat_map_reduce(steps, start, fn
        {:request, _method, _path, _headers, _body} = step, state ->
          {[step], %{state | count: state.count + 1}}

        # A known difference: Mint sends no part of a body after a GOAWAY
        # frame.
        {:body, _pick, _chunk}, %{goaway?: true} = state ->
          {[], state}

        # A known difference: Mint sends no DATA frame with no data when
        # the window of the stream is negative.
        {:body, _pick, chunk}, %{negative?: true} = state when chunk in [:eof, ""] ->
          {[], state}

        {:body, pick, chunk}, state ->
          {[{:body, pick(pick, state.count), chunk}],
           %{state | body?: state.body? or is_binary(chunk)}}

        {:cancel, pick}, state ->
          {[{:cancel, pick(pick, state.count)}], state}

        {:frames, templates, split}, state ->
          templates =
            templates
            |> Enum.map(&resolve_template(&1, state.count))
            |> Enum.map(&one_of_two(&1, stream_updates?))
            |> first_frame(state.started?)

          goaway? =
            state.goaway? or Enum.any?(templates, &match?({:goaway, _last, _code, _debug}, &1))

          negative? = state.negative? or (state.body? and Enum.any?(templates, &small_window?/1))
          state = %{state | goaway?: goaway?, negative?: negative?, started?: true}
          {[{:frames, templates, split}], state}

        step, state ->
          {[step], state}
      end)

    steps
  end

  # A window of a stream can become negative after this frame.
  defp small_window?({:settings, settings}),
    do: Enum.any?(settings, &match?({:initial_window_size, size} when size < 65_535, &1))

  defp small_window?(_template), do: false

  defp one_of_two({:settings, settings}, true) do
    settings =
      Enum.map(settings, fn
        {:initial_window_size, @max_window} -> {:initial_window_size, 100_000}
        setting -> setting
      end)

    {:settings, settings}
  end

  defp one_of_two({:window_update, number, _increment}, false) when number != 0,
    do: {:window_update, 0, 1}

  defp one_of_two({:window_overflow, _number}, false), do: {:window_update, 0, 1}
  defp one_of_two(template, _stream_updates?), do: template

  # A known difference: Mint accepts the acknowledgment of a SETTINGS
  # frame, and a frame of an unknown type, as the first frame of the
  # server.
  defp first_frame([first | templates], false)
       when first == :settings_ack or elem(first, 0) == :unknown,
       do: [{:ping, false, "aaaaaaaa"} | templates]

  defp first_frame(templates, _started?), do: templates

  # A known difference: the two clients find two wrong values of one
  # SETTINGS frame in a different sequence.
  defp resolve_template({:settings, settings}, _count) do
    if {:initial_window_size, @max_window + 1} in settings,
      do: {:settings, settings -- [enable_push: true, enable_push: true]},
      else: {:settings, settings}
  end

  defp resolve_template({:goaway, pick, code, debug}, count),
    do: {:goaway, rem(pick, count + 1), code, debug}

  defp resolve_template({:window_update, :connection, increment}, _count),
    do: {:window_update, 0, increment}

  defp resolve_template(template, count)
       when elem(template, 0) in [
              :headers,
              :split_headers,
              :exchange,
              :open_headers,
              :data,
              :rst_stream,
              :window_update,
              :window_overflow,
              :priority,
              :unknown,
              :continuation,
              :push_promise
            ],
       do: put_elem(template, 1, pick(elem(template, 1), count))

  defp resolve_template(template, _count), do: template

  # 1 of 61 numbers is the number of a request that the script does not
  # have: its frames are a connection error.
  defp pick(60, count), do: count + 1
  defp pick(pick, count), do: rem(pick, max(count, 1)) + 1

  defp pick, do: integer(0..60)

  defp raw_step do
    frequency([
      {5, request_step()},
      {3, tuple({constant(:body), pick(), body_chunk()})},
      {1, tuple({constant(:cancel), pick()})},
      {1, tuple({constant(:ping), member_of(["aaaaaaaa", "bbbbbbbb"])})},
      {12,
       tuple(
         {constant(:frames), list_of(template(), min_length: 1, max_length: 3),
          frequency([{4, constant(0)}, {1, integer(1..40)}])}
       )}
    ])
  end

  defp request_step do
    tuple({
      constant(:request),
      member_of(["GET", "POST", "HEAD"]),
      member_of(["/", "/a?b=c"]),
      list_of(member_of(request_fields()), max_length: 3),
      frequency([
        {3, constant(nil)},
        {3, constant(:stream)},
        {2, body()},
        {2, tuple({constant(:stream), member_of([0, 5, 70_000])})}
      ])
    })
  end

  defp request_fields do
    [
      {"x-a", "1"},
      {"accept", "*/*"},
      {"cookie", "a=b"},
      {"cookie", "c=d"},
      {"content-length", "3"}
    ]
  end

  defp body, do: map(integer(1..300), &:binary.copy("b", &1))

  defp body_chunk, do: frequency([{2, constant(:eof)}, {3, body()}, {1, constant("")}])

  # The frames that are a connection error in each case are rare: a
  # script must stay alive for some steps.
  defp template do
    frequency([
      {24, tuple({constant(:headers), pick(), response_fields(), boolean()})},
      {4, tuple({constant(:split_headers), pick(), response_fields(), boolean()})},
      {12,
       tuple(
         {constant(:exchange), pick(), list_of(regular_field(), max_length: 2),
          binary(max_length: 12), boolean()}
       )},
      {1, tuple({constant(:open_headers), pick(), response_fields()})},
      {24,
       tuple(
         {constant(:data), pick(), binary(max_length: 12), boolean(),
          one_of([constant(nil), integer(0..3)])}
       )},
      # The code NO_ERROR is a known difference from Mint: see its tests.
      {4,
       tuple(
         {constant(:rst_stream), pick(),
          member_of([:cancel, :refused_stream, {:custom_error, 99}])}
       )},
      {5, tuple({constant(:window_update), pick(), member_of([1, 1_000])})},
      {2, tuple({constant(:window_overflow), pick()})},
      {5,
       tuple(
         {constant(:window_update), constant(:connection),
          frequency([{8, member_of([1, 1_000])}, {1, member_of([0, @max_window])}])}
       )},
      {8, tuple({constant(:settings), list_of(setting(), max_length: 2)})},
      {2, constant(:settings_ack)},
      {3, tuple({constant(:ping), boolean(), member_of(["aaaaaaaa", "bbbbbbbb"])})},
      {2,
       tuple(
         {constant(:goaway), pick(), member_of([:no_error, :protocol_error]),
          member_of(["", "text"])}
       )},
      {2, tuple({constant(:priority), pick()})},
      {2, tuple({constant(:unknown), pick()})},
      {1, tuple({constant(:continuation), pick()})},
      {1, tuple({constant(:push_promise), pick()})}
    ])
  end

  defp setting do
    one_of([
      tuple(
        {constant(:initial_window_size),
         member_of([0, 10, 65_535, 100_000, @max_window, @max_window + 1])}
      ),
      tuple({constant(:max_frame_size), member_of([16_384, 20_000])}),
      tuple({constant(:max_concurrent_streams), member_of([0, 1, 100])}),
      tuple({constant(:header_table_size), member_of([0, 100, 4_096])}),
      tuple({constant(:max_header_list_size), member_of([50, 100_000])}),
      tuple({constant(:enable_push), frequency([{19, constant(false)}, {1, constant(true)}])}),
      # Mint does not know this setting (RFC 9218, section 2.1). The values
      # 0 and 1 change nothing that a caller can see.
      tuple({constant(:no_rfc7540_priorities), boolean()})
    ])
  end

  # The fields of a response: correct for the most part.
  defp response_fields do
    frequency([
      {10,
       map({status(), list_of(regular_field(), max_length: 3)}, fn {status, fields} ->
         [{":status", status} | fields]
       end)},
      {2, list_of(regular_field(), max_length: 2)},
      {2, list_of(one_of([regular_field(), malformed_field()]), min_length: 1, max_length: 4)}
    ])
  end

  defp status,
    do:
      frequency([
        {8, member_of(["200", "204", "304", "404"])},
        {2, member_of(["100", "103"])},
        {1, member_of(["101", "abc", "20", "2000"])}
      ])

  defp regular_field do
    member_of([
      {"content-length", "5"},
      {"content-length", "0"},
      {"x-a", "1"},
      {"set-cookie", "a=b"},
      {"cookie", "a"},
      {"cookie", "b"}
    ])
  end

  defp malformed_field do
    member_of([
      {":status", "200"},
      {":path", "/"},
      {"content-length", "x"},
      {"content-length", "6"},
      {"connection", "close"},
      {"transfer-encoding", "chunked"},
      {"te", "trailers"},
      {"X-Upper", "1"},
      {"x-space", " 1"},
      {"x-line", "1\n2"},
      {"", "1"}
    ])
  end

  # ---------------------------------------------------------------------------
  # The tests
  # ---------------------------------------------------------------------------

  @start {:frames, [{:settings, []}], 0}

  # The results of the steps that have events: the events, and the error
  # of the connection.
  defp events_of(results) do
    Enum.flat_map(results, fn
      {{:ok, events}, _view, _frames} when is_list(events) -> events
      {{:error, reason, events}, _view, _frames} -> events ++ [{:connection_error, reason}]
      _other -> []
    end)
  end

  defp frames_of(results), do: Enum.flat_map(results, &elem(&1, 2))

  # The result of the last step of a script for the library and for Mint.
  defp last_of(script, context) do
    {HTTP2 |> run(script, context) |> List.last(),
     Mint.HTTP2 |> run(script, context) |> List.last()}
  end

  describe "the library and Mint" do
    property "give the same results, events, and frames for a script", context do
      check all(script <- script(), max_runs: 1_000) do
        compare(script, context)
      end
    end

    test "give the same events for a request and its response", context do
      script = [
        @start,
        {:request, "GET", "/a?b=c", [{"accept", "*/*"}, {"cookie", "a=b"}, {"cookie", "c=d"}],
         nil},
        {:frames,
         [
           {:headers, 1, [{":status", "200"}, {"content-length", "5"}, {"set-cookie", "a=b"}],
            false},
           {:data, 1, "he", false, 3},
           {:data, 1, "llo", true, nil}
         ], 0}
      ]

      results = compare(script, context)

      assert events_of(results) == [
               {:status, 1, 200},
               {:headers, 1, [{"content-length", "5"}, {"set-cookie", "a=b"}]},
               {:data, 1, "he"},
               {:data, 1, "llo"},
               {:done, 1}
             ]

      assert [:settings_ack, {:headers, 1, fields, true}] = frames_of(results)

      assert [
               {":authority", "localhost:" <> _port},
               {":method", "GET"},
               {":path", "/a?b=c"},
               {":scheme", "http"},
               {"accept", "*/*"},
               {"cookie", "a=b"},
               {"cookie", "c=d"}
             ] = fields
    end

    test "send a request body from a stream in the windows of the server", context do
      script = [
        {:frames, [{:settings, [initial_window_size: 10]}], 0},
        {:request, "POST", "/", [], :stream},
        {:body, 1, "12345678901"},
        {:body, 1, "1234567890"},
        {:body, 1, "1"},
        {:frames, [{:window_update, 1, 5}], 0},
        {:body, 1, "12345"},
        {:body, 1, :eof},
        {:body, 1, "1"},
        {:frames, [{:headers, 1, [{":status", "204"}], true}], 0}
      ]

      results = compare(script, context)

      assert Enum.map(results, &elem(&1, 0)) == [
               {:ok, []},
               :ok,
               {:error, {:http2, {:exceeds_window_size, :request, 10}}},
               :ok,
               {:error, {:http2, {:exceeds_window_size, :request, 0}}},
               {:ok, []},
               :ok,
               :ok,
               {:error, {:http2, :request_is_not_streaming}},
               {:ok, [{:status, 1, 204}, {:headers, 1, []}, {:done, 1}]}
             ]

      assert [
               :settings_ack,
               {:headers, 1, _fields, false},
               {:data, 1, "1234567890", false},
               {:data, 1, "12345", false},
               {:data, 1, "", true}
             ] = frames_of(results)
    end

    test "send the length of a request body that goes in pieces", context do
      script = [
        {:frames, [{:settings, [initial_window_size: 10]}], 0},
        {:request, "POST", "/", [], {:stream, 15}},
        {:body, 1, "1234567890"},
        {:frames, [{:window_update, 1, 5}], 0},
        {:body, 1, "12345"},
        {:body, 1, :eof},
        {:request, "POST", "/", [{"content-length", "3"}], {:stream, 15}},
        {:request, "POST", "/", [{"content-length", "3"}], "12345"},
        {:request, "POST", "/", [], :stream}
      ]

      results = compare(script, context)

      assert Enum.map(results, &elem(&1, 0)) == [
               {:ok, []},
               :ok,
               :ok,
               {:ok, []},
               :ok,
               :ok,
               :ok,
               :ok,
               :ok
             ]

      assert [
               :settings_ack,
               {:headers, 1, one, false},
               {:data, 1, "1234567890", false},
               {:data, 1, "12345", false},
               {:data, 1, "", true},
               {:headers, 2, two, false},
               {:headers, 3, three, false},
               {:data, 3, "12345", true},
               {:headers, 4, four, false}
             ] = frames_of(results)

      assert for({"content-length", value} <- one, do: value) == ["15"]
      assert for({"content-length", value} <- two, do: value) == ["3"]
      assert for({"content-length", value} <- three, do: value) == ["3"]
      refute List.keymember?(four, "content-length", 0)
    end

    test "send a request body from memory, and refuse one above a window", context do
      script = [
        {:frames, [{:settings, [initial_window_size: 10]}], 0},
        {:request, "POST", "/", [], "1234567890"},
        {:request, "POST", "/", [], "12345678901"},
        {:frames, [{:settings, [initial_window_size: 65_535]}], 0},
        {:request, "POST", "/", [], :binary.copy("b", 65_535)},
        {:request, "POST", "/", [], "b"}
      ]

      results = compare(script, context)

      assert Enum.map(results, &elem(&1, 0)) == [
               {:ok, []},
               :ok,
               {:error, {:http2, {:exceeds_window_size, :request, 10}}},
               {:ok, []},
               {:error, {:http2, {:exceeds_window_size, :connection, 65_525}}},
               :ok
             ]
    end

    test "change the window of an open request body with the setting of the server", context do
      script = [
        @start,
        {:request, "POST", "/", [], :stream},
        {:body, 1, "12345"},
        {:frames, [{:settings, [initial_window_size: 100_000]}], 0},
        {:frames, [{:settings, [initial_window_size: 3]}], 0},
        {:body, 1, "1"},
        {:frames, [{:window_update, 1, 1_000}, {:settings, [initial_window_size: 2_147_483_647]}],
         0}
      ]

      results = compare(script, context)
      windows = Enum.map(results, &elem(&1, 1).windows)

      assert windows == [
               [],
               [{1, 65_535}],
               [{1, 65_530}],
               [{1, 99_995}],
               [{1, 0}],
               [{1, 0}],
               []
             ]

      # Section 6.9.2: a change that makes a window too large is an error
      # of the connection.
      assert {{:error, {:http2, :flow_control_error}, []}, %{read: false},
              [{:goaway, :flow_control_error}]} = List.last(results)
    end

    test "refuse a malformed response as an error of the stream", context do
      heads = [
        {[{"x-a", "1"}], :missing_status_header},
        {[{":status", "abc"}], {:invalid_status_header, "abc"}},
        {[{":status", "20"}], {:invalid_status_header, "20"}},
        {[{":status", "200"}, {":status", "200"}], :protocol_error},
        {[{":status", "200"}, {":path", "/"}], :protocol_error},
        {[{"x-a", "1"}, {":status", "200"}], :protocol_error},
        {[{":status", "200"}, {"X-Upper", "1"}], {:invalid_header_name, "X-Upper"}},
        {[{":status", "200"}, {"", "1"}], {:invalid_header_name, ""}},
        {[{":status", "200"}, {"x-a", " 1"}], {:invalid_header_value, "x-a", " 1"}},
        {[{":status", "200"}, {"x-a", "1\n2"}], {:invalid_header_value, "x-a", "1\n2"}},
        {[{":status", "200"}, {"connection", "close"}], :protocol_error},
        {[{":status", "200"}, {"te", "trailers"}], :protocol_error},
        {[{":status", "200"}, {"content-length", "x"}], {:invalid_content_length_header, "x"}},
        {[{":status", "200"}, {"content-length", "1"}, {"content-length", "2"}],
         :disagreeing_content_length_headers},
        {[{":status", "101"}], :protocol_error}
      ]

      for {fields, reason} <- heads do
        script = [
          @start,
          {:request, "GET", "/", [], nil},
          {:frames, [{:headers, 1, fields, false}], 0}
        ]

        assert {{:ok, [{:error, 1, {:http2, ^reason}}]}, %{requests: 0, write: true},
                [{:rst_stream, 1, :protocol_error}]} = script |> compare(context) |> List.last()
      end
    end

    test "refuse a response whose frames are not correct as an error of the stream", context do
      head = {:headers, 1, [{":status", "200"}, {"content-length", "3"}], false}

      cases = [
        # DATA before the header section.
        [{:data, 1, "abc", false, nil}],
        # An interim response that ends the stream.
        [{:headers, 1, [{":status", "103"}], true}],
        # A body that is longer than its `content-length`.
        [head, {:data, 1, "abcd", false, nil}],
        # A body that is shorter than its `content-length`.
        [head, {:data, 1, "ab", true, nil}],
        # A trailer section with no END_STREAM flag.
        [head, {:headers, 1, [{"x-a", "1"}], false}],
        # A trailer section with a pseudo-header field.
        [head, {:data, 1, "abc", false, nil}, {:headers, 1, [{":status", "200"}], true}]
      ]

      for frames <- cases do
        script = [@start, {:request, "GET", "/", [], nil}, {:frames, frames, 0}]
        assert {{:ok, events}, %{requests: 0}, frames} = script |> compare(context) |> List.last()
        assert {:error, 1, {:http2, :protocol_error}} = List.last(events)
        assert frames == [{:rst_stream, 1, :protocol_error}]
      end
    end

    test "check the fields of a trailer section before its END_STREAM flag", context do
      script = [
        @start,
        {:request, "GET", "/", [], nil},
        {:frames,
         [{:headers, 1, [{":status", "200"}], false}, {:headers, 1, [{"X-Upper", "1"}], false}],
         0}
      ]

      assert {{:ok, events}, %{requests: 0}, [{:rst_stream, 1, :protocol_error}]} =
               script |> compare(context) |> List.last()

      assert List.last(events) == {:error, 1, {:http2, {:invalid_header_name, "X-Upper"}}}
    end

    test "refuse a frame on a stream of the server as an error of the connection", context do
      frames = [
        # DATA, HEADERS, RST_STREAM, and WINDOW_UPDATE on the stream 2.
        <<1::24, 0, 0, 2::32, "x">>,
        <<1::24, 1, 4, 2::32, 0x88>>,
        <<4::24, 3, 0, 2::32, 8::32>>,
        <<4::24, 8, 0, 2::32, 1::32>>
      ]

      for frame <- frames do
        script = [@start, {:request, "GET", "/", [], nil}, {:bytes, frame}]

        assert {{:error, {:http2, :protocol_error}, []}, %{read: false},
                [{:goaway, :protocol_error}]} = script |> compare(context) |> List.last()
      end

      # A PRIORITY frame has no effect.
      script = [
        @start,
        {:request, "GET", "/", [], nil},
        {:bytes, <<5::24, 2, 0, 2::32, 0::32, 16>>}
      ]

      assert {{:ok, []}, %{read: true, requests: 1}, []} =
               script |> compare(context) |> List.last()
    end

    test "give the same error for a RST_STREAM frame with NO_ERROR before the end of a response",
         context do
      for frames <- [
            [{:rst_stream, 1, :no_error}],
            [{:headers, 1, [{":status", "103"}], false}, {:rst_stream, 1, :no_error}],
            [
              {:headers, 1, [{":status", "200"}, {"content-length", "4"}], false},
              {:data, 1, "abc", false, nil},
              {:rst_stream, 1, :no_error}
            ]
          ] do
        script = [@start, {:request, "GET", "/", [], nil}, {:frames, frames, 0}]
        assert {{:ok, events}, %{requests: 0}, []} = script |> compare(context) |> List.last()
        assert List.last(events) == {:error, 1, {:http2, {:server_closed_request, :no_error}}}
      end
    end

    test "give the same events for the responses with no body", context do
      script = [
        @start,
        {:request, "HEAD", "/", [], nil},
        {:request, "GET", "/", [], nil},
        {:request, "GET", "/", [], nil},
        {:request, "GET", "/", [], nil},
        {:frames,
         [
           {:headers, 1, [{":status", "200"}, {"content-length", "5"}], true},
           {:headers, 2, [{":status", "204"}], true},
           {:headers, 3, [{":status", "304"}, {"content-length", "5"}], true},
           {:headers, 4, [{":status", "103"}, {"link", "</a>"}], false},
           {:headers, 4, [{":status", "200"}, {"cookie", "a"}, {"x-a", "1"}, {"cookie", "b"}],
            false},
           {:data, 4, "abc", false, nil},
           {:headers, 4, [{"x-trailer", "1"}], true}
         ], 0}
      ]

      assert script |> compare(context) |> events_of() == [
               {:status, 1, 200},
               {:headers, 1, [{"content-length", "5"}]},
               {:done, 1},
               {:status, 2, 204},
               {:headers, 2, []},
               {:done, 2},
               {:status, 3, 304},
               {:headers, 3, [{"content-length", "5"}]},
               {:done, 3},
               {:status, 4, 103},
               {:headers, 4, [{"link", "</a>"}]},
               {:status, 4, 200},
               {:headers, 4, [{"cookie", "a; b"}, {"x-a", "1"}]},
               {:data, 4, "abc"},
               {:done, 4}
             ]
    end

    test "stop the requests that a GOAWAY frame does not include", context do
      script = [
        @start,
        {:request, "GET", "/", [], nil},
        {:request, "GET", "/", [], nil},
        {:request, "GET", "/", [], nil},
        {:frames, [{:goaway, 1, :no_error, "bye"}], 0},
        {:request, "GET", "/", [], nil},
        {:frames, [{:headers, 1, [{":status", "200"}], true}], 0},
        {:frames, [{:goaway, 1, :enhance_your_calm, "stop"}], 0},
        {:frames, [{:ping, false, "12345678"}], 0}
      ]

      results = compare(script, context)

      assert Enum.map(results, &elem(&1, 0)) == [
               {:ok, []},
               :ok,
               :ok,
               :ok,
               {:ok, [{:error, 2, {:http2, :unprocessed}}, {:error, 3, {:http2, :unprocessed}}]},
               {:error, {:http2, :closed_for_writing}},
               {:ok, [{:status, 1, 200}, {:headers, 1, []}, {:done, 1}]},
               {:error, {:http2, {:server_closed_connection, :enhance_your_calm, "stop"}}, []},
               {:error, {:http2, {:server_closed_connection, :enhance_your_calm, "stop"}}, []}
             ]

      assert %{read: true, write: false, requests: 0} = elem(List.last(results), 1)
      assert {:ping, true, "12345678"} in frames_of(results)
    end

    test "refuse a connection whose first frame is a GOAWAY frame", context do
      results =
        compare(
          [{:frames, [{:goaway, 0, :no_error, "bye"}], 0}, {:request, "GET", "/", [], nil}],
          context
        )

      assert Enum.map(results, &elem(&1, 0)) == [
               {:error, {:http2, {:server_closed_connection, :no_error, "bye"}}, []},
               {:error, {:http2, :closed}}
             ]
    end

    test "answer a PING frame, and give the answer of the server to a PING frame", context do
      script = [
        @start,
        {:ping, "aaaaaaaa"},
        {:ping, "bbbbbbbb"},
        {:frames,
         [{:ping, false, "12345678"}, {:ping, true, "bbbbbbbb"}, {:ping, true, "aaaaaaaa"}], 0},
        {:frames, [{:ping, true, "bbbbbbbb"}], 0}
      ]

      results = compare(script, context)
      # An answer that is not for the oldest PING frame has no effect.
      assert events_of(results) == [{:pong, {:ping, 1}}, {:pong, {:ping, 2}}]

      assert frames_of(results) == [
               :settings_ack,
               {:ping, false, "aaaaaaaa"},
               {:ping, false, "bbbbbbbb"},
               {:ping, true, "12345678"}
             ]
    end

    test "read a header block from CONTINUATION frames, and frames from two messages", context do
      response = [
        {:split_headers, 1, [{":status", "200"}, {"x-a", "1"}], false},
        {:data, 1, "abc", true, nil}
      ]

      for split <- 0..40 do
        script = [@start, {:request, "GET", "/", [], nil}, {:frames, response, split}]

        assert script |> compare(context) |> events_of() == [
                 {:status, 1, 200},
                 {:headers, 1, [{"x-a", "1"}]},
                 {:data, 1, "abc"},
                 {:done, 1}
               ]
      end
    end

    test "close the connection for an error of the connection", context do
      cases = [
        # Section 8.4: the client set SETTINGS_ENABLE_PUSH to 0.
        {{:frames, [{:push_promise, 1}], 0}, :protocol_error},
        # Section 5.1.1: a stream that the client did not open.
        {{:frames, [{:data, 2, "abc", false, nil}], 0}, :protocol_error},
        {{:frames, [{:headers, 2, [{":status", "200"}], false}], 0}, :protocol_error},
        {{:frames, [{:rst_stream, 2, :cancel}], 0}, :protocol_error},
        {{:frames, [{:window_update, 2, 1}], 0}, :protocol_error},
        # Section 6.10: a header block that a different frame stops.
        {{:frames, [{:continuation, 1}], 0}, :protocol_error},
        {{:frames, [{:open_headers, 1, [{":status", "200"}]}, {:ping, false, "12345678"}], 0},
         :protocol_error},
        {{:frames, [{:open_headers, 1, [{":status", "200"}]}, {:unknown, 1}], 0},
         :protocol_error},
        # Section 4.2: a frame that is larger than SETTINGS_MAX_FRAME_SIZE.
        {{:bytes, <<16_385::24, 0, 0, 1::32>>}, :frame_size_error},
        # Section 6.5: a SETTINGS frame with a wrong size, and a wrong value.
        {{:bytes, <<5::24, 4, 0, 0::32, 0::40>>}, :frame_size_error},
        {{:frames, [{:settings, [enable_push: true]}], 0}, :protocol_error},
        {{:frames, [{:settings, [max_frame_size: 16_383]}], 0}, :protocol_error},
        # Section 6.9: a window of the connection that is too large, and
        # an increment of 0.
        {{:frames, [{:window_update, 0, 2_147_483_647}], 0}, :flow_control_error},
        {{:frames, [{:window_update, 0, 0}], 0}, :protocol_error},
        # Section 4.3: a header block that the decoder cannot read.
        {{:bytes, <<1::24, 1, 4, 1::32, 0x80>>}, :compression_error}
      ]

      for {step, code} <- cases do
        script = [@start, {:request, "GET", "/", [], nil}, step, {:request, "GET", "/", [], nil}]
        [_start, _request, error, request] = compare(script, context)

        assert {{:error, {:http2, ^code}, []}, %{read: false, write: false}, [{:goaway, ^code}]} =
                 error

        assert {{:error, {:http2, :closed}}, _view, []} = request
      end
    end

    test "ignore the frames that have no effect", context do
      script = [
        @start,
        {:request, "GET", "/", [], nil},
        {:frames, [{:priority, 1}, {:priority, 9}, {:unknown, 1}, {:unknown, 0}, :settings_ack],
         0},
        {:frames, [{:headers, 1, [{":status", "200"}], true}], 0},
        # The stream is closed.
        {:frames,
         [{:data, 1, "abc", false, nil}, {:rst_stream, 1, :cancel}, {:window_update, 1, 1}], 0},
        {:frames, [{:headers, 1, [{":status", "200"}, {"x-new", "1"}], true}], 0}
      ]

      results = compare(script, context)
      assert events_of(results) == [{:status, 1, 200}, {:headers, 1, []}, {:done, 1}]
      assert [:settings_ack, {:headers, 1, _fields, true}] = frames_of(results)
    end

    test "give the same results for each value of SETTINGS_NO_RFC7540_PRIORITIES", context do
      for {first, second} <- [{true, false}, {false, true}, {true, true}] do
        script = [
          {:frames, [{:settings, [no_rfc7540_priorities: first]}], 0},
          {:request, "GET", "/", [], nil},
          {:frames, [{:settings, [no_rfc7540_priorities: second]}, {:priority, 1}], 0},
          {:frames, [{:headers, 1, [{":status", "200"}], true}], 0}
        ]

        results = compare(script, context)
        assert events_of(results) == [{:status, 1, 200}, {:headers, 1, []}, {:done, 1}]

        assert [:settings_ack, {:headers, 1, fields, true}, :settings_ack] = frames_of(results)
        refute List.keymember?(fields, "priority", 0)
      end
    end

    test "stop a request for a RST_STREAM frame, and for a cancel", context do
      script = [
        @start,
        {:request, "GET", "/", [], nil},
        {:request, "POST", "/", [], :stream},
        {:request, "POST", "/", [], :stream},
        {:frames, [{:rst_stream, 1, :refused_stream}, {:rst_stream, 2, {:custom_error, 99}}], 0},
        {:cancel, 3},
        {:cancel, 3},
        {:cancel, 9},
        {:body, 3, "abc"},
        # The response ends, and the body of the request is open.
        {:request, "POST", "/", [], :stream},
        {:frames, [{:headers, 4, [{":status", "200"}], true}], 0}
      ]

      results = compare(script, context)

      assert events_of(results) == [
               {:error, 1, {:http2, {:server_closed_request, :refused_stream}}},
               {:error, 2, {:http2, {:server_closed_request, {:custom_error, 99}}}},
               {:status, 4, 200},
               {:headers, 4, []},
               {:done, 4}
             ]

      assert [{:rst_stream, 3, :cancel}] = elem(Enum.at(results, 5), 2)
      assert {:ok, _view, []} = Enum.at(results, 6)
      assert {:ok, _view, []} = Enum.at(results, 7)
      assert {{:error, {:http2, :unknown_request_to_stream}}, _view, []} = Enum.at(results, 8)
      assert {:rst_stream, 4, :no_error} = results |> frames_of() |> List.last()
    end

    test "obey the limits of the server for the requests", context do
      script = [
        {:frames, [{:settings, [max_concurrent_streams: 1, max_header_list_size: 300]}], 0},
        {:request, "GET", "/", [{"x-large", :binary.copy("a", 300)}], nil},
        {:request, "GET", "/", [], nil},
        {:request, "GET", "/", [], nil},
        {:frames, [{:headers, 1, [{":status", "200"}], true}], 0},
        {:request, "GET", "/", [], nil}
      ]

      assert script |> compare(context) |> Enum.map(&elem(&1, 0)) == [
               {:ok, []},
               {:error, {:http2, {:max_header_list_size_exceeded, 300}}},
               :ok,
               {:error, {:http2, :too_many_concurrent_requests}},
               {:ok, [{:status, 1, 200}, {:headers, 1, []}, {:done, 1}]},
               :ok
             ]
    end

    test "give the close of the socket as an error only with an open request", context do
      assert [_start, {{:ok, []}, %{read: false}, []}] = compare([@start, :closed], context)

      script = [@start, {:request, "GET", "/", [], nil}, :closed, {:request, "GET", "/", [], nil}]
      assert [_start, _request, closed, request] = compare(script, context)
      assert {{:error, :closed, []}, %{read: false, write: false}, []} = closed
      assert {{:error, {:http2, :closed}}, _view, []} = request
    end
  end

  # Each test shows the result of the library, the result of Mint, and
  # the section of RFC 9113 for the result of the library.
  describe "a known difference from Mint:" do
    test "a PRIORITY frame of a wrong size is an error of the stream (section 6.3)", context do
      script = [@start, {:request, "GET", "/", [], nil}, {:bytes, <<4::24, 2, 0, 1::32, 0::32>>}]
      {library, reference} = last_of(script, context)

      assert {{:ok, [{:error, 1, {:http2, :frame_size_error}}]}, %{read: true},
              [{:rst_stream, 1, :frame_size_error}]} = library

      assert {{:error, {:http2, :frame_size_error}, []}, %{read: false}, _frames} = reference
    end

    test "a WINDOW_UPDATE frame of a stream with the increment 0 is an error of the stream (section 6.9)",
         context do
      script = [@start, {:request, "GET", "/", [], nil}, {:bytes, <<4::24, 8, 0, 1::32, 0::32>>}]
      {library, reference} = last_of(script, context)

      assert {{:ok, [{:error, 1, {:http2, :protocol_error}}]}, %{read: true},
              [{:rst_stream, 1, :protocol_error}]} = library

      assert {{:error, {:http2, :protocol_error}, []}, %{read: false}, _frames} = reference
    end

    test "a GOAWAY frame of a server that accepted no stream gives the error :refused", context do
      Process.put(:refusals, true)

      # The server accepted no stream: the last stream identifier is 0.
      script = [
        @start,
        {:request, "GET", "/", [], nil},
        {:frames, [{:goaway, 0, :no_error, ""}], 0}
      ]

      {library, reference} = last_of(script, context)
      assert {{:ok, [{:error, 1, {:http2, :refused}}]}, %{write: false}, _frames} = library
      assert {{:ok, [{:error, 1, {:http2, :unprocessed}}]}, %{write: false}, _frames} = reference

      # The server accepted the stream 1: the two clients give `:unprocessed`
      # for the stream 2.
      script = [
        @start,
        {:request, "GET", "/", [], nil},
        {:request, "GET", "/", [], nil},
        {:frames, [{:goaway, 1, :no_error, ""}], 0}
      ]

      {library, reference} = last_of(script, context)
      assert {{:ok, [{:error, 2, {:http2, :unprocessed}}]}, %{write: false}, _frames} = library
      assert library == reference
    end

    test "a request body continues after a GOAWAY frame that includes its stream (section 6.8)",
         context do
      script = [
        @start,
        {:request, "POST", "/", [], :stream},
        {:frames, [{:goaway, 1, :no_error, ""}], 0},
        {:body, 1, "abc"}
      ]

      {library, reference} = last_of(script, context)
      assert {:ok, _view, [{:data, 1, "abc", false}]} = library
      assert {{:error, {:http2, :closed_for_writing}}, _view, []} = reference
    end

    test "a stream gets a RST_STREAM frame also after a GOAWAY frame (sections 5.4.2 and 6.8)",
         context do
      Process.put(:all_frames, true)

      script = [
        @start,
        {:request, "POST", "/", [], :stream},
        {:request, "GET", "/", [], nil},
        {:frames, [{:goaway, 2, :no_error, ""}], 0},
        {:cancel, 1},
        {:frames, [{:data, 2, "abc", false, nil}], 0}
      ]

      [_start, _first, _second, _goaway, library_cancel, library_error] =
        run(HTTP2, script, context)

      [_start, _first, _second, _goaway, cancel, error] = run(Mint.HTTP2, script, context)
      assert {:ok, _view, [{:rst_stream, 1, :cancel}]} = library_cancel
      assert {:ok, _view, []} = cancel

      assert {{:ok, [{:error, 2, _reason}]}, _view, [{:rst_stream, 2, :protocol_error}]} =
               library_error

      assert {{:ok, [{:error, 2, _reason}]}, _view, []} = error
    end

    test "the first frame of the server must be a SETTINGS frame (section 3.4)", context do
      for frame <- [:settings_ack, {:unknown, 0}] do
        {library, reference} = last_of([{:frames, [frame], 0}], context)

        assert {{:error, {:http2, :protocol_error}, []}, %{read: false},
                [{:goaway, :protocol_error}]} = library

        assert {{:ok, []}, %{read: true}, []} = reference
      end
    end

    test "a change of the initial window size changes each stream (section 6.9.2)", context do
      # The body of the request ended. The window of its stream is 0
      # after the SETTINGS frame in the library, and 65,535 in Mint: the
      # increment makes the window too large only in Mint.
      script = [
        @start,
        {:request, "GET", "/", [], nil},
        {:frames, [{:settings, [initial_window_size: 0]}, {:window_update, 1, 2_147_483_647}], 0}
      ]

      {library, reference} = last_of(script, context)
      assert {{:ok, []}, %{requests: 1}, [:settings_ack]} = library

      assert {{:ok, [{:error, 1, {:http2, :flow_control_error}}]}, %{requests: 0}, _frames} =
               reference
    end

    test "a RST_STREAM frame with NO_ERROR after the response head ends the response (section 8.1)",
         context do
      frames = [
        {:headers, 1, [{":status", "200"}, {"content-length", "3"}], false},
        {:data, 1, "abc", false, nil},
        {:rst_stream, 1, :no_error}
      ]

      script = [@start, {:request, "POST", "/", [], :stream}, {:frames, frames, 0}]
      {library, reference} = last_of(script, context)

      assert {{:ok, [_status, _headers, {:data, 1, "abc"}, {:done, 1}]}, %{requests: 0}, []} =
               library

      error = {:error, 1, {:http2, {:server_closed_request, :no_error}}}

      assert {{:ok, [_status, _headers, {:data, 1, "abc"}, ^error]}, %{requests: 0}, []} =
               reference
    end

    test "the end of a request body goes also with a negative window (section 6.9.1)", context do
      script = [
        @start,
        {:request, "POST", "/", [], :stream},
        {:body, 1, "abc"},
        {:frames, [{:settings, [initial_window_size: 0]}], 0},
        {:body, 1, :eof}
      ]

      {library, reference} = last_of(script, context)
      assert {:ok, _view, [{:data, 1, "", true}]} = library
      assert {{:error, {:http2, {:exceeds_window_size, :request, 0}}}, _view, []} = reference
    end

    test "a request has no connection-specific field, and `host` is its authority (sections 8.2.2 and 8.3.1)",
         context do
      headers = [{"host", "other.example"}, {"connection", "close"}, {"te", "gzip"}, {"x-a", "1"}]
      {library, reference} = last_of([@start, {:request, "GET", "/", headers, nil}], context)
      assert {:ok, _view, [{:headers, 1, fields, true}]} = library

      assert fields == [
               {":authority", "other.example"},
               {":method", "GET"},
               {":path", "/"},
               {":scheme", "http"},
               {"x-a", "1"}
             ]

      assert {:ok, _view, [{:headers, 1, fields, true}]} = reference
      assert {"host", "other.example"} in fields
      assert {"connection", "close"} in fields
      assert {"te", "gzip"} in fields
    end

    test "a request body with no data ends the stream in the HEADERS frame (section 8.1)",
         context do
      {library, reference} = last_of([@start, {:request, "POST", "/", [], ""}], context)
      assert {:ok, _view, [{:headers, 1, _fields, true}]} = library
      assert {:ok, _view, [{:headers, 1, _fields, false}, {:data, 1, "", true}]} = reference
    end

    test "the name of a response field is a token (section 8.2.1, and RFC 9110, section 5.1)",
         context do
      script = [
        @start,
        {:request, "GET", "/", [], nil},
        {:frames, [{:headers, 1, [{":status", "200"}, {"x(a)", "1"}], true}], 0}
      ]

      {library, reference} = last_of(script, context)

      assert {{:ok, [{:error, 1, {:http2, {:invalid_header_name, "x(a)"}}}]}, _view, _frames} =
               library

      assert {{:ok, [{:status, 1, 200}, {:headers, 1, [{"x(a)", "1"}]}, {:done, 1}]}, _view, []} =
               reference
    end

    test "the trailer section of a response gives no event (section 8.1)", context do
      Process.put(:all_events, true)

      script = [
        @start,
        {:request, "GET", "/", [], nil},
        {:frames,
         [{:headers, 1, [{":status", "200"}], false}, {:headers, 1, [{"x-trailer", "1"}], true}],
         0}
      ]

      {library, reference} = last_of(script, context)
      assert {{:ok, [{:status, 1, 200}, {:headers, 1, []}, {:done, 1}]}, _view, []} = library

      assert {{:ok,
               [
                 {:status, 1, 200},
                 {:headers, 1, []},
                 {:headers, 1, [{"x-trailer", "1"}]},
                 {:done, 1}
               ]}, _view, []} = reference
    end

    test "a PRIORITY_UPDATE frame of the server is an error of the connection (RFC 9218, section 7.1)",
         context do
      # Mint does not know the frame type 0x10: the frame has no effect.
      frame = <<7::24, 0x10, 0, 0::32, 1::32, "u=1">>
      script = [@start, {:request, "GET", "/", [], nil}, {:bytes, frame}]
      {library, reference} = last_of(script, context)

      assert {{:error, {:http2, :protocol_error}, []}, %{read: false},
              [{:goaway, :protocol_error}]} = library

      assert {{:ok, []}, %{read: true, requests: 1}, []} = reference
    end

    test "SETTINGS_NO_RFC7540_PRIORITIES is 0 or 1 (RFC 9218, section 2.1)", context do
      # Mint does not know the setting 0x9: the value has no effect.
      frame = <<6::24, 4, 0, 0::32, 9::16, 2::32>>

      for script <- [[{:bytes, frame}], [@start, {:bytes, frame}]] do
        {library, reference} = last_of(script, context)

        assert {{:error, {:http2, :protocol_error}, []}, %{read: false},
                [{:goaway, :protocol_error}]} = library

        assert {{:ok, []}, %{read: true}, [:settings_ack]} = reference
      end
    end

    test "the acknowledgement of SETTINGS has a time limit (section 6.5.3)", context do
      # With the limit 0, each message of the server comes after the limit.
      Process.put(:settings_timeout, 0)
      script = [@start, {:request, "GET", "/", [], nil}]

      # The message has no acknowledgement: the library closes the
      # connection, and Mint does not.
      [library, library_request] = run(HTTP2, script, context)
      [reference, reference_request] = run(Mint.HTTP2, script, context)

      assert {{:error, {:http2, :settings_timeout}, []}, %{read: false},
              [:settings_ack, {:goaway, :settings_timeout}]} = library

      assert {{:error, {:http2, :closed}}, _view, []} = library_request
      assert {{:ok, []}, %{read: true}, [:settings_ack]} = reference
      assert {:ok, %{requests: 1}, [{:headers, 1, _fields, true}]} = reference_request

      # The message has the acknowledgement: the results are equal.
      script = [{:frames, [{:settings, []}, :settings_ack], 0}, {:request, "GET", "/", [], nil}]
      assert [{{:ok, []}, _view, [:settings_ack]}, _request] = compare(script, context)
    end

    test "a SETTINGS frame with two wrong values gives the error of the window first (section 6.5.2)",
         context do
      settings = [enable_push: true, initial_window_size: 2_147_483_648]
      {library, reference} = last_of([@start, {:frames, [{:settings, settings}], 0}], context)
      assert {{:error, {:http2, :flow_control_error}, []}, _view, _frames} = library
      assert {{:error, {:http2, :protocol_error}, []}, _view, _frames} = reference
    end
  end
end
