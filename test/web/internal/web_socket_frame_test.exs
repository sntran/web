defmodule Web.Internal.WebSocket.FrameTest do
  # The frame codec (RFC 6455, section 5), the extension
  # `permessage-deflate` (RFC 7692), and the checks of the handshake
  # (RFC 6455, section 4.1).
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Bitwise

  alias Web.Internal.WebSocket.Deflate
  alias Web.Internal.WebSocket.Frame
  alias Web.Internal.WebSocket.Handshake
  alias Web.TestWebSocketServer, as: Server

  # All the frames of the chunks, or the error.
  defp decode(chunks) do
    chunks
    |> Enum.reduce_while({[], Frame.new()}, fn chunk, {frames, decoder} ->
      case frames(Frame.feed(decoder, chunk), frames) do
        {:error, code} -> {:halt, {:error, code}}
        {frames, decoder} -> {:cont, {frames, decoder}}
      end
    end)
    |> case do
      {:error, code} -> {:error, code}
      {frames, _decoder} -> Enum.reverse(frames)
    end
  end

  defp frames(decoder, acc) do
    case Frame.next(decoder) do
      {:ok, frame, decoder} -> frames(decoder, [frame | acc])
      {:more, decoder} -> {acc, decoder}
      {:error, code} -> {:error, code}
    end
  end

  # The chunks of a binary, cut at the positions.
  defp split(binary, cuts) do
    cuts = cuts |> Enum.map(&rem(&1, byte_size(binary) + 1)) |> Enum.uniq() |> Enum.sort()

    {chunks, last} =
      Enum.reduce(cuts, {[], 0}, fn cut, {chunks, from} ->
        {[binary_part(binary, from, cut - from) | chunks], cut}
      end)

    Enum.reverse([binary_part(binary, last, byte_size(binary) - last) | chunks])
  end

  defp server_frame do
    gen all(
          opcode <- member_of([0x0, 0x1, 0x2]),
          fin <- boolean(),
          payload <- binary(max_length: 300),
          long <- boolean()
        ) do
      options = [fin: fin] ++ if long, do: [length: :long], else: []
      {{fin, false, opcode, payload}, Server.frame(opcode, payload, options)}
    end
  end

  describe "the decoder" do
    property "gives the same frames for each cut of the bytes" do
      check all(
              frames <- list_of(server_frame(), max_length: 6),
              cuts <- list_of(non_negative_integer(), max_length: 8)
            ) do
        bytes = frames |> Enum.map(&elem(&1, 1)) |> IO.iodata_to_binary()
        assert decode(split(bytes, cuts)) == Enum.map(frames, &elem(&1, 0))
      end
    end

    test "decodes the three forms of the length" do
      for size <- [0, 125, 126, 65_535, 65_536] do
        payload = :binary.copy("a", size)
        assert decode([Server.frame(0x2, payload)]) == [{true, false, 0x2, payload}]
      end

      assert decode([Server.frame(0x9, "p")]) == [{true, false, 0x9, "p"}]
      assert decode([Server.frame(0x1, "z", rsv: 4)]) == [{true, true, 0x1, "z"}]
    end

    test "refuses the frames that a server must not send" do
      for bytes <- [
            Server.frame(0x1, "a", mask: <<1, 2, 3, 4>>),
            Server.frame(0x1, "a", rsv: 2),
            Server.frame(0x1, "a", rsv: 1),
            Server.frame(0x3, ""),
            Server.frame(0xB, ""),
            Server.frame(0x9, "", fin: false),
            Server.frame(0x9, :binary.copy("a", 126)),
            <<0x82, 127, 1::1, 0::63>>
          ] do
        assert decode([bytes]) == {:error, 1002}, inspect(bytes)
      end
    end

    test "a frame in pieces of one byte is one binary, not a list of the pieces" do
      bytes = <<0x82, 126, 1_000::16>> <> :binary.copy("b", 1_000)
      <<pieces::binary-size(1_003), last>> = bytes

      decoder =
        for <<byte <- pieces>>, reduce: Frame.new() do
          decoder ->
            {:more, decoder} = Frame.next(Frame.feed(decoder, <<byte>>))
            decoder
        end

      assert byte_size(decoder.buffer) == 1_003
      # The words of the decoder on the heap: the bytes are outside it.
      assert :erts_debug.flat_size(decoder) < 100

      assert {:ok, {true, false, 2, payload}, _decoder} =
               Frame.next(Frame.feed(decoder, <<last>>))

      assert payload == :binary.copy("b", 1_000)
    end

    test "the first piece is the buffer, with no copy" do
      piece = <<0x81, 126, 1_000::16>> <> :binary.copy("a", 500)
      assert :erts_debug.same(Frame.feed(Frame.new(), piece).buffer, piece)
      assert Frame.feed(Frame.new(), "") == Frame.new()
    end

    test "waits for the bytes of an extended length" do
      assert decode([<<0x82, 126, 0>>]) == []
      assert decode([<<0x82, 127, 0, 0>>]) == []
    end
  end

  describe "the size limit of the decoder" do
    # The result of `Frame.next/3` for the bytes.
    defp next(bytes, limit, size), do: Frame.next(Frame.feed(Frame.new(), bytes), limit, size)

    test "refuses a data frame larger than the limit at its header, with no payload" do
      for {header, length} <- [
            {<<0x82, 11>>, 11},
            {<<0x81, 126, 201::16>>, 201},
            {<<0x82, 127, 70_001::64>>, 70_001},
            {<<0x81, 127, 0::1, 2 ** 62::63>>, 2 ** 62}
          ] do
        assert next(header, length - 1, 0) == {:error, 1009}, inspect(header)
        assert {:more, _decoder} = next(header, length, 0)
      end

      assert next(<<0x81, 127, 0::1, 2 ** 62::63>>, 67_108_864, 0) == {:error, 1009}
    end

    test "a frame of exactly the limit is a frame" do
      for size <- [10, 200, 70_000] do
        payload = :binary.copy("a", size)

        assert {:ok, {true, false, 0x2, ^payload}, _decoder} =
                 next(Server.frame(0x2, payload), size, 0)
      end
    end

    test "a continuation adds to the message, and a text or binary frame starts a message" do
      assert {:ok, {true, false, 0x0, "abcd"}, _decoder} = next(Server.frame(0x0, "abcd"), 10, 6)
      assert next(<<0x00, 5>>, 10, 6) == {:error, 1009}
      assert next(<<0x80, 1>>, 10, 10) == {:error, 1009}
      assert {:ok, {true, false, 0x0, ""}, _decoder} = next(Server.frame(0x0, ""), 10, 10)
      payload = :binary.copy("t", 10)

      assert {:ok, {true, false, 0x1, ^payload}, _decoder} =
               next(Server.frame(0x1, payload), 10, 6)

      assert {:ok, {true, false, 0x2, ^payload}, _decoder} =
               next(Server.frame(0x2, payload), 10, 9)
    end

    test "a control frame has no limit" do
      ping = :binary.copy("p", 125)
      assert {:ok, {true, false, 0x9, ^ping}, _decoder} = next(Server.frame(0x9, ping), 1, 1)
      assert {:ok, {true, false, 0xA, ^ping}, _decoder} = next(Server.frame(0xA, ping), 1, 0)

      assert {:ok, {true, false, 0x8, <<1000::16>>}, _decoder} =
               next(Server.frame(0x8, <<1000::16>>), 1, 1)
    end

    test ":infinity waits for each payload" do
      assert {:more, decoder} = next(<<0x82, 127, 0::1, 2 ** 62::63>>, :infinity, 0)
      assert decoder.need == 2 ** 62 + 10
    end

    property "gives 1009 only for a payload larger than the room, before the payload" do
      check all(
              limit <- integer(1..300),
              size <- integer(0..limit),
              opcode <- member_of([0x0, 0x1, 0x2]),
              delta <- one_of([integer(-2..2), integer(-300..300)]),
              long <- boolean()
            ) do
        # The length is often near the room.
        room = if opcode == 0x0, do: limit - size, else: limit
        length = max(room + delta, 0)
        options = if long, do: [length: :long], else: []
        frame = Server.frame(opcode, :binary.copy("x", length), options)
        header = binary_part(frame, 0, byte_size(frame) - length)

        case next(header, limit, size) do
          {:error, 1009} -> assert length > room
          {:more, _decoder} -> assert length > 0 and length <= room
          {:ok, {true, false, ^opcode, ""}, _decoder} -> assert length == 0
        end
      end
    end
  end

  describe "the encoder" do
    property "the mask of the mask gives the payload" do
      check all(payload <- binary(max_length: 20_000), key <- binary(length: 4)) do
        masked = Frame.mask(payload, key)
        assert byte_size(masked) == byte_size(payload)
        assert Frame.mask(masked, key) == payload

        for {byte, index} <-
              Enum.with_index(
                :binary.bin_to_list(binary_part(payload, 0, min(9, byte_size(payload))))
              ) do
          assert :binary.at(masked, index) == bxor(byte, :binary.at(key, rem(index, 4)))
        end
      end
    end

    test "a large payload has the same mask as the bytes one at a time" do
      payload = :crypto.strong_rand_bytes(20_003)
      key = <<1, 2, 3, 4>>

      expected =
        for {byte, i} <- Enum.with_index(:binary.bin_to_list(payload)),
            into: <<>>,
            do: <<bxor(byte, :binary.at(key, rem(i, 4)))>>

      assert Frame.mask(payload, key) == expected
    end

    test "encodes one masked frame with the bit FIN, and the shortest length" do
      # The size of the payload, and the size of the head with the key.
      for {size, head} <- [{0, 6}, {125, 6}, {126, 8}, {65_535, 8}, {65_536, 14}] do
        payload = :binary.copy("b", size)
        bytes = IO.iodata_to_binary(Frame.encode(Frame.opcode(:binary), payload))
        <<0x82, 1::1, _length::bitstring>> = bytes
        assert byte_size(bytes) == head + size
        {:ok, frame, ""} = client_frame(bytes)
        assert frame == {0x82, payload}
      end

      <<0xC1, _rest::binary>> = IO.iodata_to_binary(Frame.encode(Frame.opcode(:text), "x", true))
      assert Enum.map([:continuation, :close, :ping, :pong], &Frame.opcode/1) == [0, 8, 9, 10]
    end

    test "each frame has a new key" do
      keys = for _n <- 1..20, do: binary_part(IO.iodata_to_binary(Frame.encode(1, "")), 2, 4)
      assert length(Enum.uniq(keys)) == 20
    end

    test "the close payload" do
      assert Frame.close_payload(nil, "") == ""
      assert Frame.close_payload(1000, "") == <<1000::16>>
      assert Frame.close_payload(4000, "é") == <<4000::16, "é">>
    end
  end

  # A frame of the client: its first byte and its payload with no mask.
  defp client_frame(<<first, 1::1, size::7, rest::binary>>) do
    {size, rest} =
      case size do
        126 -> with <<size::16, rest::binary>> <- rest, do: {size, rest}
        127 -> with <<size::64, rest::binary>> <- rest, do: {size, rest}
        size -> {size, rest}
      end

    <<key::binary-size(4), payload::binary-size(^size), rest::binary>> = rest
    {:ok, {first, Frame.mask(payload, key)}, rest}
  end

  describe "the payloads" do
    test "the close payload of the server" do
      assert Frame.parse_close("") == {:ok, 1005, ""}
      assert Frame.parse_close(<<3>>) == {:error, 1002}
      assert Frame.parse_close(<<1000::16, "é">>) == {:ok, 1000, "é"}
      assert Frame.parse_close(<<1000::16, 0xFF>>) == {:error, 1007}

      for code <- [1000, 1003, 1007, 1014, 3000, 4999] do
        assert {:ok, ^code, ""} = Frame.parse_close(<<code::16>>)
      end

      for code <- [0, 999, 1004, 1005, 1006, 1015, 1016, 2999, 5000, 65_535] do
        assert Frame.parse_close(<<code::16>>) == {:error, 1002}, inspect(code)
      end
    end

    property "the UTF-8 check of the pieces agrees with String.valid?/1" do
      check all(
              text <- string(:utf8, max_length: 40),
              bad <-
                one_of([
                  constant(""),
                  member_of([<<0xFF>>, <<0xC0, 0x80>>, <<0xED, 0xA0, 0x80>>, <<0xE2, 0x82>>])
                ]),
              cuts <- list_of(non_negative_integer(), max_length: 6)
            ) do
        bytes = text <> bad

        result =
          Enum.reduce_while(split(bytes, cuts), {:ok, ""}, fn chunk, {:ok, tail} ->
            case Frame.utf8(tail, chunk) do
              {:ok, tail} -> {:cont, {:ok, tail}}
              :error -> {:halt, :error}
            end
          end)

        assert result == {:ok, ""} == String.valid?(bytes)
      end
    end

    test "the UTF-8 check refuses a character that cannot complete" do
      assert Frame.utf8("", <<0xE2, 0x82>>) == {:ok, <<0xE2, 0x82>>}
      assert Frame.utf8(<<0xE2, 0x82>>, <<0xAC>>) == {:ok, ""}
      assert Frame.utf8("", <<0xF8>>) == :error
      assert Frame.utf8("", <<"a", 0x80>>) == :error
      assert Frame.utf8("", <<0xC3, 0x28>>) == :error
    end
  end

  describe "the negotiation of permessage-deflate" do
    defp params(overrides \\ []) do
      Map.merge(
        %{
          server_no_context_takeover: false,
          client_no_context_takeover: false,
          server_max_window_bits: nil,
          client_max_window_bits: nil
        },
        Map.new(overrides)
      )
    end

    test "accepts the parameters of the RFC" do
      assert Deflate.negotiate(nil) == {:ok, nil}
      assert Deflate.negotiate("permessage-deflate") == {:ok, params()}
      assert Deflate.negotiate(" permessage-deflate ,") == {:ok, params()}

      assert Deflate.negotiate(
               "permessage-deflate; server_no_context_takeover; client_no_context_takeover"
             ) ==
               {:ok, params(server_no_context_takeover: true, client_no_context_takeover: true)}

      assert Deflate.negotiate(
               "permessage-deflate;\tserver_max_window_bits=8;client_max_window_bits = 15"
             ) ==
               {:ok, params(server_max_window_bits: 8, client_max_window_bits: 15)}

      assert Deflate.negotiate(~s(permessage-deflate; client_max_window_bits="10")) ==
               {:ok, params(client_max_window_bits: 10)}

      assert Deflate.negotiate(~s(permessage-deflate; client_max_window_bits="1\\1")) ==
               {:ok, params(client_max_window_bits: 11)}
    end

    test "refuses the responses that the RFC does not permit" do
      for value <- [
            "",
            "x-webkit-deflate-frame",
            "permessage-deflate, permessage-deflate",
            "permessage-deflate;",
            "permessage-deflate; unknown",
            "permessage-deflate; server_no_context_takeover; server_no_context_takeover",
            "permessage-deflate; server_no_context_takeover=1",
            "permessage-deflate; client_max_window_bits",
            "permessage-deflate; client_max_window_bits=7",
            "permessage-deflate; client_max_window_bits=16",
            "permessage-deflate; client_max_window_bits=09",
            "permessage-deflate; client_max_window_bits=1 0",
            ~s(permessage-deflate; client_max_window_bits="10),
            ~s(permessage-deflate; client_max_window_bits="1"0"),
            ~s(permessage-deflate; client_max_window_bits=""),
            ~s(permessage-deflate; client_max_window_bits="1\\)
          ] do
        assert Deflate.negotiate(value) == :error, value
      end
    end

    test "the attribute extensions" do
      assert Deflate.extensions(Deflate.encode(nil)) == ""
      assert Deflate.extensions(Deflate.encode(params())) == "permessage-deflate"

      all =
        params(
          server_no_context_takeover: true,
          client_no_context_takeover: true,
          server_max_window_bits: 9,
          client_max_window_bits: 15
        )

      assert Deflate.extensions(Deflate.encode(all)) ==
               "permessage-deflate; server_no_context_takeover; client_no_context_takeover; " <>
                 "server_max_window_bits=9; client_max_window_bits=15"

      assert Deflate.offer() == "permessage-deflate; client_max_window_bits"
    end
  end

  describe "the compression" do
    # The server side of a message: the output with the last four bytes.
    defp inflate(z, data), do: IO.iodata_to_binary(:zlib.inflate(z, data <> <<0, 0, 0xFF, 0xFF>>))

    defp server_inflate do
      z = :zlib.open()
      :ok = :zlib.inflateInit(z, -15)
      z
    end

    test "with the context of the earlier messages" do
      contexts = Deflate.new(params())
      z = server_inflate()
      text = :binary.copy("hello websocket ", 20)
      {:ok, first, contexts} = Deflate.compress(contexts, text)
      {:ok, second, contexts} = Deflate.compress(contexts, text)
      assert byte_size(second) < byte_size(first)
      # The client removes the last four bytes 00 00 FF FF (RFC 7692,
      # section 7.2.1).
      refute String.ends_with?(first, <<0, 0, 0xFF, 0xFF>>)
      assert inflate(z, first) == text
      assert inflate(z, second) == text
      Deflate.close(contexts)
    end

    test "client_no_context_takeover starts the context again for each message" do
      contexts = Deflate.new(params(client_no_context_takeover: true))
      text = :binary.copy("hello websocket ", 20)
      {:ok, first, contexts} = Deflate.compress(contexts, text)
      {:ok, second, contexts} = Deflate.compress(contexts, text)
      assert first == second
      assert inflate(server_inflate(), second) == text
      Deflate.close(contexts)
    end

    test "the deflate context comes with the first message" do
      contexts = Deflate.new(params())
      assert contexts.deflate == {:unused, 15}
      assert Deflate.new(params(client_max_window_bits: 10)).deflate == {:unused, 10}
      {:ok, _data, contexts} = Deflate.compress(contexts, "a")
      assert is_reference(contexts.deflate)
      {:ok, _data, ^contexts} = Deflate.compress(contexts, "b")
      assert Deflate.close(contexts) == :ok
      assert Deflate.close(Deflate.new(params())) == :ok
    end

    test "client_max_window_bits=8 sends the messages with no compression" do
      contexts = Deflate.new(params(client_max_window_bits: 8))
      assert Deflate.compress(contexts, "a") == :none
      assert Deflate.close(contexts) == :ok
      assert Deflate.close(nil) == :ok
    end

    test "a smaller window of the client" do
      contexts = Deflate.new(params(client_max_window_bits: 9))
      # The second copy is 1000 bytes after the first: a window of 9 bits
      # (512 bytes) cannot point back to it. The inflate gets one byte at a
      # time, thus it must find each earlier byte in its window of 9 bits.
      block = :crypto.strong_rand_bytes(1_000)
      text = block <> block
      {:ok, data, contexts} = Deflate.compress(contexts, text)
      z = :zlib.open()
      :ok = :zlib.inflateInit(z, -9)

      output =
        for <<(byte <- data <> <<0, 0, 0xFF, 0xFF>>)>>,
          into: "",
          do: IO.iodata_to_binary(:zlib.inflate(z, <<byte>>))

      assert output == text
      Deflate.close(contexts)
    end

    property "decompresses a message in each number of frames" do
      check all(
              text <- binary(max_length: 2_000),
              cuts <- list_of(non_negative_integer(), max_length: 4)
            ) do
        contexts = Deflate.new(params())
        chunks = split(Server.deflate(text), cuts)
        {first, [last]} = Enum.split(chunks, -1)
        output = for chunk <- first, do: elem(Deflate.decompress(contexts, chunk, false), 1)
        assert {:ok, tail} = Deflate.decompress(contexts, last, true)
        assert IO.iodata_to_binary([output, tail]) == text
        Deflate.close(contexts)
      end
    end

    test "data that is not valid raises" do
      contexts = Deflate.new(params())
      assert_raise ErlangError, fn -> Deflate.decompress(contexts, <<0xFF, 0xFF, 0xFF>>, true) end
      Deflate.close(contexts)
    end

    test "the output has the room at most" do
      text = for _index <- 1..10_000, into: "", do: Enum.random(["abc ", "de ", "fgh "])
      data = Server.deflate(text)
      size = byte_size(text)
      assert size > 30_000

      for {room, result} <- [
            {size, {:ok, text}},
            {:infinity, {:ok, text}},
            {size - 1, :too_large},
            {0, :too_large}
          ] do
        contexts = Deflate.new(params())
        assert Deflate.decompress(contexts, data, true, room) == result
        Deflate.close(contexts)
      end

      # A part of a message: the room is for the output of this part.
      contexts = Deflate.new(params())
      half = div(byte_size(data), 2)
      first = binary_part(data, 0, half)
      last = binary_part(data, half, byte_size(data) - half)
      assert {:ok, start} = Deflate.decompress(contexts, first, false, size)
      assert Deflate.decompress(contexts, last, true, size - byte_size(start) - 1) == :too_large
      Deflate.close(contexts)
    end

    test "a payload of 1 MiB that inflates to 1 GiB keeps the room and one part at most" do
      data = Server.deflate_zeros(64)
      assert byte_size(data) < 1_100_000
      test = self()

      # The process stops when its heap and its binaries are larger than
      # 32 MiB: the output of 1 GiB cannot stay in it.
      {pid, ref} =
        :erlang.spawn_opt(
          fn ->
            contexts = Deflate.new(params())
            send(test, {:result, Deflate.decompress(contexts, data, true, 1_048_576)})
            Deflate.close(contexts)
          end,
          [
            :monitor,
            max_heap_size: %{
              size: 4_194_304,
              kill: true,
              error_logger: false,
              include_shared_binaries: true
            }
          ]
        )

      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000
      assert_received {:result, :too_large}
    end
  end

  describe "the handshake" do
    test "the key and the accept value of RFC 6455" do
      assert Handshake.accept("dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
      assert byte_size(Base.decode64!(Handshake.key())) == 16
    end

    test "the URL" do
      assert Web.URL.href(Handshake.url!("http://a.test/x?q")) == "ws://a.test/x?q"
      assert Web.URL.href(Handshake.url!("https://a.test:443/")) == "wss://a.test/"
      assert Web.URL.href(Handshake.url!(Web.URL.new("ws://a.test"))) == "ws://a.test/"
      assert Handshake.target(Handshake.url!("ws://a.test")) == {:http, "a.test", 80}
      assert Handshake.target(Handshake.url!("wss://[::1]:8443")) == {:https, "::1", 8443}
      assert Handshake.target(Handshake.url!("wss://a.test")) == {:https, "a.test", 443}

      for url <- ["ftp://a.test", "ws://a.test/#", "ws://a.test/#x", "/relative", nil, "ws://a b"] do
        assert %Web.DOMException{name: "SyntaxError"} = catch_error(Handshake.url!(url))
      end
    end

    test "the subprotocols" do
      assert Handshake.protocols!(["a", "B"]) == ["a", "B"]

      for protocols <- [[""], ["a b"], ["a", "a"], ["chat", "CHAT"], ["é"]] do
        assert %Web.DOMException{name: "SyntaxError"} =
                 catch_error(Handshake.protocols!(protocols))
      end
    end

    test "the request" do
      url = Handshake.url!("ws://a.test:81/p?q=1")
      {:ok, bytes} = Handshake.request(url, ["x", "y"], "k")
      [line | fields] = bytes |> IO.iodata_to_binary() |> String.split("\r\n")
      assert line == "GET /p?q=1 HTTP/1.1"
      assert "host: a.test:81" in Enum.map(fields, &String.downcase/1)
      assert "sec-websocket-protocol: x, y" in fields
      assert "sec-websocket-extensions: permessage-deflate; client_max_window_bits" in fields
      refute Enum.any?(fields, &String.starts_with?(String.downcase(&1), ["origin:", "cookie:"]))
      assert {:ok, _bytes} = Handshake.request(Handshake.url!("ws://a.test"), [], "k")
    end

    test "the final response" do
      assert Handshake.final([{:status, 1, 100}, {:headers, 1, []}], nil) == {:wait, 100}

      assert Handshake.final([{:status, 1, 101}, {:headers, 1, [{"a", "b"}]}], nil) ==
               {:final, 101, [{"a", "b"}]}

      assert Handshake.final([{:headers, 1, []}], 404) == {:final, 404, []}
      assert Handshake.final([{:done, 1}], 101) == {:wait, 101}
    end

    test "the checks of the response" do
      key = "k"

      good = [
        {"upgrade", "WebSocket"},
        {"connection", "keep-alive, Upgrade"},
        {"sec-websocket-accept", Handshake.accept(key)}
      ]

      assert Handshake.validate(101, good, key, []) == {:ok, %{protocol: "", extensions: nil}}
      assert Handshake.validate(200, good, key, []) == {:error, {:status, 200}}
      assert Handshake.validate(101, tl(good), key, []) == {:error, :upgrade}

      assert Handshake.validate(101, [{"upgrade", "h2c"} | tl(good)], key, []) ==
               {:error, :upgrade}

      assert Handshake.validate(101, List.delete_at(good, 1), key, []) == {:error, :connection}

      assert Handshake.validate(101, List.replace_at(good, 1, {"connection", "close"}), key, []) ==
               {:error, :connection}

      assert Handshake.validate(101, List.replace_at(good, 1, {"connection", "a b"}), key, []) ==
               {:error, :connection}

      assert Handshake.validate(101, List.delete_at(good, 2), key, []) == {:error, :accept}

      assert Handshake.validate(101, good ++ [{"sec-websocket-accept", "x"}], key, []) ==
               {:error, :accept}

      assert Handshake.validate(101, good ++ [{"sec-websocket-protocol", "a"}], key, []) ==
               {:error, :protocol}

      assert Handshake.validate(101, good, key, ["a"]) == {:error, :protocol}

      assert Handshake.validate(101, good ++ [{"sec-websocket-protocol", ""}], key, ["a"]) ==
               {:error, :protocol}

      assert Handshake.validate(101, good ++ [{"sec-websocket-protocol", "A"}], key, ["a"]) ==
               {:error, :protocol}

      assert Handshake.validate(101, good ++ [{"sec-websocket-protocol", "b"}], key, ["a", "b"]) ==
               {:ok, %{protocol: "b", extensions: nil}}

      assert Handshake.validate(101, good ++ [{"sec-websocket-extensions", "foo"}], key, []) ==
               {:error, :extensions}

      two = [
        {"sec-websocket-extensions", "permessage-deflate"},
        {"sec-websocket-extensions", "permessage-deflate"}
      ]

      assert Handshake.validate(101, good ++ two, key, []) == {:error, :extensions}
    end
  end
end
