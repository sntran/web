defmodule Web.WPT.QuickJS.ServerTest do
  # The server of WPT of the QuickJS runner: the substitution, the pipes,
  # the HTTP server, the stash, the host names, and the handlers. See
  # `Web.Test.QuickJS.Server`. Many examples come from the tests of
  # `wptserve` (`tools/wptserve/tests/functional/test_pipes.py`).
  #
  # The files of each server are in a map: the tests need no network.
  use ExUnit.Case, async: true

  alias Web.Test.QuickJS.Handlers
  alias Web.Test.QuickJS.Server
  alias Web.Test.QuickJS.Server.Pipes
  alias Web.Test.QuickJS.Server.Response
  alias Web.Test.QuickJS.Server.Substitution

  @subject "This file is used to verify expected behavior of the `file_hash` \"sub\"\nfunction.\n"

  @files %{
    "document.txt" => "This is a test document\n",
    "sub.txt" => "{{host}} {{domains[]}} {{ports[http][0]}}",
    "sub_var.sub.txt" =>
      "{{$first:host}} {{$second:ports[http][0]}} A {{$second}} B {{$first}} C\n",
    "sub_location.sub.txt" =>
      "host: {{location[host]}}\nhostname: {{location[hostname]}}\npath: {{location[path]}}\n" <>
        "port: {{location[port]}}\nquery: {{location[query]}}\nserver: {{location[server]}}\n",
    "sub_params.txt" => "{{GET[plus pct-20 pct-3D=]}}\n",
    "sub_headers.txt" => "{{headers[X-Test]}}\n",
    "sub_header_or_default.sub.txt" =>
      "{{header_or_default(X-Present, present-default)}}\n{{header_or_default(X-Absent, absent-default)}}\n",
    "sub_url_base.sub.txt" => "Before {{url_base}} After\n",
    "sub_uuid.sub.txt" => "Before {{uuid()}} After\n",
    "sub_file_hash.sub.txt" =>
      "md5: {{file_hash(md5, sub_file_hash_subject.txt)}}\n" <>
        "sha1: {{file_hash(sha1, sub_file_hash_subject.txt)}}\n" <>
        "sha256: {{file_hash(sha256, sub_file_hash_subject.txt)}}\n",
    "sub_file_hash_subject.txt" => @subject,
    "page.sub.html" => "<p>{{GET[a]}}</p>",
    "dir/__dir__.headers" => "X-Dir: 1\n",
    "dir/file.js" => "x",
    "dir/file.js.headers" => "X-File: 2\nContent-Type: text/x-test\n",
    "dir/subbed.txt" => "y",
    "dir/subbed.txt.sub.headers" => "X-Port: {{ports[http][0]}}\n",
    "dir/raw.asis" => "HTTP/1.1 280 HELLO\nfoo: 1\nfoo: 2\n"
  }

  defp start_server(files \\ @files) do
    server = Server.start(read: &Map.fetch(files, &1))
    on_exit(fn -> Server.stop(server) end)
    server
  end

  # An HTTP/1.1 exchange on a new connection, with the bytes of the request
  # as they are. The response is all the bytes until the server closes the
  # connection: each request has `Connection: close`, or the response has
  # no length.
  defp exchange(server, request, port \\ nil) do
    port = port || hd(server.ports["http"])
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    # The server can close the connection before it reads all the bytes.
    _ = :gen_tcp.send(socket, request)
    read_all(socket, "")
  end

  defp read_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, bytes} -> read_all(socket, acc <> bytes)
      {:error, reason} when reason in [:closed, :econnreset] -> acc
    end
  end

  defp recv_head(socket, acc) do
    if String.ends_with?(acc, "\r\n\r\n") do
      acc
    else
      {:ok, bytes} = :gen_tcp.recv(socket, 0, 10_000)
      recv_head(socket, acc <> bytes)
    end
  end

  defp get(server, target, headers \\ []) do
    lines = Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end)

    response =
      exchange(server, [
        "GET #{target} HTTP/1.1\r\nHost: web-platform.test:#{hd(server.ports["http"])}\r\n",
        lines,
        "Connection: close\r\n\r\n"
      ])

    parse(response)
  end

  defp parse(response) do
    [head, body] = String.split(response, "\r\n\r\n", parts: 2)
    [status_line | lines] = String.split(head, "\r\n")

    headers =
      Enum.map(lines, fn line ->
        [name, value] = String.split(line, ": ", parts: 2)
        {String.downcase(name), value}
      end)

    %{status_line: status_line, headers: headers, body: body}
  end

  defp header(%{headers: headers}, name) do
    case for({^name, value} <- headers, do: value) do
      [] -> nil
      values -> Enum.join(values, ", ")
    end
  end

  defp context(server, url, headers \\ []),
    do: %{config: server.config, url: url, headers: headers, file: server.read}

  describe "the substitution" do
    test "gives the host, the domains, and the ports" do
      server = start_server()
      port = hd(server.ports["http"])

      assert get(server, "/sub.txt?pipe=sub").body ==
               "web-platform.test web-platform.test #{port}"

      context = context(server, "http://web-platform.test:#{port}/x")

      assert Substitution.template(
               "{{domains[www2]}} {{hosts[alt][]}} {{hosts[alt][www2]}} {{domains[élève]}}",
               context
             ) ==
               "www2.web-platform.test not-web-platform.test www2.not-web-platform.test " <>
                 "xn--lve-6lad.web-platform.test"
    end

    test "keeps the value of a variable" do
      server = start_server()
      port = hd(server.ports["http"])

      assert get(server, "/sub_var.sub.txt").body ==
               "web-platform.test #{port} A #{port} B web-platform.test C\n"
    end

    test "gives the parts of the URL of the request" do
      server = start_server()
      port = hd(server.ports["http"])

      assert get(server, "/sub_location.sub.txt?query_string").body == """
             host: web-platform.test:#{port}
             hostname: web-platform.test
             path: /sub_location.sub.txt
             port: #{port}
             query: ?query_string
             server: http://web-platform.test:#{port}
             """
    end

    test "gives a parameter of the query, the headers, and the base of the URLs" do
      server = start_server()

      query = "plus+pct-20%20pct-3D%3D=PLUS+PCT-20%20PCT-3D%3D&pipe=sub"
      assert get(server, "/sub_params.txt?" <> query).body == "PLUS PCT-20 PCT-3D=\n"
      assert get(server, "/sub_headers.txt?pipe=sub", [{"X-Test", "PASS"}]).body == "PASS\n"

      assert get(server, "/sub_header_or_default.sub.txt", [{"X-Present", "OK"}]).body ==
               "OK\nabsent-default\n"

      assert get(server, "/sub_url_base.sub.txt").body == "Before / After\n"
      assert get(server, "/sub_url_base.sub.txt?pipe=slice(5,10)").body == "e / A"
    end

    test "gives a UUID and the hash of a file" do
      server = start_server()

      assert get(server, "/sub_uuid.sub.txt").body =~
               ~r/^Before [a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12} After$/

      assert get(server, "/sub_file_hash.sub.txt").body == """
             md5: JmI1W8fMHfSfCarYOSxJcw==
             sha1: nqpWqEw4IW8NjD6R375gtrQvtTo=
             sha256: G6Ljg1uPejQxqFmvFOcV/loqnjPTW5GSOePOfM/u0jw=
             """
    end

    test "escapes HTML in a markup file, and not in another file" do
      server = start_server()

      assert get(server, "/page.sub.html?a=%3Cb%3E%26%22'").body ==
               "<p>&lt;b&gt;&amp;&quot;&#x27;</p>"

      assert Substitution.template("{{GET[a]}}", context(server, "http://h:1/?a=%3C"), "none") ==
               "<"
    end

    test "fails for an expression that is not correct" do
      server = start_server()
      context = context(server, "http://web-platform.test:1/x")

      for expression <- [
            "{{nothing}}",
            "{{headers[X-Absent]}}",
            "{{ports[none]}}",
            "{{ports[http][9]}}",
            "{{host[0]}}",
            "{{file_hash(crc, document.txt)}}",
            "{{file_hash(md5, none.txt)}}"
          ] do
        assert_raise ArgumentError, fn -> Substitution.template(expression, context) end
      end

      response = get(server, "/sub.txt?pipe=sub|status(999)|nothing")
      assert response.status_line == "HTTP/1.1 500 Internal Server Error"
      assert %{"error" => %{"code" => 500}} = JSON.decode!(response.body)
    end

    test "keeps the errors of the handlers, in their sequence" do
      read = fn
        "first.txt" -> raise "The download failed."
        "second.txt" -> exit(:closed)
        _path -> :error
      end

      server = Server.start(read: read)
      on_exit(fn -> Server.stop(server) end)
      assert Server.errors(server) == []

      for path <- ["/first.txt", "/none.txt", "/second.txt"], do: get(server, path)

      assert Server.errors(server) == [
               "GET /first.txt: The download failed.",
               "GET /second.txt: exit: :closed"
             ]
    end

    test "reads the query and the headers as wptserve does" do
      assert Substitution.query("http://h/p?a=1&b&a=2&c=%E2%82%AC+x#f") ==
               [{"a", "1"}, {"b", ""}, {"a", "2"}, {"c", "€ x"}]

      assert Substitution.query("http://h/p") == []
      assert Substitution.percent_decode("a%2Fb%zz%4") == "a/b%zz%4"
      assert Substitution.header([{"X-A", "1 "}, {"x-a", " 2"}], "x-A") == "1, 2"
      assert Substitution.header([{"X-A", "1 "}], "x-a") == "1 "
      assert Substitution.header([], "x-a") == nil
    end
  end

  describe "the pipes" do
    test "read the functions and their arguments, with escapes" do
      assert Pipes.parse("status(404)|header(X-A,1,true)") ==
               [{"status", ["404"]}, {"header", ["X-A", "1", "true"]}]

      assert Pipes.parse(~S"header(A,a\,b\)\n)|gzip") == [
               {"header", ["A", "a,b)\n"]},
               {"gzip", []}
             ]

      assert Pipes.parse("|sub|") == [{"sub", []}]
    end

    test "change the status and the headers" do
      server = start_server()

      response =
        get(
          server,
          "/document.txt?pipe=status(202)|header(X-Test,PASS)|header(Content-Type,text/html)"
        )

      assert response.status_line == "HTTP/1.1 202 Accepted"
      assert header(response, "x-test") == "PASS"
      assert header(response, "content-type") == "text/html"

      response = get(server, "/document.txt?pipe=header(X-A,1)|header(X-A,2,True)")
      assert header(response, "x-a") == "1, 2"

      query = ~S"pipe=header(Expires,Thu\,%2014%20Aug%201986%2018:00:00%20GMT)"

      assert header(get(server, "/document.txt?" <> query), "expires") ==
               "Thu, 14 Aug 1986 18:00:00 GMT"

      query = ~S"pipe=header(User-Agent,Mozilla/5.0%20(X11;%20Linux%20x86_64;%20rv:12.0\)"

      assert header(get(server, "/document.txt?" <> query), "user-agent") ==
               "Mozilla/5.0 (X11; Linux x86_64; rv:12.0)"
    end

    test "take a slice of the content, and compress it" do
      server = start_server()
      assert get(server, "/document.txt?pipe=slice(1,10)").body == "his is a "
      assert get(server, "/document.txt?pipe=slice(1)").body == "his is a test document\n"
      assert get(server, "/document.txt?pipe=slice(null,10)").body == "This is a "
      assert get(server, "/document.txt?pipe=slice(-4)").body == "ent\n"

      response = get(server, "/document.txt?pipe=gzip")
      assert header(response, "content-encoding") == "gzip"
      assert :zlib.gunzip(response.body) == "This is a test document\n"
    end

    test "trickle the content in parts, with delays, and set the cache headers" do
      response = Response.new(nil, "GET")

      parts = fn delays, content ->
        Pipes.run("trickle(#{delays})", %{response | content: content}, %{}).content
      end

      assert parts.("1:d2:5:d1:r2", "This is a test document\n") ==
               [
                 "T",
                 {:sleep, 2000},
                 "his i",
                 {:sleep, 1000},
                 "s a t",
                 {:sleep, 1000},
                 "est d",
                 {:sleep, 1000},
                 "ocume",
                 {:sleep, 1000},
                 "nt\n",
                 {:sleep, 1000}
               ]

      assert parts.("2:d0.01", "abcd") == ["ab", {:sleep, 10}, "cd"]
      assert parts.("d1:d1", "ab") == [{:sleep, 2000}, "ab"]

      server = start_server()
      response = get(server, "/document.txt?pipe=trickle(d0.01)")
      assert response.body == "This is a test document\n"
      assert header(response, "cache-control") == "no-cache, no-store, must-revalidate"
      assert header(response, "pragma") == "no-cache"
      assert header(response, "expires") == "0"
      assert header(response, "content-length") == nil

      assert_raise ArgumentError, fn -> parts.("1:r3", "ab") end
      assert_raise ArgumentError, fn -> parts.("d1:r2", "ab") end
    end

    test "fail for an unknown pipe or a value that is not correct" do
      for pipe <- ["nothing", "header(A,1,maybe)", "header(A,€)"] do
        assert_raise ArgumentError, fn -> Pipes.run(pipe, Response.new(nil, "GET"), %{}) end
      end
    end
  end

  describe "the server" do
    test "gives a file with its headers files and with no length" do
      server = start_server()
      response = get(server, "/dir/file.js")

      assert response.status_line == "HTTP/1.1 200 OK"
      assert response.body == "x"
      assert header(response, "x-dir") == "1"
      assert header(response, "x-file") == "2"
      assert header(response, "content-type") == "text/x-test"
      assert header(response, "server") == "wptserve"
      assert header(response, "date") =~ ~r/^\w{3}, \d{2} \w{3} \d{4} \d{2}:\d{2}:\d{2} GMT$/
      assert header(response, "content-length") == nil

      response = get(server, "/dir/subbed.txt")
      assert header(response, "content-type") == "text/plain"
      assert header(response, "x-port") == "#{hd(server.ports["http"])}"
    end

    test "gives the status 404 for a missing file and a path with .." do
      server = start_server()
      assert get(server, "/none.txt").status_line == "HTTP/1.1 404 Not Found"
      assert get(server, "/dir/../document.txt").status_line == "HTTP/1.1 404 Not Found"
      assert get(server, "/none.py").status_line == "HTTP/1.1 404 Not Found"
    end

    test "keeps the connection for a response with a length" do
      server = start_server()
      host = "Host: web-platform.test\r\n"

      response =
        exchange(server, [
          "GET /fetch/api/resources/status.py?content=a HTTP/1.1\r\n#{host}\r\n",
          "GET /fetch/api/resources/status.py?content=b HTTP/1.1\r\n#{host}Connection: close\r\n\r\n"
        ])

      assert [_first, "a" <> _second, "b"] = String.split(response, "\r\n\r\n")
    end

    test "reads a body with a length and a chunked body" do
      server = start_server()

      response =
        exchange(
          server,
          "POST /fetch/api/resources/echo-content.py HTTP/1.1\r\nContent-Length: 3\r\nConnection: close\r\n\r\nabc"
        )

      assert parse(response).body == "abc"

      chunked =
        "POST /fetch/api/resources/echo-content.py HTTP/1.1\r\nTransfer-Encoding: chunked\r\n" <>
          "Connection: close\r\n\r\n3;x=y\r\nabc\r\n2\r\nde\r\n0\r\nTrailer: 1\r\n\r\n"

      response = parse(exchange(server, chunked))
      assert response.body == "abcde"
      assert header(response, "x-request-content-length") == "NO"
    end

    test "refuses a request that is not correct" do
      server = start_server()

      for request <- [
            "GET /\r\n\r\n",
            "GET / HTTP/2\r\n\r\n",
            "GET / HTTP/1.1\r\nNo colon\r\n\r\n"
          ] do
        assert parse(exchange(server, request)).status_line == "HTTP/1.1 400 Bad Request"
      end

      assert exchange(server, "POST / HTTP/1.1\r\nContent-Length: x\r\n\r\n") == ""
      assert exchange(server, "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\nz\r\n") == ""
    end

    test "is a proxy: a target in the absolute form gives the resource of its URL" do
      server = start_server()

      # The URL comes from the target, not from the header `Host`.
      response =
        exchange(
          server,
          "GET http://bad-port.wpt:30303/sub_location.sub.txt?a HTTP/1.1\r\n" <>
            "Host: web-platform.test\r\nConnection: close\r\n\r\n"
        )

      assert parse(response).body == """
             host: bad-port.wpt:30303
             hostname: bad-port.wpt
             path: /sub_location.sub.txt
             port: 30303
             query: ?a
             server: http://bad-port.wpt:30303
             """

      response = exchange(server, "GET http://bad-port.wpt HTTP/1.1\r\nConnection: close\r\n\r\n")
      assert parse(response).status_line == "HTTP/1.1 404 Not Found"
    end

    test "is a proxy: CONNECT gives the status 200, and the server reads the next requests" do
      server = start_server()

      response =
        exchange(server, [
          "CONNECT bad-port-22.wpt:22 HTTP/1.1\r\nHost: bad-port-22.wpt:22\r\n\r\n",
          "GET /document.txt HTTP/1.1\r\nHost: bad-port-22.wpt:22\r\nConnection: close\r\n\r\n"
        ])

      [connect, rest] = String.split(response, "\r\n\r\n", parts: 2)
      connect = parse(connect <> "\r\n\r\n")

      assert connect.status_line == "HTTP/1.1 200 OK"
      assert header(connect, "server") == "wptserve"
      assert header(connect, "content-length") == nil
      assert parse(rest).body == "This is a test document\n"
    end

    test "gives the bytes of an .asis file with no change, and closes the connection" do
      server = start_server()

      assert exchange(server, "GET /dir/raw.asis HTTP/1.1\r\n\r\n") ==
               "HTTP/1.1 280 HELLO\nfoo: 1\nfoo: 2\n"

      assert get(server, "/dir/none.asis").status_line == "HTTP/1.1 404 Not Found"
    end

    test "closes each connection of an HTTPS port" do
      server = start_server()
      assert exchange(server, "GET / HTTP/1.1\r\n\r\n", hd(server.ports["https"])) == ""
    end

    test "is not idle while a handler waits" do
      server = start_server()
      port = hd(server.ports["http"])
      assert Server.idle?(server)

      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

      :ok =
        :gen_tcp.send(socket, "GET /fetch/api/resources/trickle.py?ms=1&count=2 HTTP/1.1\r\n\r\n")

      assert read_all(socket, "") =~ "TEST_TRICKLE\nTEST_TRICKLE\n"

      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

      :ok =
        :gen_tcp.send(
          socket,
          "GET /fetch/api/resources/infinite-slow-response.py HTTP/1.1\r\n\r\n"
        )

      {:ok, _bytes} = :gen_tcp.recv(socket, 0, 10_000)
      refute Server.idle?(server)
      :ok = :gen_tcp.close(socket)
    end

    test "gives the host names of WPT the loopback address" do
      server = start_server()

      for name <- Server.host_names() do
        assert {:ok, [{127, 0, 0, 1}]} = :inet.getaddrs(String.to_charlist(name), :inet)
        assert {:error, _reason} = :inet.getaddrs(String.to_charlist(name), :inet6)
      end

      assert {:ok, [{127, 0, 0, 1} | _rest]} = :inet.getaddrs(~c"localhost", :inet)
      assert [:file | _rest] = :inet_db.res_option(:lookup)
      assert Server.origin(server) == "http://web-platform.test:#{hd(server.ports["http"])}"
    end

    # A machine can have a proxy in its environment variables: the requests to
    # the server of a run must not go to it.
    test "gives the hosts of WPT no proxy" do
      _server = start_server()
      hosts = "no_proxy" |> System.get_env() |> String.split(",")

      assert Enum.count(hosts, &(&1 == "web-platform.test")) == 1
      assert Enum.count(hosts, &(&1 == "not-web-platform.test")) == 1
    end
  end

  describe "the stash" do
    test "keeps one value for a key, and a take removes it" do
      server = start_server()
      key = "0f2a3c4d-5e6f-4a8b-9c0d-1e2f3a4b5c6d"

      put = fn value ->
        get(server, "/fetch/api/resources/stash-put.py?key=#{key}&value=#{value}")
      end

      take = fn -> get(server, "/fetch/api/resources/stash-take.py?key=#{key}") end

      assert put.("%E9").body == "done"
      assert put.("again").status_line == "HTTP/1.1 500 Internal Server Error"

      response = take.()
      assert response.body == ~S("\u00e9")
      assert header(response, "content-type") == "application/json"
      assert header(response, "access-control-allow-origin") == "*"
      assert take.().body == "null"

      assert get(server, "/fetch/api/resources/stash-take.py?key=x").status_line ==
               "HTTP/1.1 500 Internal Server Error"
    end

    test "has a different value for each path, and takes each form of a UUID" do
      server = start_server()
      request = %Web.Test.QuickJS.Server.Request{path: "/a/b.py", server: server}

      assert :ok = Server.stash_put(request, "{0F2A3C4D5E6F4A8B9C0D1E2F3A4B5C6D}", 1)
      assert :ok = Server.stash_put(request, "0f2a3c4d-5e6f-4a8b-9c0d-1e2f3a4b5c6d", 2, "/a/")
      assert Server.stash_take(request, "urn:uuid:0f2a3c4d-5e6f-4a8b-9c0d-1e2f3a4b5c6d") == 1
      assert Server.stash_take(request, "0f2a3c4d5e6f4a8b9c0d1e2f3a4b5c6d", "/a/") == 2
    end
  end

  describe "the handlers" do
    test "status.py gives the code and the message of the query" do
      server = start_server()

      response =
        get(server, "/fetch/api/resources/status.py?code=201&text=Nice&content=x&type=text/a")

      assert response.status_line == "HTTP/1.1 201 Nice"
      assert response.body == "x"
      assert header(response, "content-type") == "text/a"
      assert header(response, "x-request-method") == "GET"
      assert header(response, "content-length") == "1"
      assert get(server, "/fetch/api/resources/status.py").status_line == "HTTP/1.1 200 OMG"
    end

    test "inspect-headers.py and echo-header-bytes.py give the headers of the request" do
      server = start_server()
      headers = [{"X-A", "1"}, {"X-B", "é"}]

      response =
        get(server, "/fetch/api/resources/inspect-headers.py?headers=x-a|x-c&cors", headers)

      assert header(response, "x-request-x-a") == "1"
      assert header(response, "x-request-x-c") == nil
      assert header(response, "access-control-expose-headers") == "x-request-x-a, x-request-x-c"
      assert header(response, "access-control-allow-headers") == "host, x-a, x-b, connection"

      response = get(server, "/fetch/api/resources/echo-header-bytes.py?headers=x-b|x-c", headers)
      assert response.body == "x-b: c3a9\nx-c: "
    end

    test "cache.py keeps the validation headers of each request" do
      server = start_server()
      token = "0f2a3c4d-5e6f-4a8b-9c0d-1e2f3a4b5c6d"
      url = "/fetch/api/request/resources/cache.py?token=#{token}&tag=t&content=c"

      response = get(server, url)
      assert response.body == "c"
      assert header(response, "etag") == ~S("t")

      response = get(server, url, [{"If-None-Match", ~S("t")}, {"Pragma", "no-cache"}])
      assert response.status_line == "HTTP/1.1 304 Not Modified"

      response = get(server, url <> "&redirect=/x")
      assert response.status_line == "HTTP/1.1 302 Redirect"
      assert header(response, "location") == "/x"

      assert get(server, "/fetch/api/request/resources/cache.py?token=#{token}&querystate").body ==
               ~S([{}, {"If-None-Match": "\"t\"", "Pragma": "no-cache"}, {}])
    end

    test "redirect.py adds the query and the count to the location" do
      server = start_server()
      token = "0f2a3c4d-5e6f-4a8b-9c0d-1e2f3a4b5c6d"

      url =
        "/fetch/api/resources/redirect.py?location=%2Fa%3Fb%3D1&token=#{token}&redirect_status=307"

      response = get(server, url)
      assert response.status_line == "HTTP/1.1 307 Temporary Redirect"

      assert header(response, "location") ==
               "/a?b=1&location=%2Fa%3Fb%3D1&token=#{token}&redirect_status=307&count=1"

      assert header(get(server, url), "location") =~ ~r/&count=2$/
      assert header(get(server, url <> "&simple"), "location") == "/a?b=1"
    end

    test "redirect-empty-location.py gives an empty location" do
      server = start_server()
      path = "/fetch/api/resources/redirect-empty-location.py"

      assert get(server, path).status_line == "HTTP/1.1 302 Found"
      response = get(server, path <> "?status=308")
      assert response.status_line =~ "HTTP/1.1 308 "
      assert header(response, "location") == ""
    end

    test "method.py gives the method, the entity headers, and the body" do
      server = start_server()

      response =
        exchange(
          server,
          "PUT /fetch/api/resources/method.py?cors HTTP/1.1\r\nContent-Length: 2\r\n" <>
            "Content-Language: en\r\nConnection: close\r\n\r\nab"
        )
        |> parse()

      assert response.body == "ab"
      assert header(response, "x-request-method") == "PUT"
      assert header(response, "x-request-content-length") == "2"
      assert header(response, "x-request-content-language") == "en"
      assert header(response, "x-request-content-type") == "NO"
      assert header(response, "access-control-allow-origin") == "*"

      response = get(server, "/fetch/api/resources/method.py")
      assert header(response, "x-request-method") == "GET"
      assert header(response, "access-control-allow-origin") == nil
    end

    test "clean-stash.py takes the value of its own path" do
      server = start_server()
      key = "0f2a3c4d-5e6f-4a8b-9c0d-1e2f3a4b5c6d"
      path = "/fetch/api/resources/clean-stash.py"
      request = %Web.Test.QuickJS.Server.Request{path: path, server: server}
      :ok = Server.stash_put(request, key, false)

      assert get(server, "#{path}?token=#{key}").body == "1"
      assert get(server, "#{path}?token=#{key}").body == "0"
    end

    test "fetch/api/resources/cache.py gives the status 304 for its tag" do
      server = start_server()
      response = get(server, "/fetch/api/resources/cache.py")
      assert response.status_line == "HTTP/1.1 200 OK"
      assert response.body == "lorem ipsum dolor sit amet"
      assert header(response, "x-http-status") == nil

      etag = header(response, "etag")
      response = get(server, "/fetch/api/resources/cache.py", [{"If-None-Match", etag}])
      assert response.status_line == "HTTP/1.1 304 Not Modified"
      assert header(response, "x-http-status") == "304"
    end

    test "bad-chunk-encoding.py gives correct chunks, then bytes that are not a chunk" do
      server = start_server()
      response = get(server, "/fetch/api/resources/bad-chunk-encoding.py?ms=1&count=2")

      assert header(response, "transfer-encoding") == "chunked"
      assert response.body == "a\r\nTEST_CHUNK\r\na\r\nTEST_CHUNK\r\ngarbage"
    end

    test "echo-headers.py and parse-headers.py give header fields with no change" do
      server = start_server()

      assert get(server, "/xhr/resources/echo-headers.py", [{"X-aB", "1, 2"}]).body ==
               "Host: web-platform.test:#{hd(server.ports["http"])}\nX-aB: 1, 2\n" <>
                 "Connection: close\n\n"

      response = get(server, "/xhr/resources/parse-headers.py?my-custom-header=x%00x")
      assert header(response, "my-custom-header") == "x\0x"
      response = get(server, "/xhr/resources/parse-headers.py")
      assert header(response, "my-custom-header") == nil
    end

    test "network-partition-key.py counts the requests and the connections of a key" do
      server = start_server()
      dir = "/fetch/connection-pool/resources/"
      query = "?dispatch=check_partition&uuid=0f2a3c4d-5e6f-4a8b-9c0d-1e2f3a4b5c6d"
      url = dir <> "network-partition-key.py" <> query

      assert get(server, url <> "&partition_id=a").body == "ok"

      response = get(server, url <> "&partition_id=b&status=421&addcounter=true")
      assert response.status_line == "HTTP/1.1 421 OK"

      assert response.body ==
               "ok. Request was sent 2 times. 2 connections were created."

      # Two partitions on one connection.
      requests =
        for partition <- ["a", "b"],
            do: "GET #{url}&partition_id=#{partition} HTTP/1.1\r\nOrigin: null\r\n"

      response =
        exchange(server, Enum.join(requests, "\r\n") <> "Connection: close\r\n\r\n")

      assert response =~ "Access-Control-Allow-Origin: null"
      assert String.ends_with?(response, "\r\n\r\nMultiple partition IDs used on a socket")

      for path <- [dir <> "none.py", "/xhr/resources/none.py"],
          do: assert(get(server, path).status_line == "HTTP/1.1 404 Not Found")
    end

    test "infinite-slow-response.py ends when the abort key is in the stash" do
      server = start_server()
      state = "0f2a3c4d-5e6f-4a8b-9c0d-1e2f3a4b5c6d"
      abort = "1f2a3c4d-5e6f-4a8b-9c0d-1e2f3a4b5c6d"
      dir = "/fetch/api/resources/"
      port = hd(server.ports["http"])
      query = "stateKey=#{state}&abortKey=#{abort}"

      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      :ok = :gen_tcp.send(socket, "GET #{dir}infinite-slow-response.py?#{query} HTTP/1.1\r\n\r\n")
      # The first bytes can end at each point of the response, also in the
      # header: the test checks the whole response.
      {:ok, first} = :gen_tcp.recv(socket, 0, 10_000)

      request = %Web.Test.QuickJS.Server.Request{path: dir <> "stash-take.py", server: server}
      assert Server.stash_take(request, state, dir) == "open"
      :ok = Server.stash_put(request, abort, true, dir)

      response = read_all(socket, first)
      assert response =~ ~r/\AHTTP\/1\.1 200 /
      assert response =~ ~r/\r\n\r\n\.+\z/
      assert Server.stash_take(request, state, dir) == "closed"
    end

    test "accept-handshake.py gives the response 101, and keeps the connection" do
      server = start_server()
      port = hd(server.ports["http"])
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

      :ok =
        :gen_tcp.send(
          socket,
          "GET /websockets/resources/accept-handshake.py HTTP/1.1\r\n" <>
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
        )

      # The example of RFC 6455, section 1.3.
      assert recv_head(socket, "") ==
               "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n" <>
                 "Connection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n"

      assert :gen_tcp.recv(socket, 0, 100) == {:error, :timeout}
      :ok = :gen_tcp.close(socket)

      response = get(server, "/websockets/resources/accept-handshake.py")
      assert response.status_line == "HTTP/1.1 500 Internal Server Error"
    end

    test "gives a JSON text as json.dumps of Python" do
      assert Handlers.json([nil, true, false, 1, "a\"\\\n\u007f€😀"]) ==
               ~S([null, true, false, 1, "a\"\\\n\u007f\u20ac\ud83d\ude00"])

      assert Handlers.json({:object, [{"a", []}]}) == ~S({"a": []})
    end
  end
end
