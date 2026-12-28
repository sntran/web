defmodule Web.FetchHeaderBytesTest do
  # The bytes of header values that `fetch/2` sends and gets. The Fetch
  # Standard permits each byte in a header value, but 0x00, 0x0A and 0x0D.
  # The HTTP client must send these values with no change, and give the
  # values of a response with no change.
  #
  # The servers of the test read the bytes of the socket: Bandit refuses
  # the control characters in a field value. The tests of HTTP/2 start the
  # connection pools again, thus they do not run at the same time as other
  # tests.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  @ssl_directory Path.expand("../support/ssl", __DIR__)

  # Each byte that a header value can hold.
  @permitted Enum.to_list(1..255) -- [?\n, ?\r]

  # The value with each permitted byte. The first byte and the last byte
  # are not whitespace: the Headers object removes whitespace at the ends.
  @all_bytes "a" <> :binary.list_to_bin(@permitted) <> "z"

  # A header value of random permitted bytes, and the value that the
  # Headers object keeps.
  defp value do
    gen all(bytes <- list_of(member_of(@permitted), max_length: 64)) do
      value = :binary.list_to_bin(bytes)
      {value, trim(value)}
    end
  end

  # Removes HTAB and SP at the two ends. `String.trim/1` removes more
  # whitespace than HTTP whitespace.
  defp trim(value) do
    value
    |> :binary.bin_to_list()
    |> drop_white()
    |> Enum.reverse()
    |> drop_white()
    |> Enum.reverse()
    |> :binary.list_to_bin()
  end

  defp drop_white(bytes), do: Enum.drop_while(bytes, &(&1 in [?\t, ?\s]))

  # Sends the value in the header `x-test`. The server gives the value in
  # the body and in the header `x-echo`.
  defp echo(base, value) do
    response = await(fetch(base <> "/", headers: [{"x-test", value}]))
    body = response |> Response.bytes() |> await() |> Uint8Array.to_binary()
    {body, Headers.get(response.headers, "x-echo")}
  end

  describe "HTTP/1.1" do
    setup do
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)
      server = spawn_link(fn -> accept(listener) end)

      on_exit(fn ->
        Process.exit(server, :kill)
        :gen_tcp.close(listener)
      end)

      %{base: "http://localhost:#{port}"}
    end

    test "sends the value with each permitted byte, and gets it with no change", %{base: base} do
      assert echo(base, @all_bytes) == {@all_bytes, @all_bytes}
    end

    property "sends and gets values of random permitted bytes with no change", %{base: base} do
      check all({value, expected} <- value(), max_runs: 200) do
        assert echo(base, value) == {expected, expected}
      end
    end
  end

  describe "HTTP/2" do
    setup do
      {:ok, listener} =
        :ssl.listen(0,
          certfile: Path.join(@ssl_directory, "test_server_cert.pem"),
          keyfile: Path.join(@ssl_directory, "test_server_key.pem"),
          alpn_preferred_protocols: ["h2"],
          mode: :binary,
          active: false,
          reuseaddr: true,
          ip: {127, 0, 0, 1}
        )

      {:ok, {_address, port}} = :ssl.sockname(listener)
      server = spawn_link(fn -> accept_tls(listener) end)

      on_exit(fn ->
        Process.exit(server, :kill)
        :ssl.close(listener)
      end)

      on_exit(&restart_pools/0)
      set_env(:tls_options, cacertfile: Path.join(@ssl_directory, "test_ca.pem"))
      %{base: "https://localhost:#{port}"}
    end

    for protocols <- [[:http2], [:http1, :http2]] do
      test "sends the value with each permitted byte with #{inspect(protocols)}", context do
        set_env(:http_protocols, unquote(protocols))
        restart_pools()
        assert echo(context.base, @all_bytes) == {@all_bytes, @all_bytes}
      end
    end

    property "sends and gets values of random permitted bytes with no change", context do
      set_env(:http_protocols, [:http2])
      restart_pools()

      check all({value, expected} <- value(), max_runs: 100) do
        assert echo(context.base, value) == {expected, expected}
      end
    end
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

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # A server of HTTP/1.1. It keeps each connection open for the next
  # request.
  defp accept(listener) do
    {:ok, socket} = :gen_tcp.accept(listener)
    pid = spawn(fn -> receive(do: (:go -> serve(socket, ""))) end)
    :ok = :gen_tcp.controlling_process(socket, pid)
    send(pid, :go)
    accept(listener)
  end

  defp serve(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        value = head |> String.split("\r\n") |> Enum.find_value("", &x_test/1)

        response =
          "HTTP/1.1 200 OK\r\nx-echo: #{value}\r\ncontent-length: #{byte_size(value)}\r\n\r\n"

        :ok = :gen_tcp.send(socket, [response, value])
        serve(socket, rest)

      [_incomplete] ->
        case :gen_tcp.recv(socket, 0) do
          {:ok, data} -> serve(socket, buffer <> data)
          {:error, _reason} -> :ok
        end
    end
  end

  defp x_test("x-test: " <> value), do: value
  defp x_test(_line), do: nil

  # A server of HTTP/2 over TLS that reads and writes the frames of the
  # socket (RFC 9113 §4.1).
  defp accept_tls(listener) do
    {:ok, socket} = :ssl.transport_accept(listener)

    with {:ok, socket} <- :ssl.handshake(socket, 5_000) do
      pid = spawn(fn -> receive(do: (:go -> serve_tls(socket))) end)
      :ok = :ssl.controlling_process(socket, pid)
      send(pid, :go)
    end

    accept_tls(listener)
  end

  defp serve_tls(socket) do
    with {:ok, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"} <- :ssl.recv(socket, 24),
         :ok <- :ssl.send(socket, frame(0x4, 0, 0, "")) do
      frames(socket, HPAX.new(4_096), HPAX.new(4_096))
    end
  end

  defp frames(socket, decoder, encoder) do
    with {:ok, <<size::24, type, flags, _reserved::1, stream::31>>} <- :ssl.recv(socket, 9),
         {:ok, payload} <- payload(socket, size) do
      {decoder, encoder} = answer(socket, {type, flags, stream, payload}, decoder, encoder)
      frames(socket, decoder, encoder)
    end
  end

  # SETTINGS with no ACK flag.
  defp answer(socket, {0x4, 0, _stream, _payload}, decoder, encoder) do
    :ok = :ssl.send(socket, frame(0x4, 0x1, 0, ""))
    {decoder, encoder}
  end

  # HEADERS. The block of the request is in one frame (END_HEADERS), and
  # the request has no body (END_STREAM).
  defp answer(socket, {0x1, _flags, stream, payload}, decoder, encoder) do
    {:ok, headers, decoder} = HPAX.decode(payload, decoder)
    value = for({"x-test", value} <- headers, do: value) |> Enum.join(", ")
    response = [{:store, ":status", "200"}, {:no_store, "x-echo", value}]
    {block, encoder} = HPAX.encode(response, encoder)
    # The flags END_HEADERS and END_STREAM.
    :ok = :ssl.send(socket, [frame(0x1, 0x4, stream, block), frame(0x0, 0x1, stream, value)])
    {decoder, encoder}
  end

  defp answer(_socket, _frame, decoder, encoder), do: {decoder, encoder}

  defp payload(_socket, 0), do: {:ok, ""}
  defp payload(socket, size), do: :ssl.recv(socket, size)

  defp frame(type, flags, stream, payload) do
    payload = IO.iodata_to_binary(payload)
    [<<byte_size(payload)::24, type, flags, 0::1, stream::31>>, payload]
  end
end
