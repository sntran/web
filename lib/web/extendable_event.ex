defmodule Web.ExtendableEvent do
  @moduledoc """
  An event that work can extend, as `ExtendableEvent` of the Service Workers
  Standard.

  The callbacks `c:Web.fetch/2` and `c:Web.connect/2` of a handler get this
  event as their second argument. Give a promise to `wait_until/2`, as
  `event.waitUntil(promise)`: the work of the promise then continues after
  the response, or after the close of the socket, also when the client is
  gone. Cloudflare Workers has the same function in an argument of `fetch`
  and of `connect` (`ctx.waitUntil()`).

      defmodule MyApp do
        use Web

        @impl Web
        def fetch(request, event) do
          visit = Web.fetch("https://log.example/", method: "POST", body: Request.url(request))
          ExtendableEvent.wait_until(event, visit)
          Response.new("Hello")
        end
      end

  ## The fields

  The event has the fields of `Web.Event`, and the functions of `Web.Event`
  accept it. The type is `"fetch"` or `"connect"`. The other fields are the
  members of the `SocketInfo` of the connection, as `opened` of `Web.Socket`.
  A member that the library cannot get is `nil`:

    * `remote_address` - the address of the client, with its port;
    * `local_address` - the address of the server, with its port;
    * `alpn` - the protocol of the ALPN.

  The field `keeper` is private.

  ## The client

  The field `client_id` is the attribute `clientId` of a `FetchEvent` of the
  Standard. It tells who made the request of an event `fetch`:

    * the pid of the process that called `Web.fetch/2`, for the handler of the
      setting `:service_worker`: see "The service worker" in `Web.fetch/2`. A
      `Task`, a promise, a stream, or a timer does the work of a different
      process: the client is that process, which started the work;
    * `nil` for a request from outside, which has no client on the node. The
      Standard has the empty string, which is false in JavaScript, as `nil` is
      here.

  ## The lifetime of the work

  A promise stops when its owner stops (see "Lifetime" in `Web.Promise`),
  and the owner of the promises of a handler is the process of the request,
  or of the connection. That process stops after the response, or after the
  close of the socket. Thus a promise that no process waits for, and that
  `wait_until/2` did not get, stops at that time.

  For `c:Web.fetch/2`, the process stays until each of these is complete:

    * the code of the handler, the promise that it gives, and its response
      with the body. After the client went away, the process also waits for
      that promise, as for the promise of `respondWith()` in the Standard;
    * the listeners of the abort of `request.signal`;
    * each promise of `wait_until/2`. A rejection is also an end.

  For `c:Web.connect/2`, the process stays until the socket is closed, and
  each promise of `wait_until/2` settled. The promise that the callback gives
  does not keep the process after the close of the socket: give it to
  `wait_until/2` also, when its work must continue.

  The event is active until that time, and the code of these can call
  `wait_until/2`. After that time, the event is not active, and
  `wait_until/2` raises an `InvalidStateError`. The callback `cancel` of the
  stream body of a response is not in the list: when the client goes away,
  it can run after that time. Call `wait_until/2` in the code of the
  handler, or in a listener of the abort.

  The response does not wait for the promises: the server can take the next
  request of the connection. The close of a socket also does not wait for
  them. When the client goes away, `request.signal` aborts. Thus work that
  must continue must not use that signal.

  The library has no time limit for the work. Use
  `Web.AbortSignal.timeout/1` to stop a `fetch` that takes too long. The
  stop of the listener of `c:Web.connect/2` stops the work of its
  connections. The stop of the application or of the VM does not wait for the
  work.

  A rejection of a promise of `wait_until/2` does not change the response.
  When no code handled the rejection, it has its report at the end of the
  event: see "A rejection that no code handled" in `Web.Promise`.

  ## Examples

  An event of `new/2` is not an event of the library, thus `wait_until/2`
  raises an `InvalidStateError` for it:

      iex> event = Web.ExtendableEvent.new("fetch")
      iex> {event.type, event.is_trusted, event.remote_address}
      {"fetch", false, nil}
  """

  alias Web.DOMException

  @derive {Inspect, except: [:keeper]}
  defstruct type: nil,
            remote_address: nil,
            local_address: nil,
            alpn: nil,
            client_id: nil,
            target: nil,
            current_target: nil,
            bubbles: false,
            cancelable: false,
            composed: false,
            is_trusted: false,
            time_stamp: 0.0,
            flags: nil,
            keeper: nil

  @typedoc """
  An event that work can extend. The fields are the fields of `Web.Event`, the
  members of the `SocketInfo`, and `client_id`: see "The client". The field
  `keeper` is private.
  """
  @type t :: %__MODULE__{
          type: String.t(),
          remote_address: String.t() | nil,
          local_address: String.t() | nil,
          alpn: String.t() | nil,
          client_id: pid() | nil,
          target: term(),
          current_target: term(),
          bubbles: boolean(),
          cancelable: boolean(),
          composed: boolean(),
          is_trusted: boolean(),
          time_stamp: float(),
          flags: :atomics.atomics_ref() | nil,
          keeper: {pid(), reference()} | nil
        }

  @doc """
  Makes an event, as the constructor `new ExtendableEvent(type,
  eventInitDict)`. The options are the options of `Web.Event.new/2`.

  The lifetime of the event cannot extend: `wait_until/2` raises an
  `InvalidStateError`, as for each event that is not trusted.
  """
  @spec new(String.t() | atom(), keyword()) :: t()
  def new(type, opts \\ []) do
    event = Web.Event.new(type, opts)

    %__MODULE__{
      type: event.type,
      bubbles: event.bubbles,
      cancelable: event.cancelable,
      composed: event.composed,
      time_stamp: event.time_stamp,
      flags: event.flags
    }
  end

  @doc """
  Keeps the process of the handler until the promise settles, as
  `event.waitUntil(promise)`: the steps "add lifetime promise to event".

  A value that is not a promise is a promise that is fulfilled with it, as
  Web IDL specifies: the event does not wait for it. Each process can call
  this function. It returns at once.

  Raises `Web.DOMException` with the name `InvalidStateError` when the event
  is not active, or is not an event of the library. See "The lifetime of the
  work".
  """
  @spec wait_until(t(), Web.Promise.t() | term()) :: :ok
  def wait_until(%__MODULE__{} = event, promise) do
    if event.is_trusted and add(event.keeper, Web.Promise.resolve(promise)) do
      :ok
    else
      raise DOMException,
        name: "InvalidStateError",
        message: "The event is not active: it cannot wait for a promise."
    end
  end

  @doc false
  # An event of the library: `isTrusted` is true. `info` has the members of
  # the `SocketInfo`. The keeper has the lifetime promises: a process, and
  # the reference of its messages. It gets `{tag, :add, reply, promise}`,
  # and answers `{reply, active?}`. See `Web.Internal.Lifetime`.
  @spec __create__(String.t(), map(), {pid(), reference()}) :: t()
  def __create__(type, info, keeper),
    do: struct!(%{new(type) | is_trusted: true, keeper: keeper}, info)

  # TRUE when the keeper has the promise. The keeper runs no code of the
  # user, thus the answer comes at once. A keeper that stopped has no event
  # that is active.
  defp add(nil, _promise), do: false

  defp add({pid, tag}, promise) do
    reply = Process.monitor(pid, alias: :reply_demonitor)
    send(pid, {tag, :add, reply, promise})

    receive do
      {^reply, active?} -> active?
      {:DOWN, ^reply, :process, _pid, _reason} -> false
    end
  end
end
