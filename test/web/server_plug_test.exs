defmodule Web.ServerPlugTest do
  # The plug `Web`: an exchange of `Plug.Conn` with the callback `fetch/2`
  # of a handler. See `tla/ServerExchange.tla`. The conn of `Plug.Test` runs
  # in the test process, thus the test process is the process of the conn.
  # `Web.Test.PlugAdapter` gives the failures of the conn.
  #
  # The tests set the linger time for the application, and register a
  # name. Thus they cannot run at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  import ExUnit.CaptureLog

  alias Web.Dispatcher.HTTP.Pool
  alias Web.Internal.LazyStream
  alias Web.Internal.SignalProcess
  alias Web.Test.BanditServer
  alias Web.Test.PlugAdapter
  alias Web.Test.Poll
  alias Web.Test.Processes

  # The handler of the tests: each request has its function in the header
  # `x-fun`. The handler has its own `fetch/2`, next to the import of
  # `use Web`.
  defmodule Handler do
    use Web

    @impl Web
    def fetch(request, info) do
      fun =
        request.headers
        |> Headers.get("x-fun")
        |> Base.decode64!()
        |> :erlang.binary_to_term()

      fun.(request, info)
    end
  end

  @linger 100
  @observer Web.ServerPlugTest.Observer
  @ssl_directory Path.expand("../support/ssl", __DIR__)

  # A server of Bandit with HTTP/1.1, and one with TLS for HTTP/2.
  setup_all do
    options = [plug: {Web, Handler}, port: 0, startup_log: false]
    {:ok, server} = BanditServer.start_link([scheme: :http] ++ options)
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    {:ok, tls_server} =
      BanditServer.start_link(
        [
          scheme: :https,
          certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
          keyfile: Path.join(@ssl_directory, "test_server_key.pem")
        ] ++ options
      )

    {:ok, {_address, tls_port}} = ThousandIsland.listener_info(tls_server)
    %{port: port, base: "http://localhost:#{port}", tls_base: "https://localhost:#{tls_port}"}
  end

  # The observer adds a listener to the signal of a request. A listener
  # stays only while the process that added it is alive, and it runs also
  # when a process killed the handler process. The observer
  # starts before the test tracks its processes: it is not a process of the
  # exchange.
  setup do
    previous = Application.get_env(:web, :linger)
    Application.put_env(:web, :linger, @linger)
    observer = spawn(&observe/0)
    Process.register(observer, @observer)

    # The next test registers its observer: this observer must stop first.
    on_exit(fn ->
      ref = Process.monitor(observer)
      Process.exit(observer, :kill)
      assert_receive {:DOWN, ^ref, :process, ^observer, _reason}, 5_000

      if previous == nil,
        do: Application.delete_env(:web, :linger),
        else: Application.put_env(:web, :linger, previous)
    end)

    %{tracked: Processes.track()}
  end

  defp observe do
    receive do
      {:watch, signal, test, from} ->
        EventTarget.add_event_listener(signal, "abort", fn -> send(test, :aborted) end)
        send(from, :watching)
        observe()

      # The listener tells the context of the process where it runs.
      {:context, signal, test, from} ->
        EventTarget.add_event_listener(signal, "abort", fn ->
          send(test, {:context, Process.get(:"$callers"), Logger.metadata()})
        end)

        send(from, :watching)
        observe()
    end
  end

  # A conn of `Plug.Test` for the handler function `fun`. A body gets the
  # header `content-length`. The other options are the options of
  # `Web.Test.PlugAdapter.conn/2`, and `:headers`.
  defp conn(method, path, fun, options \\ []) do
    {body, options} = Keyword.pop(options, :body)
    {headers, options} = Keyword.pop(options, :headers, [])
    {peer_data, options} = Keyword.pop(options, :peer_data)
    length = if body, do: [{"content-length", Integer.to_string(byte_size(body))}], else: []

    method
    |> Plug.Test.conn(path, body)
    |> put_headers([{"x-fun", encode(fun)} | length ++ headers])
    |> then(&if(peer_data, do: Plug.Test.put_peer_data(&1, peer_data), else: &1))
    |> PlugAdapter.conn(options)
  end

  defp put_headers(conn, headers) do
    Enum.reduce(headers, conn, fn {name, value}, conn ->
      Plug.Conn.put_req_header(conn, name, value)
    end)
  end

  defp encode(fun), do: fun |> :erlang.term_to_binary() |> Base.encode64()

  defp put_metadata(key, value), do: Logger.metadata([{key, value}])

  # Sends `message` to the test process, and gives an empty response.
  defp tell(test, message) do
    send(test, message)
    Response.new("")
  end

  defp call(conn), do: Web.call(conn, Web.init(Handler))

  # Runs the exchange in a new process, which is the process of the conn.
  # The test gets `{:called, pid, result}`.
  defp call_async(conn) do
    test = self()

    spawn(fn ->
      result =
        try do
          {:ok, call(conn)}
        rescue
          exception -> {:raised, exception}
        catch
          kind, reason -> {:caught, kind, reason}
        end

      case exchange_messages() do
        [] -> send(test, {:called, self(), result})
        messages -> send(test, {:called, self(), {:messages, messages}})
      end
    end)
  end

  # The listener of the observer runs in the process that aborts: a process
  # that the watcher of the exchange starts. The test gets `:aborted`.
  defp watch_signal(request, test) do
    send(@observer, {:watch, request.signal, test, self()})

    receive do
      :watching -> :ok
    end
  end

  # The processes of the exchange: the watcher, the handler process, the
  # process of the abort listeners, and a process that waits for a read of
  # the conn.
  defp exchange_processes(tracked) do
    Enum.filter(Processes.list(tracked), fn pid ->
      case Process.info(pid, :current_stacktrace) do
        {:current_stacktrace, frames} ->
          Enum.any?(frames, &(elem(&1, 0) == Web.Internal.FetchEvent))

        nil ->
          false
      end
    end)
  end

  # Waits for the stop of the processes of the exchange. After it, the
  # watcher cannot abort the signal: its messages came before its stop.
  defp await_exchange_stop(tracked) do
    for pid <- exchange_processes(tracked) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end

    :ok
  end

  # The observer stops: its listeners go, and the signals stop.
  defp stop_observer do
    observer = Process.whereis(@observer)
    ref = Process.monitor(observer)
    Process.exit(observer, :kill)
    assert_receive {:DOWN, ^ref, :process, ^observer, :killed}
  end

  # The messages of an exchange that stay in the mailbox of the process of
  # the conn: each message of the exchange is a tuple with the alias of the
  # exchange and an atom, or an answer of the stream body.
  defp exchange_messages do
    {:messages, messages} = Process.info(self(), :messages)

    Enum.filter(messages, fn
      {:DOWN, _ref, :process, _pid, _reason} -> true
      {[:alias | _read], _reply} -> true
      message when is_tuple(message) and tuple_size(message) > 1 -> exchange_tag?(message)
      _message -> false
    end)
  end

  defp exchange_tag?(message),
    do: is_reference(elem(message, 0)) and is_atom(elem(message, 1))

  # The end of each exchange: the process of the conn has no message of the
  # exchange, and the processes of the exchange stop. Their stop gives no
  # message.
  defp assert_end(tracked) do
    assert exchange_messages() == []
    stopped(tracked)
    assert exchange_messages() == []
  end

  defp stopped(tracked) do
    stop_observer()
    Processes.assert_stopped(tracked)
  end

  # Waits until the mailbox of `pid` has a message of the exchange with the
  # atom `tag`. No message tells it.
  defp await_message(pid, tag) do
    Poll.eventually(fn ->
      {:messages, messages} = Process.info(pid, :messages)
      Enum.any?(messages, &(exchange_tag?(&1) and elem(&1, 1) == tag))
    end)
  end

  # Waits until the mailbox of `pid` has an answer of the stream body to a read of
  # the exchange.
  defp await_answer(pid) do
    Poll.eventually(fn ->
      {:messages, messages} = Process.info(pid, :messages)
      Enum.any?(messages, &match?({[:alias | _read], {:chunks, _chunks}}, &1))
    end)
  end

  defp bytes_source(chunks) do
    %{
      start: fn controller ->
        Enum.each(chunks, &ReadableStreamDefaultController.enqueue(controller, &1))
        ReadableStreamDefaultController.close(controller)
      end
    }
  end

  describe "the plug" do
    test "init/1 gives the options, and refuses a value that is not valid" do
      for options <- [
            Handler,
            &Handler.fetch/2,
            [handler: Handler],
            [handler: &Handler.fetch/2, max_body_size: 1],
            [handler: Handler, max_body_size: :infinity],
            [
              handler: Handler,
              web_socket_idle_timeout: :infinity,
              web_socket_max_message_size: 1000,
              web_socket_origins: ["https://example.com"]
            ],
            # The handler of the setting `:service_worker`.
            [],
            [max_body_size: 1]
          ],
          do: assert(Web.init(options) == options)

      # `Process.get/2` hides the value from the type checker, which finds
      # that this call can only raise.
      for value <- [nil, true, "Handler", [handler: nil], fn _request -> nil end] do
        options = Process.get(:no_key, value)

        assert_raise ArgumentError, ~r/must be a module, or a function/, fn ->
          Web.init(options)
        end
      end

      for size <- [0, -1, 1.5, "8MB", nil] do
        assert_raise ArgumentError, ~r/:max_body_size .* must be a positive integer/, fn ->
          Web.init(handler: Handler, max_body_size: size)
        end

        assert_raise ArgumentError, ~r/:max_body_size .* must be a positive integer/, fn ->
          Web.init(max_body_size: size)
        end
      end

      for {key, value} <- [
            web_socket_idle_timeout: 0,
            web_socket_max_message_size: "1MB",
            web_socket_origins: "https://example.com"
          ] do
        assert_raise ArgumentError, ~r/The option #{inspect(key)} of the plug Web must be/, fn ->
          Web.init([{:handler, Handler}, {key, value}])
        end
      end

      assert_raise ArgumentError, ~r/unknown keys \[:length\]/, fn ->
        Web.init(handler: Handler, length: 1)
      end
    end

    # A controller of Phoenix gets the conn after `Plug.Parsers`.
    test "a function is a handler, also after Plug.Parsers", %{tracked: tracked} do
      conn = parsed(conn(:post, "/hello", nil, body: "a=1"), "application/x-www-form-urlencoded")

      conn =
        Web.call(conn, fn request, event ->
          assert event.type == "fetch"
          Response.new("#{conn.body_params["a"]} #{URL.pathname(URL.parse(request.url))}")
        end)

      assert {conn.status, conn.resp_body, conn.halted} == {200, "1 /hello", true}
      assert_end(tracked)
    end

    # With no error, the handler would get an empty body, and the message of
    # `json/1` would tell only that the text is not JSON.
    test "a read of a body that Plug.Parsers read is an error that names it",
         %{tracked: tracked} do
      json = parsed(conn(:post, "/", nil, body: ~s({"a":1})), "application/json")
      assert json.body_params == %{"a" => 1}

      # A request of HTTP/2, or of a test, can have no `Content-Length`.
      no_length = Plug.Conn.delete_req_header(json, "content-length")
      http2 = %{no_length | adapter: put_elem(no_length.adapter, 1, http2(no_length))}

      for conn <- [json, no_length, http2],
          read <- [&Request.json/1, &Request.text/1, &Request.form_data/1] do
        fun = fn request, _event -> Response.json(await(read.(request))) end
        assert %TypeError{message: message} = catch_exit(Web.call(conn, fun))
        assert message =~ "A plug before the plug Web read the body"
        assert message =~ "Plug.Parsers"
      end

      # A plug that reads the body itself: `body_params` tells nothing.
      {:ok, "abc", read} = Plug.Conn.read_body(conn(:post, "/", nil, body: "abc"))
      fun = fn request, _event -> Response.new(await(Request.text(request))) end
      assert %TypeError{message: "A plug before" <> _} = catch_exit(Web.call(read, fun))

      # The handler can still give a response, or `nil`.
      assert Web.call(json, fn _request, _event -> Response.new("a") end).resp_body == "a"
      refute Web.call(json, fn _request, _event -> nil end).halted
      assert_end(tracked)
    end

    test "a body with no bytes is no error after a plug that reads no body",
         %{tracked: tracked} do
      text = fn request, _event -> Response.new("<" <> await(Request.text(request)) <> ">") end

      for headers <- [[{"transfer-encoding", "chunked"}], [{"content-length", "0"}], []] do
        conn = conn(:post, "/", nil, headers: headers)
        assert Web.call(parsed(conn, "text/plain"), text).resp_body == "<>"
        assert Web.call(conn, text).resp_body == "<>"
      end

      assert_end(tracked)
    end

    defp parsed(conn, type) do
      options = [parsers: [:urlencoded, :json], pass: ["text/*"], json_decoder: JSON]

      conn
      |> Plug.Conn.put_req_header("content-type", type)
      |> Plug.Parsers.call(Plug.Parsers.init(options))
    end

    defp http2(%{adapter: {_module, state}}), do: %{state | http_protocol: :"HTTP/2"}

    defmodule FunctionPipeline do
      use Plug.Builder
      plug(Web, &Handler.fetch/2)
    end

    test "a pipeline takes a function of a module", %{tracked: tracked} do
      conn = conn(:get, "/", fn _request, _event -> Response.new("function") end)
      assert FunctionPipeline.call(conn, []).resp_body == "function"
      assert_end(tracked)
    end

    test "use Web gives the behaviour Web" do
      behaviours = :attributes |> Handler.module_info() |> Keyword.get_values(:behaviour)
      assert Web in List.flatten(behaviours)
    end

    test "a response of bytes has its status, its headers, and its body", %{tracked: tracked} do
      conn =
        :get
        |> conn("/", fn _request, _info ->
          Response.new("hello",
            status: 201,
            headers: [{"x-a", "1"}, {"set-cookie", "a=1"}, {"set-cookie", "b=2"}]
          )
        end)
        |> call()

      assert conn.halted
      assert conn.state == :sent
      assert conn.status == 201
      assert conn.resp_body == "hello"
      assert Plug.Conn.get_resp_header(conn, "x-a") == ["1"]
      assert Plug.Conn.get_resp_header(conn, "set-cookie") == ["a=1", "b=2"]
      assert_received {PlugAdapter, :head, 201}
      assert_end(tracked)
    end

    test "the headers of the response take the place of the headers of the conn with the same name",
         %{tracked: tracked} do
      conn =
        :get
        |> conn("/", fn _request, _info ->
          Response.new("", headers: [{"x-a", "new"}, {"cache-control", "no-store"}])
        end)
        |> Plug.Conn.put_resp_header("x-a", "old")
        |> Plug.Conn.put_resp_header("x-keep", "1")
        |> call()

      assert Plug.Conn.get_resp_header(conn, "x-a") == ["new"]
      assert Plug.Conn.get_resp_header(conn, "x-keep") == ["1"]
      assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]
      assert_end(tracked)
    end

    test "a response with no body has no bytes", %{tracked: tracked} do
      conn = :get |> conn("/", fn _request, _info -> Response.new(nil, status: 204) end) |> call()

      assert {conn.status, conn.resp_body} == {204, ""}
      assert_end(tracked)
    end

    test "a promise of a response gives the response", %{tracked: tracked} do
      conn =
        :get
        |> conn("/", fn _request, _info ->
          Promise.new(fn resolve, _reject ->
            set_timeout(fn -> resolve.(Response.new("later")) end, 0)
          end)
        end)
        |> call()

      assert {conn.status, conn.resp_body} == {200, "later"}
      assert_end(tracked)
    end

    test "a forbidden method gets the status 501, with no call of the handler" do
      test = self()

      for method <- ["CONNECT", "TRACE", "TRACK", "track"] do
        conn = method |> conn("/", fn _request, _info -> send(test, :called) end) |> call()
        assert {conn.status, conn.halted} == {501, true}
      end

      refute_received :called
    end

    # Bandit refuses most of these hosts, but not `1.2.3.999`, and HTTP/1.0
    # permits no host. Other servers can give each of them.
    test "a host that is empty or that changes the URL gets the status 400, with no call of the handler" do
      test = self()
      fun = fn _request, _info -> send(test, :called) end
      hosts = ["", "1.2.3.999", "a@b", "a/b", "a?b", "a#b", "a\\b", "a b", "a\tb", "a:b", "[::1"]

      log =
        capture_log(fn ->
          for host <- hosts do
            conn = :get |> conn("/a", fun) |> Map.put(:host, host) |> call()
            assert {host, conn.status, conn.halted} == {host, 400, true}
          end
        end)

      assert log == ""
      refute_received :called
    end

    # A check of the path in a plug before the handler, and the route of the
    # next plug, use the path of the conn.
    test "a path or a query that the URL parser changes gets the status 400, with no call of the handler" do
      test = self()
      fun = fn _request, _info -> send(test, :called) end

      targets = [
        {"/x/../admin", ""},
        {"/x/%2e%2E/admin", ""},
        {"/x/.%2e/admin", ""},
        {"/./admin", ""},
        {"/admin/.", ""},
        {"/admin/..", ""},
        {"/x\\..\\admin", ""},
        {"/admin\\x", ""},
        {"/ad\tmin", ""},
        {"/admin ", ""},
        {"/admin#x", ""},
        {"/admin?x", ""},
        {"*", ""},
        {"/admin", "a=1#b"},
        {"/admin", "a=\n1"}
      ]

      log =
        capture_log(fn ->
          for {path, query} <- targets do
            conn = :get |> conn("/", fun) |> Map.merge(%{request_path: path, query_string: query})
            conn = call(conn)
            assert {path, conn.status, conn.halted} == {path, 400, true}
          end
        end)

      assert log == ""
      refute_received :called
    end

    test "a path and a query that the URL parser only percent-encodes go to the handler" do
      test = self()
      fun = fn request, _info -> tell(test, {:url, Request.url(request)}) end

      targets = [
        {"/%61dmin", "", "/%61dmin"},
        {"//admin//x/", "", "//admin//x/"},
        {"/..x/x../...", "", "/..x/x../..."},
        {"/%2e%2ex/%2F..", "", "/%2e%2ex/%2F.."},
        {"/%zz%", "", "/%zz%"},
        {"/é \"x", "", "/%C3%A9%20%22x"},
        {"/a", "q=../\\'\"é", "/a?q=../\\%27%22%C3%A9"},
        {"/a", "/../b", "/a?/../b"}
      ]

      for {path, query, target} <- targets do
        conn = :get |> conn("/", fun) |> Map.merge(%{request_path: path, query_string: query})
        assert call(conn).status == 200
        assert_received {:url, url}
        assert url == "http://www.example.com" <> target
      end
    end

    property "the handler gets the path of the conn, or no call" do
      test = self()
      fun = fn request, _info -> tell(test, {:path, URL.pathname(URL.parse(request.url))}) end

      part =
        member_of(["/", ".", "..", "%2e", "%2E", "a", "%61", "%2f", "\\", "#", "é", " ", "%"])

      check all(parts <- list_of(part, max_length: 6), max_runs: 200) do
        path = "/" <> Enum.join(parts)
        conn = :get |> conn("/", fun) |> Map.put(:request_path, path) |> call()

        dots? = path |> String.split("/") |> Enum.any?(&(&1 =~ ~r/\A(\.|%2e){1,2}\z/i))

        if dots? or path =~ ~r/[\\#]| \z/ do
          assert conn.status == 400
          refute_received {:path, _path}
        else
          assert conn.status == 200
          assert_received {:path, url_path}
          encoded = path |> String.replace("é", "%C3%A9") |> String.replace(" ", "%20")
          assert url_path == encoded
        end
      end
    end
  end

  describe "the request" do
    test "has the URL, the method, the headers, and the info of the conn", %{tracked: tracked} do
      test = self()

      conn =
        :post
        |> conn(
          "/a/b?x=1",
          fn request, info ->
            send(
              test,
              {:request, Request.url(request), request.method,
               Headers.get(request.headers, "x-b")}
            )

            send(test, {:info, info})
            send(test, {:immutable, catch_error(Headers.set(request.headers, "x-c", "1"))})
            Response.new("")
          end,
          body: "",
          headers: [{"x-b", "2"}]
        )
        |> call()

      assert conn.status == 200
      assert_received {:request, "http://www.example.com/a/b?x=1", "POST", "2"}
      assert_received {:info, %{remote_address: "127.0.0.1:111317", alpn: nil} = info}
      assert info.local_address == "127.0.0.1:111318"
      assert_received {:immutable, %TypeError{}}
      assert_end(tracked)
    end

    test "has the brackets of an IPv6 host" do
      test = self()
      fun = fn request, _info -> tell(test, {:url, Request.url(request)}) end

      # The host of `Plug.Test` has no brackets, and the host of Bandit has
      # them.
      call(conn(:get, "http://[::1]:4000/a", fun))
      call(:get |> conn("/b", fun) |> Map.put(:host, "[::1]"))

      assert_received {:url, "http://[::1]:4000/a"}
      assert_received {:url, "http://[::1]/b"}
    end

    test "has the address of conn.remote_ip, with no port when it is not the peer" do
      test = self()
      fun = fn _request, info -> tell(test, {:remote, info.remote_address}) end

      for ip <- [{203, 0, 113, 5}, {8193, 3512, 0, 0, 0, 0, 0, 1}, nil] do
        call(:get |> conn("/", fun) |> Map.put(:remote_ip, ip))
      end

      assert_received {:remote, "203.0.113.5"}
      assert_received {:remote, "2001:db8::1"}
      assert_received {:remote, "127.0.0.1:111317"}
    end

    test "has one field Cookie, with \"; \" between the values" do
      test = self()
      fun = fn request, _info -> tell(test, {:cookie, Headers.get(request.headers, "cookie")}) end
      cookies = [{"cookie", "a=1, 2"}, {"cookie", "b=3"}]

      call(:get |> conn("/", fun) |> Map.update!(:req_headers, &(&1 ++ cookies)))
      call(conn(:get, "/", fun, headers: [{"cookie", "c=4"}]))

      assert_received {:cookie, "a=1, 2; b=3"}
      assert_received {:cookie, "c=4"}
    end

    test "has the full URL under forward" do
      test = self()

      :get
      |> conn("/api/x", fn request, _info ->
        tell(test, {:url, Request.url(request)})
      end)
      |> Map.merge(%{script_name: ["api"], path_info: ["x"]})
      |> call()

      assert_received {:url, "http://www.example.com/api/x"}
    end

    test "of HTTP/2 with TLS has the ALPN protocol h2" do
      test = self()

      :get
      |> conn("https://example.com/", fn _request, info -> tell(test, info.alpn) end,
        http_protocol: :"HTTP/2"
      )
      |> call()

      assert_received "h2"
    end

    test "has no body for GET, HEAD, a length of 0, and HTTP/1 with no length" do
      test = self()
      fun = fn request, _info -> tell(test, {:body, request.body}) end

      call(conn(:get, "/", fun))
      call(conn(:head, "/", fun))
      call(conn(:post, "/", fun, body: ""))
      call(conn(:post, "/", fun))
      call(conn(:post, "/", fun, reads: [{:error, :closed}]))

      for _ <- 1..5, do: assert_received({:body, nil})
    end

    # `Plug.Test` gives no `content-length`. Phoenix.ConnTest also.
    test "of HTTP/1 with no length has the body that the conn has" do
      test = self()
      fun = fn request, _info -> tell(test, {:body, await(Request.text(request))}) end

      :post
      |> Plug.Test.conn("/", "abc")
      |> Plug.Conn.put_req_header("x-fun", encode(fun))
      |> call()

      assert_received {:body, "abc"}
    end

    test "has a body with a length, with transfer-encoding, and with HTTP/2" do
      test = self()
      fun = fn request, _info -> tell(test, {:body, await(Request.text(request))}) end

      call(conn(:post, "/", fun, body: "abc"))

      call(
        :put
        |> conn("/", fun, headers: [{"transfer-encoding", "chunked"}])
        |> Map.update!(:adapter, fn {adapter, payload} ->
          {adapter, put_in(payload.inner.req_body, "def")}
        end)
      )

      call(
        :patch
        |> conn("/", fun, http_protocol: :"HTTP/2")
        |> Map.update!(:adapter, fn {adapter, payload} ->
          {adapter, put_in(payload.inner.req_body, "ghi")}
        end)
      )

      assert_received {:body, "abc"}
      assert_received {:body, "def"}
      assert_received {:body, "ghi"}
    end

    # The Fetch Standard sets up the body "with byte reading support".
    test "is a byte stream: a BYOB reader reads it" do
      test = self()

      fun = fn request, _info ->
        reader = ReadableStream.get_reader(request.body, mode: "byob")
        view = Uint8Array.new(ArrayBuffer.new(2))
        %{done: false, value: value} = await(ReadableStreamBYOBReader.read(reader, view))
        tell(test, {:read, Uint8Array.to_binary(value)})
      end

      call(conn(:post, "/", fun, body: "abc"))
      assert_received {:read, "ab"}
    end

    # The body has no process until a stream read needs one: a body function
    # reads the conn in the process of its promise.
    test "has no stream process for a body function", %{tracked: tracked} do
      test = self()

      fun = fn request, _info ->
        text = await(Request.text(request))

        tell(
          test,
          {:read, text, request.body.controller_pid, LazyStream.state(request.body.lazy)}
        )
      end

      call(conn(:post, "/", fun, body: "abc"))
      assert_received {:read, "abc", nil, :locked}
      assert_end(tracked)
    end

    test "has a body in parts, one part for each read" do
      test = self()

      fun = fn request, _info ->
        reader = ReadableStream.get_reader(request.body)
        reads = for _ <- 1..4, do: await(ReadableStreamDefaultReader.read(reader))

        send(
          test,
          {:reads, Enum.map(reads, &{&1.done, &1.value && Uint8Array.to_binary(&1.value)})}
        )

        Response.new("")
      end

      call(conn(:post, "/", fun, body: "abcd", reads: [{:more, "ab"}, {:more, ""}, {:ok, "cd"}]))

      assert_received {:reads, [{false, "ab"}, {false, "cd"}, {true, nil}, {true, nil}]}
    end

    test "has no empty chunk at the end" do
      test = self()

      fun = fn request, _info ->
        reader = ReadableStream.get_reader(request.body)
        reads = for _ <- 1..2, do: await(ReadableStreamDefaultReader.read(reader))

        tell(
          test,
          {:reads, Enum.map(reads, &{&1.done, &1.value && Uint8Array.to_binary(&1.value)})}
        )
      end

      call(conn(:post, "/", fun, body: "ab", reads: [{:more, "ab"}, {:ok, ""}]))
      assert_received {:reads, [{false, "ab"}, {true, nil}]}
    end

    test "can be the body of the response", %{tracked: tracked} do
      body = :binary.copy("x", 300_000)

      conn =
        call(conn(:post, "/", fn request, _info -> Response.new(request.body) end, body: body))

      assert {conn.status, conn.resp_body} == {200, body}
      assert_end(tracked)
    end
  end

  describe "a stream body" do
    # The linger time 0: a stream that no process keeps stops at once. The
    # pause of the write of the last chunk is a slow client. Before, the
    # stream stopped after the linger time, the next read failed, and the
    # response had no end.
    test "has its end after a slow write of its last chunk", %{tracked: tracked} do
      Application.put_env(:web, :linger, 0)

      fun = fn _request, _info ->
        Response.new(
          ReadableStream.new(%{
            start: fn controller ->
              ReadableStreamDefaultController.enqueue(controller, "a")
              ReadableStreamDefaultController.close(controller)
            end
          })
        )
      end

      c = call_async(conn(:get, "/", fun, chunks: [:pause]))
      assert_receive {PlugAdapter, :paused, pid}
      send(pid, {PlugAdapter, :go})
      assert_receive {:called, ^c, {:ok, conn}}
      assert {conn.status, conn.resp_body} == {200, "a"}
      assert_end(tracked)
    end

    test "goes in chunks: the chunks in the queue go as one chunk", %{tracked: tracked} do
      test = self()

      fun = fn _request, _info ->
        count = :counters.new(1, [])

        Response.new(
          ReadableStream.new(%{
            start: fn controller ->
              ReadableStreamDefaultController.enqueue(controller, Uint8Array.from("a"))
              ReadableStreamDefaultController.enqueue(controller, "b")
            end,
            pull: fn controller ->
              :counters.add(count, 1, 1)
              n = :counters.get(count, 1)
              send(test, {:pull, n})

              case n do
                1 -> ReadableStreamDefaultController.enqueue(controller, "")
                2 -> ReadableStreamDefaultController.enqueue(controller, "c")
                _ -> ReadableStreamDefaultController.close(controller)
              end
            end
          })
        )
      end

      conn = call(conn(:get, "/", fun))

      assert {conn.status, conn.resp_body} == {200, "abc"}
      assert_received {PlugAdapter, :chunk, "ab"}
      assert_received {PlugAdapter, :chunk, "c"}
      refute_received {PlugAdapter, :chunk, _data}
      assert_end(tracked)
    end

    test "that errors after the head gives a response with no end", %{tracked: tracked} do
      test = self()

      fun = fn request, _info ->
        watch_signal(request, test)

        Response.new(
          ReadableStream.new(%{
            start: fn controller -> ReadableStreamDefaultController.enqueue(controller, "a") end,
            pull: fn controller ->
              ReadableStreamDefaultController.error(controller, RuntimeError.exception("broken"))
            end
          })
        )
      end

      error = assert_raise Plug.Conn.WrapperError, fn -> call(conn(:get, "/", fun)) end

      assert %RuntimeError{message: "broken"} = error.reason
      assert error.conn.state == :chunked
      assert_received {PlugAdapter, :chunk, "a"}
      assert_receive :aborted
      assert_end(tracked)
    end

    test "that errors with a reason that is not an exception throws it", %{tracked: tracked} do
      fun = fn _request, _info ->
        Response.new(
          ReadableStream.new(%{
            start: fn controller -> ReadableStreamDefaultController.enqueue(controller, "a") end,
            pull: fn controller -> ReadableStreamDefaultController.error(controller, :broken) end
          })
        )
      end

      # Plug raises a throw with no wrapper.
      assert catch_throw(call(conn(:get, "/", fun))) == :broken
      assert_received {PlugAdapter, :chunk, "a"}
      assert_end(tracked)
    end

    test "with a chunk that is not bytes gives a response with no end", %{tracked: tracked} do
      test = self()

      fun = fn _request, _info ->
        Response.new(
          ReadableStream.new(%{
            start: fn controller -> ReadableStreamDefaultController.enqueue(controller, :atom) end,
            cancel: fn reason -> send(test, {:cancel, reason}) end
          })
        )
      end

      error = assert_raise Plug.Conn.WrapperError, fn -> call(conn(:get, "/", fun)) end

      assert %TypeError{message: "A chunk of the body of the response must be" <> _} =
               error.reason

      assert_receive {:cancel, %TypeError{}}
      assert_end(tracked)
    end

    test "that a read used, or that has a reader, is a failure", %{tracked: tracked} do
      used = fn _request, _info ->
        response = Response.new(ReadableStream.new(bytes_source(["a"])))
        await(Response.text(response))
        response
      end

      locked = fn _request, _info ->
        response = Response.new(ReadableStream.new(bytes_source(["a"])))
        ReadableStream.get_reader(response.body)
        response
      end

      error = assert_raise Plug.Conn.WrapperError, fn -> call(conn(:get, "/", used)) end
      assert %TypeError{message: "The body of the response is already used."} = error.reason
      error = assert_raise Plug.Conn.WrapperError, fn -> call(conn(:get, "/", locked)) end
      assert %TypeError{message: "The body of the response is locked."} = error.reason
      assert_end(tracked)
    end

    test "stops when the client is gone: the signal aborts, and the stream is canceled",
         %{tracked: tracked} do
      test = self()

      fun = fn request, _info ->
        watch_signal(request, test)

        Response.new(
          ReadableStream.new(%{
            pull: fn controller -> ReadableStreamDefaultController.enqueue(controller, "a") end,
            cancel: fn reason -> send(test, {:cancel, reason}) end
          })
        )
      end

      conn = call(conn(:get, "/", fun, chunks: [:ok, {:error, :closed}]))

      assert conn.halted
      assert_received {PlugAdapter, :chunk, "a"}
      assert_receive :aborted
      assert_receive {:cancel, %DOMException{name: "AbortError"}}
      assert_end(tracked)
    end
  end

  describe "a handler that gives nil" do
    # A pipeline: the handler, and then a plug that sends the body that it
    # reads.
    defmodule Pipeline do
      use Plug.Builder

      plug(Web, Web.ServerPlugTest.Handler)
      plug(:page)

      def page(conn, _options) do
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        Plug.Conn.send_resp(conn, 200, "page:" <> body)
      end
    end

    test "sends nothing, and gives the conn, with no abort", %{tracked: tracked} do
      test = self()

      for result <- [nil, Promise.resolve(nil), :later] do
        fun = fn request, _event ->
          watch_signal(request, test)
          if result == :later, do: Promise.new(fn resolve, _ -> resolve.(nil) end), else: result
        end

        conn = call(conn(:get, "/", fun))
        assert {conn.halted, conn.state, conn.status} == {false, :unset, nil}
        await_exchange_stop(tracked)
      end

      refute_received :aborted
      refute_received {PlugAdapter, :head, _status}
      assert_end(tracked)
    end

    test "gives the request to the next plug, with its body", %{tracked: tracked} do
      conn = conn(:post, "/", fn _request, _event -> nil end, body: "abc")
      assert Pipeline.call(conn, []).resp_body == "page:abc"

      conn = conn(:post, "/", fn _request, _event -> Response.new("handler") end, body: "abc")
      assert Pipeline.call(conn, []).resp_body == "handler"
      assert_end(tracked)
    end

    test "after a read of a part of the body is a failure", %{tracked: tracked} do
      set_env(:read_body_options, length: 2, read_length: 2)
      test = self()

      fun = fn request, _event ->
        watch_signal(request, test)
        reader = ReadableStream.get_reader(request.body)
        %{value: chunk} = await(ReadableStreamDefaultReader.read(reader))
        send(test, {:read, Uint8Array.to_binary(chunk)})
        nil
      end

      conn = conn(:post, "/", fun, body: "abcdefgh")
      error = assert_raise Plug.Conn.WrapperError, fn -> Pipeline.call(conn, []) end
      assert %TypeError{message: message} = error.reason
      assert message =~ "gave nil after a read of the body"
      assert_received {:read, "ab"}
      assert_receive :aborted
      refute_received {PlugAdapter, :head, _status}
      assert_end(tracked)
    end

    test "after a read of an empty body gives the conn", %{tracked: tracked} do
      fun = fn request, _event ->
        assert await(Request.text(request)) == ""
        nil
      end

      conn = conn(:post, "/", fun, headers: [{"transfer-encoding", "chunked"}])
      assert Pipeline.call(conn, []).resp_body == "page:"
      assert_end(tracked)
    end

    test "after a read that failed raises the error of the read", %{tracked: tracked} do
      test = self()

      fun = fn request, _event ->
        watch_signal(request, test)
        assert %TypeError{} = catch_exit(await(Request.text(request)))
        nil
      end

      conn = conn(:post, "/", fun, body: "abc", reads: [{:error, :closed}])
      error = assert_raise Plug.Conn.WrapperError, fn -> Pipeline.call(conn, []) end
      assert %Plug.BadRequestError{} = error.reason
      assert_receive :aborted
      assert_end(tracked)
    end
  end

  describe "a failure of the handler" do
    test "is a failure of the plug, and the signal aborts", %{tracked: tracked} do
      test = self()

      errors = [
        {fn -> raise "boom" end, %RuntimeError{message: "boom"}},
        {fn -> Promise.reject(RuntimeError.exception("no")) end, %RuntimeError{message: "no"}},
        {fn -> :not_a_response end,
         %TypeError{
           message:
             "The handler must give a Web.Response, a WebSocket of the request, or nil, " <>
               "got: :not_a_response."
         }},
        {fn -> Response.error() end, %TypeError{message: "The handler gave a network error."}}
      ]

      for {failure, reason} <- errors do
        fun = fn request, _info ->
          watch_signal(request, test)
          failure.()
        end

        error = assert_raise Plug.Conn.WrapperError, fn -> call(conn(:get, "/", fun)) end

        assert {error.kind, error.reason} == {:error, reason}
        assert error.conn.state == :unset
        assert_receive :aborted
      end

      # Plug raises a throw and an exit with no wrapper.
      assert catch_throw(call(conn(:get, "/", fn _request, _info -> throw(:thrown) end))) ==
               :thrown

      assert catch_throw(call(conn(:get, "/", fn _request, _info -> Promise.reject(:no) end))) ==
               :no

      assert catch_exit(call(conn(:get, "/", fn _request, _info -> exit(:exited) end))) == :exited
      assert_end(tracked)
    end

    test "after the response does not abort the signal", %{tracked: tracked} do
      test = self()

      fun = fn request, _info ->
        watch_signal(request, test)
        Response.new("done")
      end

      assert call(conn(:get, "/", fun)).resp_body == "done"
      await_exchange_stop(tracked)
      refute_received :aborted
      assert_end(tracked)
    end
  end

  describe "the stop of a process" do
    test "of the conn aborts the signal, and the other processes stop", %{tracked: tracked} do
      test = self()

      fun = fn request, _info ->
        watch_signal(request, test)
        send(test, {:handler, self()})

        receive do
          :respond -> Response.new("late")
        end
      end

      c = call_async(conn(:get, "/", fun))
      assert_receive {:handler, h}
      Process.exit(c, :kill)
      assert_receive :aborted
      send(h, :respond)
      stopped(tracked)
    end

    # The promise is a lifetime promise of the event, as the promise of
    # `respondWith()`: the handler process waits for it.
    test "of the conn during a promise: the handler process waits for the promise, " <>
           "and cancels a late stream body",
         %{tracked: tracked} do
      test = self()

      fun = fn request, _info ->
        watch_signal(request, test)
        {promise, resolve, _reject} = Promise.with_resolvers()
        send(test, {:handler, self(), resolve})
        promise
      end

      stream = fn ->
        Response.new(
          ReadableStream.new(%{cancel: fn reason -> send(test, {:cancel, reason}) end})
        )
      end

      for late <- [stream, fn -> Response.new("late") end, fn -> nil end, fn -> :no_response end] do
        c = call_async(conn(:get, "/", fun))
        assert_receive {:handler, h, resolve}
        Process.exit(c, :kill)
        assert_receive :aborted
        assert Process.alive?(h)
        resolve.(late.())
        if late == stream, do: assert_receive({:cancel, %DOMException{name: "AbortError"}})
        await_exchange_stop(tracked)
      end

      stopped(tracked)
    end

    test "of the conn: a write to the stream of a late response fails", %{tracked: tracked} do
      test = self()

      fun = fn _request, event ->
        %{readable: readable, writable: writable} = TransformStream.new()
        {promise, resolve, _reject} = Promise.with_resolvers()

        # The cancel of the late response closes the readable side first, and
        # gives the error to the writable side after that. A write between these
        # two steps gets the `TypeError` of an enqueue into a closed stream, as
        # in the Streams Standard.
        written =
          Promise.new(fn _resolve, _reject ->
            writer = WritableStream.get_writer(writable)
            write = fn -> await(WritableStreamDefaultWriter.write(writer, "late")) end
            write |> Stream.repeatedly() |> Stream.run()
          end)

        result = Promise.catch(written, fn reason -> send(test, {:write_failed, reason}) end)
        ExtendableEvent.wait_until(event, result)
        send(test, {:respond, fn -> resolve.(Response.new(readable)) end})
        promise
      end

      c = call_async(conn(:get, "/", fun))
      assert_receive {:respond, respond}
      ref = Process.monitor(c)
      Process.exit(c, :kill)
      assert_receive {:DOWN, ^ref, :process, ^c, :killed}
      respond.()
      assert_receive {:write_failed, error}

      case error do
        %DOMException{} ->
          assert error.name == "AbortError"

        %Web.TypeError{} ->
          assert error.message == "Cannot enqueue a chunk: the stream is closed."
      end

      stopped(tracked)
    end

    test "of the conn: a late rejection has no report", %{tracked: tracked} do
      test = self()

      fun = fn _request, _event ->
        {promise, _resolve, reject} = Promise.with_resolvers()
        send(test, {:reject, reject})
        promise
      end

      log =
        capture_log(fn ->
          c = call_async(conn(:get, "/", fun))
          assert_receive {:reject, reject}
          ref = Process.monitor(c)
          Process.exit(c, :kill)
          assert_receive {:DOWN, ^ref, :process, ^c, :killed}
          reject.(RuntimeError.exception("late"))
          await_exchange_stop(tracked)
        end)

      assert log == ""
      stopped(tracked)
    end

    test "of the conn during a stream body cancels the stream", %{tracked: tracked} do
      test = self()

      fun = fn _request, _info ->
        Response.new(
          ReadableStream.new(%{
            pull: fn _controller -> send(test, :pull) end,
            cancel: fn _reason -> send(test, :cancel) end
          })
        )
      end

      c = call_async(conn(:get, "/", fun))
      assert_receive :pull
      Process.exit(c, :kill)
      assert_receive :cancel
      stopped(tracked)
    end

    test "of the conn during a chunk cancels the stream", %{tracked: tracked} do
      test = self()

      fun = fn _request, _info ->
        Response.new(
          ReadableStream.new(%{
            pull: fn controller -> ReadableStreamDefaultController.enqueue(controller, "a") end,
            cancel: fn _reason -> send(test, :cancel) end
          })
        )
      end

      c = call_async(conn(:get, "/", fun, chunks: [:pause]))
      assert_receive {PlugAdapter, :paused, ^c}
      Process.exit(c, :kill)
      assert_receive :cancel
      stopped(tracked)
    end

    test "of the handler process before the head is a failure", %{tracked: tracked} do
      test = self()

      fun = fn _request, _info ->
        send(test, {:handler, self()})
        Process.sleep(:infinity)
      end

      c = call_async(conn(:get, "/", fun))
      assert_receive {:handler, h}
      Process.exit(h, :kill)
      assert_receive {:called, ^c, {:caught, :exit, :killed}}
      stopped(tracked)
    end

    test "of the handler process after the head gives a response with no end",
         %{tracked: tracked} do
      test = self()

      fun = fn _request, _info ->
        send(test, {:handler, self()})
        Response.new(ReadableStream.new(%{pull: fn _controller -> send(test, :pull) end}))
      end

      c = call_async(conn(:get, "/", fun))
      assert_receive {:handler, h}
      assert_receive :pull
      Process.exit(h, :kill)

      assert_receive {:called, ^c, {:caught, :exit, :killed}}
      stopped(tracked)
    end
  end

  describe "a read of the body of the request" do
    test "that fails before the head: each read fails, and the plug raises after the handler",
         %{tracked: tracked} do
      test = self()

      fun = fn request, _info ->
        watch_signal(request, self())
        reader = ReadableStream.get_reader(request.body)
        first = catch_exit(await(ReadableStreamDefaultReader.read(reader)))
        assert_receive :aborted, 5_000
        send(test, {:first, first})
        Response.new("not sent")
      end

      error =
        assert_raise Plug.Conn.WrapperError, fn ->
          call(conn(:post, "/", fun, body: "abc", reads: [{:error, :closed}]))
        end

      assert %Plug.BadRequestError{} = error.reason
      assert error.conn.state == :unset

      assert_received {:first,
                       %TypeError{message: "The body of the request is not complete: " <> _}}

      refute_received {PlugAdapter, :head, _status}
      assert_end(tracked)
    end

    test "that raises before the head: the plug raises that error after a failure of the handler",
         %{tracked: tracked} do
      test = self()

      fun = fn request, _info ->
        send(test, {:read, catch_exit(await(Request.text(request)))})
        raise "after the read"
      end

      error =
        assert_raise Plug.Conn.WrapperError, fn ->
          call(
            conn(:post, "/", fun, body: "abc", reads: [{:raise, RuntimeError.exception("gone")}])
          )
        end

      assert %RuntimeError{message: "gone"} = error.reason

      assert_received {:read,
                       %TypeError{message: "The body of the request is not complete: gone"}}

      assert_end(tracked)
    end

    test "waits when the process of the conn stops", %{tracked: tracked} do
      test = self()

      fun = fn request, _info ->
        send(test, {:read, catch_exit(await(Request.text(request)))})
        Response.new("")
      end

      c = call_async(conn(:post, "/", fun, body: "abc", reads: [:pause]))
      assert_receive {PlugAdapter, :paused, ^c}
      Process.exit(c, :kill)

      assert_receive {:read,
                      %TypeError{message: "The body of the request is not complete: :closed"}}

      stopped(tracked)
    end

    test "that times out raises Plug.TimeoutError", %{tracked: tracked} do
      fun = fn request, _info -> Response.new(await(Request.text(request))) end

      error =
        assert_raise Plug.Conn.WrapperError, fn ->
          call(conn(:post, "/", fun, body: "abc", reads: [{:error, :timeout}]))
        end

      assert %Plug.TimeoutError{} = error.reason
      assert_end(tracked)
    end

    # A process of the handler reads the body of the request after the head,
    # while a pull of the body of the response waits. The failure of the
    # read stops the response, and cancels the body of the response. (When
    # the pull itself reads the body, the error of its read can error the
    # stream before the cancel: then the Standard does not call `cancel`.)
    test "that fails during the response stops the response", %{tracked: tracked} do
      test = self()

      fun = fn request, _info ->
        watch_signal(request, test)

        reader =
          spawn(fn ->
            receive do
              :read -> send(test, {:read, catch_exit(await(Request.text(request)))})
            end
          end)

        send(test, {:reader, reader})

        Response.new(
          ReadableStream.new(%{
            pull: fn _controller ->
              send(test, :pull)
              Promise.new(fn _resolve, _reject -> :ok end)
            end,
            cancel: fn _reason -> send(test, :cancel) end
          })
        )
      end

      c = call_async(conn(:post, "/", fun, body: "abc", reads: [{:more, "a"}, {:error, :closed}]))
      assert_receive {:reader, reader}
      assert_receive {PlugAdapter, :head, 200}
      assert_receive :pull
      send(reader, :read)
      assert_receive {:read, %TypeError{message: "The body of the request is not complete" <> _}}
      assert_receive {:called, ^c, {:raised, %Plug.Conn.WrapperError{} = error}}
      assert %Plug.BadRequestError{} = error.reason
      assert error.conn.state == :chunked
      assert_receive :aborted
      assert_receive :cancel
      assert_end(tracked)
    end

    test "after the end of the exchange fails", %{tracked: tracked} do
      test = self()

      fun = fn request, _info ->
        reader =
          spawn(fn ->
            receive do
              :read -> send(test, {:read, catch_exit(await(Request.text(request)))})
            end
          end)

        send(test, {:reader, reader})
        Response.new("done")
      end

      assert call(conn(:post, "/", fun, body: "abc")).resp_body == "done"
      assert_received {:reader, reader}
      send(reader, :read)
      assert_receive {:read, %TypeError{message: "The body of the request is not complete" <> _}}
      assert_end(tracked)
    end

    test "that waits in the mailbox at the end of the exchange fails", %{tracked: tracked} do
      test = self()

      fun = fn request, _info ->
        spawn(fn ->
          receive do
            :read -> send(test, {:read, catch_exit(await(Request.text(request)))})
          end
        end)
        |> then(&send(test, {:reader, &1}))

        Response.new("done")
      end

      c = call_async(conn(:post, "/", fun, body: "abc", sends: [:pause]))
      assert_receive {:reader, reader}
      assert_receive {PlugAdapter, :paused, ^c}
      send(reader, :read)
      await_message(c, :read)
      PlugAdapter.go(c)
      assert_receive {:called, ^c, {:ok, %Plug.Conn{status: 200}}}

      assert_receive {:read,
                      %TypeError{message: "The body of the request is not complete: :closed"}}

      stopped(tracked)
    end
  end

  # The scheduler interrupts a process after 4000 reductions. The process of
  # the conn uses a part of them before the call: thus the interruption comes
  # at a known point of the call. Other processes use the schedulers, and
  # the process has a low priority: thus the test can suspend it at that
  # point.
  # The example of "The parts of the path" in `Web`.
  defmodule Station do
    use Web

    @station URLPattern.new(%{pathname: "/station/:id{/}?"})

    @impl Web
    def fetch(request, _event) do
      with %{pathname: %{groups: groups}} <- URLPattern.exec(@station, Request.url(request)),
           {:ok, id} <- decode(groups["id"]) do
        Response.json(%{id: id})
      else
        nil -> Response.new("Not Found", status: 404)
        :error -> Response.new("Bad Request", status: 400)
      end
    end

    defp decode(text) do
      {:ok, decode_uri_component(text)}
    rescue
      URIError -> :error
    end
  end

  test "a handler decodes a group of the path" do
    for {path, status, body} <- [
          {"/station/pk1%3Adev_1", 200, ~s({"id":"pk1:dev_1"})},
          {"/station/a/", 200, ~s({"id":"a"})},
          {"/station/pk1%zz", 400, "Bad Request"},
          {"/station//a", 404, "Not Found"},
          {"/station/a/b", 404, "Not Found"}
        ] do
      conn = Web.call(Plug.Test.conn(:get, path), Station)
      assert {conn.status, conn.resp_body} == {status, body}
    end
  end

  describe "the option :max_body_size" do
    # The function is the handler: the conn needs no header `x-fun`.
    defp call_limit(conn, limit, fun), do: Web.call(conn, handler: fun, max_body_size: limit)

    defp text(request, _event), do: Response.new(await(Request.text(request)))

    # With no `Content-Length`: a chunked body of HTTP/1.1.
    defp chunked(body) do
      conn = conn(:post, "/", nil, body: body, headers: [{"transfer-encoding", "chunked"}])
      Plug.Conn.delete_req_header(conn, "content-length")
    end

    test "a body of the limit is complete, and a larger one gives the status 413",
         %{tracked: tracked} do
      for make <- [&conn(:post, "/", nil, body: &1), &chunked/1] do
        assert call_limit(make.("12345"), 5, &text/2).resp_body == "12345"
        assert call_limit(make.("123456"), :infinity, &text/2).resp_body == "123456"

        error =
          assert_raise Plug.Conn.WrapperError, fn -> call_limit(make.("123456"), 5, &text/2) end

        assert %Plug.Parsers.RequestTooLargeError{message: message} = error.reason
        assert message =~ "larger than the option :max_body_size of the plug Web (5 bytes)"
        assert Plug.Exception.status(error.reason) == 413
      end

      assert_end(tracked)
    end

    # The limit applies to each read, thus also to a read of the stream.
    test "a read of the stream gets the bytes up to the limit, and then the error",
         %{tracked: tracked} do
      test = self()

      fun = fn request, _event ->
        reader = ReadableStream.get_reader(request.body)
        send(test, {:first, await(ReadableStreamDefaultReader.read(reader)).value})
        send(test, {:error, catch_exit(await(ReadableStreamDefaultReader.read(reader)))})
        Response.new("handled", status: 413)
      end

      conn = chunked(String.duplicate("a", 65_536) <> "bc")
      conn = call_limit(conn, 65_537, fun)
      assert {conn.status, conn.resp_body} == {413, "handled"}
      assert_received {:first, %Uint8Array{} = first}
      assert Uint8Array.to_binary(first) == String.duplicate("a", 65_536)
      assert_received {:error, %TypeError{cause: {:max_body_size, 65_537}}}
      assert_end(tracked)
    end

    # The conn gave no bytes, thus the next plug can read all of them.
    test "a large Content-Length fails before a read of the conn", %{tracked: tracked} do
      conn =
        call_limit(conn(:post, "/", nil, body: "123456"), 5, fn request, _event ->
          assert %TypeError{cause: {:max_body_size, 5}} = catch_exit(await(Request.text(request)))
          nil
        end)

      refute conn.halted
      assert {:ok, "123456", _conn} = Plug.Conn.read_body(conn)

      # A handler that does not read the body gets no error.
      conn = conn(:post, "/", nil, body: "123456")
      assert call_limit(conn, 5, fn _request, _event -> Response.new("a") end).status == 200
      assert_end(tracked)
    end

    test "a different failure of the handler is not the fault of the client",
         %{tracked: tracked} do
      for fun <- [
            fn request, _event ->
              catch_exit(await(Request.text(request)))
              raise "a defect of the handler"
            end,
            # The same limit, for a different body.
            fn _request, _event ->
              raise TypeError, message: "a response of fetch", cause: {:max_body_size, 5}
            end
          ] do
        conn = conn(:post, "/", nil, body: "123456")
        error = assert_raise Plug.Conn.WrapperError, fn -> call_limit(conn, 5, fun) end
        assert Plug.Exception.status(error.reason) == 500
      end

      assert_end(tracked)
    end

    test "Bandit sends the status 413, with no entry in the log" do
      options = [handler: &__MODULE__.echo/2, max_body_size: 5]

      {:ok, server} =
        BanditServer.start_link(plug: {Web, options}, port: 0, startup_log: false, scheme: :http)

      {:ok, {_address, port}} = ThousandIsland.listener_info(server)
      url = "http://localhost:#{port}/"

      log =
        capture_log(fn ->
          for {body, status} <- [{"12345", 200}, {"123456", 413}] do
            response = await(Web.fetch(url, method: "POST", body: body))
            assert response.status == status
            await(Response.text(response))

            stream = ReadableStream.from([body])
            init = [method: "POST", body: stream, duplex: "half"]
            assert await(Web.fetch(url, init)).status == status
          end
        end)

      refute log =~ "[error]"
    end
  end

  # The handler of the server of a test.
  def echo(request, _event), do: Response.new(await(Request.text(request)))

  describe "the start of the exchange" do
    @reductions 4_000
    @points 3_400..(@reductions - 1)

    # The processes that use the schedulers stop before the checks of the
    # processes of the test.
    defp with_busy_schedulers(fun) do
      busy = for _index <- 1..(2 * System.schedulers_online()), do: spawn_monitor(&spin/0)
      result = fun.()

      for {pid, ref} <- busy do
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
      end

      result
    end

    defp spin, do: spin()

    # A process of the conn that waits at the point `point` of the call.
    defp suspended_call(conn, fun, point) do
      test = self()

      c =
        spawn(fn ->
          Process.flag(:priority, :low)
          :erlang.yield()
          send(test, {:calls, self()})
          :erlang.bump_reductions(point)
          Web.call(conn, fun)
        end)

      assert_receive {:calls, ^c}
      try do: :erlang.suspend_process(c), catch: (:error, :badarg -> false)
      c
    end

    # The reference tells the calls apart: the handler of an earlier call can
    # run late.
    defp start_handler(test, ref) do
      fn _request, event ->
        send(test, {:active, ref, ExtendableEvent.wait_until(event, Promise.resolve(:done))})
        Response.new("")
      end
    end

    test "with an interruption at each point: the event takes the first promise",
         %{tracked: tracked} do
      conn = Plug.Test.conn(:get, "/")

      with_busy_schedulers(fn ->
        for point <- @points do
          ref = make_ref()
          c = suspended_call(conn, start_handler(self(), ref), point)
          # The other processes can do their work now.
          :erlang.yield()
          if Process.alive?(c), do: :erlang.resume_process(c)
          assert_receive {:active, ^ref, :ok}, 5_000
        end
      end)

      stopped(tracked)
    end

    test "with a stop of the process of the conn at each point: each process stops, and " <>
           "a handler that did not start gets no call",
         %{tracked: tracked} do
      conn = Plug.Test.conn(:get, "/")

      # The state of the handler process at the stop.
      states =
        with_busy_schedulers(fn ->
          fn -> Enum.map(@points, &stop_at(conn, &1)) end
          |> Stream.repeatedly()
          |> Stream.take(20)
          |> Enum.find(&(:waits in &1))
        end)

      assert states != nil
      stopped(tracked)
    end

    defp stop_at(conn, point) do
      call = make_ref()
      c = suspended_call(conn, start_handler(self(), call), point)
      state = with {:monitors, [process: h]} <- Process.info(c, :monitors), do: handler_state(h)
      Process.exit(c, :kill)

      case state do
        {:waits, h} ->
          ref = Process.monitor(h)
          assert_receive {:DOWN, ^ref, :process, ^h, _reason}
          refute_received {:active, ^call, _result}
          :waits

        _other ->
          :other
      end
    end

    # The handler process waits for the message of its start. One read gives
    # its state at one moment.
    defp handler_state(h) do
      case Process.info(h, [:status, :current_function, :messages]) do
        [
          status: :waiting,
          current_function: {Web.Internal.FetchEvent, :handle, 4},
          messages: []
        ] ->
          {:waits, h}

        _other ->
          nil
      end
    end
  end

  # The signal has a process only for a use that needs one. See
  # `tla/AbortSignal.tla`.
  describe "the signal of the request" do
    defp signal_processes(tracked) do
      Enum.filter(Processes.list(tracked), fn pid ->
        case Process.info(pid, :dictionary) do
          {:dictionary, dictionary} -> dictionary[:"$initial_call"] == {SignalProcess, :init, 1}
          nil -> false
        end
      end)
    end

    test "has no process for a handler that only reads it, or that does not use it",
         %{tracked: tracked} do
      test = self()

      read = fn request, _event ->
        refute AbortSignal.aborted?(request.signal)
        assert AbortSignal.throw_if_aborted(request.signal) == :ok
        assert await(Request.text(request)) == "abc"
        assert signal_processes(tracked) == []
        tell(test, {:signal, request.signal})
      end

      for fun <- [read, fn request, _event -> tell(test, {:signal, request.signal}) end] do
        assert call(conn(:post, "/", fun, body: "abc")).status == 200
        assert signal_processes(tracked) == []
        assert_received {:signal, signal}

        # No abort comes after a complete response, also after the stop of
        # the watcher.
        for _time <- [:before_stop, :after_stop] do
          refute AbortSignal.aborted?(signal)
          assert AbortSignal.reason(signal) == nil
          await_exchange_stop(tracked)
        end

        assert {:ok, subscription} = AbortSignal.subscribe(signal)
        assert AbortSignal.receive_abort(subscription, 0, true) == :ok
        assert AbortSignal.unsubscribe(subscription) == :ok
      end

      assert signal_processes(tracked) == []
      assert_end(tracked)
    end

    test "is aborted for each later read, with no process, when no code waits for the abort",
         %{tracked: tracked} do
      test = self()

      failed_read = fn request, _event ->
        assert %TypeError{} = catch_exit(await(Request.text(request)))
        # The process of the conn tells the watcher after its answer.
        Poll.eventually(fn -> AbortSignal.aborted?(request.signal) end)
        assert AbortSignal.subscribe(request.signal) == {:error, :aborted}
        tell(test, {:signal, request.signal})
      end

      raised = fn request, _event ->
        send(test, {:signal, request.signal})
        raise "boom"
      end

      for fun <- [failed_read, raised] do
        conn = conn(:post, "/", fun, body: "abc", reads: [{:error, :closed}])
        assert_raise Plug.Conn.WrapperError, fn -> call(conn) end
        assert_received {:signal, signal}
        await_exchange_stop(tracked)
        assert AbortSignal.aborted?(signal)
        assert %DOMException{name: "AbortError"} = AbortSignal.reason(signal)
        assert AbortSignal.subscribe(signal) == {:error, :aborted}
        assert signal_processes(tracked) == []
      end

      assert_end(tracked)
    end

    test "stops a fetch and a wait for a lock of the handler when the client goes away",
         %{tracked: tracked} do
      test = self()
      # The server accepts the connection, and gives no response.
      {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
      {:ok, port} = :inet.port(listener)
      name = "signal of a request #{inspect(make_ref())}"

      uses = [
        fn signal ->
          response = fetch("http://127.0.0.1:#{port}/", signal: signal)
          {:ok, _socket} = :gen_tcp.accept(listener, 5_000)
          response
        end,
        fn signal -> LockManager.request(name, [signal: signal], fn _lock -> :not_called end) end
      ]

      # The test has the lock: the request of the handler waits.
      {release, resolve, _reject} = Promise.with_resolvers()

      held =
        LockManager.request(name, fn _lock ->
          send(test, :held)
          release
        end)

      assert_receive :held

      for use <- uses do
        fun = fn request, _event ->
          promise = use.(request.signal)
          send(test, :waiting)
          send(test, {:outcome, catch_exit(await(promise))})
          Response.new("late")
        end

        c = call_async(conn(:get, "/", fun))
        assert_receive :waiting, 5_000
        assert [_pid] = signal_processes(tracked)
        Process.exit(c, :kill)
        assert_receive {:outcome, %DOMException{name: "AbortError"}}
        await_exchange_stop(tracked)
      end

      resolve.(:done)
      assert await(held) == :done
      :gen_tcp.close(listener)
      stopped(tracked)
    end
  end

  describe "the context" do
    test "the handler process has the callers and the metadata of the logger of the conn process",
         %{tracked: tracked} do
      test = self()
      put_metadata(:request_id, "r1")

      fun = fn _request, _info ->
        tell(test, {:context, Process.get(:"$callers"), Logger.metadata()})
      end

      call(conn(:get, "/", fun))
      assert_received {:context, [^test | _callers], metadata}
      assert metadata[:request_id] == "r1"
      assert_end(tracked)
    after
      Logger.reset_metadata()
    end

    # A plug of the application gives a value, such as the user of the session.
    test "the handler, its promises, and its streams have the variables of the plug",
         %{tracked: tracked} do
      user = AsyncContext.Variable.new(default_value: "a guest")

      fun = fn _request, _event ->
        name = await(Promise.new(fn resolve, _ -> resolve.(AsyncContext.Variable.get(user)) end))

        Response.new(
          ReadableStream.new(%{
            pull: fn controller ->
              text = "#{name}, #{AsyncContext.Variable.get(user)}"
              ReadableStreamDefaultController.enqueue(controller, text)
              ReadableStreamDefaultController.close(controller)
            end
          })
        )
      end

      # One process has all the requests of a connection.
      for name <- ["Ann", "Sam"] do
        conn = AsyncContext.Variable.run(user, name, fn -> call(conn(:get, "/", fun)) end)
        assert conn.resp_body == "#{name}, #{name}"
      end

      assert call(conn(:get, "/", fun)).resp_body == "a guest, a guest"
      assert_end(tracked)
    end

    # The client causes the event, and not the code of the application.
    test "a listener of the signal has no value of a variable of the plug", %{tracked: tracked} do
      test = self()
      user = AsyncContext.Variable.new(default_value: "a guest")

      fun = fn request, _event ->
        AbortSignal.add_event_listener(request.signal, "abort", fn _event ->
          send(test, {:listener, AsyncContext.Variable.get(user)})
        end)

        raise "the user is #{AsyncContext.Variable.get(user)}"
      end

      assert_raise Plug.Conn.WrapperError, ~r/the user is Ann/, fn ->
        AsyncContext.Variable.run(user, "Ann", fn -> call(conn(:get, "/", fun)) end)
      end

      assert_receive {:listener, "a guest"}
      assert_end(tracked)
    end

    test "a listener of the signal runs with the callers and the metadata " <>
           "of the logger of the conn process",
         %{tracked: tracked} do
      test = self()
      put_metadata(:request_id, "r2")

      fun = fn request, _info ->
        send(@observer, {:context, request.signal, test, self()})

        receive do
          :watching -> raise "handler"
        end
      end

      assert_raise Plug.Conn.WrapperError, fn -> call(conn(:get, "/", fun)) end
      assert_receive {:context, [^test | _callers], metadata}
      assert metadata[:request_id] == "r2"
      assert_end(tracked)
    after
      Logger.reset_metadata()
    end
  end

  describe "the end of the exchange" do
    test "takes the messages of the exchange from the mailbox", %{tracked: tracked} do
      test = self()

      fun = fn request, _info ->
        spawn(fn ->
          receive do
            :read -> send(test, {:read, catch_exit(await(Request.text(request)))})
          end
        end)
        |> then(&send(test, {:reader, &1}))

        Response.new(
          ReadableStream.new(%{
            pull: fn controller -> ReadableStreamDefaultController.enqueue(controller, "a") end
          })
        )
      end

      c =
        call_async(
          conn(:post, "/", fun, body: "abc", chunks: [:pause], reads: [:pause, {:error, :closed}])
        )

      assert_receive {:reader, reader}
      assert_receive {PlugAdapter, :paused, ^c}
      send(reader, :read)
      await_message(c, :read)
      PlugAdapter.go(c)
      assert_receive {PlugAdapter, :paused, ^c}
      await_answer(c)
      PlugAdapter.go(c)

      assert_receive {:called, ^c,
                      {:raised, %Plug.Conn.WrapperError{reason: %Plug.BadRequestError{}}}}

      assert_receive {:read, %TypeError{}}
      stopped(tracked)
    end
  end

  describe "a read of the stream body that waits at the end of the exchange" do
    # The process of the conn is the test process: it continues after the
    # exchange, as the process of a connection with keep-alive.
    test "gives no message to the process of the conn", %{tracked: tracked} do
      fun = fn request, _info ->
        reader =
          spawn(fn ->
            receive do
              :read -> catch_exit(await(Request.text(request)))
            end
          end)

        # Only a read of the process of the conn starts the pull.
        pull = fn _controller ->
          send(reader, :read)
          Promise.new(fn _resolve, _reject -> :ok end)
        end

        Response.new(ReadableStream.new(%{pull: pull}, %{high_water_mark: 0}))
      end

      assert_raise Plug.Conn.WrapperError, fn ->
        call(conn(:post, "/", fun, body: "abc", reads: [{:error, :closed}]))
      end

      assert_end(tracked)
    end
  end

  describe "the stream body of the response" do
    test "that stops during a read gives a response with no end", %{tracked: tracked} do
      test = self()

      fun = fn _request, _info ->
        stream =
          ReadableStream.new(%{pull: fn _controller -> send(test, :pull) end}, high_water_mark: 0)

        send(test, {:stream, stream})
        send(test, {:handler, self()})
        Response.new(stream)
      end

      c = call_async(conn(:get, "/", fun))
      assert_receive {:stream, stream}
      assert_receive {:handler, h}
      assert_receive :pull
      send(h, :not_of_the_exchange)
      Process.exit(stream.controller_pid, :kill)

      assert_receive {:called, ^c,
                      {:raised, %Plug.Conn.WrapperError{reason: %TypeError{} = error}}}

      assert error.message =~ "The body of the response stopped"
      stopped(tracked)
    end

    test "of known bytes that a read used is a failure", %{tracked: tracked} do
      fun = fn _request, _info ->
        response = Response.new("a")
        await(Response.text(response))
        response
      end

      error = assert_raise Plug.Conn.WrapperError, fn -> call(conn(:get, "/", fun)) end
      assert %TypeError{message: "The body of the response is already used."} = error.reason
      assert_end(tracked)
    end

    test "of a view goes as a stream", %{tracked: tracked} do
      conn =
        call(conn(:get, "/", fn _request, _info -> Response.new(Uint8Array.from("view")) end))

      assert conn.resp_body == "view"
      assert_end(tracked)
    end
  end

  describe "a promise of the handler" do
    test "that stops before it settles is a failure", %{tracked: tracked} do
      test = self()

      fun = fn _request, _info ->
        promise = Promise.new(fn _resolve, _reject -> :ok end)
        send(test, {:promise, promise})
        promise
      end

      c = call_async(conn(:get, "/", fun))
      assert_receive {:promise, promise}
      Process.exit(promise.pid, :kill)
      assert_receive {:called, ^c, {:raised, %Plug.Conn.WrapperError{reason: %TypeError{}}}}
      stopped(tracked)
    end
  end

  describe "the info" do
    test "has nil for an address that is not an IP address" do
      test = self()
      fun = fn _request, info -> tell(test, info) end
      peer_data = %{address: {:local, "/tmp/socket"}, port: 0, ssl_cert: nil}

      :get |> conn("/", fun, peer_data: peer_data) |> Map.put(:remote_ip, nil) |> call()
      assert_received %{remote_address: nil, local_address: "127.0.0.1:111318"}

      # A proxy in front of a socket of the file system: a plug sets
      # `conn.remote_ip` from its header.
      :get
      |> conn("/", fun, peer_data: peer_data)
      |> Map.put(:remote_ip, {203, 0, 113, 5})
      |> call()

      assert_received %{remote_address: "203.0.113.5"}
    end
  end

  describe "a failure of the conn" do
    test "at the head is a failure of the plug, and the signal aborts", %{tracked: tracked} do
      test = self()

      fun = fn request, _info ->
        watch_signal(request, test)
        Response.new("a")
      end

      error =
        assert_raise Plug.Conn.WrapperError, fn ->
          call(conn(:get, "/", fun, sends: [{:raise, RuntimeError.exception("closed")}]))
        end

      assert %RuntimeError{message: "closed"} = error.reason
      assert_receive :aborted
      assert_end(tracked)
    end

    test "at a chunk is a failure of the plug", %{tracked: tracked} do
      fun = fn _request, _info -> Response.new(ReadableStream.new(bytes_source(["a"]))) end

      error =
        assert_raise Plug.Conn.WrapperError, fn ->
          call(conn(:get, "/", fun, chunks: [{:raise, RuntimeError.exception("closed")}]))
        end

      assert %RuntimeError{message: "closed"} = error.reason
      assert_end(tracked)
    end
  end

  describe "the property" do
    # The body of the response, the read of the body of the request, and
    # the failure of the conn.
    defp exchange_case do
      gen all(
            body <-
              one_of([
                tuple({constant(:bytes), binary(max_length: 4)}),
                tuple({constant(:stream), list_of(binary(max_length: 3), max_length: 4)}),
                tuple({constant(:stream_error), list_of(binary(max_length: 3), max_length: 3)}),
                constant(:raise),
                constant(nil)
              ]),
            read <- member_of([:none, :all, :fails]),
            gone <-
              one_of([
                constant(:never),
                constant(:head),
                tuple({constant(:chunk), integer(0..3), member_of([:error, :raise])})
              ])
          ) do
        {body, read, gone}
      end
    end

    defp handler_fun(body, read, test) do
      fn request, _info ->
        watch_signal(request, test)

        if read != :none do
          send(test, {:read, read_text(request)})
        end

        case body do
          {:bytes, data} -> Response.new(data)
          {:stream, chunks} -> Response.new(ReadableStream.new(bytes_source(chunks)))
          {:stream_error, chunks} -> Response.new(ReadableStream.new(failing_source(chunks)))
          :raise -> raise "handler"
          nil -> nil
        end
      end
    end

    defp read_text(request) do
      await(Request.text(request))
    catch
      :exit, reason -> reason
    end

    defp failing_source(chunks) do
      %{
        start: fn controller ->
          Enum.each(chunks, &ReadableStreamDefaultController.enqueue(controller, &1))
        end,
        pull: fn controller ->
          ReadableStreamDefaultController.error(controller, RuntimeError.exception("source"))
        end
      }
    end

    defp script(:fails, gone), do: [reads: [{:error, :closed}]] ++ script(:none, gone)
    defp script(_read, :never), do: []
    defp script(_read, :head), do: [sends: [{:raise, RuntimeError.exception("closed")}]]

    defp script(_read, {:chunk, count, how}) do
      failure =
        if how == :error, do: {:error, :closed}, else: {:raise, RuntimeError.exception("closed")}

      [chunks: List.duplicate(:ok, count) ++ [failure]]
    end

    defp run_exchange(conn) do
      {:ok, call(conn)}
    rescue
      exception -> {:raised, exception}
    end

    defp written do
      receive do
        {PlugAdapter, :chunk, data} -> data <> written()
      after
        0 -> ""
      end
    end

    # The response is complete when the conn has all the body, and the end.
    defp complete?(body, read, gone, written) do
      case body do
        _body when read == :fails -> false
        # The next plug gets the conn only with the complete body.
        nil -> read == :none
        _body when gone == :head -> false
        {:bytes, _data} -> true
        {:stream, chunks} -> written == Enum.join(chunks)
        _other -> false
      end
    end

    defp observer do
      unless Process.whereis(@observer) do
        Process.register(spawn(&observe/0), @observer)
      end
    end

    property "the signal aborts when the response is not complete, and each process stops",
             %{tracked: tracked} do
      test = self()

      check all({body, read, gone} <- exchange_case(), max_runs: 60) do
        observer()
        fun = handler_fun(body, read, test)
        conn = conn(:post, "/", fun, [body: "abc"] ++ script(read, gone))
        result = run_exchange(conn)
        await_exchange_stop(tracked)
        written = written()

        if complete?(body, read, gone, written) do
          assert {:ok, %Plug.Conn{}} = result
          refute_received :aborted

          case body do
            {:bytes, data} -> assert elem(result, 1).resp_body == data
            {:stream, chunks} -> assert written == Enum.join(chunks)
            nil -> assert %{state: :unset, halted: false} = elem(result, 1)
          end
        else
          assert_receive :aborted, 5_000

          case {body, read, gone, result} do
            {_body, :fails, _gone, {:raised, error}} ->
              assert %Plug.BadRequestError{} = error.reason

            {:raise, _read, _gone, {:raised, error}} ->
              assert %RuntimeError{message: "handler"} = error.reason

            {nil, :all, _gone, {:raised, error}} ->
              assert %TypeError{message: "The handler gave nil after a read" <> _} = error.reason

            {_body, _read, :head, {:raised, error}} ->
              assert %RuntimeError{message: "closed"} = error.reason

            {_body, _read, {:chunk, _count, :error}, {:ok, conn}} ->
              assert conn.halted

            # A failure of the conn at a chunk, or a failure of the stream.
            {{kind, _chunks}, _read, gone, {:raised, error}} ->
              assert %RuntimeError{message: message} = error.reason

              assert {kind, message} == {:stream_error, "source"} or
                       (message == "closed" and match?({:chunk, _count, :raise}, gone))
          end
        end

        case {body, read} do
          {_body, :none} -> refute_received {:read, _result}
          {_body, :all} -> assert_received {:read, "abc"}
          {_body, :fails} -> assert_received {:read, %TypeError{}}
        end

        assert written == binary_part(expected(body), 0, byte_size(written))

        # One head, when the handler gives a response, and the conn takes
        # the head.
        if read == :fails or body in [:raise, nil] or gone == :head do
          refute_received {PlugAdapter, :head, _status}
        else
          assert_received {PlugAdapter, :head, 200}
        end

        refute_received {PlugAdapter, _tag, _data}
        stopped(tracked)
      end
    end

    defp expected({:bytes, _data}), do: ""
    defp expected({kind, chunks}) when kind in [:stream, :stream_error], do: Enum.join(chunks)
    defp expected(body) when body in [:raise, nil], do: ""
  end

  describe "with Bandit" do
    # The function of the handler goes in the header `x-fun` of the
    # request.
    defp served(url, fun, init \\ []) do
      headers = [{"x-fun", encode(fun)} | Keyword.get(init, :headers, [])]
      await(Web.fetch(url, Keyword.put(init, :headers, headers)))
    end

    defp body_text(response), do: await(Response.text(response))

    defp body_term(response),
      do:
        response
        |> Response.bytes()
        |> await()
        |> Uint8Array.to_binary()
        |> :erlang.binary_to_term()

    defp set_env(key, value) do
      previous = Application.get_env(:web, key)
      Application.put_env(:web, key, value)

      on_exit(fn ->
        if previous == nil,
          do: Application.delete_env(:web, key),
          else: Application.put_env(:web, key, previous)
      end)
    end

    # HTTP/2 for each request, and trust in the certificate authority of
    # the test server. The pools start again after each change.
    defp use_http2 do
      on_exit(&restart_pools/0)
      set_env(:tls_options, cacertfile: Path.join(@ssl_directory, "test_ca.pem"))
      set_env(:http_protocols, [:http2])
      restart_pools()
    end

    defp restart_pools do
      :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
      {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
    end

    defp stream_of(chunks) do
      ReadableStream.new(%{
        start: fn controller ->
          Enum.each(chunks, &ReadableStreamDefaultController.enqueue(controller, &1))
          ReadableStreamDefaultController.close(controller)
        end
      })
    end

    test "HTTP/1.1: a response of bytes, of a stream, and of the body of the request", %{
      base: base
    } do
      response =
        served(base <> "/a?b=1", fn request, info ->
          Response.new("#{request.method} #{Request.url(request)} #{info.remote_address}",
            headers: [{"set-cookie", "a=1"}, {"set-cookie", "b=2"}]
          )
        end)

      assert response.status == 200
      assert Headers.get_set_cookie(response.headers) == ["a=1", "b=2"]
      assert body_text(response) =~ ~r"^GET http://localhost:\d+/a\?b=1 127\.0\.0\.1:\d+$"

      stream = served(base, fn _request, _info -> Response.new(stream_of(["a", "b"])) end)
      assert body_text(stream) == "ab"

      body = :binary.copy("0123456789", 200_000)

      echo =
        served(base, fn request, _info -> Response.new(request.body) end,
          method: "POST",
          body: stream_of([body, body]),
          duplex: "half"
        )

      assert body_text(echo) == body <> body
    end

    # The process of a request gives its connection back to the pool after
    # it settles the promise of the body. The second request waits for that:
    # then it gets the connection of the first request, the connection that
    # came back last.
    test "HTTP/1.1: each exchange of a connection leaves no message in its process",
         %{base: base, port: port} do
      fun = fn _request, _info ->
        [c | _callers] = Process.get(:"$callers")
        Response.new(:erlang.term_to_binary(c))
      end

      first = base |> served(fun) |> body_term()
      pool = Pool.get({:http, "localhost", port})
      Poll.eventually(fn -> map_size(:sys.get_state(pool).slots) == 0 end)
      second = base |> served(fun) |> body_term()

      assert first == second
      {:messages, messages} = Process.info(first, :messages)
      refute Enum.any?(messages, &(is_tuple(&1) and tuple_size(&1) > 1 and exchange_tag?(&1)))
    end

    test "HTTP/2: a response of a stream, of the body of the request, and the ALPN protocol",
         %{tls_base: tls_base} do
      use_http2()

      response =
        served(tls_base, fn request, info ->
          Response.new(stream_of([info.alpn, " ", request.method]))
        end)

      assert body_text(response) == "h2 GET"

      body = :binary.copy("0123456789", 100_000)

      echo =
        served(tls_base, fn request, _info -> Response.new(request.body) end,
          method: "PUT",
          body: stream_of([body, "end"]),
          duplex: "half"
        )

      assert body_text(echo) == body <> "end"
    end

    @tag :capture_log
    test "a failure before the head gives the status 500, and the server logs it", %{base: base} do
      log =
        capture_log(fn ->
          response = served(base, fn _request, _info -> raise "handler failure" end)
          assert {response.status, body_text(response)} == {500, ""}
        end)

      assert log =~ "handler failure"
    end

    test "a handler that gives nil, with no next plug, gives the status 500", %{base: base} do
      log =
        capture_log(fn ->
          assert served(base, fn _request, _event -> nil end).status == 500
        end)

      assert log =~ "Plug.Conn.NotSentError"
    end

    test "HTTP/1.0 with no host, and a host that the URL parser refuses, get the status 400",
         %{port: port} do
      test = self()
      fun = fn _request, _info -> send(test, :called) end

      log =
        capture_log(fn ->
          for head <- ["GET /a HTTP/1.0\r\n", "GET /a HTTP/1.1\r\nhost: 1.2.3.999\r\n"] do
            {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
            :ok = :gen_tcp.send(socket, [head, "x-fun: ", encode(fun), "\r\n\r\n"])
            {:ok, response} = :gen_tcp.recv(socket, 0)
            assert response =~ ~r/^HTTP\/1\.[01] 400 /
            :ok = :gen_tcp.close(socket)
          end
        end)

      assert log == ""
      refute_received :called
    end

    # Bandit closes the HTTP/1.1 connection. Bandit 1.15 does not reset an
    # HTTP/2 stream after a failure of a plug: the client waits until the
    # connection closes. Thus this test uses only HTTP/1.1.
    @tag :capture_log
    test "a failure after the head gives a body with no end", %{base: base} do
      fun = fn _request, _info ->
        Response.new(
          ReadableStream.new(%{
            start: fn controller -> ReadableStreamDefaultController.enqueue(controller, "a") end,
            pull: fn controller ->
              ReadableStreamDefaultController.error(controller, RuntimeError.exception("cut"))
            end
          })
        )
      end

      response = served(base, fun)
      assert response.status == 200
      assert %TypeError{} = catch_exit(body_text(response))
    end

    # Plug has no text for these statuses, and HTTP/1.1 sends the text.
    test "HTTP/1.1: a status that Plug does not know gives the status 500, and the log tells the setting",
         %{base: base} do
      for body <- ["text", nil, :stream], status <- [299, 522] do
        fun = fn _request, _info ->
          body = if body == :stream, do: stream_of(["a", "b"]), else: body
          Response.new(body, status: status, status_text: "My Text")
        end

        log =
          capture_log(fn ->
            response = served(base, fun)
            assert {body, response.status, body_text(response)} == {body, 500, ""}
          end)

        assert log =~ "unknown status code #{status}"
        assert log =~ "config :plug, :statuses"
      end

      # A status with a text in Plug, also a rare one.
      response = served(base, fn _request, _info -> Response.new("teapot", status: 418) end)
      assert {response.status, body_text(response)} == {418, "teapot"}
    end

    test "HTTP/2: a status that Plug does not know goes to the client", %{tls_base: tls_base} do
      use_http2()

      for {body, text} <- [{"text", "text"}, {:stream, "ab"}], status <- [299, 522] do
        fun = fn _request, _info ->
          Response.new(if(body == :stream, do: stream_of(["a", "b"]), else: body), status: status)
        end

        response = served(tls_base, fun)
        assert {response.status, body_text(response)} == {status, text}
      end
    end

    test "a client that goes away aborts the signal, and cancels the stream body",
         %{port: port, tracked: tracked} do
      test = self()

      fun = fn request, _info ->
        watch_signal(request, test)

        Response.new(
          ReadableStream.new(%{
            pull: fn controller ->
              ReadableStreamDefaultController.enqueue(controller, :binary.copy("x", 65_536))
            end,
            cancel: fn _reason -> send(test, :cancel) end
          })
        )
      end

      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

      :ok =
        :gen_tcp.send(socket, [
          "GET / HTTP/1.1\r\nhost: localhost\r\nx-fun: ",
          encode(fun),
          "\r\n\r\n"
        ])

      {:ok, "HTTP/1.1 200" <> _} = :gen_tcp.recv(socket, 0)
      :ok = :gen_tcp.close(socket)

      assert_receive :aborted, 5_000
      assert_receive :cancel, 5_000
      stopped(tracked)
    end

    test "the setting read_body_options gives the options of each read", %{base: base} do
      set_env(:read_body_options, length: 4, read_length: 4)

      fun = fn request, _info ->
        sizes =
          request.body
          |> Enum.map(&Uint8Array.byte_length/1)
          |> Enum.map_join(",", &Integer.to_string/1)

        Response.new(sizes)
      end

      response = served(base, fun, method: "POST", body: "0123456789")
      assert body_text(response) == "4,4,2"
    end
  end
end
