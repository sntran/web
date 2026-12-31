defmodule Web.Internal.WebSocket.Deflate do
  @moduledoc false

  # The extension `permessage-deflate` (RFC 7692) with `:zlib` of
  # Erlang/OTP.
  #
  # ## The negotiation
  #
  # The client offers the extension as the browsers do:
  # `permessage-deflate; client_max_window_bits`. The server accepts it
  # with the header `Sec-WebSocket-Extensions` of the response, and its
  # parameters (section 7.1). The response fails the connection when it
  # has a different extension, the extension two times, a parameter that
  # is not of the RFC, a parameter two times, or a value that is not valid
  # (section 7.1, and sections 7.1.1 to 7.1.2.2). A value can be a quoted
  # string (section 7.1).
  #
  # ## The contexts
  #
  # A message that the client sends has one compressed frame: the output
  # of a sync flush, with no last four bytes `00 00 FF FF` (section
  # 7.2.1). With `client_no_context_takeover`, the context starts again for
  # each message. zlib cannot compress with a window of 8 bits (it uses 9
  # bits), thus with `client_max_window_bits=8` the client sends each
  # message with no compression: the RFC permits it (section 6).
  #
  # The deflate context uses approximately 256 KiB of memory outside the
  # heap (zlib allocates its window and its hash tables at
  # `deflateInit`). Thus the client makes it only for its first message: a
  # connection that sends no message does not keep it. A server that opens
  # many connections with the extension, and a client that only reads,
  # then use the memory of the inflate context only.
  #
  # The inflate context has a window of 15 bits. It decompresses the data
  # of each smaller window, thus `server_max_window_bits` has no effect on
  # it. It keeps its history between the messages: with
  # `server_no_context_takeover`, the server does not use that history.
  #
  # A small payload can inflate to many GiB. Thus the decompression has a
  # limit: it inflates parts of 16 KiB (`:zlib.safeInflate/2`), and stops
  # at the first part that makes the output larger than the limit.

  import Bitwise

  alias Web.Internal.Ascii

  @offer "permessage-deflate; client_max_window_bits"
  @tail <<0, 0, 0xFF, 0xFF>>

  @typedoc "The parameters of the response."
  @type params :: %{
          server_no_context_takeover: boolean(),
          client_no_context_takeover: boolean(),
          server_max_window_bits: nil | 8..15,
          client_max_window_bits: nil | 8..15
        }

  @typedoc """
  The compression contexts of one connection. `deflate` is the deflate
  context, `{:unused, bits}` before the first message of the client, or
  `nil` when the client sends each message with no compression.
  """
  @type t :: %{
          deflate: reference() | {:unused, 9..15} | nil,
          inflate: reference(),
          reset?: boolean()
        }

  @doc "The value of the header `Sec-WebSocket-Extensions` of the request."
  @spec offer() :: String.t()
  def offer, do: @offer

  @doc """
  TRUE when the value of the header `Sec-WebSocket-Extensions` of a request
  is a list of extensions (RFC 6455, section 9.1).
  """
  @spec valid_offer?(String.t()) :: boolean()
  def valid_offer?(value) do
    case elements(value) do
      [] -> false
      elements -> Enum.all?(elements, &valid_extension?/1)
    end
  end

  defp valid_extension?(element) do
    [name | params] = element |> :binary.split(";", [:global]) |> Enum.map(&trim/1)
    Ascii.token?(name) and Enum.all?(params, &valid_param?/1)
  end

  defp valid_param?(param) do
    {name, value} = split_param(param)
    Ascii.token?(name) and value != :bad
  end

  # ---------------------------------------------------------------------------
  # The negotiation
  # ---------------------------------------------------------------------------

  @doc """
  The parameters of the extension in the header `Sec-WebSocket-Extensions`
  of the response: `nil` when the response has no header.
  """
  @spec negotiate(String.t() | nil) :: {:ok, params() | nil} | :error
  def negotiate(nil), do: {:ok, nil}

  def negotiate(value) do
    case elements(value) do
      [element] -> extension(element)
      _none_or_more -> :error
    end
  end

  # The elements of a list. A comma or a semicolon in a quoted string is not
  # valid: its text has the form of a token.
  defp elements(value) do
    for element <- :binary.split(value, ",", [:global]),
        element = trim(element),
        element != "",
        do: element
  end

  defp extension(element) do
    [name | params] = element |> :binary.split(";", [:global]) |> Enum.map(&trim/1)

    if name == "permessage-deflate",
      do: params(params, %{}),
      else: :error
  end

  defp params([], found) do
    {:ok,
     %{
       server_no_context_takeover: Map.has_key?(found, "server_no_context_takeover"),
       client_no_context_takeover: Map.has_key?(found, "client_no_context_takeover"),
       server_max_window_bits: Map.get(found, "server_max_window_bits"),
       client_max_window_bits: Map.get(found, "client_max_window_bits")
     }}
  end

  defp params([param | rest], found) do
    {name, value} = split_param(param)

    with false <- Map.has_key?(found, name),
         {:ok, value} <- param_value(name, value) do
      params(rest, Map.put(found, name, value))
    else
      _duplicate_or_bad -> :error
    end
  end

  # White space is permitted at the "=": RFC 6455, section 9.1, uses the rule
  # "implied *LWS" of RFC 2616.
  defp split_param(param) do
    case :binary.split(param, "=") do
      [name] -> {name, nil}
      [name, value] -> {trim(name), unquote_value(trim(value))}
    end
  end

  # A quoted string after the unquote has the form of a token (RFC 6455,
  # section 9.1).
  defp unquote_value(<<?", rest::binary>>) do
    case unquote_string(rest, []) do
      {:ok, text} -> if Ascii.token?(text), do: text, else: :bad
      :error -> :bad
    end
  end

  defp unquote_value(value), do: if(Ascii.token?(value), do: value, else: :bad)

  defp unquote_string(<<?">>, acc), do: {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}
  defp unquote_string(<<?\\, char, rest::binary>>, acc), do: unquote_string(rest, [char | acc])
  defp unquote_string(<<?", _rest::binary>>, _acc), do: :error
  defp unquote_string(<<char, rest::binary>>, acc), do: unquote_string(rest, [char | acc])
  defp unquote_string(<<>>, _acc), do: :error

  # The parameters of a response, and their values.
  defp param_value(name, nil)
       when name in ["server_no_context_takeover", "client_no_context_takeover"],
       do: {:ok, true}

  defp param_value(name, value)
       when name in ["server_max_window_bits", "client_max_window_bits"] and is_binary(value),
       do: window_bits(value)

  defp param_value(_name, _value), do: :error

  # A decimal integer from 8 to 15, with no leading zero.
  defp window_bits(<<digit>>) when digit in ?8..?9, do: {:ok, digit - ?0}
  defp window_bits(<<?1, digit>>) when digit in ?0..?5, do: {:ok, 10 + digit - ?0}
  defp window_bits(_value), do: :error

  defp trim(value) do
    value
    |> Ascii.trim_leading(&whitespace?/1)
    |> Ascii.trim_trailing(&whitespace?/1)
  end

  defp whitespace?(char), do: char in [?\s, ?\t]

  # ---------------------------------------------------------------------------
  # The attribute `extensions`
  # ---------------------------------------------------------------------------

  @doc """
  The parameters in one integer for the `:atomics` cell of the socket, and
  0 for no extension: bit 0 is the extension, bits 1 and 2 are the
  parameters `server_no_context_takeover` and `client_no_context_takeover`,
  bits 3 to 6 and 7 to 10 the window bits of the server and of the client
  (0 for no parameter).
  """
  @spec encode(params() | nil) :: non_neg_integer()
  def encode(nil), do: 0

  def encode(params) do
    1 ||| flag(params.server_no_context_takeover, 2) |||
      flag(params.client_no_context_takeover, 4) |||
      bits(params.server_max_window_bits) <<< 3 |||
      bits(params.client_max_window_bits) <<< 7
  end

  defp flag(true, bit), do: bit
  defp flag(false, _bit), do: 0

  defp bits(nil), do: 0
  defp bits(value), do: value

  @doc """
  The value of the attribute `extensions` for the integer of `encode/1`:
  the extension and its parameters in the sequence of RFC 7692.
  """
  @spec extensions(non_neg_integer()) :: String.t()
  def extensions(0), do: ""

  def extensions(code) do
    IO.iodata_to_binary([
      "permessage-deflate",
      if((code &&& 2) != 0, do: "; server_no_context_takeover", else: []),
      if((code &&& 4) != 0, do: "; client_no_context_takeover", else: []),
      window_param("server_max_window_bits", code >>> 3 &&& 15),
      window_param("client_max_window_bits", code >>> 7 &&& 15)
    ])
  end

  defp window_param(_name, 0), do: []
  defp window_param(name, bits), do: ["; ", name, ?=, Integer.to_string(bits)]

  # ---------------------------------------------------------------------------
  # The contexts
  # ---------------------------------------------------------------------------

  @doc """
  The contexts of a connection with the parameters of the response. The
  deflate context comes with the first message: see `compress/2`.
  """
  @spec new(params()) :: t()
  def new(params) do
    inflate = :zlib.open()
    :ok = :zlib.inflateInit(inflate, -15)
    reset? = params.client_no_context_takeover
    %{deflate: deflate_bits(params.client_max_window_bits), inflate: inflate, reset?: reset?}
  end

  defp deflate_bits(8), do: nil
  defp deflate_bits(bits), do: {:unused, bits || 15}

  @doc """
  Compresses the payload of one message, and gives the new contexts. The
  first message makes the deflate context. Returns `:none` when the client
  sends the message with no compression.
  """
  @spec compress(t(), binary()) :: {:ok, binary(), t()} | :none
  def compress(%{deflate: nil}, _data), do: :none

  def compress(%{deflate: {:unused, bits}} = contexts, data) do
    deflate = :zlib.open()
    :ok = :zlib.deflateInit(deflate, :default, :deflated, -bits, 8, :default)
    compress(%{contexts | deflate: deflate}, data)
  end

  def compress(%{deflate: deflate} = contexts, data) do
    output = IO.iodata_to_binary(:zlib.deflate(deflate, data, :sync))
    if contexts.reset?, do: :ok = :zlib.deflateReset(deflate)
    {:ok, binary_part(output, 0, byte_size(output) - 4), contexts}
  end

  @doc """
  Decompresses the payload of one frame of a compressed message. `last`
  is true for the last frame: the four bytes `00 00 FF FF` follow it.
  `room` is the largest size of the output: a larger output gives
  `:too_large`, and the function then keeps at most `room` bytes and one
  part of 16 KiB. After `:too_large`, the context is not usable. Raises
  `ErlangError` for data that is not valid.
  """
  @spec decompress(t(), binary(), boolean(), non_neg_integer() | :infinity) ::
          {:ok, binary()} | :too_large
  def decompress(%{inflate: inflate}, data, last, room \\ :infinity) do
    input = if last, do: [data, @tail], else: data
    inflate(inflate, :zlib.safeInflate(inflate, input), [], room)
  end

  defp inflate(inflate, {status, output}, parts, room) do
    case take(room, output) do
      :too_large ->
        :too_large

      room when status == :continue ->
        inflate(inflate, :zlib.safeInflate(inflate, []), [parts | output], room)

      _room ->
        {:ok, IO.iodata_to_binary([parts | output])}
    end
  end

  defp take(:infinity, _output), do: :infinity

  defp take(room, output) do
    room = room - IO.iodata_length(output)
    if room < 0, do: :too_large, else: room
  end

  @doc "Releases the contexts."
  @spec close(t() | nil) :: :ok
  def close(nil), do: :ok

  def close(contexts) do
    :zlib.close(contexts.inflate)
    if is_reference(contexts.deflate), do: :zlib.close(contexts.deflate)
    :ok
  end
end
