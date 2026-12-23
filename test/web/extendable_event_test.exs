defmodule Web.ExtendableEventTest do
  # `Web.ExtendableEvent`, and the lifetime of the work of a handler: see
  # `Web.Internal.PlugExchange` and `tla/ServerExchange.tla`.
  #
  # The conn of `Plug.Test` runs in the test process, or in a process of
  # `call_async/1`: that process is the process of the conn.
  #
  # The tests set the linger time for the application: a signal stays for
  # that time after its owner. Thus they cannot run at the same time as
  # other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties
  use Web

  import ExUnit.CaptureLog

  alias Web.Test.BanditServer
  alias Web.Test.PlugAdapter
  alias Web.Test.Processes
  alias Web.Test.ReportForwarder

  doctest Web.ExtendableEvent

  # Each request has its function in the header `x-fun`.
  defmodule Handler do
    use Web

    @impl Web
    def fetch(request, event) do
      fun =
        request.headers
        |> Headers.get("x-fun")
        |> Base.decode64!()
        |> :erlang.binary_to_term()

      fun.(request, event)
    end
  end

  setup do
    previous = Application.fetch_env(:web, :linger)
    Application.put_env(:web, :linger, 20)

    on_exit(fn ->
      case previous do
        {:ok, linger} -> Application.put_env(:web, :linger, linger)
        :error -> Application.delete_env(:web, :linger)
      end
    end)

    id = ReportForwarder.attach(self())
    on_exit(fn -> ReportForwarder.detach(id) end)
    %{tracked: Processes.track()}
  end

  defp conn(fun, options \\ []) do
    {body, options} = Keyword.pop(options, :body)
    method = if body, do: :post, else: :get

    method
    |> Plug.Test.conn("/", body)
    |> Plug.Conn.put_req_header("x-fun", encode(fun))
    |> put_length(body)
    |> PlugAdapter.conn(options)
  end

  # With the length, the plug does not read the conn to know if it has a
  # body.
  defp put_length(conn, nil), do: conn

  defp put_length(conn, body),
    do: Plug.Conn.put_req_header(conn, "content-length", Integer.to_string(byte_size(body)))

  defp encode(fun), do: fun |> :erlang.term_to_binary() |> Base.encode64()

  defp call(conn), do: Web.call(conn, Web.init(Handler))

  # Runs the exchange in a new process. The test gets `{:called, pid,
  # result}`.
  defp call_async(conn) do
    test = self()

    spawn(fn ->
      result =
        try do
          {:ok, call(conn)}
        rescue
          exception -> {:raised, exception}
        end

      send(test, {:called, self(), result})
    end)
  end

  # A promise that waits for a function of the test process, and settles
  # with its result. The test process gets `{:work, name, pid}`.
  defp work(test, name) do
    Promise.new(fn resolve, reject ->
      send(test, {:work, name, self()})

      receive do
        {:do, fun} -> fun.(resolve, reject)
      end
    end)
  end

  defp finish(name, fun \\ fn resolve, _reject -> resolve.(:done) end) do
    assert_receive {:work, ^name, pid}
    send(pid, {:do, fun})
    pid
  end

  # Stops the process of the conn, and then settles the promise of the
  # handler.
  defp finish_after_stop(c, name) do
    ref = Process.monitor(c)
    assert_receive {:work, ^name, pid}
    Process.exit(c, :kill)
    assert_receive {:DOWN, ^ref, :process, ^c, :killed}
    send(pid, {:do, fn resolve, _reject -> resolve.(nil) end})
  end

  defp inactive?(event) do
    ExtendableEvent.wait_until(event, Promise.resolve(1))
    false
  rescue
    error in DOMException -> error.name == "InvalidStateError"
  end

  # The report of a rejection with `reason`.
  defp reported?(reason) do
    receive do
      {:report, %PromiseRejectionEvent{reason: ^reason}, _metadata} -> true
    after
      0 -> false
    end
  end

  describe "the event" do
    test "of the constructor has the options of EventInit, and is not trusted" do
      event = ExtendableEvent.new(:activate, cancelable: true, bubbles: true, composed: true)
      assert %ExtendableEvent{type: "activate", cancelable: true, bubbles: true} = event
      assert {event.composed, event.is_trusted} == {true, false}
      Event.prevent_default(event)
      assert Event.default_prevented?(event)
      assert inactive?(event)
    end

    test "with a changed is_trusted has no keeper" do
      assert inactive?(%{ExtendableEvent.new("fetch") | is_trusted: true})
    end

    test "of a handler has the SocketInfo, and the functions of Event accept it",
         %{tracked: tracked} do
      test = self()

      call(
        conn(fn _request, event ->
          send(test, {:event, event})
          Response.new("")
        end)
      )

      assert_received {:event, event}
      assert %ExtendableEvent{type: "fetch", is_trusted: true, alpn: nil} = event
      assert event.remote_address == "127.0.0.1:111317"
      assert event.local_address == "127.0.0.1:111318"
      assert Event.event_phase(event) == Event.none()
      refute inspect(event) =~ "keeper"
      Processes.assert_stopped(tracked)
    end
  end

  describe "a promise of wait_until/2" do
    test "continues after the response, and the processes stop after it", %{tracked: tracked} do
      test = self()

      fun = fn _request, event ->
        send(test, {:handler, self(), event})
        assert ExtendableEvent.wait_until(event, work(test, :first)) == :ok
        Response.new("sent")
      end

      assert call(conn(fun)).resp_body == "sent"
      assert_received {:handler, handler, event}
      assert Process.alive?(handler)
      refute inactive?(event)

      finish(:first, fn resolve, _reject ->
        send(test, :worked)
        resolve.(:done)
      end)

      assert_receive :worked
      Processes.assert_stopped(tracked)
      assert inactive?(event)
    end

    test "continues when the client is gone", %{tracked: tracked} do
      test = self()

      fun = fn request, event ->
        send(test, {:signal, request.signal})
        ExtendableEvent.wait_until(event, work(test, :first))
        Promise.then(work(test, :response), fn _value -> Response.new("late") end)
      end

      c = call_async(conn(fun))
      assert_receive {:work, :first, pid}
      assert_receive {:signal, signal}
      monitor = Process.monitor(c)
      Process.exit(c, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^c, :killed}
      await_abort(signal)
      assert Process.alive?(pid)
      send(pid, {:do, fn resolve, _reject -> resolve.(send(test, :worked)) end})
      assert_receive :worked
      finish(:response)
      Processes.assert_stopped(tracked)
    end

    test "continues after a failure of the handler", %{tracked: tracked} do
      test = self()

      fun = fn _request, event ->
        ExtendableEvent.wait_until(event, work(test, :first))
        raise "handler"
      end

      assert_raise Plug.Conn.WrapperError, ~r/handler/, fn -> call(conn(fun)) end
      finish(:first, fn resolve, _reject -> resolve.(send(test, :worked)) end)
      assert_receive :worked
      Processes.assert_stopped(tracked)
    end

    test "continues while the process of the conn does the next request", %{tracked: tracked} do
      test = self()

      fun = fn _request, event ->
        ExtendableEvent.wait_until(event, work(test, :first))
        Response.new("first")
      end

      assert call(conn(fun)).resp_body == "first"
      assert call(conn(fn _request, _event -> Response.new("second") end)).resp_body == "second"
      finish(:first)
      Processes.assert_stopped(tracked)
      refute_received {:web_promise, _ref, _settled}
    end

    test "can add a promise after the response", %{tracked: tracked} do
      test = self()

      fun = fn _request, event ->
        first =
          Promise.then(work(test, :first), fn _value ->
            ExtendableEvent.wait_until(event, work(test, :second))
          end)

        ExtendableEvent.wait_until(event, first)
        Response.new("sent")
      end

      assert call(conn(fun)).resp_body == "sent"
      finish(:first)
      finish(:second, fn resolve, _reject -> resolve.(send(test, :worked)) end)
      assert_receive :worked
      Processes.assert_stopped(tracked)
    end

    test "that settled before the call, and a value, do not keep the event", %{tracked: tracked} do
      fun = fn _request, event ->
        fulfilled = Promise.new(fn resolve, _reject -> resolve.(1) end)
        assert await(fulfilled) == 1

        for value <- [fulfilled, Promise.resolve(1), Promise.reject(:no), :value, nil],
            do: assert(ExtendableEvent.wait_until(event, value) == :ok)

        Response.new("sent")
      end

      assert call(conn(fun)).resp_body == "sent"
      Processes.assert_stopped(tracked)
    end

    test "that stops with its owner does not keep the event", %{tracked: tracked} do
      test = self()

      fun = fn _request, event ->
        owner =
          spawn(fn ->
            ExtendableEvent.wait_until(event, work(test, :first))
            send(test, :added)

            receive do
              :stop -> :ok
            end
          end)

        send(test, {:owner, owner})

        receive do
          :respond -> Response.new("sent")
        end
      end

      c = call_async(conn(fun))
      assert_receive :added
      assert_receive {:owner, owner}
      send(owner, :stop)
      for pid <- Processes.list(tracked), pid not in [c, owner], do: send(pid, :respond)
      assert_receive {:called, ^c, {:ok, %Plug.Conn{resp_body: "sent"}}}
      Processes.assert_stopped(tracked)
    end

    test "of a fetch keeps the event until its response comes", %{tracked: tracked} do
      test = self()

      {:ok, server} =
        BanditServer.start_link(
          scheme: :http,
          port: 0,
          startup_log: false,
          plug: fn conn, _options ->
            if conn.request_path == "/wait" do
              send(test, {:served, self()})

              receive do
                :respond -> :ok
              end
            end

            Plug.Conn.send_resp(conn, 200, "ok")
          end
        )

      {:ok, {_address, port}} = ThousandIsland.listener_info(server)

      fun = fn _request, event ->
        send(test, {:handler, self()})
        ExtendableEvent.wait_until(event, fetch("http://localhost:#{port}/wait"))
        Response.new("sent")
      end

      assert call(conn(fun)).resp_body == "sent"
      assert_received {:handler, handler}
      monitor = Process.monitor(handler)
      assert_receive {:served, served}, 5_000
      assert Process.alive?(handler)
      send(served, :respond)
      assert_receive {:DOWN, ^monitor, :process, ^handler, :normal}, 5_000

      # A fetch that settled before the call.
      fun = fn _request, event ->
        promise = fetch("http://localhost:#{port}/")
        assert await(promise).status == 200
        assert ExtendableEvent.wait_until(event, promise) == :ok
        Response.new("sent")
      end

      assert call(conn(fun)).resp_body == "sent"
      Supervisor.stop(server)
      Processes.assert_stopped(tracked)
    end
  end

  describe "a rejection of a promise of wait_until/2" do
    test "that no code handled has its report, and does not change the response" do
      test = self()
      reason = {:rejected, make_ref()}

      fun = fn _request, event ->
        ExtendableEvent.wait_until(event, work(test, :first))
        Response.new("sent")
      end

      log =
        capture_log(fn ->
          tracked = Processes.track()
          assert call(conn(fun)).resp_body == "sent"
          finish(:first, fn _resolve, reject -> reject.(reason) end)
          Processes.assert_stopped(tracked)
        end)

      assert log =~ "A promise rejected, and no code handled the rejection"
      assert reported?(reason)
    end

    test "that code handled has no report", %{tracked: tracked} do
      test = self()
      reason = {:rejected, make_ref()}

      fun = fn _request, event ->
        promise = work(test, :first)
        ExtendableEvent.wait_until(event, promise)
        ExtendableEvent.wait_until(event, Promise.catch(promise, &send(test, {:caught, &1})))
        Response.new("sent")
      end

      assert call(conn(fun)).resp_body == "sent"
      finish(:first, fn _resolve, reject -> reject.(reason) end)
      assert_receive {:caught, ^reason}
      Processes.assert_stopped(tracked)
      refute reported?(reason)
    end
  end

  describe "an abort listener of the handler" do
    test "runs when the client goes away, and can add a promise", %{tracked: tracked} do
      test = self()

      fun = fn request, event ->
        EventTarget.add_event_listener(request.signal, "abort", fn _event ->
          send(test, {:listener, self()})

          receive do
            :add -> ExtendableEvent.wait_until(event, work(test, :first))
          end
        end)

        work(test, :response)
      end

      c = call_async(conn(fun))
      finish_after_stop(c, :response)
      assert_receive {:listener, listener}
      send(listener, :add)
      finish(:first, fn resolve, _reject -> resolve.(send(test, :worked)) end)
      assert_receive :worked
      Processes.assert_stopped(tracked)
    end
  end

  describe "a read of the body of the request by a promise of wait_until/2" do
    # The outcome of the read goes to the test process.
    defp read(test, request) do
      Promise.new(fn resolve, _reject ->
        text = Request.text(request)
        resolve.(send(test, {:read, Promise.wait(text)}))
      end)
    end

    test "gives the body during the exchange", %{tracked: tracked} do
      test = self()

      fun = fn request, event ->
        promise = read(test, request)
        ExtendableEvent.wait_until(event, promise)
        await(promise)
        Response.new("sent")
      end

      assert call(conn(fun, body: "abc")).resp_body == "sent"
      assert_received {:read, {:fulfilled, "abc"}}
      Processes.assert_stopped(tracked)
    end

    test "fails after the exchange, and does not wait", %{tracked: tracked} do
      test = self()

      fun = fn request, event ->
        ExtendableEvent.wait_until(
          event,
          Promise.then(work(test, :first), fn _value -> read(test, request) end)
        )

        Response.new("sent")
      end

      assert call(conn(fun, body: "abc")).resp_body == "sent"
      finish(:first)
      assert_receive {:read, {:rejected, %TypeError{message: message}}}
      assert message == "The body of the request is not complete: :closed"
      Processes.assert_stopped(tracked)
    end

    test "that waits at the stop of the process of the conn fails", %{tracked: tracked} do
      test = self()

      fun = fn request, event ->
        ExtendableEvent.wait_until(event, read(test, request))
        work(test, :response)
      end

      # The process of the conn stops during the read.
      c = call_async(conn(fun, body: "abc", reads: [:pause]))
      assert_receive {PlugAdapter, :paused, ^c}
      finish_after_stop(c, :response)
      assert_receive {:read, {:rejected, %TypeError{}}}
      Processes.assert_stopped(tracked)
    end
  end

  describe "the stop of a process" do
    defp waiting(test) do
      fn _request, event ->
        send(test, {:handler, self(), event})
        ExtendableEvent.wait_until(event, work(test, :first))
        Response.new("sent")
      end
    end

    test "of the handler process stops the promises, and the event is not active",
         %{tracked: tracked} do
      assert call(conn(waiting(self()))).resp_body == "sent"
      assert_received {:handler, handler, event}
      Process.exit(handler, :kill)
      Processes.assert_stopped(tracked)
      assert inactive?(event)
    end

    test "of the handler process during an abort listener: the listener gets a refusal",
         %{tracked: tracked} do
      test = self()

      fun = fn request, event ->
        send(test, {:handler, self()})

        receive do
          {:signal_to, observer} -> send(observer, {:signal, request.signal, event})
        end

        Promise.new(fn _resolve, _reject -> :ok end)
      end

      # The process of the listener is not the handler process: the listener
      # stays when the handler process stops.
      observer =
        spawn(fn ->
          receive do
            {:signal, signal, event} ->
              EventTarget.add_event_listener(signal, "abort", fn _event ->
                send(test, {:listener, self()})

                receive do
                  :add -> send(test, {:inactive, inactive?(event)})
                end
              end)

              send(test, :ready)

              receive do
                :stop -> :ok
              end
          end
        end)

      c = call_async(conn(fun))
      assert_receive {:handler, handler}
      send(handler, {:signal_to, observer})
      assert_receive :ready
      Process.exit(c, :kill)
      assert_receive {:listener, listener}
      monitor = Process.monitor(handler)
      Process.exit(handler, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^handler, :killed}
      send(listener, :add)
      assert_receive {:inactive, true}
      send(observer, :stop)
      Processes.assert_stopped(tracked)
    end

    test "of the watcher stops the handler process", %{tracked: tracked} do
      assert call(conn(waiting(self()))).resp_body == "sent"
      assert_received {:handler, handler, %ExtendableEvent{keeper: {watcher, _tag}} = event}
      assert_receive {:work, :first, _pid}
      assert Process.alive?(handler)
      Process.exit(watcher, :kill)
      Processes.assert_stopped(tracked)
      assert inactive?(event)
    end
  end

  describe "the property" do
    # The end of the exchange, and the promises: the outcome of each one,
    # and if the code of the promise adds one more promise.
    defp event_case do
      gen all(
            exchange <- member_of([:bytes, :stream, :next, :raise, :gone]),
            works <-
              list_of(tuple({member_of([:fulfil, :reject, :raise, :handled]), boolean()}),
                max_length: 4
              ),
            order <- member_of([:in_order, :reverse]),
            late <- member_of([:first, :last])
          ) do
        {exchange, works, order, late}
      end
    end

    defp settle_fun(test, event, name, outcome, more?, reason) do
      fn resolve, reject ->
        if more?, do: ExtendableEvent.wait_until(event, work(test, {:more, name}))

        case outcome do
          :fulfil -> resolve.(:done)
          :raise -> raise reason
          _reject -> reject.(reason)
        end
      end
    end

    defp respond(exchange, run, test) do
      case exchange do
        :bytes ->
          Response.new("bytes")

        :stream ->
          Response.new(
            ReadableStream.new(%{
              start: fn controller ->
                ReadableStreamDefaultController.enqueue(controller, "stream")
                ReadableStreamDefaultController.close(controller)
              end
            })
          )

        :next ->
          nil

        :raise ->
          raise "handler"

        # A late response, with a stream body.
        :gone ->
          source = %{cancel: fn _reason -> send(test, {:canceled, run}) end}

          Promise.then(work(test, {run, :late}), fn _value ->
            Response.new(ReadableStream.new(source))
          end)
      end
    end

    # The promise of the handler keeps the event, and the plug cancels the
    # body of its response.
    defp finish_late(run, handler, event) do
      assert Process.alive?(handler)
      refute inactive?(event)
      finish({run, :late})
      assert_receive {:canceled, ^run}
    end

    property "the event is active until the last promise settles, and each unhandled " <>
               "rejection has one report" do
      test = self()

      check all({exchange, works, order, late} <- event_case(), max_runs: 60) do
        run = make_ref()
        works = Enum.with_index(works)

        fun = fn _request, event ->
          send(test, {:event, run, self(), event})

          for {{outcome, _more?}, index} <- works do
            promise = work(test, {run, index})
            ExtendableEvent.wait_until(event, promise)
            if outcome == :handled, do: Promise.catch(promise, fn _reason -> :ok end)
          end

          respond(exchange, run, test)
        end

        # The process of the capture starts first: it is not a process of the
        # exchange.
        capture_log(fn ->
          tracked = Processes.track()
          c = call_async(conn(fun))
          assert_receive {:event, ^run, handler, event}

          if exchange == :gone do
            ref = Process.monitor(c)
            Process.exit(c, :kill)
            assert_receive {:DOWN, ^ref, :process, ^c, :killed}
          else
            assert_receive {:called, ^c, result}
            assert outcome(result) == exchange
          end

          works = if order == :reverse, do: Enum.reverse(works), else: works
          if {exchange, late} == {:gone, :first}, do: finish_late(run, handler, event)

          for {{outcome, more?}, index} <- works do
            assert Process.alive?(handler)
            refute inactive?(event)
            reason = RuntimeError.exception(inspect({run, index}))
            name = {run, index}
            finish(name, settle_fun(test, event, name, outcome, more?, reason))
            if more?, do: finish({:more, name})
          end

          if {exchange, late} == {:gone, :last}, do: finish_late(run, handler, event)
          Processes.assert_stopped(tracked)
          assert inactive?(event)
        end)

        for {{outcome, _more?}, index} <- works do
          reason = RuntimeError.exception(inspect({run, index}))
          assert reported?(reason) == outcome in [:reject, :raise]
          refute reported?(reason)
        end
      end
    end

    defp outcome({:ok, %Plug.Conn{resp_body: "bytes"}}), do: :bytes
    defp outcome({:ok, %Plug.Conn{resp_body: "stream"}}), do: :stream
    defp outcome({:ok, %Plug.Conn{state: :unset, halted: false}}), do: :next
    defp outcome({:raised, %Plug.Conn.WrapperError{}}), do: :raise
  end

  defp await_abort(signal) do
    test = self()
    ref = make_ref()
    EventTarget.add_event_listener(signal, "abort", fn _event -> send(test, ref) end)
    if AbortSignal.aborted?(signal), do: send(test, ref)
    assert_receive ^ref
  end
end
