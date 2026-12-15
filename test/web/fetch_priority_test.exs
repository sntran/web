defmodule Web.FetchPriorityTest do
  # The option `:priority` of `Web.fetch/2` and of `Web.Request.new/2`: the
  # header field `priority` of RFC 9218, on HTTP/1.1 and on HTTP/2. The
  # tests start the connection pools again, thus they do not run at the
  # same time as other tests.
  use ExUnit.Case, async: false
  use Web

  alias Web.Test.BanditServer

  defmodule Server do
    @moduledoc false
    import Plug.Conn

    def init(options), do: options

    # A redirect to `/echo`, with the status of the query.
    def call(%{request_path: "/redirect"} = conn, _options) do
      conn
      |> put_resp_header("location", "/echo")
      |> send_resp(String.to_integer(conn.query_string), "")
    end

    # Gives the HTTP version, the method, and each field `priority` that
    # the server got.
    def call(conn, _options) do
      fields = get_req_header(conn, "priority")
      send_resp(conn, 200, "#{get_http_protocol(conn)} #{conn.method} #{inspect(fields)}")
    end
  end

  @ssl_directory Path.expand("../support/ssl", __DIR__)

  setup_all do
    {:ok, server} =
      BanditServer.start_link(plug: Server, scheme: :http, port: 0, startup_log: false)

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    {:ok, tls_server} =
      BanditServer.start_link(
        plug: Server,
        scheme: :https,
        port: 0,
        certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
        keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
        startup_log: false
      )

    {:ok, {_address, tls_port}} = ThousandIsland.listener_info(tls_server)
    %{base: "http://localhost:#{port}", tls_base: "https://localhost:#{tls_port}"}
  end

  defp set_env(key, value) do
    previous = Application.get_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, key),
        else: Application.put_env(:web, key, previous)
    end)
  end

  # Sets the HTTP versions, trusts the certificate authority of the test
  # server, and starts the pools again. The functions for the end of a
  # test run in the opposite sequence: the pools start again after the
  # settings are restored.
  defp use_protocols(protocols) do
    on_exit(&restart_pools/0)
    set_env(:tls_options, cacertfile: Path.join(@ssl_directory, "test_ca.pem"))
    set_env(:http_protocols, protocols)
    restart_pools()
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # The answer of the server: the HTTP version, the method, and the fields
  # `priority` of the request.
  defp echo(input, init \\ []) do
    response = await(fetch(input, init))
    assert response.status == 200
    [version, method, fields] = String.split(await(Response.text(response)), " ", parts: 3)
    {fields, []} = Code.eval_string(fields)
    {version, method, fields}
  end

  # A pooled connection uses HTTP/2 only with TLS: the server selects the
  # version. The setting `[:http2]` gives the shared connection.
  @transports [
    {"HTTP/1.1", [:http1], :base, "HTTP/1.1"},
    {"HTTP/2 on a shared connection", [:http2], :base, "HTTP/2"},
    {"HTTP/2 on a pooled connection", [:http1, :http2], :tls_base, "HTTP/2"}
  ]

  for {name, protocols, base, version} <- @transports do
    describe "the priority of a fetch on #{name}" do
      setup context do
        use_protocols(unquote(protocols))
        base = Map.fetch!(context, unquote(base))
        %{url: base <> "/echo", redirect: base <> "/redirect", version: unquote(version)}
      end

      test "is the urgency 1 for `high`, and the urgency 5 for `low`", context do
        %{url: url, version: version} = context
        assert echo(url, priority: "high") == {version, "GET", ["u=1"]}
        assert echo(url, priority: "low") == {version, "GET", ["u=5"]}
        assert echo(url, priority: :high, method: "POST", body: "x") == {version, "POST", ["u=1"]}
      end

      test "sends no field for `auto`, and for no priority", context do
        %{url: url, version: version} = context
        assert echo(url, priority: "auto") == {version, "GET", []}
        assert echo(url, priority: nil) == {version, "GET", []}
        assert echo(url) == {version, "GET", []}
      end

      test "keeps a header `priority` of the caller, and adds no second field", context do
        %{url: url, version: version} = context

        assert echo(url, priority: "high", headers: [{"Priority", "u=7, i"}]) ==
                 {version, "GET", ["u=7, i"]}

        assert echo(url, priority: "low", headers: %{"priority" => "u=0"}) ==
                 {version, "GET", ["u=0"]}

        assert echo(url, headers: [{"priority", "u=2"}]) == {version, "GET", ["u=2"]}
      end

      test "uses the priority of a request, and of a request that is made from it", context do
        %{url: url, version: version} = context
        request = Request.new(url, priority: "high")

        assert echo(request) == {version, "GET", ["u=1"]}
        assert echo(Request.new(request, method: "POST", body: "x")) == {version, "POST", ["u=1"]}
        assert echo(Request.new(request, priority: "low")) == {version, "GET", ["u=5"]}

        # The options of `fetch` are the options of a new request.
        assert echo(request, method: "PUT", body: "x") == {version, "PUT", ["u=1"]}
        assert echo(request, priority: "low") == {version, "GET", ["u=5"]}
        assert echo(request, priority: "auto") == {version, "GET", []}

        {request, clone} = Request.clone(Request.new(url, priority: "low"))
        assert echo(request) == {version, "GET", ["u=5"]}
        assert echo(clone) == {version, "GET", ["u=5"]}
      end

      test "stays after a redirect", context do
        %{redirect: redirect, version: version} = context

        for status <- [301, 302, 303, 307, 308] do
          url = "#{redirect}?#{status}"
          assert echo(url, priority: "high") == {version, "GET", ["u=1"]}
          assert echo(url, priority: "auto") == {version, "GET", []}

          # The methods of the Fetch Standard after a redirect.
          method = if status in [307, 308], do: "POST", else: "GET"
          init = [method: "POST", body: "x", priority: "low"]
          assert echo(url, init) == {version, method, ["u=5"]}
          assert echo(Request.new(url, init)) == {version, method, ["u=5"]}
        end
      end
    end
  end

  describe "the priority of a fetch that sends no header fields" do
    test "has no effect for a `data:` URL and a `blob:` URL" do
      for priority <- ["high", "low", "auto"] do
        response = await(fetch("data:text/plain,data", priority: priority))
        assert await(Response.text(response)) == "data"

        url = URL.create_object_url(Blob.new(["blob"]))
        response = await(fetch(url, priority: priority))
        assert await(Response.text(response)) == "blob"
      end
    end

    test "sends only the body to the peer of a `tcp:` URL" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      on_exit(fn -> :gen_tcp.close(listener) end)

      for priority <- ["high", "low"] do
        init = [method: "POST", body: "the body", priority: priority]
        promise = fetch("tcp://localhost:#{port}", init)
        {:ok, socket} = :gen_tcp.accept(listener, 1_000)
        :ok = :gen_tcp.send(socket, "answer")
        :ok = :gen_tcp.shutdown(socket, :write)
        assert await(Response.text(await(promise))) == "answer"

        # The fetch closed its socket at the end of the answer: the peer
        # has each byte that the fetch sent.
        assert read_to_end(socket, "") == "the body"
      end
    end

    defp read_to_end(socket, acc) do
      case :gen_tcp.recv(socket, 0, 1_000) do
        {:ok, data} -> read_to_end(socket, acc <> data)
        {:error, :closed} -> acc
      end
    end
  end
end
