defmodule Web.EventSourceTimeoutTest do
  # The setting `receive_timeout` for an event stream. The test sets it for
  # the application: thus it cannot run at the same time as other tests.
  use ExUnit.Case, async: false

  alias Web.EventSource
  alias Web.Test.EventStreamServer, as: Server

  setup do
    previous = Application.fetch_env(:web, :receive_timeout)
    Application.put_env(:web, :receive_timeout, 100)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:web, :receive_timeout, value)
        :error -> Application.delete_env(:web, :receive_timeout)
      end
    end)

    %{url: "http://127.0.0.1:#{Server.start(self())}/stream"}
  end

  test "a stream with no bytes for the receive timeout reestablishes the connection",
       %{url: url} do
    test = self()
    source = EventSource.new(url)

    for type <- ["open", "error"] do
      EventSource.add_event_listener(source, type, fn event ->
        send(test, {:event, event.type, EventSource.ready_state(source)})
      end)
    end

    assert_receive {:event_stream_request, conn, _request}
    :ok = Server.respond(conn, 200, [{"content-type", "text/event-stream"}])
    :ok = Server.chunk(conn, "retry: 0\n")
    assert_receive {:event, "open", 1}

    # The server sends no more bytes: the read is a network error.
    assert_receive {:event, "error", 0}
    assert_receive {:event_stream_request, _conn, _request}
    EventSource.close(source)
  end
end
