defmodule Web.Internal.WebSocket.Cowboy do
  @moduledoc false

  # The callbacks of a WebSocket that a handler accepted, for the server
  # Cowboy: the behaviour `:cowboy_websocket`. They call the callbacks of
  # `Web.Internal.WebSocket.Server`, which have the form of `WebSock`. The
  # library does not depend on the package `cowboy`.
  #
  # ## The process
  #
  # `Plug.Cowboy` runs the plug in a process of the request, which stops after
  # the return of the plug. The process of the connection runs these
  # callbacks. It drops each message that comes before `websocket_init/1`: the
  # engine sends no message before this callback. See
  # `tla/WebSocketUpgrade.tla`.
  #
  # ## The closing handshake
  #
  # RFC 6455 tells an endpoint that sent a close frame to wait for the close
  # frame of the client, and then to close the TCP connection (sections 5.5.1
  # and 7.1.1). Cowboy closes the TCP connection directly after its close
  # frame. This has two problems:
  #
  #   * the server does not know if the client got all the messages;
  #   * a TCP connection that closes with bytes that nobody read sends RST: the
  #     client can then lose the last messages, and the close frame also.
  #
  # Thus `terminate/3` does the wait: the connection is open until it returns.
  # The bytes of the client come as messages, which the loop of Cowboy does not
  # take any more. A frame that Cowboy did not read to its end can be in them:
  # the start of the next frame is thus not known. But the close frame is the
  # last frame of the client. Thus the last bytes of the client are a close
  # frame:
  #
  #   * with the status code of the server, which is the usual answer, or with
  #     no code: the wait ends;
  #   * with a different code: the two endpoints sent their close frames at the
  #     same time. Such bytes can also be in a message. The client sends
  #     nothing after its close frame: the wait ends with the connection, or
  #     after its time.
  #
  # Random bytes look as the usual answer with a probability of approximately
  # 1 in 65,000 for each read.
  #
  # The end of a close frame can also look as a shorter close frame, mostly for a
  # long reason. Thus the frame with the code of the server is the answer, else the
  # longest one.

  alias Web.Internal.WebSocket.Frame
  alias Web.Internal.WebSocket.Server
  alias Web.Internal.WebSocket.Upgraded

  # The largest size of a close frame of a client: 2 bytes, the mask, and the
  # payload.
  @max_payload 125
  @max_close 6 + @max_payload

  @doc """
  The options of the connection: see `Web.Internal.WebSocket.Server.options/1`.
  Cowboy counts the bytes of a message, with no header.
  """
  @spec options(Server.t()) :: map()
  def options(s) do
    %{
      idle_timeout: s.idle_timeout,
      compress: false,
      max_frame_size: s.limit,
      validate_utf8: true
    }
  end

  # ---------------------------------------------------------------------------
  # The callbacks
  # ---------------------------------------------------------------------------

  def websocket_init(s), do: s |> Server.init() |> commands()

  def websocket_handle({kind, bytes}, s) when kind in [:text, :binary],
    do: {bytes, opcode: kind} |> Server.handle_in(s) |> commands()

  # A ping or a pong, which has no payload when it is an atom.
  def websocket_handle({kind, bytes}, s),
    do: {bytes, opcode: kind} |> Server.handle_control(s) |> commands()

  def websocket_handle(kind, s), do: websocket_handle({kind, ""}, s)

  def websocket_info(message, s), do: message |> Server.handle_info(s) |> commands()

  # Cowboy calls this function also when the client is gone.
  def terminate(:stop, _request, s) do
    Server.terminate(:normal, s)

    case await_close("", s.code, now() + Upgraded.closing_timeout(s)) do
      {:ok, code, reason} -> send(s.engine, {s.ref, {:end, [], {:remote, code, reason}}})
      :error -> :ok
    end

    :ok
  end

  def terminate(reason, _request, s), do: Server.terminate(reason, s)

  defp commands({:ok, s}), do: {[], s}
  defp commands({:push, messages, s}), do: {List.wrap(messages), s}
  defp commands({:stop, :normal, detail, s}), do: commands({:stop, :normal, detail, [], s})

  defp commands({:stop, :normal, detail, messages, s}) do
    {code, reason} = if is_integer(detail), do: {detail, ""}, else: detail
    {messages ++ [{:close, code, reason}], %{s | code: code}}
  end

  # ---------------------------------------------------------------------------
  # The closing handshake
  # ---------------------------------------------------------------------------

  # The bytes come in messages of `:gen_tcp` or of `:ssl`. After each one, the
  # socket is passive.
  defp await_close(bytes, code, deadline) do
    receive do
      {kind, _socket, data} when kind in [:tcp, :ssl] ->
        bytes = last(bytes <> data)

        case close_frame(bytes, code) do
          {:ok, answer, _reason} = close when answer in [code, 1005] -> close
          _different -> await_close(bytes, code, deadline)
        end

      {:tcp_passive, socket} ->
        _ = :inet.setopts(socket, active: 1)
        await_close(bytes, code, deadline)

      {:ssl_passive, socket} ->
        _ = :ssl.setopts(socket, active: 1)
        await_close(bytes, code, deadline)

      {kind, _socket} when kind in [:tcp_closed, :ssl_closed] ->
        close_frame(bytes, code)

      {kind, _socket, _reason} when kind in [:tcp_error, :ssl_error] ->
        :error
    after
      max(deadline - now(), 0) -> close_frame(bytes, code)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp last(bytes) when byte_size(bytes) <= @max_close, do: bytes
  defp last(bytes), do: binary_part(bytes, byte_size(bytes), -@max_close)

  # The close frame at the end of the bytes, for a server that closed with `code`.
  defp close_frame(bytes, code) do
    closes =
      for size <- @max_payload..0//-1,
          byte_size(bytes) >= size + 6,
          <<0x88, 1::1, ^size::7, key::binary-4, payload::binary>> <-
            [binary_part(bytes, byte_size(bytes), -(size + 6))],
          {:ok, _code, _reason} = close <- [payload |> Frame.mask(key) |> Frame.parse_close()],
          do: close

    Enum.find(closes, List.first(closes, :error), &(elem(&1, 1) == code))
  end
end
