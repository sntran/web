defmodule Web.Dispatcher.RequestProcess do
  @moduledoc false

  # The process of a request of a dispatcher, and the body that it holds.
  # `Web.Dispatcher.HTTP` uses it.
  #
  # The promise of `fetch` is a small process: the process of the request.
  # It owns the socket of its connection while the response comes, and
  # holds the body. The socket sends its messages to it directly, and it
  # never waits in a blocking call. Thus it always answers: the readers,
  # the abort signal, and the time limits.
  #
  #   * At the start of the body, the process waits for the end of the body
  #     for 1 ms. A body that ends in that time goes in the struct of the
  #     response, and the process stops. Thus a small response has no
  #     process, and `text/1` starts none. See `Web.Internal.LazyStream`.
  #   * Else the promise settles with the response, as the Fetch Standard
  #     specifies, and the process holds the body. A read of all the bytes,
  #     such as `text/1`, gets them in one message at the end of the body. A
  #     stream read makes a stream process, and the process gives each piece
  #     to it when it pulls. A reader with no stream, a `Web.EventSource`,
  #     gets each piece in one message: see `push_body/1`.
  #   * The network side stops to read its socket while the process has
  #     64 KiB that no reader took: the backpressure. See `credit/1` of the
  #     network module.
  #   * A body that no process reads in the time of `unread_body_timeout`
  #     releases its connection, and a later read rejects. When the owner
  #     stops, the body waits for the linger time, as a stream does.
  #   * The process monitors each reader: the stream process, the process
  #     of a read of all the bytes, and the reader of `push_body/1`. When
  #     the reader stops, the body stops, and the connection closes. A read
  #     of all the bytes has no backpressure: with no monitor, the process
  #     would read the full body for a reader that stopped.
  #
  # A connection that fails before the end of the body gives an error to
  # each read: a body that is not complete never looks complete. A cancel or
  # an abort closes the connection. See `tla/ResponseBody.tla`.
  #
  # ## The task of the response
  #
  # The step "processResponse" of the Fetch Standard (the promise fulfils
  # with the response, or rejects for a network error) is a task of the
  # event loop of the global object of the caller. With the event loop of a
  # host, the process of the request is the engine of this task: see
  # `Web.Internal.PromiseCell.settle_in_task/1`. The process keeps its
  # subscription to the signal until the task runs. An abort before the
  # task (also between the head and the time when the promise settles)
  # rejects the promise with the abort reason at once, as the steps "abort
  # the fetch() call" specify, and the connection closes. The task then does
  # nothing. With no event loop, the promise settles at once.
  #
  # The context has `:report`, a function that the process calls at the end
  # of the body, before a reader gets the end: the HTTP dispatcher gives the
  # entry of Resource Timing there.
  #
  # The network side is a module with the callbacks below. Its functions
  # run in the process of the request, and keep their state in its process
  # dictionary. It gives the events of the response in their sequence:
  # first the events of the dispatcher, then `{:data, piece}` for each piece
  # of the body, and `:done` or `{:error, reason}` at the end. A reader that
  # waits for the next piece calls `read/0` of the network: with no reader,
  # the network can stop the work that gives no piece.

  alias Web.AsyncContext.Snapshot
  alias Web.Internal.ContentDecoder
  alias Web.Internal.EventLoop
  alias Web.Internal.LazyStream
  alias Web.Internal.PromiseCell
  alias Web.ReadableStream

  @doc "The next event of the response, or `:none` when no event is ready."
  @callback next() :: {:ok, term()} | :none

  @doc "Takes a message of the network. Returns `:unknown` for a different message."
  @callback handle(term()) :: :handled | :unknown

  @doc """
  The time in milliseconds until the end of the next time limit of the
  network, or `:infinity`: for example the receive timeout.
  """
  @callback wait_time() :: timeout()

  @doc """
  A time limit of the network is over: the request fails. A network whose
  `wait_time/0` is always `:infinity` does not have it.
  """
  @callback expire() :: :ok
  @optional_callbacks expire: 0

  @doc "Bytes of the body left the buffer of the process."
  @callback credit(non_neg_integer()) :: :ok

  @doc """
  A reader waits for the next piece of the body. While no reader waits, the
  network can stop the work that gives no piece.
  """
  @callback read() :: :ok

  @doc "The process used the end of the response, after the promise settled."
  @callback finish() :: :ok

  @doc "Stops the request: the connection closes, and no more events come."
  @callback close() :: :ok

  # The bytes that a body keeps while no process reads it.
  @held_high_water_mark 65_536

  # The pieces of a held body that are smaller than this size join into one
  # binary: see `add_piece/2`.
  @small_piece 1_024

  # The time in microseconds that the process waits for the end of the body
  # before the promise settles. A body that ends in this time goes in the
  # struct, and the response has no process. A body that does not end in
  # this time stays in this process, and the promise settles with the
  # headers, as the Fetch Standard specifies.
  @complete_wait 1_000

  # The process of a request starts with a heap for the work of one
  # request: a heap that grows step by step needs garbage collections.
  @heap_words 4_096

  @doc """
  Starts the process of a request, and returns its promise: the process is
  the promise. In the process, `run.(request, context)` does the request
  with the functions of this module. The promise settles with the response,
  or with `rejection.(reason)` for a failure.
  """
  @spec start(Web.Request.t(), module(), (term() -> term()), (Web.Request.t(), map() -> term())) ::
          Web.Promise.t()
  def start(%Web.Request{} = request, network, rejection, run)
      when is_atom(network) and is_function(rejection, 1) and is_function(run, 2) do
    owner = Web.Promise.owner()
    snapshot = Snapshot.new()
    context = %{rejection: rejection, owner: owner, network: network, host: EventLoop.host()}

    pid =
      :erlang.spawn_opt(
        fn -> Snapshot.run(snapshot, fn -> run_process(request, context, run) end) end,
        min_heap_size: @heap_words
      )

    PromiseCell.promise(pid)
  end

  defp run_process(request, context, run) do
    # The process is the promise of `fetch`: a pending promise stops when its
    # owner stops, and a settled one keeps its outcome for the linger time.
    PromiseCell.start(context.owner, context.host)
    Web.Promise.put_owner(context.owner)

    # The signal of the request has no process: the request subscribes to
    # the process of its source. See `Web.AbortSignal`.
    source = Web.AbortSignal.__source__(request.signal)

    subscription =
      case Web.AbortSignal.subscribe(source) do
        {:ok, subscription} ->
          context = Map.put(context, :subscription, subscription)
          with_request_signal(source, fn -> run.(request, context) end)
          await_task(context)
          subscription

        {:error, :aborted} ->
          abort_fetch(context)
          nil
      end

    # The work is complete: the signal has no more use. The process keeps
    # the outcome for the linger time.
    Web.AbortSignal.unsubscribe(subscription)
    PromiseCell.linger()
  end

  # The response of the request, and the streams that a read of its body
  # makes, get the source of the signal of the request. Thus an abort puts
  # the body in the errored state.
  defp with_request_signal(%Web.AbortSignal{} = signal, fun) do
    Web.AsyncContext.with_signal(signal, fun)
  end

  defp with_request_signal(_signal, fun), do: fun.()

  # The work is complete, and the task of the response waits for the event
  # loop: an abort still rejects the promise. The network is complete, thus
  # a stop has nothing to close.
  defp await_task(context) do
    if PromiseCell.queued?() do
      receive do
        message ->
          case other_event(message, context) do
            {:aborted, _reason} -> abort_fetch(context)
            {:owner_down, _reason} -> exit(:normal)
            _other -> await_task(context)
          end
      end
    end
  end

  @doc """
  The promise rejects with `rejection.(reason)`, for a network error. With
  the event loop of a host, the rejection waits for its task.
  """
  @spec reject(map(), term()) :: :ok
  def reject(context, reason),
    do: PromiseCell.settle_in_task({:rejected, context.rejection.(reason)})

  @doc """
  The promise fulfils with the response. With the event loop of a host,
  the fulfilment waits for its task.
  """
  @spec resolve(map(), Web.Response.t()) :: :ok
  def resolve(_context, response), do: PromiseCell.settle_in_task({:fulfilled, response})

  # The steps "abort the fetch() call": the promise rejects with the abort
  # reason at once, also while its task waits.
  defp abort_fetch(context), do: PromiseCell.settle({:rejected, context.rejection.(:aborted)})

  @doc """
  The next event. The events of the network, of the signal, and of the
  readers of the body come as messages. Each wait of the process uses this
  function:

    * an event of the network;
    * `:network` for a message of the network that gives no event;
    * `:promise_message` for a message of the promise;
    * `{:aborted, reason}`, `{:owner_down, reason}`, or `{:message, message}`;
    * `:timeout` at the end of `timeout`.
  """
  @spec next_event(map(), timeout()) :: term()
  def next_event(context, timeout) do
    case context.network.next() do
      {:ok, event} -> event
      :none -> receive_event(context, timeout)
    end
  end

  # The process examines the time limits of the network before each wait.
  # A `receive` takes a message that is in the mailbox before it examines
  # its time, also with the time 0. Thus a server that sends with no gap
  # always puts a message in the mailbox before the wait, and the `after`
  # clause never runs. At the end of a time limit, the request thus fails
  # before the process takes a message. A message that comes in a wait
  # comes before the end of the wait. See `tla/HeadersTimeout.tla`.
  defp receive_event(%{network: network} = context, timeout) do
    case network.wait_time() do
      0 ->
        network.expire()
        network_event(network)

      wait ->
        wait_event(context, timeout, wait)
    end
  end

  defp wait_event(%{network: network} = context, timeout, wait) do
    receive do
      message ->
        case network.handle(message) do
          :handled -> network_event(network)
          :unknown -> other_event(message, context)
        end
    after
      min(timeout, wait) ->
        if wait <= timeout do
          network.expire()
          network_event(network)
        else
          :timeout
        end
    end
  end

  defp network_event(network) do
    case network.next() do
      {:ok, event} -> event
      :none -> :network
    end
  end

  # A message of the promise: an await, or the end of the owner. Then an
  # abort, a message of a reader, or a message with no use.
  defp other_event(message, context) do
    case PromiseCell.handle(message) do
      :handled -> :promise_message
      {:owner_down, reason} -> {:owner_down, reason}
      :expired -> :promise_message
      :unknown -> abort_or_message(message, context)
    end
  end

  defp abort_or_message(message, context) do
    case abort_event(message, Map.get(context, :subscription)) do
      nil -> {:message, message}
      reason -> {:aborted, reason}
    end
  end

  # The messages of the subscription to the abort signal: see
  # `Web.AbortSignal.receive_abort/3`. The source of the signal of a request
  # is a `Web.AbortSignal` or `nil`: see `Web.Request.new/2`. A signal whose
  # process stopped is an aborted signal.
  defp abort_event({:abort, ref, reason}, %{type: :abort_signal, ref: ref}), do: reason

  defp abort_event({:DOWN, monitor, :process, _pid, reason}, %{monitor_ref: monitor}) do
    case reason do
      {:shutdown, {:aborted, reason}} -> reason
      _reason -> Web.AbortSignal.default_reason()
    end
  end

  defp abort_event(_message, _subscription), do: nil

  @doc """
  Reads a body that a process holds, with no stream process: the reader
  gets each piece in one message. Call it after
  `Web.Internal.LazyStream.take/1` gave `:held`. Returns the tag of the
  messages:

    * `{tag, {:data, bytes}}` for the bytes that the process has, and then
      for each piece;
    * `{tag, :done}` or `{tag, {:error, error}}` at the end;
    * `{:DOWN, tag, :process, holder, reason}` when the holder stops first.

  The bytes that the reader got stay in the count of the network until the
  reader gives them back with `credit_body/2`. Thus the reader has 64 KiB
  at most that it did not give back, as the backpressure of each body.
  """
  @spec push_body(LazyStream.t()) :: reference()
  def push_body(%LazyStream{source: {:held, holder}, ref: ref}) do
    tag = Process.monitor(holder)
    send(holder, {:web_body, ref, {:push, tag, self()}})
    tag
  end

  @doc "Gives back bytes that a reader of `push_body/1` used."
  @spec credit_body(LazyStream.t(), pos_integer()) :: :ok
  def credit_body(%LazyStream{source: {:held, holder}, ref: ref}, bytes) do
    send(holder, {:web_body, ref, {:credit, bytes}})
    :ok
  end

  @doc "A pending promise stops when its owner stops, and its work stops."
  @spec stop_request(map()) :: no_return()
  def stop_request(context) do
    context.network.close()
    exit(:normal)
  end

  @doc "An abort before the response: the connection closes, and the promise rejects."
  @spec abort_request(map()) :: :ok
  def abort_request(context) do
    context.network.close()
    abort_fetch(context)
  end

  # ---------------------------------------------------------------------------
  # The body of the response
  # ---------------------------------------------------------------------------

  @doc """
  The network gives the body of the response. `response.(body)` makes the
  response with a body: the promise settles with it. The process holds the
  body until its end, and then returns.
  """
  @spec hold_body(map(), Web.Request.t(), (ReadableStream.t() -> Web.Response.t())) :: term()
  def hold_body(context, request, response) do
    body = %{
      context: context,
      network: context.network,
      response: response,
      lazy: LazyStream.new({:held, self()}, request.signal),
      pieces: [],
      size: 0,
      ended: nil,
      mode: :buffer,
      taker: nil,
      stream: nil,
      reader_monitor: nil,
      stream_wants?: false,
      deadline: deadline(Web.Application.unread_body_timeout()),
      # The limit of a read of all the bytes: see `reader_request/2`.
      limit: :infinity
    }

    collect(body, System.monotonic_time(:microsecond) + @complete_wait)
  end

  # Before the promise settles: the process collects the body for a short
  # time. A body that ends in this time goes in the struct of the response.
  # The promise settles with the headers at the end of the time, at the
  # limit of the queue, at a failure, or at an abort.
  defp collect(body, until) do
    body.context
    |> next_event(collect_wait(until))
    |> collect_event(body, until)
  end

  defp collect_wait(until) do
    max(div(until - System.monotonic_time(:microsecond) + 999, 1_000), 0)
  end

  # The time can end while pieces come: for example the content decoder
  # gives a small piece for each pull of a body that takes long to decode.
  defp collect_event({:data, piece}, body, until) do
    body = add_piece(body, piece)

    if body.size >= @held_high_water_mark or collect_wait(until) == 0,
      do: settle_held(body),
      else: collect(body, until)
  end

  # The body is complete: it goes in the struct, and the process stops.
  # The entry of Resource Timing goes to the buffer before the promise
  # settles.
  defp collect_event(:done, body, _until) do
    :ok = report(body.context)
    lazy = %{body.lazy | source: {:bytes, bytes(body)}}
    resolve(body.context, body.response.(%ReadableStream{lazy: lazy}))
    body.network.finish()
  end

  # A failure, or an abort, gives a response whose body has the error.
  defp collect_event({:error, reason}, body, _until), do: fail(body, body_error(reason))

  defp collect_event({:aborted, reason}, %{context: %{host: nil}} = body, _until) do
    body.network.close()
    fail(body, reason)
  end

  # With an event loop, the task of the response did not run: the abort
  # rejects the promise. See "The task of the response".
  defp collect_event({:aborted, _reason}, body, _until), do: abort_request(body.context)

  defp collect_event({:owner_down, _reason}, body, _until), do: stop_request(body.context)
  defp collect_event(:timeout, body, _until), do: settle_held(body)

  # A message of the network with no event, a message of the promise, or a
  # message with no use. The time can end while messages come: for example
  # the content decoder sends a message to the process for each pull of a
  # body that takes long to decode. The promise then settles at once.
  defp collect_event(_other, body, until) do
    if collect_wait(until) == 0, do: settle_held(body), else: collect(body, until)
  end

  # The body failed before the promise settled: the response has the error
  # in its struct, and this process stops.
  defp fail(body, error) do
    lazy = %{body.lazy | source: {:error, error}}
    resolve(body.context, body.response.(%ReadableStream{lazy: lazy}))
  end

  # The promise settles with the response, and this process holds its body
  # until a read.
  defp settle_held(body) do
    resolve(body.context, body.response.(%ReadableStream{lazy: body.lazy}))
    hold(body)
  end

  # A small piece joins the piece before it, when that piece is small also.
  # Each piece in the list costs approximately 50 to 100 bytes more than
  # its bytes, and the limit of a held body counts only the bytes. Thus a
  # server that sends a body in pieces of one byte, each in a message of
  # its own, does not make the memory of the body much larger than its
  # bytes. A large piece stays as it is, with no copy.
  defp add_piece(%{pieces: [last | rest]} = body, piece)
       when byte_size(piece) < @small_piece and byte_size(last) < @small_piece do
    %{body | pieces: [<<last::binary, piece::binary>> | rest], size: body.size + byte_size(piece)}
  end

  defp add_piece(body, piece) do
    %{body | pieces: [piece | body.pieces], size: body.size + byte_size(piece)}
  end

  defp bytes(body), do: body.pieces |> :lists.reverse() |> IO.iodata_to_binary()

  # The process holds the body. It answers the readers, and applies the
  # lifetime rules of a stream to a body that no process reads.
  defp hold(body) do
    body.context
    |> next_event(hold_timeout(body))
    |> hold_event(body)
  end

  defp hold_event({:data, piece}, body),
    do: body |> add_piece(piece) |> take_piece(piece) |> hold_or_stop()

  defp hold_event(:done, body) do
    :ok = report(body.context)
    body.network.finish()
    body |> end_body({:ok, :done}) |> hold_or_stop()
  end

  defp hold_event({:error, reason}, body),
    do: body |> end_body({:error, body_error(reason)}) |> hold_or_stop()

  # While the task of the response waits, no process has the response: an
  # abort rejects the promise, and the end of the owner stops the pending
  # promise. See "The task of the response".
  defp hold_event({:aborted, reason}, body) do
    if PromiseCell.queued?(), do: abort_request(body.context), else: abort(body, reason)
  end

  defp hold_event({:owner_down, reason}, body) do
    if PromiseCell.queued?(),
      do: stop_request(body.context),
      else: body |> owner_down(reason) |> hold_or_stop()
  end

  defp hold_event({:message, {:web_body, ref, request}}, %{lazy: %{ref: ref}} = body),
    do: body |> reader_request(request) |> hold_or_stop()

  defp hold_event({:message, message}, body), do: body |> other_message(message) |> hold_or_stop()
  defp hold_event(:timeout, body), do: stop_body(body)

  # A message of the network with no event, or a message of the promise.
  # The time limit of a body that no process reads can end while messages
  # come, as in `collect_event/3`.
  defp hold_event(_other, body) do
    if hold_timeout(body) == 0, do: stop_body(body), else: hold(body)
  end

  # The end of the body, before a reader gets it.
  defp report(%{report: report}), do: report.()

  defp hold_or_stop(:stop), do: :ok
  defp hold_or_stop(body), do: hold(body)

  # A body that no process reads has a time limit, and the linger time of
  # an owner that stopped.
  defp hold_timeout(%{mode: :buffer} = body), do: remaining(body.deadline)
  defp hold_timeout(_body), do: :infinity

  # A read of all the bytes takes the bytes that the process has, and each
  # subsequent piece: the bytes leave the buffer at once. The reader gives the
  # limit of the read, for example the setting `:max_body_size`: see
  # `refuse_take/1`. `:infinity` is larger than each integer in the term order.
  #
  # The read has no backpressure, thus the process monitors the reader, as
  # it monitors a stream process: when the reader stops, the body stops,
  # and the connection closes. Else the process reads the body to its end
  # for no reader. See `TakerStop` in `tla/ResponseBody.tla`.
  defp reader_request(body, {:take, reply, pid, limit}) do
    body.network.credit(body.size)

    body = %{
      body
      | mode: :take,
        taker: {reply, pid},
        reader_monitor: Process.monitor(pid),
        limit: limit
    }

    cond do
      body.size > body.limit -> refuse_take(body)
      body.ended -> answer_take(body)
      true -> wait_piece(body)
    end
  end

  # A stream read. The first pull of the stream process comes with its first
  # read: from that time, the stream gets the pieces that the process has,
  # and then each piece when it pulls. Before that read, this process keeps
  # the bytes, thus a stream process that stops takes none, and the next
  # reader gets them. See `Web.Internal.LazyStream`.
  defp reader_request(%{mode: :buffer} = body, :pull) do
    case LazyStream.__stream__(body.lazy) do
      pid when is_pid(pid) ->
        %{body | mode: :stream, stream: pid, reader_monitor: Process.monitor(pid)}
        |> reader_request(:pull)
        |> close_if_ended()

      # The stream process stopped after its pull: its read took the bytes,
      # and no process can read them. The time limit of a body that no
      # process reads stops this process. The stop comes between the pull and
      # this look: a test cannot make it at a known time.
      # coveralls-ignore-start
      nil ->
        body
        # coveralls-ignore-stop
    end
  end

  defp reader_request(%{mode: :stream, pieces: [_ | _]} = body, :pull), do: flush_pieces(body)
  defp reader_request(body, :pull), do: wait_piece(%{body | stream_wants?: true})

  # A reader that takes each piece in a message: see `push_body/1`. The
  # process monitors it as it monitors a stream process. The bytes that
  # the process has go in one message.
  defp reader_request(body, {:push, tag, pid}) do
    %{body | mode: :push, taker: {tag, pid}, reader_monitor: Process.monitor(pid)}
    |> push_pieces()
    |> push_end()
    |> wait_piece()
  end

  # The reader of `push_body/1` used the bytes: they leave the count of the
  # network, and the reader waits for the next piece.
  defp reader_request(body, {:credit, bytes}) do
    body.network.credit(bytes)
    wait_piece(body)
  end

  # The reader waits for the next piece of a body that did not end: the
  # network continues its work. See `Web.Dispatcher.HTTP.Exchange`.
  defp wait_piece(%{ended: nil} = body) do
    body.network.read()
    body
  end

  defp wait_piece(body), do: body

  defp other_message(body, {:DOWN, monitor, :process, _pid, _reason})
       when monitor == body.reader_monitor do
    stop_body(body)
  end

  defp other_message(body, _message), do: body

  # The owner stopped. A body that no process reads waits for the linger
  # time, then it stops. An owner that failed gives no linger time. A body
  # that a process reads continues for its reader, which can be a process
  # that is not the owner. The process monitors each reader: the stop of
  # the reader stops the body (see `other_message/2`).
  defp owner_down(%{mode: :buffer} = body, reason) when reason in [:normal, :noproc] do
    %{body | deadline: min(body.deadline, deadline(Web.Promise.default_linger()))}
  end

  defp owner_down(%{mode: :buffer} = body, _reason), do: stop_body(body)
  defp owner_down(body, _reason), do: body

  # The end of the body from the network: `{:ok, :done}`, or the error.
  defp end_body(body, ended) do
    body = %{body | ended: ended}

    case body.mode do
      :buffer -> body
      :take -> answer_take(body)
      :stream -> close_if_ended(body)
      :push -> push_end(body)
    end
  end

  # A read of all the bytes of a body that is larger than the limit of the
  # reader rejects: the reader makes the error. The connection closes, and the
  # decoder stops with this process: no memory stays.
  defp refuse_take(%{taker: {reply, pid}} = body) do
    send(pid, {reply, {:error, {:body_size, body.limit}}})
    stop_body(body)
  end

  defp answer_take(%{taker: {reply, pid}} = body) do
    result =
      case body.ended do
        {:ok, :done} -> {:ok, bytes(body)}
        {:error, error} -> {:error, error}
      end

    send(pid, {reply, result})
    :stop
  end

  # A new piece from the network. A read of all the bytes takes it at once.
  # A stream that wants a chunk gets it.
  defp take_piece(%{mode: :take} = body, piece) do
    body.network.credit(byte_size(piece))
    if body.size > body.limit, do: refuse_take(body), else: wait_piece(body)
  end

  defp take_piece(%{mode: :stream, stream_wants?: true} = body, _piece), do: flush_pieces(body)
  defp take_piece(%{mode: :push} = body, _piece), do: push_pieces(body)
  defp take_piece(body, _piece), do: body

  # The pieces go to the reader of `push_body/1` in one message. They stay
  # in the count of the network until the reader gives them back.
  defp push_pieces(%{pieces: []} = body), do: body

  defp push_pieces(%{taker: {tag, pid}} = body) do
    send(pid, {tag, {:data, bytes(body)}})
    %{body | pieces: [], size: 0}
  end

  defp push_end(%{ended: nil} = body), do: body

  defp push_end(%{taker: {tag, pid}} = body) do
    case body.ended do
      {:ok, :done} -> send(pid, {tag, :done})
      {:error, error} -> send(pid, {tag, {:error, error}})
    end

    :stop
  end

  # The pieces go to the stream, and leave the buffer of the process.
  defp flush_pieces(body) do
    for piece <- :lists.reverse(body.pieces) do
      ReadableStream.enqueue(body.stream, Web.Uint8Array.from(piece))
    end

    if body.size > 0, do: body.network.credit(body.size)
    %{body | pieces: [], size: 0, stream_wants?: false}
  end

  defp close_if_ended(%{ended: nil} = body), do: body

  defp close_if_ended(%{ended: {:ok, :done}} = body) do
    body = flush_pieces(body)
    LazyStream.__close__(body.stream)
    :stop
  end

  defp close_if_ended(%{ended: {:error, error}} = body) do
    ReadableStream.error(body.stream, error)
    :stop
  end

  # An abort errors the body: each read gets the reason of the signal. The
  # connection closes. A stream has the signal of the request: it gets the
  # abort itself.
  defp abort(%{mode: :stream} = body, _reason), do: stop_body(body)

  defp abort(body, reason) do
    body.network.close()

    case body.mode do
      :buffer -> hold(%{body | ended: {:error, reason}, pieces: [], size: 0})
      :take -> answer_take(%{body | ended: {:error, reason}})
      :push -> push_end(%{body | ended: {:error, reason}})
    end
  end

  # The body stops with no read: the time limit, the end of the owner, or a
  # stream that stopped. The connection closes, and a later read rejects.
  defp stop_body(body) do
    body.network.close()
    :stop
  end

  defp deadline(:infinity), do: :infinity
  defp deadline(ms), do: System.monotonic_time(:millisecond) + ms

  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  @doc """
  A network error in the body is a `TypeError`, as the Fetch Standard
  specifies.
  """
  @spec body_error(term()) :: Web.TypeError.t()
  def body_error(%ContentDecoder.Error{} = error) do
    %Web.TypeError{message: "The response body cannot be decoded.", cause: error}
  end

  def body_error(reason) do
    %Web.TypeError{message: "The response body is not complete.", cause: reason}
  end
end
