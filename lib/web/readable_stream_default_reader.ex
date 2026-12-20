defmodule Web.ReadableStreamDefaultReader do
  @moduledoc """
  A reader of a `Web.ReadableStream`, as `ReadableStreamDefaultReader` of
  the Streams Standard.

  The reader locks the stream: only this reader can read the stream until
  `release_lock/1`. `read/1` returns a `Web.Promise` that fulfils with a
  map `ReadableStreamReadResult`: `%{value: chunk, done: boolean}`.

  The lock belongs to the reader, not to its process: a reader that
  released its lock has no effect on the stream, also when the same
  process has a new reader.
  """
  defstruct [:controller_pid, :owner_pid, :lock]

  @typedoc "A reader. The fields are private."
  @type t :: %__MODULE__{controller_pid: pid(), owner_pid: pid() | nil, lock: reference() | nil}

  alias Web.ReadableStream
  alias Web.TypeError

  @doc """
  Makes a reader of the stream, as the constructor
  `new ReadableStreamDefaultReader(stream)` of the Streams Standard. The
  steps are the steps of `Web.ReadableStream.get_reader/2` with no mode.

  Raises `Web.TypeError` if the stream is locked, and for a value that is
  not a `Web.ReadableStream`.

  ## Examples

      iex> stream = Web.ReadableStream.from(["a"])
      iex> reader = Web.ReadableStreamDefaultReader.new(stream)
      iex> {Web.ReadableStream.locked?(stream), Web.await(Web.ReadableStreamDefaultReader.read(reader))}
      {true, %{value: "a", done: false}}
  """
  @spec new(ReadableStream.t()) :: t()
  def new(%ReadableStream{} = stream), do: ReadableStream.get_reader(stream)
  def new(value), do: raise(TypeError, "The value is not a ReadableStream: #{inspect(value)}")

  @doc """
  Reads a chunk from the stream, as `read()`.

  Returns a `Web.Promise` that fulfils with a map
  `ReadableStreamReadResult`:

    * `%{value: chunk, done: false}` - the next chunk of the stream;
    * `%{value: nil, done: true}` - the stream is closed.

  The promise rejects with the error of an errored stream, and with
  `Web.TypeError` when the reader released its lock.

  The promise keeps its result only until its first delivery, to an await
  or to a chained promise: then the promise stops. Thus a loop of reads
  keeps no chunk that it took. A second await of the same promise exits
  with `Web.TypeError`: keep the result, not the promise. See "Lifetime" in
  `Web.Promise`.

  ## Examples

      iex> stream = Web.ReadableStream.new(%{
      ...>   start: fn c ->
      ...>     Web.ReadableStreamDefaultController.enqueue(c, "a")
      ...>     Web.ReadableStreamDefaultController.close(c)
      ...>   end
      ...> })
      iex> reader = Web.ReadableStream.get_reader(stream)
      iex> Web.await(Web.ReadableStreamDefaultReader.read(reader))
      %{value: "a", done: false}
      iex> Web.await(Web.ReadableStreamDefaultReader.read(reader))
      %{value: nil, done: true}
  """
  def read(%__MODULE__{controller_pid: pid} = reader) do
    Web.Stream.read_call(
      pid,
      as_reader(reader, {:read, owner(reader)}),
      {:error, :not_locked_by_reader},
      &read_result/1
    )
  end

  @doc false
  # A read with no promise: the process that calls this function waits for
  # the chunk. Returns `{:ok, result}` with the result of `read/1`, or
  # `{:error, reason}` with its rejection reason.
  #
  # The code of this library that reads all the chunks of a stream uses this
  # function. A promise for each chunk is one process for each chunk, and
  # that process keeps the chunk for the linger time of a promise.
  def read_now(%__MODULE__{controller_pid: pid} = reader) do
    pid
    |> Web.Stream.request(
      as_reader(reader, {:read, owner(reader)}),
      {:error, :not_locked_by_reader}
    )
    |> read_result()
  end

  @doc false
  # A batch read with no promise, for the code of this library that reads
  # many chunks of a stream. It takes the chunks that are in the queue, up
  # to `max`, as reads one after the other. With an empty queue, it is one
  # read that waits. See the request `:read_batch` of `Web.Stream`. Returns
  # `{:ok, chunks}` with one chunk or more, `:done`, or `{:error, reason}`
  # with the rejection reason of a read.
  def read_batch_now(%__MODULE__{controller_pid: pid} = reader, max) do
    pid
    |> ReadableStream.read_batch(owner(reader), max)
    |> batch_result()
  end

  @doc false
  def batch_result({:chunks, chunks}), do: {:ok, chunks}
  def batch_result({:ok, chunk}), do: {:ok, [chunk]}
  def batch_result(:done), do: :done
  def batch_result(error), do: read_result(error)

  # The answer of the stream to a read request, as the result of a read.
  defp read_result({:ok, chunk}), do: {:ok, %{value: chunk, done: false}}
  defp read_result(:done), do: {:ok, %{value: nil, done: true}}

  defp read_result({:error, :not_locked_by_reader}) do
    {:error, %TypeError{message: "This reader is no longer locked."}}
  end

  defp read_result({:error, {:errored, reason}}), do: {:error, reason}

  # The process that has the lock. A reader from `get_reader/1` has it in
  # the struct, thus each process can use the reader.
  defp owner(%__MODULE__{owner_pid: owner}) when is_pid(owner), do: owner
  defp owner(%__MODULE__{}), do: self()

  # A request of this reader. A reader from `Web.ReadableStream.get_reader/1`
  # has the reference of its lock: a reader that released its lock has no
  # effect on the stream, also when the same process has a new reader.
  defp as_reader(%__MODULE__{lock: nil}, message), do: message
  defp as_reader(%__MODULE__{lock: lock}, message), do: {:as_reader, lock, message}

  @doc """
  Releases the lock of the reader on the stream, as `releaseLock()`. The
  reads that wait reject with `Web.TypeError`.

  A second call, or a call after a new reader took the lock, has no effect.
  """
  def release_lock(%__MODULE__{lock: nil, controller_pid: pid} = reader) do
    ReadableStream.release_lock(pid, owner(reader))
  end

  def release_lock(%__MODULE__{controller_pid: pid} = reader) do
    Web.Stream.call(pid, as_reader(reader, {:release_lock, :reader, owner(reader)}), :ok)
  end

  @doc """
  Returns a promise that fulfils when the stream is closed, as the attribute
  `closed`. It rejects with the error of the stream when the stream is
  errored, and with `Web.TypeError` when the lock of the reader is released.

  Each call gives the same promise, as in the Streams Standard. A release of
  the lock of a stream that is closed or errored replaces the promise with
  a promise that is rejected with `Web.TypeError`.
  The promise that the release rejects stays the same until it stops: the
  release starts its linger time, also when no process awaits it. After
  that time, each call gives a new promise that is rejected with
  `Web.TypeError`. Thus the stream keeps no promise of a released lock.
  """
  def closed(%__MODULE__{lock: nil, controller_pid: pid} = reader) do
    ReadableStream.reader_closed(pid, owner(reader))
  end

  def closed(%__MODULE__{controller_pid: pid, lock: lock}) do
    case Web.Stream.call(pid, {:reader_closed, lock}, :gone) do
      %Web.Promise{} = promise -> promise
      # The stream stopped: it was closed or errored.
      :gone -> Web.Promise.resolve(:ok)
    end
  end

  @doc """
  Cancels the stream, as `cancel(reason)`. Returns a `Web.Promise` that
  fulfils when the cancel is complete. The default reason is `nil`, as
  `undefined` in the Streams Standard.

  The reader keeps its lock, as in the Streams Standard. A reader that
  released its lock gives a promise that rejects with `Web.TypeError`.
  """
  def cancel(reader, reason \\ nil)

  def cancel(%__MODULE__{lock: nil, controller_pid: pid}, reason) do
    ReadableStream.__cancel__(pid, reason)
  end

  def cancel(%__MODULE__{controller_pid: pid} = reader, reason) do
    Web.Stream.promise_call(pid, as_reader(reader, {:terminate, :cancel, reason}), :ok, fn
      :ok -> {:ok, :ok}
      {:error, :not_locked_by_reader} -> read_result({:error, :not_locked_by_reader})
      {:error, thrown} -> {:error, thrown}
    end)
  end
end
