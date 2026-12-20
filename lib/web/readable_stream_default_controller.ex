defmodule Web.ReadableStreamDefaultController do
  @moduledoc """
  The controller that the functions `start` and `pull` of the underlying
  source of a `Web.ReadableStream` get, as `ReadableStreamDefaultController`
  of the Streams Standard.
  """
  defstruct [:pid]

  @typedoc "A controller. The field is private."
  @type t :: %__MODULE__{pid: pid()}

  alias Web.ReadableStream

  @doc """
  Puts a chunk in the queue of the stream, as `enqueue(chunk)` of the
  Streams Standard. The chunk is optional: the default is `nil`, as
  `undefined` in the Standard.

  ## Examples

      iex> source = %{
      ...>   start: fn controller ->
      ...>     Web.ReadableStreamDefaultController.enqueue(controller, "data")
      ...>     Web.ReadableStreamDefaultController.close(controller)
      ...>   end
      ...> }
      iex> stream = Web.ReadableStream.new(source)
      iex> Enum.to_list(stream)
      ["data"]

  Raises `Web.TypeError` when the stream has a close request, and when the
  stream is closed or errored, as the Streams Standard specifies.
  """
  def enqueue(%_{pid: pid}, chunk \\ nil) do
    ReadableStream.controller_enqueue(pid, chunk)
  end

  @doc """
  Closes the stream, as `close()`. A reader reads the chunks in the queue
  before the end.

  After the close, `enqueue/2` raises `Web.TypeError`. Raises
  `Web.TypeError` when the stream has a close request, and when the stream
  is closed or errored, as the Streams Standard specifies.
  """
  def close(%_{pid: pid}) do
    ReadableStream.controller_close(pid)
  end

  @doc """
  Puts the stream in the errored state, as `error(e)`. The chunks in the
  queue are discarded. The default reason is `nil`, as `undefined` in the
  Streams Standard.
  """
  def error(%_{pid: pid}, reason \\ nil) do
    ReadableStream.error(pid, reason)
  end

  @doc false
  # Blocks the calling process until the queue of the stream has space: the
  # backpressure of `Web.DecompressionStream`, which gives many chunks for
  # one input chunk. Returns `:ok` at once when the queue has space, and
  # also when the stream is closed or errored, thus the transform can
  # complete.
  def wait_for_capacity(%_{pid: pid}) do
    ref = make_ref()
    Web.Stream.control_cast(pid, {:register_enqueue_waiter, self(), ref})

    receive do
      {:ready, ^ref} ->
        :ok

      {:stream_error, ^ref, _reason} ->
        :ok
    end
  end

  @doc """
  Returns the desired size to fill the queue of the stream, as the
  attribute `desiredSize`. It is `nil` for an errored stream, and 0 for a
  closed stream.

  The sizes add as doubles, as in the Streams Standard: a total above the
  range of a double is Infinity, and the desired size is then
  `:neg_infinity`. A high water mark of `:infinity` gives `:infinity`, or
  `:nan` when the total is also Infinity.

  ## Examples

  The function `start` runs in the process that makes the stream:

      iex> test = self()
      iex> source = %{
      ...>   start: fn controller ->
      ...>     send(test, {:desired_size, Web.ReadableStreamDefaultController.desired_size(controller)})
      ...>   end
      ...> }
      iex> _stream = Web.ReadableStream.new(source, high_water_mark: 2)
      iex> receive do
      ...>   {:desired_size, size} -> size
      ...> end
      2
  """
  def desired_size(%_{pid: pid}) do
    ReadableStream.get_desired_size(pid)
  end
end
