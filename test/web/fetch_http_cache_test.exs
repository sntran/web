defmodule Web.FetchHTTPCacheTest do
  # The HTTP cache of `fetch`: the setting `:http_cache`, the steps
  # "HTTP-network-or-cache fetch" of the Fetch Standard, and RFC 9111. See also
  # `test/web/internal/http_cache/`, and the tests of WPT.
  #
  # The setting is for the application: the tests do not run at the same time as
  # others. Each test has its own server, thus its own URLs.
  use ExUnit.Case, async: false
  use Web

  import Plug.Conn, only: [get_req_header: 2, send_resp: 3, send_chunked: 2, chunk: 2]

  alias Web.Dispatcher.HTTP.Cache.Recorder
  alias Web.Dispatcher.HTTP.Cache.Stored
  alias Web.Dispatcher.HTTP.Pool
  alias Web.Internal.HTTPCache.Store
  alias Web.Test.BanditServer
  alias Web.Test.HTTP2ScriptServer
  alias Web.Test.Poll
  alias Web.Test.RequestServer

  @fresh {"cache-control", "max-age=1000"}
  @stale {"cache-control", "max-age=0"}
  @tag_a {"etag", ~s("a")}
  @quota 67_108_864

  defmodule Server do
    @moduledoc false
    def init(answer), do: answer
    def call(conn, answer), do: answer.(%{conn | resp_headers: []})
  end

  setup context do
    set_env(:http_cache, Map.get(context, :http_cache, :private))
  end

  defp set_env(key, value) do
    previous = Application.fetch_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:web, key, previous)
        :error -> Application.delete_env(:web, key)
      end
    end)
  end

  # A server whose answer to the request `number` is `answer.(conn, number)`. It
  # sends `{:request, number, method, path, fields}` to the test.
  defp server(answer) do
    test = self()
    counter = :counters.new(1, [])

    plug = fn conn ->
      :counters.add(counter, 1, 1)
      number = :counters.get(counter, 1)
      send(test, {:request, number, conn.method, conn.request_path, Map.new(conn.req_headers)})
      answer.(conn, number)
    end

    server =
      start_supervised!(
        {BanditServer,
         plug: {Server, plug},
         port: 0,
         startup_log: false,
         http_options: [compress: false],
         thousand_island_options: [shutdown_timeout: 10]},
        id: make_ref()
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}/"
  end

  # Each answer has the number of the request as its body.
  defp numbers(fields),
    do: server(fn conn, number -> respond(conn, 200, fields, "#{number}") end)

  defp respond(conn, status, fields, body),
    do: send_resp(%{conn | resp_headers: fields}, status, body)

  # An answer 304 for the validator `"a"`.
  defp validating(fields, more \\ []) do
    server(fn conn, number ->
      if get_req_header(conn, "if-none-match") == [~s("a")],
        do: respond(conn, 304, [@tag_a | more], ""),
        else: respond(conn, 200, [@tag_a | fields], "#{number}")
    end)
  end

  defp get(url, options \\ []) do
    response = await(fetch(url, options))
    {response.status, await(Response.text(response))}
  end

  defp text(url, options \\ []), do: url |> get(options) |> elem(1)

  # TRUE when a request with the mode "only-if-cached" rejects as the Standard
  # specifies.
  defp not_cached?(url, options) do
    error =
      catch_exit(await(fetch(url, [cache: "only-if-cached", mode: "same-origin"] ++ options)))

    assert %Web.TypeError{cause: :not_cached, message: message} = elem(reason(error), 0)
    message =~ "the HTTP cache has no response"
  end

  defp cached?(url), do: Store.find({url, {:private, ""}}, fn _names -> "" end) != nil

  defp requests do
    receive do
      {:request, _number, method, _path, _fields} -> [method | requests()]
    after
      0 -> []
    end
  end

  defp date(offset) do
    date = DateTime.add(DateTime.utc_now(), offset, :second)
    Calendar.strftime(date, "%a, %d %b %Y %H:%M:%S GMT")
  end

  describe "the setting :http_cache" do
    @tag http_cache: false
    test "with no cache, each fetch goes to the server" do
      url = numbers([@fresh])
      assert [text(url), text(url), text(url, cache: "force-cache")] == ["1", "2", "3"]
      refute cached?(url)
    end

    @tag http_cache: false
    test "with no cache, only-if-cached does not use the network" do
      url = numbers([@fresh])
      assert not_cached?(url, [])
      assert not_cached?(url, method: "POST", body: "a")
      assert requests() == []
      assert text(url) == "1"
      assert not_cached?(url, [])
    end

    test "a wrong value raises" do
      for {key, value} <- [http_cache: true, http_cache: "shared", http_cache_quota: 0],
          previous = Application.get_env(:web, key) do
        Application.put_env(:web, key, value)

        assert_raise ArgumentError, ~r/The setting #{inspect(key)} of :web/, fn ->
          fetch("http://a.test")
        end

        Application.put_env(:web, key, previous)
      end

      Application.put_env(:web, :http_cache_quota, 0)

      assert_raise ArgumentError, ~r/The setting :http_cache_quota/, fn ->
        fetch("http://a.test")
      end

      Application.delete_env(:web, :http_cache_quota)
    end

    test "a shared cache does not use the responses of a private one" do
      url = numbers([{"cache-control", "private, max-age=1000"}])
      assert [text(url), text(url)] == ["1", "1"]
      Application.put_env(:web, :http_cache, :shared)
      assert [text(url), text(url)] == ["2", "3"]
    end
  end

  describe "a fresh response" do
    test "answers the next fetch with no request" do
      url = numbers([@fresh, {"content-type", "a/b"}, {"age", "7"}])
      first = await(fetch(url <> "#fragment"))
      assert await(Response.text(first)) == "1"
      second = await(fetch(url))
      assert await(Response.text(second)) == "1"

      assert {second.status, second.status_text, second.ok, second.url, second.redirected} ==
               {200, "OK", true, url, false}

      assert Headers.get(second.headers, "content-type") == "a/b"
      assert Headers.get(first.headers, "age") == "7"
      assert Headers.get(second.headers, "age") in ["7", "8"]
      assert requests() == ["GET"]
    end

    test "answers after the reader got the end of the body, also with a stream" do
      body = String.duplicate("0123456789", 100_000)
      url = server(fn conn, _number -> respond(conn, 200, [@fresh], body) end)

      for _time <- 1..2 do
        response = await(fetch(url))
        assert Enum.map_join(response.body, &Uint8Array.to_binary/1) == body
      end

      assert text(url) == body
      assert requests() == ["GET"]
    end

    # The virtual machine gives free space to a binary that grows.
    test "keeps only the bytes of its body" do
      url =
        server(fn conn, _number ->
          conn = send_chunked(%{conn | resp_headers: [@fresh]}, 200)
          Enum.reduce(1..20, conn, fn _count, conn -> conn |> chunk("0123456789") |> elem(1) end)
        end)

      assert byte_size(text(url)) == 200
      {_id, item} = Store.find({url, {:private, ""}}, fn _names -> "" end)
      assert :binary.referenced_byte_size(item.body) == 200

      for {name, value} <- item.headers,
          do: assert(:binary.referenced_byte_size(value) < 64, name)
    end

    test "with no body, and with a status that is not 200" do
      url =
        server(fn conn, number ->
          case conn.request_path do
            "/204" -> respond(conn, 204, [@fresh, {"x-number", "#{number}"}], "")
            "/404" -> respond(conn, 404, [@fresh], "none #{number}")
          end
        end)

      for _time <- 1..2 do
        response = await(fetch(url <> "204"))
        assert {response.status, response.body} == {204, nil}
        assert Headers.get(response.headers, "x-number") == "1"
        assert get(url <> "404") == {404, "none 2"}
      end
    end

    test "has the body after the content decoding" do
      url =
        server(fn conn, number ->
          fields = [@fresh, {"content-encoding", "gzip"}]
          respond(conn, 200, fields, :zlib.gzip("body #{number}"))
        end)

      assert [text(url), text(url)] == ["body 1", "body 1"]
    end

    test "is for each value of the fields in Vary" do
      url = numbers([@fresh, {"vary", "accept-language"}])
      language = &text(url, headers: %{"accept-language" => &1})
      assert [language.("en"), language.("fr"), language.("en"), language.("fr")] == ~w(1 2 1 2)
      assert text(url) == "3"
      assert language.("en") == "1"
    end

    @tag http_cache: :shared
    test "of a shared cache is for a request with the same credentials" do
      url = numbers([{"cache-control", "public, max-age=1000"}])

      for {headers, number} <- [
            {%{}, "1"},
            {%{"authorization" => "a"}, "2"},
            {%{"authorization" => "b"}, "3"},
            {%{"cookie" => "a"}, "4"},
            {%{"x-api-key" => "a"}, "5"}
          ],
          _time <- 1..2,
          do: assert(text(url, headers: headers) == number)

      assert text(url, headers: %{"accept" => "a/b", "user-agent" => "x"}) == "1"
    end

    test "of HTTP/2 has no status text" do
      # The last function that `on_exit/1` gets runs first.
      on_exit(&restart_pools/0)
      set_env(:http_protocols, [:http2])
      restart_pools()
      url = numbers([@fresh])
      for _time <- 1..2, do: assert(await(fetch(url)).status_text == "")
      assert requests() == ["GET"]
    end
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  describe "a response that does not go in the cache" do
    test "has no permission, or no freshness and no validator" do
      for fields <- [
            [],
            [@stale],
            [{"cache-control", "no-store, max-age=9"}],
            [@fresh, {"vary", "*"}]
          ] do
        url = numbers(fields)
        assert [text(url), text(url)] == ["1", "2"]
      end
    end

    test "has a body that did not end" do
      url =
        "http://127.0.0.1:" <>
          Integer.to_string(
            RequestServer.start(fn _target ->
              "HTTP/1.1 200 OK\r\ncache-control: max-age=9\r\ncontent-length: 9\r\nconnection: close\r\n\r\nshort"
            end)
          )

      response = await(fetch(url <> "/cancel"))
      reader = ReadableStream.get_reader(response.body)
      assert %{done: false} = await(ReadableStreamDefaultReader.read(reader))
      await(ReadableStreamDefaultReader.cancel(reader))
      refute cached?(url <> "/cancel")
    end

    test "has a body whose connection failed" do
      url =
        server(fn conn, _number ->
          conn = send_chunked(%{conn | resp_headers: [@fresh]}, 200)
          {:ok, _conn} = chunk(conn, "part")
          Process.exit(self(), :kill)
        end)

      response = await(fetch(url))
      assert catch_exit(await(Response.text(response)))

      refute cached?(url)
    end

    test "has a body that came too late" do
      set_env(:receive_timeout, 500)

      url =
        server(fn conn, _number ->
          conn = send_chunked(%{conn | resp_headers: [@fresh]}, 200)
          {:ok, _conn} = chunk(conn, "part")
          Process.sleep(:infinity)
        end)

      response = await(fetch(url))

      assert %Web.TypeError{cause: :timeout} =
               elem(reason(catch_exit(await(Response.text(response)))), 0)

      refute cached?(url)
    end

    test "is larger than an eighth of the quota" do
      set_env(:http_cache_quota, 8_000)

      url =
        server(fn conn, _number ->
          respond(
            conn,
            200,
            [@fresh],
            String.duplicate("a", String.to_integer(conn.query_string))
          )
        end)

      for size <- [1_000, 1_001],
          _time <- 1..2,
          do: assert(byte_size(text(url <> "?#{size}")) == size)

      assert requests() == ["GET", "GET", "GET"]
    end
  end

  describe "the validation of a stale response" do
    test "sends the entity tag, and gives the stored body with the new fields" do
      url = validating([@stale, {"x-field", "1"}, {"content-type", "a/b"}], [{"x-field", "2"}])
      assert text(url) == "1"
      assert_receive {:request, 1, "GET", "/", fields}
      refute Map.has_key?(fields, "if-none-match")

      response = await(fetch(url))
      assert {response.status, await(Response.text(response))} == {200, "1"}
      assert Headers.get(response.headers, "x-field") == "2"
      assert Headers.get(response.headers, "content-type") == "a/b"
      refute Headers.has(response.headers, "age")
      assert_receive {:request, 2, "GET", "/", fields}
      assert fields["if-none-match"] == ~s("a")
      refute Map.has_key?(fields, "cache-control")
    end

    test "sends the time of the last modification" do
      modified = date(-10)

      url =
        server(fn conn, number ->
          if get_req_header(conn, "if-modified-since") == [modified],
            do: respond(conn, 304, [@fresh], ""),
            else: respond(conn, 200, [@stale, {"last-modified", modified}], "#{number}")
        end)

      # The answer 304 makes the response fresh.
      assert [text(url), text(url), text(url)] == ["1", "1", "1"]
      assert requests() == ["GET", "GET"]
    end

    test "uses the connection again" do
      port =
        RequestServer.start(fn _target ->
          number = Process.get(:number, 0) + 1
          Process.put(:number, number)

          if number == 1,
            do: "HTTP/1.1 200 OK\r\netag: \"a\"\r\ncontent-length: 1\r\n\r\n1",
            else: "HTTP/1.1 304 Not Modified\r\netag: \"a\"\r\n\r\n"
        end)

      for _time <- 1..3 do
        assert text("http://127.0.0.1:#{port}/") == "1"
        pool = Pool.get({:http, "127.0.0.1", port})
        assert Poll.eventually(fn -> match?([_one], :sys.get_state(pool).idle) end)
      end

      assert_received {:accepted, 1}
      refute_received {:accepted, 2}
    end

    test "a full response replaces the stored one" do
      url =
        server(fn conn, number ->
          respond(conn, 200, [@stale, {"etag", "#{number}"}], "#{number}")
        end)

      assert [text(url), text(url)] == ["1", "2"]
      text(url)
      assert_receive {:request, 3, "GET", "/", %{"if-none-match" => "2"}}
    end

    test "an answer 304 with a different entity tag gives the stored body one last time" do
      url =
        server(fn conn, number ->
          if get_req_header(conn, "if-none-match") == [],
            do: respond(conn, 200, [@stale, @tag_a], "#{number}"),
            else: respond(conn, 304, [{"etag", ~s("b")}], "")
        end)

      assert [text(url), text(url), text(url)] == ["1", "1", "3"]
    end

    test "an error of the server goes to the caller, and the stored response stays" do
      url =
        server(fn conn, number ->
          case number do
            1 -> respond(conn, 200, [@stale, @tag_a], "1")
            2 -> respond(conn, 503, [], "busy")
            3 -> respond(conn, 304, [@tag_a], "")
          end
        end)

      assert [get(url), get(url), get(url)] == [{200, "1"}, {503, "busy"}, {200, "1"}]
    end

    test "a new response that the cache does not store removes the stored one" do
      for {status, removed?} <- [
            {200, true},
            {404, true},
            {410, true},
            {403, false},
            {500, false}
          ] do
        url =
          server(fn conn, number ->
            if number == 1,
              do: respond(conn, 200, [@stale, @tag_a], "1"),
              else: respond(conn, status, [{"cache-control", "no-store"}], "2")
          end)

        assert [get(url), get(url)] == [{200, "1"}, {status, "2"}]
        assert cached?(url) != removed?
      end
    end

    test "an abort during the answer 304, and a connection that fails, reject" do
      url =
        server(fn conn, number ->
          if number == 1,
            do: respond(conn, 200, [@stale, @tag_a], "1"),
            else: Process.sleep(:infinity)
        end)

      assert text(url) == "1"
      controller = AbortController.new()
      promise = fetch(url, signal: controller.signal)
      assert_receive {:request, 2, "GET", "/", _fields}, 5_000
      AbortController.abort(controller)

      assert {%Web.DOMException{name: "AbortError"}, _stack} =
               catch_exit(await(promise)) |> reason()

      assert cached?(url)
    end

    test "the status 421 sends the validator again" do
      url =
        server(fn conn, number ->
          case number do
            1 -> respond(conn, 200, [@stale, @tag_a], "1")
            2 -> respond(conn, 421, [], "")
            3 -> respond(conn, 304, [@tag_a], "")
          end
        end)

      assert [text(url), text(url)] == ["1", "1"]

      for number <- 2..3,
          do: assert_receive({:request, ^number, _m, _p, %{"if-none-match" => ~s("a")}})
    end
  end

  # On HTTP/2, the end of an answer 304 can come after its head.
  describe "an answer 304 of HTTP/2 with no end" do
    # The last function that `on_exit/1` gets runs first.
    setup do
      on_exit(&restart_pools/0)
      set_env(:http_protocols, [:http2])
      restart_pools()
      {server, port} = HTTP2ScriptServer.start()
      {:ok, server: server, port: port, url: "http://localhost:#{port}/"}
    end

    defp next_stream do
      assert_receive {:frame, {:headers, id, _fragment, true, true, _priority, _padding}}, 5_000
      id
    end

    # The first response, and the head of the answer 304 to the next request.
    defp half_answer(context, fields, options \\ []) do
      promise = fetch(context.url)
      id = next_stream()
      HTTP2ScriptServer.head(context.server, id, [{":status", "200"}, @tag_a | fields])
      HTTP2ScriptServer.frames(context.server, HTTP2ScriptServer.data(id, "1", true))
      assert await(Response.text(await(promise))) == "1"

      promise = fetch(context.url, options)
      id = next_stream()
      HTTP2ScriptServer.head(context.server, id, [{":status", "304"}, @tag_a, @fresh])
      {promise, id}
    end

    defp reset(context, id),
      do: HTTP2ScriptServer.frames(context.server, [{:rst_stream, id, :internal_error}])

    test "rejects when the server resets the stream", context do
      {promise, id} = half_answer(context, [@stale])
      reset(context, id)
      error = catch_exit(await(promise))
      assert %Web.TypeError{cause: {:http2, _reason}} = elem(reason(error), 0)
      {_id, item} = Store.find({context.url, {:private, ""}}, fn _names -> "" end)
      assert item.lifetime == 0
    end

    test "rejects at an abort", context do
      controller = AbortController.new()
      {promise, _id} = half_answer(context, [@stale], signal: controller.signal)
      HTTP2ScriptServer.settle(context.server, context.port, [promise])
      AbortController.abort(controller)
      assert %Web.DOMException{name: "AbortError"} = elem(reason(catch_exit(await(promise))), 0)
    end

    test "does not change the stored response at a refresh", context do
      swr = {"cache-control", "max-age=0, stale-while-revalidate=1000"}
      {promise, id} = half_answer(context, [swr])
      assert await(Response.text(await(promise))) == "1"
      {item_id, _item} = Store.find({context.url, {:private, ""}}, fn _names -> "" end)
      {pid, _monitor} = :sys.get_state(Store).claims[item_id]
      monitor = Process.monitor(pid)
      reset(context, id)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5_000
      {^item_id, item} = Store.find({context.url, {:private, ""}}, fn _names -> "" end)
      assert item.lifetime == 0
    end
  end

  defp reason({_reason, _stack} = pair), do: pair
  defp reason(reason), do: {reason, []}

  describe "the cache mode" do
    test "no-store does not use the cache" do
      url = numbers([@fresh])

      assert [text(url, cache: "no-store"), text(url), text(url, cache: "no-store"), text(url)] ==
               ~w(1 2 3 2)
    end

    test "reload does not read the cache, and stores the response" do
      url = numbers([@fresh])
      assert [text(url), text(url, cache: "reload"), text(url)] == ~w(1 2 2)
    end

    test "no-cache validates each response" do
      url = validating([@fresh])
      assert [text(url), text(url, cache: "no-cache"), text(url)] == ~w(1 1 1)
      assert_receive {:request, 2, "GET", "/", fields}
      assert %{"if-none-match" => ~s("a"), "cache-control" => "max-age=0"} = fields
      assert requests() == ["GET"]

      url = numbers([@fresh])
      assert [text(url), text(url, cache: "no-cache"), text(url)] == ~w(1 2 2)
    end

    test "force-cache uses a stale response" do
      url = numbers([@stale, @tag_a])

      assert [text(url, cache: "force-cache"), text(url, cache: "force-cache"), text(url)] ==
               ~w(1 1 2)
    end

    test "only-if-cached does not use the network" do
      url = numbers([@stale, @tag_a])
      assert not_cached?(url, [])
      assert requests() == []
      only = [cache: "only-if-cached", mode: "same-origin"]
      assert [text(url), text(url, only)] == ["1", "1"]
    end

    test "only-if-cached does not use the network for a request that the cache cannot answer" do
      url = numbers([@fresh])
      assert text(url) == "1"
      assert requests() == ["GET"]
      assert not_cached?(url, method: "POST", body: "a")
      assert not_cached?(url, headers: %{"range" => "bytes=0-0"})
      assert requests() == []
      # The POST did not go to the server: the response stays.
      assert text(url) == "1"
    end

    test "a conditional header of the caller gives the default mode the mode no-store" do
      url = validating([@fresh])
      assert text(url) == "1"
      assert get(url, headers: %{"if-none-match" => ~s("a")}) == {304, ""}
      assert get(url, headers: %{"if-none-match" => ~s("b")}) == {200, "3"}
      assert text(url) == "1"
    end

    test "a conditional header of the caller is not a validator of the cache" do
      url = validating([@fresh])
      assert text(url) == "1"
      assert get(url, cache: "no-cache", headers: %{"if-none-match" => ~s("a")}) == {304, ""}
      assert get(url, cache: "reload", headers: %{"if-none-match" => ~s("a")}) == {304, ""}
      assert text(url) == "1"
    end
  end

  describe "a request" do
    test "with Range goes to the server, and its response does not go in the cache" do
      url =
        server(fn conn, number ->
          if get_req_header(conn, "range") == [],
            do: respond(conn, 200, [@fresh], "#{number}"),
            else: respond(conn, 206, [@fresh, {"content-range", "bytes 0-0/9"}], "p")
        end)

      range = [headers: %{"range" => "bytes=0-0"}]

      assert [get(url, range), get(url), get(url, range), get(url)] ==
               [{206, "p"}, {200, "2"}, {206, "p"}, {200, "2"}]
    end

    test "with no-store or no-cache of the caller" do
      url = numbers([@fresh])
      header = &text(url, headers: %{"cache-control" => &1})
      assert [header.("no-store"), text(url), header.("no-store"), text(url)] == ~w(1 2 3 2)
      assert [header.("no-cache"), text(url)] == ~w(4 4)
      assert [text(url, headers: %{"pragma" => "no-cache"}), text(url)] == ~w(5 5)

      # The mode uses the stored response, and `no-store` stores no new one.
      other = url <> "other"
      force = [cache: "force-cache", headers: %{"cache-control" => "no-store"}]
      assert [text(url, force), text(other, force), text(other, force)] == ~w(5 6 7)
    end

    test "with only-if-cached of the caller gets the status 504" do
      url = numbers([@stale, @tag_a])
      only = [headers: %{"cache-control" => "only-if-cached"}]
      response = await(fetch(url, only))
      assert {response.status, response.status_text} == {504, "Gateway Timeout"}
      assert await(Response.text(response)) == ""
      assert text(url) == "1"
      assert get(url, only) == {504, ""}
      assert get(url, headers: %{"cache-control" => "only-if-cached, max-stale"}) == {200, "1"}
      assert requests() == ["GET"]
    end
  end

  describe "an unsafe request" do
    test "removes the response of its URL before its own response" do
      for method <- ["POST", "PUT", "DELETE", "PATCH", "OTHER"] do
        url = numbers([@fresh])
        assert [text(url), text(url, method: method), text(url)] == ~w(1 2 3)
      end
    end

    test "with a safe method or an error removes nothing" do
      url =
        server(fn conn, number ->
          respond(conn, if(conn.method == "POST", do: 500, else: 200), [@fresh], "#{number}")
        end)

      assert [text(url), text(url, method: "OPTIONS"), text(url, method: "POST"), text(url)] ==
               ~w(1 2 3 1)
    end

    test "removes the responses of the same origin in Location and Content-Location" do
      other = numbers([@fresh])

      url =
        server(fn conn, number ->
          fields =
            if conn.method == "POST",
              do: [
                {"location", "/a#x"},
                {"content-location", "b"},
                {"content-location", other},
                {"content-location", "http://["},
                {"content-location", <<0xFF>>}
              ],
              else: [@fresh]

          respond(conn, if(conn.method == "POST", do: 201, else: 200), fields, "#{number}")
        end)

      for path <- ~w(a b c), do: text(url <> path)
      text(other)
      text(url, method: "POST")
      assert [text(url <> "a"), text(url <> "b"), text(url <> "c"), text(other)] == ~w(5 6 3 1)
    end
  end

  describe "a redirect" do
    setup do
      url =
        server(fn conn, number ->
          case conn.request_path do
            "/end" -> respond(conn, 200, [@fresh], "end")
            _from -> respond(conn, 301, [@fresh, {"location", "/end"}], "from #{number}")
          end
        end)

      {:ok, url: url}
    end

    test "comes from the cache", %{url: url} do
      for _time <- 1..2 do
        response = await(fetch(url <> "from"))
        assert {response.url, response.redirected} == {url <> "end", true}
        assert await(Response.text(response)) == "end"
      end

      assert requests() == ["GET", "GET"]
      error = catch_exit(await(fetch(url <> "from", redirect: "error")))
      assert %Web.TypeError{cause: :redirect_error} = elem(reason(error), 0)
      assert requests() == []
    end

    test "with no stored body is not for the mode manual", %{url: url} do
      assert text(url <> "from") == "end"
      manual = [redirect: "manual"]
      assert get(url <> "from", manual) == {301, "from 3"}
      assert get(url <> "from", manual) == {301, "from 3"}
      assert get(url <> "from") == {200, "end"}
      assert requests() == ["GET", "GET", "GET"]
    end

    test "that the caller gets as an error does not go in the cache", %{url: url} do
      assert catch_exit(await(fetch(url <> "from", redirect: "error")))
      refute cached?(url <> "from")
    end
  end

  describe "a HEAD request" do
    test "gets the header fields of a fresh response" do
      url = numbers([@fresh, {"x-field", "1"}])
      assert text(url, method: "HEAD") == ""
      assert requests() == ["HEAD"]
      text(url)
      response = await(fetch(url, method: "HEAD"))
      assert {response.status, response.body} == {200, nil}
      assert Headers.get(response.headers, "x-field") == "1"
      assert requests() == ["GET"]
    end

    test "for a stale response goes to the server, and makes the response fresh" do
      url =
        server(fn conn, number ->
          fields = if conn.method == "HEAD", do: [@fresh, @tag_a], else: [@stale, @tag_a]
          respond(conn, 200, fields, if(conn.method == "HEAD", do: "", else: "#{number}"))
        end)

      text(url)
      assert text(url, method: "HEAD") == ""
      assert_receive {:request, 2, "HEAD", "/", fields}
      refute Map.has_key?(fields, "if-none-match")
      assert text(url) == "1"
    end

    test "with a different representation removes the response" do
      url =
        server(fn conn, number ->
          tag = if conn.method == "HEAD", do: {"etag", "b"}, else: @tag_a
          respond(conn, 200, [@stale, tag], if(conn.method == "HEAD", do: "", else: "#{number}"))
        end)

      text(url)
      assert cached?(url)
      text(url, method: "HEAD")
      refute cached?(url)
    end

    # The first request waits: its answer comes after the second response.
    defp late_head(fields) do
      test = self()

      url =
        server(fn conn, number ->
          if conn.method == "HEAD" do
            send(test, {:head, self()})
            receive do: (:go -> respond(conn, 200, fields, ""))
          else
            respond(conn, 200, [@fresh, @tag_a], "#{number}")
          end
        end)

      promise = fetch(url, method: "HEAD")
      assert_receive {:head, pid}, 5_000
      assert text(url) == "2"
      send(pid, :go)
      assert await(promise).status == 200
      url
    end

    test "that started before the receipt of the stored response does not change it" do
      url = late_head([@stale, @tag_a])
      assert text(url) == "2"
    end

    # The store has no sequence for the two representations.
    test "with a different representation removes also a later response" do
      url = late_head([@fresh, {"etag", "old"}])
      refute cached?(url)
      assert text(url) == "3"
    end
  end

  describe "stale-while-revalidate" do
    @swr {"cache-control", "max-age=0, stale-while-revalidate=1000"}

    # The process of the refresh of the URL.
    defp refresher(url) do
      {id, _item} = Store.find({url, {:private, ""}}, fn _names -> "" end)
      {pid, _monitor} = Poll.eventually(fn -> :sys.get_state(Store).claims[id] end)
      pid
    end

    # The part of the body that the refresh has.
    defp recorded(refresher) do
      {:dictionary, dictionary} = Process.info(refresher, :dictionary)

      with {_name, {_key, item, _quota}} <- List.keyfind(dictionary, {Recorder, :state}, 0),
           do: item.body
    end

    defp await_down(pid) do
      monitor = Process.monitor(pid)
      assert_receive {:DOWN, ^monitor, :process, ^pid, reason}, 5_000
      reason
    end

    # The second request waits. `fetch` can send it again on a new connection.
    defp held_server(answer) do
      test = self()

      server(fn conn, number ->
        if number == 2 do
          send(test, {:held, self()})
          receive do: (:go -> :ok)
        end

        answer.(conn, number)
      end)
    end

    test "gives the stale response at once, and one refresh gets the new one" do
      url = held_server(fn conn, number -> respond(conn, 200, [@swr, @tag_a], "#{number}") end)
      assert [text(url), text(url), text(url), text(url, method: "HEAD")] == ["1", "1", "1", ""]
      assert_receive {:held, pid}, 5_000
      refute_received {:held, _pid}
      refresher = refresher(url)
      send(pid, :go)
      assert await_down(refresher) in [:normal, :noproc]
      assert_receive {:request, 2, "GET", "/", fields}
      assert fields["if-none-match"] == ~s("a")
      refute Map.has_key?(fields, "cache-control")
      assert text(url) == "2"
    end

    test "an answer 304 refreshes the response" do
      url =
        held_server(fn conn, number ->
          if(number == 1,
            do: respond(conn, 200, [@swr, @tag_a], "1"),
            else: respond(conn, 304, [@fresh], "")
          )
        end)

      assert [text(url), text(url, redirect: "error")] == ["1", "1"]
      refresher = refresher(url)
      assert_receive {:held, pid}, 5_000
      send(pid, :go)
      await_down(refresher)
      assert [text(url), text(url)] == ["1", "1"]
      assert requests() == ["GET", "GET"]
    end

    test "a HEAD request starts a refresh with GET" do
      url = held_server(fn conn, number -> respond(conn, 200, [@swr, @tag_a], "#{number}") end)
      assert text(url) == "1"
      assert text(url, method: "HEAD") == ""
      refresher = refresher(url)
      assert_receive {:held, pid}, 5_000
      send(pid, :go)
      await_down(refresher)
      assert requests() == ["GET", "GET"]
      assert text(url, cache: "force-cache") == "2"
    end

    test "a refresh of a redirect gets the body of the redirect" do
      url =
        held_server(fn conn, number ->
          if conn.request_path == "/end",
            do: respond(conn, 200, [@fresh], "end"),
            else: respond(conn, 301, [@swr, {"location", "/end"}], "from #{number}")
        end)

      # The second request is the one for "/end": it waits.
      promise = fetch(url)
      assert_receive {:held, pid}, 5_000
      send(pid, :go)
      assert await(Response.text(await(promise))) == "end"
      assert get(url, cache: "force-cache") == {200, "end"}
      refute_received {:request, 3, _method, _path, _fields}

      assert get(url) == {200, "end"}
      assert_receive {:request, 3, "GET", "/", _fields}, 5_000
      # The refresh ended when the store has the body.
      manual = [cache: "force-cache", redirect: "manual"]

      assert Poll.eventually(fn ->
               match?({_id, %{body: "from 3"}}, Store.find({url, {:private, ""}}, fn _ -> "" end))
             end)

      assert get(url, manual) == {301, "from 3"}
    end

    test "a refresh that fails, or whose response the cache does not store, ends" do
      set_env(:http_cache_quota, 8_000)

      for answer <- [
            fn conn -> respond(conn, 500, [], "error") end,
            # A body with no end: the refresh stops at the limit of the store.
            fn conn ->
              %{conn | resp_headers: [@fresh]}
              |> send_chunked(200)
              |> Stream.iterate(fn conn ->
                with {:ok, conn} <- chunk(conn, String.duplicate("a", 500)), do: conn
              end)
              |> Enum.find(&match?({:error, _reason}, &1))

              Process.exit(self(), :kill)
            end,
            fn _conn -> Process.exit(self(), :kill) end,
            fn conn ->
              conn = send_chunked(%{conn | resp_headers: [@fresh]}, 200)
              {:ok, _conn} = chunk(conn, "part")
              Process.exit(self(), :kill)
            end
          ] do
        url =
          held_server(fn conn, number ->
            if(number == 1, do: respond(conn, 200, [@swr], "1"), else: answer.(conn))
          end)

        assert [text(url), text(url)] == ["1", "1"]
        refresher = refresher(url)
        assert_receive {:held, pid}, 5_000
        send(pid, :go)
        assert await_down(refresher) in [:normal, :noproc]
        assert cached?(url)
      end
    end

    test "a refresh stops at its time limit, before the head and in the body" do
      limit = {Web.Dispatcher.HTTP.Cache, :limit}

      for head? <- [false, true] do
        test = self()

        url =
          server(fn conn, number ->
            if number == 1 do
              respond(conn, 200, [@swr], "1")
            else
              if head? do
                conn = send_chunked(%{conn | resp_headers: [@fresh]}, 200)
                {:ok, _conn} = chunk(conn, "part")
              end

              send(test, :wait)
              Process.sleep(:infinity)
            end
          end)

        assert [text(url), text(url)] == ["1", "1"]
        refresher = refresher(url)
        assert_receive :wait, 5_000
        if head?, do: assert(Poll.eventually(fn -> recorded(refresher) == "part" end))
        send(refresher, limit)
        assert await_down(refresher) == :normal
        assert cached?(url)
      end
    end

    test "a refresh stops at the receive timeout" do
      url = held_server(fn conn, number -> respond(conn, 200, [@swr], "#{number}") end)
      assert text(url) == "1"
      set_env(:receive_timeout, 20)
      assert text(url) == "1"
      # The store removes the claim at the end of the refresh.
      {id, _item} = Store.find({url, {:private, ""}}, fn _names -> "" end)
      assert_receive {:held, _pid}, 5_000
      assert Poll.eventually(fn -> not is_map_key(:sys.get_state(Store).claims, id) end)
      assert cached?(url)
    end
  end

  describe "Resource Timing" do
    test "has the cache state of the response" do
      url = validating([@stale], [@fresh])
      for _time <- 1..3, do: assert(text(url) == "1")
      entries = for entry <- Performance.get_entries_by_name(url), do: entry

      assert [{"", 301, 1, 1}, {"cache", 300, 1, 1}, {"cache", 0, 1, 1}] ==
               for(
                 entry <- entries,
                 do:
                   {entry.delivery_type, entry.transfer_size, entry.encoded_body_size,
                    entry.decoded_body_size}
               )

      assert %{next_hop_protocol: "", request_start: +0.0, response_start: +0.0} =
               List.last(entries)

      assert %{next_hop_protocol: "http/1.1"} = Enum.at(entries, 1)
    end
  end

  # The full response is ready at the start, thus the process of the request
  # does not wait for a piece of the body.
  test "a stored response has each function of a network" do
    item = %{status: 200, protocol: :http1, body: "body"}
    assert Stored.start(Request.new("http://a.test"), item, [], %{}) == :stored
    assert Stored.next() == {:ok, {:head, :body, 200, [], nil, :http1}}
    assert {Stored.read(), Stored.credit(4), Stored.wait_time()} == {:ok, :ok, :infinity}
    assert Stored.handle(:message) == :unknown
    assert Stored.close() == :ok
    assert Stored.next() == :none
  end

  describe "the store" do
    test "keeps the responses that the requests use" do
      set_env(:http_cache_quota, 8_000)

      url =
        server(fn conn, _number -> respond(conn, 200, [@fresh], String.duplicate("a", 900)) end)

      text(url <> "used")

      for number <- 1..20 do
        text(url <> "#{number}")
        text(url <> "used")
      end

      refute cached?(url <> "1")
      assert length(requests()) == 21
    end

    test "that is not there does not change a fetch" do
      url = numbers([@fresh])
      :ok = Supervisor.terminate_child(Web.Supervisor, Store)
      assert [text(url), text(url), text(url, method: "POST")] == ~w(1 2 3)
      {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Store)
      assert [text(url), text(url)] == ~w(4 4)
    end

    test "has the default quota" do
      assert Web.Application.http_cache_quota() == @quota
      set_env(:http_cache_quota, :infinity)
      assert Web.Application.http_cache_quota() == :infinity
    end
  end
end
