defmodule Web.EventSourceSettingsTest do
  # The tests of the settings of `Web.EventSource` in `config :web`. A
  # setting is global: these tests do not run at the same time as other
  # tests. Each test puts the old value back when it ends.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.EventSource
  alias Web.Internal.EventStream
  alias Web.Test.EventStreamServer, as: Server

  @stream [{"content-type", "text/event-stream"}]
  @closing [{"connection", "close"} | @stream]

  setup do
    port = Server.start(self())
    %{url: "http://127.0.0.1:#{port}/stream"}
  end

  # Sets a setting of :web for the test. The value nil removes the
  # setting: it then has its default value.
  defp put_setting(key, value) do
    old = Application.fetch_env(:web, key)

    if value == nil,
      do: Application.delete_env(:web, key),
      else: Application.put_env(:web, key, value)

    on_exit(fn ->
      case old do
        {:ok, old} -> Application.put_env(:web, key, old)
        :error -> Application.delete_env(:web, key)
      end
    end)
  end

  # Makes an event source with listeners that send each event, and the
  # ready state in the listener, to the test process. Gives its first
  # request.
  defp connect(url) do
    test = self()

    source =
      Enum.reduce(["open", "message", "error"], EventSource.new(url), fn type, source ->
        EventSource.add_event_listener(source, type, fn event ->
          send(test, {:event, event.type, event, EventSource.ready_state(event.target)})
        end)
      end)

    assert_receive {:event_stream_request, conn, _request}
    {source, conn}
  end

  # Makes an event source whose connection is open.
  defp open(url) do
    {source, conn} = connect(url)
    :ok = Server.respond(conn, 200, @closing)
    assert_receive {:event, "open", _event, 1}
    {source, conn}
  end

  defp state(source), do: :sys.get_state(source.address)

  # The rest of the time of the wait, in milliseconds.
  defp wait_of(source) do
    assert {:waiting, timer} = state(source).conn
    :erlang.read_timer(timer)
  end

  # Ends the wait with the message of the timer, and gives the connection
  # of the next request.
  defp end_wait(source) do
    assert {:waiting, timer} = state(source).conn
    if :erlang.cancel_timer(timer), do: send(source.address, {:timeout, timer, :reconnect})
    assert_receive {:event_stream_request, conn, _request}
    conn
  end

  # Ends the body of an open connection with a reconnection time, and
  # gives the wait.
  defp end_body(source, conn, retry) do
    :ok = Server.chunk(conn, "retry: #{retry}\n")
    :ok = Server.finish(conn)
    assert_receive {:event, "error", _event, 0}
    wait_of(source)
  end

  # Drops the connection of a request before the response: a failed
  # attempt. Gives the wait.
  defp fail_attempt(source) do
    conn = end_wait(source)
    :ok = Server.drop(conn)
    assert_receive {:event, "error", _event, 0}
    wait_of(source)
  end

  # The event source failed the connection: the ready state is CLOSED,
  # the error event came, and the client closed the connection.
  defp assert_failed(source, conn) do
    assert_receive {:event, "error", _event, 2}
    assert EventSource.ready_state(source) == EventSource.closed()
    assert state(source).conn == :none
    assert_receive {:event_stream_closed, ^conn}
    refute_received {:event_stream_request, _conn, _request}
  end

  # Examines the state of the event source until its parser has a line of
  # `size` bytes, or until the connection is not open.
  defp line_size(source, size) do
    case state(source).conn do
      {:reading, %{parser: %{pending: line}}} when byte_size(line) < size ->
        line_size(source, size)

      {:reading, %{parser: %{pending: line}}} ->
        byte_size(line)

      other ->
        other
    end
  end

  describe "event_source_min_reconnection_time" do
    test "the shortest wait is 500 ms by default", %{url: url} do
      put_setting(:event_source_min_reconnection_time, nil)
      assert Web.Application.event_source_min_reconnection_time() == 500
      {source, conn} = open(url)
      assert end_body(source, conn, 0) in 400..500
      EventSource.close(source)
    end

    test "the setting is the shortest wait", %{url: url} do
      put_setting(:event_source_min_reconnection_time, 2_000)
      {source, conn} = open(url)
      assert end_body(source, conn, 10) in 1_000..2_000
      EventSource.close(source)
    end

    test "a reconnection time longer than the setting is the wait", %{url: url} do
      put_setting(:event_source_min_reconnection_time, 2_000)
      {source, conn} = open(url)
      assert end_body(source, conn, 5_000) in 4_000..5_000
      EventSource.close(source)
    end

    test "a value that is not a non-negative integer raises ArgumentError", %{url: url} do
      put_setting(:event_source_min_reconnection_time, 500)

      for value <- [-1, 1.5, "500", :infinity] do
        Application.put_env(:web, :event_source_min_reconnection_time, value)

        assert_raise ArgumentError, ~r/:event_source_min_reconnection_time/, fn ->
          EventSource.new(url)
        end
      end

      refute_received {:event_stream_request, _conn, _request}
    end
  end

  describe "event_source_max_backoff" do
    test "the setting is the longest wait of the backoff", %{url: url} do
      put_setting(:event_source_max_backoff, 15_000)
      {source, conn} = open(url)
      assert end_body(source, conn, 10_000) in 9_000..10_000
      assert fail_attempt(source) in 9_000..10_000
      assert fail_attempt(source) in 14_000..15_000
      assert fail_attempt(source) in 14_000..15_000
      EventSource.close(source)
    end

    test "with 0, the wait is the reconnection time after each failed attempt", %{url: url} do
      put_setting(:event_source_max_backoff, 0)
      {source, conn} = open(url)
      assert end_body(source, conn, 10_000) in 9_000..10_000

      for _attempt <- 1..3 do
        assert fail_attempt(source) in 9_000..10_000
      end

      assert state(source).failures == 3
      EventSource.close(source)
    end

    test "a value that is not a non-negative integer raises ArgumentError", %{url: url} do
      put_setting(:event_source_max_backoff, 60_000)

      for value <- [-1, 1.5, "60000", :infinity] do
        Application.put_env(:web, :event_source_max_backoff, value)

        assert_raise ArgumentError, ~r/:event_source_max_backoff/, fn ->
          EventSource.new(url)
        end
      end

      refute_received {:event_stream_request, _conn, _request}
    end
  end

  describe "event_source_max_event_size" do
    # Audit M-2: the default was `:infinity`, and a server could send a
    # line that filled the memory.
    test "the default is 67108864 bytes (64 MiB): a longer line fails the connection",
         %{url: url} do
      put_setting(:event_source_max_event_size, nil)
      assert Web.Application.event_source_max_event_size() == 67_108_864
      {source, conn} = open(url)
      assert state(source).max_event_size == 67_108_864
      piece = :binary.copy("x", 1_048_576)

      # The line has 64 MiB with no end of line: it is not longer than the
      # limit.
      :ok = Server.chunk(conn, ["data: ", binary_part(piece, 0, 1_048_576 - 6)])
      for _piece <- 2..64, do: :ok = Server.chunk(conn, piece)
      assert line_size(source, 67_108_864) == 67_108_864

      :ok = Server.chunk(conn, "x")
      assert_failed(source, conn)
      EventSource.close(source)
    end

    property "with the default, a line in pieces fails only when it is longer than 64 MiB" do
      put_setting(:event_source_max_event_size, nil)
      limit = 67_108_864
      bytes = "data: " <> :binary.copy("x", limit + 2)

      check all(
              size <- integer((limit - 2)..(limit + 2)),
              cuts <- uniq_list_of(integer(1..(size - 1)), max_length: 3),
              max_runs: 10
            ) do
        points = [0 | Enum.sort(cuts)] ++ [size]

        pieces =
          points
          |> Enum.chunk_every(2, 1, :discard)
          |> Enum.map(fn [from, to] -> binary_part(bytes, from, to - from) end)

        actions =
          Enum.reduce(
            pieces,
            {[], EventStream.new("", Web.Application.event_source_max_event_size())},
            fn piece, {actions, parser} ->
              {new, parser} = EventStream.parse(parser, piece)
              {actions ++ new, parser}
            end
          )
          |> elem(0)

        assert actions == if(size > limit, do: [:too_large], else: [])
      end
    end

    test "with :infinity, a large event comes in full", %{url: url} do
      put_setting(:event_source_max_event_size, :infinity)
      {source, conn} = open(url)
      data = :binary.copy("x", 1_048_576)

      for part <- ["data: ", data, "\ndata: ", data, "\n\n"] do
        :ok = Server.chunk(conn, part)
      end

      assert_receive {:event, "message", %Web.MessageEvent{data: received}, 1}
      assert received == data <> "\n" <> data
      EventSource.close(source)
    end

    test "a line that is longer than the setting fails the connection", %{url: url} do
      put_setting(:event_source_max_event_size, 100)
      {source, conn} = open(url)

      # The event before the line fires first.
      :ok = Server.chunk(conn, ["data: a\n\n", "data: ", :binary.copy("x", 95)])
      assert_receive {:event, "message", %Web.MessageEvent{data: "a"}, 1}
      assert_failed(source, conn)
      refute_received {:event, "open", _event, _state}
      EventSource.close(source)
    end

    test "a line with no end of line that grows longer than the setting fails the connection",
         %{url: url} do
      put_setting(:event_source_max_event_size, 100)
      {source, conn} = open(url)

      for _part <- 1..10 do
        :ok = Server.chunk(conn, :binary.copy("x", 10))
      end

      # The line has 100 bytes: it is not longer than the setting.
      assert %{conn: {:reading, _read}} = state(source)
      :ok = Server.chunk(conn, "x")
      assert_failed(source, conn)
      EventSource.close(source)
    end

    test "data that is longer than the setting fails the connection", %{url: url} do
      put_setting(:event_source_max_event_size, 100)
      {source, conn} = open(url)
      line = "data: " <> :binary.copy("x", 50) <> "\n"

      # The data has 50 bytes, then 101 bytes (50 + 1 + 50) with the line
      # feed between the two values.
      :ok = Server.chunk(conn, line)
      assert %{conn: {:reading, _read}} = state(source)
      :ok = Server.chunk(conn, line)
      assert_failed(source, conn)
      refute_received {:event, "message", _event, _state}
      EventSource.close(source)
    end

    test "a line and data of the size of the setting are accepted", %{url: url} do
      put_setting(:event_source_max_event_size, 100)
      {source, conn} = open(url)
      value = :binary.copy("x", 49)

      # The first line has 100 bytes with no end of line. The data of the
      # next event has 100 bytes (49 + 1 + 50).
      :ok = Server.chunk(conn, ["data:", value, "y", :binary.copy("z", 45), "\n"])
      :ok = Server.chunk(conn, ["data:", "\n\n"])
      assert_receive {:event, "message", %Web.MessageEvent{data: data}, 1}
      assert byte_size(data) == 96
      assert %{conn: {:reading, _read}} = state(source)

      :ok = Server.chunk(conn, ["data:", value, "\n", "data:", value, "y", "\n\n"])
      assert_receive {:event, "message", %Web.MessageEvent{data: data}, 1}
      assert data == value <> "\n" <> value <> "y"
      assert byte_size(data) == 100
      EventSource.close(source)
    end

    test "an event that is too large in a body with all its bytes fails the connection" do
      put_setting(:event_source_max_event_size, 100)
      data = :binary.copy("x", 101)
      source = EventSource.new("data:text/event-stream,data:%20a%0A%0Adata:%20#{data}%0A%0A")

      # The connection starts after the constructor returns: the state
      # comes after it.
      assert state(source).conn == :none
      assert EventSource.ready_state(source) == EventSource.closed()
      EventSource.close(source)
    end

    test "a value that is not a positive integer or :infinity raises ArgumentError",
         %{url: url} do
      put_setting(:event_source_max_event_size, :infinity)

      for value <- [0, -1, 1.5, "100", :unlimited] do
        Application.put_env(:web, :event_source_max_event_size, value)

        assert_raise ArgumentError, ~r/:event_source_max_event_size/, fn ->
          EventSource.new(url)
        end
      end

      refute_received {:event_stream_request, _conn, _request}
    end
  end
end
