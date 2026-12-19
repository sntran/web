defmodule Web.Security.RequestTest do
  # The security tests of the request side of `Web.fetch/2`: the framing
  # headers of the caller, the option `integrity`, the redirects, and the
  # proxy setting. Each test asserts the safe behavior.
  #
  # Some tests change the settings of the application, and start the
  # connection pools again: thus the module is not async.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Web, only: [await: 1, fetch: 1, fetch: 2]

  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Dispatcher.HTTP.HTTP2.Frame
  alias Web.Dispatcher.HTTP.Pool
  alias Web.Response
  alias Web.Socket.Proxy
  alias Web.TypeError

  @moduletag :capture_log

  # ---------------------------------------------------------------------------
  # A raw HTTP/1.1 server
  # ---------------------------------------------------------------------------

  # The server listens on 127.0.0.1. It reads the requests of each
  # connection with the rules of RFC 9112, section 6.3: a body has the
  # chunked framing when the last transfer coding is `chunked`, else the
  # length of the first `Content-Length`, else no length. The server sends
  # each request to the test as `{:request, connection, request}`. The
  # function `route` gives the answer to a request: `{:now, bytes}`, or
  # `{:later, bytes}` for an answer that waits for the next request of the
  # connection, as the answer of a slow back end does.
  #
  # The processes of the server are linked to the test: they stop at the
  # end of the test, and their sockets close.
  defp start_server(route \\ &echo/1) do
    test = self()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    acceptor = spawn_link(fn -> accept(listener, test, route, 1) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)
    port
  end

  defp accept(listener, test, route, number) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        send(test, {:accepted, number})

        pid =
          spawn_link(fn -> receive(do: (:go -> serve(socket, test, route, number, "", []))) end)

        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, :go)
        accept(listener, test, route, number + 1)

      {:error, _reason} ->
        :ok
    end
  end

  defp serve(socket, test, route, number, buffer, held) do
    case parse_request(buffer) do
      {:ok, request, rest} ->
        send(test, {:request, number, request})
        :ok = :gen_tcp.send(socket, held)

        case route.(request) do
          {:now, bytes} ->
            :ok = :gen_tcp.send(socket, bytes)
            serve(socket, test, route, number, rest, [])

          {:later, bytes} ->
            serve(socket, test, route, number, rest, [bytes])
        end

      :more ->
        case :gen_tcp.recv(socket, 0) do
          {:ok, data} -> serve(socket, test, route, number, buffer <> data, held)
          {:error, _reason} -> :gen_tcp.close(socket)
        end

      :error ->
        :gen_tcp.close(socket)
    end
  end

  # The answer with the request target as the body. The answer to
  # `/smuggled` waits for the next request.
  defp echo(%{target: "/smuggled"}), do: {:later, answer(200, [], "/smuggled")}
  defp echo(request), do: {:now, answer(200, [], request.target)}

  defp answer(status, fields, body) do
    lines = for {name, value} <- fields, do: [name, ": ", value, "\r\n"]

    [
      "HTTP/1.1 #{status} Status\r\ncontent-length: #{byte_size(body)}\r\n",
      lines,
      "\r\n",
      body
    ]
  end

  defp parse_request(buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        [line | lines] = String.split(head, "\r\n")
        [_method, target, _version] = String.split(line, " ", parts: 3)

        fields =
          for field <- lines do
            [name, value] = String.split(field, ":", parts: 2)
            {String.downcase(name), String.trim(value)}
          end

        with {:ok, body, rest} <- request_body(fields, rest) do
          {:ok, %{line: line, target: target, fields: fields, body: body}, rest}
        end

      [_incomplete] ->
        :more
    end
  end

  defp request_body(fields, data) do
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

  # A pool of one connection for the origin of the server. The second
  # request of a test then goes on the connection of the first request.
  # The pool is linked to the test, and stops with it. The pool has no idle
  # time: a slow test does not see a new connection.
  defp one_connection(port) do
    {:ok, _pool} = Pool.start_link({:http, "127.0.0.1", port}, 1, :infinity)
    :ok
  end

  # The outcome of a fetch, with the text of the body.
  defp outcome(promise) do
    case Web.Promise.wait(promise) do
      {:fulfilled, response} -> {:fulfilled, await(Response.text(response))}
      {:rejected, reason} -> {:rejected, reason}
    end
  end

  # A fetch that the library refuses is safe. A fetch that it sends must
  # get the answer to its own request.
  defp assert_own_answer(promise, body) do
    case outcome(promise) do
      {:rejected, reason} -> assert %TypeError{} = reason
      {:fulfilled, text} -> assert text == body
    end
  end

  # The fields of the next request of the server, or `:rejected` when the
  # fetch rejected with a `TypeError`.
  defp fields_or_rejection(promise) do
    case outcome(promise) do
      {:rejected, reason} ->
        assert %TypeError{} = reason
        :rejected

      {:fulfilled, _text} ->
        assert_receive {:request, _connection, request}, 5_000
        request.fields
    end
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  defp put_setting(key, value) do
    previous = Application.fetch_env(:web, key)
    Application.put_env(:web, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:web, key, previous)
        :error -> Application.delete_env(:web, key)
      end

      restart_pools()
    end)

    restart_pools()
  end

  # ---------------------------------------------------------------------------
  # FR-1 and FR-2: the framing headers of the caller on HTTP/1.1
  # ---------------------------------------------------------------------------

  # An application copies a header of its user to the request: the user
  # then controls the framing of the request on a connection of the pool.
  # The server finds the end of the body at a place that the user selects,
  # and reads the rest of the body as a second request. The answer to that
  # request goes to the next request of the application on the connection.
  @smuggled "GET /smuggled HTTP/1.1\r\nhost: 127.0.0.1\r\n\r\n"

  describe "FR-1: a Content-Length of the caller on HTTP/1.1" do
    test "a value that is not the body length does not smuggle a second request" do
      port = start_server()
      :ok = one_connection(port)
      base = "http://127.0.0.1:#{port}"

      first =
        fetch(base <> "/first",
          method: "POST",
          headers: [{"content-length", "0"}],
          body: @smuggled
        )

      assert_own_answer(first, "/first")

      # The next request of the application goes on the same connection.
      assert {:fulfilled, "/second"} = outcome(fetch(base <> "/second"))
      refute_received {:request, _connection, %{target: "/smuggled"}}
    end

    test "the request has one Content-Length, with the length of the body" do
      port = start_server()

      promise =
        fetch("http://127.0.0.1:#{port}/",
          method: "POST",
          headers: [{"content-length", "10"}, {"content-length", "0"}],
          body: "0123456789"
        )

      case fields_or_rejection(promise) do
        :rejected -> :ok
        fields -> assert for({"content-length", value} <- fields, do: value) == ["10"]
      end
    end
  end

  describe "FR-2: a Transfer-Encoding of the caller on HTTP/1.1" do
    test "the value chunked does not make the body bytes the framing of the request" do
      port = start_server()
      :ok = one_connection(port)
      base = "http://127.0.0.1:#{port}"

      # The application has the decoded body of its user, and copies the
      # field `Transfer-Encoding: chunked` of the user.
      first =
        fetch(base <> "/first",
          method: "POST",
          headers: [{"transfer-encoding", "chunked"}],
          body: "0\r\n\r\n" <> @smuggled
        )

      assert_own_answer(first, "/first")
      assert {:fulfilled, "/second"} = outcome(fetch(base <> "/second"))
      refute_received {:request, _connection, %{target: "/smuggled"}}
    end

    test "a request never has the two fields Content-Length and Transfer-Encoding" do
      port = start_server()

      promise =
        fetch("http://127.0.0.1:#{port}/",
          method: "POST",
          headers: [{"transfer-encoding", "chunked"}, {"content-length", "5"}],
          body: "5\r\nhello\r\n0\r\n\r\n"
        )

      case fields_or_rejection(promise) do
        :rejected ->
          :ok

        fields ->
          names = for {name, _value} <- fields, do: name
          refute "content-length" in names and "transfer-encoding" in names
      end
    end
  end

  # ---------------------------------------------------------------------------
  # FR-3: a Content-Length of the caller on HTTP/2
  # ---------------------------------------------------------------------------

  # A server of HTTP/2 with prior knowledge on 127.0.0.1. It sends its
  # SETTINGS frame, and sends to the test the header fields and the bytes
  # of DATA of the first request: `{:h2_request, fields, data}`. It gives
  # no answer.
  defp start_h2_server do
    test = self()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    acceptor =
      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listener)
        {:ok, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"} = :gen_tcp.recv(socket, 24)
        :ok = :gen_tcp.send(socket, [Frame.encode({:settings, []}), Frame.encode(:settings_ack)])
        h2_frames(socket, test, "", [], "")
      end)

    :ok = :gen_tcp.controlling_process(listener, acceptor)
    port
  end

  defp h2_frames(socket, test, buffer, fields, data) do
    case buffer do
      <<length::24, type, flags, _reserved::1, _stream::31, payload::binary-size(length),
        rest::binary>> ->
        {fields, data} = h2_frame(type, payload, fields, data)

        if type in [0, 1] and Bitwise.band(flags, 0x1) == 1 do
          send(test, {:h2_request, fields, data})
          receive(do: (:stop -> :ok))
        else
          h2_frames(socket, test, rest, fields, data)
        end

      _incomplete ->
        {:ok, more} = :gen_tcp.recv(socket, 0)
        h2_frames(socket, test, buffer <> more, fields, data)
    end
  end

  # HEADERS: the client sends no padding and no priority.
  defp h2_frame(1, payload, _fields, data) do
    {:ok, fields, _table} = HPACK.decode(payload, HPACK.decoder())
    {fields, data}
  end

  defp h2_frame(0, payload, fields, data), do: {fields, data <> payload}
  defp h2_frame(_type, _payload, fields, data), do: {fields, data}

  describe "FR-3: a Content-Length of the caller on HTTP/2" do
    test "the field has the length of the DATA of the request" do
      put_setting(:http_protocols, [:http2])
      port = start_h2_server()
      test = self()

      promise =
        fetch("http://127.0.0.1:#{port}/",
          method: "POST",
          headers: [{"content-length", "0"}],
          body: @smuggled
        )

      # The server gives no answer: a request that the library sends stays
      # open until the end of the test.
      spawn_link(fn -> send(test, {:outcome, Web.Promise.wait(promise)}) end)

      receive do
        {:h2_request, fields, data} ->
          lengths = for {"content-length", value} <- fields, do: value
          assert lengths in [[], [Integer.to_string(byte_size(data))]]

        {:outcome, outcome} ->
          assert {:rejected, %TypeError{}} = outcome
      after
        5_000 -> flunk("The server got no request")
      end
    end
  end

  # ---------------------------------------------------------------------------
  # FR-4: the option integrity
  # ---------------------------------------------------------------------------

  describe "FR-4: the option integrity" do
    test "a body that does not match the integrity metadata is a network error" do
      port = start_server(fn _request -> {:now, answer(200, [], "tampered")} end)
      digest = :sha256 |> :crypto.hash("expected") |> Base.encode64()

      promise = fetch("http://127.0.0.1:#{port}/script.js", integrity: "sha256-" <> digest)

      assert {:rejected, %TypeError{}} = outcome(promise)
    end
  end

  # ---------------------------------------------------------------------------
  # FR-5: the schemes tcp: and rclone
  # ---------------------------------------------------------------------------

  # An application gives the URL of its user to `fetch`, as for a webhook,
  # and sends a body. The Fetch Standard gives a network error for each
  # scheme that is not `about`, `blob`, `data`, `file`, or an HTTP(S)
  # scheme.
  describe "FR-5: the schemes tcp: and rclone in a URL of a user" do
    test "a tcp: URL makes no connection" do
      port = start_server()
      promise = fetch("tcp://127.0.0.1:#{port}/", method: "POST", body: "AUTH PLAIN x\r\n")

      assert {:rejected, %TypeError{}} = Web.Promise.wait(promise)
      refute_received {:accepted, _number}
    end

    test "an rclone URL makes no connection" do
      port = start_server()
      promise = fetch("my_remote:127.0.0.1:#{port}/path", method: "POST", body: "SET k v\r\n")

      assert {:rejected, %TypeError{}} = Web.Promise.wait(promise)
      refute_received {:accepted, _number}
    end

    # The Fetch Standard blocks a bad port only for an HTTP(S) scheme
    # ("should request be blocked due to a bad port"). A tcp: URL gets the
    # network error of its scheme before that step. Thus the test accepts
    # each TypeError, and not only the cause `:bad_port`.
    test "a tcp: URL with a bad port makes no connection" do
      # 10080 is a bad port of the Fetch Standard.
      promise = fetch("tcp://127.0.0.1:10080/")

      assert {:rejected, %TypeError{}} = Web.Promise.wait(promise)
    end
  end

  # ---------------------------------------------------------------------------
  # FR-6: an exception in the process of the request
  # ---------------------------------------------------------------------------

  describe "FR-6: input that the process of the request cannot use" do
    test "a redirect to a URL with credentials is a network error, with no crash" do
      route = fn
        %{target: "/start", fields: fields} ->
          {"host", host} = List.keyfind(fields, "host", 0)
          location = "http://user:secret@" <> host <> "/next"
          {:now, answer(302, [{"location", location}], "")}

        request ->
          echo(request)
      end

      port = start_server(route)

      log =
        capture_log(fn ->
          promise = fetch("http://127.0.0.1:#{port}/start")
          assert {:rejected, %TypeError{message: "fetch failed" <> _rest}} = outcome(promise)
        end)

      refute log =~ "raised an exception"
    end

    # The library has no rclone URL now: "my_remote" is not a scheme ("_" is
    # not a scheme character), and the URL parser gives a failure. The
    # Request constructor rejects the input with a TypeError that does not
    # start with "fetch failed". Thus the test accepts each TypeError.
    test "an rclone URL with a port that is not a number is a network error, with no crash" do
      log =
        capture_log(fn ->
          promise = fetch("my_remote:127.0.0.1:http/path")
          assert {:rejected, %TypeError{}} = outcome(promise)
        end)

      refute log =~ "raised an exception"
    end
  end

  # ---------------------------------------------------------------------------
  # FR-7: the header Host after a redirect to a different origin
  # ---------------------------------------------------------------------------

  describe "FR-7: a Host of the caller and a redirect to a different origin" do
    test "the request to the new origin has the host of the new URL" do
      other = start_server()

      port =
        start_server(fn
          %{target: "/start"} ->
            {:now, answer(302, [{"location", "http://127.0.0.1:#{other}/next"}], "")}

          request ->
            echo(request)
        end)

      promise = fetch("http://127.0.0.1:#{port}/start", headers: [{"host", "admin.internal"}])
      assert {:fulfilled, "/next"} = outcome(promise)

      assert_receive {:request, _connection, %{target: "/start"}}
      assert_receive {:request, _connection, %{target: "/next", fields: fields}}
      assert List.keyfind(fields, "host", 0) == {"host", "127.0.0.1:#{other}"}
    end
  end

  # ---------------------------------------------------------------------------
  # FR-8: the connection-control fields of the caller on HTTP/1.1
  # ---------------------------------------------------------------------------

  describe "FR-8: the connection-control fields of the caller on HTTP/1.1" do
    # `Connection: content-length` tells each intermediary to remove the
    # field `Content-Length` (RFC 9110, section 7.6.1). `Expect` asks the
    # server to wait, but the client sends the body at once.
    test "the request has none of Connection, Keep-Alive, Upgrade, and Expect" do
      port = start_server()

      promise =
        fetch("http://127.0.0.1:#{port}/",
          method: "POST",
          headers: [
            {"connection", "content-length"},
            {"keep-alive", "timeout=5"},
            {"upgrade", "websocket"},
            {"expect", "100-continue"}
          ],
          body: "x"
        )

      case fields_or_rejection(promise) do
        :rejected ->
          :ok

        fields ->
          names = for {name, _value} <- fields, do: name
          assert Enum.filter(names, &(&1 in ~w(connection keep-alive upgrade expect))) == []
      end
    end
  end

  # ---------------------------------------------------------------------------
  # FR-9: no_proxy and a host with a dot at its end
  # ---------------------------------------------------------------------------

  describe "FR-9: the proxy rules and a host with a dot at its end" do
    test "an entry of no_proxy matches the host with a dot at its end" do
      env = %{"http_proxy" => "http://proxy.example:3128", "no_proxy" => "internal.example"}

      assert Proxy.route(:system, :http, "internal.example", 80, env) == nil
      assert Proxy.route(:system, :http, "internal.example.", 80, env) == nil
    end

    test "localhost with a dot at its end is a host of the machine" do
      env = %{"https_proxy" => "http://proxy.example:3128"}

      assert Proxy.route(:system, :https, "localhost", 443, env) == nil
      assert Proxy.route(:system, :https, "localhost.", 443, env) == nil
    end
  end
end
