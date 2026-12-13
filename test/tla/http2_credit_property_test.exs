defmodule Web.TLA.Http2CreditPropertyTest do
  # Checks the properties of `tla/Http2Credit.tla` on the real requests of
  # `Web.fetch/2` on a shared HTTP/2 connection.
  #
  # The test is the server: it has the windows, and it obeys them. It sends
  # random bodies on one to three streams at the same time: small ones,
  # ones near the step of credit and near the window of a stream, and ones
  # of more than two windows, some with padding, some compressed. A reader
  # reads all the bytes, reads a stream, or starts to read only when the
  # server cannot send more on its stream.
  #
  #   * HeldBounded: a request holds no more bytes than the window of a
  #     stream.
  #   * WindowAgrees and ServerWithinClient: when the two ends are up to
  #     date, the window of the client and the window of the server are
  #     equal, for each stream and for the connection.
  #   * A WINDOW_UPDATE frame of a stream is a step of credit or more, or
  #     the padding of one frame.
  #   * ReaderGetsBody: each reader gets each byte of its body.
  #
  # `test/tla/http2_credit_conformance_test.exs` compares the connection
  # with the specification step by step.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  alias Web.Dispatcher.HTTP.HTTP2
  alias Web.Test.HTTP2ScriptServer, as: Server

  @window 4_194_304
  @connection_window 16_777_216
  @step HTTP2.credit_step()
  @frame 16_384

  setup do
    previous = Application.get_env(:web, :http_protocols)
    Application.put_env(:web, :http_protocols, [:http2])
    restart_pools()

    # The functions run in the opposite sequence: the pools start again
    # after the setting is restored.
    on_exit(&restart_pools/0)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:web, :http_protocols),
        else: Application.put_env(:web, :http_protocols, previous)
    end)
  end

  defp restart_pools do
    :ok = Supervisor.terminate_child(Web.Supervisor, Web.Dispatcher.HTTP)
    {:ok, _pid} = Supervisor.restart_child(Web.Supervisor, Web.Dispatcher.HTTP)
  end

  # ---------------------------------------------------------------------------
  # The requests
  # ---------------------------------------------------------------------------

  defp size do
    frequency([
      {2, integer(0..100_000)},
      {2, integer((@step - 70_000)..(@step + 70_000))},
      {2, integer((@window - 70_000)..(@window + 70_000))},
      {3, integer(0..10_000_000)}
    ])
  end

  # The padding of each DATA frame: the field Pad Length is one byte of it.
  defp padding, do: frequency([{3, constant(0)}, {1, integer(1..256)}])

  defp request_plan do
    gen all(
          size <- size(),
          padding <- padding(),
          coding <- frequency([{2, constant(:identity)}, {1, constant(:gzip)}]),
          reader <- member_of([:text, :stream, :late])
        ) do
      %{size: size, padding: padding, coding: coding, reader: reader}
    end
  end

  property "each reader gets its body, and no request holds more than a window" do
    check all(plans <- list_of(request_plan(), min_length: 1, max_length: 3), max_runs: 15) do
      {server, port} = Server.start()

      # A run that fails leaves no frame for the next run.
      try do
        run(%{server: server, port: port, url: "http://localhost:#{port}/"}, plans)
      after
        Server.stop(server)
      end
    end
  end

  defp run(context, plans) do
    streams =
      for {plan, index} <- Enum.with_index(plans) do
        start_request(context, plan, 2 * index + 1)
      end

    {streams, connection} = serve(context, streams, @connection_window)

    for stream <- streams do
      send(stream.task.pid, :read)
      assert Task.await(stream.task, 30_000) == {:ok, stream.body}
    end

    # No request stays, and the two ends have the same window of the
    # connection.
    Server.settle(context.server, context.port, [])
    {_streams, connection} = drain(streams, connection)
    state = :sys.get_state(Server.connection(context.port))
    assert state.entries == %{}
    assert state.conn.streams == %{}
    assert state.conn.receive_window == connection
  end

  # A request, the header section of its response, and its reader. A
  # reader that starts late waits for the message `:read`.
  defp start_request(context, plan, id) do
    body = text(plan.size)
    promise = fetch(context.url)

    # The first frames of the client give the window of the connection.
    if id == 1 do
      assert_receive {:frame, {:window_update, 0, increment}}, 5_000
      assert increment == @connection_window - 65_535
    end

    assert_receive {:frame, {:headers, ^id, _block, _end_stream?, true, _priority, _pad}}, 5_000

    {fields, data} =
      case plan.coding do
        :identity -> {[], body}
        :gzip -> {[{"content-encoding", "gzip"}], :zlib.gzip(body)}
      end

    Server.head(context.server, id, [{":status", "200"} | fields])
    response = await(promise)

    task =
      Task.async(fn ->
        if plan.reader == :late do
          receive do
            :read -> :ok
          end
        end

        # A run that fails closes the connection: the reader gives the
        # error as data.
        try do
          {:ok, read(plan.reader, response)}
        catch
          kind, reason -> {kind, reason}
        end
      end)

    %{
      id: id,
      body: body,
      promise: promise,
      task: task,
      started?: plan.reader != :late,
      coding: plan.coding,
      padding: plan.padding,
      left: data,
      sent: 0,
      window: @window
    }
  end

  # Random text: a frame that is lost, or that comes two times, changes it.
  defp text(size) do
    (div(size * 3, 4) + 3)
    |> :crypto.strong_rand_bytes()
    |> Base.encode64()
    |> binary_part(0, size)
  end

  defp read(:stream, response) do
    case response.body do
      nil -> ""
      body -> body |> Enum.map(&Uint8Array.to_binary/1) |> IO.iodata_to_binary()
    end
  end

  defp read(_text_or_late, response), do: await(Response.text(response))

  # ---------------------------------------------------------------------------
  # The server
  # ---------------------------------------------------------------------------

  # Sends the bodies while the windows permit. When no stream can send,
  # the two ends become up to date, and the properties are checked. Then a
  # reader that waits starts, or the server waits for a WINDOW_UPDATE
  # frame.
  defp serve(context, streams, connection) do
    {frames, streams, connection} = send_frames(streams, connection)
    Server.frames(context.server, frames)

    if Enum.all?(streams, &(&1.left == :done)),
      do: {streams, connection},
      else: wait(context, streams, connection)
  end

  defp wait(context, streams, connection) do
    Server.settle(context.server, context.port, Enum.map(streams, & &1.promise))
    {streams, connection} = check_windows(context, drain(streams, connection))

    cond do
      Enum.any?(streams, &can_send?(&1, connection)) ->
        serve(context, streams, connection)

      late = Enum.find(streams, &(not &1.started?)) ->
        if late.coding == :identity, do: assert_holds_each_byte(late)
        send(late.task.pid, :read)
        serve(context, replace(streams, %{late | started?: true}), connection)

      true ->
        assert_receive {:frame, {:window_update, id, increment}}, 10_000
        {streams, connection} = window_update(streams, connection, id, increment)
        serve(context, streams, connection)
    end
  end

  # No reader took a byte: the request holds each byte that the server
  # sent, and the server has the other bytes of the window. The padding
  # came back. A compressed body is in the decoder. The test does not count
  # the window of a stream that ended (see `window_update/4`): the padding
  # of its frames can come back after its end.
  defp assert_holds_each_byte(stream) do
    assert Server.held(stream.promise) == stream.sent
    if stream.left != :done, do: assert(stream.window + stream.sent == @window)
  end

  defp replace(streams, stream),
    do: Enum.map(streams, &if(&1.id == stream.id, do: stream, else: &1))

  defp can_send?(%{left: :done}, _connection), do: false
  defp can_send?(%{left: ""}, _connection), do: true
  defp can_send?(stream, connection), do: min(stream.window, connection) > 0

  # The DATA frames that the windows permit, for each stream in its turn.
  defp send_frames(streams, connection) do
    {frames, streams, connection} =
      Enum.reduce(streams, {[], [], connection}, fn stream, {frames, streams, connection} ->
        {frames, stream, connection} = send_stream(stream, connection, frames)
        {frames, [stream | streams], connection}
      end)

    {:lists.reverse(frames), :lists.reverse(streams), connection}
  end

  defp send_stream(%{left: :done} = stream, connection, frames), do: {frames, stream, connection}

  # The end of a body with no bytes, or with bytes that a full frame took.
  defp send_stream(%{left: ""} = stream, connection, frames),
    do: {[{:data, stream.id, "", true, nil} | frames], %{stream | left: :done}, connection}

  defp send_stream(stream, connection, frames) do
    room = min(stream.window, connection)
    # A window that is not larger than the padding gets a frame with none.
    padding = if room > stream.padding, do: stream.padding, else: 0
    size = Enum.min([@frame - padding, room - padding, byte_size(stream.left)])

    if size <= 0 do
      {frames, stream, connection}
    else
      <<data::binary-size(^size), left::binary>> = stream.left
      field = if padding == 0, do: nil, else: padding - 1
      frame = {:data, stream.id, data, left == "", field}
      left = if left == "", do: :done, else: left
      window = stream.window - size - padding
      stream = %{stream | left: left, sent: stream.sent + size, window: window}
      send_stream(stream, connection - size - padding, [frame | frames])
    end
  end

  # Takes each WINDOW_UPDATE frame that the test has.
  defp drain(streams, connection) do
    receive do
      {:frame, {:window_update, id, increment}} ->
        {streams, connection} = window_update(streams, connection, id, increment)
        drain(streams, connection)
    after
      0 -> {streams, connection}
    end
  end

  defp window_update(streams, connection, 0, increment) do
    connection = connection + increment
    assert connection <= @connection_window
    {streams, connection}
  end

  # A WINDOW_UPDATE frame of a stream: a credit of a step or more, or the
  # padding of one frame.
  defp window_update(streams, connection, id, increment) do
    stream = Enum.find(streams, &(&1.id == id))
    assert increment >= @step or increment == stream.padding
    window = stream.window + increment
    assert window <= @window
    # The window of a stream that ended has no use.
    stream = if stream.left == :done, do: stream, else: %{stream | window: window}
    {replace(streams, stream), connection}
  end

  # The server sends nothing, and it has the windows `before`. A reader can
  # take bytes at each time: the windows of the client at a later time are
  # not smaller. Then the server gets each WINDOW_UPDATE frame that the
  # client sent before that time: its windows are not smaller than the
  # windows of the client. When no reader reads, the three are equal.
  defp check_windows(context, {streams, connection} = before) do
    conn = :sys.get_state(Server.connection(context.port)).conn
    Server.ping(context.server)
    {later, ^connection} = drain(streams, connection)
    assert conn.receive_window == connection

    for {stream, later} <- Enum.zip(streams, later) do
      assert Server.held(stream.promise) <= @window

      if stream.left != :done do
        window = conn.streams[stream.id].receive_window
        assert stream.window <= window
        assert window <= later.window
      end
    end

    if Enum.all?(streams, & &1.started?), do: {later, connection}, else: quiet(before, later)
  end

  # The reader of a stream that did not start took no byte: the windows of
  # its stream did not change.
  defp quiet({streams, connection}, later) do
    for {stream, later} <- Enum.zip(streams, later), not stream.started? do
      assert stream.window == later.window
    end

    {later, connection}
  end
end
