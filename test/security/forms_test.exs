defmodule Web.Security.FormsTest do
  # The reproductions of the findings of the audit of the parsers of
  # `multipart/form-data` and `application/x-www-form-urlencoded`: one
  # `describe` for each finding.
  #
  # Each test asserts the safe behavior.
  #
  # The tests measure the garbage collections and the processes of the VM,
  # thus they do not run at the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  import ExUnit.CaptureLog

  @mib 1_048_576

  # ---------------------------------------------------------------------------
  # Measures
  # ---------------------------------------------------------------------------

  # The words that the garbage collector of each process freed while `fun`
  # runs: a measure of the data that the work copies. A cost that grows
  # faster than the input frees more words for each byte of the input.
  defp freed_words(fun) do
    :erlang.garbage_collect()
    {_count, before, _zero} = :erlang.statistics(:garbage_collection)
    result = fun.()
    {_count, later, _zero} = :erlang.statistics(:garbage_collection)
    {result, later - before}
  end

  # The reductions of the parser of `form` after `fun`: a measure of the
  # work of the parser from its start. The garbage collections of the
  # parser add to its reductions.
  defp parser_reductions(form, fun) do
    result = fun.()
    {:reductions, reductions} = Process.info(form.coordinator, :reductions)
    {result, reductions}
  end

  # The reductions of a new process that starts with a large heap. The
  # process does few garbage collections, thus the count shows the copies
  # of a list (`++`).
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

  # The chunks of one byte of `body`, as a stream.
  defp byte_stream(body), do: ReadableStream.from(for <<byte::binary-size(1) <- body>>, do: byte)

  # ---------------------------------------------------------------------------
  # Data
  # ---------------------------------------------------------------------------

  # A multipart body with the boundary `B`.
  defp multipart(parts), do: IO.iodata_to_binary([parts, "--B--\r\n"])

  defp field(name, value),
    do: ["--B\r\ncontent-disposition: form-data; name=\"", name, "\"\r\n\r\n", value, "\r\n"]

  defp form(body, boundary \\ "B") do
    Response.new(body, headers: [{"content-type", "multipart/form-data; boundary=" <> boundary}])
  end

  # ---------------------------------------------------------------------------
  # FB-5: the parse of an urlencoded form copies its entries for each pair
  # ---------------------------------------------------------------------------

  describe "FB-5: the parse of application/x-www-form-urlencoded" do
    test "form_data/1 does work that grows linearly with the number of pairs" do
      cost = fn pairs ->
        body = String.duplicate("a=&", pairs)

        response =
          Response.new(body, headers: [{"content-type", "application/x-www-form-urlencoded"}])

        freed_words(fn -> Web.Promise.wait(Response.form_data(response)) end)
      end

      {{:fulfilled, _form}, small} = cost.(5_000)
      {{:fulfilled, _form}, large} = cost.(10_000)

      assert large < 2.5 * small,
             "5,000 pairs free #{small} words, and 10,000 pairs free #{large} words"
    end

    test "URLSearchParams.new/1 does work that grows linearly with the number of pairs" do
      cost = fn pairs ->
        query = String.duplicate("a=b&", pairs)
        freed_words(fn -> URLSearchParams.size(URLSearchParams.new(query)) end)
      end

      {5_000, small} = cost.(5_000)
      {10_000, large} = cost.(10_000)

      assert large < 2.5 * small,
             "5,000 pairs free #{small} words, and 10,000 pairs free #{large} words"
    end

    test "form_data/1 of a body in chunks of one byte does work that grows linearly" do
      cost = fn pairs ->
        body = String.duplicate("a=&", pairs)

        response =
          Response.new(byte_stream(body),
            headers: [{"content-type", "application/x-www-form-urlencoded"}]
          )

        freed_words(fn -> Web.Promise.wait(Response.form_data(response)) end)
      end

      {{:fulfilled, _form}, small} = cost.(2_000)
      {{:fulfilled, _form}, large} = cost.(4_000)

      assert large < 2.5 * small,
             "2,000 pairs free #{small} words, and 4,000 pairs free #{large} words"
    end
  end

  # ---------------------------------------------------------------------------
  # FB-6: the parse of a multipart form copies its entries for each part
  # ---------------------------------------------------------------------------

  describe "FB-6: the number of parts of multipart/form-data" do
    test "a parse does work that grows linearly with the number of parts" do
      cost = fn count ->
        body = multipart(for i <- 1..count, do: field("f#{i}", "v"))

        freed_words(fn ->
          {:fulfilled, form} = Web.Promise.wait(Response.form_data(form(body)))
          FormData.get(form, "missing")
        end)
      end

      {nil, small} = cost.(4_000)
      {nil, large} = cost.(8_000)

      assert large < 2.5 * small,
             "4,000 parts free #{small} words, and 8,000 parts free #{large} words"
    end

    # A hibernation of the parser after each call collected all the entries
    # each time.
    test "an iteration does work that grows linearly with the number of parts" do
      cost = fn count ->
        body = multipart(for i <- 1..count, do: field("f#{i}", "v"))
        {:fulfilled, form} = Web.Promise.wait(Response.form_data(form(body)))
        parser_reductions(form, fn -> length(Enum.to_list(form)) end)
      end

      {1_000, small} = cost.(1_000)
      {4_000, large} = cost.(4_000)

      assert large < 6 * small,
             "An iteration of 1,000 parts takes #{small} reductions, and of 4,000 parts " <>
               "#{large} reductions"
    end

    # The parser searched the header section from its start again for each
    # chunk.
    test "a part in chunks of one byte: the parse does work that grows linearly with its size" do
      cost = fn size ->
        body =
          multipart([
            "--B\r\ncontent-disposition: form-data; name=\"a\"\r\nx-pad: ",
            :binary.copy("p", size),
            "\r\n\r\n",
            :binary.copy("v", size),
            "\r\n"
          ])

        response =
          Response.new(byte_stream(body),
            headers: [{"content-type", "multipart/form-data; boundary=B"}]
          )

        {:fulfilled, form} = Web.Promise.wait(Response.form_data(response))
        parser_reductions(form, fn -> byte_size(FormData.get(form, "a")) end)
      end

      {8_000, small} = cost.(8_000)
      {32_000, large} = cost.(32_000)

      assert large < 6 * small,
             "A part of 8,000 bytes takes #{small} reductions, and a part of 32,000 bytes " <>
               "#{large} reductions"
    end
  end

  # ---------------------------------------------------------------------------
  # FB-7: each file part keeps processes after a read goes past it
  # ---------------------------------------------------------------------------

  describe "FB-7: the file parts that a read goes past" do
    test "a get after 1,000 empty file parts does not keep 2,000 processes" do
      parts =
        for i <- 1..1_000 do
          ["--B\r\ncontent-disposition: form-data; name=\"f#{i}\"; filename=\"a\"\r\n\r\n\r\n"]
        end

      body = multipart(parts)
      before = :erlang.system_info(:process_count)
      {:fulfilled, form} = Web.Promise.wait(Response.form_data(form(body)))
      assert FormData.get(form, "missing") == nil
      added = :erlang.system_info(:process_count) - before

      assert added < 100,
             "A body of #{byte_size(body)} bytes keeps #{added} new processes"
    end

    test "an iteration of 1,000 file parts does not keep a process for each part" do
      parts =
        for i <- 1..1_000 do
          ["--B\r\ncontent-disposition: form-data; name=\"f#{i}\"; filename=\"a\"\r\n\r\nx\r\n"]
        end

      body = multipart(parts)
      before = :erlang.system_info(:process_count)
      {:fulfilled, form} = Web.Promise.wait(Response.form_data(form(body)))
      entries = Enum.to_list(form)
      assert length(entries) == 1_000

      # The iteration stops the stream of each file that it goes past. A
      # stop is a signal: the test waits for the end of each stream.
      for [_name, %Web.File{stream: %ReadableStream{controller_pid: pid}}] <- entries do
        monitor = Process.monitor(pid)
        assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 5_000
      end

      added = :erlang.system_info(:process_count) - before

      assert added < 100,
             "An iteration of #{length(entries)} file parts keeps #{added} new processes"
    end
  end

  # ---------------------------------------------------------------------------
  # FB-8: the part headers and the boundary have no limit
  # ---------------------------------------------------------------------------

  describe "FB-8: the limits of multipart/form-data" do
    test "the parser refuses a part header section of 16 MiB" do
      body =
        multipart([
          "--B\r\ncontent-disposition: form-data; name=\"a\"\r\nx-pad: ",
          :binary.copy("a", 16 * @mib),
          "\r\n\r\nv\r\n"
        ])

      outcome =
        case Web.Promise.wait(Response.form_data(form(body))) do
          {:fulfilled, form} -> {:fulfilled, FormData.get(form, "a")}
          rejected -> rejected
        end

      assert match?({:rejected, %Web.TypeError{}}, outcome),
             "The parser keeps a part header section of 16 MiB: #{inspect(outcome)}"
    end

    test "the parser refuses a boundary longer than 70 bytes, as RFC 2046 specifies" do
      boundary = String.duplicate("b", 10_000)

      body =
        IO.iodata_to_binary([
          "--",
          boundary,
          "\r\ncontent-disposition: form-data; name=\"a\"\r\n\r\nv\r\n--",
          boundary,
          "--\r\n"
        ])

      outcome =
        case Web.Promise.wait(Response.form_data(form(body, boundary))) do
          {:fulfilled, form} -> {:fulfilled, FormData.get(form, "a")}
          rejected -> rejected
        end

      assert match?({:rejected, %Web.TypeError{}}, outcome),
             "The parser takes a boundary of #{byte_size(boundary)} bytes: #{inspect(outcome)}"
    end
  end

  # ---------------------------------------------------------------------------
  # FB-10: a part header that is not UTF-8 stops the parser
  # ---------------------------------------------------------------------------

  describe "FB-10: the bytes of a part header" do
    test "a name that is not UTF-8 rejects form_data/1 with TypeError" do
      body = multipart([field(<<"n", 0xFF>>, "v")])

      {outcome, log} =
        with_log(fn -> Web.Promise.wait(Response.form_data(form(body))) end)

      assert match?({:rejected, %Web.TypeError{}}, outcome),
             "The outcome is #{inspect(outcome, limit: 5, printable_limit: 80)}"

      refute log =~ "terminating"
    end
  end

  # ---------------------------------------------------------------------------
  # FB-11: the value of a field is not decoded as UTF-8
  # ---------------------------------------------------------------------------

  describe "FB-11: the value of a field" do
    test "the value of a field is the UTF-8 decode of its bytes, as the Fetch Standard specifies" do
      body = multipart([field("a", <<"v", 0xFE, 0xFF>>), field("b", <<0xEF, 0xBB, 0xBF, "w">>)])
      {:fulfilled, form} = Web.Promise.wait(Response.form_data(form(body)))

      assert FormData.get(form, "a") == "v\uFFFD\uFFFD"

      # "UTF-8 decode without BOM" of the Encoding Standard does not remove
      # a byte order mark: it becomes U+FEFF. Chromium and Gecko keep it
      # also.
      assert FormData.get(form, "b") == "\uFEFFw"
    end
  end

  # ---------------------------------------------------------------------------
  # FB-12: the result of the multipart parser depends on the chunks
  # ---------------------------------------------------------------------------

  describe "FB-12: the chunks of a multipart body" do
    test "the same bytes give the same form in one chunk and in small chunks" do
      body = multipart([field("a", String.duplicate("\r\n--Bx", 3))])

      parse = fn chunks ->
        stream = ReadableStream.from(chunks)

        response =
          Response.new(stream, headers: [{"content-type", "multipart/form-data; boundary=B"}])

        case Web.Promise.wait(Response.form_data(response)) do
          {:fulfilled, form} -> {:ok, FormData.get(form, "a")}
          {:rejected, reason} -> {:error, reason.__struct__}
        end
      end

      small = for <<byte::binary-size(1) <- body>>, do: byte
      assert parse.([body]) == parse.(small)
    end
  end

  # ---------------------------------------------------------------------------
  # A loop of appends copies the entries for each entry
  # ---------------------------------------------------------------------------

  describe "the entries of Enum.into/2 and of the constructors" do
    # The `Collectable` of a form called `append/4` for each entry, and each
    # call copied the list of the entries: 20,000 entries cost 3.8 million
    # reductions, and 40,000 entries 15 million.
    test "Enum.into/2 of a form does work that grows linearly with the number of entries" do
      cost = fn count ->
        pairs = for index <- 1..count, do: {"f#{index}", "v"}
        reductions_with_heap(fn -> Enum.into(pairs, FormData.new()) end)
      end

      small = cost.(20_000)
      large = cost.(40_000)

      assert large < 2.5 * small,
             "20,000 entries cost #{small} reductions, and 40,000 entries #{large}"
    end

    test "Enum.into/2 of a live form does work that grows linearly with the number of entries" do
      cost = fn count ->
        pairs = for index <- 1..count, do: ["f#{index}", "v"]
        body = multipart([field("a", "1")])
        {:fulfilled, live} = Web.Promise.wait(Response.form_data(form(body)))
        reductions_with_heap(fn -> Enum.into(pairs, live) end)
      end

      small = cost.(20_000)
      large = cost.(40_000)

      assert large < 2.5 * small,
             "20,000 entries cost #{small} reductions, and 40,000 entries #{large}"
    end

    test "URLSearchParams.new/1 of a list or a map does work that grows linearly" do
      for shape <- [:list, :map] do
        cost = fn count ->
          pairs = for index <- 1..count, do: {"n#{index}", "v"}
          init = if shape == :map, do: Map.new(pairs), else: pairs
          reductions_with_heap(fn -> URLSearchParams.new(init) end)
        end

        small = cost.(20_000)
        large = cost.(40_000)

        assert large < 2.5 * small,
               "A #{shape} of 20,000 pairs costs #{small} reductions, and of 40,000 pairs #{large}"
      end
    end
  end
end
