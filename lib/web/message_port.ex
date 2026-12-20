defmodule Web.MessagePort do
  @moduledoc """
  One of the two ports of a `Web.MessageChannel`, as `MessagePort` of the
  HTML Standard.

  A message that one port sends arrives at the other port as an event
  `message`. The message is a structured clone: see
  `Web.structured_clone/2`.

      %{port1: port1, port2: port2} = Web.MessageChannel.new()

      Web.MessagePort.onmessage(port2, fn event ->
        # Answer on the port that got the message.
        Web.MessagePort.post_message(event.target, String.upcase(event.data))
      end)

      Web.MessagePort.onmessage(port1, fn event -> IO.puts(event.data) end)
      Web.MessagePort.post_message(port1, "hello")
      # Prints "HELLO".

  ## The port message queue

  A port keeps the messages that it gets until it starts. A port starts
  when `start/1` is called, or when `onmessage/2` sets a callback. Thus no
  message is lost before a listener is there.

  As in a browser, `add_event_listener/4` does not start the port. Call
  `start/1` after it.

  The queue has no limit, and `post_message/3` does not wait for the
  listeners, as in the HTML Standard. Thus a sender that is faster than
  the listeners, or a port that does not start, keeps each message in the
  memory of the process of the port. The library has no setting for a
  limit: a limit that drops or refuses a message is not in the Standard,
  and a sender that waits for the other port can wait with no end, for
  example when the two listeners send to each other, or when the other
  port does not start. For a flow with backpressure, transfer a
  `Web.ReadableStream` in a message: the receiver reads each chunk when it
  needs it. Or let the receiver send an answer for each message, and send
  the next message after the answer.

  ## Events

    * `message` - a `Web.MessageEvent` with the message in `data` and the
      transferred ports in `ports`;
    * `messageerror` - a `Web.MessageEvent`, when the message cannot be made
      in this process.

  A port gets no event when the other port closes: the HTML Standard has no
  such event.

  ## Listeners

  The port fires its events in one process of that port, one event at a
  time. A listener can call each function of this module, also on its port.
  A value that a listener throws goes to the log, and the port continues.

  The listener steps are those of the DOM Standard: see
  `Web.EventTarget`. `dispatch_event/2` runs the listeners in the calling
  process, before it returns.

  ## Context

  The port runs its listeners in the empty `Web.AsyncContext`, as the
  section "Web integration" of the AsyncContext proposal specifies for the
  events of a port: the values of the variables of the sender, and the
  abort signal of its request, do not go with a message. The metadata of
  `Logger` in a listener is the metadata of the process that made the
  channel, at the time that it made it. After a transfer, it is the
  metadata of the port that got the message, or of the process that
  called `Web.structured_clone/2`. Put in the message the values that the
  receiver needs.

  ## A handle

  The struct is a handle to the port. A process can send the handle to a
  different process in a usual message: the two processes then use the same
  port. A transfer is different: `post_message/3` with the port in the
  transfer list moves the port to the process that gets the message. The
  handle of the sender is then detached, and the port has no listeners
  until the new holder adds them.

  ## Lifetime

  The VM cannot tell when a port has no more references. A port stays until
  one of these occurs:

    * a process calls `close/1`;
    * its holder stops. The holder is the process that made the channel.
      After a transfer, it is the holder of the port that got the message.

  Close a port when the work is complete, or use `Web.using/2`. A function
  on a port that is closed or detached has no effect and gives no error, as
  in a browser. Only a transfer of such a port raises `DataCloneError`.

  The close of a port does not close the other port. The other port
  delivers each message that the closed port sent before its close. A
  message that the other port sends after the close is lost.
  """

  alias Web.EventTarget
  alias Web.Internal.MessagePort, as: Engine
  alias Web.Internal.MessageTarget

  @enforce_keys [:address, :token]
  defstruct [:address, :token]

  @typedoc "A callback for an event of the port."
  @type callback :: (Web.MessageEvent.t() | Web.Event.t() -> any()) | (-> any())

  @typedoc "A handle to one port. The fields are private."
  @type t :: %__MODULE__{address: pid(), token: reference()}

  @doc """
  Starts the delivery of the messages in the port message queue, as
  `start()`. Returns `:ok`.

  A second call has no effect.
  """
  @spec start(t()) :: :ok
  def start(%__MODULE__{} = port), do: Engine.start(port)

  @doc """
  Returns the callback of the event `message`, as the attribute
  `onmessage`, or `nil`.
  """
  @spec onmessage(t()) :: callback() | nil
  def onmessage(%__MODULE__{} = port), do: MessageTarget.get_handler(port, "message")

  @doc """
  Sets the callback of the event `message`, as the setter of the attribute
  `onmessage`, and starts the port. `nil` removes the callback. Returns
  the port.

  Raises `Web.TypeError` for a value that is not `nil` or a function with
  0 or 1 arguments.
  """
  @spec onmessage(t(), callback() | nil) :: t()
  def onmessage(%__MODULE__{} = port, callback), do: set_handler(port, "message", callback)

  @doc """
  Returns the callback of the event `messageerror`, as the attribute
  `onmessageerror`, or `nil`.
  """
  @spec onmessageerror(t()) :: callback() | nil
  def onmessageerror(%__MODULE__{} = port), do: MessageTarget.get_handler(port, "messageerror")

  @doc """
  Sets the callback of the event `messageerror`, as the setter of the
  attribute `onmessageerror`. `nil` removes the callback. Returns the port.

  Raises `Web.TypeError` for a value that is not `nil` or a function with
  0 or 1 arguments.
  """
  @spec onmessageerror(t(), callback() | nil) :: t()
  def onmessageerror(%__MODULE__{} = port, callback) do
    set_handler(port, "messageerror", callback)
  end

  # The first callback of `onmessage` starts the port, as the HTML Standard
  # specifies. The callback is in its place before the first message.
  defp set_handler(port, type, callback)
       when is_nil(callback) or is_function(callback, 0) or is_function(callback, 1) do
    :ok = MessageTarget.set_handler(port, type, callback)
    if type == "message" and callback != nil, do: Engine.start(port)
    port
  end

  defp set_handler(_port, _type, callback) do
    raise Web.TypeError,
          "The callback must be a function with 0 or 1 arguments, or nil, got: " <>
            inspect(callback)
  end

  @doc """
  Adds a listener for an event of the port, as `addEventListener()`.
  Returns the port.

  The options are those of `Web.EventTarget.add_event_listener/4`:
  `:capture`, `:passive`, `:once`, and `:signal`. This function does not
  start the port: see `start/1`.
  """
  @spec add_event_listener(t(), String.t() | atom(), callback(), keyword() | map() | boolean()) ::
          t()
  def add_event_listener(%__MODULE__{} = port, type, callback, options \\ %{})
      when is_function(callback, 0) or is_function(callback, 1) do
    EventTarget.add_event_listener(port, type, callback, options)
  end

  @doc """
  Removes the listener with the type, the callback, and the capture of the
  options, as `removeEventListener()`. Returns the port.
  """
  @spec remove_event_listener(
          t(),
          String.t() | atom(),
          callback(),
          keyword() | map() | boolean()
        ) :: t()
  def remove_event_listener(%__MODULE__{} = port, type, callback, options \\ %{})
      when is_function(callback, 0) or is_function(callback, 1) do
    EventTarget.remove_event_listener(port, type, callback, options)
  end

  @doc """
  Dispatches an event to the port, as `dispatchEvent()`. Returns
  `{port, result}`: the result is `false` when a listener canceled the
  event, and `true` in each other case.

  The listeners run in the calling process, before the function returns.
  See `Web.EventTarget.dispatch_event/2`.
  """
  @spec dispatch_event(t(), Web.Event.event()) :: {t(), boolean()}
  def dispatch_event(%__MODULE__{} = port, event) when is_map(event) do
    EventTarget.dispatch_event(port, event)
  end

  @doc """
  Sends a structured clone of `message` to the other port, as
  `postMessage(message, transfer)` and `postMessage(message, options)`.
  Returns `:ok`.

  `transfer` is a list of `Web.ArrayBuffer`, `Web.MessagePort`,
  `Web.ReadableStream`, `Web.WritableStream`, and `Web.TransformStream`
  values that move to the process that gets the message. It can also be the
  keyword list `[transfer: list]`. The sender cannot use a transferred
  value after the call: a transferred stream is locked, and the new stream
  belongs to the process that holds the other port (see "Transfer" in
  `Web.ReadableStream`).

  The function does not wait for the delivery. A message to a port that is
  closed is dropped.

  Raises `Web.DOMException` with the name `DataCloneError` when the message
  cannot be cloned, or when `transfer` has this port. The function then
  sends nothing and moves nothing.

  ## Examples

      iex> %{port1: port1, port2: port2} = Web.MessageChannel.new()
      iex> test = self()
      iex> Web.MessagePort.onmessage(port2, fn event -> send(test, event.data) end)
      iex> Web.MessagePort.post_message(port1, %{status: "ready"})
      :ok
      iex> receive do
      ...>   message -> message
      ...> end
      %{status: "ready"}
      iex> Web.MessagePort.close(port1)
      :ok
  """
  @spec post_message(t(), term(), list()) :: :ok
  def post_message(%__MODULE__{} = port, message, transfer \\ []) when is_list(transfer) do
    Engine.post_message(port, message, transfer_list(transfer))
  end

  defp transfer_list([{:transfer, transfer}]) when is_list(transfer), do: transfer
  defp transfer_list(transfer), do: transfer

  @doc """
  Closes the port, as `close()` of the HTML Standard. Returns `:ok`.

  The port delivers no event after this function returns. The other port
  gets no event, and it delivers the messages that this port sent before
  the close. A second call has no effect.
  """
  @spec close(t()) :: :ok
  def close(%__MODULE__{} = port), do: Engine.close(port)
