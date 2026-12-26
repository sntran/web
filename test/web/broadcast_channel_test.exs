defmodule Web.BroadcastChannelTest do
  # The tests change the settings of the application, thus they cannot run
  # at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties

  import ExUnit.CaptureLog
  import Web.Test.Dynamic, only: [dynamic: 1]

  doctest Web.BroadcastChannel

  alias Web.ArrayBuffer
  alias Web.AsyncContext.Variable
  alias Web.BroadcastChannel
  alias Web.BroadcastChannel.Adapter
  alias Web.DOMException
  alias Web.Internal.StructuredData
  alias Web.MessageEvent
  alias Web.Test.Poll

  defmodule SpyAdapter do
    @behaviour Web.BroadcastChannel.Adapter

    @impl true
    def join(name, pid), do: notify({:spy_join, name, pid})

    @impl true
    def leave(name, pid), do: notify({:spy_leave, name, pid})

    @impl true
    def broadcast(name, pid, message), do: notify({:spy_broadcast, name, pid, message})

    defp notify(message) do
      if spy = Application.get_env(:web, :broadcast_adapter_spy) do
        send(spy, message)
      end

      :ok
    end
  end

  defmodule SpyGovernor do
    defstruct [:pid]

    def acquire(%__MODULE__{pid: pid} = governor) do
      ref = make_ref()
      send(pid, {:spy_governor, :acquire, ref})
      Web.Promise.resolve(%Web.GovernorToken{governor: governor, ref: ref})
    end

    def release_token(%__MODULE__{pid: pid}, ref) do
      send(pid, {:spy_governor, :release, ref})
      :ok
    end
  end

  setup do
    settings = [:broadcast_adapter, :broadcast_adapter_spy, :broadcast_governor]
    original = Map.new(settings, &{&1, Application.get_env(:web, &1)})

    on_exit(fn ->
      Enum.each(original, fn
        {key, nil} -> Application.delete_env(:web, key)
        {key, value} -> Application.put_env(:web, key, value)
      end)
    end)

    {:ok, name: "test-#{System.unique_integer([:positive, :monotonic])}"}
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # Makes a channel, and closes it at the end of the test.
  defp open(name) do
    channel = BroadcastChannel.new(name)
    on_exit(fn -> BroadcastChannel.close(channel) end)
    channel
  end

  # Makes a channel whose listener sends the data to the test process.
  defp listen(name, tag) do
    BroadcastChannel.onmessage(open(name), forward_data(tag))
  end

  defp forward(tag) do
    test = self()
    fn event -> send(test, {tag, event}) end
  end

  defp forward_data(tag) do
    test = self()
    fn event -> send(test, {tag, event.data}) end
  end

  defp assert_down(pid) do
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 5_000
  end

  defp listener_pid(%BroadcastChannel{address: pid}), do: :sys.get_state(pid).target.listener

  # Pairs with keys from a small set: a key that comes again replaces the
  # earlier pair. `map_of/3` needs unique keys, and fails when it draws the
  # same key too many times.
  defp metadata_gen do
    map(list_of(tuple({member_of([:a, :b, :c, :d]), integer()}), max_length: 3), &Map.new/1)
  end

  defp logger_metadata do
    case :logger.get_process_metadata() do
      :undefined -> %{}
      metadata -> metadata
    end
  end

  defp members(name), do: :pg.get_members(Web.BroadcastChannel, name)

  # Waits until `match` gives true for the members of the group `name`. A
  # monitor of the group sends a message for each join and for each leave,
  # also on the other nodes. Thus no poll is necessary.
  defp await_members(name, match) do
    {ref, members} = :pg.monitor(Web.BroadcastChannel, name)

    try do
      await_members(ref, name, members, match)
    after
      :pg.demonitor(Web.BroadcastChannel, ref)
      flush_members(ref)
    end
  end

  defp await_members(ref, name, members, match) do
    if match.(members) do
      members
    else
      receive do
        {^ref, :join, ^name, pids} -> await_members(ref, name, members ++ pids, match)
        {^ref, :leave, ^name, pids} -> await_members(ref, name, members -- pids, match)
      after
        5_000 -> flunk("the group has the members #{inspect(members)} after 5000 ms")
      end
    end
  end

  defp flush_members(ref) do
    receive do
      {^ref, _change, _name, _pids} -> flush_members(ref)
    after
      0 -> :ok
    end
  end

  defp dom_exception(name, fun) do
    exception = assert_raise DOMException, fun
    assert exception.name == name
    exception.message
  end

  # ---------------------------------------------------------------------------
  # The public functions
  # ---------------------------------------------------------------------------

  test "the module has the functions of the Standard" do
    assert Enum.sort(BroadcastChannel.__info__(:functions)) == [
             {:__struct__, 0},
             {:__struct__, 1},
             {:add_event_listener, 3},
             {:add_event_listener, 4},
             {:close, 1},
             {:dispatch_event, 2},
             {:new, 1},
             {:onmessage, 1},
             {:onmessage, 2},
             {:onmessageerror, 1},
             {:onmessageerror, 2},
             {:post_message, 2},
             {:remove_event_listener, 3},
             {:remove_event_listener, 4}
           ]
  end

  test "the name becomes a string" do
    for {input, name} <- [{:news, "news"}, {42, "42"}, {nil, "null"}, {"text", "text"}] do
      channel = BroadcastChannel.new(input)
      assert %BroadcastChannel{name: ^name} = channel
      assert is_pid(channel.address)
      BroadcastChannel.close(channel)
    end
  end

  test "the adapter has the contract of its callbacks" do
    assert Adapter.callback_contract() == [join: 2, leave: 2, broadcast: 3]
  end

  # ---------------------------------------------------------------------------
  # Messages
  # ---------------------------------------------------------------------------

  describe "a message" do
    test "arrives at each other channel with the same name", %{name: name} do
      sender = BroadcastChannel.onmessage(open(name), forward(:sender))
      first = BroadcastChannel.onmessage(open(name), forward(:first))
      second = BroadcastChannel.onmessage(open(name), forward(:second))
      _other = listen(name <> "-other", :other)

      assert :ok = BroadcastChannel.post_message(sender, %{id: 7, state: :done})

      assert_receive {:first, %MessageEvent{} = event}
      assert event.type == "message"
      assert event.is_trusted
      assert event.data == %{id: 7, state: :done}
      assert event.origin == "node://" <> Atom.to_string(node())
      assert event.ports == []
      assert event.target == first

      assert_receive {:second, %MessageEvent{target: ^second, data: %{id: 7}}}

      # The sender, and a channel with a different name, get nothing.
      refute_receive {:sender, _event}, 30
      refute_received {:other, _data}
    end

    test "with no other channel has no effect", %{name: name} do
      sender = listen(name, :sender)

      assert :ok = BroadcastChannel.post_message(sender, "nobody")
      refute_receive {:sender, _data}, 30
    end

    test "the messages of one channel arrive in the sequence of the calls", %{name: name} do
      sender = open(name)
      _first = listen(name, :first)
      _second = listen(name, :second)

      Enum.each(1..200, &BroadcastChannel.post_message(sender, &1))

      for index <- 1..200 do
        assert_receive {:first, ^index}
        assert_receive {:second, ^index}
      end
    end

    test "a callback with no argument is called", %{name: name} do
      test = self()
      sender = open(name)
      BroadcastChannel.onmessage(open(name), fn -> send(test, :called) end)

      BroadcastChannel.post_message(sender, "trigger")

      assert_receive :called
    end

    test "each channel gets its own clone", %{name: name} do
      sender = open(name)
      _first = listen(name, :first)
      _second = listen(name, :second)
      buffer = ArrayBuffer.new("shared")

      BroadcastChannel.post_message(sender, %{"buffer" => buffer})

      assert_receive {:first, %{"buffer" => first}}
      assert_receive {:second, %{"buffer" => second}}

      assert to_string(first) == "shared"
      refute first.id == second.id
      refute first.id == buffer.id

      ArrayBuffer.detach(first)
      assert to_string(second) == "shared"
      assert to_string(buffer) == "shared"
    end

    test "the listener runs in the empty async context, with the Logger metadata of the receiver",
         %{name: name} do
      test = self()
      request_id = Variable.new(name: "request_id")
      :logger.update_process_metadata(%{receiver: "test"})
      receiver = open(name)
      :logger.update_process_metadata(%{receiver: "later"})

      BroadcastChannel.onmessage(receiver, fn _event ->
        request = Web.Request.new("http://127.0.0.1:1/")
        aborted? = Web.AbortSignal.aborted?(request.signal)

        context =
          {Variable.get(request_id), Logger.metadata(), Process.get(:"$callers"), aborted?}

        send(test, {:context, context})
      end)

      # The sender is a different process with a different context.
      spawn_link(fn ->
        :logger.update_process_metadata(%{session: "secret-session-id"})
        Process.put(:"$callers", [test])
        signal = Web.AbortSignal.abort(:sender_gone)
        sender = BroadcastChannel.new(name)

        Variable.run(request_id, "req-42", fn ->
          Web.AsyncContext.with_signal(signal, fn ->
            BroadcastChannel.post_message(sender, "from the sender")
          end)
        end)

        BroadcastChannel.close(sender)
      end)

      # The AsyncContext proposal: the context of the sender does not go
      # to the listener.
      assert_receive {:context, {nil, metadata, nil, false}}
      assert metadata[:receiver] == "test"
      assert metadata[:session] == nil
    end

    test "a message that cannot be cloned raises DataCloneError", %{name: name} do
      sender = open(name)
      _receiver = listen(name, :got)

      assert dom_exception("DataCloneError", fn ->
               BroadcastChannel.post_message(sender, self())
             end) == "A pid cannot be cloned."

      # The channel continues.
      BroadcastChannel.post_message(sender, "next")
      assert_receive {:got, "next"}
    end

    test "a message that cannot be made gives the event messageerror", %{name: name} do
      receiver =
        open(name)
        |> BroadcastChannel.onmessage(forward(:message))
        |> BroadcastChannel.onmessageerror(forward(:error))

      record = %StructuredData.Record{
        plain: false,
        value: %StructuredData.Node{type: :regex, key: nil, data: {"(", []}}
      }

      payload = %{record: record, origin: "node://other@host"}
      send(receiver.address, {:broadcast_channel_message, payload})

      assert_receive {:error,
                      %MessageEvent{
                        type: "messageerror",
                        origin: "node://other@host",
                        is_trusted: true
                      }}

      refute_receive {:message, _event}, 30
      assert is_function(BroadcastChannel.onmessageerror(receiver), 1)
    end

    test "the origin is the node of the sender", %{name: name} do
      receiver = BroadcastChannel.onmessage(open(name), forward(:got))

      payload = %{
        record: StructuredData.serialize("from a different node"),
        origin: "node://remote@example"
      }

      send(receiver.address, {:broadcast_channel_message, payload})

      assert_receive {:got, %MessageEvent{origin: "node://remote@example", data: data}}
      assert data == "from a different node"
    end
  end

  # ---------------------------------------------------------------------------
  # Listeners
  # ---------------------------------------------------------------------------

  describe "listeners" do
    test "a slow listener does not delay the other channels", %{name: name} do
      test = self()
      sender = open(name)
      slow = open(name)
      _fast = listen(name, :fast)

      # The slow listener waits until the test lets it continue.
      BroadcastChannel.onmessage(slow, fn event ->
        receive do
          :continue -> :ok
        end

        send(test, {:slow, event.data})
      end)

      {time, :ok} =
        :timer.tc(fn ->
          Enum.each(1..5, &BroadcastChannel.post_message(sender, &1))
          for index <- 1..5, do: assert_receive({:fast, ^index})
          :ok
        end)

      assert time < 300_000
      refute_received {:slow, _data}

      listener = listener_pid(slow)
      for _index <- 1..5, do: send(listener, :continue)
      for index <- 1..5, do: assert_receive({:slow, ^index})
    end

    test "the event handler and the listeners get the event", %{name: name} do
      sender = open(name)
      removed = forward_data(:removed)

      receiver =
        open(name)
        |> BroadcastChannel.add_event_listener("message", forward_data(:listener))
        |> BroadcastChannel.onmessage(forward_data(:handler))
        |> BroadcastChannel.add_event_listener("message", removed)
        |> BroadcastChannel.add_event_listener(:message, forward_data(:once), once: true)
        |> BroadcastChannel.remove_event_listener("message", removed)

      assert is_function(BroadcastChannel.onmessage(receiver), 1)

      BroadcastChannel.post_message(sender, 1)
      BroadcastChannel.post_message(sender, 2)

      assert_receive {:listener, 1}
      assert_receive {:handler, 1}
      assert_receive {:once, 1}
      assert_receive {:listener, 2}
      assert_receive {:handler, 2}
      refute_receive {:once, 2}, 30
      refute_received {:removed, _data}

      assert BroadcastChannel.onmessage(receiver, nil) == receiver
      assert BroadcastChannel.onmessage(receiver) == nil

      assert_raise Web.TypeError, ~r/must be a function/, fn ->
        BroadcastChannel.onmessage(receiver, dynamic(:not_a_function))
      end
    end

    test "dispatch_event gives an event to the listeners, before it returns", %{name: name} do
      channel = BroadcastChannel.add_event_listener(open(name), "custom", forward(:custom))
      event = Web.CustomEvent.new("custom", detail: 7)

      assert {^channel, true} = BroadcastChannel.dispatch_event(channel, event)
      assert_received {:custom, %Web.CustomEvent{detail: 7, target: ^channel}}

      assert {^channel, true} = Web.EventTarget.dispatch_event(channel, event)
      assert_received {:custom, %Web.CustomEvent{detail: 7, target: ^channel}}
    end

    test "a listener that raises goes to the log, and the channel continues", %{name: name} do
      test = self()
      sender = open(name)

      receiver =
        open(name)
        |> BroadcastChannel.onmessage(fn event ->
          if event.data == :bad, do: raise("the listener failed")
          send(test, {:first, event.data})
        end)
        |> BroadcastChannel.add_event_listener("message", forward_data(:second))

      log =
        capture_log(fn ->
          BroadcastChannel.post_message(sender, :bad)
          assert_receive {:second, :bad}
        end)

      assert log =~ ~s(A listener of the event "message" failed.)
      assert log =~ "the listener failed"

      BroadcastChannel.post_message(sender, :good)
      assert_receive {:first, :good}
      assert_receive {:second, :good}
      assert Process.alive?(receiver.address)
    end

    test "a listener can use its channel", %{name: name} do
      test = self()
      first = listen(name, :first)

      second =
        BroadcastChannel.onmessage(open(name), fn event ->
          # Send, change the callback, and close, from the listener.
          BroadcastChannel.post_message(event.target, {:answer, event.data})

          BroadcastChannel.onmessage(event.target, fn next ->
            send(test, {:second_callback, next.data})
            BroadcastChannel.close(next.target)
            send(test, :closed)
          end)
        end)

      BroadcastChannel.post_message(first, 1)
      assert_receive {:first, {:answer, 1}}

      BroadcastChannel.post_message(first, 2)
      BroadcastChannel.post_message(first, 3)
      assert_receive {:second_callback, 2}
      assert_receive :closed
      refute_receive {:second_callback, 3}, 50

      assert_down(second.address)
    end
  end

  # ---------------------------------------------------------------------------
  # Close
  # ---------------------------------------------------------------------------

  describe "close" do
    test "a closed channel gets no message", %{name: name} do
      sender = open(name)
      receiver = listen(name, :got)

      BroadcastChannel.post_message(sender, 1)
      assert_receive {:got, 1}

      assert :ok = BroadcastChannel.close(receiver)
      BroadcastChannel.post_message(sender, 2)
      refute_receive {:got, 2}, 50
    end

    test "a channel delivers no event after close returns", %{name: name} do
      test = self()
      sender = open(name)
      receiver = open(name)

      BroadcastChannel.onmessage(receiver, fn event ->
        send(test, {:got, event.data})

        # The test lets the callback continue when the other messages are in
        # the mailbox of the listener process.
        receive do
          :continue -> :ok
        end

        BroadcastChannel.close(event.target)
        send(test, :closed)
      end)

      Enum.each(1..20, &BroadcastChannel.post_message(sender, &1))

      assert_receive {:got, 1}
      listener = listener_pid(receiver)

      # The listener process waits in the callback: no message tells the
      # test that the other messages are in its mailbox.
      Poll.eventually(
        fn ->
          {:messages, messages} = Process.info(listener, :messages)
          Enum.count(messages, &match?({:"$gen_cast", {:task, _gate, _task}}, &1)) == 19
        end,
        message: "the mailbox of the listener process does not have the 19 other messages"
      )

      send(listener, :continue)
      assert_receive :closed
      refute_receive {:got, _data}, 80
    end

    test "post_message on a closed channel raises InvalidStateError", %{name: name} do
      channel = open(name)
      assert :ok = BroadcastChannel.close(channel)

      assert dom_exception("InvalidStateError", fn ->
               BroadcastChannel.post_message(channel, "nothing")
             end) == "The BroadcastChannel is closed."

      # The Standard examines the closed state before the message.
      dom_exception("InvalidStateError", fn -> BroadcastChannel.post_message(channel, self()) end)
    end

    test "each other function on a closed channel has no effect", %{name: name} do
      channel = open(name)
      callback = fn _event -> :ok end

      assert :ok = BroadcastChannel.close(channel)
      assert :ok = BroadcastChannel.close(channel)

      assert BroadcastChannel.onmessage(channel, callback) == channel
      assert BroadcastChannel.onmessage(channel) == nil
      assert BroadcastChannel.add_event_listener(channel, "message", callback) == channel
      assert BroadcastChannel.remove_event_listener(channel, "message", callback) == channel
      assert BroadcastChannel.remove_event_listener(channel, "message", callback, true) == channel
      assert {^channel, true} = BroadcastChannel.dispatch_event(channel, Web.Event.new("message"))
    end

    test "the processes stop, and the channel leaves its group", %{name: name} do
      channel = open(name)
      server = channel.address
      listener = listener_pid(channel)
      store = :sys.get_state(server).target.store
      assert members(name) == [server]

      BroadcastChannel.close(channel)
      Enum.each([server, listener, store], &assert_down/1)
      assert members(name) == []
    end

    test "the channel closes when its holder stops", %{name: name} do
      test = self()

      holder =
        spawn(fn ->
          send(test, {:channel, BroadcastChannel.new(name)})
          Process.sleep(:infinity)
        end)

      assert_receive {:channel, channel}
      assert members(name) == [channel.address]

      Process.exit(holder, :kill)

      assert_down(channel.address)
      await_members(name, &(&1 == []))
    end

    test "a server that is killed leaves its group", %{name: name} do
      sender = open(name)
      receiver = listen(name, :got)

      Process.exit(receiver.address, :kill)
      await_members(name, &(&1 == [sender.address]))

      assert :ok = BroadcastChannel.post_message(sender, "nobody")
      refute_receive {:got, _data}, 30
    end

    test "Symbol.dispose closes the channel", %{name: name} do
      channel = open(name)

      assert :ok = Web.Symbol.Protocol.symbol(channel, Web.Symbol.dispose(), [])
      dom_exception("InvalidStateError", fn -> BroadcastChannel.post_message(channel, 1) end)

      assert :ok = Web.Symbol.Protocol.symbol(channel, Web.Symbol.async_dispose(), [])
      assert :unsupported = Web.Symbol.Protocol.symbol(channel, Web.Symbol.iterator(), [])
    end
  end

  # ---------------------------------------------------------------------------
  # The handle
  # ---------------------------------------------------------------------------

  # A message that the scope of `:pg` did not know stopped it: the new
  # scope had no member, and each channel of the node got no message.
  describe "the scope of :pg" do
    test "ignores a message, a call, or a cast that it does not know", %{name: name} do
      scope = Process.whereis(Web.BroadcastChannel)
      sender = open(name)
      _receiver = listen(name, :receiver)

      send(scope, :hello)
      send(scope, {:DOWN, make_ref(), :process, sender.address, :killed})
      GenServer.cast(scope, :hello)
      GenServer.cast(scope, {:nodedown, :"other@127.0.0.1"})
      assert {:timeout, _call} = catch_exit(GenServer.call(scope, :hello, 0))
      _state = :sys.get_state(scope)

      assert Process.whereis(Web.BroadcastChannel) == scope
      assert length(members(name)) == 2
      :ok = BroadcastChannel.post_message(sender, "after")
      assert_receive {:receiver, "after"}
    end
  end

  describe "a handle" do
    test "with a token that is not correct has no effect", %{name: name} do
      sender = open(name)
      _receiver = listen(name, :got)
      forged = %{sender | token: make_ref()}

      dom_exception("InvalidStateError", fn -> BroadcastChannel.post_message(forged, "forged") end)

      assert :ok = BroadcastChannel.close(forged)
      assert BroadcastChannel.onmessage(forged) == nil
      refute_receive {:got, _data}, 30

      # The server ignores a message that it does not know.
      send(sender.address, :unexpected)
      send(sender.address, {:broadcast_channel_message, :not_a_payload})
      GenServer.cast(sender.address, :unexpected)
      assert GenServer.call(sender.address, :unexpected) == {:error, :detached}

      assert GenServer.call(sender.address, {sender.token, :unexpected}) ==
               {:error, :unknown_request}

      BroadcastChannel.post_message(sender, "real")
      assert_receive {:got, "real"}
    end

    test "can be used from a different process", %{name: name} do
      sender = open(name)
      _receiver = listen(name, :got)

      Task.await(Task.async(fn -> BroadcastChannel.post_message(sender, "from a task") end))

      assert_receive {:got, "from a task"}
    end
  end

  # ---------------------------------------------------------------------------
  # Settings
  # ---------------------------------------------------------------------------

  describe "settings" do
    test "the adapter is read when the channel is made", %{name: name} do
      Application.put_env(:web, :broadcast_adapter_spy, self())
      Application.put_env(:web, :broadcast_adapter, SpyAdapter)

      channel = BroadcastChannel.new(name)
      server = channel.address
      assert_receive {:spy_join, ^name, ^server}

      Application.delete_env(:web, :broadcast_adapter)

      assert :ok = BroadcastChannel.post_message(channel, "by the adapter")

      assert_receive {:spy_broadcast, ^name, ^server, {:broadcast_channel_message, payload}}
      assert %{origin: "node://" <> _, record: record} = payload
      refute Map.has_key?(payload, :snapshot)
      assert StructuredData.deserialize(record) == "by the adapter"

      assert :ok = BroadcastChannel.close(channel)
      assert_receive {:spy_leave, ^name, ^server}
    end

    test "the governor limits post_message in the process that sends", %{name: name} do
      Application.put_env(:web, :broadcast_governor, %SpyGovernor{pid: self()})

      sender = open(name)
      _receiver = listen(name, :got)

      assert :ok = BroadcastChannel.post_message(sender, "limited")

      assert_receive {:spy_governor, :acquire, ref}
      assert_receive {:spy_governor, :release, ^ref}
      assert_receive {:got, "limited"}
      refute_received {:spy_governor, _event, _ref}
    end
  end

  # ---------------------------------------------------------------------------
  # Properties
  # ---------------------------------------------------------------------------

  describe "properties" do
    property "a listener gets the Logger metadata of the receiver, and no value of the sender",
             %{name: name} do
      check all(
              receiver <- metadata_gen(),
              sender <- metadata_gen(),
              value <- integer(),
              max_runs: 30
            ) do
        test = self()
        variable = Variable.new(name: "value")
        :logger.set_process_metadata(receiver)
        listener = BroadcastChannel.new(name)

        BroadcastChannel.onmessage(listener, fn _event ->
          send(test, {:context, logger_metadata(), Variable.get(variable)})
        end)

        :logger.set_process_metadata(sender)
        channel = BroadcastChannel.new(name)
        Variable.run(variable, value, fn -> BroadcastChannel.post_message(channel, :hello) end)

        assert_receive {:context, ^receiver, nil}
        :logger.unset_process_metadata()
        BroadcastChannel.close(channel)
        BroadcastChannel.close(listener)
      end
    end

    property "each open channel gets the messages of the others, in sequence" do
      check all(
              count <- integer(2..4),
              posts <- list_of(integer(0..3), max_length: 30),
              max_runs: 40
            ) do
        name = "property-#{System.unique_integer([:positive])}"
        test = self()

        channels =
          for index <- 0..(count - 1) do
            BroadcastChannel.onmessage(BroadcastChannel.new(name), fn event ->
              send(test, {:got, index, event.data})
            end)
          end

        posts =
          posts
          |> Enum.map(&rem(&1, count))
          |> Enum.with_index()

        Enum.each(posts, fn {sender, number} ->
          BroadcastChannel.post_message(Enum.at(channels, sender), {sender, number})
        end)

        for receiver <- 0..(count - 1), sender <- 0..(count - 1), sender != receiver do
          expected = for {^sender, number} <- posts, do: {sender, number}
          assert collect(receiver, length(expected), sender) == expected
        end

        Enum.each(channels, &BroadcastChannel.close/1)
        refute_received {:got, _receiver, _data}
      end
    end

    property "a channel that closed gets nothing more, and the others continue" do
      check all(
              before <- list_of(integer(), max_length: 10),
              later <- list_of(integer(), min_length: 1, max_length: 10),
              max_runs: 40
            ) do
        name = "property-#{System.unique_integer([:positive])}"
        sender = BroadcastChannel.new(name)
        closing = BroadcastChannel.onmessage(BroadcastChannel.new(name), forward_data(:closing))
        staying = BroadcastChannel.onmessage(BroadcastChannel.new(name), forward_data(:staying))

        Enum.each(before, &BroadcastChannel.post_message(sender, &1))
        for message <- before, do: assert_receive({:closing, ^message})

        BroadcastChannel.close(closing)
        Enum.each(later, &BroadcastChannel.post_message(sender, &1))

        for message <- before ++ later, do: assert_receive({:staying, ^message})
        refute_received {:closing, _data}

        BroadcastChannel.close(sender)
        BroadcastChannel.close(staying)
      end
    end
  end

  # The messages that `receiver` got from `sender`, in their sequence.
  defp collect(_receiver, 0, _sender), do: []

  defp collect(receiver, count, sender) do
    receive do
      {:got, ^receiver, {^sender, _number} = data} ->
        [data | collect(receiver, count - 1, sender)]
    after
      1_000 -> flunk("channel #{receiver} did not get #{count} messages of #{sender}")
    end
  end

  # ---------------------------------------------------------------------------
  # A cluster
  # ---------------------------------------------------------------------------

  describe "a cluster" do
    @describetag :cluster

    setup do
      # The second node stops with the test process.
      {_peer, node} = Web.TestCluster.start_peer()
      {:ok, node: node}
    end

    test "a message goes to the channels of the other nodes", %{name: name, node: node} do
      local = listen(name, :local)

      # A process on the second node makes a channel, and sends back each
      # message with the origin.
      remote_holder = Web.TestCluster.start_channel(node, name, self())

      assert_receive :remote_ready, 5_000
      await_members(name, &(length(&1) == 2))

      buffer = ArrayBuffer.new("bytes")
      BroadcastChannel.post_message(local, %{"buffer" => buffer, key: :value})

      local_origin = "node://" <> Atom.to_string(node())
      assert_receive {:remote, %{"buffer" => remote_buffer, key: :value}, ^local_origin}, 5_000
      assert remote_buffer.data == "bytes"

      BroadcastChannel.post_message(local, "answer please")
      assert_receive {:local, {"answer from", ^node}}, 5_000

      # The channel of a node that stops leaves the group.
      Process.exit(remote_holder, :kill)
      await_members(name, &(&1 == [local.address]))
    end
  end
end
