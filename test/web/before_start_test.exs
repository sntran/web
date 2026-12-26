defmodule Web.BeforeStartTest do
  # The API before the start of the application `:web`, for example in a
  # module attribute that the compiler calculates: see "Before the start of
  # the application" in `Web`. The test stops the application, and removes
  # the values that its start keeps in `:persistent_term`.
  use ExUnit.Case, async: false
  use Web

  import ExUnit.CaptureLog

  alias Web.Internal.Crypto.Algorithm
  alias Web.Internal.Crypto.MLDSA
  alias Web.Internal.LazyStream

  # A fault in these rules is an operation that does not end.
  @moduletag timeout: 15_000

  @kept [{Algorithm, :names}, {MLDSA, :functions}, {Web.Application, :user_agent}]

  setup do
    capture_log(fn -> :ok = Application.stop(:web) end)
    Enum.each(@kept, &:persistent_term.erase/1)
    on_exit(fn -> {:ok, _apps} = Application.ensure_all_started(:web) end)
  end

  test "the operations with no process of the application work" do
    log =
      capture_log(fn ->
        assert digest("a") == digest("a")

        assert Base.encode16(digest(""), case: :lower) ==
                 "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

        assert SubtleCrypto.supports("digest", "SHA-256")
        refute SubtleCrypto.supports("digest", "nothing")

        assert Navigator.user_agent() == "web/#{Application.spec(:web, :vsn)}"
        assert URL.href(URL.new("http://a/b")) == "http://a/b"
        assert URLPattern.test(URLPattern.new(%{pathname: "/a"}), "http://a/a")
        assert TextDecoder.decode(TextDecoder.new("windows-1252"), <<0xE9>>) == "é"
        assert TextEncoder.encode(TextEncoder.new(), "é").byte_length == 2
        assert encode_uri_component("é") == "%C3%A9"
        assert structured_clone(%{a: [1]}) == %{a: [1]}

        request = Request.new("http://a/", method: "POST", body: "text")
        assert await(Request.text(request)) == "text"
        refute AbortSignal.aborted?(request.signal)

        response = Response.json(%{a: 1})
        assert await(Response.json(response)) == %{"a" => 1}
        assert Enum.map(Response.new("text").body, &to_string/1) == ["text"]
        assert Enum.to_list(ReadableStream.from([1, 2])) == [1, 2]

        assert [1, 2]
               |> ReadableStream.from()
               |> ReadableStream.pipe_through(TransformStream.new())
               |> Enum.to_list() == [1, 2]

        assert await(fetch("data:,a")).status == 200
      end)

    assert log == ""
  end

  test "the module of the documentation compiles" do
    {:docs_v1, _, _, _, %{"en" => doc}, _, _} = Code.fetch_docs(Web)
    [code] = Regex.run(~r/^    defmodule MyApp\.Asset do\n.*?^    end$/ms, doc)
    {{:module, module, _, _}, _binding} = Code.eval_string(code)

    assert module.integrity() == "sha256-" <> Base.encode64(digest("body { margin: 0 }"))
  end

  test "the setting :user_agent gives the user agent" do
    previous = Application.fetch_env(:web, :user_agent)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:web, :user_agent, value)
        :error -> Application.delete_env(:web, :user_agent)
      end
    end)

    Application.put_env(:web, :user_agent, "MyApp/1.0")
    assert Navigator.user_agent() == "MyApp/1.0"
  end

  test "the first operations of many processes find the algorithms" do
    for _round <- 1..20 do
      Enum.each(@kept, &:persistent_term.erase/1)
      test = self()

      pids =
        for _task <- 1..8 do
          spawn_link(fn ->
            receive do: (:go -> :ok)
            send(test, {:result, digest("a"), MLDSA.functions()})
          end)
        end

      Enum.each(pids, &send(&1, :go))
      expected = digest("a")
      functions = MLDSA.functions()
      for _pid <- pids, do: assert_receive({:result, ^expected, ^functions}, 5_000)
    end
  end

  # Before, a pipe waited with no end.
  test "an operation that needs a process of the application raises an error that tells it" do
    signal = AbortController.new().signal

    log =
      capture_log(fn ->
        for operation <- [
              fn -> ReadableStream.get_reader(ReadableStream.from([1])) end,
              fn -> ReadableStream.tee(ReadableStream.from([1])) end,
              # A source with code to run has a process. A list has none.
              fn ->
                source = ReadableStream.from(Stream.map([1], & &1))
                ReadableStream.pipe_through(source, TransformStream.new())
              end,
              fn -> TextDecoder.decode(TextDecoder.new(), <<0xC3>>, %{stream: true}) end,
              fn ->
                "http://a/"
                |> Request.new(signal: signal)
                |> Map.fetch!(:signal)
                |> EventTarget.add_event_listener("abort", fn _event -> :ok end)
              end
            ] do
          assert_raise RuntimeError, ~r/^The application :web is not started/, operation
        end

        cache = %Cache{id: make_ref()}

        for promise <- [
              ReadableStream.pipe_to(ReadableStream.from([1]), WritableStream.new(%{})),
              CacheStorage.open("a"),
              CacheStorage.has("a"),
              CacheStorage.keys(),
              CacheStorage.delete("a"),
              CacheStorage.match("http://a/"),
              Cache.match(cache, "http://a/"),
              Cache.keys(cache),
              Cache.put(cache, "http://a/", Response.new("a"))
            ] do
          assert %RuntimeError{message: "The application :web is not started" <> _} =
                   catch_exit(await(promise))
        end
      end)

    assert log == ""
  end

  test "a stream that had such an error works after the start" do
    stream = ReadableStream.from(["a", "b"])
    writable = WritableStream.new(%{})
    assert_raise RuntimeError, fn -> ReadableStream.get_reader(stream) end
    assert %RuntimeError{} = catch_exit(await(ReadableStream.pipe_to(stream, writable)))
    refute ReadableStream.locked?(stream)
    refute WritableStream.locked?(writable)

    {:ok, _apps} = Application.ensure_all_started(:web)

    assert stream
           |> ReadableStream.pipe_through(TransformStream.new())
           |> Enum.to_list() == ["a", "b"]
  end

  # A stop of the application stops the processes of the registry before its
  # table. A stream then tried again and again to start its process.
  test "a registry with no processes gives the same error" do
    {:ok, registry} = Registry.start_link(keys: :unique, name: LazyStream.registry())
    [{_id, partition, _type, _modules}] = Supervisor.which_children(registry)
    :ok = :sys.suspend(registry)
    Process.unlink(registry)
    kill(partition)

    log =
      capture_log(fn ->
        assert_raise RuntimeError, ~r/^The application :web is not started/, fn ->
          ReadableStream.get_reader(ReadableStream.from([1]))
        end
      end)

    assert log == ""
    kill(registry)
  end

  defp kill(pid) do
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
  end

  defp digest(data), do: "SHA-256" |> SubtleCrypto.digest(data) |> await() |> to_string()
end
