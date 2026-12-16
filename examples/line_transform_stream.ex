defmodule LineTransformStream do
  @moduledoc """
  A transform stream that gives one chunk for each line.

  The stream keeps the text of the chunks until the delimiter comes. Each
  line is a chunk with no delimiter. At the close of the writable side, the
  text after the last delimiter is the last chunk.

  `smtp_client.exs` uses this module:

      Code.require_file("line_transform_stream.ex", __DIR__)

      socket.readable
      |> Web.ReadableStream.pipe_through(Web.TextDecoderStream.new())
      |> Web.ReadableStream.pipe_through(LineTransformStream.new("\\r\\n"))
  """

  alias Web.TransformStream
  alias Web.TransformStreamDefaultController

  @doc """
  Makes the transform stream. Each chunk must be a string.

  The callbacks of a transform stream run in a process of the stream. Thus
  the text that waits for its delimiter is in an `Agent`.
  """
  @spec new(String.t()) :: TransformStream.t()
  def new(delimiter \\ "\r\n") when is_binary(delimiter) and delimiter != "" do
    {:ok, buffer} = Agent.start_link(fn -> "" end)

    TransformStream.new(%{
      transform: fn chunk, controller ->
        lines = Agent.get_and_update(buffer, &split(&1 <> chunk, delimiter, []))
        Enum.each(lines, &TransformStreamDefaultController.enqueue(controller, &1))
      end,
      flush: fn controller ->
        rest = Agent.get(buffer, & &1)
        if rest != "", do: TransformStreamDefaultController.enqueue(controller, rest)
        Agent.stop(buffer)
      end,
      cancel: fn _reason -> Agent.stop(buffer) end
    })
  end

  # Gives the complete lines, and the text after the last delimiter.
  defp split(text, delimiter, lines) do
    case :binary.split(text, delimiter) do
      [line, rest] -> split(rest, delimiter, [line | lines])
      [rest] -> {Enum.reverse(lines), rest}
    end
  end
end
