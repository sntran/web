defmodule Web.Internal.EventStream do
  @moduledoc false

  # The steps "interpret an event stream" of the HTML Standard (section
  # 9.2.6) for the body of one response of a `Web.EventSource`.
  #
  # The parser works on the bytes, and decodes only the values of the
  # fields. The result is the same as the result of "UTF-8 decode" of all
  # the stream first:
  #
  #   * a line end (CR or LF), a colon, and a space are ASCII bytes, and an
  #     ASCII byte is never a part of a multi-byte sequence of UTF-8;
  #   * the decoder of the Encoding Standard does not take an ASCII byte
  #     into a sequence that is not valid: it gives U+FFFD for the sequence,
  #     and reads the ASCII byte again. Thus the decode of each line gives
  #     the same text as the decode of the stream;
  #   * the names of the fields are ASCII: a name with other bytes is a name
  #     that the steps ignore, also after a decode;
  #   * "UTF-8 decode" removes one byte order mark (EF BB BF) at the start
  #     of the stream only. The parser keeps the first bytes until it has
  #     three bytes, or a byte that is not a byte of the mark.
  #
  # A line ends at CR LF, at LF, or at CR. A CR at the end of a chunk ends
  # its line at once: the parser then drops an LF at the start of the next
  # chunk. Thus the parser does not wait for the next chunk to dispatch an
  # event, and a split of the stream into other chunks gives the same
  # result.
  #
  # `parse/2` gives the actions of the event source, in their sequence:
  #
  #   * `{:retry, ms}`: a field `retry` with only ASCII digits. The event
  #     source sets its reconnection time. A value larger than
  #     4294967295 ms, the longest time of a timer of Erlang/OTP, gives
  #     4294967295 ms. The parser does not convert a value with more than
  #     10 digits after its leading zeros: such a value is larger. Thus the
  #     cost of a value is linear in its length, and a long value does not
  #     stop the process;
  #   * `{:dispatch, id, type, data}`: the steps "dispatch the event". The
  #     event source sets its last event ID string to `id` (step 1). `data`
  #     is `nil` when the data buffer was empty (step 2): there is no
  #     event. Else `type` is the type of the event.
  #
  # At the end of the body, the event source drops the parser: an event
  # with no blank line after it is not dispatched.

  alias Web.Internal.Ascii

  defstruct phase: :bom, pending: "", skip_lf: false, data: [], type: "", id: ""

  @type t :: %__MODULE__{
          phase: :bom | :lines,
          pending: binary(),
          skip_lf: boolean(),
          data: [String.t()],
          type: String.t(),
          id: String.t()
        }

  @type action ::
          {:retry, 0..4_294_967_295}
          | {:dispatch, String.t(), String.t() | nil, String.t() | nil}

  @bom <<0xEF, 0xBB, 0xBF>>
  @replacement "�"

  # The largest reconnection time: the longest time of a timer of
  # Erlang/OTP, in milliseconds. It has 10 digits.
  @max_retry 4_294_967_295

  @doc """
  A parser for a new stream. The last event ID buffer starts with the last
  event ID string of the event source: see `Web.Internal.EventSource`.
  """
  @spec new(String.t()) :: t()
  def new(last_event_id \\ ""), do: %__MODULE__{id: last_event_id}

  @doc "Parses the next bytes of the stream. Returns the actions and the new parser."
  @spec parse(t(), binary()) :: {[action()], t()}
  def parse(%__MODULE__{phase: :bom, pending: pending} = stream, bytes) do
    case pending <> bytes do
      @bom <> rest -> lines(%{stream | phase: :lines, pending: ""}, rest)
      start when start in ["", <<0xEF>>, <<0xEF, 0xBB>>] -> {[], %{stream | pending: start}}
      start -> lines(%{stream | phase: :lines, pending: ""}, start)
    end
  end

  def parse(%__MODULE__{} = stream, bytes), do: lines(stream, bytes)

  # An LF after a CR at the end of the chunk before is a part of that line
  # end.
  defp lines(%{skip_lf: true} = stream, ""), do: {[], stream}
  defp lines(%{skip_lf: true} = stream, "\n" <> rest), do: lines(%{stream | skip_lf: false}, rest)
  defp lines(%{skip_lf: true} = stream, bytes), do: lines(%{stream | skip_lf: false}, bytes)
  defp lines(stream, bytes), do: scan(stream, bytes, [])

  defp scan(stream, bytes, acc) do
    case :binary.match(bytes, ["\r", "\n"]) do
      :nomatch ->
        {Enum.reverse(acc), %{stream | pending: stream.pending <> bytes}}

      {at, 1} ->
        <<head::binary-size(^at), char, rest::binary>> = bytes
        line = if stream.pending == "", do: head, else: stream.pending <> head
        {acc, stream} = line(%{stream | pending: ""}, line, acc)

        case {char, rest} do
          {?\r, ""} -> {Enum.reverse(acc), %{stream | skip_lf: true}}
          {?\r, "\n" <> rest} -> scan(stream, rest, acc)
          {_char, rest} -> scan(stream, rest, acc)
        end
    end
  end

  # The steps for each line: a blank line dispatches the event, a line that
  # starts with a colon is a comment, and each other line is a field. The
  # value has no space at its start: one space after the colon goes away.
  defp line(stream, "", acc), do: dispatch(stream, acc)
  defp line(stream, ":" <> _comment, acc), do: {acc, stream}

  defp line(stream, line, acc) do
    case :binary.split(line, ":") do
      [name, " " <> value] -> field(stream, name, value, acc)
      [name, value] -> field(stream, name, value, acc)
      [name] -> field(stream, name, "", acc)
    end
  end

  # The steps "process the field". The names are compared with no case
  # folding.
  defp field(stream, "event", value, acc), do: {acc, %{stream | type: text(value)}}
  defp field(stream, "data", value, acc), do: {acc, %{stream | data: [value | stream.data]}}

  defp field(stream, "id", value, acc) do
    case :binary.match(value, <<0>>) do
      :nomatch -> {acc, %{stream | id: text(value)}}
      _null -> {acc, stream}
    end
  end

  defp field(stream, "retry", value, acc) do
    if digits?(value),
      do: {[{:retry, retry(value)} | acc], stream},
      else: {acc, stream}
  end

  defp field(stream, _name, _value, acc), do: {acc, stream}

  # Only ASCII digits, and one digit or more: an empty value is not an
  # integer.
  defp digits?(""), do: false
  defp digits?(value), do: for(<<byte <- value>>, reduce: true, do: (ok -> ok and byte in ?0..?9))

  # The value of the digits, at most `@max_retry`. The conversion of a long
  # digit string costs more than linear time, and it raises
  # `SystemLimitError` for more than approximately 1262000 digits. Thus the
  # parser converts 10 digits at most.
  defp retry(digits) do
    case Ascii.trim_leading(digits, &(&1 == ?0)) do
      "" -> 0
      digits when byte_size(digits) > 10 -> @max_retry
      digits -> min(String.to_integer(digits), @max_retry)
    end
  end

  # The steps "dispatch the event". The data buffer is a list of the values
  # of the fields `data`, the last one first: each one is followed by an LF,
  # and the last LF goes away (step 3). An empty data buffer gives no event,
  # but the last event ID string changes (step 1 comes before step 2).
  defp dispatch(%{data: []} = stream, acc) do
    {[{:dispatch, stream.id, nil, nil} | acc], %{stream | type: ""}}
  end

  defp dispatch(stream, acc) do
    type = if stream.type == "", do: "message", else: stream.type
    data = stream.data |> Enum.reverse() |> Enum.intersperse("\n") |> IO.iodata_to_binary()
    {[{:dispatch, stream.id, type, text(data)} | acc], %{stream | data: [], type: ""}}
  end

  # The steps "UTF-8 decode" for the bytes of a value: each sequence that is
  # not valid becomes U+FFFD. A value that is a part of a large chunk is
  # copied: the event must not keep the chunk in memory.
  defp text(bytes) do
    bytes =
      if :binary.referenced_byte_size(bytes) > byte_size(bytes),
        do: :binary.copy(bytes),
        else: bytes

    if String.valid?(bytes, :fast_ascii),
      do: bytes,
      else: String.replace_invalid(bytes, @replacement)
  end
end
