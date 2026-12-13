defmodule Web.Internal.WebSocket.Frame do
  @moduledoc false

  # The frames of the WebSocket protocol (RFC 6455, section 5) for a
  # client: the encoder of the frames that the client sends, and the
  # decoder of the frames that the server sends.
  #
  # ## The encoder
  #
  # The client sends each message in one frame, with the bit FIN. Each
  # frame has the mask bit, and a new random masking key (section 5.3).
  # The length of a payload has the smallest form: 7 bits to 125, 16 bits
  # to 65535, else 64 bits.
  #
  # The mask is one `:crypto.exor/2` of the payload and a key stream of the
  # same length. The function makes the key stream from a block of 8 KiB
  # (2048 copies of the key), thus the work in Erlang is small, and a
  # payload of 1 MiB costs approximately 1 ms.
  #
  # ## The decoder
  #
  # The decoder keeps the bytes of a frame that is not complete. The bytes
  # come in pieces of any size: each split of the same bytes gives the same
  # frames and the same error. The pieces of a large frame stay in a list
  # until the frame is complete: then the decoder joins them one time.
  #
  # `next/3` gives one frame at a time. It examines the header of a frame
  # before its payload arrives, thus a bad header fails at once. The
  # errors give the status code of the close frame (section 7.4.1): 1002
  # (a protocol error) for each error of a frame, and 1009 (a message that
  # is too big) for a data frame that makes its message larger than the
  # limit. The decoder does not keep the bytes of such a frame: the check
  # occurs at the header.

  import Bitwise

  @continuation 0x0
  @text 0x1
  @binary 0x2
  @close 0x8
  @ping 0x9
  @pong 0xA

  # The size of the key block of the mask: 2048 copies of the key.
  @block_size 8192

  defstruct buffer: "", queue: [], queued: 0, need: 2

  @typedoc """
  The state of the decoder: `buffer` has the bytes that the decoder
  examines, `queue` the pieces that came after them (in reverse sequence),
  `queued` their size, and `need` the size of `buffer` and `queue` that
  the next examination needs.
  """
  @type t :: %__MODULE__{
          buffer: binary(),
          queue: [binary()],
          queued: non_neg_integer(),
          need: pos_integer()
        }

  @typedoc "A frame: the bit FIN, the bit RSV1, the opcode, and the payload."
  @type frame :: {boolean(), boolean(), 0..15, binary()}

  @doc "The opcodes of RFC 6455, section 11.8."
  @spec opcode(:continuation | :text | :binary | :close | :ping | :pong) :: 0..15
  def opcode(:continuation), do: @continuation
  def opcode(:text), do: @text
  def opcode(:binary), do: @binary
  def opcode(:close), do: @close
  def opcode(:ping), do: @ping
  def opcode(:pong), do: @pong

  # ---------------------------------------------------------------------------
  # The encoder
  # ---------------------------------------------------------------------------

  @doc """
  Encodes one frame with the bit FIN, a new masking key, and the bit RSV1
  when `compressed` is true.
  """
  @spec encode(0..15, iodata(), boolean()) :: iodata()
  def encode(opcode, payload, compressed \\ false) do
    payload = IO.iodata_to_binary(payload)
    key = :crypto.strong_rand_bytes(4)
    first = if compressed, do: 0xC0 ||| opcode, else: 0x80 ||| opcode
    [first, payload_length(byte_size(payload)), key, mask(payload, key)]
  end

  # The payload length with the mask bit (section 5.2).
  defp payload_length(size) when size <= 125, do: 0x80 ||| size
  defp payload_length(size) when size <= 0xFFFF, do: <<0xFE, size::16>>
  defp payload_length(size), do: <<0xFF, size::64>>

  @doc """
  Masks the payload with the key, as section 5.3 specifies. The same
  function removes the mask.
  """
  @spec mask(binary(), <<_::32>>) :: binary()
  def mask("", _key), do: ""

  def mask(payload, key) when byte_size(payload) <= @block_size do
    size = byte_size(payload)
    :crypto.exor(payload, binary_part(:binary.copy(key, div(size + 3, 4)), 0, size))
  end

  def mask(payload, key) do
    size = byte_size(payload)
    block = :binary.copy(key, div(@block_size, 4))
    stream = :binary.copy(block, div(size + @block_size - 1, @block_size))
    :crypto.exor(payload, binary_part(stream, 0, size))
  end

  @doc """
  The payload of a close frame: no payload for no status code, else the
  status code and the UTF-8 bytes of the reason (section 5.5.1).
  """
  @spec close_payload(nil | 0..65_535, binary()) :: binary()
  def close_payload(nil, ""), do: ""
  def close_payload(code, reason), do: <<code::16, reason::binary>>

  # ---------------------------------------------------------------------------
  # The decoder
  # ---------------------------------------------------------------------------

  @doc "A decoder with no bytes."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Adds bytes from the server."
  @spec feed(t(), binary()) :: t()
  def feed(decoder, ""), do: decoder

  def feed(%__MODULE__{} = decoder, data) do
    queued = decoder.queued + byte_size(data)

    if byte_size(decoder.buffer) + queued >= decoder.need do
      buffer = IO.iodata_to_binary([decoder.buffer | Enum.reverse([data | decoder.queue])])
      %{decoder | buffer: buffer, queue: [], queued: 0}
    else
      %{decoder | queue: [data | decoder.queue], queued: queued}
    end
  end

  @doc """
  Gives the next frame. `{:more, decoder}` tells that the frame is not
  complete, `{:error, 1002}` that the bytes are not a valid frame of a
  server, and `{:error, 1009}` that the payload of a data frame makes its
  message larger than `limit` bytes. `size` is the size of the message
  before the frame: a continuation frame adds to it, and a text or binary
  frame starts a new message. A control frame is not a part of a message.
  """
  @spec next(t(), pos_integer() | :infinity, non_neg_integer()) ::
          {:ok, frame(), t()} | {:more, t()} | {:error, 1002 | 1009}
  def next(decoder, limit \\ :infinity, size \\ 0)

  def next(%__MODULE__{buffer: buffer} = decoder, _limit, _size)
      when byte_size(buffer) < decoder.need,
      do: {:more, decoder}

  def next(%__MODULE__{buffer: <<first, second, rest::binary>>} = decoder, limit, size) do
    case check(first, second) do
      :ok -> frame(decoder, first, second &&& 0x7F, rest, room(first &&& 0x0F, limit, size))
      error -> error
    end
  end

  # The largest payload of the frame.
  defp room(_opcode, :infinity, _size), do: :infinity
  defp room(@continuation, limit, size), do: limit - size
  defp room(opcode, limit, _size) when opcode in [@text, @binary], do: limit
  defp room(_control, _limit, _size), do: :infinity

  # A frame of the server has no mask (section 5.1). RSV2 and RSV3 have no
  # extension. A control frame has the bit FIN and 125 bytes at most
  # (section 5.5). The opcodes 3 to 7 and 11 to 15 are reserved.
  defp check(first, second) do
    opcode = first &&& 0x0F

    cond do
      (second &&& 0x80) != 0 -> {:error, 1002}
      (first &&& 0x30) != 0 -> {:error, 1002}
      opcode in [@continuation, @text, @binary] -> :ok
      opcode not in [@close, @ping, @pong] -> {:error, 1002}
      (first &&& 0x80) == 0 -> {:error, 1002}
      (second &&& 0x7F) > 125 -> {:error, 1002}
      true -> :ok
    end
  end

  # The extended payload length. The most significant bit of a 64-bit
  # length is 0 (section 5.2).
  defp frame(decoder, first, 126, <<size::16, rest::binary>>, room),
    do: payload(decoder, first, size, 4, rest, room)

  defp frame(decoder, first, 127, <<0::1, size::63, rest::binary>>, room),
    do: payload(decoder, first, size, 10, rest, room)

  defp frame(_decoder, _first, 127, <<1::1, _rest::bitstring>>, _room), do: {:error, 1002}

  defp frame(decoder, first, size, rest, room) when size < 126,
    do: payload(decoder, first, size, 2, rest, room)

  defp frame(decoder, _first, 126, _rest, _room), do: {:more, %{decoder | need: 4}}
  defp frame(decoder, _first, 127, _rest, _room), do: {:more, %{decoder | need: 10}}

  # The size check comes before the payload: the decoder does not wait
  # for the bytes of a frame that is too large.
  defp payload(_decoder, _first, size, _header, _rest, room)
       when is_integer(room) and size > room,
       do: {:error, 1009}

  defp payload(decoder, first, size, header, rest, _room) do
    case rest do
      <<payload::binary-size(^size), after_frame::binary>> ->
        frame = {(first &&& 0x80) != 0, (first &&& 0x40) != 0, first &&& 0x0F, payload}
        {:ok, frame, %{decoder | buffer: after_frame, need: 2}}

      _short ->
        {:more, %{decoder | need: header + size}}
    end
  end

  # ---------------------------------------------------------------------------
  # The payloads
  # ---------------------------------------------------------------------------

  @doc """
  Parses the payload of a close frame from the server (section 5.5.1).
  No payload gives the status code 1005 (section 7.1.5). A payload of one
  byte, and a status code that an endpoint must not send, give 1002. A
  reason that is not UTF-8 gives 1007.
  """
  @spec parse_close(binary()) :: {:ok, 1000..4999, binary()} | {:error, 1002 | 1007}
  def parse_close(""), do: {:ok, 1005, ""}

  def parse_close(<<code::16, reason::binary>>) do
    cond do
      not valid_code?(code) -> {:error, 1002}
      not String.valid?(reason) -> {:error, 1007}
      true -> {:ok, code, reason}
    end
  end

  def parse_close(_one_byte), do: {:error, 1002}

  # The status codes that an endpoint can send in a close frame: the codes
  # of section 7.4.1 and of the IANA registry "WebSocket Close Code
  # Number Registry" (1012 to 1014 came later), and the codes 3000 to
  # 4999 of section 7.4.2. The codes 1004, 1005, 1006, and 1015 are
  # reserved: they are not in a close frame.
  defp valid_code?(code), do: code in 1000..1003 or code in 1007..1014 or code in 3000..4999

  @doc """
  Examines the UTF-8 of a text message, one piece at a time. `tail` is
  the start of a character that the earlier piece did not complete.
  Returns the new tail, or `:error` for bytes that are not UTF-8. At the
  end of the message, the tail must be empty.
  """
  @spec utf8(binary(), binary()) :: {:ok, binary()} | :error
  def utf8(tail, chunk) do
    data = if tail == "", do: chunk, else: tail <> chunk
    size = byte_size(data)
    cut = incomplete(data, size)

    if String.valid?(binary_part(data, 0, size - cut)),
      do: {:ok, binary_part(data, size - cut, cut)},
      else: :error
  end

  # The number of bytes at the end that start a character with more bytes.
  # A byte that is not valid stays in the part that `String.valid?/1`
  # examines.
  defp incomplete(data, size) do
    Enum.find_value(1..min(3, size)//1, 0, fn back ->
      byte = :binary.at(data, size - back)

      cond do
        byte < 0x80 -> 0
        byte < 0xC0 -> nil
        sequence_length(byte) > back -> back
        true -> 0
      end
    end)
  end

  defp sequence_length(byte) when byte < 0xE0, do: 2
  defp sequence_length(byte) when byte < 0xF0, do: 3
  defp sequence_length(byte) when byte < 0xF8, do: 4
  defp sequence_length(_byte), do: 1
end
