defmodule Web.PromiseRejectionEvent do
  @moduledoc """
  The event of a rejected promise that no code handled, as
  `PromiseRejectionEvent` of the HTML Standard.

  The event has the fields of `Web.Event`, and the functions of
  `Web.Event` accept it. The other fields are the attributes of
  `PromiseRejectionEvent`:

    * `promise` - the promise that rejected;
    * `reason` - the reason of the rejection.

  ## When the library reports a rejection

  A `Web.Promise` keeps its outcome until a process awaits it, or until
  its owner stops: see "Lifetime" in `Web.Promise`. Thus a rejection that
  no process handled yet can still get a handler, and the library cannot
  report it while the promise keeps its outcome. The library reports the
  rejection when the promise stops: its owner stopped, and no process
  awaited the promise or chained a callback to it. Thus the report comes
  later than in a browser, but it is never a false report. After the
  report, no process can await the promise: the event `rejectionhandled`
  does not occur.

  A promise of `Web.Promise.reject/1` is data, not a process: it has no
  end, thus the library does not report it. A rejection that comes after
  the stop of the owner has no report: see "A rejection that no code
  handled" in `Web.Promise`.

  The library writes the report to `Logger`, as for `Web.ErrorEvent`: the
  level is `:error`, and the metadata `event` is the event with the type
  `"unhandledrejection"`. A process is a global object, but not an
  `EventTarget`: the library has no `onunhandledrejection` property. A host
  that runs a script language on the library can give its global object
  the event: the event then goes to the host, in a task, and not to
  `Logger`.

  ## Examples

      iex> promise = Web.Promise.reject(:boom)
      iex> event = Web.PromiseRejectionEvent.new("unhandledrejection", promise: promise, reason: :boom)
      iex> {event.type, event.promise == promise, event.reason}
      {"unhandledrejection", true, :boom}
  """

  defstruct type: "unhandledrejection",
            promise: nil,
            reason: nil,
            target: nil,
            current_target: nil,
            bubbles: false,
            cancelable: false,
            composed: false,
            is_trusted: false,
            time_stamp: 0.0,
            flags: nil

  @typedoc """
  An event. The fields are the fields of `Web.Event`, and `promise` and
  `reason`.
  """
  @type t :: %__MODULE__{
          type: String.t(),
          promise: term(),
          reason: term(),
          target: term(),
          current_target: term(),
          bubbles: boolean(),
          cancelable: boolean(),
          composed: boolean(),
          is_trusted: boolean(),
          time_stamp: float(),
          flags: :atomics.atomics_ref() | nil
        }

  @doc """
  Makes an event, as the constructor `new PromiseRejectionEvent(type,
  eventInitDict)`.

  ## Options

  The members of `PromiseRejectionEventInit`:

    * `:bubbles`, `:cancelable`, and `:composed` - the members of
      `EventInit`. The default is `false`;
    * `:promise` - the promise. The member is required;
    * `:reason` - each value. The default is `nil`.

  Raises `Web.TypeError` when the options have no `:promise`.

  ## Examples

      iex> Web.PromiseRejectionEvent.new("unhandledrejection", reason: :boom)
      ** (Web.TypeError) The member promise of PromiseRejectionEventInit is required.
  """
  @spec new(String.t() | atom(), keyword()) :: t()
  def new(type, opts) do
    if not Keyword.has_key?(opts, :promise) do
      raise Web.TypeError, "The member promise of PromiseRejectionEventInit is required."
    end

    __new__(type, Keyword.take(opts, [:bubbles, :cancelable, :composed, :promise, :reason]))
  end

  @doc false
  # An event with the fields of a dispatch: the options of `new/2`, and
  # `:target` and `:current_target` (the default is the target).
  @spec __new__(String.t() | atom(), keyword()) :: t()
  def __new__(type, opts) do
    event = Web.Event.__new__(type, opts)

    %__MODULE__{
      type: event.type,
      promise: Keyword.get(opts, :promise),
      reason: Keyword.get(opts, :reason),
      target: event.target,
      current_target: event.current_target,
      bubbles: event.bubbles,
      cancelable: event.cancelable,
      composed: event.composed,
      time_stamp: event.time_stamp,
      flags: event.flags
    }
  end

  @doc false
  # An event of the steps "notify about rejected promises", as "fire an
  # event" of the DOM Standard: `isTrusted` is true.
  @spec __create__(String.t() | atom(), keyword()) :: t()
  def __create__(type, opts), do: %{__new__(type, opts) | is_trusted: true}
end
