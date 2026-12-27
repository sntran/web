defmodule Web.Platform.TestTest do
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  alias Web.Platform.Test, as: PlatformTest

  defmodule ScriptedHTTPServer do
    def start_link(scripts, opts \\ []) do
      parent = self()
      observer = Keyword.get(opts, :observer, parent)

      {:ok, pid} =
        Task.start_link(fn ->
          {:ok, listen_socket} =
            :gen_tcp.listen(0, [
              :binary,
              packet: :raw,
              active: false,
              reuseaddr: true,
              ip: {127, 0, 0, 1}
            ])

          {:ok, port} = :inet.port(listen_socket)
          send(parent, {:port, port})

          Enum.each(List.wrap(scripts), fn script ->
            {:ok, socket} = :gen_tcp.accept(listen_socket)
            handle_client(socket, script, observer)
          end)

          :gen_tcp.close(listen_socket)
        end)

      port =
        receive do
          {:port, port} -> port
        after
          1_000 -> raise "ScriptedHTTPServer failed to start"
        end

      %{pid: pid, port: port}
    end

    defp handle_client(socket, script, observer) do
      case script do
        :close ->
          :gen_tcp.close(socket)

        _ ->
          {:ok, request} = :gen_tcp.recv(socket, 0, 1_000)
          send(observer, {:scripted_http_request, request_path(request)})
          serve_script(socket, script)
      end
    end

    # The server keeps the request until the process `gate` releases it,
    # thus the requests of the test run at the same time. The tracker counts
    # the requests that the servers keep. The count goes down before the
    # response, thus before the fetch can end and the next fetch can start.
    defp serve_script(socket, {:gated_response, tracker, gate, status, headers, body}) do
      Agent.update(tracker, fn %{current: current, max: max} = state ->
        next = current + 1
        %{state | current: next, max: Kernel.max(max, next)}
      end)

      send(gate, {:held, self()})

      receive do
        :release -> :ok
      end

      Agent.update(tracker, fn %{current: current} = state -> %{state | current: current - 1} end)
      send_response(socket, status, headers, body)
      :gen_tcp.close(socket)
    end

    defp serve_script(socket, {:response, status, headers, body}) do
      send_response(socket, status, headers, body)
      :gen_tcp.close(socket)
    end

    # A slow server.
    defp serve_script(socket, {:response, status, headers, body, delay_ms}) do
      Process.sleep(delay_ms)
      send_response(socket, status, headers, body)
      :gen_tcp.close(socket)
    end

    defp serve_script(
           socket,
           {:partial_response, status, headers, partial_body, total_length, delay_ms}
         ) do
      send_partial_response(socket, status, headers, partial_body, total_length)
      # The rest of the body does not come during this time: the body stalls.
      Process.sleep(delay_ms)
      :gen_tcp.close(socket)
    end

    defp send_response(socket, status, headers, body) do
      body = IO.iodata_to_binary(body)

      headers =
        [{"content-length", byte_size(body)} | headers]
        |> Enum.map_join(fn {name, value} -> "#{name}: #{value}\r\n" end)

      response =
        [
          "HTTP/1.1 ",
          Integer.to_string(status),
          " ",
          status_text(status),
          "\r\n",
          headers,
          "\r\n",
          body
        ]
        |> IO.iodata_to_binary()

      case :gen_tcp.send(socket, response) do
        :ok -> :ok
        {:error, :closed} -> :ok
      end
    end

    defp send_partial_response(socket, status, headers, partial_body, total_length) do
      partial_body = IO.iodata_to_binary(partial_body)

      headers =
        [{"content-length", total_length} | headers]
        |> Enum.map_join(fn {name, value} -> "#{name}: #{value}\r\n" end)

      response =
        [
          "HTTP/1.1 ",
          Integer.to_string(status),
          " ",
          status_text(status),
          "\r\n",
          headers,
          "\r\n",
          partial_body
        ]
        |> IO.iodata_to_binary()

      case :gen_tcp.send(socket, response) do
        :ok -> :ok
        {:error, :closed} -> :ok
      end
    end

    defp request_path(request) do
      request
      |> String.split("\r\n", parts: 2)
      |> hd()
      |> String.split(" ", parts: 3)
      |> Enum.at(1)
    end

    defp status_text(200), do: "OK"
    defp status_text(429), do: "Too Many Requests"
    defp status_text(status), do: Integer.to_string(status)
  end

  test "load_json!/1 retries 429 responses with retry-after headers" do
    basename = unique_basename("rate-limited")
    path = "/#{basename}"

    server =
      ScriptedHTTPServer.start_link([
        {:response, 429, [{"retry-after", "0"}], ""},
        {:response, 200, [{"content-type", "application/json"}], ~s([{"ok":true}])}
      ])

    url = "http://127.0.0.1:#{server.port}#{path}"

    try do
      clear_cache(url)

      assert [%{"ok" => true}] == PlatformTest.load_json!(url)
      assert_receive {:scripted_http_request, ^path}, 1_000
      assert_receive {:scripted_http_request, ^path}, 1_000
    after
      clear_cache(url)
    end
  end

  test "load_json!/1 retries transient network failures" do
    basename = unique_basename("transient")
    path = "/#{basename}"

    server =
      ScriptedHTTPServer.start_link([
        :close,
        {:response, 200, [{"content-type", "application/json"}], ~s({"ok":true})}
      ])

    url = "http://127.0.0.1:#{server.port}#{path}"

    try do
      clear_cache(url)

      assert %{"ok" => true} == PlatformTest.load_json!(url)
      assert_receive {:scripted_http_request, ^path}, 1_000
    after
      clear_cache(url)
    end
  end

  test "load_json!/1 shares a global governor capped at five concurrent fetches" do
    {:ok, tracker} = Agent.start_link(fn -> %{current: 0, max: 0} end)
    test = self()

    urls =
      for index <- 1..8 do
        basename = unique_basename("governor-#{index}")

        server =
          ScriptedHTTPServer.start_link([
            {:gated_response, tracker, test, 200, [{"content-type", "application/json"}],
             ~s({"index":#{index}})}
          ])

        url = "http://127.0.0.1:#{server.port}/#{basename}"
        clear_cache(url)
        url
      end

    # A trace of the messages of the governor tells when it got the
    # requests for a token of the eight fetches.
    :ok = PlatformTest.ensure_fetch_governor()
    %{pid: governor} = :persistent_term.get({PlatformTest, :fetch_governor})
    session = :trace.session_create(:fetch_governor, self(), [])

    try do
      1 = :trace.process(session, governor, true, [:receive])

      loads =
        Task.async(fn ->
          urls
          |> Task.async_stream(&PlatformTest.load_json!/1,
            max_concurrency: 8,
            ordered: false,
            timeout: 5_000
          )
          |> Enum.map(fn {:ok, result} -> result end)
        end)

      # Five fetches get a token, and their servers keep the requests. The
      # three other fetches wait in the governor.
      await_acquires(governor, 8)
      state = :sys.get_state(governor)
      assert state.in_use == 5
      assert map_size(state.waiting) == 3
      held = for _index <- 1..5, do: assert_held()
      assert Agent.get(tracker, & &1.current) == 5

      # After its response, a fetch releases its token, and a fetch that
      # waits gets it.
      Enum.each(held, &send(&1, :release))
      for _index <- 1..3, do: send(assert_held(), :release)

      assert Enum.sort_by(Task.await(loads, 10_000), & &1["index"]) ==
               Enum.map(1..8, fn index -> %{"index" => index} end)

      assert Agent.get(tracker, & &1.max) == 5
    after
      :trace.session_destroy(session)
      Enum.each(urls, &clear_cache/1)
      Agent.stop(tracker)
    end
  end

  # Waits until the governor got `count` requests for a token.
  defp await_acquires(_governor, 0), do: :ok

  defp await_acquires(governor, count) do
    assert_receive {:trace, ^governor, :receive, {:"$gen_call", _from, {:acquire, _acquisition}}},
                   5_000

    await_acquires(governor, count - 1)
  end

  # Waits until a server keeps a request, and returns the server.
  defp assert_held do
    assert_receive {:held, server}, 5_000
    server
  end

  test "load_json!/1 fails promptly when a response body stalls after headers" do
    basename = unique_basename("stalled-body")
    path = "/#{basename}"

    server =
      ScriptedHTTPServer.start_link([
        {:partial_response, 200, [{"content-type", "application/json"}], "{", 8, 500}
      ])

    url = "http://127.0.0.1:#{server.port}#{path}"

    try do
      clear_cache(url)

      started_at = System.monotonic_time(:millisecond)

      with_wpt_options(
        [fetch_timeout_ms: 100, max_total_fetch_ms: 150, max_fetch_attempts: 1],
        fn ->
          assert %ArgumentError{} =
                   catch_exit(
                     (fn ->
                        PlatformTest.load_json!(url)
                      end).()
                   )
        end
      )

      assert elapsed_ms(started_at) < 400
      assert_receive {:scripted_http_request, ^path}, 1_000
    after
      clear_cache(url)
    end
  end

  test "load_json!/1 bounds total retry time for stalled responses" do
    basename = unique_basename("retry-budget")
    path = "/#{basename}"

    server =
      ScriptedHTTPServer.start_link([
        {:partial_response, 200, [{"content-type", "application/json"}], "{", 8, 500},
        {:partial_response, 200, [{"content-type", "application/json"}], "{", 8, 500}
      ])

    url = "http://127.0.0.1:#{server.port}#{path}"

    try do
      clear_cache(url)

      started_at = System.monotonic_time(:millisecond)

      with_wpt_options(
        [
          fetch_timeout_ms: 100,
          max_total_fetch_ms: 220,
          max_fetch_attempts: 4,
          base_backoff_ms: 10,
          max_backoff_ms: 10
        ],
        fn ->
          assert %ArgumentError{} =
                   catch_exit(
                     (fn ->
                        PlatformTest.load_json!(url)
                      end).()
                   )
        end
      )

      assert elapsed_ms(started_at) < 700
      assert_receive {:scripted_http_request, ^path}, 1_000
    after
      clear_cache(url)
    end
  end

  test "load_many!/1 parses supported structured clone JS datasets" do
    basename = "structured-clone-battery-of-tests.js"
    path = "/#{basename}"

    js = """
    check('primitive true', true, compare_primitive);
    check('primitive string, NUL', '\\u0000', compare_primitive);
    check('Date 0', new Date(0), compare_Date);
    check('RegExp empty', new RegExp(''), compare_RegExp('(?:)'));
    function func_Blob_basic() { return new Blob(['foo'], {type:'text/x-bar'}); }
    function func_Blob_empty() { return new Blob(['']); }
    function func_Blob_NUL() { return new Blob(['\\u0000']); }
    check('Blob basic', func_Blob_basic, compare_Blob);
    check('Blob empty', func_Blob_empty, compare_Blob);
    check('Blob NUL', func_Blob_NUL, compare_Blob);
    check('Array with identical property values', function() { const obj = {}; return [obj, obj]; }, compare_Array(check_identical_property_values('0', '1')));
    structuredCloneBatteryOfTests.push({ description: 'Serializing a non-serializable platform object fails', async f(runner, t) {} });
    """

    server =
      ScriptedHTTPServer.start_link([
        {:response, 200, [{"content-type", "text/javascript"}], js}
      ])

    url = "http://127.0.0.1:#{server.port}#{path}"

    try do
      clear_cache(url)

      assert [%{url: ^url, cases: cases}] = PlatformTest.load_many!([url])
      assert Enum.any?(cases, &(&1["kind"] == "primitive" and &1["value"] == true))
      assert Enum.any?(cases, &(&1["kind"] == "blob" and &1["type"] == "text/x-bar"))
      assert Enum.any?(cases, &(&1["kind"] == "shared_reference_array"))
      assert Enum.any?(cases, &(&1["kind"] == "data_clone_error"))
    after
      clear_cache(url)
    end
  end

  test "load_many!/1 parses supported structured clone transfer JS datasets" do
    basename = "structured-clone-battery-of-tests-with-transferables.js"
    path = "/#{basename}"

    js = """
    structuredCloneBatteryOfTests.push({
      description: 'ArrayBuffer',
      async f(runner) {
        const buffer = new Uint8Array([1, 2]).buffer;
        const copy = await runner.structuredClone(buffer, [buffer]);
      }
    });

    structuredCloneBatteryOfTests.push({
      description: 'Transferring a non-transferable platform object fails',
      async f(runner, t) {
        const blob = new Blob();
      }
    });
    """

    server =
      ScriptedHTTPServer.start_link([
        {:response, 200, [{"content-type", "text/javascript"}], js}
      ])

    url = "http://127.0.0.1:#{server.port}#{path}"

    try do
      clear_cache(url)

      assert [%{url: ^url, cases: cases}] = PlatformTest.load_many!([url])

      assert Enum.any?(cases, &(&1["kind"] == "transfer_array_buffer" and &1["bytes"] == [1, 2]))
      assert Enum.any?(cases, &(&1["kind"] == "transfer_blob_error"))
    after
      clear_cache(url)
    end
  end

  # A file of the tree of WPT, and a file that WPT does not have. These
  # tests use the network when the cache does not have the files.
  test "tree_file/1 gives the local path of a file of WPT" do
    path = PlatformTest.tree_file("resources/testharness.js")

    assert Elixir.File.regular?(path)
    assert path == PlatformTest.tree_file!("resources/testharness.js")
    assert Elixir.File.read!(path) =~ "function test("
  end

  test "tree_file/1 gives nil for a file that WPT does not have, and keeps a marker" do
    path = "fetch/api/resources/no-such-file-of-the-test.txt"
    markers = fn -> Path.wildcard("tmp/wpt_cache/missing/*/#{path}.missing") end
    Enum.each(markers.(), &Elixir.File.rm!/1)

    assert PlatformTest.tree_file(path) == nil
    assert [_marker] = markers.()
    assert PlatformTest.tree_file(path) == nil
    assert_raise RuntimeError, ~r/gave the status 404/, fn -> PlatformTest.tree_file!(path) end
  end

  # The server closes the connection before the headers, then in the body.
  test "tree_file/1 downloads a file again when the connection closes, also in the body" do
    content = [{"content-type", "text/plain"}]

    server =
      ScriptedHTTPServer.start_link([
        {:partial_response, 200, content, "hal", 8, 0},
        :close,
        {:partial_response, 200, content, "", 8, 0},
        {:response, 503, [], ""},
        {:response, 200, content, "all of it"}
      ])

    path = "local-tree/#{System.unique_integer([:positive])}.txt"
    files = fn -> Path.wildcard("tmp/wpt_cache/{tree,missing}/*/#{path}*") end

    options = [
      tree_url: "http://127.0.0.1:#{server.port}",
      base_backoff_ms: 1,
      max_backoff_ms: 1
    ]

    try do
      with_wpt_options(options, fn ->
        assert path |> PlatformTest.tree_file() |> Elixir.File.read!() == "all of it"
      end)

      assert [_file] = files.()
    after
      Enum.each(files.(), &Elixir.File.rm!/1)
    end
  end

  test "tree_file/1 fails after the last attempt, and keeps no file" do
    part = {:partial_response, 200, [{"content-type", "text/plain"}], "hal", 8, 0}
    server = ScriptedHTTPServer.start_link([part, part])
    path = "local-tree/#{System.unique_integer([:positive])}.txt"

    options = [
      tree_url: "http://127.0.0.1:#{server.port}",
      base_backoff_ms: 1,
      max_backoff_ms: 1,
      max_fetch_attempts: 2
    ]

    with_wpt_options(options, fn ->
      assert %Web.TypeError{cause: :closed} = catch_exit(PlatformTest.tree_file(path))
    end)

    assert_receive {:scripted_http_request, _path}
    assert_receive {:scripted_http_request, _path}
    assert Path.wildcard("tmp/wpt_cache/{tree,missing}/*/#{path}*") == []
  end

  test "tree_file/1 does not download a file that has a marker" do
    # The revision is the name of the folder of the tree in the cache.
    revision =
      "resources/testharness.js"
      |> PlatformTest.tree_file()
      |> Path.dirname()
      |> Path.dirname()
      |> Path.basename()

    path = "LICENSE.md"
    target = Path.expand("tmp/wpt_cache/tree/#{revision}/#{path}")
    marker = Path.expand("tmp/wpt_cache/missing/#{revision}/#{path}.missing")
    Elixir.File.rm_rf!(target)
    Elixir.File.mkdir_p!(Path.dirname(marker))
    Elixir.File.write!(marker, "")

    try do
      assert PlatformTest.tree_file(path) == nil
      refute Elixir.File.exists?(target)
    after
      Elixir.File.rm!(marker)
    end
  end

  defp unique_basename(prefix) do
    "#{prefix}-#{System.unique_integer([:positive])}.json"
  end

  defp elapsed_ms(started_at) do
    System.monotonic_time(:millisecond) - started_at
  end

  defp with_wpt_options(options, fun) do
    key = Web.Platform.Test
    previous = Application.get_env(:web, key, [])
    Application.put_env(:web, key, options)

    try do
      fun.()
    after
      Application.put_env(:web, key, previous)
    end
  end

  defp clear_cache(url) do
    basename = Path.basename(url)
    cache_dir = Path.expand("tmp/wpt_cache", Elixir.File.cwd!())

    Enum.each([basename, basename <> ".meta"], fn filename ->
      path = Path.join(cache_dir, filename)

      if Elixir.File.exists?(path) do
        Elixir.File.rm!(path)
      end
    end)
  end
end
