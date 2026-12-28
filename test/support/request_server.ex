defmodule Web.Test.RequestServer do
  @moduledoc false

  # A raw HTTP/1.1 server for the tests of the framing of a request. It
  # listens on 127.0.0.1, and reads each request of a connection with the
  # rules of RFC 9112, section 6.3: a body has the chunked framing when the
  # last transfer coding is `chunked`, else the length of the first
  # `Content-Length`, else no length. A connection stays open after an
  # answer, thus a test can see if the client uses it again.
  #
  # The server sends these messages to the process that started it:
  #
  #   * `{:accepted, number}` for each connection, with the numbers 1, 2,
  #     and more in the sequence of the connections,
  #   * `{:request, number, request}` for each complete request, with the
  #     keys `:port` (the port of the server), `:line`, `:target`, `:fields`
  #     (names in lower case), `:names` (the names as they came), and
  #     `:body`. A test that starts more than one server can thus ignore the
  #     requests of a different server,
  #   * `{:closed, number}` when the client closes the connection, or sends
  #     bytes that are not a request.
  #
  # The answer to a request is the request target as the body. A test can give
  # a function that makes the bytes of the answer from the target, for example
  # a response that is not complete. The processes of the server are linked to the caller: they stop with it,
  # and their sockets close.

  @doc "Starts the server. Returns its port."
  @spec start((String.t() -> iodata())) :: :inet.port_number()
  def start(answer \\ &answer/1) do
    owner = self()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    acceptor = spawn_link(fn -> accept(listener, {owner, port, answer}, 1) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)
    port
  end

  defp accept(listener, {owner, _port, _answer} = server, number) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        send(owner, {:accepted, number})
        pid = spawn_link(fn -> receive(do: (:go -> serve(socket, server, number, ""))) end)
        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, :go)
        accept(listener, server, number + 1)

      {:error, _reason} ->
        :ok
    end
  end

  defp serve(socket, {owner, port, answer} = server, number, buffer) do
    case parse(buffer) do
      {:ok, request, rest} ->
        send(owner, {:request, number, Map.put(request, :port, port)})
        :ok = :gen_tcp.send(socket, answer.(request.target))
        serve(socket, server, number, rest)

      :more ->
        case :gen_tcp.recv(socket, 0) do
          {:ok, data} -> serve(socket, server, number, buffer <> data)
          {:error, _reason} -> close(socket, owner, number)
        end

      :error ->
        close(socket, owner, number)
    end
  end

  defp close(socket, owner, number) do
    :gen_tcp.close(socket)
    send(owner, {:closed, number})
  end

  defp answer(body),
    do: [
      "HTTP/1.1 200 OK\r\ncontent-length: ",
      Integer.to_string(byte_size(body)),
      "\r\n\r\n",
      body
    ]

  defp parse(buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        [line | lines] = String.split(head, "\r\n")
        [_method, target, _version] = String.split(line, " ", parts: 3)

        fields =
          for field <- lines do
            [name, value] = String.split(field, ":", parts: 2)
            {String.downcase(name), String.trim(value)}
          end

        names = for field <- lines, do: field |> String.split(":", parts: 2) |> hd()

        with {:ok, body, rest} <- body(fields, rest) do
          request = %{line: line, target: target, fields: fields, names: names, body: body}
          {:ok, request, rest}
        end

      [_incomplete] ->
        :more
    end
  end

  defp body(fields, data) do
    codings =
      for {"transfer-encoding", value} <- fields,
          coding <- String.split(value, ","),
          do: coding |> String.trim() |> String.downcase()

    lengths = for {"content-length", value} <- fields, do: String.to_integer(value)

    cond do
      List.last(codings) == "chunked" -> chunks(data, "")
      lengths != [] -> sized(data, hd(lengths))
      true -> {:ok, "", data}
    end
  end

  defp sized(data, length) when byte_size(data) >= length do
    <<body::binary-size(^length), rest::binary>> = data
    {:ok, body, rest}
  end

  defp sized(_data, _length), do: :more

  defp chunks(data, body) do
    with [size_line, rest] <- :binary.split(data, "\r\n"),
         {size, _extension} <- Integer.parse(size_line, 16) do
      chunk(size, rest, body)
    else
      [_incomplete] -> :more
      :error -> :error
    end
  end

  defp chunk(0, "\r\n" <> rest, body), do: {:ok, body, rest}
  defp chunk(0, rest, _body) when byte_size(rest) < 2, do: :more
  defp chunk(0, _rest, _body), do: :error

  defp chunk(size, rest, body) when byte_size(rest) >= size + 2 do
    <<data::binary-size(^size), "\r\n", rest::binary>> = rest
    chunks(rest, body <> data)
  end

  defp chunk(_size, _rest, _body), do: :more
end
