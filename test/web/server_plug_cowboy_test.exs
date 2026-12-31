defmodule Web.ServerPlugCowboyTest do
  # The plug `Web` with the server Cowboy: a plug runs in a process of the
  # request, and the process of the connection stops it when the client goes
  # away. `server_plug_test.exs` has the tests of the plug, also with Bandit.
  use ExUnit.Case, async: true
  use Web

  import Web.Test.SocketHandlers, only: [tcp: 1, response: 1]

  alias Web.Test.CowboyServer
  alias Web.Test.Processes

  defp serve(handler) do
    {_id, port} = CowboyServer.serve({Web, handler})
    port
  end

  defp get(port, init \\ []), do: await(Web.fetch("http://localhost:#{port}/a?b=1", init))

  test "a response of bytes, and the information of the client" do
    port =
      serve(fn request, event ->
        text = "#{request.method} #{Request.url(request)} #{event.remote_address}"
        headers = [{"set-cookie", "a=1"}, {"set-cookie", "b=2"}]
        Response.new(text, status: 201, headers: headers)
      end)

    response = get(port)
    assert response.status == 201
    # `Plug.Cowboy` can change the sequence of these fields.
    assert Enum.sort(Headers.get_set_cookie(response.headers)) == ["a=1", "b=2"]

    assert await(Response.text(response)) =~
             ~r"^GET http://localhost:#{port}/a\?b=1 127\.0\.0\.1:\d+$"
  end

  test "a response of a stream, from the body of the request" do
    port = serve(fn request, _event -> Response.new(request.body) end)
    body = :binary.copy("0123456789", 200_000)
    response = get(port, method: "POST", body: body)
    assert await(Response.text(response)) == body
  end

  test "a handler that gives nil lets the next plug answer" do
    defmodule Next do
      @moduledoc false
      def init(handler), do: Web.init(handler)

      def call(conn, options) do
        conn = Web.call(conn, options)
        if conn.halted, do: conn, else: Plug.Conn.send_resp(conn, 404, "next")
      end
    end

    {_id, port} = CowboyServer.serve({Next, fn _request, _event -> nil end})
    response = get(port)
    assert {response.status, await(Response.text(response))} == {404, "next"}
  end

  test "a client that goes away aborts the signal, and cancels the stream" do
    test = self()

    port =
      serve(fn request, _event ->
        AbortSignal.add_event_listener(request.signal, "abort", fn _event ->
          send(test, :aborted)
        end)

        Response.new(
          ReadableStream.new(%{
            start: &ReadableStreamDefaultController.enqueue(&1, "first"),
            cancel: fn _reason -> send(test, :canceled) end
          })
        )
      end)

    tracked = Processes.track()
    socket = tcp(port)
    :ok = :gen_tcp.send(socket, "GET / HTTP/1.1\r\nhost: localhost\r\n\r\n")
    assert {"HTTP/1.1 200 " <> _head, _body} = response(socket)
    :ok = :gen_tcp.close(socket)
    assert_receive :aborted
    assert_receive :canceled
    Processes.assert_stopped(tracked)
  end
end
