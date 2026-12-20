defmodule Web.TLA.DecoderWorkConformanceTest do
  # Compares the work of the content decoder of a request,
  # `Web.Dispatcher.HTTP.Exchange`, with the specification
  # `tla/DecoderWork.tla`.
  #
  # The test process is the process of the request: it calls the functions
  # of the exchange, as `Web.Dispatcher.HTTP` does, and it handles the
  # messages of its mailbox in their sequence. The body has the codings
  # `br, br`. The chunks of the first decoder have the meta-blocks of
  # `Web.TestBrotliBomb`: each meta-block needs much work of the decoder,
  # and gives one byte. The second decoder gives these bytes (a meta-block
  # with no compression), or drops them (a meta-block of metadata). Thus a
  # chunk of a few KiB needs many units of work, with output or with no
  # output. A server of the test sends each chunk when the test asks.
  #
  # The test makes a random list of steps. It does each step on the
  # exchange and on the specification, and it compares the messages of the
  # mailbox, the flag of the exchange, the mode of the socket, the units of
  # work that the decoder has, the output, the reader that waits, and the
  # count of the drains with no output. It also measures the reductions of
  # each message: the work of one message has a limit.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Dispatcher.HTTP.Conn
  alias Web.Dispatcher.HTTP.Exchange
  alias Web.Internal.ContentDecoder
  alias Web.Test.SpecModel
  alias Web.TestBrotliBomb, as: Bomb
  alias Web.TestBrotliWriter, as: B

  @decode {Exchange, :decode}

  @max_work 6

  # `MaxIdle` is the limit of the exchange: 4 drains with no output.
  @constants [
    {"Chunks = 2", "Chunks = 3"},
    {"MaxWork = 4", "MaxWork = #{@max_work}"},
    {"MaxIdle = 2", "MaxIdle = 4"}
  ]

  # The meta-blocks of a chunk of `work` units: a chunk of 0 meta-blocks
  # needs one unit. `setup_all` examines these numbers.
  @meta_blocks %{1 => 0, 2 => 3, 3 => 5, 4 => 7, 5 => 10, 6 => 12}

  # The most reductions of one message. One unit of work of the crafted
  # chunks takes approximately 700,000 reductions.
  @max_reductions 2_000_000

  setup_all do
    decoder = start_decoder()

    # A decoder that pulled many times with no input has a larger debt of
    # steps: the number of units does not change.
    pulled = Enum.reduce(1..20, decoder, fn _index, decoder -> idle(decoder) end)

    for {work, count} <- @meta_blocks, output? <- [false, true], decoder <- [decoder, pulled] do
      chunk = chunk(count, output?)
      assert units(ContentDecoder.push(decoder, chunk)) == work - 1
    end

    :ok
  end

  # Few reads and aborts, and more chunks with no output: thus the decoder
  # does more drains with no output and no reader, and waits for a reader.
  defp command do
    frequency([
      {3, tuple({constant("ServerSend"), integer(1..@max_work), output()})},
      {5, constant("Handle")},
      {1, constant("Read")},
      {1, constant("Abort")}
    ])
  end

  defp output, do: frequency([{3, constant(false)}, {1, constant(true)}])

  property "the exchange gives the work of its decoder to its mailbox as the specification permits" do
    check all(commands <- list_of(command(), max_length: 50), max_runs: 80) do
      server = start_server()
      start_exchange(server)

      try do
        Enum.reduce(commands, SpecModel.start("DecoderWork", @constants), fn command, model ->
          model = run(command, model, server)
          assert_same_state(model)
          model
        end)
      after
        Exchange.close()
        send(server.pid, :stop)
        flush()
      end
    end
  end

  # The run can end with messages in the mailbox.
  defp flush do
    receive do
      _message -> flush()
    after
      0 -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # The body
  # ---------------------------------------------------------------------------

  # A meta-block of metadata of `length` bytes. It ends at a byte boundary.
  defp metadata(0), do: [{0, 1}, {3, 2}, {0, 1}, {0, 2}, :align]
  defp metadata(length), do: [{0, 1}, {3, 2}, {0, 1}, {1, 2}, {length - 1, 8}, :align]

  # The first bytes of the body: the window, and a meta-block with no
  # compression that holds the first byte of the second stream: its window,
  # and an empty meta-block of metadata.
  defp preamble do
    inner = B.bytes([B.window(16), metadata(0)])
    B.bytes([B.window(16), B.header(false, byte_size(inner), true), :align, {:bytes, inner}])
  end

  # A chunk of `count` crafted meta-blocks. A meta-block with no
  # compression first gives the header of a meta-block of the second
  # stream: with no compression when `output?` is true, else of metadata.
  # The crafted meta-blocks and a last meta-block of one byte with no
  # compression give its bytes. Thus the chunk ends at a byte boundary, and
  # each stream also.
  defp chunk(count, output?) do
    inner =
      if output?,
        do: B.bytes([B.header(false, count + 1, true), :align]),
        else: B.bytes(metadata(count + 1))

    B.bytes([
      B.header(false, byte_size(inner), true),
      :align,
      {:bytes, inner},
      List.duplicate(Bomb.meta_block(), count),
      B.header(false, 1, true),
      :align,
      {:bytes, "A"}
    ])
  end

  defp start_decoder do
    decoder = ContentDecoder.new([{"content-encoding", "br, br"}])
    idle(ContentDecoder.push(decoder, preamble()))
  end

  # The units of work that the decoder needs: each drain of the exchange
  # that yields is one unit, and the last drain is one unit. A drain pulls
  # the decoder with the budget of one pull, and pulls again with the rest
  # of the budget after each piece. The decoder has no side effect: the test
  # drains a copy. The process keeps the units of each decoder that it
  # examined: the exchange does the same drains, thus the next decoder of
  # the exchange is one of them.
  defp units(decoder) do
    key = {__MODULE__, :erlang.phash2(decoder)}

    with nil <- Process.get(key) do
      decoders = drains(decoder, [])
      count = length(decoders)

      decoders
      |> Enum.with_index()
      |> Enum.each(fn {after_drain, index} ->
        Process.put({__MODULE__, :erlang.phash2(after_drain)}, index)
      end)

      Process.put(key, count)
      count
    end
  end

  # The decoders after each drain that yields, the last first.
  defp drains(decoder, acc) do
    case drain(decoder, ContentDecoder.budget()) do
      {:yield, decoder} -> drains(decoder, [decoder | acc])
      :more -> acc
    end
  end

  defp drain(decoder, budget) when budget <= 0, do: {:yield, decoder}

  defp drain(decoder, budget) do
    case ContentDecoder.pull(decoder, budget) do
      {:piece, _piece, decoder, left} -> drain(decoder, left)
      {:yield, decoder} -> {:yield, decoder}
      {:more, _decoder} -> :more
    end
  end

  # A copy of the decoder after its work.
  defp idle(decoder) do
    case ContentDecoder.pull(decoder) do
      {:piece, _piece, decoder} -> idle(decoder)
      {:yield, decoder} -> idle(decoder)
      {:more, decoder} -> decoder
    end
  end

  # ---------------------------------------------------------------------------
  # The server, and the start of the exchange
  # ---------------------------------------------------------------------------

  defp start_server do
    test = self()

    pid =
      spawn_link(fn ->
        {:ok, listener} =
          :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

        {:ok, port} = :inet.port(listener)
        send(test, {:port, port})
        {:ok, socket} = :gen_tcp.accept(listener)
        {:ok, _request} = :gen_tcp.recv(socket, 0)
        serve(socket, test)
      end)

    receive do
      {:port, port} -> %{pid: pid, port: port}
    end
  end

  defp serve(socket, test) do
    receive do
      {:send, data} ->
        :ok = :gen_tcp.send(socket, data)
        send(test, :sent)
        serve(socket, test)

      :stop ->
        :gen_tcp.close(socket)
    end
  end

  # One chunk of the chunked coding of HTTP/1.1.
  defp server_send(server, data) do
    send(server.pid, {:send, [Integer.to_string(byte_size(data), 16), "\r\n", data, "\r\n"]})
    assert_receive :sent, 2_000
  end

  # The request starts, and the exchange handles the head of the response
  # and the preamble of the body. Then the exchange asks for the first
  # chunk: the initial state of the specification.
  defp start_exchange(server) do
    request = Web.Request.new("http://localhost:#{server.port}/")
    :ok = Exchange.start(request)
    handle_until(fn -> exchange().phase == :open end)

    head =
      "HTTP/1.1 200 OK\r\ncontent-encoding: br, br\r\ntransfer-encoding: chunked\r\n\r\n"

    send(server.pid, {:send, head})
    assert_receive :sent, 2_000
    receive_socket_message() |> Exchange.handle()
    assert {:ok, {:head, :body, 200, _headers, nil, :http1}} = Exchange.next()

    server_send(server, preamble())
    :handled = Exchange.handle(receive_socket_message())
    assert Exchange.next() == :none
  end

  # The grant of the pool, or the connection.
  defp handle_until(done?) do
    unless done?.() do
      receive do
        message -> :handled = Exchange.handle(message)
      end

      handle_until(done?)
    end
  end

  defp receive_socket_message do
    receive do
      {:tcp, _socket, _data} = message -> message
    after
      2_000 -> flunk("the socket gave no message")
    end
  end

  # ---------------------------------------------------------------------------
  # One step, on the exchange and on the specification
  # ---------------------------------------------------------------------------

  # The server sends a chunk. A test step sends one chunk at a time: the
  # socket gives one message for each chunk, as in the specification.
  defp run({"ServerSend", work, output?}, model, server) do
    if SpecModel.enabled?(model, "ServerSend", [work, output?]) and
         SpecModel.get(model, "kernel") == [] do
      server_send(server, chunk(Map.fetch!(@meta_blocks, work), output?))
      model |> SpecModel.step!("ServerSend", [work, output?]) |> deliver()
    else
      model
    end
  end

  # The process handles the first message of its mailbox. The work of the
  # message has a limit, and the message gives output when the
  # specification does a unit of work with output.
  defp run("Handle", model, _server) do
    if SpecModel.enabled?(model, "Handle") do
      before = SpecModel.get(model, "work") + data_work(SpecModel.get(model, "mailbox"))
      {:reductions, start} = Process.info(self(), :reductions)

      receive do
        {:tcp, _socket, _data} = message -> :handled = Exchange.handle(message)
        @decode -> :handled = Exchange.handle(@decode)
        # A reader waits for the next piece.
        :read -> Exchange.read()
        :abort -> Exchange.close()
      end

      {:reductions, stop} = Process.info(self(), :reductions)
      assert stop - start < @max_reductions
      model = SpecModel.step!(model, "Handle")

      unless SpecModel.get(model, "stopped") do
        done = before - SpecModel.get(model, "work")
        output? = SpecModel.get(model, "output") and done > 0
        assert events() != [] == output?
      end

      deliver(model)
    else
      model
    end
  end

  defp run("Read", model, _server) do
    if SpecModel.enabled?(model, "Read") do
      send(self(), :read)
      SpecModel.step!(model, "Read")
    else
      model
    end
  end

  defp run("Abort", model, _server) do
    if SpecModel.enabled?(model, "Abort") do
      send(self(), :abort)
      SpecModel.step!(model, "Abort")
    else
      model
    end
  end

  # The units of work of a message of the socket at the head of the mailbox.
  defp data_work([["data", work, _output?] | _rest]), do: work
  defp data_work(_mailbox), do: 0

  # The pieces that the exchange gave. The test gives no credit for them:
  # a credit drains the decoder. The pieces of a run are few bytes.
  defp events do
    case Exchange.next() do
      {:ok, {:data, piece}} ->
        [piece | events()]

      :none ->
        []
    end
  end

  # When the socket is active and has a chunk, it gives the message. The
  # message goes back to the end of the mailbox, as in the specification.
  defp deliver(model) do
    if SpecModel.enabled?(model, "Deliver") do
      assert_receive {:tcp, _socket, _data} = message, 2_000
      send(self(), message)
      SpecModel.step!(model, "Deliver")
    else
      model
    end
  end

  # ---------------------------------------------------------------------------
  # The comparison
  # ---------------------------------------------------------------------------

  defp assert_same_state(model) do
    {:messages, messages} = Process.info(self(), :messages)
    assert Enum.map(messages, &kind/1) == Enum.map(SpecModel.get(model, "mailbox"), &hd/1)

    unless SpecModel.get(model, "stopped") do
      state = exchange()
      decoding = Process.get({Exchange, :decoding})
      assert decoding == SpecModel.get(model, "decoding")
      assert Process.get({Exchange, :reader}) == SpecModel.get(model, "waiting")
      assert Process.get({Exchange, :idle}) == SpecModel.get(model, "idle")

      # The decoder waits for a reader when it has work and no flag.
      work = SpecModel.get(model, "work")
      assert Process.get({Exchange, :waits}) == (work > 0 and not decoding)

      # The specification counts the units of work. The decoder after a
      # yield needs one drain less than the units that it has.
      assert units(state.decoder) == max(work - 1, 0)

      socket = Conn.get_socket(state.conn)
      {:ok, [active: active]} = :inet.getopts(socket, [:active])
      assert active == :once == SpecModel.get(model, "active")
    end
  end

  defp kind({:tcp, _socket, _data}), do: "data"
  defp kind(@decode), do: "decode"
  defp kind(:read), do: "read"
  defp kind(:abort), do: "abort"

  defp exchange, do: Process.get({Exchange, :state})
end
