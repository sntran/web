defmodule Web.SocketLifetimeTest do
  # The lifetime of the promises `opened` and `closed` of a `Web.Socket` and
  # of a `Web.WebSocketStream`. These tests set the linger time for the
  # application. Thus they cannot run at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.Promise
  alias Web.TestWebSocketServer, as: Server
  alias Web.WebSocketStream

  @linger 50

  setup do
    previous = Application.get_env(:web, :linger)
    Application.put_env(:web, :linger, @linger)

    on_exit(fn ->
      if previous == nil do
        Application.delete_env(:web, :linger)
      else
        Application.put_env(:web, :linger, previous)
      end
    end)

    %{peer: start_closing_peer(), server: Server.start()}
  end

  # A TCP peer that accepts each connection and closes it at once.
  defp start_closing_peer do
    options = [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}, backlog: 64]
    {:ok, listener} = :gen_tcp.listen(0, options)
    {:ok, port} = :inet.port(listener)
    pid = spawn_link(fn -> accept(listener) end)
    :ok = :gen_tcp.controlling_process(listener, pid)
    port
  end

  defp accept(listener) do
    {:ok, socket} = :gen_tcp.accept(listener)
    :ok = :gen_tcp.close(socket)
    accept(listener)
  end

  # Makes a socket or a WebSocketStream, and returns it when its process
  # stopped after the close. The test does not deliver the promises.
  defp closed_object(:socket, %{peer: port}) do
    socket = Web.connect("127.0.0.1:#{port}")
    wait_down(socket.address)
    socket
  end

  defp closed_object(:stream, %{server: server}) do
    stream = WebSocketStream.new(server.url <> "/stream")
    assert_receive {:web_socket_request, conn, head}
    :ok = Server.send_bytes(conn, Server.response(head))
    :ok = Server.send_bytes(conn, Server.frame(0x8, <<1000::16>>))
    assert_receive {:client_frame, ^conn, %{opcode: 0x8}}
    :ok = Server.close_conn(conn)
    wait_down(stream.address)
    stream
  end

  defp wait_down(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
  end

  property "an awaited promise opened or closed stops after the linger time, as each promise",
           context do
    # The lists of the promises to await: each name one time at most, in
    # each sequence. `uniq_list_of/2` fails when it gets the same name ten
    # times in sequence: with two names, this occurs in approximately one
    # check of 200.
    check all(
            kind <- member_of([:socket, :stream]),
            awaited <-
              member_of([[], [:opened], [:closed], [:opened, :closed], [:closed, :opened]]),
            max_runs: 12
          ) do
      object = closed_object(kind, context)
      promises = %{opened: object.opened, closed: object.closed}

      # A peek is not a delivery: the outcome is there before the await.
      for {_name, promise} <- promises, do: assert({_status, _value} = Promise.peek(promise))

      # The monitors come before the awaits: a promise with no delivery
      # does not stop, and the await comes after the monitor from the same
      # process. Thus each promise has its monitor before it can stop.
      monitors = Map.new(promises, fn {name, promise} -> {name, Process.monitor(promise.pid)} end)
      for name <- awaited, do: assert({:fulfilled, _value} = Promise.wait(promises[name]))

      for name <- awaited do
        ref = monitors[name]
        assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 2_000
        assert Promise.peek(promises[name]) == :released
      end

      # A promise with no delivery keeps its outcome until the holder
      # stops, as each promise.
      if awaited == [] do
        refute_receive {:DOWN, _ref, :process, _pid, _reason}, 2 * @linger
      end

      for {name, promise} <- promises, name not in awaited do
        assert {:fulfilled, _value} = Promise.peek(promise)
        Process.demonitor(monitors[name], [:flush])
      end
    end
  end
end
