defmodule Web.ResourceTimingConnectionTest do
  # The connection timing info of the entries of Resource Timing: HTTP/2,
  # TLS, and the look-up of a name. The tests change the settings of the
  # library and of the system (the connection pools, the table of the
  # hosts), thus they do not run at the same time as other tests.
  use ExUnit.Case, async: false

  import Web, only: [await: 1]

  alias Web.Dispatcher.HTTP.Conn
  alias Web.Dispatcher.HTTP.Exchange
  alias Web.Performance

  defmodule Server do
    @moduledoc false
    import Plug.Conn

    def init(options), do: options

    # The server gives a part of the body, tells the test, and waits for
    # `:go` before the rest: the body comes in two messages.
    def call(%{request_path: "/wait-body"} = conn, _options) do
      conn = send_chunked(conn, 200)
      {:ok, conn} = chunk(conn, "first")
      send(Web.ResourceTimingConnectionTest, {:waiting, self()})

      receive do
        :go ->
          {:ok, conn} = chunk(conn, "second")
          conn
      end
    end

    # Gives the host of the request.
    def call(conn, _options), do: send_resp(conn, 200, conn.host)
  end

  @ssl_directory Path.expand("../support/ssl", __DIR__)

  setup_all do
    {:ok, server} =
      Bandit.start_link(plug: Server, ip: {127, 0, 0, 1}, port: 0, startup_log: false)

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    {:ok, tls_server} =
      Bandit.start_link(
        plug: Server,
        scheme: :https,
        ip: {127, 0, 0, 1},
        port: 0,
        certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
        keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
        startup_log: false
      )

    {:ok, {_address, tls_port}} = ThousandIsland.listener_info(tls_server)
    %{port: port, tls_port: tls_port}
  end

  setup do
    Performance.clear_resource_timings()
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

  # Sets the protocols and the TLS options, and starts the pools again.
  defp use_settings(protocols, tls_options \\ []) do
    # The functions for the end of a test run in the opposite sequence.
    # This one runs last: it starts the pools after the settings are
    # restored.
    on_exit(&restart_pools/0)
    set_env(:http_protocols, protocols)
    set_env(:tls_options, [cacertfile: Path.join(@ssl_directory, "test_ca.pem")] ++ tls_options)
    restart_pools()
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  defp fetch_entry(url) do
    response = await(Web.fetch(url))
    body = await(Web.Response.text(response))
    entry = List.last(Performance.get_entries_by_type("resource"))
    assert entry.name == url
    {body, entry}
  end

  defp set_kernel_env(key, value) do
    previous = Application.fetch_env(:kernel, key)
    Application.put_env(:kernel, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:kernel, key, previous)
        :error -> Application.delete_env(:kernel, key)
      end
    end)
  end

  # Two results of a connect are the same: a connection for both, or the
  # same error. The cause of an error of the socket is the reason of the
  # struct of Mint.
  defp same_result?(expected, fun) do
    case {expected, fun.()} do
      {{:ok, first}, {:ok, second}} ->
        Mint.HTTP.close(first)
        Conn.close(second)
        true

      {{:error, %Mint.TransportError{reason: reason}}, actual} ->
        actual == {:error, reason}
    end
  end

  defp rest(reader, acc) do
    case await(Web.ReadableStreamDefaultReader.read(reader)) do
      %{done: true} -> acc
      %{value: value} -> rest(reader, acc <> Web.TestBytes.join([value]))
    end
  end

  defp connection_times(entry) do
    {entry.domain_lookup_start, entry.domain_lookup_end, entry.connect_start, entry.connect_end}
  end

  describe "HTTP/2" do
    test "gives h2c with no TLS, and the times of a shared connection", %{port: port} do
      use_settings([:http2])
      url = "http://localhost:#{port}/"

      {"localhost", first} = fetch_entry(url)
      assert first.next_hop_protocol == "h2c"
      assert first.domain_lookup_end > first.domain_lookup_start
      assert first.connect_start >= first.domain_lookup_end
      assert first.request_start >= first.connect_end
      assert first.response_start >= first.request_start
      assert first.response_end >= first.response_start
      assert first.secure_connection_start == 0.0
      assert {first.encoded_body_size, first.transfer_size} == {9, 309}

      # The second request uses the connection of the first.
      {"localhost", second} = fetch_entry(url)
      start = second.fetch_start
      assert connection_times(second) == {start, start, start, start}
      assert second.next_hop_protocol == "h2c"
      assert second.request_start >= start
      assert second.response_start >= second.request_start
    end

    test "gives the times and the sizes of a body that comes in two messages", %{port: port} do
      use_settings([:http2])
      Process.register(self(), __MODULE__)
      response = await(Web.fetch("http://localhost:#{port}/wait-body"))
      reader = Web.ReadableStream.get_reader(response.body)
      assert %{done: false} = await(Web.ReadableStreamDefaultReader.read(reader))
      assert_receive {:waiting, handler}, 5_000
      send(handler, :go)
      assert rest(reader, "") =~ "second"

      [entry] = Performance.get_entries_by_type("resource")
      assert {entry.encoded_body_size, entry.decoded_body_size} == {11, 11}
      assert entry.response_end > entry.response_start
      assert entry.response_start >= entry.request_start
      assert entry.request_start >= entry.connect_end
    end

    test "gives h2 with TLS", %{tls_port: tls_port} do
      use_settings([:http2])
      {"localhost", entry} = fetch_entry("https://localhost:#{tls_port}/")
      assert entry.next_hop_protocol == "h2"
      assert entry.secure_connection_start == entry.connect_start
      assert entry.secure_connection_start > 0.0
    end
  end

  describe "TLS" do
    test "gives the start of the handshake, and http/1.1", %{tls_port: tls_port} do
      use_settings([:http1])
      {"localhost", entry} = fetch_entry("https://localhost:#{tls_port}/")
      assert entry.next_hop_protocol == "http/1.1"
      assert entry.secure_connection_start == entry.connect_start
      assert entry.domain_lookup_end > entry.domain_lookup_start
      assert entry.connect_end > entry.connect_start
    end

    test "an option of the family of the address lets the HTTP client look up the name",
         %{tls_port: tls_port} do
      use_settings([:http1], ip: {127, 0, 0, 1})
      {"localhost", entry} = fetch_entry("https://localhost:#{tls_port}/")
      start = entry.connect_start
      assert {entry.domain_lookup_start, entry.domain_lookup_end} == {start, start}
      assert entry.secure_connection_start == start
    end
  end

  describe "the look-up of a name" do
    # Adds the host `multi.test` with the addresses 127.0.0.2 (no server)
    # and 127.0.0.1, in that sequence, to the table of the hosts of the
    # system.
    setup do
      lookup = :inet_db.res_option(:lookup)
      :ok = :inet_db.set_lookup([:file | lookup])
      :ok = :inet_db.add_host({127, 0, 0, 2}, [~c"multi.test"])
      :ok = :inet_db.add_host({127, 0, 0, 1}, [~c"multi.test"])

      on_exit(fn ->
        :inet_db.del_host({127, 0, 0, 2})
        :inet_db.del_host({127, 0, 0, 1})
        :inet_db.set_lookup(lookup)
      end)
    end

    test "connects to the next address after an error, as gen_tcp does", %{port: port} do
      assert {:ok, [{127, 0, 0, 2}, {127, 0, 0, 1}]} = :inet.getaddrs(~c"multi.test", :inet)
      assert {:ok, socket} = :gen_tcp.connect(~c"multi.test", port, [])
      :gen_tcp.close(socket)

      {"multi.test", entry} = fetch_entry("http://multi.test:#{port}/")
      assert entry.domain_lookup_end > entry.domain_lookup_start
      assert entry.connect_start >= entry.domain_lookup_end
    end

    test "gives the errors of the HTTP client" do
      options = Exchange.connect_options(:http, [:http1])

      for host <- ["no-such-host.invalid", "multi.test"] do
        expected = Mint.HTTP.connect(:http, host, 1, options)
        assert {:error, %Mint.TransportError{reason: reason}} = expected
        assert Exchange.open_connection(:http, host, 1, options) == {:error, reason}
      end

      # A name that is not valid: gen_tcp exits.
      assert catch_exit(Mint.HTTP.connect(:http, "a b", 1, options)) == :badarg
      assert catch_exit(Exchange.open_connection(:http, "a b", 1, options)) == :badarg
    end

    test "uses the connect timeout for the look-up and the connects", %{port: port} do
      set_env(:connect_timeout, :infinity)
      options = Exchange.connect_options(:http, [:http1])
      assert {:ok, conn} = Exchange.open_connection(:http, "multi.test", port, options)
      assert %{domain_lookup_start: _start} = Exchange.connection_timing(conn)
      Conn.close(conn)

      set_env(:connect_timeout, 0)
      options = Exchange.connect_options(:http, [:http1])
      expected = Mint.HTTP.connect(:http, "multi.test", port, options)
      assert {:error, %Mint.TransportError{reason: :timeout}} = expected
      assert Exchange.open_connection(:http, "multi.test", port, options) == {:error, :timeout}
    end

    test "is the look-up of the HTTP client with an option of the family", %{port: port} do
      for transport <- [[ip: {127, 0, 0, 1}], [tcp_module: :inet_tcp], [inet_backend: :inet]] do
        options = [transport_opts: transport, hostname: "localhost"]
        assert {:ok, conn} = Exchange.open_connection(:http, "localhost", port, options)
        timing = Exchange.connection_timing(conn)
        start = timing.connection_start
        assert {timing.domain_lookup_start, timing.domain_lookup_end} == {start, start}
        Conn.close(conn)
      end
    end

    test "is the look-up of the HTTP client with a different TCP module", %{port: port} do
      module = :inet_db.tcp_module()
      on_exit(fn -> :inet_db.set_tcp_module(module) end)
      :ok = :inet_db.set_tcp_module(:inet6_tcp)

      # The server has only an IPv4 address. The result of the library is
      # the result of the HTTP client.
      options = Exchange.connect_options(:http, [:http1])

      assert same_result?(Mint.HTTP.connect(:http, "localhost", port, options), fn ->
               Exchange.open_connection(:http, "localhost", port, options)
             end)
    end

    test "is the look-up of the HTTP client with the back end socket", %{port: port} do
      set_kernel_env(:inet_backend, :socket)
      options = Exchange.connect_options(:http, [:http1])
      assert {:ok, conn} = Exchange.open_connection(:http, "localhost", port, options)
      timing = Exchange.connection_timing(conn)
      assert timing.domain_lookup_start == timing.connection_start
      Conn.close(conn)
    end

    test "is not done for an IP address", %{port: port} do
      {"127.0.0.1", entry} = fetch_entry("http://127.0.0.1:#{port}/")
      start = entry.connect_start
      assert {entry.domain_lookup_start, entry.domain_lookup_end} == {start, start}
      assert entry.connect_end > start
    end
  end
end
