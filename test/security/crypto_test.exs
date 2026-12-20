defmodule Web.Security.CryptoTest do
  # The reproductions of the findings of the security audit for the Web
  # Cryptography API and the secrets of the library (CS-1 to CS-5: the key
  # material, the password of a URL, and the values of the header fields
  # with credentials), and for the lock manager and the blob URL store
  # (BR-8 and BR-11: the cost of a shared process).
  #
  # Each test asserts the safe behavior. The name of each test or
  # `describe` block has the identifier of its finding. The tests do not
  # need a network: a WebSocket connects to the port 1 of the loopback
  # address, which refuses the connection. The cost tests measure the work
  # of shared processes, thus the module does not run at the same time as
  # other tests.
  use ExUnit.Case, async: false

  import Bitwise
  import ExUnit.CaptureLog

  alias Web.AsyncContext.Snapshot
  alias Web.Internal.Crypto.DER
  alias Web.Internal.LockManager, as: Manager
  alias Web.SubtleCrypto
  alias Web.Test.LockRequest
  alias Web.TestSupport.CrashReport

  # The result of a promise: `{:ok, value}`, or `{:rejected, reason}`.
  defp settle(promise) do
    {:ok, Web.await(promise)}
  catch
    :exit, reason -> {:rejected, reason}
  end

  defp base64url(integer),
    do: Base.url_encode64(:binary.encode_unsigned(integer), padding: false)

  # ---------------------------------------------------------------------------
  # CS-1: the password of a PBKDF2 key in the stacktrace of an error
  # ---------------------------------------------------------------------------

  describe "CS-1: PBKDF2 with more than 2^31 - 1 iterations" do
    # The member `iterations` is an `unsigned long`: 2^31 is a valid value.
    # `:crypto.pbkdf2_hmac/5` takes at most 2^31 - 1 (the type `int` of
    # OpenSSL), and raises an error with its arguments in the stacktrace.
    @password "pbkdf2-s3cret-password"
    @iterations 2_147_483_648

    setup do
      key = Web.await(SubtleCrypto.import_key("raw", @password, "PBKDF2", false, ["deriveBits"]))
      algorithm = %{name: "PBKDF2", hash: "SHA-256", salt: "salt", iterations: @iterations}
      %{key: key, algorithm: algorithm}
    end

    test "rejects the promise with an OperationError that has no password", context do
      outcome =
        try do
          {:promise, SubtleCrypto.derive_bits(context.algorithm, context.key, 256)}
        rescue
          error -> {:raised, Exception.format(:error, error, __STACKTRACE__)}
        end

      case outcome do
        {:raised, text} ->
          refute text =~ @password, "The error shows the key material:\n" <> text
          flunk("derive_bits/3 raised an error, and did not reject its promise:\n" <> text)

        {:promise, promise} ->
          assert {:rejected, %Web.DOMException{name: "OperationError"} = error} = settle(promise)
          refute inspect(error) =~ @password
      end
    end

    test "the crash report of a process that derives the bits has no password", context do
      handler = CrashReport.attach(self())

      try do
        log =
          capture_log(fn ->
            {pid, ref} =
              spawn_monitor(fn ->
                _promise = SubtleCrypto.derive_bits(context.algorithm, context.key, 256)
                # The safe library rejects the promise. The process then
                # fails here, and the report has no secret.
                raise "the promise of derive_bits/3 was rejected"
              end)

            assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
            assert_receive {:crash_report, %{level: :error}}, 5_000
          end)

        assert log =~ "derive_bits"
        refute log =~ @password
      after
        CrashReport.detach(handler)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # CS-2: an RSA public key with no limit of size
  # ---------------------------------------------------------------------------

  describe "CS-2: the import of an RSA key with a modulus of more than 16384 bits" do
    # A modulus of 32768 bits: 4 KiB. The cost of a verification grows as
    # the square of the size of the modulus, because `:crypto` converts the
    # integer to bytes one byte at a time. BoringSSL (Chrome) refuses a
    # modulus of more than 16384 bits at the import.
    @modulus (1 <<< 32_767) + 1
    @rsa %{name: "RSASSA-PKCS1-v1_5", hash: "SHA-256"}

    defp refused?({:rejected, %Web.DOMException{name: name}}),
      do: name in ["DataError", "NotSupportedError"]

    defp refused?(_outcome), do: false

    test "a JSON Web Key is refused" do
      jwk = %{kty: "RSA", n: base64url(@modulus), e: "AQAB"}
      outcome = settle(SubtleCrypto.import_key("jwk", jwk, @rsa, true, ["verify"]))

      assert refused?(outcome),
             "The import gave #{inspect(outcome, limit: 5)}: a key of 32768 bits."
    end

    test "a SubjectPublicKeyInfo is refused" do
      key = DER.sequence_of([DER.encode_integer(@modulus), DER.encode_integer(65_537)])
      spki = DER.encode_spki({1, 2, 840, 113_549, 1, 1, 1}, DER.encode_null(), key)
      outcome = settle(SubtleCrypto.import_key("spki", spki, @rsa, true, ["verify"]))

      assert refused?(outcome),
             "The import gave #{inspect(outcome, limit: 5)}: a key of 32768 bits."
    end
  end

  # ---------------------------------------------------------------------------
  # CS-3: the cost of a long object identifier in DER
  # ---------------------------------------------------------------------------

  describe "CS-3: an import of a key with a long object identifier" do
    # One arc of the object identifier has 256 KiB. A parse with a linear
    # cost takes some milliseconds. The reader of the library shifts a big
    # integer for each byte of the arc: the cost grows as the square of the
    # size, and this import takes some seconds.
    test "refuses the key in less than one second" do
      oid = :binary.copy(<<0xFF>>, 262_144) <> <<0x01>>
      algorithm = DER.sequence_of([DER.element(0x06, oid)])
      spki = DER.sequence_of([algorithm, DER.encode_bit_string(:binary.copy(<<1>>, 32))])

      task =
        Task.async(fn ->
          settle(SubtleCrypto.import_key("spki", spki, "Ed25519", true, ["verify"]))
        end)

      result = Task.yield(task, 1_000) || Task.shutdown(task, :brutal_kill)

      assert {:ok, {:rejected, %Web.DOMException{name: "DataError"}}} = result
    end
  end

  # ---------------------------------------------------------------------------
  # CS-4: the password of a URL in the Inspect output
  # ---------------------------------------------------------------------------

  describe "CS-4: the Inspect output of a URL and of a WebSocket handle" do
    @url_password "url-s3cret-pw"

    # A process of the application keeps the handle in its state. A crash
    # of the process logs the state.
    defmodule Holder do
      @moduledoc false
      use GenServer

      @impl true
      def init(state), do: {:ok, state}

      @impl true
      def handle_call(:crash, _from, _state), do: raise("the holder fails")
    end

    test "the inspect of a Web.URL shows no password" do
      url = Web.URL.new("https://user:#{@url_password}@example.com/")
      refute inspect(url) =~ @url_password
    end

    test "the inspect of a Web.WebSocket and of a Web.WebSocketStream shows no password" do
      socket = Web.WebSocket.new("ws://user:#{@url_password}@127.0.0.1:1/")
      stream = Web.WebSocketStream.new("ws://user:#{@url_password}@127.0.0.1:1/stream")

      on_exit(fn ->
        Web.WebSocket.close(socket)
        Web.WebSocketStream.close(stream)
      end)

      refute inspect(socket) =~ @url_password
      refute inspect(stream) =~ @url_password
    end

    test "the crash report of a process that holds a URL has no password" do
      url = Web.URL.new("https://user:#{@url_password}@example.com/")
      {:ok, pid} = GenServer.start(Holder, %{url: url})
      ref = Process.monitor(pid)

      log =
        capture_log(fn ->
          catch_exit(GenServer.call(pid, :crash))
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
        end)

      assert log =~ "the holder fails"
      refute log =~ @url_password
    end
  end

  # ---------------------------------------------------------------------------
  # CS-5: secrets in the message of an error
  # ---------------------------------------------------------------------------

  describe "CS-5: the message of an error for a value that is not valid" do
    @token "hdr-s3cret-token"
    @user_password "input-s3cret-pw"

    test "a value of the field Authorization with a newline does not show" do
      error =
        assert_raise Web.TypeError, fn ->
          Web.Headers.new([{"Authorization", "Bearer #{@token}\nX-Injected: 1"}])
        end

      refute error.message =~ @token
    end

    test "a URL of a different type has no password in the error of Request.new/2" do
      error =
        assert_raise Web.TypeError, fn ->
          Web.Request.new(~c"https://user:#{@user_password}@example.com/")
        end

      refute error.message =~ @user_password
    end

    test "a URL of a different type has no password in the error of Response.redirect/2" do
      error =
        assert_raise Web.TypeError, fn ->
          Web.Response.redirect(~c"https://user:#{@user_password}@example.com/")
        end

      refute error.message =~ @user_password
    end
  end

  # The reductions of a new process that starts with a large heap. The
  # process does few garbage collections, thus the count shows the copies
  # of a list (`++`), which `Web.Test.Cost.reductions/1` does not show well.
  defp reductions_with_heap(fun) do
    parent = self()
    tag = make_ref()

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          {:reductions, before} = Process.info(self(), :reductions)
          _result = fun.()
          {:reductions, later} = Process.info(self(), :reductions)
          send(parent, {tag, later - before})
        end,
        [:monitor, min_heap_size: 1_000_000]
      )

    receive do
      {^tag, count} ->
        Process.demonitor(monitor, [:flush])
        count

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        exit(reason)
    end
  end

  # ---------------------------------------------------------------------------
  # BR-8: the lock manager
  # ---------------------------------------------------------------------------

  # The steps of the lock manager for `count` requests of one name: the
  # first request gets the lock and holds it, and the others wait.
  defp enqueue(count) do
    test = self()

    requests =
      for index <- 1..count do
        %{
          ref: make_ref(),
          name: "audit",
          mode: "exclusive",
          if_available: false,
          steal: false,
          signal: nil,
          subscriptions: [],
          callback: fn _lock ->
            send(test, {:holder, self()})

            receive do
              :release -> :ok
            end
          end,
          owner: test,
          group_leader: Process.group_leader(),
          loop: nil,
          client: test,
          snapshot: Snapshot.new(),
          resolve: fn _value -> :ok end,
          reject: fn _reason -> :ok end,
          pid: nil,
          monitor: nil,
          seq: index
        }
      end

    {:ok, state, {:continue, :fence}} = Manager.init(nil)

    cost =
      reductions_with_heap(fn ->
        Enum.reduce(requests, state, fn request, state ->
          {:noreply, state} = Manager.handle_info({:request, request}, state)
          state
        end)
      end)

    assert_receive {:holder, holder}
    Process.exit(holder, :kill)
    cost
  end

  # BR-8 (medium). The lock manager is one process for the node. It adds a
  # request to the end of its queue with `++`, and an abort or the stop of
  # a client reads all the queues. With 20,000 requests of one name that
  # wait, the lock manager worked 1.4 s, and each lock of the node waited.
  test "BR-8: the lock manager adds a request to a long queue in constant time" do
    small_cost = enqueue(10_000)
    large_cost = enqueue(20_000)

    assert large_cost < 2.5 * small_cost,
           "10,000 requests cost #{small_cost} reductions, 20,000 cost #{large_cost}"
  end

  # The reductions of the steps `measure` of the lock manager, after the
  # steps `prepare`, in a new process with a large heap. The callback
  # processes of the locks stop with that process.
  defp manager_cost(prepare, measure) do
    parent = self()
    tag = make_ref()

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          {:ok, state, {:continue, :fence}} = Manager.init(nil)
          {state, data} = prepare.(state, self())
          {:reductions, before} = Process.info(self(), :reductions)
          _state = measure.(state, data)
          {:reductions, later} = Process.info(self(), :reductions)
          send(parent, {tag, later - before})
        end,
        [:monitor, min_heap_size: 1_000_000]
      )

    receive do
      {^tag, count} ->
        assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
        count

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        exit(reason)
    end
  end

  # `count` shared locks of one name, which the lock manager grants at once.
  defp grant_shared(state, owner, count) do
    requests = for _index <- 1..count, do: LockRequest.new("shared", owner, mode: "shared")

    {Enum.reduce(requests, state, &LockRequest.handle(&2, {:request, &1})),
     Enum.map(requests, & &1.ref)}
  end

  # BR-8: a grant of a shared lock read all the held locks of its name, for
  # an exclusive lock, and a release found its lock in that list. Thus `k`
  # grants and `k` releases cost time that grows as the square of `k`:
  # 2,000 releases cost 4 times the work of 1,000.
  test "BR-8: the grants and the releases of many shared locks cost linear time" do
    grants = fn count ->
      manager_cost(fn state, owner -> {state, owner} end, &grant_shared(&1, &2, count))
    end

    releases = fn count ->
      manager_cost(&grant_shared(&1, &2, count), fn state, refs ->
        Enum.reduce(refs, state, &LockRequest.handle(&2, {:release, &1, {:fulfilled, :ok}}))
      end)
    end

    for {name, cost} <- [grants: grants, releases: releases] do
      small_cost = cost.(1_000)
      large_cost = cost.(2_000)

      assert large_cost < 2.5 * small_cost,
             "the #{name} of 1,000 shared locks cost #{small_cost} reductions, " <>
               "of 2,000 #{large_cost}"
    end
  end

  # The locks of other clients: `count` shared locks of the name "busy",
  # and `count` exclusive requests that wait for them. Then `own` requests
  # of the client `client` that wait for a held lock of the name "mine",
  # each with its own signal.
  defp crowd(state, owner, count, client, own) do
    state =
      Enum.reduce(1..count, state, fn _index, state ->
        request = LockRequest.new("busy", owner, client: spawn_client(), mode: "shared")
        LockRequest.handle(state, {:request, request})
      end)

    state =
      Enum.reduce(1..count, state, fn _index, state ->
        LockRequest.handle(
          state,
          {:request, LockRequest.new("busy", owner, client: spawn_client())}
        )
      end)

    state = LockRequest.handle(state, {:request, LockRequest.new("mine", owner, [])})
    controllers = for _index <- 1..own, do: Web.AbortController.new()

    state =
      Enum.reduce(controllers, state, fn controller, state ->
        options = [client: client, signal: controller.signal]
        LockRequest.handle(state, {:request, LockRequest.new("mine", owner, options)})
      end)

    assert map_size(state.signals) == own
    {state, controllers}
  end

  # A client process that waits until its owner stops.
  defp spawn_client do
    owner = self()

    spawn(fn ->
      monitor = Process.monitor(owner)

      receive do
        {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
      end
    end)
  end

  # BR-8: an abort read all the queues of the node, and the stop of a client
  # read all the queues and all the held locks. Thus their cost grew with
  # the locks of the other clients: 100 aborts cost 1.9 times the work with
  # 2,000 other locks than with 1,000.
  test "BR-8: an abort and the stop of a client cost the same with many other locks" do
    aborts = fn count ->
      manager_cost(
        fn state, owner ->
          {state, controllers} = crowd(state, owner, count, owner, 100)
          # The lock manager uses an abort message only for a signal that
          # aborted.
          Enum.each(controllers, &Web.AbortController.abort(&1, :stop))
          {state, Enum.map(controllers, & &1.signal)}
        end,
        fn state, signals ->
          state = Enum.reduce(signals, state, &LockRequest.handle(&2, {:abort, &1.ref, :stop}))
          assert Map.keys(state.queues) == ["busy"]
          state
        end
      )
    end

    stop = fn count ->
      manager_cost(
        fn state, owner ->
          client = spawn_client()
          {state, _signals} = crowd(state, owner, count, client, 10)
          {state, client}
        end,
        fn state, client ->
          {monitor, _requests} = Map.fetch!(state.clients, client)
          state = LockRequest.handle(state, {:DOWN, monitor, :process, client, :killed})
          assert Map.keys(state.queues) == ["busy"]
          state
        end
      )
    end

    for {name, cost} <- [aborts: aborts, stop: stop] do
      small_cost = cost.(1_000)
      large_cost = cost.(2_000)

      assert large_cost < 1.5 * small_cost,
             "the #{name} with 1,000 other locks cost #{small_cost} reductions, " <>
               "with 2,000 #{large_cost}"
    end
  end

  # ---------------------------------------------------------------------------
  # BR-11: the blob URL store
  # ---------------------------------------------------------------------------

  # The work of the blob URL store for the stop of `count` processes that
  # each made one blob URL.
  defp store_cost_of_stops(count) do
    store = Process.whereis(Web.Internal.BlobURLStore)
    blob = Web.Blob.new(["x"])
    {:reductions, before} = Process.info(store, :reductions)

    for _index <- 1..count do
      {pid, monitor} = spawn_monitor(fn -> Web.URL.create_object_url(blob) end)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
      await_forgotten(store, pid)
    end

    {:reductions, later} = Process.info(store, :reductions)
    later - before
  end

  # The store removed the entries of a process that stopped.
  defp await_forgotten(store, pid) do
    if Map.has_key?(:sys.get_state(store).monitors, pid), do: await_forgotten(store, pid)
  end

  # BR-11 (low). At the stop of a process with a blob URL, the store
  # removes its entries with `:ets.match_delete/2`, which reads all the
  # table. Thus each stop costs work for each entry of all the processes.
  test "BR-11: the stop of a process with a blob URL costs the same with many other entries" do
    blob = Web.Blob.new(["x"])
    base_cost = store_cost_of_stops(100)
    test = self()

    holder =
      spawn_link(fn ->
        for _index <- 1..20_000, do: Web.URL.create_object_url(blob)
        send(test, :created)

        receive do
          :stop -> :ok
        end
      end)

    assert_receive :created, 10_000
    crowded_cost = store_cost_of_stops(100)

    monitor = Process.monitor(holder)
    send(holder, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^holder, :normal}
    await_forgotten(Process.whereis(Web.Internal.BlobURLStore), holder)

    assert crowded_cost < 10 * base_cost,
           "100 stops cost #{base_cost} reductions of the store, and #{crowded_cost} " <>
             "with 20,000 other entries"
  end
end
