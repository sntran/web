defmodule Web.Dispatcher.HTTP.HTTP1.RequestTest do
  # The encoder of a request of HTTP/1.1: the bytes, the framing of the
  # body, the errors, and the bytes of `Mint.HTTP1` for each request that
  # Mint accepts.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Dispatcher.HTTP.Conn
  alias Web.Dispatcher.HTTP.HTTP1.Request

  defp encode(method, target, headers, body) do
    case Request.encode(method, target, headers, "example.com", "agent", body) do
      {:ok, bytes, framing} -> {IO.iodata_to_binary(bytes), framing}
      {:error, reason} -> {:error, reason}
    end
  end

  describe "encode/6" do
    test "gives the request line, the default headers, and the headers in their sequence" do
      headers = [{"Accept", "*/*"}, {"x-b", "1"}, {"X-A", "2"}, {"x-b", "3"}]

      assert encode("GET", "/a?b", headers, nil) ==
               {"GET /a?b HTTP/1.1\r\nHost: example.com\r\nUser-Agent: agent\r\n" <>
                  "Accept: */*\r\nx-b: 1\r\nX-A: 2\r\nx-b: 3\r\n\r\n", :identity}
    end

    test "keeps the Host, the User-Agent, and the Content-Length of the header list" do
      headers = [{"User-Agent", "u"}, {"content-length", "1"}, {"HOST", "h"}]

      assert encode("POST", "/", headers, ["a", ?b]) ==
               {"POST / HTTP/1.1\r\nUser-Agent: u\r\ncontent-length: 1\r\nHOST: h\r\n\r\nab",
                :identity}
    end

    test "gives the length of a body of known length" do
      assert encode("PUT", "/", [], ["ab", [?c, "de"]]) ==
               {"PUT / HTTP/1.1\r\nContent-Length: 5\r\nHost: example.com\r\nUser-Agent: agent\r\n\r\nabcde",
                :identity}

      assert {"PUT / HTTP/1.1\r\nContent-Length: 0\r\n" <> _rest, :identity} =
               encode("PUT", "/", [], "")
    end

    test "gives the framing of a body from a stream" do
      start = "POST / HTTP/1.1\r\n"
      defaults = "Host: example.com\r\nUser-Agent: agent\r\n"

      assert encode("POST", "/", [], :stream) ==
               {start <> "Transfer-Encoding: chunked\r\n" <> defaults <> "\r\n", :chunked}

      assert encode("POST", "/", [{"content-length", "3"}], :stream) ==
               {start <> defaults <> "content-length: 3\r\n\r\n", :identity}

      for value <- ["chunked", "gzip, Chunked", "identity"] do
        assert encode("POST", "/", [{"transfer-encoding", value}], :stream) ==
                 {start <> defaults <> "transfer-encoding: #{value}\r\n\r\n", :identity}
      end

      # The fields of Transfer-Encoding are one list. The last field gets
      # the chunked coding last.
      headers = [{"Transfer-Encoding", "gzip"}, {"x-a", "b"}, {"transfer-Encoding", "br"}]

      assert encode("POST", "/", headers, :stream) ==
               {start <>
                  defaults <>
                  "Transfer-Encoding: gzip\r\nx-a: b\r\ntransfer-Encoding: br,chunked\r\n\r\n",
                :chunked}

      headers = [{"transfer-encoding", "gzip"}, {"transfer-encoding", "chunked"}]

      assert encode("POST", "/", headers, :stream) ==
               {start <>
                  defaults <> "transfer-encoding: gzip\r\ntransfer-encoding: chunked\r\n\r\n",
                :identity}

      # A list with no coding (RFC 9110, section 5.6.1).
      assert encode("POST", "/", [{"transfer-encoding", ", "}], :stream) ==
               {start <> defaults <> "transfer-encoding: chunked\r\n\r\n", :chunked}

      # A coding has parameters (RFC 9110, section 10.1.4). A quoted string
      # can have a comma.
      value = ~S(gzip ; a = b; q="x, \"y\"")

      assert encode("POST", "/", [{"transfer-encoding", value}], :stream) ==
               {start <> defaults <> "transfer-encoding: #{value},chunked\r\n\r\n", :chunked}

      # The chunked coding has no parameter (RFC 9112, section 7.1).
      for value <- ["a b", "chunked; a=b", "gzip; a", "gzip; a=", ~S(gzip; a="b), "gzip;; a=b"] do
        assert encode("POST", "/", [{"transfer-encoding", value}], :stream) ==
                 {:error, {:invalid_token_list, value}}
      end

      # A coding starts with a byte that is not a token character.
      for value <- ["@", "gzip, @", ~S("gzip"), "gzip, ;a=b", "gzip,\x7F"] do
        assert encode("POST", "/", [{"transfer-encoding", value}], :stream) ==
                 {:error, {:invalid_token_list, value}}
      end

      headers = [{"transfer-encoding", "gzip"}, {"transfer-encoding", "a b"}]

      assert encode("POST", "/", headers, :stream) ==
               {:error, {:invalid_token_list, "gzip, a b"}}
    end

    test "gives no Content-Length to a body whose last transfer coding is chunked (RFC 9112, section 6.2)" do
      start = "POST / HTTP/1.1\r\nHost: example.com\r\nUser-Agent: agent\r\n"
      body = "3\r\nabc\r\n0\r\n\r\n"

      for value <- ["chunked", "gzip, Chunked"] do
        assert encode("POST", "/", [{"transfer-encoding", value}], body) ==
                 {start <> "transfer-encoding: #{value}\r\n\r\n" <> body, :identity}
      end

      # The caller gives the framing of the body only with chunked as the
      # last coding.
      for value <- ["gzip", "chunked, gzip", "a b"] do
        assert encode("POST", "/", [{"transfer-encoding", value}], "abc") ==
                 {"POST / HTTP/1.1\r\nContent-Length: 3\r\nHost: example.com\r\n" <>
                    "User-Agent: agent\r\ntransfer-encoding: #{value}\r\n\r\nabc", :identity}
      end
    end

    test "refuses a method that is not a token" do
      for method <- ["", "GE T", "GET\r\n", "GÉT"] do
        assert encode(method, "/", [], nil) == {:error, {:invalid_request_method, method}}
      end
    end

    test "refuses a target that is empty or has a byte that is not visible ASCII" do
      for target <- ["", "/a b", "/a\r\nx", "/\x7F", "/é", "/\t"] do
        assert encode("GET", target, [], nil) == {:error, {:invalid_request_target, target}}
      end

      assert {"GET /a|b{}\"<>^`\\ HTTP/1.1\r\n" <> _rest, :identity} =
               encode("GET", "/a|b{}\"<>^`\\", [], nil)
    end

    test "refuses a header name that is not a token" do
      for name <- ["", "a b", "a:", "é", "a\r\nb"] do
        assert encode("GET", "/", [{name, "v"}], nil) == {:error, {:invalid_header_name, name}}
      end
    end

    test "refuses a header value with NUL, CR, or LF" do
      for value <- ["a\0b", "a\rb", "a\nb", "\r\n"] do
        assert encode("GET", "/", [{"X-A", value}], nil) ==
                 {:error, {:invalid_header_value, "X-A", value}}
      end
    end

    # The Fetch Standard keeps the names of the header list on HTTP/1.1.
    # The default fields go before the header list.
    property "sends each name in its case" do
      check all(headers <- list_of(header(), max_length: 6)) do
        assert {bytes, :identity} = encode("GET", "/", headers, nil)
        [_line | lines] = bytes |> String.trim_trailing("\r\n") |> String.split("\r\n")

        assert Enum.take(lines, -length(headers)) ==
                 for({name, value} <- headers, do: "#{name}: #{value}")
      end
    end

    # The generator makes the value from the permitted bytes only. A filter
    # of random binaries removes most long values, and StreamData stops
    # when it removes too many values one after the other.
    property "sends each other byte of a header value with no change" do
      check all(
              codes <- list_of(member_of(Enum.to_list(0..255) -- [0, ?\r, ?\n])),
              value = :erlang.list_to_binary(codes)
            ) do
        assert {bytes, :identity} = encode("GET", "/", [{"x-v", value}], nil)
        assert bytes =~ "\r\nx-v: " <> value <> "\r\n\r\n"
      end
    end

    property "refuses each value with NUL, CR, or LF" do
      check all(
              before <- binary(),
              byte <- member_of([0, ?\r, ?\n]),
              rest <- binary()
            ) do
        value = before <> <<byte>> <> rest

        assert encode("GET", "/", [{"x-v", value}], nil) ==
                 {:error, {:invalid_header_value, "x-v", value}}
      end
    end
  end

  describe "chunk/2" do
    test "gives the bytes of a piece and of the end of the body" do
      assert Request.chunk(:identity, "abc") == "abc"
      assert Request.chunk(:identity, :eof) == []
      assert IO.iodata_to_binary(Request.chunk(:chunked, ["ab", ?c])) == "3\r\nabc\r\n"
      assert IO.iodata_to_binary(Request.chunk(:chunked, :binary.copy("x", 26))) =~ ~r/^1A\r\n/
      assert Request.chunk(:chunked, ["", []]) == []
      assert Request.chunk(:chunked, :eof) == "0\r\n\r\n"
    end
  end

  describe "the bytes on the network" do
    # A request that Mint accepts: a method and names of tokens, values of
    # visible ASCII, SP, and HTAB, and a target of URL bytes.
    property "are the bytes of Mint.HTTP1" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)

      check all(
              method <- member_of(["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "X-M"]),
              target <- target(),
              headers <- list_of(header(), max_length: 6),
              body <- body(),
              hostname <- member_of(["localhost", "example.com"]),
              max_runs: 60
            ) do
        argument = if match?({:stream, _chunks}, body), do: :stream, else: body
        chunks = if match?({:stream, _chunks}, body), do: elem(body, 1), else: []
        options = [hostname: hostname, protocols: [:http1], mode: :passive]

        mint =
          wire(listener, fn ->
            {:ok, conn} =
              Mint.HTTP.connect(
                :http,
                "127.0.0.1",
                port,
                [skip_target_validation: true] ++ options
              )

            send_all(Mint.HTTP, conn, method, target, headers, argument, chunks)
          end)

        library =
          wire(listener, fn ->
            {:ok, conn} = Conn.connect(:http, "127.0.0.1", port, options)
            send_all(Conn, conn, method, target, headers, argument, chunks)
          end)

        # The default `User-Agent` value is the only difference: Mint sends
        # its names in lower case, thus the names of the library go to lower
        # case here.
        {mint_result, mint_bytes} = mint

        mint_bytes =
          String.replace(
            mint_bytes,
            "user-agent: mint/#{Application.spec(:mint, :vsn)}\r\n",
            "user-agent: #{Web.Dispatcher.HTTP.user_agent()}\r\n",
            global: false
          )

        {library_result, library_bytes} = library
        assert {library_result, lower_names(library_bytes)} == {mint_result, mint_bytes}
      end

      :gen_tcp.close(listener)
    end
  end

  defp send_all(module, conn, method, target, headers, body, chunks) do
    case module.request(conn, method, target, headers, body) do
      {:ok, conn, ref} when body == :stream ->
        conn =
          Enum.reduce(chunks ++ [:eof], conn, fn chunk, conn ->
            {:ok, conn} = module.stream_request_body(conn, ref, chunk)
            conn
          end)

        {:sent, conn}

      {:ok, conn, _ref} ->
        {:sent, conn}

      # The error of Mint, and the error of the library.
      {:error, conn, %{reason: reason}} ->
        {{:error, reason}, conn}

      {:error, conn, {:http1, reason}} ->
        {{:error, reason}, conn}
    end
  end

  # The bytes of a request with the names of its fields in lower case.
  defp lower_names(bytes) do
    case String.split(bytes, "\r\n\r\n", parts: 2) do
      [head, body] ->
        [line | lines] = String.split(head, "\r\n")

        lines =
          for line <- lines do
            [name, value] = String.split(line, ":", parts: 2)
            String.downcase(name, :ascii) <> ":" <> value
          end

        Enum.join([line | lines], "\r\n") <> "\r\n\r\n" <> body

      # The error of a request that is not sent.
      [""] ->
        ""
    end
  end

  # The bytes that the server gets from one connection: the client sends,
  # then closes.
  defp wire(listener, fun) do
    {result, conn} = fun.()
    {:ok, socket} = :gen_tcp.accept(listener, 1_000)
    {:ok, _conn} = close(conn)
    {result, read_all(socket, "")}
  end

  defp close(%Mint.HTTP1{} = conn), do: Mint.HTTP.close(conn)
  defp close(conn), do: Conn.close(conn)

  defp read_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 1_000) do
      {:ok, data} -> read_all(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end

  defp target do
    gen all(
          segments <-
            list_of(string(Enum.concat([?a..?z, ?0..?9, ~c"-._~%!$&'()*+,;=:@|"]), max_length: 6),
              min_length: 1,
              max_length: 3
            ),
          query <-
            one_of([constant(""), map(string(:alphanumeric, max_length: 5), &("?a=" <> &1))])
        ) do
      "/" <> Enum.join(segments, "/") <> query
    end
  end

  defp header do
    name =
      one_of([
        member_of([
          "host",
          "Host",
          "user-agent",
          "content-length",
          "transfer-encoding",
          "Accept"
        ]),
        string(Enum.concat([?a..?z, ?A..?Z, ?0..?9, ~c"!#$%&'*+-.^_`|~"]),
          min_length: 1,
          max_length: 8
        )
      ])

    value =
      one_of([
        member_of(["chunked", "gzip", "gzip, br", "identity", "5", ""]),
        string(Enum.concat([0x20..0x7E, [?\t]]), max_length: 12)
      ])

    tuple({name, value})
  end

  defp body do
    one_of([
      constant(nil),
      binary(max_length: 20),
      list_of(binary(max_length: 5), max_length: 3),
      map(list_of(binary(max_length: 5), max_length: 3), &{:stream, &1})
    ])
  end
end
