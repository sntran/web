defmodule Web.FetchRulesTest do
  # These tests set the linger time for the application. Thus they cannot run
  # at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties

  use Web

  alias Web.Test.EchoServer
  alias Web.Test.Processes
  alias Web.Test.RequestServer
  alias Web.Test.Signals

  @linger 100

  setup do
    previous = Application.get_env(:web, :linger)
    Application.put_env(:web, :linger, @linger)

    on_exit(fn ->
      if previous == nil do
        Application.delete_env(:web, :linger)
      else
        Application.put_env(:web, :linger, previous)
      end
    end)

    {:ok, port: EchoServer.start(self())}
  end

  defp url(port, path, host \\ "localhost"), do: "http://#{host}:#{port}#{path}"

  defp redirect(port, status, location, host \\ "localhost") do
    url(port, "/redirect/#{status}?" <> URI.encode_query(%{"to" => location}), host)
  end

  # Returns the method, the headers, and the body that the server got.
  defp echo(response) do
    [method, header_text, body] =
      response |> Response.text() |> await() |> String.split("\n", parts: 3)

    %{method: method, headers: URI.decode_query(header_text), body: body}
  end

  defp assert_down(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
  end

  describe "the request target" do
    defp target(url) do
      [target, host] =
        url |> Web.fetch() |> await() |> Response.text() |> await() |> String.split("\n")

      {target, host}
    end

    test "has the path and the query of the URL", %{port: port} do
      assert target(url(port, "/target/a%20b/c?x=1&y=%2F")) ==
               {"/target/a%20b/c?x=1&y=%2F", "localhost:#{port}"}
    end

    test "has no fragment", %{port: port} do
      assert target(url(port, "/target#part")) == {"/target", "localhost:#{port}"}
    end

    test "gives a response whose URL has no fragment", %{port: port} do
      for {request, response} <- [
            {"/target", "/target"},
            {"/target#", "/target"},
            {"/target#part", "/target"},
            {"/target?#part", "/target?"},
            {"#part", "/"}
          ] do
        assert await(Web.fetch(url(port, request))).url == url(port, response)
      end
    end

    test "keeps the \"?\" of an empty query", %{port: port} do
      assert target(url(port, "/target?")) == {"/target?", "localhost:#{port}"}
      assert target(url(port, "/target?#")) == {"/target?", "localhost:#{port}"}
    end

    test "has the changes of the URLSearchParams of the URL", %{port: port} do
      changed = fn path, fun ->
        url = Web.URL.new(url(port, path))
        %{url | search_params: fun.(Web.URL.search_params(url))}
      end

      added = changed.("/target", &Web.URLSearchParams.append(&1, "a", "b c"))
      assert target(added) == {"/target?a=b+c", "localhost:#{port}"}

      emptied = changed.("/target?x=1", &Web.URLSearchParams.delete(&1, "x"))
      assert target(emptied) == {"/target", "localhost:#{port}"}

      sorted = changed.("/target?b=1&a=2", &Web.URLSearchParams.sort/1)
      assert target(sorted) == {"/target?a=2&b=1", "localhost:#{port}"}
    end

    test "has the path in its serialized form", %{port: port} do
      assert target(url(port, "/target/ä b/../c")) == {"/target/c", "localhost:#{port}"}
      assert target(url(port, "/target/ä b")) == {"/target/%C3%A4%20b", "localhost:#{port}"}
    end

    test "goes to an IPv4 address", %{port: port} do
      assert target(url(port, "/target", "127.0.0.1")) == {"/target", "127.0.0.1:#{port}"}
    end
  end

  # The steps "fetch" of the Fetch Standard.
  describe "the header accept of the request" do
    test "is */* when the request has no header accept", %{port: port} do
      request = Request.new(url(port, "/echo"))

      assert echo(await(Web.fetch(request))).headers["accept"] == "*/*"
      assert Headers.get(request.headers, "accept") == nil

      # Also after a redirect, with a body, and with other headers.
      assert echo(await(Web.fetch(redirect(port, 307, "/echo")))).headers["accept"] == "*/*"

      init = [method: "POST", body: "b", headers: %{"accept-language" => "en"}]
      assert echo(await(Web.fetch(url(port, "/echo"), init))).headers["accept"] == "*/*"
    end

    test "keeps the value of the caller", %{port: port} do
      for {name, value} <- [{"accept", "text/html"}, {"ACCEPT", "a/b, c/d"}, {"Accept", ""}] do
        for url <- [url(port, "/echo"), redirect(port, 302, "/echo")] do
          response = await(Web.fetch(url, headers: %{name => value}))
          assert echo(response).headers["accept"] == value
        end
      end
    end
  end

  # The length 0 goes with the method: a POST that becomes a GET has none.
  test "a redirect of a POST with no body has the length of its new method", %{port: port} do
    for {status, method, length} <- [{302, "GET", nil}, {303, "GET", nil}, {307, "POST", "0"}] do
      echo = echo(await(Web.fetch(redirect(port, status, "/echo"), method: "POST")))
      assert {echo.method, echo.headers["content-length"]} == {method, length}
    end
  end

  describe "a redirect changes the method" do
    test "301 and 302 change POST to GET and remove the body", %{port: port} do
      for status <- [301, 302] do
        response =
          await(
            fetch(redirect(port, status, "/echo"),
              method: "POST",
              body: "payload",
              headers: %{"content-type" => "text/x-test", "x-keep" => "yes"}
            )
          )

        assert %{method: "GET", body: "", headers: headers} = echo(response)
        refute Map.has_key?(headers, "content-type")
        refute Map.has_key?(headers, "content-length")
        assert headers["x-keep"] == "yes"
      end
    end

    test "301 and 302 keep a method that is not POST", %{port: port} do
      response = await(fetch(redirect(port, 302, "/echo"), method: "PUT", body: "payload"))
      assert %{method: "PUT", body: "payload"} = echo(response)
    end

    test "303 changes each method to GET, but not GET and HEAD", %{port: port} do
      response = await(fetch(redirect(port, 303, "/echo"), method: "PUT", body: "payload"))
      assert %{method: "GET", body: ""} = echo(response)

      response = await(fetch(redirect(port, 303, "/echo")))
      assert %{method: "GET"} = echo(response)
    end

    test "307 and 308 keep the method and the body", %{port: port} do
      for status <- [307, 308] do
        response =
          await(
            fetch(redirect(port, status, "/echo"),
              method: "POST",
              body: "payload",
              headers: %{"content-type" => "text/x-test"}
            )
          )

        assert %{method: "POST", body: "payload", headers: headers} = echo(response)
        assert headers["content-type"] == "text/x-test"
        assert headers["content-length"] == "7"
      end
    end
  end

  describe "each redirect" do
    # The expected result comes from the table of the Fetch Standard, not
    # from the code.
    property "follows the table of the Fetch Standard", %{port: port} do
      check all(
              status <- member_of([301, 302, 303, 307, 308]),
              method <- member_of(~w(GET POST PUT DELETE PATCH)),
              text <- one_of([constant(nil), string(:alphanumeric, min_length: 1, max_length: 8)]),
              other_origin? <- boolean(),
              max_runs: 60
            ) do
        body = if method == "GET", do: nil, else: text
        location = if other_origin?, do: url(port, "/echo", "127.0.0.1"), else: "/echo"

        response =
          await(
            fetch(redirect(port, status, location),
              method: method,
              body: body,
              headers: %{"authorization" => "secret", "x-keep" => "yes"}
            )
          )

        expected_method =
          cond do
            status in [301, 302] and method == "POST" -> "GET"
            status == 303 and method != "GET" -> "GET"
            true -> method
          end

        expected_body = if expected_method == method, do: body || "", else: ""

        assert response.redirected

        assert %{method: ^expected_method, body: ^expected_body, headers: headers} =
                 echo(response)

        assert headers["x-keep"] == "yes"
        assert Map.has_key?(headers, "authorization") == not other_origin?
      end
    end
  end

  describe "a redirect with a request body" do
    test "sends a body from memory again", %{port: port} do
      params = URLSearchParams.new("a=1&b=2")
      response = await(fetch(redirect(port, 307, "/echo"), method: "POST", body: params))
      assert %{method: "POST", body: "a=1&b=2"} = echo(response)

      response = await(fetch(redirect(port, 308, "/echo"), method: "POST", body: ["a", "b"]))
      assert %{method: "POST", body: "ab"} = echo(response)
    end

    test "rejects when the body is a stream", %{port: port} do
      for status <- [307, 308] do
        body = ReadableStream.from(Stream.map(["a", "b"], & &1))

        promise =
          fetch(redirect(port, status, "/echo"), method: "POST", body: body, duplex: "half")

        assert %TypeError{cause: :redirect_stream_body} = catch_exit(await(promise))
      end
    end

    test "follows 303 when the body is a stream", %{port: port} do
      body = ReadableStream.from(Stream.map(["a", "b"], & &1))

      response =
        await(fetch(redirect(port, 303, "/echo"), method: "POST", body: body, duplex: "half"))

      assert %{method: "GET", body: ""} = echo(response)
    end

    # Step 11 of "HTTP-redirect fetch" comes before step 12, which changes
    # POST to GET for 301 and 302: the stream body gives a network error
    # first, and the redirect sends no second request.
    test "rejects a stream body for 301 and 302 also", %{port: port} do
      for status <- [301, 302] do
        body = ReadableStream.from(Stream.map(["a", "b"], & &1))

        promise =
          fetch(redirect(port, status, "/echo"), method: "POST", body: body, duplex: "half")

        assert %TypeError{cause: :redirect_stream_body} = catch_exit(await(promise))
      end
    end

    # The expected result comes from steps 11 and 12 of "HTTP-redirect
    # fetch", not from the code.
    property "rejects a stream body for each redirect status but 303", %{port: port} do
      check all(
              status <- member_of([301, 302, 303, 307, 308]),
              method <- member_of(~w(POST PUT PATCH DELETE)),
              stream? <- boolean(),
              text <- string(:alphanumeric, min_length: 1, max_length: 8),
              max_runs: 40
            ) do
        options =
          if stream?,
            do: [body: ReadableStream.from(Stream.map([text], & &1)), duplex: "half"],
            else: [body: text]

        promise = fetch(redirect(port, status, "/echo"), [method: method] ++ options)

        cond do
          stream? and status != 303 ->
            assert %TypeError{cause: :redirect_stream_body} = catch_exit(await(promise))

          status == 303 or (status in [301, 302] and method == "POST") ->
            assert %{method: "GET", body: ""} = echo(await(promise))

          true ->
            assert %{method: ^method, body: ^text} = echo(await(promise))
        end
      end
    end
  end

  describe "a redirect and credentials" do
    @credentials %{
      "authorization" => "Bearer secret",
      "cookie" => "session=secret",
      "proxy-authorization" => "Basic secret",
      "x-other" => "kept"
    }

    test "keeps the credential headers for the same origin", %{port: port} do
      response = await(fetch(redirect(port, 302, "/echo"), headers: @credentials))
      assert %{headers: headers} = echo(response)

      assert headers["authorization"] == "Bearer secret"
      assert headers["cookie"] == "session=secret"
      assert headers["proxy-authorization"] == "Basic secret"
    end

    test "removes the credential headers for a different origin", %{port: port} do
      # The same server with a different host name is a different origin.
      location = url(port, "/echo", "127.0.0.1")
      response = await(fetch(redirect(port, 302, location), headers: @credentials))
      assert %{headers: headers} = echo(response)

      refute Map.has_key?(headers, "authorization")
      refute Map.has_key?(headers, "cookie")
      refute Map.has_key?(headers, "proxy-authorization")
      assert headers["x-other"] == "kept"
    end

    # A `Host` of the caller is for the first origin, as in undici.
    test "keeps a Host of the caller for the same origin only", %{port: port} do
      headers = [{"host", "service.internal"}]

      response = await(fetch(redirect(port, 302, "/echo"), headers: headers))
      assert echo(response).headers["host"] == "service.internal"

      location = url(port, "/echo", "127.0.0.1")
      response = await(fetch(redirect(port, 302, location), headers: headers))
      assert echo(response).headers["host"] == "127.0.0.1:#{port}"
    end
  end

  describe "the location of a redirect" do
    test "is relative to the URL of the request", %{port: port} do
      response = await(fetch(redirect(port, 302, "../echo?from=relative")))
      assert response.url == url(port, "/echo?from=relative")
      assert %{method: "GET"} = echo(response)
    end

    test "can have a fragment, which is not in the URL of the response", %{port: port} do
      for location <- ["/echo", "/echo#", "/echo#other"], fragment <- ["", "#", "#section"] do
        response = await(fetch(redirect(port, 302, location) <> fragment))
        assert response.url == url(port, "/echo")
        assert %{method: "GET"} = echo(response)
      end
    end

    test "must have the scheme http or https", %{port: port} do
      promise = fetch(redirect(port, 302, "ftp://example.com/file"))
      assert %TypeError{cause: :redirect_unsupported_scheme} = catch_exit(await(promise))
    end

    test "must have no credentials", %{port: port} do
      for userinfo <- ["user:secret@", "user@", ":secret@"] do
        location = "http://#{userinfo}localhost:#{port}/echo"
        promise = fetch(redirect(port, 302, location))

        assert %TypeError{message: "fetch failed: the redirect URL includes credentials"} =
                 error = catch_exit(await(promise))

        assert error.cause == :redirect_credentials
      end
    end

    test "must be a valid URL", %{port: port} do
      promise = fetch(redirect(port, 302, "http://[not-valid"))
      assert %TypeError{cause: :redirect_invalid_location} = catch_exit(await(promise))
    end

    # The Standard does not specify a location that is not UTF-8
    # (whatwg/fetch#883). The rule is the rule of the browsers and of
    # `redirect-location-escape.tentative.any.js` of WPT: each byte that is
    # not ASCII gets its percent-encoding.
    test "can have bytes that are not UTF-8" do
      for {location, target} <- [
            {"/a?%E2%98%83%e2%98%83", "/a?%E2%98%83%e2%98%83"},
            {"/a?\xE2\x98\x83", "/a?%E2%98%83"},
            {"/a?\xE2\x98\x83%e2%98%83", "/a?%E2%98%83%e2%98%83"},
            {"/a?%\xE2\x98\x83", "/a?%%E2%98%83"},
            {"/a?\xFF", "/a?%FF"},
            {"/\xE9t\xE9 %/\xE2\x98\x83", "/%E9t%E9%20%/%E2%98%83"},
            {"b\x80#\xFF", "/b%80"}
          ] do
        answer = fn
          "/" -> "HTTP/1.1 302 Found\r\nlocation: #{location}\r\ncontent-length: 0\r\n\r\n"
          _target -> "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n"
        end

        origin = "http://127.0.0.1:#{RequestServer.start(answer)}"
        response = await(fetch(origin <> "/"))
        assert {response.url, response.redirected} == {origin <> target, true}
        assert_receive {:request, _number, %{target: ^target}}, 5_000
      end

      # A host with such a byte is not valid.
      answer = fn _target ->
        "HTTP/1.1 302 Found\r\nlocation: http://a\xFF/\r\ncontent-length: 0\r\n\r\n"
      end

      promise = fetch("http://127.0.0.1:#{RequestServer.start(answer)}/")
      assert %TypeError{cause: :redirect_invalid_location} = catch_exit(await(promise))
    end

    # "Extract header list values": the field `Location` has one value only.
    # Two fields give failure, also with the same value.
    test "must be in one field", %{port: port} do
      for locations <- [["/echo", "/echo"], ["/echo", "/target"]] do
        query = URI.encode_query(Enum.map(locations, &{"to", &1}))
        target = url(port, "/redirect/302?" <> query)

        assert %TypeError{cause: :redirect_invalid_location} = catch_exit(await(fetch(target)))

        promise = fetch(target, redirect: "error")
        assert %TypeError{cause: :redirect_error} = catch_exit(await(promise))

        response = await(fetch(target, redirect: "manual"))
        assert response.status == 302
        assert Headers.get(response.headers, "location") == Enum.join(locations, ", ")
      end
    end

    # The expected result comes from "HTTP fetch" and "HTTP-redirect fetch",
    # not from the code. In the mode "error", each redirect status is a
    # network error, also with no `Location`.
    property "gives a network error for two fields or more", %{port: port} do
      check all(
              status <- member_of([301, 302, 303, 307, 308]),
              count <- integer(0..3),
              mode <- member_of(~w(follow error manual)),
              max_runs: 40
            ) do
        query = URI.encode_query(List.duplicate({"to", "/echo"}, count))
        promise = fetch(url(port, "/redirect/#{status}?" <> query), redirect: mode)

        case {mode, count} do
          {"follow", 1} ->
            assert %{method: "GET"} = echo(await(promise))

          {"error", _count} ->
            assert %TypeError{cause: :redirect_error} = catch_exit(await(promise))

          {"follow", count} when count > 1 ->
            assert %TypeError{cause: :redirect_invalid_location} = catch_exit(await(promise))

          {_mode, _count} ->
            assert %Response{status: ^status, redirected: false} = await(promise)
        end
      end
    end
  end

  describe "the response" do
    test "shows if a redirect occurred", %{port: port} do
      assert %Response{redirected: false} = await(fetch(url(port, "/echo")))
      assert %Response{redirected: true} = await(fetch(redirect(port, 302, "/echo")))
    end

    test "stays as it is in the manual mode", %{port: port} do
      response = await(fetch(redirect(port, 302, "/echo"), redirect: "manual"))
      assert response.status == 302
      assert Headers.get(response.headers, "location") == "/echo"
      refute response.redirected
    end
  end

  describe "a response body" do
    test "gives an error when it is shorter than its content length", %{port: port} do
      response = await(fetch(url(port, "/truncated")))
      assert response.status == 200

      # The reader does not get a part of the body as the full body. The
      # cause is the reason of the socket.
      assert %TypeError{message: "The response body is not complete.", cause: :closed} =
               catch_exit(await(Response.text(response)))
    end

    test "gives the abort reason when the signal aborts", %{port: port} do
      controller = AbortController.new()
      response = await(fetch(url(port, "/echo"), signal: controller.signal))

      assert AbortController.abort(controller, :stop_now) == :ok
      assert catch_exit(await(Response.text(response))) == :stop_now
    end

    test "gives an error when the process of the signal stops", %{port: port} do
      controller = AbortController.new()
      response = await(fetch(url(port, "/hold"), signal: controller.signal))

      Signals.exit_process(controller.signal)
      assert %DOMException{name: "AbortError"} = catch_exit(await(Response.text(response)))
    end
  end

  describe "a response body that no process reads" do
    setup do
      Application.put_env(:web, :unread_body_timeout, 150)
      on_exit(fn -> Application.delete_env(:web, :unread_body_timeout) end)
    end

    test "releases its connection after the time limit", %{port: port} do
      response = await(fetch(url(port, "/hold")))
      assert response.status == 200

      assert_receive :server_connection_closed, 2_000
      # The process of the request held the body.
      %{source: {:held, holder}} = response.body.lazy
      assert_down(holder)

      assert %TypeError{} = catch_exit(await(Response.text(response)))
    end

    # The processes of the test are the processes of the requests and the
    # tasks of the test server. The pool of the origin stays for its idle
    # time: it is a process of the application, and is not counted.
    test "does not leave processes in a process that stays alive", %{port: port} do
      processes = Processes.track()

      for _ <- 1..20 do
        assert %Response{status: 200} = await(fetch(url(port, "/echo")))
        assert %Response{status: 200} = await(fetch(url(port, "/hold")))
      end

      Processes.assert_stopped(processes)
    end

    test "is not changed by the time limit when a process reads it", %{port: port} do
      response = await(fetch(url(port, "/echo"), method: "POST", body: "kept"))
      reader = ReadableStream.get_reader(response.body)
      # The time passes the time limit of a body that no process reads.
      Process.sleep(300)

      assert %{value: value, done: false} = await(ReadableStreamDefaultReader.read(reader))
      assert Web.TestBytes.binary(value) =~ "kept"
    end
  end

  describe "a request body" do
    test "from memory has a content length", %{port: port} do
      response = await(fetch(url(port, "/echo"), method: "POST", body: "in memory"))

      assert %{method: "POST", body: "in memory", headers: headers} = echo(response)
      assert headers["content-length"] == "9"
      refute Map.has_key?(headers, "transfer-encoding")
    end

    test "from a stream goes to the server chunk by chunk", %{port: port} do
      parent = self()

      enumerable =
        Stream.resource(
          fn -> :first end,
          fn
            :first ->
              {["first"], :second}

            :second ->
              send(parent, {:source_waits, self()})

              receive do
                :continue -> {["second"], :done}
              end

            :done ->
              {:halt, :done}
          end,
          fn _state -> :ok end
        )

      promise =
        fetch(url(port, "/echo"),
          method: "POST",
          body: ReadableStream.from(enumerable),
          duplex: "half"
        )

      # The server gets the first chunk while the source has more data.
      assert_receive {:server_chunk, "first"}, 2_000
      assert_receive {:source_waits, source}, 2_000
      send(source, :continue)

      assert %{method: "POST", body: "firstsecond", headers: headers} = echo(await(promise))
      assert headers["transfer-encoding"] == "chunked"
    end

    # A body in memory has no process. The request uses it.
    test "is used, with no process, when the request is complete", %{port: port} do
      request = Request.new(url(port, "/echo"), method: "POST", body: "payload")
      assert %{body: "payload"} = echo(await(fetch(request)))
      assert request.body.controller_pid == nil
      assert ReadableStream.disturbed?(request.body)
    end

    test "is used, with no process, when the request fails" do
      request = Request.new("http://localhost:1/", method: "POST", body: "payload")
      catch_exit(await(fetch(request)))
      assert request.body.controller_pid == nil
      assert ReadableStream.disturbed?(request.body)
    end

    test "is released when the request is complete, for a body with a process", %{port: port} do
      body = ReadableStream.__with_process__(ReadableStream.__from__("payload"))
      request = Request.new(url(port, "/echo"), method: "POST", body: body, duplex: "half")
      assert %{body: "payload"} = echo(await(fetch(request)))
      assert_down(body.controller_pid)
    end
  end

  describe "the option integrity" do
    defp sri(algorithm, bytes),
      do: "#{algorithm}-" <> (algorithm |> :crypto.hash(bytes) |> Base.encode64())

    defp target_text(port), do: "/target\nlocalhost:#{port}"

    test "gives the response when the body matches the metadata", %{port: port} do
      for algorithm <- [:sha256, :sha384, :sha512] do
        integrity = sri(algorithm, target_text(port))
        response = await(fetch(url(port, "/target"), integrity: integrity))

        assert response.status == 200
        refute Response.body_used?(response)
        assert await(Response.text(response)) == target_text(port)
      end

      response = await(fetch("data:,hello", integrity: sri(:sha256, "hello")))
      assert await(Response.text(response)) == "hello"
    end

    test "rejects with a network error when the body does not match", %{port: port} do
      for url <- [url(port, "/target"), "data:,other"] do
        assert %TypeError{
                 message: "fetch failed: the response body does not match the integrity metadata",
                 cause: :integrity_mismatch
               } = catch_exit(await(fetch(url, integrity: sri(:sha256, "expected"))))
      end
    end

    test "uses the strongest algorithm of the metadata", %{port: port} do
      text = target_text(port)

      # A good digest of a weaker algorithm does not help.
      integrity = sri(:sha256, text) <> " " <> sri(:sha512, "other")

      assert %TypeError{cause: :integrity_mismatch} =
               catch_exit(await(fetch(url(port, "/target"), integrity: integrity)))

      integrity = sri(:sha512, "other") <> " " <> sri(:sha512, text) <> "?option"

      assert await(Response.text(await(fetch(url(port, "/target"), integrity: integrity)))) ==
               text
    end

    test "has no effect when the metadata has no known algorithm", %{port: port} do
      for integrity <- ["md5-abc", "sha1-abc", "not metadata"] do
        response = await(fetch(url(port, "/target"), integrity: integrity))
        assert await(Response.text(response)) == target_text(port)
      end
    end

    test "rejects a response with no body", %{port: port} do
      promise = fetch(url(port, "/target"), method: "HEAD", integrity: sri(:sha256, ""))
      assert %TypeError{cause: :integrity_mismatch} = catch_exit(await(promise))
    end

    test "reads the full body before the promise fulfils", %{port: port} do
      # With no integrity metadata, the promise fulfils with the head, and
      # the error of a short body comes with the read of the body.
      response = await(fetch(url(port, "/truncated")))
      assert catch_exit(await(Response.text(response)))

      promise = fetch(url(port, "/truncated"), integrity: sri(:sha256, "partial"))
      assert %TypeError{} = catch_exit(await(promise))
    end

    test "gives a large body, which the response keeps", %{port: port} do
      body = :binary.copy("0123456789", 10_000)
      init = [method: "POST", body: body]
      expected = await(Response.text(await(fetch(url(port, "/echo"), init))))
      assert byte_size(expected) > 65_536

      response = await(fetch(url(port, "/echo"), [integrity: sri(:sha384, expected)] ++ init))
      assert await(Response.text(response)) == expected
    end
  end
end
