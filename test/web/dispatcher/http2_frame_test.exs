defmodule Web.Dispatcher.HTTP.HTTP2.FrameTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Bitwise

  alias Web.Dispatcher.HTTP.HTTP2.Frame

  # The frame module of Mint is the reference of the differential tests.
  require Mint.HTTP2.Frame, as: Reference

  @max 16_384
  @codes ~w(no_error protocol_error internal_error flow_control_error settings_timeout
            stream_closed frame_size_error refused_stream cancel compression_error
            connect_error enhance_your_calm inadequate_security http_1_1_required)a

  defp bytes(frame), do: frame |> Frame.encode() |> IO.iodata_to_binary()

  defp header(length, type, flags, stream), do: <<length::24, type, flags, 0::1, stream::31>>

  defp raw(type, flags, stream, payload),
    do: header(byte_size(payload), type, flags, stream) <> payload

  defp decode_all(data, acc \\ []) do
    case Frame.decode(data, @max) do
      {:ok, frame, rest} -> decode_all(rest, [frame | acc])
      :more -> {Enum.reverse(acc), data}
    end
  end

  # ---------------------------------------------------------------------------
  # Generators
  # ---------------------------------------------------------------------------

  defp stream, do: integer(1..0x7FFFFFFF)
  defp payload, do: binary(max_length: 300)
  defp padding, do: one_of([constant(nil), integer(0..255)])

  defp priority,
    do: tuple({boolean(), integer(0..0x7FFFFFFF), integer(1..256)})

  defp code do
    one_of([member_of(@codes), tuple({constant(:custom_error), integer(14..0xFFFFFFFF)})])
  end

  defp parameter do
    one_of([
      tuple({constant(:header_table_size), integer(0..0xFFFFFFFF)}),
      tuple({constant(:enable_push), boolean()}),
      tuple({constant(:max_concurrent_streams), integer(0..0xFFFFFFFF)}),
      tuple({constant(:initial_window_size), integer(0..0x7FFFFFFF)}),
      tuple({constant(:max_frame_size), integer(16_384..16_777_215)}),
      tuple({constant(:max_header_list_size), integer(0..0xFFFFFFFF)}),
      tuple({constant(:enable_connect_protocol), boolean()}),
      tuple({constant(:no_rfc7540_priorities), boolean()}),
      tuple({member_of([0, 7, 10, 0xFFFF]), integer(0..0xFFFFFFFF)})
    ])
  end

  defp frame(:data), do: tuple({constant(:data), stream(), payload(), boolean(), padding()})

  defp frame(:headers) do
    tuple(
      {constant(:headers), stream(), payload(), boolean(), boolean(),
       one_of([constant(nil), priority()]), padding()}
    )
  end

  defp frame(:priority), do: tuple({constant(:priority), stream(), priority()})
  defp frame(:rst_stream), do: tuple({constant(:rst_stream), stream(), code()})

  defp frame(:settings),
    do: one_of([tuple({constant(:settings), list_of(parameter())}), constant(:settings_ack)])

  defp frame(:push_promise) do
    tuple({constant(:push_promise), stream(), stream(), payload(), boolean(), padding()})
  end

  defp frame(:ping), do: tuple({constant(:ping), boolean(), binary(length: 8)})

  defp frame(:goaway),
    do: tuple({constant(:goaway), integer(0..0x7FFFFFFF), code(), payload()})

  defp frame(:window_update) do
    tuple({constant(:window_update), integer(0..0x7FFFFFFF), integer(1..0x7FFFFFFF)})
  end

  defp frame(:continuation), do: tuple({constant(:continuation), stream(), payload(), boolean()})

  defp frame(:unknown) do
    tuple(
      {constant(:unknown), integer(10..255), integer(0..255), integer(0..0x7FFFFFFF), payload()}
    )
  end

  @types ~w(data headers priority rst_stream settings push_promise ping goaway window_update
            continuation unknown)a

  defp frame, do: @types |> Enum.map(&frame/1) |> one_of()

  # ---------------------------------------------------------------------------
  # The bytes of each frame type
  # ---------------------------------------------------------------------------

  describe "the bytes of a frame" do
    test "DATA, with and without padding" do
      assert bytes({:data, 1, "hello", false, nil}) == <<0, 0, 5, 0, 0, 0, 0, 0, 1, "hello">>
      assert bytes({:data, 3, "hi", true, nil}) == <<0, 0, 2, 0, 0x1, 0, 0, 0, 3, "hi">>

      assert bytes({:data, 1, "hello", true, 3}) ==
               <<0, 0, 9, 0, 0x9, 0, 0, 0, 1, 3, "hello", 0, 0, 0>>

      assert bytes({:data, 1, ["he", ["l", "lo"]], false, nil}) ==
               <<0, 0, 5, 0, 0, 0, 0, 0, 1, "hello">>
    end

    test "HEADERS, with each flag" do
      assert bytes({:headers, 1, "block", false, false, nil, nil}) ==
               <<0, 0, 5, 1, 0, 0, 0, 0, 1, "block">>

      assert bytes({:headers, 1, "block", true, false, nil, nil}) ==
               <<0, 0, 5, 1, 0x1, 0, 0, 0, 1, "block">>

      assert bytes({:headers, 1, "block", false, true, nil, nil}) ==
               <<0, 0, 5, 1, 0x4, 0, 0, 0, 1, "block">>

      # The padding is before the priority, and the weight on the wire is
      # the weight minus 1.
      assert bytes({:headers, 5, "block", true, true, {true, 3, 256}, 2}) ==
               <<0, 0, 13, 1, 0x2D, 0, 0, 0, 5, 2, 0x80, 0, 0, 3, 255, "block", 0, 0>>

      assert bytes({:headers, 5, "block", false, false, {false, 7, 1}, nil}) ==
               <<0, 0, 10, 1, 0x20, 0, 0, 0, 5, 0, 0, 0, 7, 0, "block">>
    end

    test "PRIORITY" do
      assert bytes({:priority, 9, {true, 1, 16}}) ==
               <<0, 0, 5, 2, 0, 0, 0, 0, 9, 0x80, 0, 0, 1, 15>>
    end

    test "RST_STREAM, with each error code of section 7" do
      for {code, number} <- Enum.with_index(@codes) do
        assert bytes({:rst_stream, 1, code}) == <<0, 0, 4, 3, 0, 0, 0, 0, 1, number::32>>
      end

      assert bytes({:rst_stream, 1, {:custom_error, 0xABCD}}) ==
               <<0, 0, 4, 3, 0, 0, 0, 0, 1, 0xABCD::32>>
    end

    test "SETTINGS, with each parameter of section 6.5.2" do
      assert bytes({:settings, []}) == <<0, 0, 0, 4, 0, 0, 0, 0, 0>>
      assert bytes(:settings_ack) == <<0, 0, 0, 4, 1, 0, 0, 0, 0>>

      assert bytes(
               {:settings,
                [
                  header_table_size: 4_096,
                  enable_push: false,
                  max_concurrent_streams: 100,
                  initial_window_size: 65_535,
                  max_frame_size: 16_384,
                  max_header_list_size: 8_000,
                  enable_connect_protocol: true,
                  no_rfc7540_priorities: true
                ] ++ [{0xFF, 7}]}
             ) ==
               <<0, 0, 54, 4, 0, 0, 0, 0, 0>> <>
                 <<1::16, 4_096::32, 2::16, 0::32, 3::16, 100::32, 4::16, 65_535::32>> <>
                 <<5::16, 16_384::32, 6::16, 8_000::32, 8::16, 1::32, 9::16, 1::32>> <>
                 <<0xFF::16, 7::32>>

      assert bytes({:settings, [no_rfc7540_priorities: false]}) ==
               <<0, 0, 6, 4, 0, 0, 0, 0, 0, 9::16, 0::32>>

      assert bytes({:settings, [enable_push: true]}) ==
               <<0, 0, 6, 4, 0, 0, 0, 0, 0, 2::16, 1::32>>
    end

    test "PUSH_PROMISE" do
      assert bytes({:push_promise, 1, 2, "block", true, nil}) ==
               <<0, 0, 9, 5, 0x4, 0, 0, 0, 1, 0, 0, 0, 2, "block">>

      assert bytes({:push_promise, 1, 2, "block", false, 1}) ==
               <<0, 0, 11, 5, 0x8, 0, 0, 0, 1, 1, 0, 0, 0, 2, "block", 0>>
    end

    test "PING" do
      assert bytes({:ping, false, "12345678"}) == <<0, 0, 8, 6, 0, 0, 0, 0, 0, "12345678">>
      assert bytes({:ping, true, "12345678"}) == <<0, 0, 8, 6, 1, 0, 0, 0, 0, "12345678">>
    end

    test "GOAWAY" do
      assert bytes({:goaway, 7, :enhance_your_calm, "slow"}) ==
               <<0, 0, 12, 7, 0, 0, 0, 0, 0, 0, 0, 0, 7, 0, 0, 0, 11, "slow">>
    end

    test "WINDOW_UPDATE" do
      assert bytes({:window_update, 0, 0x7FFFFFFF}) ==
               <<0, 0, 4, 8, 0, 0, 0, 0, 0, 0x7F, 0xFF, 0xFF, 0xFF>>

      assert bytes({:window_update, 5, 1}) == <<0, 0, 4, 8, 0, 0, 0, 0, 5, 0, 0, 0, 1>>
    end

    test "CONTINUATION" do
      assert bytes({:continuation, 1, "more", false}) == <<0, 0, 4, 9, 0, 0, 0, 0, 1, "more">>
      assert bytes({:continuation, 1, "more", true}) == <<0, 0, 4, 9, 4, 0, 0, 0, 1, "more">>
    end

    test "a frame of a type that the module does not know" do
      assert bytes({:unknown, 0xFA, 0x55, 9, "data"}) ==
               <<0, 0, 4, 0xFA, 0x55, 0, 0, 0, 9, "data">>
    end
  end

  # ---------------------------------------------------------------------------
  # Round trips
  # ---------------------------------------------------------------------------

  describe "a frame that is encoded and decoded" do
    for type <- @types do
      property "does not change: #{type}" do
        check all(
                frame <- frame(unquote(type)),
                rest <- binary(max_length: 20)
              ) do
          assert Frame.decode(bytes(frame) <> rest, @max) == {:ok, frame, rest}
        end
      end
    end

    property "does not change with a reserved bit, and with flags that the type does not have" do
      # Section 4.1: a recipient ignores the reserved bit of the stream
      # identifier, and the flags that a frame type does not define.
      defined = %{
        data: 0x09,
        headers: 0x2D,
        priority: 0,
        rst_stream: 0,
        settings: 0x01,
        push_promise: 0x0C,
        ping: 0x01,
        goaway: 0,
        window_update: 0,
        continuation: 0x04
      }

      check all(
              type <- member_of(Map.keys(defined)),
              frame <- frame(type),
              extra <- integer(0..255)
            ) do
        <<length::24, number, flags, _::1, stream::31, payload::binary>> = bytes(frame)
        flags = flags ||| (extra &&& bnot(defined[type]) &&& 0xFF)
        changed = <<length::24, number, flags, 1::1, stream::31, payload::binary>>
        assert Frame.decode(changed, @max) == {:ok, frame, ""}
      end
    end

    property "is the same for each split of the bytes" do
      check all(
              frames <- list_of(frame(), max_length: 8),
              cuts <- list_of(integer(1..40), max_length: 30)
            ) do
        data = frames |> Enum.map(&bytes/1) |> IO.iodata_to_binary()

        {decoded, buffer, rest} =
          Enum.reduce(cuts, {[], "", data}, fn cut, {decoded, buffer, rest} ->
            cut = min(cut, byte_size(rest))
            {part, rest} = :erlang.split_binary(rest, cut)
            {more, buffer} = decode_all(buffer <> part)
            {decoded ++ more, buffer, rest}
          end)

        {more, buffer} = decode_all(buffer <> rest)
        assert decoded ++ more == frames
        assert buffer == ""
      end
    end

    test "is not complete before its last byte" do
      frames = [
        {:data, 1, "hello", true, 2},
        {:headers, 1, "block", true, true, {false, 0, 16}, 1},
        {:priority, 1, {false, 0, 16}},
        {:rst_stream, 1, :cancel},
        {:settings, [initial_window_size: 100, max_frame_size: 20_000]},
        :settings_ack,
        {:push_promise, 1, 2, "block", true, nil},
        {:ping, false, "12345678"},
        {:goaway, 1, :no_error, "bye"},
        {:window_update, 1, 10},
        {:continuation, 1, "more", true},
        {:unknown, 99, 0, 1, "data"}
      ]

      for frame <- frames do
        data = bytes(frame)

        for size <- 0..(byte_size(data) - 1) do
          assert Frame.decode(binary_part(data, 0, size), @max) == :more
        end

        assert Frame.decode(data, @max) == {:ok, frame, ""}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The reference
  # ---------------------------------------------------------------------------

  describe "the frame module of Mint" do
    property "decodes the frames of the library to the same content" do
      check all(frame <- frame()) do
        assert {:ok, reference, ""} = Reference.decode_next(bytes(frame), @max)
        assert same?(frame, reference)
      end
    end

    property "encodes frames that the library decodes to the same content" do
      check all(frame <- filter(frame(), &reference?/1)) do
        data = frame |> to_reference() |> Reference.encode() |> IO.iodata_to_binary()
        assert Frame.decode(data, @max) == {:ok, frame, ""}
      end
    end
  end

  defp flag?(flags, flag), do: (flags &&& flag) == flag

  defp same?({:data, stream, data, end_stream?, padding}, reference) do
    Reference.data(stream_id: ^stream, flags: flags, data: ^data, padding: padded) = reference
    flag?(flags, 0x1) == end_stream? and padding == (padded && byte_size(padded))
  end

  defp same?({:headers, stream, fragment, end_stream?, end_headers?, priority, padding}, frame) do
    Reference.headers(
      stream_id: ^stream,
      flags: flags,
      hbf: ^fragment,
      padding: padded,
      exclusive?: exclusive?,
      stream_dependency: dependency,
      weight: weight
    ) = frame

    flag?(flags, 0x1) == end_stream? and flag?(flags, 0x4) == end_headers? and
      padding == (padded && byte_size(padded)) and
      priority == (dependency && {exclusive?, dependency, weight})
  end

  defp same?({:priority, stream, {exclusive?, dependency, weight}}, reference) do
    reference ==
      Reference.priority(
        stream_id: stream,
        exclusive?: exclusive?,
        stream_dependency: dependency,
        weight: weight
      )
  end

  defp same?({:rst_stream, stream, code}, reference),
    do: reference == Reference.rst_stream(stream_id: stream, error_code: code)

  defp same?({:settings, parameters}, reference) do
    # Mint does not keep a parameter that it does not know.
    known = Enum.reject(parameters, &unknown_to_reference?/1)
    reference == Reference.settings(params: known)
  end

  defp same?(:settings_ack, reference),
    do: reference == Reference.settings(flags: 0x1, params: [])

  defp same?({:push_promise, stream, promised, fragment, end_headers?, padding}, reference) do
    Reference.push_promise(
      stream_id: ^stream,
      flags: flags,
      promised_stream_id: ^promised,
      hbf: ^fragment,
      padding: padded
    ) = reference

    flag?(flags, 0x4) == end_headers? and padding == (padded && byte_size(padded))
  end

  defp same?({:ping, ack?, opaque}, reference) do
    Reference.ping(flags: flags, opaque_data: ^opaque) = reference
    flag?(flags, 0x1) == ack?
  end

  defp same?({:goaway, last_stream, code, debug}, reference) do
    reference ==
      Reference.goaway(last_stream_id: last_stream, error_code: code, debug_data: debug)
  end

  defp same?({:window_update, stream, increment}, reference) do
    reference == Reference.window_update(stream_id: stream, window_size_increment: increment)
  end

  defp same?({:continuation, stream, fragment, end_headers?}, reference) do
    Reference.continuation(stream_id: ^stream, flags: flags, hbf: ^fragment) = reference
    flag?(flags, 0x4) == end_headers?
  end

  defp same?({:unknown, _type, _flags, _stream, _payload}, reference),
    do: reference == Reference.unknown()

  defp flags(pairs), do: for({true, flag} <- pairs, reduce: 0, do: (acc -> acc ||| flag))

  defp zeros(nil), do: nil
  defp zeros(padding), do: <<0::size(padding * 8)>>

  defp to_reference({:data, stream, data, end_stream?, padding}) do
    Reference.data(
      stream_id: stream,
      flags: flags([{end_stream?, 0x1}, {padding != nil, 0x8}]),
      data: data,
      padding: zeros(padding)
    )
  end

  defp to_reference({:headers, stream, fragment, end_stream?, end_headers?, priority, padding}) do
    {exclusive?, dependency, weight} = priority || {nil, nil, nil}

    Reference.headers(
      stream_id: stream,
      flags:
        flags([
          {end_stream?, 0x1},
          {end_headers?, 0x4},
          {padding != nil, 0x8},
          {priority != nil, 0x20}
        ]),
      hbf: fragment,
      padding: zeros(padding),
      exclusive?: exclusive?,
      stream_dependency: dependency,
      weight: weight
    )
  end

  defp to_reference({:priority, stream, {exclusive?, dependency, weight}}) do
    Reference.priority(
      stream_id: stream,
      exclusive?: exclusive?,
      stream_dependency: dependency,
      weight: weight
    )
  end

  defp to_reference({:rst_stream, stream, code}),
    do: Reference.rst_stream(stream_id: stream, error_code: code)

  defp to_reference({:settings, parameters}), do: Reference.settings(params: parameters)

  defp to_reference(:settings_ack), do: Reference.settings(flags: 0x1, params: [])

  defp to_reference({:push_promise, stream, promised, fragment, end_headers?, padding}) do
    Reference.push_promise(
      stream_id: stream,
      flags: flags([{end_headers?, 0x4}, {padding != nil, 0x8}]),
      promised_stream_id: promised,
      hbf: fragment,
      padding: zeros(padding)
    )
  end

  defp to_reference({:ping, ack?, opaque}),
    do: Reference.ping(flags: flags([{ack?, 0x1}]), opaque_data: opaque)

  defp to_reference({:goaway, last_stream, code, debug}),
    do: Reference.goaway(last_stream_id: last_stream, error_code: code, debug_data: debug)

  defp to_reference({:window_update, stream, increment}),
    do: Reference.window_update(stream_id: stream, window_size_increment: increment)

  defp to_reference({:continuation, stream, fragment, end_headers?}),
    do:
      Reference.continuation(
        stream_id: stream,
        flags: flags([{end_headers?, 0x4}]),
        hbf: fragment
      )

  # Mint cannot encode a parameter of SETTINGS or a frame type that it
  # does not know.
  defp reference?({:unknown, _type, _flags, _stream, _payload}), do: false

  defp reference?({:settings, parameters}),
    do: not Enum.any?(parameters, &unknown_to_reference?/1)

  defp reference?(_frame), do: true

  # Mint 1.11 does not know SETTINGS_NO_RFC7540_PRIORITIES (RFC 9218).
  defp unknown_to_reference?({name, _value}),
    do: is_integer(name) or name == :no_rfc7540_priorities

  # ---------------------------------------------------------------------------
  # The flow control size of a DATA frame
  # ---------------------------------------------------------------------------

  describe "the flow control size of a DATA frame" do
    test "is the size of the data for a frame without padding" do
      assert Frame.flow_size("", nil) == 0
      assert Frame.flow_size("hello", nil) == 5
    end

    test "has the padding and the length byte of the padding" do
      assert Frame.flow_size("hello", 0) == 6
      assert Frame.flow_size("hello", 10) == 16
      assert Frame.flow_size("", 255) == 256
    end

    property "is the size of the payload of the frame" do
      check all({:data, _stream, data, _end_stream?, padding} = frame <- frame(:data)) do
        <<length::24, _rest::binary>> = bytes(frame)
        assert Frame.flow_size(data, padding) == length
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The errors of section 4.2 and section 6
  # ---------------------------------------------------------------------------

  defp connection_error(data, code, max \\ @max) do
    assert {:error, {:connection, ^code, text}} = Frame.decode(data, max)
    assert is_binary(text)
    text
  end

  defp stream_error(data, stream, code) do
    assert {:error, {:stream, ^stream, ^code, text}, rest} = Frame.decode(data, @max)
    assert is_binary(text)
    rest
  end

  describe "the size of a frame (section 4.2)" do
    test "a frame above the limit is a connection error when its header comes" do
      for type <- 0..12 do
        text = connection_error(header(@max + 1, type, 0, 1), :frame_size_error)
        assert text =~ "16385"
      end

      connection_error(header(20_001, 0, 0, 1), :frame_size_error, 20_000)
    end

    test "a frame of the limit is not an error" do
      assert Frame.decode(header(@max, 0, 0, 1), @max) == :more
      data = :binary.copy("a", @max)

      assert Frame.decode(header(@max, 0, 0, 1) <> data, @max) ==
               {:ok, {:data, 1, data, false, nil}, ""}

      assert Frame.decode(header(20_000, 0, 0, 1), 20_000) == :more
    end
  end

  describe "DATA (section 6.1)" do
    test "the stream identifier 0 is a connection error" do
      connection_error(raw(0, 0, 0, "data"), :protocol_error)
    end

    test "a padding that is all of the payload after its length byte is valid" do
      assert Frame.decode(raw(0, 0x8, 1, <<3, 0, 0, 0>>), @max) ==
               {:ok, {:data, 1, "", false, 3}, ""}

      assert Frame.decode(raw(0, 0x8, 1, <<0>>), @max) == {:ok, {:data, 1, "", false, 0}, ""}
    end

    test "a padding that is as long as the payload, or longer, is a connection error" do
      connection_error(raw(0, 0x8, 1, <<4, 0, 0, 0>>), :protocol_error)
      connection_error(raw(0, 0x8, 1, <<5, "abcd">>), :protocol_error)
      connection_error(raw(0, 0x8, 1, <<255>>), :protocol_error)
    end

    test "a frame with the flag PADDED and no payload is a connection error" do
      connection_error(raw(0, 0x8, 1, ""), :frame_size_error)
    end
  end

  describe "HEADERS (section 6.2)" do
    test "the stream identifier 0 is a connection error" do
      connection_error(raw(1, 0x4, 0, "block"), :protocol_error)
    end

    test "a padding that is longer than the rest of the payload is a connection error" do
      connection_error(raw(1, 0xC, 1, <<6, "block">>), :protocol_error)
      connection_error(raw(1, 0x8, 1, ""), :frame_size_error)

      assert Frame.decode(raw(1, 0xC, 1, <<5, 0, 0, 0, 0, 0>>), @max) ==
               {:ok, {:headers, 1, "", false, true, nil, 5}, ""}
    end

    test "a frame with the flag PRIORITY and less than 5 bytes is a connection error" do
      connection_error(raw(1, 0x24, 1, <<0, 0, 0, 1>>), :frame_size_error)
      # The padding is not a part of the 5 bytes.
      connection_error(raw(1, 0x2C, 1, <<2, 0, 0, 0, 1, 0, 0>>), :frame_size_error)

      assert Frame.decode(raw(1, 0x24, 1, <<0, 0, 0, 1, 9>>), @max) ==
               {:ok, {:headers, 1, "", false, true, {false, 1, 10}, nil}, ""}
    end
  end

  describe "PRIORITY (section 6.3)" do
    test "the stream identifier 0 is a connection error" do
      connection_error(raw(2, 0, 0, <<0, 0, 0, 1, 15>>), :protocol_error)
    end

    test "a frame that does not have 5 bytes is a stream error, and the next bytes stay" do
      for payload <- ["", <<0, 0, 0, 1>>, <<0, 0, 0, 1, 15, 0>>] do
        assert stream_error(raw(2, 0, 7, payload) <> "next", 7, :frame_size_error) == "next"
      end
    end
  end

  describe "RST_STREAM (section 6.4)" do
    test "the stream identifier 0 is a connection error" do
      connection_error(raw(3, 0, 0, <<8::32>>), :protocol_error)
    end

    test "a frame that does not have 4 bytes is a connection error" do
      for payload <- ["", <<0, 0, 8>>, <<0, 0, 0, 8, 0>>] do
        connection_error(raw(3, 0, 1, payload), :frame_size_error)
      end
    end

    test "a code that section 7 does not have stays a number" do
      assert Frame.decode(raw(3, 0, 1, <<14::32>>), @max) ==
               {:ok, {:rst_stream, 1, {:custom_error, 14}}, ""}

      assert Frame.decode(raw(3, 0, 1, <<13::32>>), @max) ==
               {:ok, {:rst_stream, 1, :http_1_1_required}, ""}
    end
  end

  describe "SETTINGS (section 6.5)" do
    test "a stream identifier that is not 0 is a connection error" do
      connection_error(raw(4, 0, 1, ""), :protocol_error)
      connection_error(raw(4, 1, 1, ""), :protocol_error)
    end

    test "a frame with the flag ACK and a payload is a connection error" do
      connection_error(raw(4, 1, 0, <<3::16, 100::32>>), :frame_size_error)
    end

    test "a size that is not a multiple of 6 is a connection error" do
      for size <- [1, 5, 7, 11] do
        connection_error(raw(4, 0, 0, :binary.copy(<<0>>, size)), :frame_size_error)
      end
    end

    test "SETTINGS_ENABLE_PUSH with a value that is not 0 or 1 is a connection error" do
      connection_error(raw(4, 0, 0, <<2::16, 2::32>>), :protocol_error)

      assert {:ok, {:settings, [enable_push: true]}, ""} =
               Frame.decode(raw(4, 0, 0, <<2::16, 1::32>>), @max)
    end

    test "SETTINGS_INITIAL_WINDOW_SIZE above 2^31-1 is a connection error of flow control" do
      connection_error(raw(4, 0, 0, <<4::16, 0x80000000::32>>), :flow_control_error)

      assert Frame.decode(raw(4, 0, 0, <<4::16, 0x7FFFFFFF::32>>), @max) ==
               {:ok, {:settings, [initial_window_size: 0x7FFFFFFF]}, ""}
    end

    test "SETTINGS_MAX_FRAME_SIZE out of its range is a connection error" do
      connection_error(raw(4, 0, 0, <<5::16, 16_383::32>>), :protocol_error)
      connection_error(raw(4, 0, 0, <<5::16, 16_777_216::32>>), :protocol_error)

      assert Frame.decode(raw(4, 0, 0, <<5::16, 16_384::32, 5::16, 16_777_215::32>>), @max) ==
               {:ok, {:settings, [max_frame_size: 16_384, max_frame_size: 16_777_215]}, ""}
    end

    test "SETTINGS_ENABLE_CONNECT_PROTOCOL with a value that is not 0 or 1 is a connection error" do
      connection_error(raw(4, 0, 0, <<8::16, 2::32>>), :protocol_error)
    end

    test "SETTINGS_NO_RFC7540_PRIORITIES is 0 or 1 (RFC 9218, section 2.1)" do
      assert Frame.decode(raw(4, 0, 0, <<9::16, 1::32, 9::16, 0::32>>), @max) ==
               {:ok, {:settings, [no_rfc7540_priorities: true, no_rfc7540_priorities: false]}, ""}

      for value <- [2, 0x7FFFFFFF, 0xFFFFFFFF] do
        connection_error(raw(4, 0, 0, <<9::16, value::32>>), :protocol_error)
        connection_error(raw(4, 0, 0, <<3::16, 100::32, 9::16, value::32>>), :protocol_error)
      end
    end

    test "an error in a later parameter is an error of the frame" do
      connection_error(raw(4, 0, 0, <<3::16, 100::32, 2::16, 7::32>>), :protocol_error)
    end

    test "a parameter that the module does not know keeps its number" do
      assert Frame.decode(raw(4, 0, 0, <<0x99::16, 5::32, 3::16, 1::32>>), @max) ==
               {:ok, {:settings, [{0x99, 5}, {:max_concurrent_streams, 1}]}, ""}
    end
  end

  describe "PUSH_PROMISE (section 6.6)" do
    test "the stream identifier 0 is a connection error" do
      connection_error(raw(5, 0x4, 0, <<0, 0, 0, 2, "block">>), :protocol_error)
    end

    test "a frame with no promised stream identifier is a connection error" do
      connection_error(raw(5, 0x4, 1, <<0, 0, 2>>), :frame_size_error)
      connection_error(raw(5, 0xC, 1, <<1, 0, 0, 2, 0>>), :frame_size_error)
    end

    test "a padding that is longer than the rest of the payload is a connection error" do
      connection_error(raw(5, 0xC, 1, <<5, 0, 0, 0, 2>>), :protocol_error)
      connection_error(raw(5, 0xC, 1, ""), :frame_size_error)
    end

    test "the reserved bit of the promised stream has no effect" do
      assert Frame.decode(raw(5, 0x4, 1, <<0x80, 0, 0, 2, "block">>), @max) ==
               {:ok, {:push_promise, 1, 2, "block", true, nil}, ""}
    end
  end

  describe "PING (section 6.7)" do
    test "a stream identifier that is not 0 is a connection error" do
      connection_error(raw(6, 0, 1, "12345678"), :protocol_error)
    end

    test "a frame that does not have 8 bytes is a connection error" do
      for payload <- ["", "1234567", "123456789"] do
        connection_error(raw(6, 0, 0, payload), :frame_size_error)
      end
    end
  end

  describe "GOAWAY (section 6.8)" do
    test "a stream identifier that is not 0 is a connection error" do
      connection_error(raw(7, 0, 1, <<0::32, 0::32>>), :protocol_error)
    end

    test "a frame with less than 8 bytes is a connection error" do
      connection_error(raw(7, 0, 0, <<0::32, 0::24>>), :frame_size_error)
      connection_error(raw(7, 0, 0, ""), :frame_size_error)
    end

    test "the debug data is a copy, and the reserved bit has no effect" do
      # The runtime system copies a part of 64 bytes or less itself. Thus
      # the debug data is longer.
      debug = :binary.copy("d", 100)
      data = raw(7, 0, 0, <<0x80, 0, 0, 5, 2::32, debug::binary>>) <> :binary.copy("x", 10_000)

      assert {:ok, {:goaway, 5, :internal_error, ^debug = debug}, _rest} =
               Frame.decode(data, @max)

      assert :binary.referenced_byte_size(debug) == 100
    end
  end

  describe "WINDOW_UPDATE (section 6.9)" do
    test "a frame that does not have 4 bytes is a connection error" do
      for stream <- [0, 1], payload <- ["", <<0, 0, 1>>, <<0, 0, 0, 1, 0>>] do
        connection_error(raw(8, 0, stream, payload), :frame_size_error)
      end
    end

    test "an increment of 0 for the connection is a connection error" do
      connection_error(raw(8, 0, 0, <<0::32>>), :protocol_error)
      # The reserved bit is not a part of the increment.
      connection_error(raw(8, 0, 0, <<0x80, 0, 0, 0>>), :protocol_error)
    end

    test "an increment of 0 for a stream is a stream error, and the next bytes stay" do
      assert stream_error(raw(8, 0, 5, <<0::32>>) <> "next", 5, :protocol_error) == "next"
      assert stream_error(raw(8, 0, 5, <<0x80, 0, 0, 0>>), 5, :protocol_error) == ""
    end

    test "the reserved bit has no effect" do
      assert Frame.decode(raw(8, 0, 5, <<0x80, 0, 0, 9>>), @max) ==
               {:ok, {:window_update, 5, 9}, ""}
    end
  end

  describe "CONTINUATION (section 6.10)" do
    test "the stream identifier 0 is a connection error" do
      connection_error(raw(9, 0x4, 0, "more"), :protocol_error)
    end
  end

  describe "a frame of a type that the module does not know (section 4.1)" do
    test "is a frame with its payload, on each stream" do
      assert Frame.decode(raw(10, 0xFF, 0, "x") <> "next", @max) ==
               {:ok, {:unknown, 10, 0xFF, 0, "x"}, "next"}

      assert Frame.decode(raw(255, 0, 9, ""), @max) == {:ok, {:unknown, 255, 0, 9, ""}, ""}

      # PRIORITY_UPDATE (RFC 9218, section 7.1): the connection knows which
      # end can send it.
      assert Frame.decode(raw(0x10, 0, 0, <<1::32, "u=1">>), @max) ==
               {:ok, {:unknown, 0x10, 0, 0, <<1::32, "u=1">>}, ""}
    end
  end

  property "random bytes do not make the decoder fail" do
    check all(
            data <- binary(max_length: 64),
            type <- integer(0..10),
            flags <- integer(0..255),
            stream <- integer(0..3)
          ) do
      for input <- [data, raw(type, flags, stream, data)] do
        case Frame.decode(input, @max) do
          {:ok, frame, _rest} ->
            assert is_tuple(frame) or frame == :settings_ack

          :more ->
            :ok

          {:error, {:connection, code, text}} ->
            assert is_atom(code) and is_binary(text)

          {:error, {:stream, id, code, text}, _rest} ->
            assert id > 0 and is_atom(code) and is_binary(text)
        end
      end
    end
  end
end
