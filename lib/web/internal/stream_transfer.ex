defmodule Web.Internal.StreamTransfer do
  @moduledoc false

  # The transfer of a stream: the transfer steps of `ReadableStream`,
  # `WritableStream`, and `TransformStream` in the Streams Standard. A
  # stream in the transfer list of `Web.structured_clone/2` or of
  # `Web.MessagePort.post_message/3` transfers with these functions.
  #
  # The Standard makes a message port and a pipe for each stream. Here the
  # transfer makes one new stream process. It takes the lock of the
  # original stream, thus the original stream is locked after the transfer.
  # The new stream sends its requests to the original stream directly: see
  # "Transferred streams" in `Web.Stream`, and `tla/StreamTransfer.tla`.
  #
  # ## The holder
  #
  # The new stream belongs to the holder: the process that keeps a
  # transferred message port alive (`StructuredData`, the option
  # `:port_holder`). For `Web.structured_clone/2`, it is the process that
  # calls it. A message port gives each new stream of a message to the
  # holder of the port that gets the message, as it gives the ports of the
  # message. Thus the process that gets the stream can use it after the
  # process that sent it stopped. The lifetime rules of a stream apply to
  # the new stream with that owner. The new stream holds the lock of the
  # original stream: that lock keeps the original stream.
  #
  # This module is also the module of the new stream process. Its only
  # callback is `terminate/2`: the cancel of a new readable stream, and the
  # abort of a new writable stream. The engine gives it no other event.

  @behaviour Web.Stream

  alias Web.DOMException
  alias Web.Internal.StructuredData
  alias Web.ReadableStream
  alias Web.TransformStream
  alias Web.WritableStream

  @doc """
  Returns true when the stream cannot be transferred now: it is locked. A
  transform stream cannot be transferred when one of its two streams is
  locked.
  """
  @spec locked?(ReadableStream.t() | WritableStream.t() | TransformStream.t()) :: boolean()
  def locked?(%ReadableStream{} = stream), do: ReadableStream.locked?(stream)
  def locked?(%WritableStream{} = stream), do: WritableStream.locked?(stream)

  def locked?(%TransformStream{readable: readable, writable: writable}),
    do: locked?(readable) or locked?(writable)

  @doc """
  Makes the new stream of `stream` for `holder`, and locks `stream`.
  Returns `{:ok, new_stream}`, or `:error` when a different process locked
  `stream` first. An error changes nothing.
  """
  @spec transfer(struct(), pid()) :: {:ok, struct()} | :error
  def transfer(%ReadableStream{} = stream, holder) do
    with {:ok, pid} <- ReadableStream.__process__(stream),
         {:ok, new} <- start(:producer, pid, holder) do
      {:ok, %ReadableStream{controller_pid: new}}
    else
      _locked -> :error
    end
  end

  def transfer(%WritableStream{controller_pid: pid}, holder) when is_pid(pid) do
    case start(:consumer, pid, holder) do
      {:ok, new} -> {:ok, %WritableStream{controller_pid: new}}
      :error -> :error
    end
  end

  def transfer(%TransformStream{readable: readable, writable: writable}, holder) do
    with {:ok, new_readable} <- transfer(readable, holder),
         {:ok, new_writable} <- undo_on_error(transfer(writable, holder), [new_readable]) do
      {:ok, %TransformStream{readable: new_readable, writable: new_writable}}
    end
  end

  # The new stream takes the lock in its start: see `transfer_lock/1` in
  # `Web.Stream`.
  defp start(type, original, holder) do
    {kind, high_water_mark} = if type == :producer, do: {:source, 0}, else: {:sink, 1}

    opts = [
      owner: holder,
      transfer_type: type,
      original: original,
      high_water_mark: high_water_mark,
      strategy: %Web.CountQueuingStrategy{high_water_mark: high_water_mark}
    ]

    case Web.Stream.__start__(__MODULE__, opts, transfer: {kind, original}) do
      {:ok, pid} -> {:ok, pid}
      :ignore -> :error
    end
  end

  defp undo_on_error(:error, done) do
    undo(done)
    :error
  end

  defp undo_on_error(result, _done), do: result

  @doc """
  Undoes the transfers of the new streams `streams`: each new stream
  releases the lock of its original stream, and stops with no callback.
  """
  @spec undo([struct()]) :: :ok
  def undo(streams) do
    Enum.each(streams, fn
      %TransformStream{readable: readable, writable: writable} -> undo([readable, writable])
      %{controller_pid: pid} -> Web.Stream.call(pid, :transfer_undo, :ok)
    end)
  end

  @doc """
  Gives the new streams of a message to `holder`, the holder of the port
  that gets the message. A value that is not a new stream has no change.
  """
  @spec hold(term(), pid()) :: :ok
  def hold(%ReadableStream{controller_pid: pid}, holder), do: adopt(pid, holder)
  def hold(%WritableStream{controller_pid: pid}, holder), do: adopt(pid, holder)

  def hold(%TransformStream{readable: readable, writable: writable}, holder) do
    hold(readable, holder)
    hold(writable, holder)
  end

  def hold(_value, _holder), do: :ok

  defp adopt(pid, holder), do: Web.Stream.__usual_cast__(pid, {:adopt, holder})

  @doc """
  Returns `{:ok, clone}` with the structured clone of `value`, or
  `{:error, exception}` with the `DataCloneError`.
  """
  @spec clone(term()) :: {:ok, term()} | {:error, Exception.t()}
  def clone(value) do
    {:ok, StructuredData.clone(value)}
  rescue
    error in DOMException -> {:error, error}
  end

  # ---------------------------------------------------------------------------
  # The new stream process
  # ---------------------------------------------------------------------------

  @impl Web.Stream
  def start(pid, opts) do
    state = %{pid: pid, original: Keyword.fetch!(opts, :original)}
    {Keyword.fetch!(opts, :transfer_type), state}
  end

  # The cancel of a new readable stream cancels the original stream with a
  # clone of the reason, and does not wait for it. A reason that the clone
  # refuses rejects the cancel, and cancels the original stream with the
  # `DataCloneError`, as CrossRealmTransformSendError does.
  @impl Web.Stream
  def terminate({:cancel, reason}, %{original: original}) do
    case clone(reason) do
      {:ok, copy} ->
        Web.Stream.terminate(original, :cancel, copy)

      {:error, error} ->
        Web.Stream.terminate(original, :cancel, error)
        raise error
    end
  end

  # The abort of a new writable stream: the stream process aborts the
  # original stream after the writes that it sent. The callback runs in the
  # worker of the stream, or in the stream process for the lifetime rules:
  # a cast suits the two.
  def terminate({:abort, reason}, %{pid: pid}) do
    case clone(reason) do
      {:ok, copy} ->
        Web.Stream.__usual_cast__(pid, {:transfer_abort, copy})

      {:error, error} ->
        Web.Stream.__usual_cast__(pid, {:transfer_abort, error})
        raise error
    end
  end
end