end

defmodule Web.MessageChannel do
  @moduledoc """
  A channel with two connected ports, as `MessageChannel` of the HTML
  Standard.

  The fields `port1` and `port2` are the attributes of the Standard. See
  `Web.MessagePort`.
  """

  alias Web.Internal.MessagePort, as: Engine
  alias Web.MessagePort

  @enforce_keys [:port1, :port2]
  defstruct [:port1, :port2]

  @typedoc "A channel: the two ports."
  @type t :: %__MODULE__{port1: MessagePort.t(), port2: MessagePort.t()}

  @doc """
  Makes a channel with two connected ports, as the constructor
  `new MessageChannel()`.

  The process that calls this function is the holder of the two ports: the
  ports close when it stops.

  ## Examples

      iex> %Web.MessageChannel{port1: port1, port2: port2} = Web.MessageChannel.new()
      iex> is_struct(port1, Web.MessagePort) and is_struct(port2, Web.MessagePort)
      true
      iex> Web.MessagePort.close(port1)
      :ok
  """
  @spec new() :: t()
  def new do
    {port1, port2} = Engine.start_pair(self())
    %__MODULE__{port1: port1, port2: port2}
  end
end

defimpl Web.EventTarget.Protocol, for: Web.MessagePort do
  alias Web.Internal.MessageTarget

  def add_event_listener(target, type, callback, options) do
    :ok = MessageTarget.add_event_listener(target, type, callback, options)
    target
  end

  def remove_event_listener(target, type, callback, capture) do
    :ok = MessageTarget.remove_event_listener(target, type, callback, capture)
    target
  end

  def dispatch_event(target, event) do
    {target, MessageTarget.dispatch_event(target, event)}
  end
end
