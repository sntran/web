defmodule Web.MIMETest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  import Web, only: [await: 1]

  use Web.Platform.Test,
    urls: [
      "https://raw.githubusercontent.com/web-platform-tests/wpt/master/mimesniff/mime-types/resources/mime-types.json"
    ],
    prefix: "Response MIME Sniffing WPT compliance"

  alias Web.MIME
  alias Web.Response

  @impl Web.Platform.Test
  def web_platform_test(%{"input" => input, "output" => expected_mime} = test_case)
      when is_binary(input) and is_binary(expected_mime) do
    run_mime_sniffing_test!(test_case, input, expected_mime)
  end

  def web_platform_test(
        %{"header" => _header, "input" => _input, "output" => _output} = test_case
      ) do
    run_mime_sniffing_with_header_test!(test_case)
  end

  def web_platform_test(_test_case), do: :ok

  test "parse and essence handle nil and invalid inputs" do
    assert MIME.parse(nil) == nil
    assert MIME.parse("plain") == nil

    assert MIME.essence(nil) == nil
    assert MIME.essence("plain") == nil
    assert MIME.essence("Text/Plain; Charset=UTF-8") == "text/plain"
  end

  test "parse skips invalid parameters and preserves trailing backslashes" do
    assert MIME.parse("text/plain;") == "text/plain"
    assert MIME.parse("text/plain;   ") == "text/plain"
    assert MIME.parse("text/plain;;") == "text/plain"
    assert MIME.parse("text/plain; ;") == "text/plain"
    assert MIME.parse("text/plain; charset =utf-8;foo=bar") == "text/plain;foo=bar"
    assert MIME.parse("text/plain; char@set=utf-8;foo=bar") == "text/plain;foo=bar"
    assert MIME.parse("text/plain; charset;foo=bar") == "text/plain;foo=bar"
    assert MIME.parse("text/plain;a=foo\\") == "text/plain;a=\"foo\\\\\""
  end

  test "parse handles empty, duplicate, and quoted parameters" do
    assert MIME.parse("text/plain;;charset=\"utf-8\";charset=ignored;foo=bar") ==
             "text/plain;charset=utf-8;foo=bar"

    assert MIME.parse("text/plain;a=;foo=bar") == "text/plain;foo=bar"
    assert MIME.parse("text/plain;bad\"name=1;foo=bar") == "text/plain;foo=bar"
    assert MIME.parse("text/plain;a=\"b\\\\c\"") == "text/plain;a=\"b\\\\c\""
    assert MIME.parse("text/plain;a=\"") == "text/plain;a=\"\""
    assert MIME.parse("text/plain;a=\"b\\") == "text/plain;a=\"b\\\\\""
  end

  test "generic_binary handles nil and normalized values" do
    assert MIME.generic_binary?(nil)
    assert MIME.generic_binary?("")
    assert MIME.generic_binary?(" application/octet-stream ; charset=utf-8")
    refute MIME.generic_binary?("text/plain")
  end

  test "sniff detects supported signatures" do
    assert MIME.sniff(" <!doctype html><html>") == "text/html"
    assert MIME.sniff("<?xml version=\"1.0\"?><root/>") == "text/xml"
    assert MIME.sniff(<<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00>>) == "image/png"
    assert MIME.sniff(<<0xFF, 0xD8, 0xFF, 0x00>>) == "image/jpeg"
    assert MIME.sniff("GIF87a payload") == "image/gif"
    assert MIME.sniff("GIF89a payload") == "image/gif"
    assert MIME.sniff("%PDF-1.7\n") == "application/pdf"
    assert MIME.sniff("  {\"ok\":true}") == "application/json"
    assert MIME.sniff("plain text") == "application/octet-stream"
  end

  # A header value is bytes. The MIME Sniffing Standard parses the
  # isomorphic decode of the bytes: each byte is one code point. Thus a
  # byte from 0x80 to 0xFF is valid in a parameter value (obs-text of RFC
  # 9110, section 5.5), and the serialization gives the same byte.
  test "parse reads each byte as one code point, and the serialization gives the same bytes" do
    assert MIME.parse("text/plain; charset=\xE9") == "text/plain;charset=\"\xE9\""
    assert MIME.parse("text/plain; x=\"a\xFF\\\xFE\"") == "text/plain;x=\"a\xFF\xFE\""
    assert MIME.parse("text/plain; x=\x80; y=1") == "text/plain;x=\"\x80\";y=1"

    # The UTF-8 bytes of a code point above U+00FF are each from 0x80 to
    # 0xFF: the parameter stays, as in a browser that gets these bytes.
    assert MIME.parse("text/plain; x=€") == "text/plain;x=\"€\""

    # A byte above 0x7F is not a token code point: a type or a name with
    # such a byte is not valid.
    assert MIME.parse("text\xE9/plain") == nil
    assert MIME.parse("text/plain\xE9") == nil
    assert MIME.parse("text/plain;\xE9=1;y=2") == "text/plain;y=2"

    # A control byte other than tab is not an HTTP quoted-string token
    # code point.
    assert MIME.parse("text/plain;x=\"a\x7F\";y=2") == "text/plain;y=2"
    assert MIME.parse("text/plain;x=a\x00b;y=2") == "text/plain;y=2"

    record = MIME.record("Multipart/Form-Data; Boundary=\"x\xFFy\"; A=1; a=2")

    assert record == %{
             type: "multipart",
             subtype: "form-data",
             parameters: [{"boundary", "x\xFFy"}, {"a", "1"}]
           }

    assert MIME.essence(record) == "multipart/form-data"
    assert MIME.parameter(record, "boundary") == "x\xFFy"
    assert MIME.parameter(record, "charset") == nil
  end

  # MIME Sniffing, section 4.4: a backslash is an escape only in a value in
  # quotation marks. Outside quotation marks, it is a byte of the value,
  # and a ";" after it ends the parameter (Node.js `util.MIMEType` agrees).
  test "parse treats a backslash outside quotation marks as a byte of the value" do
    assert MIME.parse("multipart/form-data; x=a\\;boundary=EVIL") ==
             "multipart/form-data;x=\"a\\\\\";boundary=EVIL"

    assert MIME.parse("text/plain; a=b\\\"c; d=e") == "text/plain;a=\"b\\\\\\\"c\";d=e"
    assert MIME.parse("text/plain;x=\"a\\;b\";y=1") == "text/plain;x=\"a;b\";y=1"

    record = MIME.record("multipart/form-data; x=a\\;boundary=EVIL")
    assert MIME.parameter(record, "boundary") == "EVIL"
  end

  # Text of HTTP whitespace, tokens, separators, quotation marks,
  # backslashes, and bytes above 0x7F.
  defp mime_input do
    fragments =
      member_of([
        "text",
        "/",
        "x-y",
        ";",
        "=",
        "\"",
        "\\",
        " ",
        "\t",
        "\n",
        "a",
        "B",
        "boundary",
        "(",
        <<0x00>>,
        <<0x0B>>,
        <<0x7F>>,
        <<0x80>>,
        <<0xE9>>,
        <<0xFF>>
      ])

    gen all(parts <- list_of(fragments, max_length: 16)) do
      IO.iodata_to_binary(parts)
    end
  end

  property "parse takes each binary, and the parse of the serialization gives it again" do
    check all(input <- one_of([mime_input(), binary()]), max_runs: 2_000) do
      case MIME.parse(input) do
        nil ->
          assert MIME.record(input) == nil

        serialized ->
          assert MIME.parse(serialized) == serialized
          assert MIME.record(serialized) == MIME.record(input)
      end
    end
  end

  property "each byte of a parameter value, but a control byte, comes again in the serialization" do
    value_byte = one_of([integer(0x20..0x7E), integer(0x80..0xFF), constant(0x09)])

    check all(bytes <- list_of(value_byte, min_length: 1, max_length: 16)) do
      value = :binary.list_to_bin(bytes)
      quoted = value |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
      record = MIME.record("a/b;x=\"" <> quoted <> "\"")
      assert MIME.parameter(record, "x") == value
    end
  end

  property "the boundary is the first parameter boundary, also after a backslash or a quoted ;" do
    token = string([?a..?z, ?0..?9, ?-], min_length: 1, max_length: 8)
    junk = string([?a..?z, ?;, ?=, ?\s, ?\\], max_length: 12)

    check all(real <- token, evil <- token, junk <- junk) do
      escaped = junk |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")

      for header <- [
            "multipart/form-data; x=\"#{escaped};boundary=#{evil}\"; boundary=#{real}",
            "multipart/form-data; boundary=#{real}; boundary=#{evil}",
            "multipart/form-data; x=a\\; boundary=#{real}; boundary=#{evil}"
          ] do
        assert header |> MIME.record() |> MIME.parameter("boundary") == real, header
      end
    end
  end

  test "sniff accepts iodata" do
    assert MIME.sniff(["[", "1", "]"]) == "application/json"
  end

  test "blob/1 gets its type from the header only, and does not examine the body" do
    html = "<!doctype html><html><head></head><body>x</body></html>"

    response = Response.new(html, headers: [{"content-type", "application/octet-stream"}])
    {response, clone} = Response.clone(response)

    assert await(Response.blob(response)).type == "application/octet-stream"
    assert await(Response.text(clone)) =~ "<html>"

    # A body from a stream has no header `content-type`, thus the type is "".
    no_header = Response.new(Web.ReadableStream.from([html]))
    assert await(Response.blob(no_header)).type == ""

    # `Web.MIME.sniff/1` examines the bytes when that is necessary.
    assert MIME.sniff(html) == "text/html"
  end

  # The input of the WPT is a JavaScript string, and a header value is
  # bytes: the WPT puts the input in a header, as a `ByteString`. Thus each
  # code point is one byte (the isomorphic encode), and the output is the
  # isomorphic decode of the bytes. An input with a code point above U+00FF
  # is not a `ByteString`: the WPT expects a `TypeError` from `Headers`, and
  # has no MIME type for it.
  defp run_mime_sniffing_test!(test_case, input, expected_mime) do
    case :unicode.characters_to_binary(input, :utf8, :latin1) do
      bytes when is_binary(bytes) -> run_mime_bytes_test!(test_case, bytes, expected_mime)
      {:error, _bytes, _rest} -> :ok
    end
  end

  defp run_mime_bytes_test!(_test_case, input, expected_mime) do
    actual_mime =
      case MIME.parse(input) do
        nil -> ""
        bytes -> :unicode.characters_to_binary(bytes, :latin1, :utf8)
      end

    if normalize_mime_type(actual_mime) == normalize_mime_type(expected_mime) do
      :ok
    else
      raise ExUnit.AssertionError,
        message:
          "MIME sniffing mismatch for input #{inspect(input)}: expected #{inspect(expected_mime)}, got #{inspect(actual_mime)}"
    end
  end

  defp run_mime_sniffing_with_header_test!(test_case) do
    input = Map.get(test_case, "input")
    header = Map.get(test_case, "header")
    expected_mime = Map.get(test_case, "output")

    if is_nil(input) or is_nil(header) or is_nil(expected_mime) do
      :ok
    else
      response = Response.new(input, headers: [{"content-type", header}])
      actual_mime = await(Response.blob(response)).type

      if normalize_mime_type(actual_mime) == normalize_mime_type(expected_mime) do
        :ok
      else
        raise ExUnit.AssertionError,
          message:
            "MIME sniffing with header mismatch: expected #{inspect(expected_mime)}, got #{inspect(actual_mime)}"
      end
    end
  end

  defp normalize_mime_type(mime) do
    mime
    |> String.downcase()
    |> String.trim()
  end
end
