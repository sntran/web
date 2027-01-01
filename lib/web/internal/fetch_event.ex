defmodule Web.Internal.FetchEvent do
  @moduledoc false
  # One event `fetch` of a handler: a request to the callback `c:Web.fetch/2`,
  # and the response of the handler. See `tla/ServerExchange.tla`.
  #
  # Three processes do the exchange:
  #
  #   * C, the process that calls `start/1`. It has the other end of the
  #     request: `Web.Internal.PlugExchange` (the process of a conn of
  #     Plug), or `Web.Dispatcher.HTTP.ServiceWorker` (the process of a
  #     request of `Web.fetch/2`, for the setting `:service_worker`). It
  #     reads the chunks of a stream body from the process of the stream. All
  #     the other messages of the exchange go to an alias of C. At the end,
  #     `stop/2` removes the alias, and the messages that come after it have
  #     no effect.
  #   * W, the watcher. It has the controller of the signal of the
  #     request. When C stops before the end of the exchange, or when C
  #     tells it, W aborts the signal. The signal has a process only when
  #     something waits for the abort: see `Web.AbortSignal`. The abort
  #     listeners run in a new process: W runs no code of the user, thus it
  #     answers each message at once.
  #   * H, the handler process. It makes the request, and calls `fetch/2`.
  #     It owns the streams and the promises of the handler. It sends the
  #     head of the response to C. For a stream body, it gives its reader to C
  #     and waits: when the exchange ends, or C stops, H cancels the stream.
  #
  # W is also the keeper of the event of the handler: it has the promises
  # of `Web.ExtendableEvent.wait_until/2`. The promises stop with their
  # owner H. Thus H does not stop at the end of the exchange: it tells W
  # that it is idle, and W tells it to stop. W does this when the exchange
  # ended, the abort listeners ended, and each promise settled. The event
  # is active until then. C does not wait for the promises: it can do
  # different work. See `Web.Internal.Lifetime`.
  #
  # C starts H, which waits, and then W, which knows H from its start.
  # Then C tells H to call the handler. Thus W knows H before the handler
  # uses the event or the signal. The three processes have no links. Each
  # one monitors the others that it needs.
  #
  # ## The messages to C
  #
  # `exchange` is the alias of C:
  #
  #   * `{exchange, :head, head, body}`: the response. `head` is the result of
  #     the option `:head`. `body` is `{:bytes, bytes}`, `{:bytes, nil}` for
  #     a response with no body, or `{:stream, reader}`: see "The stream
  #     body". After this message, H sends nothing;
  #   * `{exchange, :next}`: the handler gave `nil`, thus no response;
  #   * `{exchange, :upgrade, upgrade}`: the handler gave a WebSocket of the
  #     request. `upgrade` is the result of `Web.Internal.WebSocket.accept/4`.
  #     Only a request with the field `upgrade` can give this message. The
  #     exchange then ends with the connection of the WebSocket: see "The
  #     upgrade";
  #   * `{exchange, :failure, kind, reason, stacktrace}`: the handler failed;
  #   * `{exchange, :read, reply}`: a read of the body of the request, from
  #     `read/1`. C answers it with `answer/2`, also while it takes the
  #     response: a response body can come from the body of the request;
  #   * `{[:alias | read], reply}`: the answer of the stream body to the read
  #     `read`, for `chunk/2`;
  #   * `{:DOWN, read, :process, pid, reason}`: the process of the stream body
  #     stopped with no answer: see `body_stopped/1`;
  #   * `{:DOWN, h_monitor, :process, pid, reason}`: H stopped. Its messages
  #     come before this message.
  #
  # ## The stream body
  #
  # C calls `read_body/2` with the reader of the head, and `read_next/1` after
  # it used a chunk. Each of these sends one read to the process of the stream,
  # with the lock of the reader of H. Thus:
  #
  #   * a chunk goes from the stream to C in one message. H does no work for
  #     it, and stays in hibernation;
  #   * C has one read at a time: a client that does not read stops the source
  #     of the stream;
  #   * C serves the reads of the body of the request while it waits for a
  #     chunk.
  #
  # C must not wait for the end of the stream at the end of the exchange: it
  # removes its read, and H does the cancel. H stays the holder of the lock.
  #
  # ## The upgrade
  #
  # With a WebSocket, the exchange continues after the return of the plug, and
  # the process of the connection has its other end: see
  # `Web.Internal.WebSocket.Server`. This process can be a different one than C,
  # and C can stop. Thus W does not monitor C any more:
  #
  #   * C calls `upgraded/2`: W monitors the engine of the socket, which always
  #     stops when there is no upgrade;
  #   * the server calls the first callback, and the engine calls `opened/2`: W
  #     monitors the process of the connection;
  #   * that process calls `ended/2` at the end of the connection.
  #
  # See `tla/WebSocketUpgrade.tla`.

  alias Web.AbortController
  alias Web.AbortSignal
  alias Web.AsyncContext.Variable
  alias Web.DOMException
  alias Web.ExtendableEvent
  alias Web.Internal.Bytes
  alias Web.Internal.LazyStream
  alias Web.Internal.Lifetime
  alias Web.Internal.Secret
  alias Web.Internal.WebSocket
  alias Web.Promise
  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultReader
  alias Web.TypeError

  # The largest number of chunks of the queue of the stream body that one read
  # takes.
  @batch 64

  # The time after which H hibernates while C reads the stream body.
  @idle 1_000

  # The first heap of H: 33 KB. With the usual first heap, the work of a small
  # request needs several garbage collections, and they are approximately 10 % of
  # its processor time.
  @heap_words 4_185

  # The objects of a WebSocket that a handler can give as its response.
  @web_sockets [Web.WebSocket, Web.WebSocketStream]

  @typedoc "The process W, and the alias of C."
  @type keeper :: {pid(), reference()}

  @typedoc """
  The options of `start/1`:

    * `:handler` - the module, or the function;
    * `:request` - makes the request for the handler, in H. It gets the
      signal of the request, and the keeper;
    * `:info` - the members of the `SocketInfo` for the event;
    * `:head` - makes the head of the message to C from the response, in H;
    * `:context` - the context of the code of the handler: see `context/0`.
  """
  @type options :: %{
          handler: module() | (Web.Request.t(), ExtendableEvent.t() -> term()),
          request: (AbortSignal.t(), keeper() -> Web.Request.t()),
          info: map(),
          head: (Web.Response.t() -> term()),
          context: context()
        }

  @typedoc """
  The list `$callers`, the metadata of `Logger`, and the values of the variables
  of `Web.AsyncContext`.
  """
  @type context :: {[pid()], keyword(), Variable.mapping()}

  @typedoc """
  The exchange, for the functions of C. `body` is the reader of the stream body
  while C reads it, or `{:cancel, reason}` with the reason for the cancel of H.
  `read` is the monitor of the last read, or the monitor of H before the first
  one.
  """
  @type t :: %{
          exchange: reference(),
          w: pid(),
          h: pid(),
          h_monitor: reference(),
          body: :none | ReadableStreamDefaultReader.t() | {:cancel, term()},
          read: reference()
        }

  # ---------------------------------------------------------------------------
  # C
  # ---------------------------------------------------------------------------

  @doc """
  Starts the handler for a request. The calling process is C: it gets the
  messages.
  """
  @spec start(options()) :: t()
  def start(options) do
    exchange = :erlang.alias([:explicit_unalias])
    c = self()
    controller = AbortController.new()
    signal = controller.signal

    h =
      :erlang.spawn_opt(fn -> handle(c, exchange, options, signal) end,
        min_heap_size: @heap_words
      )

    h_monitor = Process.monitor(h)
    # "All these events should be dispatched in an empty AsyncContext": no code
    # of the application causes the event `abort` (the web integration of the
    # proposal "AsyncContext").
    context = put_elem(options.context, 2, %{})
    w = spawn(fn -> watch(c, h, exchange, controller, context) end)
    send(h, {exchange, :start, w})
    %{exchange: exchange, w: w, h: h, h_monitor: h_monitor, body: :none, read: h_monitor}
  end

  @doc "C takes the stream body of the response, and reads its first chunk."
  @spec read_body(t(), ReadableStreamDefaultReader.t()) :: t()
  def read_body(event, reader), do: read_next(%{event | body: reader})

  @doc """
  C used the last chunk, and reads the next one. The answer is the message
  `{[:alias | read], reply}`, or the stop of the stream
  `{:DOWN, read, :process, pid, reason}`, with the field `:read` of the
  result. `chunk/2` takes the reply.
  """
  @spec read_next(t()) :: t()
  def read_next(%{body: %{controller_pid: pid, lock: lock}} = event),
    do: %{event | read: Web.Stream.send_alias_request(pid, {:read_batch, lock, @batch})}

  @doc """
  The reply to a read of the stream body: `{:chunk, data, event}` with the
  bytes as iodata, `{:end, event}`, or `{:error, reason, event}`. A chunk can
  have no bytes.
  """
  @spec chunk(t(), term()) :: {:chunk, iodata(), t()} | {:end, t()} | {:error, term(), t()}
  def chunk(event, reply) do
    case ReadableStreamDefaultReader.batch_result(reply) do
      {:ok, chunks} ->
        case chunk_data(chunks) do
          {:ok, data} -> {:chunk, data, event}
          {:error, error} -> {:error, error, %{event | body: {:cancel, error}}}
        end

      :done ->
        {:end, %{event | body: :none}}

      {:error, reason} ->
        {:error, reason, %{event | body: :none}}
    end
  end

  @doc "The error of a stream body whose process stopped."
  @spec body_stopped(term()) :: Exception.t()
  def body_stopped(reason),
    do: %TypeError{message: "The body of the response stopped: #{inspect(reason)}"}

  @doc "C answers a read of `read/1`."
  # A message to an alias does not have the alias: the answer has it, thus
  # the reader takes only the answer to its read.
  @spec answer(reference(), term()) :: :ok
  def answer(reply, answer) do
    send(reply, {reply, answer})
    :ok
  end

  @doc "Aborts the signal of the request. The exchange continues."
  @spec abort(t()) :: :ok
  def abort(%{w: w, exchange: exchange}) do
    send(w, {exchange, :abort})
    :ok
  end

  @doc """
  The end of the exchange: C tells W and H, removes its alias and its
  monitor, and takes the messages of the exchange from its mailbox. When the
  response is not complete, `{:abort, reason}` aborts the signal of the
  request.
  """
  @spec stop(t(), {:abort, term()} | nil) :: :ok
  def stop(event, abort) do
    ended(event, abort)
    release(event)
  end

  @doc """
  The end of the exchange, as `stop/2`, in the process of the connection of a
  WebSocket: see "The upgrade".
  """
  @spec ended(t(), {:abort, term()} | nil) :: :ok
  def ended(%{exchange: exchange} = event, abort) do
    send(event.w, {exchange, :ended, abort})
    send(event.h, {exchange, :ended, cancel_reason(event.body)})
    :ok
  end

  defp cancel_reason({:cancel, reason}), do: reason
  defp cancel_reason(_body), do: DOMException.abort_error()

  @doc """
  The server does the upgrade to the WebSocket of `engine`. C gets no message
  of the exchange any more, and it can stop.
  """
  @spec upgraded(t(), pid()) :: :ok
  def upgraded(%{exchange: exchange} = event, engine) do
    send(event.w, {exchange, :upgraded, engine})
    release(event)
  end

  @doc "`pid` is the process of the connection of the WebSocket."
  @spec opened(keeper(), pid()) :: :ok
  def opened({w, exchange}, pid) do
    send(w, {exchange, :opened, pid})
    :ok
  end

  defp release(%{exchange: exchange} = event) do
    :erlang.unalias(exchange)
    Process.demonitor(event.h_monitor, [:flush])
    Process.demonitor(event.read, [:flush])
    flush(exchange, event.read)
  end

  defp flush(exchange, read) do
    receive do
      message when is_tuple(message) and elem(message, 0) == exchange ->
        flush(exchange, read)

      {[:alias | ^read], _reply} ->
        flush(exchange, read)
    after
      0 -> :ok
    end
  end

  @doc """
  Reads the next part of the body of the request from C, in the process of
  the reader. Returns the answer of C, or `{:error, :closed}` after the end
  of the exchange.

  The read goes to C, which answers it, and to W, which answers it at the
  end of the exchange. The first answer removes the alias.
  """
  @spec read(keeper()) :: term()
  def read({w, exchange}) do
    reply = Process.monitor(w, alias: :reply_demonitor)
    send(w, {exchange, :read, reply})
    send(exchange, {exchange, :read, reply})

    receive do
      {^reply, answer} -> answer
      {:DOWN, ^reply, :process, _pid, _reason} -> {:error, :closed}
    end
  end

  @doc """
  The context of a process that does work for the calling process: the list
  `$callers`, as a `Task` makes it, the metadata of `Logger`, and the values of
  the variables of `Web.AsyncContext`. A callback of a promise runs in the
  process of the promise: the list also has the owner of that promise.
  """
  @spec context() :: context()
  def context, do: {callers(), Logger.metadata(), Variable.__mapping__()}

  @doc "The list `$callers` of `context/0`."
  @spec callers() :: [pid()]
  def callers, do: Enum.uniq([self(), Promise.owner() | Process.get(:"$callers", [])])

  @doc """
  The context of the code of the service worker, from the context of the
  process that started the event. The list `$callers` has the supervisor of the
  library: it tells `worker?/1` that this code makes a request.
  """
  @spec worker_context(context()) :: context()
  def worker_context({callers, metadata, variables}),
    do: {callers ++ [Process.whereis(Web.Supervisor)], metadata, variables}

  @doc "TRUE when the code of the service worker has these callers."
  @spec worker?([pid()]) :: boolean()
  def worker?(callers), do: Process.whereis(Web.Supervisor) in callers

  # ---------------------------------------------------------------------------
  # W
  # ---------------------------------------------------------------------------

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
      # The process with the other end of the exchange: C, or the engine or
      # the process of the connection of a WebSocket.
      c_monitor: Process.monitor(c),
      upgrade: nil,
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
        w |> abort(DOMException.abort_error()) |> watch_loop()

      {^exchange, :ended, abort} ->
        Process.demonitor(c_monitor, [:flush])

        w =
          case abort do
            {:abort, reason} -> abort(w, reason)
            nil -> w
          end

        w |> ended() |> watch_loop()

      {^exchange, upgrade, pid} when upgrade in [:upgraded, :opened] ->
        w |> follow(upgrade, pid) |> watch_loop()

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
        w |> abort(DOMException.abort_error()) |> ended() |> watch_loop()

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

  # See "The upgrade". The engine can tell `:opened` before C tells
  # `:upgraded`: the messages of two processes have no sequence.
  defp follow(%{ended: true} = w, _upgrade, _pid), do: w
  defp follow(%{upgrade: :opened} = w, :upgraded, _pid), do: w

  defp follow(w, upgrade, pid) do
    Process.demonitor(w.c_monitor, [:flush])
    %{w | c_monitor: Process.monitor(pid), upgrade: upgrade}
  end

  defp watch_read(%{ended: true} = w, reply) do
    answer(reply, {:error, :closed})
    w
  end

  defp watch_read(w, reply), do: %{w | read: reply}

  # The signal is aborted before W continues: thus the handler that finds
  # the end of the exchange reads the signal as aborted. The abort
  # listeners run in a new process, with the context of C, but with no value of
  # a variable of `Web.AsyncContext`: see `start/1`. The promises
  # that they make belong to H, as the promises of the handler: thus a
  # listener can give them to the event.
  defp abort(%{aborted: true} = w, _reason), do: w

  defp abort(%{context: context, h: h} = w, reason) do
    monitor =
      AbortSignal.__signal_abort_later__(w.controller, reason, fn ->
        put_context(context)
        Promise.put_owner(h)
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

  defp put_context({callers, metadata, variables}) do
    Process.put(:"$callers", callers)
    Logger.metadata(metadata)
    Variable.__swap__(variables)
  end

  # ---------------------------------------------------------------------------
  # H
  # ---------------------------------------------------------------------------

  # When C stops before it starts H, the handler gets no call.
  defp handle(c, exchange, options, signal) do
    c_monitor = Process.monitor(c)

    receive do
      {^exchange, :start, w} ->
        put_context(options.context)
        s = %{exchange: exchange, w: w, c: c, c_monitor: c_monitor, head: options.head}
        handle(options, signal, s)

      {:DOWN, ^c_monitor, :process, _pid, _reason} ->
        :ok
    end
  end

  defp handle(options, signal, %{w: w, exchange: exchange} = s) do
    event = ExtendableEvent.__create__("fetch", options.info, {w, exchange})

    outcome =
      try do
        request = options.request.(signal, {w, exchange})
        {:fulfilled, call(options.handler, request, event)}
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

  # The outcome of the handler. A promise gives its outcome. The promise is
  # a lifetime promise of the event, as the promise of `respondWith()` in
  # the Service Workers Standard: H also waits for it after the stop of C,
  # and then cancels the body of the late response (see `wait_body/3`).
  defp settle({:fulfilled, %Promise{state: {status, _value} = outcome}})
       when status in [:fulfilled, :rejected],
       do: outcome

  defp settle({:fulfilled, %Promise{pid: pid} = promise}) when is_pid(pid) do
    ref = Promise.__subscribe__(promise)

    receive do
      {:web_promise, ^ref, outcome} -> outcome
      {:DOWN, ^ref, :process, _pid, _reason} -> Promise.wait(promise)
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
        send_head(response, {:stream, reader}, s)
        wait_body(reader, s)

      {:error, message} ->
        respond_error(message, s)
    end
  end

  # A WebSocket of the request: C does the upgrade. H stays until the engine
  # of the socket stopped, because it is the holder of the socket: without
  # this wait, the listeners would not get the last events. C can stop: see
  # "The upgrade". W knows the end of the exchange.
  defp respond({:fulfilled, %module{} = socket}, s) when module in @web_sockets do
    case WebSocket.accept(socket.address, socket.cells, s.exchange, s.c) do
      {:ok, upgrade} ->
        monitor = Process.monitor(socket.address)
        Process.demonitor(s.c_monitor, [:flush])
        send(s.exchange, {s.exchange, :upgrade, upgrade})
        # The wait is as long as the connection: H gives its garbage back.
        :erlang.hibernate()

        receive do
          {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
        end

      :error ->
        respond_error(
          "The WebSocket of the handler is closed, or it is not a WebSocket of this request.",
          s
        )
    end
  end

  defp respond({:fulfilled, other}, s) do
    respond_error(
      "The handler must give a Web.Response, a WebSocket of the request, or nil, " <>
        "got: #{Secret.shown(other)}.",
      s
    )
  end

  defp respond_error(message, s) do
    respond({:failure, :error, %TypeError{message: message}, []}, s)
  end

  defp kind(reason) when is_exception(reason), do: :error
  defp kind(_reason), do: :throw

  defp send_head(response, body, %{exchange: exchange} = s) do
    send(exchange, {exchange, :head, s.head.(response), body})
  end

  # A body of known bytes goes with the head, with no stream process. A
  # body that a read used, or that has a reader, cannot be sent.
  defp response_body(nil), do: {:bytes, nil}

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

  # C reads the stream body: see "The stream body". The cancel of a stream that
  # ended has no effect. A stream can wait for a chunk for a long time, such as
  # a stream of server-sent events: H then hibernates, and keeps only its stack.
  defp wait_body(reader, %{exchange: exchange, c_monitor: c_monitor} = s, idle \\ @idle) do
    receive do
      {^exchange, :ended, reason} ->
        cancel(reader, reason)

      {:DOWN, ^c_monitor, :process, _pid, _reason} ->
        cancel(reader, DOMException.abort_error())
    after
      idle ->
        :erlang.hibernate()
        wait_body(reader, s, :infinity)
    end
  end

  # H does not need the outcome: a rejection has no report.
  defp cancel(reader, reason),
    do: reader |> ReadableStreamDefaultReader.cancel(reason) |> Promise.__forget__()

  # The chunks as iodata.
  defp chunk_data(chunks) do
    Enum.reduce_while(chunks, {:ok, []}, fn chunk, {:ok, data} ->
      case Bytes.to_binary(chunk) do
        {:ok, bytes} -> {:cont, {:ok, [data | bytes]}}
        :error -> {:halt, {:error, chunk_error(chunk)}}
      end
    end)
  end

  defp chunk_error(chunk) do
    %TypeError{
      message:
        "A chunk of the body of the response must be a Web.Uint8Array, got: " <>
          "#{Secret.shown(chunk)}."
    }
  end

  # H waits for the end of the exchange. Its objects stay until C sent the
  # response.
  defp wait_end(%{exchange: exchange, c_monitor: c_monitor}) do
    receive do
      {^exchange, :ended, _reason} -> :ok
      {:DOWN, ^c_monitor, :process, _pid, _reason} -> :ok
    end
  end
end
