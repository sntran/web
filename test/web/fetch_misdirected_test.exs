defmodule Web.FetchMisdirectedTest do
  # The status 421 (Misdirected Request) in `fetch`. The Fetch Standard,
  # "HTTP-network-or-cache fetch", sends the request again one time, on a new
  # connection. See `test/tla/misdirected_conformance_test.exs` also.
  use ExUnit.Case, async: true
  use Web

  alias Web.Dispatcher.HTTP.Multiplex
  alias Web.Dispatcher.HTTP.Pool
  alias Web.Test.HTTP2ScriptServer
  alias Web.Test.Poll
  alias Web.Test.RequestServer

  # The answers to the requests of each target, in their sequence. The last
  # one stays.
  defp server(answers) do
    counts = :counters.new(1, [])

    port =
      RequestServer.start(fn _target ->
        :counters.add(counts, 1, 1)
        Enum.at(answers, :counters.get(counts, 1) - 1) || List.last(answers)
      end)

    "http://127.0.0.1:#{port}"
  end

  defp answer(status, fields \\ ""),
    do: "HTTP/1.1 #{status} Text\r\n#{fields}content-length: 3\r\n\r\n#{status}"

  defp redirect(location, fields),
    do: "HTTP/1.1 302 Found\r\n#{fields}location: #{location}\r\ncontent-length: 0\r\n\r\n"

  defp request do
    assert_receive {:request, number, request}, 5_000
    {number, request}
  end

  defp result(response), do: {response.status, await(Response.text(response))}

  # The connection goes back to the pool after the caller got the end of the
  # body. A request before that time opens a new connection.
  defp wait_idle("http://127.0.0.1:" <> port) do
    pool = Pool.get({:http, "127.0.0.1", String.to_integer(port)})
    Poll.eventually(fn -> match?([_connection], :sys.get_state(pool).idle) end)
  end

  describe "the status 421" do
    test "sends the request again on a new connection" do
      url = server([answer(421), answer(200)])
      headers = [{"X-One", "1"}, {"x-two", "2"}]
      response = await(fetch(url <> "/a?b", headers: headers))
      assert result(response) == {200, "200"}
      assert {response.url, response.redirected} == {url <> "/a?b", false}

      assert {1, first} = request()
      assert {2, ^first} = request()
      assert_receive {:closed, 1}, 5_000
      refute_received {:request, _number, _request}
    end

    test "comes to the caller after one new attempt" do
      url = server([answer(421)])
      assert result(await(fetch(url))) == {421, "421"}
      assert {1, _request} = request()
      assert {2, _request} = request()
      refute_received {:request, _number, _request}
    end

    test "sends each body with a source again" do
      form = FormData.append(FormData.new(), "name", "value")

      for {body, text} <- [
            {"text", "text"},
            {"", ""},
            {["a", "b"], "ab"},
            {Uint8Array.new([1, 2]), <<1, 2>>},
            {Blob.new(["blob"], type: "a/b"), "blob"},
            {URLSearchParams.new(a: "b"), "a=b"},
            {form, nil}
          ] do
        url = server([answer(421), answer(200)])
        assert result(await(fetch(url, method: "POST", body: body))) == {200, "200"}
        assert {1, first} = request()
        assert {2, ^first} = request()
        if text, do: assert(first.body == text), else: assert(first.body =~ "value")
      end
    end

    # "request's body is null, or request's body's source is non-null".
    test "comes to the caller for a body from a stream" do
      url = server([answer(421), answer(200)])
      body = ReadableStream.from([Uint8Array.new([1])])
      options = [method: "POST", body: body, duplex: "half"]
      assert result(await(fetch(url, options))) == {421, "421"}
      assert {1, _request} = request()
      refute_received {:request, _number, _request}
    end

    test "sends a HEAD request again" do
      head = "HTTP/1.1 421 Text\r\ncontent-length: 3\r\n\r\n"
      url = server([head, "HTTP/1.1 200 OK\r\ncontent-length: 3\r\n\r\n"])
      assert await(fetch(url, method: "HEAD")).status == 200
      assert {1, _request} = request()
      assert {2, _request} = request()
    end

    # The redirects count as before, each redirect can have one new attempt,
    # and the referrer policy of a redirect stays.
    test "after a redirect sends the last request again" do
      url =
        server([
          answer(421),
          redirect("/b", "referrer-policy: origin\r\n"),
          answer(421),
          answer(200)
        ])

      options = [method: "PUT", body: "text", referrer: url <> "/page"]
      response = await(fetch(url <> "/a", options))
      assert result(response) == {200, "200"}
      assert {response.url, response.redirected} == {url <> "/b", true}

      requests =
        for _request <- 1..4 do
          {number, %{target: target, fields: fields, body: "text"}} = request()
          {"referer", referer} = List.keyfind(fields, "referer", 0)
          {number, target, String.replace_prefix(referer, url, "")}
        end

      assert requests ==
               [{1, "/a", "/page"}, {2, "/a", "/page"}, {2, "/b", "/"}, {3, "/b", "/"}]
    end

    # The new attempt has the policy of the redirect, and not the policy of
    # the options: the next redirect sends the full URL to a new origin.
    test "keeps the referrer policy of a redirect for the next redirect" do
      other = server([answer(200)])

      url =
        server([
          redirect("/b", "referrer-policy: unsafe-url\r\n"),
          answer(421),
          redirect(other <> "/c", "")
        ])

      options = [method: "PUT", body: "text", referrer: url <> "/page"]
      assert result(await(fetch(url <> "/a", options))) == {200, "200"}

      for target <- ["/a", "/b", "/b", "/c"] do
        assert {_number, %{target: ^target, fields: fields}} = request()
        assert {"referer", url <> "/page"} == List.keyfind(fields, "referer", 0)
      end
    end

    test "gives the error of the new connection" do
      url = server([answer(421), "HTTP/1.1 2x0 not a response\r\n\r\n"])
      assert %TypeError{} = catch_exit(await(fetch(url)))
      assert {1, _request} = request()
      assert {2, _request} = request()
    end

    test "sends a new attempt that an abort stops" do
      test = self()

      # The second request gets no answer.
      port =
        RequestServer.start(fn _target ->
          send(test, {:answer, self()})
          receive do: ({:answer, bytes} -> bytes)
        end)

      controller = AbortController.new()
      promise = fetch("http://127.0.0.1:#{port}/", signal: controller.signal)
      assert_receive {:answer, first}, 5_000
      send(first, {:answer, answer(421)})
      assert_receive {:answer, second}, 5_000
      assert second != first
      AbortController.abort(controller, :stop)
      assert catch_exit(await(promise)) == :stop
    end

    test "on an idle connection opens a new connection, which goes to the pool" do
      url = server([answer(200), answer(421), answer(200)])
      assert result(await(fetch(url))) == {200, "200"}
      assert {1, _request} = request()
      wait_idle(url)
      # The status comes on the idle connection.
      assert result(await(fetch(url))) == {200, "200"}
      assert {1, _request} = request()
      assert {2, _request} = request()
      # The connection of the new attempt goes to the pool.
      wait_idle(url)
      assert result(await(fetch(url))) == {200, "200"}
      assert {2, _request} = request()
    end
  end

  # The test is the process of each request: see the messages in
  # `Web.Dispatcher.HTTP.Multiplex`.
  describe "a shared connection of HTTP/2 with the status 421" do
    setup do
      {server, port} = HTTP2ScriptServer.start()
      connection = HTTP2ScriptServer.connection(port)
      %{server: server, origin: {:http, "localhost", port}, connection: connection}
    end

    defp send_request(connection) do
      ref = make_ref()
      send(connection, {:request, self(), ref, {"GET", "/", [], nil}})
      assert_receive {:frame, {:headers, id, _block, true, true, _padding, _priority}}, 5_000
      {ref, id}
    end

    defp statuses(ref) do
      assert_receive {^ref, :events, events}, 5_000
      for {:status, status} <- events, do: status
    end

    # A new attempt that looks in the registry after it got the status must
    # not find the connection.
    test "leaves the registry before the request gets the status", context do
      %{server: server, connection: connection} = context
      {ref, id} = send_request(connection)
      assert Multiplex.lookup(context.origin) == connection

      session = :trace.session_create(:misdirected, self(), [])
      Code.ensure_loaded!(Registry)
      :trace.function(session, {Registry, :unregister, 2}, true, [])
      :trace.process(session, connection, true, [:call, :send])
      HTTP2ScriptServer.head(server, id, [{":status", "421"}])
      assert statuses(ref) == [421]
      assert Multiplex.lookup(context.origin) == nil
      :trace.session_destroy(session)

      # The first event of the trace is the call. The tracer gets the events
      # of a process in their sequence.
      assert [:call | _kinds] = trace_kinds(connection)
    end

    defp trace_kinds(pid) do
      receive do
        {:trace, ^pid, :call, _call} -> [:call | trace_kinds(pid)]
        {:trace, ^pid, :send, {_ref, :events, _events}, _to} -> [:send | trace_kinds(pid)]
        {:trace, ^pid, :send, _message, _to} -> trace_kinds(pid)
      after
        0 -> []
      end
    end

    test "gives the other requests their responses, and then stops", context do
      %{server: server, connection: connection} = context
      monitor = Process.monitor(connection)
      {first, first_id} = send_request(connection)
      {second, second_id} = send_request(connection)
      HTTP2ScriptServer.head(server, first_id, [{":status", "421"}], true)
      assert statuses(first) == [421]

      # A request that found the connection before the status goes on it.
      {third, third_id} = send_request(connection)
      HTTP2ScriptServer.head(server, second_id, [{":status", "200"}], true)
      assert statuses(second) == [200]
      HTTP2ScriptServer.ping(server)
      refute_received {:DOWN, ^monitor, :process, _pid, _reason}

      # The process does not wait for its idle time.
      HTTP2ScriptServer.head(server, third_id, [{":status", "204"}], true)
      assert statuses(third) == [204]
      assert_receive {:DOWN, ^monitor, :process, ^connection, :normal}, 1_000
      assert_receive {:frame, {:goaway, _last, _code, _data}}, 5_000
    end

    test "does not leave the registry for a different status", context do
      %{server: server, connection: connection} = context

      for status <- ["200", "404", "420", "422", "503"] do
        {ref, id} = send_request(connection)
        HTTP2ScriptServer.head(server, id, [{":status", status}], true)
        assert statuses(ref) == [String.to_integer(status)]
        assert Multiplex.lookup(context.origin) == connection
      end
    end
  end
end
