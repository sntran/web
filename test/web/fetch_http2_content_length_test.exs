defmodule Web.FetchHTTP2ContentLengthTest do
  # The header `content-length` of a request body of a known length on
  # HTTP/2 (RFC 9110, section 8.6): also when the body is larger than a
  # window of flow control, and goes in pieces. The tests start the
  # connection pools again, thus they do not run at the same time as other
  # tests.
  use ExUnit.Case, async: false
  use Web

  alias Web.Test.BanditServer

  defmodule Server do
    @moduledoc false
    import Plug.Conn

    def init(options), do: options

    # Gives the HTTP version, each field `content-length` of the request,
    # the size of the body, and the hash of the body.
    def call(conn, _options) do
      {body, conn} = read(conn, [])

      answer =
        {to_string(get_http_protocol(conn)), get_req_header(conn, "content-length"),
         byte_size(body), :erlang.md5(body)}

      send_resp(conn, 200, :erlang.term_to_binary(answer))
    end

    defp read(conn, acc) do
      case read_body(conn) do
        {:ok, data, conn} -> {IO.iodata_to_binary([acc, data]), conn}
        {:more, data, conn} -> read(conn, [acc, data])
      end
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
    %{base: "http://localhost:#{port}/", tls_base: "https://localhost:#{tls_port}/"}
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

  # A body in which each part is different, thus a piece in a wrong
  # position changes the hash.
  defp bytes(size) do
    count = div(size, 8) + 1
    binary = for number <- 1..count, into: "", do: <<number::64>>
    binary_part(binary, 0, size)
  end

  # The answer of the server to a POST request: the HTTP version, the
  # fields `content-length`, and the size of the body. The body that the
  # server got must be the body of the request.
  defp post(url, body, sent, init \\ []),
    do: answer(fetch(url, [method: "POST", body: body] ++ init), sent)

  defp answer(promise, sent) do
    response = await(promise)
    assert response.status == 200
    answer = response |> Response.bytes() |> await() |> Uint8Array.to_binary()
    {version, lengths, size, hash} = :erlang.binary_to_term(answer, [:safe])
    assert hash == :erlang.md5(sent)
    {version, lengths, size}
  end

  # The default window of flow control (RFC 9113, section 6.9.2).
  @window 65_535

  # A pooled connection uses HTTP/2 only with TLS: the server selects the
  # version. The setting `[:http2]` gives the shared connection.
  @transports [
    {"a shared connection", [:http2], :base},
    {"a pooled connection", [:http1, :http2], :tls_base}
  ]

  for {name, protocols, base} <- @transports do
    describe "a request body of a known length on HTTP/2, on #{name}" do
      setup context do
        use_protocols(unquote(protocols))
        %{url: Map.fetch!(context, unquote(base))}
      end

      test "has its `content-length` when it is larger than the window", %{url: url} do
        for size <- [@window + 1, 70_000, 3 * @window + 7] do
          body = bytes(size)
          assert post(url, body, body) == {"HTTP/2", [Integer.to_string(size)], size}
        end
      end

      test "has its `content-length` when it is in the window", %{url: url} do
        for size <- [0, 5, @window] do
          body = bytes(size)
          assert post(url, body, body) == {"HTTP/2", [Integer.to_string(size)], size}
        end
      end

      test "has its `content-length` for each kind of body from memory", %{url: url} do
        body = bytes(70_000)
        <<first::binary-size(30_000), second::binary>> = body

        assert post(url, [first, [second]], body) == {"HTTP/2", ["70000"], 70_000}
        assert post(url, Blob.new([first, second]), body) == {"HTTP/2", ["70000"], 70_000}
        assert post(url, Uint8Array.from(body), body) == {"HTTP/2", ["70000"], 70_000}

        # A request, and a request that is made from it.
        request = Request.new(url, method: "POST", body: body)
        assert answer(fetch(Request.new(request)), body) == {"HTTP/2", ["70000"], 70_000}
      end

      test "keeps a `content-length` of the caller, and has one field only", %{url: url} do
        body = bytes(70_000)

        for name <- ["Content-Length", "content-length"] do
          assert post(url, body, body, headers: [{name, "70000"}]) ==
                   {"HTTP/2", ["70000"], 70_000}
        end

        small = bytes(5)
        assert post(url, small, small, headers: [{"Content-Length", "5"}]) == {"HTTP/2", ["5"], 5}
      end

      test "from a stream of an unknown length has no `content-length`", %{url: url} do
        body = bytes(70_000)
        <<first::binary-size(30_000), second::binary>> = body
        stream = ReadableStream.from(Stream.map([first, second], & &1))

        assert post(url, stream, body, duplex: "half") == {"HTTP/2", [], 70_000}
      end
    end
  end

  # "HTTP-network-or-cache fetch" of the Fetch Standard: only POST and PUT
  # have the length 0.
  test "a request with no body has a `content-length` only for POST and PUT", %{base: url} do
    for {protocol, version} <- [http1: "HTTP/1.1", http2: "HTTP/2"] do
      use_protocols([protocol])
      assert answer(fetch(url), "") == {version, [], 0}

      for method <- ["DELETE", "OPTIONS", "PATCH", "TEST"],
          do: assert(answer(fetch(url, method: method), "") == {version, [], 0})

      for method <- ["POST", "PUT", "post"] do
        assert answer(fetch(url, method: method), "") == {version, ["0"], 0}

        init = [method: method, headers: %{"Content-Length" => "0"}]
        assert answer(fetch(url, init), "") == {version, ["0"], 0}
      end
    end
  end
end
