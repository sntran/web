defmodule Web.FetchHTTPProtocolsTest do
  # The setting `:http_protocols`, the status text of a response for each
  # HTTP version, and the header `User-Agent` with the setting `:user_agent`.
  # The tests start the connection pools again and change the default
  # `User-Agent` value, thus they do not run at the same time as other
  # tests.
  use ExUnit.Case, async: false
  use Web

  alias Web.Dispatcher.HTTP
  alias Web.Test.BanditServer

  defmodule Server do
    @moduledoc false
    import Plug.Conn

    def init(options), do: options

    # Gives the HTTP version, the method, and the body that the server got.
    def call(conn, _options) do
      {:ok, body, conn} = read_body(conn)
      status = if conn.request_path == "/missing", do: 404, else: 200

      conn
      |> put_resp_header("x-http-version", to_string(get_http_protocol(conn)))
      |> put_resp_header("x-user-agent", Enum.join(get_req_header(conn, "user-agent"), "|"))
      |> send_resp(status, "#{conn.method}:#{body}")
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

  # Trusts the certificate authority of the test server, and starts the
  # pools again.
  defp trust_test_authority(protocols) do
    # The functions for the end of a test run in the opposite sequence.
    # This one runs last: it starts the pools after the setting is restored.
    on_exit(&restart_pools/0)
    set_env(:tls_options, cacertfile: Path.join(@ssl_directory, "test_ca.pem"))
    use_protocols(protocols)
  end

  # Sets the protocols and starts the pools again.
  defp use_protocols(protocols) do
    previous = Application.get_env(:web, :http_protocols)
    Application.put_env(:web, :http_protocols, protocols)
    restart_pools()

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, :http_protocols),
        else: Application.put_env(:web, :http_protocols, previous)

      restart_pools()
    end)
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  defp version(response), do: Headers.get(response.headers, "x-http-version")

  describe "the default" do
    test "is HTTP/1.1, and the status text comes from the table", %{base: base} do
      assert Web.Application.http_protocols() == [:http1]

      response = await(fetch(base <> "/"))
      assert {response.status, response.status_text, version(response)} == {200, "OK", "HTTP/1.1"}

      response = await(fetch(base <> "/missing"))
      assert {response.status, response.status_text} == {404, "Not Found"}
    end
  end

  # "If httpRequest's header list does not contain `User-Agent`, then user
  # agents should append (`User-Agent`, default `User-Agent` value)". The
  # default value is the name and the version of the package, with the
  # versions of Elixir and Erlang/OTP in a comment (RFC 9110, section
  # 10.1.5). `navigator.userAgent` has the same value.
  describe "the header User-Agent" do
    for protocols <- [[:http1], [:http2]] do
      test "has the default value of the library with #{inspect(protocols)}", %{base: base} do
        use_protocols(unquote(protocols))
        version = Mix.Project.config()[:version]
        default = "web/#{version} (Elixir #{System.version()}; OTP #{System.otp_release()})"

        response = await(fetch(base <> "/"))
        assert Headers.get(response.headers, "x-user-agent") == default
        assert Web.Navigator.user_agent() == default

        response = await(fetch(base <> "/", headers: [{"User-Agent", "caller/1"}]))
        assert Headers.get(response.headers, "x-user-agent") == "caller/1"
      end
    end

    test "has the value of the setting :user_agent", %{base: base} do
      value = "MyApp/1.0 (test; +https://example.com) web/0.5.0"
      use_user_agent(value)

      response = await(fetch(base <> "/"))
      assert Headers.get(response.headers, "x-user-agent") == value
      assert Web.Navigator.user_agent() == value
    end

    test "a setting that does not follow RFC 9110 is an ArgumentError" do
      default = Web.Navigator.user_agent()
      on_exit(&Web.Application.put_user_agent/0)
      set_env(:user_agent, nil)

      for value <- ["", " web", "web/", "web (comment", "web\r\nx-a: b", :web, ~c"web", 42] do
        Application.put_env(:web, :user_agent, value)

        assert_raise ArgumentError, ~r/The setting :user_agent of :web must be/, fn ->
          Web.Application.put_user_agent()
        end
      end

      # The value does not change.
      assert Web.Navigator.user_agent() == default
    end
  end

  # Sets the default `User-Agent` value. The value of the application comes
  # back at the end of the test, after the setting.
  defp use_user_agent(value) do
    on_exit(&Web.Application.put_user_agent/0)
    set_env(:user_agent, value)
    Web.Application.put_user_agent()
  end

  describe "the setting [:http2]" do
    setup do
      use_protocols([:http2])
    end

    test "uses HTTP/2, and gives the empty status text", %{base: base} do
      assert Web.Application.http_protocols() == [:http2]

      response = await(fetch(base <> "/"))
      assert {response.status, response.status_text, version(response)} == {200, "", "HTTP/2"}
      assert response.ok
      assert await(Response.text(response)) == "GET:"

      response = await(fetch(base <> "/missing"))
      assert {response.status, response.status_text, response.ok} == {404, "", false}
    end

    test "sends a body from memory and a body from a stream", %{base: base} do
      response = await(fetch(base <> "/", method: "POST", body: "payload"))
      assert version(response) == "HTTP/2"
      assert await(Response.text(response)) == "POST:payload"

      stream = ReadableStream.from(["pay", Uint8Array.from("load")])
      response = await(fetch(base <> "/", method: "POST", body: stream, duplex: "half"))
      assert await(Response.text(response)) == "POST:payload"
    end

    test "gives the body as Uint8Array chunks", %{base: base} do
      response = await(fetch(base <> "/", method: "PUT", body: "data"))
      chunks = Enum.to_list(response.body)

      assert Enum.all?(chunks, &match?(%Uint8Array{}, &1))
      assert Enum.map_join(chunks, &Uint8Array.to_binary/1) == "PUT:data"
    end
  end

  describe "the setting with the two versions" do
    setup do
      # The sequence and a second occurrence of a version have no effect.
      use_protocols([:http2, :http1, :http2])
    end

    test "uses HTTP/1.1 for a connection with no TLS, with the text of the table", %{base: base} do
      assert Web.Application.http_protocols() == [:http1, :http2]

      response = await(fetch(base <> "/"))
      assert {response.status, response.status_text, version(response)} == {200, "OK", "HTTP/1.1"}
    end

    test "gives the status text of the version that the connection uses" do
      assert HTTP.status_text(200, :http1) == "OK"
      assert HTTP.status_text(299, :http1) == ""
      assert HTTP.status_text(200, :http2) == ""
    end
  end

  describe "a TLS connection" do
    @tag :capture_log
    test "is refused when the certificate authority of the server is not known", context do
      error = catch_exit(await(fetch(context.tls_base <> "/")))
      assert %TypeError{message: message, cause: cause} = error
      assert inspect(cause) =~ "Unknown CA"

      assert message ==
               "fetch failed: the certificate of the server is not from a trusted " <>
                 "certificate authority"
    end

    test "uses the certificate authority of the setting :tls_options", context do
      trust_test_authority([:http1])

      response = await(fetch(context.tls_base <> "/", method: "POST", body: "payload"))
      assert {response.status, response.status_text, version(response)} == {200, "OK", "HTTP/1.1"}
      assert await(Response.text(response)) == "POST:payload"

      # A connection with no TLS does not get the TLS options.
      assert await(fetch(context.base <> "/")).status == 200
    end

    test "uses HTTP/2 when the server selects it, with the empty status text", context do
      trust_test_authority([:http1, :http2])

      response = await(fetch(context.tls_base <> "/", method: "POST", body: "payload"))
      assert {response.status, response.status_text, version(response)} == {200, "", "HTTP/2"}
      assert await(Response.text(response)) == "POST:payload"
    end

    @tag :capture_log
    test "verifies the host name of the certificate", context do
      trust_test_authority([:http1])

      # The certificate is for the name `localhost`.
      url = String.replace(context.tls_base, "localhost", "127.0.0.1") <> "/"

      assert %TypeError{
               message: "fetch failed: the certificate of the server is not for the host name"
             } =
               catch_exit(await(fetch(url)))
    end

    test "refuses a setting that is not a keyword list" do
      set_env(:tls_options, :not_options)

      assert_raise ArgumentError, ~r/The setting :tls_options of :web must be/, fn ->
        Web.Application.tls_options()
      end
    end
  end

  describe "a setting that is not valid" do
    test "stops the start of the pools with an ArgumentError" do
      previous = Application.get_env(:web, :http_protocols)

      on_exit(fn ->
        if previous == nil,
          do: Application.delete_env(:web, :http_protocols),
          else: Application.put_env(:web, :http_protocols, previous)
      end)

      for value <- [[], [:http3], :spdy, [:http1, :other]] do
        Application.put_env(:web, :http_protocols, value)

        assert_raise ArgumentError, ~r/The setting :http_protocols of :web must be/, fn ->
          Web.Application.start_http()
        end
      end

      # The pools that run are not changed.
      assert Web.Application.http_protocols() == [:http1]
    end

    test "accepts one version that is not in a list" do
      use_protocols(:http2)
      assert Web.Application.http_protocols() == [:http2]
    end
  end
end
