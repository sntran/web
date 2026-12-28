defmodule Web.EventTarget do
  @moduledoc """
  An object that gets events, as `EventTarget` of the DOM Standard.

  `new/0` makes an event target, as `new EventTarget()`. A
  `Web.AbortSignal`, a `Web.MessagePort`, a `Web.BroadcastChannel`, a
  `Web.EventSource`, a `Web.WebSocket`, and `%Web.Performance{}` are event
  targets too. The functions of this module accept each of them.

      iex> target = Web.EventTarget.new()
      iex> me = self()
      iex> target = Web.EventTarget.add_event_listener(target, "ping", fn event -> send(me, event.type) end)
      iex> {^target, true} = Web.EventTarget.dispatch_event(target, Web.Event.new("ping"))
      iex> receive do: (type -> type)
      "ping"

  ## The dispatch

  `dispatch_event/2` runs the listeners in the calling process, one after
  the other, before it returns, as the DOM Standard specifies. A listener
  can add and remove listeners, and dispatch other events. The result is
  `false` when a listener called `Web.Event.prevent_default/1`.

  The listener steps are those of the DOM Standard for each target:

    * the listeners with the option `:capture` run first, then the others,
      each group in the sequence of the adds;
    * a listener that a different listener removed, or whose signal
      aborted, does not run;
    * a listener with the option `:once` is removed before it runs;
    * `Web.Event.prevent_default/1` in a listener with the option
      `:passive` has no effect;
    * a listener that comes during a dispatch runs in the next dispatch.

  A message port, a broadcast channel, an event source, and a WebSocket
  fire their events, such as `message`, in a process of their own.

  ## The lifetime

  A listener of a target of `new/0` or of a signal belongs to each process
  that added it. A process that adds a listener with the same type,
  callback, and capture does not add it again, but the listener then also
  belongs to that process. A listener goes away when each process that it
  belongs to stopped.

  A target of `new/0` is a small process. It stops when the process that made it
  stopped and it has no listener, after the linger time
  (`config :web, linger: ms`).

  A listener of a message port or of a broadcast channel stays until a
  process removes it, or until the port or the channel closes.

  The option `:signal` adds an abort algorithm to the signal. The
  algorithm belongs to the target, and stays only while the listener is
  on the target: each remove of the listener removes it from the signal,
  also the remove of a listener with the option `:once` when it runs, and
  the remove when each process that the listener belongs to stopped. The
  stop of the target also removes it. Thus a signal that lives for a long
  time keeps nothing for the listeners that went away. The abort of the signal
  removes the listener while it is on the target, also when the process
  that added it stopped and a different process keeps the listener.

  The target reads the signal when it adds the listener, with no message
  to the signal, and adds no listener of a signal that aborted. Thus the
  abort removes the listener also when the signal aborts while a process
  adds the listener, and that process stops before the add is complete.
  The target cannot read a signal on a different node with no message:
  the process that adds the listener reads such a signal after the add,
  and removes the listener when the signal aborted. When that process
  stops in the add, the listener of such a signal can stay after the
  abort.

  ## The modules of the event targets

  The interfaces `AbortSignal`, `MessagePort`, `BroadcastChannel`,
  `EventSource`, and `WebSocket` inherit from `EventTarget`. Their modules
  have the behaviour of this module: the functions `add_event_listener/4`,
  `remove_event_listener/4`, and `dispatch_event/2`, with the target as the
  first argument. The functions of `Web.Performance` have no target: they are
  for the `Performance` object of the process.

      iex> controller = Web.AbortController.new()
      iex> me = self()
      iex> signal = Web.AbortSignal.add_event_listener(controller.signal, "abort", fn -> send(me, :stopped) end)
      iex> signal == controller.signal
      true
      iex> Web.AbortController.abort(controller)
      iex> receive do: (message -> message)
      :stopped

  ## The callback

  A callback is a function with one argument, the event, or with no
  argument, as a JavaScript function that ignores its arguments. The
  library has no object with a method `handleEvent`.
  """

  alias Web.Internal.EventTarget.Dispatch
  alias Web.Internal.EventTarget.Store

  defstruct [:pid]

  @typedoc "An event target of `new/0`. The field `pid` is private."
  @type t :: %__MODULE__{pid: pid()}

  @typedoc "An event: see `Web.Event`."
  @type event :: Web.Event.event()

  @typedoc "A listener: a function with the event as its argument, or with no argument."
  @type callback :: (event() -> any()) | (-> any())

  @typedoc """
  The options of a listener: `:capture`, `:passive`, `:once`, and `:signal`. A
  boolean is the option `:capture`.
  """
  @type options :: keyword() | map() | boolean()

  @doc "Adds a listener to a target of the module: see `add_event_listener/4`."
  @callback add_event_listener(
              target :: struct(),
              type :: String.t() | atom(),
              callback() | nil,
              options()
            ) :: struct()

  @doc "Removes a listener from a target of the module: see `remove_event_listener/4`."
  @callback remove_event_listener(
              target :: struct(),
              type :: String.t() | atom(),
              callback() | nil,
              options()
            ) :: struct()

  @doc "Dispatches an event to a target of the module: see `dispatch_event/2`."
  @callback dispatch_event(target :: struct(), event()) :: {struct(), boolean()}

  @doc false
  # `use Web.EventTarget` puts the operations of the interface `EventTarget`
  # in the module of an interface that inherits from it, for example
  # `Web.AbortSignal`. The protocol `Web.EventTarget.Protocol` has the steps
  # of each kind of target: only the library implements it.
  defmacro __using__(_options) do
    quote do
      @behaviour Web.EventTarget

      @doc """
      Adds a listener for the events of a type to the target, as
      `addEventListener(type, callback, options)`. Returns the target.

      The options are those of `Web.EventTarget.add_event_listener/4`:
      `:capture`, `:passive`, `:once`, and `:signal`. A callback that is `nil`
      adds no listener.
      """
      @impl Web.EventTarget
      @spec add_event_listener(
              t(),
              String.t() | atom(),
              Web.EventTarget.callback() | nil,
              Web.EventTarget.options()
            ) :: t()
      def add_event_listener(target, type, callback, options \\ %{})
          when is_struct(target, __MODULE__),
          do: Web.EventTarget.add_event_listener(target, type, callback, options)

      @doc """
      Removes the listener with the type, the callback, and the capture of the
      options, as `removeEventListener(type, callback, options)`. Returns the
      target.
      """
      @impl Web.EventTarget
      @spec remove_event_listener(
              t(),
              String.t() | atom(),
              Web.EventTarget.callback() | nil,
              Web.EventTarget.options()
            ) :: t()
      def remove_event_listener(target, type, callback, options \\ %{})
          when is_struct(target, __MODULE__),
          do: Web.EventTarget.remove_event_listener(target, type, callback, options)

      @doc """
      Dispatches an event to the target, as `dispatchEvent(event)`. Returns
      `{target, result}`: the result is `false` when a listener canceled the
      event, and `true` in each other case.

      The listeners run in the calling process, before the function returns.
      See `Web.EventTarget.dispatch_event/2`.
      """
      @impl Web.EventTarget
      @spec dispatch_event(t(), Web.Event.event()) :: {t(), boolean()}
      def dispatch_event(target, event) when is_struct(target, __MODULE__),
        do: Web.EventTarget.dispatch_event(target, event)
    end
  end

  @doc """
  Makes an event target with no listener, as `new EventTarget()`. The
  target is a process that belongs to the calling process: see "The
  lifetime".
  """
  @spec new() :: t()
  def new, do: %__MODULE__{pid: Store.start(Web.Promise.owner())}

  @doc """
  Adds a listener for the events of a type, as
  `addEventListener(type, callback, options)`.

  The options are `:capture`, `:passive`, `:once`, and `:signal`, as the
  members of `AddEventListenerOptions`. The default of each one is `false`,
  and of `:signal` it is `nil`. A boolean in place of the options is the
  option `:capture`. A listener with the same type, callback, and capture
  is not added again. A callback that is `nil` adds no listener. Returns
  the target.

  Raises a `Web.TypeError` when `:signal` is not a `Web.AbortSignal`. A
  listener with a signal that aborted is not added, and the abort of the
  signal removes the listener.
  """
  @spec add_event_listener(
          target,
          String.t() | atom(),
          callback() | nil,
          options()
        ) :: target
        when target: var
  def add_event_listener(target, type, callback, options \\ %{})

  def add_event_listener(target, _type, nil, options) do
    _options = flatten_more(options)
    target
  end

  def add_event_listener(target, type, callback, options)
      when is_function(callback, 0) or is_function(callback, 1) do
    Web.EventTarget.Protocol.add_event_listener(target, type, callback, flatten_more(options))
  end

  @doc """
  Removes the listener with the type, the callback, and the capture of the
  options, as `removeEventListener(type, callback, options)`. Returns the
  target.
  """
  @spec remove_event_listener(
          target,
          String.t() | atom(),
          callback() | nil,
          options()
        ) :: target
        when target: var
  def remove_event_listener(target, type, callback, options \\ %{})

  def remove_event_listener(target, _type, nil, _options), do: target

  def remove_event_listener(target, type, callback, options)
      when is_function(callback, 0) or is_function(callback, 1) do
    Web.EventTarget.Protocol.remove_event_listener(target, type, callback, flatten(options))
  end

  @doc """
  Dispatches an event to the target, as `dispatchEvent(event)`. Returns
  `{target, result}`: the result is `false` when a listener canceled the
  event, and `true` in each other case.

  The event is a `Web.Event`, or an event of a module with its fields, such
  as `Web.CustomEvent`. Raises a `Web.DOMException` with the name
  `InvalidStateError` for an event that is in a dispatch now, or that is
  not initialized: see `Web.Event`.
  """
  @spec dispatch_event(target, event()) :: {target, boolean()} when target: var
  def dispatch_event(target, %{type: type} = event) when is_binary(type) or is_atom(type) do
    Web.EventTarget.Protocol.dispatch_event(target, event)
  end

  # The steps "flatten": a boolean is the option `capture`.
  defp flatten(capture) when is_boolean(capture), do: capture
  defp flatten(options), do: options |> Map.new() |> Map.get(:capture, false) == true

  # The steps "flatten more", and the conversion of the dictionary
  # `AddEventListenerOptions` of Web IDL: the member `signal` is a signal.
  defp flatten_more(capture) when is_boolean(capture), do: %{capture: capture}

  defp flatten_more(options) when is_list(options) or is_map(options) do
    options = Map.new(options)
    signal = Map.get(options, :signal)

    unless is_nil(signal) or is_struct(signal, Web.AbortSignal) do
      raise Web.TypeError, "The option signal is not a Web.AbortSignal: #{inspect(signal)}"
    end

    options
  end

  @doc false
  # The steps "add an event listener" for a target whose process keeps the
  # listeners, with the options of "flatten more". `nil` is a target with
  # no process: a port or a channel that is closed. A listener with a
  # signal that aborted is not added.
  #
  # Step 6, the abort steps of a listener with a signal. The caller adds the
  # abort algorithm first, with the process of the target as its owner, and
  # gives the handle of the algorithm to the target with the add. Thus the
  # target has the handle of each listener with a signal, and each remove of
  # the listener removes the algorithm from the signal. The process of the
  # target never waits for the process of the signal. A listener that the
  # list has already keeps its own algorithm: the caller removes the new
  # one. A signal that aborted after the add of the algorithm can run the
  # algorithm before the add of the listener. The target reads the signal
  # at the add, with no message, and adds no listener for a signal that
  # aborted: the caller then removes the new algorithm. The target cannot
  # read a signal on a different node with no call: thus the caller also
  # reads the signal after the add, and removes the listener of a signal
  # that aborted. See "The read of the signal at the add" in
  # `Web.Internal.EventTarget.Listeners`. The specification is
  # `tla/ListenerSignal.tla`.
  @spec __add__(pid() | nil, String.t() | atom(), callback(), map()) :: :ok
  def __add__(nil, _type, _callback, _options), do: :ok

  def __add__(pid, type, callback, %{} = options) do
    case Map.get(options, :signal) do
      nil ->
        _reply = Store.request(pid, {:add, to_string(type), callback, options}, :exists)
        :ok

      signal ->
        add_with_signal(pid, to_string(type), callback, options, signal)
    end
  end

  defp add_with_signal(pid, type, callback, options, signal) do
    token = make_ref()
    algorithm = {Store, :remove_listener, [pid, token]}

    with false <- Web.AbortSignal.aborted?(signal),
         {:ok, handle} <- Web.AbortSignal.__add_algorithm__(signal, algorithm, pid, token) do
      pid
      |> Store.request({:add, type, callback, options, handle}, :exists)
      |> added(pid, signal, handle)
    end

    :ok
  end

  # The signal aborted after the read of the target, or the target could
  # not read it (a signal on a different node): the listener goes.
  defp added({:added, _id}, pid, signal, {_signal_pid, token}) do
    if Web.AbortSignal.aborted?(signal), do: Store.remove_listener(pid, token), else: :ok
  end

  # A signal that aborted, a listener that the list has already, or a
  # target that stopped: the new algorithm goes.
  defp added(_exists, _pid, _signal, handle), do: Web.AbortSignal.__remove_algorithm__(handle)

  @doc false
  # The steps "remove an event listener", for a target whose process keeps
  # the listeners.
  @spec __remove__(pid() | nil, String.t() | atom(), callback(), boolean()) :: :ok
  def __remove__(nil, _type, _callback, _capture), do: :ok

  def __remove__(pid, type, callback, capture) do
    _ok = Store.request(pid, {:remove, to_string(type), callback, capture}, :ok)
    :ok
  end

  @doc false
  @spec __dispatch__(term(), pid() | nil, event()) :: boolean()
  def __dispatch__(target, pid, event), do: Dispatch.dispatch(target, event, pid)
end

defprotocol Web.EventTarget.Protocol do
  @moduledoc false

  # The functions of `Web.EventTarget` for each kind of event target of the
  # library. Only the library implements this protocol. The options of an
  # add are a map of "flatten more", and the capture of a remove is a
  # boolean.

  @spec add_event_listener(term(), String.t() | atom(), Web.EventTarget.callback(), map()) ::
          term()
  def add_event_listener(target, type, callback, options)

  @spec remove_event_listener(term(), String.t() | atom(), Web.EventTarget.callback(), boolean()) ::
          term()
  def remove_event_listener(target, type, callback, capture)

  @spec dispatch_event(term(), Web.EventTarget.event()) :: {term(), boolean()}
  def dispatch_event(target, event)
end

defimpl Web.EventTarget.Protocol, for: Web.EventTarget do
  def add_event_listener(target, type, callback, options) do
    :ok = Web.EventTarget.__add__(target.pid, type, callback, options)
    target
  end

  def remove_event_listener(target, type, callback, capture) do
    :ok = Web.EventTarget.__remove__(target.pid, type, callback, capture)
    target
  end

  def dispatch_event(target, event) do
    {target, Web.EventTarget.__dispatch__(target, target.pid, event)}
  end
end
