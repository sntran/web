defmodule Web.Dispatcher.HTTP.FieldsTest do
  # The rules for the header fields that the caller of `Web.fetch/2` gives,
  # and their agreement with the framing of the encoder of HTTP/1.1.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Dispatcher.HTTP.Fields
  alias Web.Dispatcher.HTTP.HTTP1.Request

  @refused ~w(expect keep-alive transfer-encoding upgrade)

  describe "check/2" do
    test "accepts a list with no framing field, and gives it with no change" do
      fields = [{"accept", "*/*"}, {"host", "example.com"}]

      assert Fields.check(fields, nil) == {:ok, fields, %{length: nil, close?: false}}
      assert Fields.check(fields, {:data, "ab"}) == {:ok, fields, %{length: nil, close?: false}}
      assert Fields.check(fields, {:stream, []}) == {:ok, fields, %{length: nil, close?: false}}
    end

    test "refuses Transfer-Encoding, Keep-Alive, Upgrade, and Expect" do
      for name <- @refused, value <- ["chunked", "100-continue", "h2c", "timeout=5", ""] do
        for body <- [nil, {:data, "ab"}, {:stream, []}] do
          assert Fields.check([{"a", "1"}, {name, value}], body) ==
                   {:error, {:invalid_request_header, name}}
        end
      end
    end

    test "accepts only close and keep-alive for Connection, in each case of a letter" do
      assert {:ok, _fields, %{close?: true}} = Fields.check([{"connection", "Close"}], nil)
      assert {:ok, _fields, %{close?: false}} = Fields.check([{"connection", "keep-alive"}], nil)

      assert {:ok, _fields, %{close?: true}} =
               Fields.check([{"connection", "KEEP-ALIVE"}, {"connection", "close"}], nil)

      for value <- ["upgrade", "close, upgrade", "te", "", "keep-alive "] do
        assert Fields.check([{"connection", value}], nil) ==
                 {:error, {:invalid_request_header, "connection"}}
      end
    end

    test "removes a Content-Length that is the length of a body of known length" do
      fields = [{"content-length", "5"}, {"a", "1"}, {"content-length", "5"}]

      assert Fields.check(fields, {:data, ["he", "llo"]}) ==
               {:ok, [{"a", "1"}], %{length: nil, close?: false}}

      assert Fields.check([{"content-length", "0"}], {:data, ""}) ==
               {:ok, [], %{length: nil, close?: false}}
    end

    test "refuses a Content-Length that is not the length of a body of known length" do
      for value <- ["4", "6", "0", "50"] do
        assert Fields.check([{"content-length", value}], {:data, "hello"}) ==
                 {:error, :content_length_mismatch}
      end
    end

    test "accepts only the value 0 for a request with no body, and sends it one time" do
      assert Fields.check([{"content-length", "0"}, {"content-length", "00"}], nil) ==
               {:ok, [{"content-length", "0"}], %{length: nil, close?: false}}

      for value <- ["1", "5", "100"] do
        assert Fields.check([{"content-length", value}], nil) ==
                 {:error, :content_length_mismatch}
      end
    end

    test "keeps one Content-Length for a body from a stream, and gives its length" do
      fields = [{"content-length", "3"}, {"a", "1"}, {"content-length", "003"}]

      assert Fields.check(fields, {:stream, ["abc"]}) ==
               {:ok, [{"content-length", "3"}, {"a", "1"}], %{length: 3, close?: false}}
    end

    test "refuses a Content-Length that is not a decimal number, or values that are not the same" do
      for values <- [
            ["abc"],
            [""],
            ["-1"],
            ["+1"],
            [" 1"],
            ["1 "],
            ["1,1"],
            ["0x10"],
            ["1", "2"],
            [String.duplicate("9", 20)]
          ] do
        fields = for value <- values, do: {"content-length", value}

        for body <- [nil, {:data, "1"}, {:stream, []}] do
          assert Fields.check(fields, body) ==
                   {:error, {:invalid_request_header, "content-length"}}
        end
      end
    end

    # Audit L-4: two fields, and a value that is not a host, went as given.
    test "accepts one Host with a host and an optional port" do
      for value <- [
            "example.com",
            "example.com:8080",
            "example.com:",
            "127.0.0.1:80",
            "[::1]",
            "[::1]:443",
            "[v1.fe80::a+en1]:80",
            "a%20b.example",
            "!$&'()*+,;=-._~",
            ""
          ] do
        assert {:ok, _fields, _framing} = Fields.check([{"host", value}], nil), value
      end
    end

    test "refuses two Host fields, and a value that is not a host with an optional port" do
      assert Fields.check([{"host", "a.example"}, {"host", "b.example"}], nil) ==
               {:error, {:invalid_request_header, "host"}}

      assert Fields.check([{"host", "a.example"}, {"host", "a.example"}], nil) ==
               {:error, {:invalid_request_header, "host"}}

      for value <- [
            "a.com/x",
            "a.com @b",
            "user@a.com",
            "a.com:80:80",
            "a.com:x",
            "a.com?x",
            "a.com#x",
            "a%2",
            "a%zz",
            "[::1",
            "[::1]x",
            "[a.com]",
            "[fe80::1%25en1]",
            "[v1]",
            "[v.x]",
            "a\\b",
            <<"caf", 0xC3, 0xA9>>,
            "a, b"
          ] do
        assert Fields.check([{"host", value}], nil) ==
                 {:error, {:invalid_request_header, "host"}},
               inspect(value)
      end
    end

    property "accepts one Host only for a host of RFC 3986 with an optional port" do
      check all(
              value <-
                string(Enum.concat([~c"aZ09.-_~!$&'()*+,;=%:[]@/ ", [0xC3]]), max_length: 10),
              count <- integer(1..2)
            ) do
        fields = List.duplicate({"host", value}, count)

        if count == 1 and host?(value),
          do: assert({:ok, ^fields, _framing} = Fields.check(fields, nil)),
          else: assert(Fields.check(fields, nil) == {:error, {:invalid_request_header, "host"}})
      end
    end

    test "accepts the largest decimal number of 19 digits for a body from a stream" do
      value = String.duplicate("9", 19)

      assert {:ok, [{"content-length", ^value}], %{length: length}} =
               Fields.check([{"content-length", value}], {:stream, []})

      assert length == String.to_integer(value)
    end
  end

  # ---------------------------------------------------------------------------
  # The rules and the encoder of HTTP/1.1
  # ---------------------------------------------------------------------------

  defp field do
    one_of([
      tuple(
        {constant("content-length"), member_of(["0", "1", "3", "5", "05", "abc", "1,1", ""])}
      ),
      tuple({member_of(@refused), member_of(["chunked", "gzip, chunked", "identity", "x"])}),
      tuple({constant("connection"), member_of(["close", "Keep-Alive", "upgrade", "te"])}),
      tuple({member_of(["accept", "x-a", "host"]), member_of(["1", "a b"])})
    ])
  end

  defp request_body do
    one_of([
      constant(nil),
      map(binary(max_length: 6), &{:data, &1}),
      map(list_of(binary(max_length: 3), max_length: 3), &{:stream, &1})
    ])
  end

  defp encoder_body(nil), do: nil
  defp encoder_body({:data, data}), do: data
  defp encoder_body({:stream, _chunks}), do: :stream

  defp body_length({:data, data}), do: IO.iodata_length(data)
  defp body_length(_body), do: nil

  # The header fields of the bytes of the encoder, with the names in lower
  # case.
  defp head_fields(bytes) do
    [_line | lines] =
      bytes |> IO.iodata_to_binary() |> String.split("\r\n\r\n") |> hd() |> String.split("\r\n")

    for line <- lines do
      [name, value] = String.split(line, ": ", parts: 2)
      {String.downcase(name), value}
    end
  end

  defp values(fields, name), do: for({^name, value} <- fields, do: value)

  # `uri-host [ ":" port ]` of RFC 9110, section 7.2, with the host of RFC
  # 3986, section 3.2.2.
  @reg_name ~r/\A(?:[A-Za-z0-9\-._~!$&'()*+,;=]|%[0-9A-Fa-f]{2})*(?::[0-9]*)?\z/
  @ip_future ~r/\A\[v[0-9A-Fa-f]+\.[A-Za-z0-9\-._~!$&'()*+,;=:]+\](?::[0-9]*)?\z/

  defp host?(value) do
    case Regex.run(~r/\A\[([0-9A-Fa-f:.]+)\](?::[0-9]*)?\z/, value) do
      [_match, address] ->
        match?({:ok, _address}, :inet.parse_ipv6strict_address(to_charlist(address)))

      nil ->
        value =~ @reg_name or value =~ @ip_future
    end
  end

  property "the encoder sends one framing for each list that the rules accept" do
    check all(fields <- list_of(field(), max_length: 5), body <- request_body()) do
      case Fields.check(fields, body) do
        {:ok, checked, framing} ->
          assert {:ok, bytes, wire_framing} =
                   Request.encode("POST", "/", checked, "h", "u", encoder_body(body))

          sent = head_fields(bytes)
          lengths = values(sent, "content-length")
          codings = values(sent, "transfer-encoding")

          # A request never has the two fields (RFC 9112, section 6.1).
          assert codings == [] or lengths == []

          case body do
            nil ->
              assert codings == [] and lengths in [[], ["0"]]

            {:data, _data} ->
              assert {codings, lengths} == {[], [Integer.to_string(body_length(body))]}

            {:stream, _chunks} when framing.length == nil ->
              assert {codings, lengths, wire_framing} == {["chunked"], [], :chunked}

            {:stream, _chunks} ->
              assert {codings, lengths, wire_framing} ==
                       {[], [Integer.to_string(framing.length)], :identity}
          end

        {:error, {:invalid_request_header, name}} ->
          values = values(fields, name)
          assert values != []

          assert name in @refused or
                   (name == "connection" and
                      Enum.any?(values, &(String.downcase(&1) not in ["close", "keep-alive"]))) or
                   (name == "content-length" and
                      length(Enum.uniq(Enum.map(values, &Integer.parse/1))) != 1) or
                   (name == "content-length" and
                      Enum.any?(values, &(not (&1 =~ ~r/\A[0-9]+\z/)))) or
                   (name == "host" and (length(values) > 1 or Enum.any?(values, &(not host?(&1)))))

        {:error, :content_length_mismatch} ->
          [value | _values] = values(fields, "content-length")
          length = String.to_integer(value)
          refute match?({:stream, _chunks}, body)
          assert length != (body_length(body) || 0)
      end
    end
  end

  property "accepts each list with no framing field, no refused name, and one Host or none" do
    check all(
            fields <- list_of(tuple({member_of(["accept", "x-a"]), string(:ascii)})),
            host <-
              list_of(member_of(["example.com", "a.example:8080", "[::1]:80"]), max_length: 1),
            body <- request_body()
          ) do
      fields = Enum.map(host, &{"host", &1}) ++ fields
      assert Fields.check(fields, body) == {:ok, fields, %{length: nil, close?: false}}
    end
  end
end
