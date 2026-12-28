defmodule Web.Test.HTTP2ScriptServer do
  @moduledoc false

  # A server of HTTP/2 that a test controls, for the tests of the flow
  # control of the client. It accepts one connection with no TLS (prior
  # knowledge), and it sends its SETTINGS frame and the acknowledgement of
  # the SETTINGS frame of the client. Then:
  #
  #   * It gives each frame of the client to the process that started it,
  #     as the message `{:frame, frame}`, in the sequence of the socket.
  #   * It sends the frames that the process tells it, in their sequence:
  #     see `head/4` and `frames/2`.
  #
  # The server does no flow control: the test is the server, and it has the
  # windows. See `send_body/5` for a body that obeys the windows.
  #
  # `ping/1` shows that the two ends are up to date. The client answers a
  # PING frame after each frame that came before it. The answer comes to
  # the test after each frame that the client sent before it. `settle/3`
  # shows that the requests are up to date also: no test waits for a time.
  #
  # With the option `connections: n`, the server accepts `n` connections.
  # A connection of HTTP/2 waits until the connection before it closed:
  # then it gets the same first frames, and the messages of `head/4` and
  # `frames/2`. A connection that does not start with the preface of
  # HTTP/2 goes to the test as the message `{:http1, socket, bytes}`: the
  # test owns the socket, and `bytes` are its first 24 bytes.

  import ExUnit.Assertions

  alias Web.Dispatcher.HTTP.Exchange
  alias Web.Dispatcher.HTTP.HPACK
  alias Web.Dispatcher.HTTP.HTTP2.Frame
  alias Web.Dispatcher.HTTP.Multiplex

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  # The numbers of the client.
  @window 4_194_304
  @connection_window 16_777_216
  @frame 16_384

  @typedoc "A function that gets each WINDOW_UPDATE frame: the stream, and the increment."
  @type check :: (non_neg_integer(), pos_integer() -> term())

  @doc """
  Starts the server. Returns its process and its port. The server stops
  with the process that started it. `settings` are the parameters of the
  first SETTINGS frame of the server. With `:later`, the server sends no
  frame at the start: the test sends the SETTINGS frame and its
  acknowledgement with `frames/2`.
  """
  @spec start(keyword() | :later, keyword()) :: {pid(), :inet.port_number()}
  def start(settings \\ [], options \\ []) do
    owner = self()

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    connections = Keyword.get(options, :connections, 1)

    pid =
      spawn_link(fn ->
        server = self()
        spawn_link(fn -> accept(listener, server, owner, connections) end)
        next(owner, settings)
      end)

    {pid, port}
  end

  defp accept(_listener, _server, _owner, 0), do: :ok

  defp accept(listener, server, owner, count) do
    {:ok, socket} = :gen_tcp.accept(listener)

    case :gen_tcp.recv(socket, byte_size(@preface)) do
      {:ok, @preface} ->
        :ok = :gen_tcp.controlling_process(socket, server)
        send(server, {:http2, socket})

      {:ok, bytes} ->
        :ok = :gen_tcp.controlling_process(socket, owner)
        send(owner, {:http1, socket, bytes})
    end

    accept(listener, server, owner, count - 1)
  end

  # The next connection of HTTP/2.
  defp next(owner, settings) do
    receive do
      {:http2, socket} ->
        if settings != :later do
          :ok = :gen_tcp.send(socket, Frame.encode({:settings, settings}))
          # The client sent its SETTINGS frame after the preface. The
          # acknowledgement stops its time limit: a test does not depend on
          # the clock.
          :ok = :gen_tcp.send(socket, Frame.encode(:settings_ack))
        end

        :ok = :inet.setopts(socket, active: true)
        serve(socket, owner, "", HPACK.encoder())
        next(owner, settings)
    end
  end

  @doc """
  Stops the server: its socket closes. Then the calling process gets no
  more frames, and the function removes the frames that it has.
  """
  @spec stop(pid()) :: :ok
  def stop(server) do
    Process.unlink(server)
    monitor = Process.monitor(server)
    Process.exit(server, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^server, :killed}, 5_000
    flush()
  end

  defp flush do
    receive do
      {:frame, _frame} -> flush()
    after
      0 -> :ok
    end
  end

  @doc "Sends a HEADERS frame with the header section of a response."
  @spec head(pid(), pos_integer(), [{String.t(), String.t()}], boolean()) :: :ok
  def head(server, id, fields, end_stream? \\ false) do
    send(server, {:head, id, fields, end_stream?})
    :ok
  end

  @doc "Sends frames."
  @spec frames(pid(), [Frame.t()]) :: :ok
  def frames(server, frames) do
    send(server, {:frames, frames})
    :ok
  end

  @doc """
  The DATA frames of `bytes`: each frame has 16,384 bytes at most. The
  last frame ends the stream when `end_stream?` is true.
  """
  @spec data(pos_integer(), binary(), boolean()) :: [Frame.t()]
  def data(id, bytes, end_stream?) when byte_size(bytes) <= @frame,
    do: [{:data, id, bytes, end_stream?, nil}]

  def data(id, <<part::binary-size(@frame), rest::binary>>, end_stream?),
    do: [{:data, id, part, false, nil} | data(id, rest, end_stream?)]

  @doc """
  The windows of a server after the first frames of the client: the
  window of the connection, and the window of each stream by its number.
  """
  @spec windows() :: map()
  def windows, do: %{0 => @connection_window}

  @doc """
  Sends a body as a server that obeys the windows: it sends the bytes that
  the window of the stream and the window of the connection permit, and it
  waits for a WINDOW_UPDATE frame of the client when one is empty. The
  function gets the WINDOW_UPDATE frames from the messages of the calling
  process. Returns the windows.

  `check` gets each WINDOW_UPDATE frame that the function takes, as
  `check.(stream, increment)`.
  """
  @spec send_body(pid(), map(), pos_integer(), binary(), boolean(), check()) :: map()
  def send_body(server, windows, id, bytes, end_stream?, check \\ &no_check/2) do
    windows = Map.put_new(windows, id, @window)
    room = min(windows[0], windows[id])

    if byte_size(bytes) <= room do
      frames(server, data(id, bytes, end_stream?))
      use_windows(windows, id, byte_size(bytes))
    else
      <<part::binary-size(^room), rest::binary>> = bytes
      if room > 0, do: frames(server, data(id, part, false))

      windows
      |> use_windows(id, room)
      |> window_update(check)
      |> then(&send_body(server, &1, id, rest, end_stream?, check))
    end
  end

  defp no_check(_stream, _increment), do: :ok

  defp use_windows(windows, id, size),
    do: %{windows | 0 => windows[0] - size, id => windows[id] - size}

  @doc """
  Takes the next WINDOW_UPDATE frame of the client from the messages of the
  calling process. Returns the windows with its increment.
  """
  @spec window_update(map(), check()) :: map()
  def window_update(windows, check \\ &no_check/2) do
    assert_receive {:frame, {:window_update, stream, increment}}, 10_000
    check.(stream, increment)
    windows = Map.update(windows, stream, @window + increment, &(&1 + increment))

    # The window of the server is never larger than the window that the
    # client gave at the start.
    assert windows[stream] <= if(stream == 0, do: @connection_window, else: @window)
    windows
  end

  @doc """
  Sends a PING frame, and waits for the answer of the client. Then the
  client handled each frame that the server sent before, and the calling
  process has each frame that the client sent before its answer.
  """
  @spec ping(pid()) :: :ok
  def ping(server) do
    opaque = <<System.unique_integer([:positive])::64>>
    frames(server, [{:ping, false, opaque}])
    assert_receive {:frame, {:ping, true, ^opaque}}, 10_000
    :ok
  end

  @doc "The process of the shared connection of the client to the server."
  @spec connection(:inet.port_number()) :: pid()
  def connection(port), do: Multiplex.get({:http, "localhost", port})

  @doc """
  Makes the client and the test up to date, with these facts in their
  sequence:

    1. The process of the connection handled each frame that the server
       sent: it answered a PING frame.
    2. The process of each request of `promises` handled the events that
       the connection gave it, and sent its credit: it answers a message
       after the messages that came before.
    3. The process of the connection handled each message of the requests.
    4. The calling process has each frame that the client sent: the answer
       to a second PING frame came.
  """
  @spec settle(pid(), :inet.port_number(), [Web.Promise.t()]) :: :ok
  def settle(server, port, promises) do
    ping(server)
    for promise <- promises, do: Web.Promise.peek(promise)
    _state = :sys.get_state(connection(port))
    ping(server)
  end

  @doc """
  The bytes of the response body that the process of a request holds for
  a reader. A process that stopped holds none.
  """
  @spec held(Web.Promise.t()) :: non_neg_integer()
  def held(promise) do
    case exchange(promise, :inflight) do
      :undefined -> 0
      bytes -> bytes
    end
  end

  @doc """
  A value that the network side of a request keeps in its process:
  `:state`, `:inflight`, and others. See `Web.Dispatcher.HTTP.Exchange`.
  """
  @spec exchange(Web.Promise.t(), atom()) :: term()
  def exchange(%Web.Promise{pid: pid}, key) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> :proplists.get_value({Exchange, key}, dictionary)
      nil -> :undefined
    end
  end

  # ---------------------------------------------------------------------------
  # The process of the server
  # ---------------------------------------------------------------------------

  defp serve(socket, owner, buffer, encoder) do
    receive do
      {:tcp, ^socket, data} ->
        serve(socket, owner, forward(owner, buffer <> data), encoder)

      {:tcp_closed, ^socket} ->
        send(owner, :client_closed)

      {:head, id, fields, end_stream?} ->
        {block, encoder} = HPACK.encode(fields, encoder)
        frame = {:headers, id, IO.iodata_to_binary(block), end_stream?, true, nil, nil}
        write(socket, [frame])
        serve(socket, owner, buffer, encoder)

      {:frames, frames} ->
        write(socket, frames)
        serve(socket, owner, buffer, encoder)
    end
  end

  # A client that closed its socket gets no frame: the close comes to the
  # server as a message.
  defp write(socket, frames) do
    _ = :gen_tcp.send(socket, Enum.map(frames, &Frame.encode/1))
    :ok
  end

  defp forward(owner, buffer) do
    case Frame.decode(buffer, @frame) do
      {:ok, frame, rest} ->
        send(owner, {:frame, frame})
        forward(owner, rest)

      :more ->
        buffer
    end
  end
end
