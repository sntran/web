defmodule Web.Dispatcher.HTTP.HTTP1.ResponseTest do
  # The parser of a response of HTTP/1.1 (RFC 9112): the parts, the length
  # of the body (section 6.3), the limits, and the responses that it
  # refuses. Each split of the same bytes gives the same result.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Dispatcher.HTTP.HTTP1.Response
  alias Web.Test.Cost

  @max 262_144

  # Parses the pieces in sequence. The result is `{:done, persistent?,
  # rest}`, `{:error, reason}`, `:closed_done` (the close of the
  # connection ends the body), or `:incomplete`. The events have no
  # reference, and the data of two events in sequence is joined.
  defp run(pieces, method \\ "GET") do
    ref = make_ref()
    {result, events} = feed(Response.new(ref, method), pieces, [])
    assert Enum.all?(events, &(elem(&1, 1) == ref))
    {result, normalize(events)}
  end

  defp feed(parser, [piece | rest], events) do
    case Response.parse(parser, piece) do
      {:ok, parser, new} ->
        if Response.done?(parser) do
          rest = Response.rest(parser) <> Enum.join(rest)
          {{:done, Response.persistent?(parser), rest}, events ++ new}
        else
          feed(parser, rest, events ++ new)
        end

      {:error, reason, new} ->
        {{:error, reason}, events ++ new}
    end
  end

  defp feed(parser, [], events) do
    case Response.close(parser) do
      {:ok, new} -> {:closed_done, events ++ new}
      :error -> {:incomplete, events}
    end
  end

  defp normalize(events) do
    events
    |> Enum.map(fn
      {:status, _ref, status} -> {:status, status}
      {:headers, _ref, headers} -> {:headers, headers}
      {:data, _ref, data} -> {:data, data}
      {:done, _ref} -> :done
    end)
    |> join_data()
  end

  defp join_data([{:data, first}, {:data, second} | rest]),
    do: join_data([{:data, first <> second} | rest])

  defp join_data([event | rest]), do: [event | join_data(rest)]
  defp join_data([]), do: []

  # The bytes in pieces, cut at the positions.
  defp pieces(bytes, cuts) do
    cuts = cuts |> Enum.map(&rem(&1, byte_size(bytes) + 1)) |> Enum.uniq() |> Enum.sort()

    {pieces, last} =
      Enum.reduce(cuts, {[], 0}, fn cut, {acc, from} ->
        {[binary_part(bytes, from, cut - from) | acc], cut}
      end)

    Enum.reverse([binary_part(bytes, last, byte_size(bytes) - last) | pieces])
  end

  defp bytes_one_by_one(bytes), do: for(<<byte <- bytes>>, do: <<byte>>)

  # The result of all the bytes at once, and of each split in the list.
  defp same_for_splits(bytes, method \\ "GET") do
    expected = run([bytes], method)
    assert run(bytes_one_by_one(bytes), method) == expected
    size = byte_size(bytes)

    for cut <- [1, 2, div(size, 2), size - 2, size - 1] do
      assert run(pieces(bytes, [cut]), method) == expected
    end

    expected
  end

  describe "the parts" do
    test "gives the status, the headers, the body, and the end" do
      bytes = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\ncontent-length: 5\r\n\r\nhello"

      assert same_for_splits(bytes) ==
               {{:done, true, ""},
                [
                  {:status, 200},
                  {:headers, [{"content-type", "text/plain"}, {"content-length", "5"}]},
                  {:data, "hello"},
                  :done
                ]}
    end

    test "keeps each byte of a value except NUL, CR, and LF, and removes the whitespace at its ends" do
      value = for byte <- 1..255, byte not in [?\n, ?\r], into: "", do: <<byte>>
      bytes = "HTTP/1.1 204 No Content\r\nx-a: \t a#{value}z \t\r\nx-b:\r\nx-c:  \r\n\r\n"

      assert {{:done, true, ""}, [{:status, 204}, {:headers, headers}, :done]} =
               same_for_splits(bytes)

      assert headers == [{"x-a", "a#{value}z"}, {"x-b", ""}, {"x-c", ""}]
    end

    test "takes a bare LF as the end of the status line and of a field line" do
      bytes = "HTTP/1.1 200 OK\ncontent-length: 2\nx-a: b\n\nok"

      assert same_for_splits(bytes) ==
               {{:done, true, ""},
                [
                  {:status, 200},
                  {:headers, [{"content-length", "2"}, {"x-a", "b"}]},
                  {:data, "ok"},
                  :done
                ]}
    end

    test "changes an obs-fold to one SP" do
      bytes =
        "HTTP/1.1 204 No Content\r\nx-a: b \r\n \t c\r\n\td\r\nx-b:\r\n e\r\nx-c: f\r\n \r\n\r\n"

      assert {_result, [{:status, 204}, {:headers, headers}, :done]} = same_for_splits(bytes)
      assert headers == [{"x-a", "b c d"}, {"x-b", "e"}, {"x-c", "f"}]
    end

    property "an obs-fold gives the value of RFC 9112, section 5.2" do
      check all(
              first <- value(),
              folds <-
                list_of(
                  tuple({member_of([" ", "\t", " \t "]), value(), member_of(["", " ", "\t "])}),
                  max_length: 6
                ),
              cuts <- list_of(non_negative_integer(), max_length: 6)
            ) do
        lines = Enum.map(folds, fn {before, value, later} -> before <> value <> later end)
        folded = Enum.map_join(lines, &(&1 <> "\r\n"))
        bytes = "HTTP/1.1 204 No Content\r\nx-a: #{first}\r\n#{folded}\r\n"

        # The rule for each line, as the parser had it before: one SP, and
        # the line with no whitespace at its start, go after the value, and
        # the whitespace at the ends of the result goes away.
        expected =
          Enum.reduce(lines, first, fn line, value ->
            trim(value <> " " <> String.replace(line, ~r/^[ \t]+/, ""))
          end)

        assert {{:done, true, ""}, [{:status, 204}, {:headers, [{"x-a", ^expected}]}, :done]} =
                 run(pieces(bytes, cuts))
      end
    end

    test "accepts a status line with an empty reason, and a reason with obs-text and HTAB" do
      for line <- ["HTTP/1.1 299", "HTTP/1.1 299 ", "HTTP/1.0 299 a\tb\x80\xFF", "HTTP/1.9 999 x"] do
        assert {{:done, _persistent?, ""}, [{:status, status}, {:headers, [_length]}, :done]} =
                 run([line <> "\r\ncontent-length: 0\r\n\r\n"])

        assert status in [299, 999]
      end
    end

    test "gives each interim response, and then the final response" do
      bytes =
        "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nlink: </a>\r\n\r\n" <>
          "HTTP/1.1 199 Other\r\n\r\nHTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok"

      assert same_for_splits(bytes) ==
               {{:done, true, ""},
                [
                  {:status, 100},
                  {:headers, []},
                  {:status, 103},
                  {:headers, [{"link", "</a>"}]},
                  {:status, 199},
                  {:headers, []},
                  {:status, 200},
                  {:headers, [{"content-length", "2"}]},
                  {:data, "ok"},
                  :done
                ]}
    end

    test "gives the data of a chunk before the rest of the chunk comes" do
      ref = make_ref()
      head = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n10\r\nabc"
      {:ok, parser, events} = Response.parse(Response.new(ref, "GET"), head)
      assert List.last(events) == {:data, ref, "abc"}
      {:ok, parser, events} = Response.parse(parser, "defghijklmnop\r\n0\r\n")
      assert events == [{:data, ref, "defghijklmnop"}]
      refute Response.done?(parser)
      assert {:ok, parser, [{:done, ^ref}]} = Response.parse(parser, "\r\n")
      assert Response.rest(parser) == ""
    end

    test "checks the trailer section, and gives no event for it" do
      bytes =
        "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n" <>
          "3;a=1;b=\"x\\\"y\" ; c\r\nabc\r\n0\r\nx-t: 1\r\n fold\r\nx-u: 2\n\r\n"

      assert same_for_splits(bytes) ==
               {{:done, true, ""},
                [
                  {:status, 200},
                  {:headers, [{"transfer-encoding", "chunked"}]},
                  {:data, "abc"},
                  :done
                ]}
    end

    test "keeps the bytes after the response" do
      bytes = "HTTP/1.1 200 OK\r\ncontent-length: 1\r\n\r\nxHTTP/1.1"
      assert {{:done, true, "HTTP/1.1"}, _events} = same_for_splits(bytes)
    end

    test "is not complete before its end, and the close ends only a body with no length" do
      assert {:incomplete, [{:status, 200}]} = run(["HTTP/1.1 200 OK\r\nx-a: b\r\n"])
      assert {:incomplete, []} = run(["HTTP/1.1 20"])

      assert {:incomplete, [{:status, 200}, {:headers, _headers}, {:data, "ab"}]} =
               run(["HTTP/1.1 200 OK\r\ncontent-length: 3\r\n\r\nab"])

      assert {:closed_done, [{:status, 200}, {:headers, []}, {:data, "abc"}, :done]} =
               run(["HTTP/1.1 200 OK\r\n\r\nab", "c"])
    end
  end

  describe "the length of the body (RFC 9112, section 6.3)" do
    # The method, the response, and the result: the body and the
    # persistence, or the error.
    @table [
      # 1. A response to HEAD, 1xx, 204, and 304 end with the head.
      {"HEAD", "HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\n", {"", true}},
      {"HEAD", "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n", {"", true}},
      {"GET", "HTTP/1.1 204 No Content\r\ncontent-length: 5\r\n\r\n", {"", true}},
      {"GET", "HTTP/1.1 304 Not Modified\r\ntransfer-encoding: chunked\r\n\r\n", {"", true}},
      {"GET", "HTTP/1.1 100 Continue\r\ncontent-length: 5\r\n\r\nHTTP/1.1 204 No\r\n\r\n",
       {"", true}},
      # A 101 response ends the protocol: the connection closes.
      {"GET", "HTTP/1.1 101 Switching Protocols\r\nupgrade: x\r\n\r\n", {"", false}},
      # 3. The transfer codings.
      {"GET", "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n2\r\nab\r\n0\r\n\r\n",
       {"ab", true}},
      {"GET", "HTTP/1.1 200 OK\r\nTransfer-Encoding: GZIP, Chunked\r\n\r\n1\r\nx\r\n0\r\n\r\n",
       {"x", true}},
      {"GET",
       "HTTP/1.1 200 OK\r\ntransfer-encoding: gzip\r\ntransfer-encoding: chunked\r\n\r\n0\r\n\r\n",
       {"", true}},
      {"GET", "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked, gzip\r\n\r\n0\r\n\r\n",
       {:close, "0\r\n\r\n"}},
      {"GET", "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\ncontent-length: 2\r\n\r\nab",
       {:error, :transfer_encoding_and_content_length}},
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length: 2\r\ntransfer-encoding: gzip\r\n\r\nab",
       {:error, :transfer_encoding_and_content_length}},
      # 4. An invalid Content-Length.
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length: abc\r\n\r\n",
       {:error, {:invalid_content_length_header, "abc"}}},
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length: 2\r\ncontent-length: 3\r\n\r\nab",
       {:error, {:invalid_content_length_header, "2, 3"}}},
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length: 2, 3\r\n\r\nab",
       {:error, {:invalid_content_length_header, "2, 3"}}},
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length: 030, 30\r\n\r\n",
       {:error, {:invalid_content_length_header, "030, 30"}}},
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length: 2,\r\n\r\nab",
       {:error, {:invalid_content_length_header, "2,"}}},
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length:\r\n\r\n",
       {:error, {:invalid_content_length_header, ""}}},
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length: +2\r\n\r\nab",
       {:error, {:invalid_content_length_header, "+2"}}},
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length: -1\r\n\r\n",
       {:error, {:invalid_content_length_header, "-1"}}},
      {"HEAD", "HTTP/1.1 200 OK\r\ncontent-length: 0x10\r\n\r\n",
       {:error, {:invalid_content_length_header, "0x10"}}},
      # A number of more than 19 digits.
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length: 00000000000000000002\r\n\r\nab",
       {:error, {:invalid_content_length_header, "00000000000000000002"}}},
      {"GET",
       "HTTP/1.1 200 OK\r\ncontent-length: 00000000000000000002, 00000000000000000002\r\n\r\nab",
       {:error, {:invalid_content_length_header, "00000000000000000002, 00000000000000000002"}}},
      # 5. A valid Content-Length: a list of the same number.
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nabcd", {"ab", true, "cd"}},
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length: 2 , 2\r\ncontent-length: 2\r\n\r\nab",
       {"ab", true}},
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length: 03\r\n\r\nabc", {"abc", true}},
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length: 0000000000000000003\r\n\r\nabc", {"abc", true}},
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length: 3, 0000000000000000003\r\n\r\nabc",
       {:error, {:invalid_content_length_header, "3, 0000000000000000003"}}},
      {"GET", "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n", {"", true}},
      # 7. Each other response reads until the close.
      {"GET", "HTTP/1.1 200 OK\r\n\r\nabc", {:close, "abc"}},
      {"GET", "HTTP/1.1 404 Not Found\r\nconnection: keep-alive\r\n\r\n", {:close, ""}},
      # The persistence (section 9.3), and the faulty framing of HTTP/1.0
      # with Transfer-Encoding (section 6.1).
      {"GET", "HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-length: 1\r\n\r\nx", {"x", false}},
      {"GET", "HTTP/1.1 200 OK\r\nconnection: Keep-Alive, CLOSE\r\ncontent-length: 0\r\n\r\n",
       {"", false}},
      {"GET", "HTTP/1.0 200 OK\r\ncontent-length: 1\r\n\r\nx", {"x", false}},
      {"GET", "HTTP/1.0 200 OK\r\nconnection: keep-alive\r\ncontent-length: 1\r\n\r\nx",
       {"x", true}},
      {"GET",
       "HTTP/1.0 200 OK\r\nconnection: keep-alive\r\ntransfer-encoding: chunked\r\n\r\n1\r\nx\r\n0\r\n\r\n",
       {"x", false}},
      {"GET", "HTTP/1.0 100 Continue\r\ntransfer-encoding: chunked\r\n\r\n", {:error, :closed}},
      {"GET", "HTTP/1.1 200 OK\r\nconnection: ,\r\n\r\n", {:error, :empty_token_list}},
      {"GET", "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked;q=1\r\n\r\n",
       {:error, {:invalid_token_list, "chunked;q=1"}}}
    ]

    test "follows the steps in their sequence" do
      for {method, bytes, expected} <- @table do
        {result, events} = same_for_splits(bytes, method)
        body = for {:data, data} <- events, into: "", do: data

        case expected do
          {:error, reason} ->
            assert result == {:error, reason}, bytes

          {:close, data} ->
            assert {result, body} == {:closed_done, data}, bytes

          {data, persistent?} ->
            assert {result, body} == {{:done, persistent?, ""}, data}, bytes

          {data, persistent?, rest} ->
            assert {result, body} == {{:done, persistent?, rest}, data}, bytes
        end
      end
    end
  end

  describe "the responses that it refuses" do
    # Request smuggling and response splitting (RFC 9112, section 11): each
    # response that the parser cannot frame with no doubt is an error.
    @refused [
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\ncontent-length: 3\r\n\r\n",
       :transfer_encoding_and_content_length},
      {"HTTP/1.1 200 OK\r\ncontent-length: 3\r\ncontent-length: 4\r\n\r\n",
       {:invalid_content_length_header, "3, 4"}},
      {"HTTP/1.1 200 OK\r\ncontent-length: 3 4\r\n\r\n", {:invalid_content_length_header, "3 4"}},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding : chunked\r\n\r\n", :invalid_header},
      {"HTTP/1.1 200 OK\r\n transfer-encoding: chunked\r\n\r\n", :invalid_header},
      {"HTTP/1.1 200 OK\r\nx-a: b\rtransfer-encoding: chunked\r\n\r\n", :invalid_header},
      {"HTTP/1.1 200 OK\r\nx-a: b\r\r\n\r\n", :invalid_header},
      {"HTTP/1.1 200 OK\r\nx-a: b\0c\r\n\r\n", :invalid_header},
      {"HTTP/1.1 200 OK\r\nx-a b\r\n\r\n", :invalid_header},
      {"HTTP/1.1 200 OK\r\n: b\r\n\r\n", :invalid_header},
      {"HTTP/1.1 200 OK\r\nx\x80: b\r\n\r\n", :invalid_header},
      {"HTTP/1.1 200 OK\rx-a: b\r\n\r\n", :invalid_status_line},
      {"HTTP/1.1 200 OK\0\r\n\r\n", :invalid_status_line},
      {"HTTP/1.1 200 O\x01K\r\n\r\n", :invalid_status_line},
      {"HTTP/1.1 200 OK\x7F\r\n\r\n", :invalid_status_line},
      {"\r\nHTTP/1.1 200 OK\r\n\r\n", :invalid_status_line},
      {"HTTP/2.0 200 OK\r\n\r\n", :invalid_status_line},
      {"HTTP/1.1 099 OK\r\n\r\n", :invalid_status_line},
      {"HTTP/1.1 2000 OK\r\n\r\n", :invalid_status_line},
      {"HTTP/1.1 20\r\n\r\n", :invalid_status_line},
      {"HTTP/1.1  200 OK\r\n\r\n", :invalid_status_line},
      {"http/1.1 200 OK\r\n\r\n", :invalid_status_line},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5\nhello\r\n0\r\n\r\n",
       :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n0x5\r\nhello\r\n0\r\n\r\n",
       :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n-5\r\nhello\r\n0\r\n\r\n",
       :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n 5\r\nhello\r\n0\r\n\r\n",
       :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5 \r\nhello\r\n0\r\n\r\n",
       :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n10000000000000005\r\nhello\r\n",
       :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n\r\n", :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5;\r\nhello\r\n",
       :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5;a=\r\nhello\r\n",
       :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5;a=\"b\r\nhello\r\n",
       :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5;a=\"b\"c\r\nhello\r\n",
       :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5;a b\r\nhello\r\n",
       :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5;a\x01\r\nhello\r\n",
       :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5;a=\"\x01\"\r\nhello\r\n",
       :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5;a=\"\\\x01\"\r\nhello\r\n",
       :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5;=b\r\nhello\r\n",
       :invalid_chunk_size},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5\r\nhelloX\r\n0\r\n\r\n",
       :missing_crlf_after_chunk},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5\r\nhello\n0\r\n\r\n",
       :missing_crlf_after_chunk},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n0\r\nx-a b\r\n\r\n",
       :invalid_trailer_header},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n0\r\n fold\r\n\r\n",
       :invalid_trailer_header},
      {"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n0\r\nx-a: \0\r\n\r\n",
       :invalid_trailer_header}
    ]

    test "gives an error for each split" do
      for {bytes, reason} <- @refused do
        assert {{:error, ^reason}, _events} = same_for_splits(bytes)
      end
    end

    test "a chunk size can have 16 hexadecimal digits, in lower case and upper case" do
      bytes = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n0000000000000003\r\nabc\r\n"
      assert {:incomplete, [_status, _headers, {:data, "abc"}]} = run([bytes])

      data = String.duplicate("x", 0xAB)
      bytes = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n"
      bytes = bytes <> "aB;a;b=c\r\n" <> data <> "\r\n0\r\n\r\n"
      assert {{:done, true, ""}, [_status, _headers, {:data, ^data}, :done]} = run([bytes])
    end
  end

  describe "the limits" do
    test "the status line has 256 KiB at most, with its end" do
      line = fn size -> "HTTP/1.1 200 " <> String.duplicate("x", size - 15) <> "\r\n" end
      assert {:incomplete, [{:status, 200}]} = run(pieces(line.(@max), [1000, @max - 1]))

      for bytes <- [line.(@max + 1), line.(@max + 1000)],
          cuts <- [[], [1000], [@max - 1], [@max]] do
        assert run(pieces(bytes, cuts)) == {{:error, {:response_line_too_long, @max}}, []}
      end

      # A status line with no end.
      bytes = "HTTP/1.1 200 " <> String.duplicate("x", @max)
      assert run(pieces(bytes, [@max - 1])) == {{:error, {:response_line_too_long, @max}}, []}
    end

    test "a byte that is not valid gives its error before the limit, and the limit after it" do
      prefix = "HTTP/1.1 200 " <> String.duplicate("x", @max - 14)

      # The NUL is the last byte of the limit, or the first byte after it.
      for {bytes, reason} <- [
            {prefix <> <<0>> <> "\r\n", :invalid_status_line},
            {prefix <> "x" <> <<0>> <> "\r\n", {:response_line_too_long, @max}},
            {prefix <> "\rx", :invalid_status_line},
            {prefix <> "x\rx", {:response_line_too_long, @max}}
          ],
          cuts <- [[], [@max - 1], [@max], [@max + 1], [1000, 200_000]] do
        assert run(pieces(bytes, cuts)) == {{:error, reason}, []}
      end

      # The CR of the end is the last byte of the limit.
      bytes = prefix <> "\r\n"
      assert byte_size(bytes) == @max + 1
      assert run(pieces(bytes, [@max])) == {{:error, {:response_line_too_long, @max}}, []}
    end

    test "the header section has 256 KiB at most, with its empty line" do
      status = "HTTP/1.1 200 OK\r\n"

      section = fn size ->
        "x-a: " <> String.duplicate("a", size - 2 - 7) <> "\r\n\r\n"
      end

      bytes = status <> section.(@max) <> "abc"

      assert {:closed_done,
              [{:status, 200}, {:headers, [{"x-a", _value}]}, {:data, "abc"}, :done]} =
               run(pieces(bytes, [5000, 100_000]))

      for cuts <- [[], [5000], [byte_size(status) + @max - 1]] do
        assert run(pieces(status <> section.(@max + 1), cuts)) ==
                 {{:error, {:max_header_list_size_exceeded, @max}}, [{:status, 200}]}
      end

      # Many lines.
      line = "x-b: " <> String.duplicate("b", 95) <> "\r\n"
      bytes = status <> String.duplicate(line, 2622) <> "\r\n"

      assert run(pieces(bytes, [70_000])) ==
               {{:error, {:max_header_list_size_exceeded, @max}}, [{:status, 200}]}
    end

    test "a chunk line and the trailer section have 256 KiB at most" do
      head = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n"
      extension = ";a=" <> String.duplicate("b", @max)

      assert run(pieces(head <> "1" <> extension <> "\r\nx\r\n", [100, 1000])) ==
               {{:error, {:response_line_too_long, @max}},
                [{:status, 200}, {:headers, [{"transfer-encoding", "chunked"}]}]}

      trailer = "x-t: " <> String.duplicate("t", @max) <> "\r\n\r\n"

      assert {{:error, {:max_header_list_size_exceeded, @max}}, _events} =
               run(pieces(head <> "0\r\n" <> trailer, [100, 1000]))
    end
  end

  describe "a split" do
    property "gives the same events and the same result as the bytes at once" do
      check all(
              bytes <- response(),
              method <- member_of(["GET", "HEAD"]),
              cuts <- list_of(non_negative_integer(), max_length: 8),
              max_runs: 400
            ) do
        expected = run([bytes], method)
        assert run(pieces(bytes, cuts), method) == expected
        assert run(bytes_one_by_one(bytes), method) == expected
      end
    end

    property "gives each header value and each body with no change" do
      check all(
              values <- list_of(value(), min_length: 1, max_length: 4),
              body <- binary(max_length: 40),
              chunks <- list_of(binary(min_length: 1, max_length: 9), max_length: 4),
              cuts <- list_of(non_negative_integer(), max_length: 6)
            ) do
        fields = for {value, index} <- Enum.with_index(values), do: {"x-#{index}", value}
        head = Enum.map_join(fields, fn {name, value} -> "#{name}: #{value}\r\n" end)

        bytes = "HTTP/1.1 200 OK\r\n#{head}content-length: #{byte_size(body)}\r\n\r\n#{body}"
        headers = fields ++ [{"content-length", Integer.to_string(byte_size(body))}]

        assert {{:done, true, ""}, [{:status, 200}, {:headers, ^headers} | rest]} =
                 run(pieces(bytes, cuts))

        assert rest == if(body == "", do: [:done], else: [{:data, body}, :done])

        chunked =
          "HTTP/1.1 200 OK\r\n#{head}transfer-encoding: chunked\r\n\r\n" <>
            Enum.map_join(
              chunks,
              &(Integer.to_string(byte_size(&1), 16) <> "\r\n" <> &1 <> "\r\n")
            ) <>
            "0\r\n\r\n"

        data = Enum.join(chunks)
        assert {{:done, true, ""}, [_status, _headers | rest]} = run(pieces(chunked, cuts))
        assert rest == if(data == "", do: [:done], else: [{:data, data}, :done])
      end
    end
  end

  describe "the memory" do
    test "a header does not refer to the message of the socket" do
      name = "x-" <> String.duplicate("n", 100)
      value = String.duplicate("v", 100)

      head =
        "HTTP/1.1 200 OK\r\n#{name}: #{value}\r\nX-#{name}: #{value} \r\ncontent-length: 70000\r\n\r\n"

      read = head <> String.duplicate("b", 70_000)

      assert {:ok, _parser, [_status, {:headers, _, headers}, {:data, _, _data}, _done]} =
               Response.parse(Response.new(make_ref(), "GET"), read)

      assert [{^name, ^value}, {"x-" <> ^name, ^value}, {"content-length", "70000"}] = headers

      for {name, value} <- headers, binary <- [name, value] do
        assert :binary.referenced_byte_size(binary) == byte_size(binary)
      end
    end

    property "no header refers to a larger binary, for each split" do
      check all(
              fields <-
                list_of(
                  tuple(
                    {string(?a..?z, min_length: 1, max_length: 100),
                     string(?!..?~, max_length: 200)}
                  ),
                  min_length: 1,
                  max_length: 4
                ),
              cuts <- list_of(non_negative_integer(), max_length: 6)
            ) do
        head = Enum.map_join(fields, fn {name, value} -> "#{name}: #{value}\r\n" end)
        bytes = "HTTP/1.1 200 OK\r\n#{head}content-length: 3\r\n\r\nabc"

        assert {{:done, true, ""}, [_status, {:headers, headers}, {:data, "abc"}, :done]} =
                 run(pieces(bytes, cuts))

        assert headers == fields ++ [{"content-length", "3"}]

        for {name, value} <- headers, binary <- [name, value] do
          assert :binary.referenced_byte_size(binary) == byte_size(binary)
        end
      end
    end
  end

  describe "the cost" do
    # A cost that is linear in the size n is 4 times larger for 4n. The
    # limit 6 is far from 4, and far from the cost of a copy of the line for
    # each read: that cost is more than 10 times larger for 4n.
    @n 32_768

    # The reductions of the parse of the bytes after `prefix`, in reads of
    # one byte.
    defp byte_reads(prefix, bytes) do
      Cost.reductions(fn ->
        {:ok, parser, _events} = Response.parse(Response.new(make_ref(), "GET"), prefix)

        Enum.reduce(bytes_one_by_one(bytes), parser, fn byte, parser ->
          {:ok, parser, _events} = Response.parse(parser, byte)
          parser
        end)
      end)
    end

    test "a line that comes one byte at a time costs linear time" do
      chunked = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n"

      # A status line, a header line, a chunk line, and a trailer line.
      for {prefix, start} <- [
            {"", "HTTP/1.1 200 "},
            {"HTTP/1.1 200 OK\r\n", "x-a: "},
            {chunked, "1;a="},
            {chunked <> "0\r\n", "x-t: "}
          ] do
        line = fn size -> start <> String.duplicate("x", size) end
        small = byte_reads(prefix, line.(@n))
        assert byte_reads(prefix, line.(4 * @n)) < 6 * small, start
      end
    end

    test "many field lines of `Connection` or `Transfer-Encoding` cost linear time" do
      for line <- ["connection: a\r\n", "transfer-encoding: a\r\n"] do
        # An interim response: its fields are read, and it has no body.
        parse = fn count ->
          bytes = "HTTP/1.1 100 Continue\r\n" <> String.duplicate(line, count) <> "\r\n"

          Cost.reductions(fn ->
            {:ok, _parser, [_status, _headers]} =
              Response.parse(Response.new(make_ref(), "GET"), bytes)
          end)
        end

        assert parse.(10_000) < 6 * parse.(2_500), line
      end
    end

    test "many obs-fold lines cost linear time" do
      parse = fn count ->
        bytes =
          "HTTP/1.1 204 No Content\r\nx-a: b\r\n" <> String.duplicate(" c\r\n", count) <> "\r\n"

        Cost.reductions(fn ->
          {:ok, _parser, [_status, {:headers, _ref, [{"x-a", _value}]}, _done]} =
            Response.parse(Response.new(make_ref(), "GET"), bytes)
        end)
      end

      assert parse.(60_000) < 6 * parse.(15_000)
    end

    property "a long line in many small reads gives the same result as the bytes at once" do
      check all(
              sizes <- list_of(integer(0..300), length: 4),
              reads <- list_of(integer(1..40), min_length: 1, max_length: 20)
            ) do
        [reason, value, extension, trailer] = Enum.map(sizes, &String.duplicate("r", &1))

        bytes =
          "HTTP/1.1 200 #{reason}\r\nx-a: #{value}\r\ntransfer-encoding: chunked\r\n\r\n" <>
            "2;a=#{extension}\r\nok\r\n0\r\nx-t: #{trailer}\r\n\r\n"

        assert run(reads(bytes, reads, reads)) == run([bytes])
      end
    end
  end

  # The bytes in reads of the sizes in the list, again and again.
  defp reads("", _sizes, _all), do: []
  defp reads(bytes, [], all), do: reads(bytes, all, all)

  defp reads(bytes, [size | sizes], all) do
    size = min(size, byte_size(bytes))
    <<read::binary-size(^size), rest::binary>> = bytes
    [read | reads(rest, sizes, all)]
  end

  test "tokens/1 gives the tokens of a list in lower case" do
    assert Response.tokens(" Chunked ,, GZIP\t") == {:ok, ["chunked", "gzip"]}
    assert Response.tokens(" , ") == {:error, :empty_token_list}
    assert Response.tokens("a b") == {:error, {:invalid_token_list, "a b"}}
  end

  # A value with no NUL, CR, or LF, and with no whitespace at its ends.
  defp value do
    gen all(bytes <- list_of(member_of(Enum.to_list(1..255) -- [?\n, ?\r]), max_length: 30)) do
      bytes |> IO.iodata_to_binary() |> String.trim_leading(" ") |> trim()
    end
  end

  defp trim(value) do
    trimmed = value |> String.trim(" ") |> String.trim("\t")
    if trimmed == value, do: value, else: trim(trimmed)
  end

  # A response, valid or not: the parts of a response, and sometimes one
  # byte of a different value.
  defp response do
    gen all(
          interim <-
            list_of(member_of(["HTTP/1.1 100 Continue", "HTTP/1.1 103 Hints"]), max_length: 2),
          status <- status_line(),
          fields <- list_of(field(), max_length: 5),
          body <- one_of([chunked(), binary(max_length: 30)]),
          line_end <- member_of(["\r\n", "\r\n", "\n"]),
          change <- one_of([constant(nil), tuple({non_negative_integer(), change_byte()})])
        ) do
      bytes =
        Enum.map_join(interim, &(&1 <> "\r\n\r\n")) <>
          Enum.map_join([status | fields], &(&1 <> line_end)) <> line_end <> body

      case change do
        {position, byte} when bytes != "" ->
          position = rem(position, byte_size(bytes))
          <<before::binary-size(^position), _byte, rest::binary>> = bytes
          before <> <<byte>> <> rest

        _none ->
          bytes
      end
    end
  end

  defp status_line do
    one_of([
      member_of([
        "HTTP/1.1 200 OK",
        "HTTP/1.0 200 OK",
        "HTTP/1.1 204 No Content",
        "HTTP/1.1 304 Not Modified",
        "HTTP/1.1 101 Switching Protocols",
        "HTTP/1.1 404",
        "HTTP/1.0 100 Continue"
      ]),
      map(binary(max_length: 8), &("HTTP/1.1 2" <> &1))
    ])
  end

  defp field do
    gen all(
          name <-
            member_of([
              "content-length",
              "Content-Length",
              "transfer-encoding",
              "connection",
              "x-a",
              "X-B",
              " x-fold",
              "bad name",
              ""
            ]),
          separator <- member_of([": ", ":", ":\t ", " : "]),
          value <-
            one_of([
              member_of(["5", "0", "5, 5", "chunked", "gzip, chunked", "chunked, gzip", "close"]),
              member_of(["keep-alive", "abc", "", "  x  "]),
              binary(max_length: 8)
            ])
        ) do
      name <> separator <> value
    end
  end

  defp chunked do
    gen all(
          chunks <- list_of(binary(min_length: 1, max_length: 6), max_length: 3),
          extension <- member_of(["", ";a", ";a=b", ";a=\"q\\\"x\"", " ;a = b", ";"]),
          trailers <- list_of(member_of(["x-t: 1", " fold", "bad", "x-u:\t2"]), max_length: 2)
        ) do
      Enum.map_join(chunks, fn chunk ->
        Integer.to_string(byte_size(chunk), 16) <> extension <> "\r\n" <> chunk <> "\r\n"
      end) <> "0\r\n" <> Enum.map_join(trailers, &(&1 <> "\r\n")) <> "\r\n"
    end
  end

  defp change_byte, do: member_of([0, ?\r, ?\n, ?\s, ?\t, ?:, ?;, ?", ?0, ?z, 0x80, 0x7F, 0x01])
end
