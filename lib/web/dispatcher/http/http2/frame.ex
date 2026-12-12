defmodule Web.Dispatcher.HTTP.HTTP2.Frame do
  @moduledoc false

  # The frames of HTTP/2 (RFC 9113, sections 4 and 6): from bytes to
  # frames, and from frames to bytes. The module knows the form of each
  # frame and the rules of section 6 that one frame alone can break. The
  # rules that need the state of a connection or of a stream are in
  # `Web.Dispatcher.HTTP.HTTP2`.
  #
  # ## The frames
  #
  #   * `{:data, stream, data, end_stream?, padding}`
  #   * `{:headers, stream, fragment, end_stream?, end_headers?, priority, padding}`
  #   * `{:priority, stream, priority}`
  #   * `{:rst_stream, stream, code}`
  #   * `{:settings, parameters}` and `:settings_ack`
  #   * `{:push_promise, stream, promised_stream, fragment, end_headers?, padding}`
  #   * `{:ping, ack?, opaque}`
  #   * `{:goaway, last_stream, code, debug}`
  #   * `{:window_update, stream, increment}`
  #   * `{:continuation, stream, fragment, end_headers?}`
  #   * `{:unknown, type, flags, stream, payload}`
  #
  # `padding` is `nil` for a frame without the flag PADDED, or the number
  # of the padding bytes: the padding of a DATA frame, and its length
  # byte, count for the flow control (section 6.1). `priority` is `nil`,
  # or `{exclusive?, dependency, weight}` with a weight from 1 to 256.
  #
  # A `code` is an atom for the error codes of section 7, and
  # `{:custom_error, integer}` for each other code. A parameter of
  # SETTINGS is `{name, value}` with the names of section 6.5.2 as atoms,
  # and `{integer, value}` for an identifier that the module does not
  # know: section 6.5.2 says that a recipient ignores it. The module knows
  # two more parameters: SETTINGS_ENABLE_CONNECT_PROTOCOL (RFC 8441) and
  # SETTINGS_NO_RFC7540_PRIORITIES (RFC 9218, section 2.1).
  #
  # ## The errors
  #
  # `decode/2` gives `{:error, {:connection, code, text}}` for an error
  # that ends the connection (section 5.4.1), and
  # `{:error, {:stream, stream, code, text}, rest}` for an error of one
  # stream (section 5.4.2): the bytes after the frame stay valid.
  #
  # A frame that is larger than the limit of the recipient is an error
  # when its 9 bytes of header come: the decoder does not wait for the
  # payload. Section 4.2 permits a stream error for some frame types. The
  # module always gives a connection error, which section 5.4 permits.

  import Bitwise

  @type stream :: non_neg_integer()
  @type code :: atom() | {:custom_error, non_neg_integer()}
  @type priority :: nil | {boolean(), stream(), 1..256}
  @type padding :: nil | 0..255
  @type parameter :: {atom() | non_neg_integer(), non_neg_integer() | boolean()}

  @type t ::
          {:data, stream(), iodata(), boolean(), padding()}
          | {:headers, stream(), iodata(), boolean(), boolean(), priority(), padding()}
          | {:priority, stream(), priority()}
          | {:rst_stream, stream(), code()}
          | {:settings, [parameter()]}
          | :settings_ack
          | {:push_promise, stream(), stream(), iodata(), boolean(), padding()}
          | {:ping, boolean(), <<_::64>>}
          | {:goaway, stream(), code(), iodata()}
          | {:window_update, stream(), pos_integer()}
          | {:continuation, stream(), iodata(), boolean()}
          | {:unknown, byte(), byte(), stream(), iodata()}

  @type error ::
          {:error, {:connection, code(), String.t()}}
          | {:error, {:stream, stream(), code(), String.t()}, binary()}

  # The frame types (section 6).
  @data 0x0
  @headers 0x1
  @priority 0x2
  @rst_stream 0x3
  @settings 0x4
  @push_promise 0x5
  @ping 0x6
  @goaway 0x7
  @window_update 0x8
  @continuation 0x9

  # The flags. ACK and END_STREAM have the same bit.
  @ack 0x1
  @end_stream 0x1
  @end_headers 0x4
  @padded 0x8
  @with_priority 0x20

  @max_window 0x7FFFFFFF
  @min_frame_size 16_384
  @max_frame_size 16_777_215

  # The error codes (section 7).
  @codes [
    no_error: 0x0,
    protocol_error: 0x1,
    internal_error: 0x2,
    flow_control_error: 0x3,
    settings_timeout: 0x4,
    stream_closed: 0x5,
    frame_size_error: 0x6,
    refused_stream: 0x7,
    cancel: 0x8,
    compression_error: 0x9,
    connect_error: 0xA,
    enhance_your_calm: 0xB,
    inadequate_security: 0xC,
    http_1_1_required: 0xD
  ]

  # The parameters of SETTINGS (section 6.5.2, RFC 8441 for 0x8, and
  # RFC 9218 for 0x9).
  @parameters [
    header_table_size: 0x1,
    enable_push: 0x2,
    max_concurrent_streams: 0x3,
    initial_window_size: 0x4,
    max_frame_size: 0x5,
    max_header_list_size: 0x6,
    enable_connect_protocol: 0x8,
    no_rfc7540_priorities: 0x9
  ]

  @doc """
  Reads the first frame of `data`.

  `max_frame_size` is the largest payload that the recipient permits: its
  SETTINGS_MAX_FRAME_SIZE. The result is `:more` when the bytes of the
  frame are not complete.
  """
  @spec decode(binary(), pos_integer()) :: {:ok, t(), binary()} | :more | error()
  def decode(<<length::24, _type, _flags, _::1, _stream::31, _rest::binary>>, max_frame_size)
      when length > max_frame_size do
    connection(:frame_size_error, "a frame of #{length} bytes is above the limit")
  end

  def decode(
        <<length::24, type, flags, _::1, stream::31, payload::binary-size(length), rest::binary>>,
        _max_frame_size
      ) do
    case frame(type, flags, stream, payload) do
      {:stream, stream, code, text} -> {:error, {:stream, stream, code, text}, rest}
      {:error, _reason} = error -> error
      frame -> {:ok, frame, rest}
    end
  end

  def decode(data, _max_frame_size) when is_binary(data), do: :more

  @doc """
  Gives the bytes of a frame.

  The function does not split a frame: the caller gives a payload that is
  not above the limit of the peer.
  """
  @spec encode(t()) :: iodata()
  def encode({:data, stream, data, end_stream?, padding}) do
    {flags, payload} = pad(flag(end_stream?, @end_stream), data, padding)
    pack(@data, flags, stream, payload)
  end

  def encode({:headers, stream, fragment, end_stream?, end_headers?, priority, padding}) do
    flags = flag(end_stream?, @end_stream) ||| flag(end_headers?, @end_headers)

    {flags, payload} =
      case priority do
        nil -> {flags, fragment}
        priority -> {flags ||| @with_priority, [put_priority(priority), fragment]}
      end

    {flags, payload} = pad(flags, payload, padding)
    pack(@headers, flags, stream, payload)
  end

  def encode({:priority, stream, priority}),
    do: pack(@priority, 0, stream, put_priority(priority))

  def encode({:rst_stream, stream, code}),
    do: pack(@rst_stream, 0, stream, <<code_number(code)::32>>)

  def encode({:settings, parameters}) do
    payload =
      for {name, value} <- parameters, into: <<>> do
        <<parameter_number(name)::16, parameter_value(value)::32>>
      end

    pack(@settings, 0, 0, payload)
  end

  def encode(:settings_ack), do: pack(@settings, @ack, 0, <<>>)

  def encode({:push_promise, stream, promised, fragment, end_headers?, padding}) do
    {flags, payload} =
      pad(flag(end_headers?, @end_headers), [<<0::1, promised::31>>, fragment], padding)

    pack(@push_promise, flags, stream, payload)
  end

  def encode({:ping, ack?, <<_::64>> = opaque}),
    do: pack(@ping, flag(ack?, @ack), 0, opaque)

  def encode({:goaway, last_stream, code, debug}),
    do: pack(@goaway, 0, 0, [<<0::1, last_stream::31, code_number(code)::32>>, debug])

  def encode({:window_update, stream, increment}),
    do: pack(@window_update, 0, stream, <<0::1, increment::31>>)

  def encode({:continuation, stream, fragment, end_headers?}),
    do: pack(@continuation, flag(end_headers?, @end_headers), stream, fragment)

  def encode({:unknown, type, flags, stream, payload}), do: pack(type, flags, stream, payload)

  @doc """
  Gives the number of bytes of a DATA frame that count for the flow
  control: the data, the padding, and the length byte of the padding.
  """
  @spec flow_size(binary(), padding()) :: non_neg_integer()
  def flow_size(data, nil), do: byte_size(data)
  def flow_size(data, padding), do: byte_size(data) + padding + 1

  # ---------------------------------------------------------------------------
  # From bytes to a frame
  # ---------------------------------------------------------------------------

  # Section 6.1.
  defp frame(@data, _flags, 0, _payload), do: no_stream("DATA")

  defp frame(@data, flags, stream, payload) do
    with {:ok, data, padding} <- unpad(flags, payload, "DATA"),
         do: {:data, stream, data, set?(flags, @end_stream), padding}
  end

  # Section 6.2.
  defp frame(@headers, _flags, 0, _payload), do: no_stream("HEADERS")

  defp frame(@headers, flags, stream, payload) do
    with {:ok, payload, padding} <- unpad(flags, payload, "HEADERS"),
         {:ok, priority, fragment} <- take_priority(flags, payload) do
      end_stream? = set?(flags, @end_stream)
      {:headers, stream, fragment, end_stream?, set?(flags, @end_headers), priority, padding}
    end
  end

  # Section 6.3. A PRIORITY frame of a wrong size is a stream error.
  defp frame(@priority, _flags, 0, _payload), do: no_stream("PRIORITY")

  defp frame(@priority, _flags, stream, <<exclusive::1, dependency::31, weight>>),
    do: {:priority, stream, {exclusive == 1, dependency, weight + 1}}

  defp frame(@priority, _flags, stream, _payload),
    do: {:stream, stream, :frame_size_error, "a PRIORITY frame does not have 5 bytes"}

  # Section 6.4.
  defp frame(@rst_stream, _flags, 0, _payload), do: no_stream("RST_STREAM")
  defp frame(@rst_stream, _flags, stream, <<code::32>>), do: {:rst_stream, stream, code(code)}

  defp frame(@rst_stream, _flags, _stream, _payload),
    do: connection(:frame_size_error, "a RST_STREAM frame does not have 4 bytes")

  # Section 6.5.
  defp frame(@settings, flags, 0, payload) when (flags &&& @ack) == @ack do
    if payload == <<>>,
      do: :settings_ack,
      else: connection(:frame_size_error, "a SETTINGS frame with ACK has a payload")
  end

  defp frame(@settings, _flags, 0, payload) when rem(byte_size(payload), 6) == 0,
    do: parameters(payload, [])

  defp frame(@settings, _flags, 0, _payload),
    do: connection(:frame_size_error, "the size of a SETTINGS frame is not a multiple of 6")

  defp frame(@settings, _flags, _stream, _payload), do: with_stream("SETTINGS")

  # Section 6.6.
  defp frame(@push_promise, _flags, 0, _payload), do: no_stream("PUSH_PROMISE")

  defp frame(@push_promise, flags, stream, payload) do
    case unpad(flags, payload, "PUSH_PROMISE") do
      {:ok, <<_::1, promised::31, fragment::binary>>, padding} ->
        {:push_promise, stream, promised, fragment, set?(flags, @end_headers), padding}

      {:ok, _payload, _padding} ->
        connection(:frame_size_error, "a PUSH_PROMISE frame has no promised stream")

      error ->
        error
    end
  end

  # Section 6.7.
  defp frame(@ping, flags, 0, <<opaque::binary-size(8)>>),
    do: {:ping, set?(flags, @ack), opaque}

  defp frame(@ping, _flags, 0, _payload),
    do: connection(:frame_size_error, "a PING frame does not have 8 bytes")

  defp frame(@ping, _flags, _stream, _payload), do: with_stream("PING")

  # Section 6.8. The debug data stays in the state of the connection, thus
  # it is a copy.
  defp frame(@goaway, _flags, 0, <<_::1, last_stream::31, code::32, debug::binary>>),
    do: {:goaway, last_stream, code(code), :binary.copy(debug)}

  defp frame(@goaway, _flags, 0, _payload),
    do: connection(:frame_size_error, "a GOAWAY frame has less than 8 bytes")

  defp frame(@goaway, _flags, _stream, _payload), do: with_stream("GOAWAY")

  # Section 6.9. An increment of 0 is a stream error, and a connection
  # error for the window of the connection.
  defp frame(@window_update, _flags, 0, <<_::1, 0::31>>),
    do: connection(:protocol_error, "a WINDOW_UPDATE frame has an increment of 0")

  defp frame(@window_update, _flags, stream, <<_::1, 0::31>>),
    do: {:stream, stream, :protocol_error, "a WINDOW_UPDATE frame has an increment of 0"}

  defp frame(@window_update, _flags, stream, <<_::1, increment::31>>),
    do: {:window_update, stream, increment}

  defp frame(@window_update, _flags, _stream, _payload),
    do: connection(:frame_size_error, "a WINDOW_UPDATE frame does not have 4 bytes")

  # Section 6.10.
  defp frame(@continuation, _flags, 0, _payload), do: no_stream("CONTINUATION")

  defp frame(@continuation, flags, stream, fragment),
    do: {:continuation, stream, fragment, set?(flags, @end_headers)}

  # Section 4.1: a recipient ignores a frame of a type that it does not
  # know.
  defp frame(type, flags, stream, payload), do: {:unknown, type, flags, stream, payload}

  defp connection(code, text), do: {:error, {:connection, code, text}}

  defp no_stream(type),
    do: connection(:protocol_error, "a #{type} frame has the stream identifier 0")

  defp with_stream(type),
    do: connection(:protocol_error, "a #{type} frame has a stream identifier")

  # Removes the padding. The padding is all of the payload after its
  # length byte at most (sections 6.1, 6.2, and 6.6).
  defp unpad(flags, payload, _type) when (flags &&& @padded) == 0, do: {:ok, payload, nil}

  defp unpad(_flags, <<padding, rest::binary>>, _type) when padding <= byte_size(rest),
    do: {:ok, binary_part(rest, 0, byte_size(rest) - padding), padding}

  defp unpad(_flags, <<_padding, _rest::binary>>, type),
    do: connection(:protocol_error, "the padding of a #{type} frame is longer than the frame")

  defp unpad(_flags, <<>>, type),
    do: connection(:frame_size_error, "a #{type} frame with padding has no length of the padding")

  defp take_priority(flags, payload) when (flags &&& @with_priority) == 0,
    do: {:ok, nil, payload}

  defp take_priority(_flags, <<exclusive::1, dependency::31, weight, fragment::binary>>),
    do: {:ok, {exclusive == 1, dependency, weight + 1}, fragment}

  defp take_priority(_flags, _payload),
    do: connection(:frame_size_error, "a HEADERS frame with a priority has less than 5 bytes")

  # The values that section 6.5.2 does not permit are connection errors.
  defp parameters(<<>>, acc), do: {:settings, Enum.reverse(acc)}

  defp parameters(<<0x2::16, value::32, _rest::binary>>, _acc) when value > 1,
    do: connection(:protocol_error, "SETTINGS_ENABLE_PUSH is #{value}")

  defp parameters(<<0x2::16, value::32, rest::binary>>, acc),
    do: parameters(rest, [{:enable_push, value == 1} | acc])

  defp parameters(<<0x4::16, value::32, _rest::binary>>, _acc) when value > @max_window,
    do: connection(:flow_control_error, "SETTINGS_INITIAL_WINDOW_SIZE is #{value}")

  defp parameters(<<0x5::16, value::32, _rest::binary>>, _acc)
       when value < @min_frame_size or value > @max_frame_size,
       do: connection(:protocol_error, "SETTINGS_MAX_FRAME_SIZE is #{value}")

  defp parameters(<<0x8::16, value::32, _rest::binary>>, _acc) when value > 1,
    do: connection(:protocol_error, "SETTINGS_ENABLE_CONNECT_PROTOCOL is #{value}")

  defp parameters(<<0x8::16, value::32, rest::binary>>, acc),
    do: parameters(rest, [{:enable_connect_protocol, value == 1} | acc])

  # RFC 9218, section 2.1: the value is 0 or 1.
  defp parameters(<<0x9::16, value::32, _rest::binary>>, _acc) when value > 1,
    do: connection(:protocol_error, "SETTINGS_NO_RFC7540_PRIORITIES is #{value}")

  defp parameters(<<0x9::16, value::32, rest::binary>>, acc),
    do: parameters(rest, [{:no_rfc7540_priorities, value == 1} | acc])

  defp parameters(<<number::16, value::32, rest::binary>>, acc),
    do: parameters(rest, [{parameter(number), value} | acc])

  for {name, number} <- @parameters do
    defp parameter(unquote(number)), do: unquote(name)
    defp parameter_number(unquote(name)), do: unquote(number)
  end

  defp parameter(number), do: number
  defp parameter_number(number) when is_integer(number), do: number

  defp parameter_value(true), do: 1
  defp parameter_value(false), do: 0
  defp parameter_value(value) when is_integer(value), do: value

  for {name, number} <- @codes do
    defp code(unquote(number)), do: unquote(name)
    defp code_number(unquote(name)), do: unquote(number)
  end

  defp code(number), do: {:custom_error, number}
  defp code_number({:custom_error, number}), do: number

  defp set?(flags, flag), do: (flags &&& flag) == flag

  # ---------------------------------------------------------------------------
  # From a frame to bytes
  # ---------------------------------------------------------------------------

  defp pack(type, flags, stream, payload),
    do: [<<IO.iodata_length(payload)::24, type, flags, 0::1, stream::31>>, payload]

  defp flag(true, flag), do: flag
  defp flag(false, _flag), do: 0

  defp pad(flags, payload, nil), do: {flags, payload}

  defp pad(flags, payload, padding),
    do: {flags ||| @padded, [padding, payload, <<0::size(padding * 8)>>]}

  defp put_priority({exclusive?, dependency, weight}),
    do: <<flag(exclusive?, 1)::1, dependency::31, weight - 1>>
end
