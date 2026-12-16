defmodule Web.Test.EventStreamServer do
  @moduledoc false

  # An HTTP/1.1 server for the tests of `Web.EventSource`. The test gives
  # each response, one part at a time:
  #
  #   * `start/1` gives the port. Call it in the test process: the server
  #     stops when the test ends. For each request, the server sends
  #     `{:event_stream_request, conn, request}` to the test process. `conn`
  #     is the process of the connection, and `request` is a map with
  #     `:method`, `:target`, and `:headers` (names in lowercase).
  #   * `respond/3` sends the head of a response with a chunked body, and
  #     `chunk/2` sends a chunk of the body.
  #   * `finish/1` sends the last chunk: the body ends, and the connection
  #     reads the next request.
  #   * `reply/4` sends a full response with a content length.
  #   * `drop/1` closes the connection.
  #
  # Each function returns when the connection sent the bytes. The
  # connection reads its socket until the client closes it, and then sends
  # `{:event_stream_closed, conn}` to the test process.

  @spec start(pid()) :: non_neg_integer()
  def start(parent) do
    {:ok, listen_socket} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listen_socket)
    # The links stop the server and its connections at the end of the
    # test.
    {:ok, pid} = Task.start_link(fn -> accept_loop(listen_socket, parent) end)
    :ok = :gen_tcp.controlling_process(listen_socket, pid)
    port
  end

  @spec respond(pid(), pos_integer(), [{String.t(), String.t()}]) :: :ok
  def respond(conn, status, headers) do
    send_bytes(conn, [head(status, headers), "transfer-encoding: chunked\r\n\r\n"])
  end

  @spec chunk(pid(), iodata()) :: :ok
  def chunk(conn, bytes) do
    size = IO.iodata_length(bytes)
    true = size > 0
    send_bytes(conn, [Integer.to_string(size, 16), "\r\n", bytes, "\r\n"])
  end

  @spec finish(pid()) :: :ok
  def finish(conn), do: send_bytes(conn, "0\r\n\r\n")

  @spec reply(pid(), pos_integer(), [{String.t(), String.t()}], binary()) :: :ok
  def reply(conn, status, headers, body \\ "") do
    length = "content-length: #{byte_size(body)}\r\n\r\n"
    send_bytes(conn, [head(status, headers), length, body])
  end

  @spec drop(pid()) :: :ok
  def drop(conn), do: command(conn, :drop)

  defp head(status, headers) do
    [
      "HTTP/1.1 #{status} Status\r\n"
      | Enum.map(headers, fn {name, value} -> "#{name}: #{value}\r\n" end)
    ]
  end

  defp send_bytes(conn, bytes), do: command(conn, {:send, bytes})

  # A command waits for its answer: the bytes are in the socket when the
  # function returns. A connection that the client closed answers too.
  defp command(conn, command) do
    ref = Process.monitor(conn)
    send(conn, {:command, self(), ref, command})

    receive do
      {^ref, :ok} ->
        Process.demonitor(ref, [:flush])
        :ok

      {:DOWN, ^ref, :process, _pid, _reason} ->
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # The processes of the server
  # ---------------------------------------------------------------------------

  defp accept_loop(listen_socket, parent) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, socket} ->
        {:ok, pid} = Task.start_link(fn -> serve(socket, parent) end)
        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, :socket)
        accept_loop(listen_socket, parent)

      # coveralls-ignore-start
      {:error, _reason} ->
        :ok
        # coveralls-ignore-stop
    end
  end

  defp serve(socket, parent) do
    receive do
      :socket -> :ok
    end

    :ok = :inet.setopts(socket, active: :once)
    loop(%{socket: socket, parent: parent, buffer: ""})
  end

  defp loop(state) do
    state = take_requests(state)

    receive do
      {:tcp, socket, data} ->
        :ok = :inet.setopts(socket, active: :once)
        loop(%{state | buffer: state.buffer <> data})

      {:tcp_closed, _socket} ->
        send(state.parent, {:event_stream_closed, self()})

      {:tcp_error, _socket, _reason} ->
        send(state.parent, {:event_stream_closed, self()})

      {:command, from, ref, {:send, bytes}} ->
        _result = :gen_tcp.send(state.socket, bytes)
        send(from, {ref, :ok})
        loop(state)

      {:command, from, ref, :drop} ->
        :ok = :gen_tcp.close(state.socket)
        send(from, {ref, :ok})
    end
  end

  # Each complete head of a request goes to the test process. A request of
  # an event source has no body.
  defp take_requests(state) do
    case String.split(state.buffer, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        send(state.parent, {:event_stream_request, self(), parse_head(head)})
        take_requests(%{state | buffer: rest})

      [_incomplete] ->
        state
    end
  end

  defp parse_head(head) do
    [request_line | header_lines] = String.split(head, "\r\n")
    [method, target, _version] = String.split(request_line, " ", parts: 3)

    headers =
      Map.new(header_lines, fn line ->
        [name, value] = String.split(line, ":", parts: 2)
        {String.downcase(name), String.trim(value)}
      end)

    %{method: method, target: target, headers: headers}
  end
end
