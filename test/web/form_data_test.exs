defmodule Web.FormDataTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import ExUnit.CaptureLog
  import Web, only: [await: 1]

  alias Web.AbortController
  alias Web.AsyncContext
  alias Web.FormData.Encoder
  alias Web.ReadableStream
  alias Web.ReadableStreamDefaultReader
  alias Web.Test.Signals
  alias Web.Test.StreamEngine
  alias Web.TestSupport.CrashReport

  defmodule ShutdownCallMachine do
    @behaviour :gen_statem

    def start_link do
      :gen_statem.start(__MODULE__, :ok, [])
    end

    def callback_mode, do: :handle_event_function

    def init(:ok), do: {:ok, :running, nil}

    def handle_event({:call, _from}, _request, :running, data) do
      {:stop, {:shutdown, :call_failed}, data}
    end
  end

  test "parse parses text and file parts" do
    boundary = "----web-boundary"

    payload =
      multipart_payload(boundary, [
        %{name: "field", value: "value"},
        %{name: "upload", filename: "hello.txt", content_type: "text/plain", value: "hello file"}
      ])

    stream = payload |> chunk_binary([3, 2, 7, 1, 5]) |> ReadableStream.from()
    form_data = Web.FormData.parse(stream, boundary)

    assert Web.FormData.get(form_data, "field") == "value"

    assert %Web.File{name: "hello.txt", type: "text/plain"} =
             file = Web.FormData.get(form_data, "upload")

    assert Web.TestBytes.join(Web.File.stream(file)) == "hello file"
  end

  test "parse gives a file the type text/plain when its part has no Content-Type" do
    boundary = "----type-boundary"

    payload =
      multipart_payload(boundary, [
        %{name: "plain", filename: "a.txt", value: "a"},
        %{name: "empty", filename: "b.bin", content_type: "", value: "b"},
        %{name: "typed", filename: "c.bin", content_type: "Image/PNG", value: "c"}
      ])

    form = Web.FormData.parse(payload, boundary)

    # The Fetch Standard, `formData()`: the type is the value of the header
    # `Content-Type`, and `text/plain` when the part has no such header.
    assert [["plain", plain], ["empty", empty], ["typed", typed]] = Enum.to_list(form)
    assert {plain.name, plain.type} == {"a.txt", "text/plain"}
    assert {empty.name, empty.type} == {"b.bin", ""}
    assert {typed.name, typed.type} == {"c.bin", "image/png"}
  end

  test "parse raises on malformed multipart payload" do
    assert_raise Web.TypeError, ~r/missing opening boundary/, fn ->
      Web.FormData.parse("bad multipart", "boundary")
    end
  end

  # RFC 7578, section 4.2: a form does not use the parameter `filename*`,
  # and the multipart/form-data parser of the Fetch Standard does not read
  # it. The parser ignores it, also when it comes after `filename`.
  test "parse ignores the parameter filename*" do
    boundary = "----utf8-boundary"

    payload =
      multipart_payload(boundary, [
        %{
          name: "upload",
          value: "payload",
          disposition:
            "form-data; name=\"upload\"; filename=\"cat.jpg\"; filename*=utf-8''..%2F..%2Fapp%2Fshell.php"
        },
        %{
          name: "first",
          value: "payload",
          disposition:
            "form-data; name=\"first\"; filename*=utf-8''%E2%82%ACrates.txt; filename=\"fallback.txt\""
        }
      ])

    form_data = Web.FormData.parse(payload, boundary)

    assert %Web.File{name: "cat.jpg"} = Web.FormData.get(form_data, "upload")
    assert %Web.File{name: "fallback.txt"} = Web.FormData.get(form_data, "first")
  end

  # The defect: the caller held the stream of the file with no read, and a
  # get of a later field waited for a read of the file, with no end.
  test "a get of a later field does not wait for a read of the file that the caller holds" do
    boundary = "----stall-boundary"

    payload =
      multipart_payload(boundary, [
        %{name: "upload", filename: "big.txt", content_type: "text/plain", value: "hello file"},
        %{name: "after", value: "done"}
      ])

    {stream, tracker} = tracked_source(byte_chunks(payload))
    form_data = Web.FormData.parse(stream, boundary)
    file = Web.FormData.get(form_data, "upload")
    reader = ReadableStream.get_reader(Web.File.stream(file))
    pulls_before = settled_parse_pulls(form_data, file, stream, tracker)

    # The get reads the rest of the file part into the queue of the file
    # stream, and the field after it.
    assert Web.FormData.get(form_data, "after") == "done"
    assert source_pulls(tracker) > pulls_before

    # The file keeps its bytes.
    assert read_rest(reader) == "hello file"
  end

  test "get, has, and get_all answer while no process reads a file before the entry" do
    boundary = "pending-success-boundary"

    payload =
      multipart_payload(boundary, [
        %{
          name: "upload",
          filename: "big.txt",
          content_type: "text/plain",
          value: String.duplicate("a", 64)
        },
        %{name: "after", value: "done"}
      ])

    {stream, _tracker} = tracked_source(byte_chunks(payload))
    form = Web.FormData.parse(stream, boundary)

    # No process got the file. `get_all/2` needs all the body, also for the
    # name of the file.
    assert Task.await(Task.async(fn -> Web.FormData.has(form, "after") end))

    assert [%Web.File{name: "big.txt", size: 64}] =
             Task.await(Task.async(fn -> Web.FormData.get_all(form, "upload") end))

    assert Task.await(Task.async(fn -> Web.FormData.get(form, "after") end)) == "done"
    assert Task.await(Task.async(fn -> Web.FormData.has(form, "missing") end)) == false

    file = Web.FormData.get(form, "upload")
    assert Web.TestBytes.join(Web.File.stream(file)) == String.duplicate("a", 64)
  end

  test "cancel propagates cancellation to child file streams and upstream" do
    boundary = "----cancel-boundary"

    payload =
      multipart_payload(boundary, [
        %{name: "upload", filename: "big.txt", content_type: "text/plain", value: "hello file"}
      ])

    {stream, tracker} = tracked_source(byte_chunks(payload))
    form_data = Web.FormData.parse(stream, boundary)
    file = Web.FormData.get(form_data, "upload")
    child_stream = Web.File.stream(file)

    assert :ok = cancel_form(form_data, :user_cancelled)
    assert_eventually(fn -> source_cancel_reason(tracker) == :user_cancelled end)
    assert_eventually(fn -> not Process.alive?(form_data.coordinator) end)
    assert_eventually(fn -> not Process.alive?(child_stream.controller_pid) end)
  end

  test "local form data operations remain eager" do
    form =
      %{Web.FormData.new() | boundary: "eager-boundary"}
      |> Web.FormData.append("a", "1")
      |> Web.FormData.append("b", Web.Blob.new(["blob"], type: "text/plain"), "blob.txt")

    assert Web.FormData.get(form, "a") == "1"
    assert Web.FormData.has(form, "a") == true
    assert [%Web.File{name: "blob.txt", type: "text/plain"}] = Web.FormData.get_all(form, "b")
    assert Web.FormData.content_type(form) == "multipart/form-data; boundary=eager-boundary"

    updated =
      form
      |> Web.FormData.set("a", "2")
      |> Web.FormData.delete("b")

    assert Web.FormData.get(updated, "a") == "2"
    assert Web.FormData.has(updated, "b") == false
    assert Enum.to_list(Web.FormData.entries(updated)) == [["a", "2"]]
    assert cancel_form(updated) == :ok
  end

  # The steps of `set` in the XMLHttpRequest Standard: the new entry
  # replaces the first entry with the name, and the other entries with the
  # name go away. With no such entry, the new entry comes at the end.
  property "set replaces the first entry with the name at its position" do
    check all(
            entries <-
              list_of(
                tuple({member_of(["a", "b", "c"]), string(:alphanumeric, max_length: 3)}),
                max_length: 8
              ),
            name <- member_of(["a", "b", "c", "d"]),
            value <- string(:alphanumeric, max_length: 3)
          ) do
      form = Enum.into(entries, Web.FormData.new())
      first = Enum.find_index(entries, fn {entry_name, _value} -> entry_name == name end)

      expected =
        case first do
          nil ->
            Enum.map(entries, &Tuple.to_list/1) ++ [[name, value]]

          first ->
            entries
            |> Enum.with_index()
            |> Enum.flat_map(fn
              {_entry, ^first} -> [[name, value]]
              {{^name, _value}, _index} -> []
              {{entry_name, entry_value}, _index} -> [[entry_name, entry_value]]
            end)
        end

      assert form |> Web.FormData.set(name, value) |> Enum.to_list() == expected
    end
  end

  # Web IDL converts the name, the value, and the file name to a
  # USVString: a sequence of bytes that is not valid UTF-8 becomes U+FFFD,
  # as in the parse of a body.
  test "append and set convert bytes that are not UTF-8 to U+FFFD" do
    blob = Web.Blob.new(["x"], type: "text/plain")

    form =
      Web.FormData.new()
      |> Web.FormData.append(<<"a", 0xFF>>, <<"1", 0xC3>>)
      |> Web.FormData.append("f", blob, <<0xE2, 0x82, ".txt">>)
      |> Web.FormData.set(<<"b", 0x80>>, <<0xF0, 0x9F>>)

    assert [["a\uFFFD", "1\uFFFD"], ["f", %Web.File{name: "\uFFFD.txt"}], ["b\uFFFD", "\uFFFD"]] =
             Enum.to_list(form)

    assert Web.FormData.get(form, <<"a", 0xFF>>) == "1\uFFFD"
    assert Web.FormData.has(form, "b\uFFFD")

    file = Web.File.new(["x"], "old.txt")
    form = Web.FormData.append(Web.FormData.new(), "g", file, <<0xFF>>)
    assert %Web.File{name: "\uFFFD"} = Web.FormData.get(form, "g")

    bytes = form |> Encoder.encode() |> Enum.to_list() |> IO.iodata_to_binary()
    assert String.valid?(bytes)
  end

  property "append gives the entries that a parse of the encoded form gives" do
    check all(pairs <- list_of(tuple({form_bytes(), form_bytes()}), max_length: 4)) do
      form =
        Enum.reduce(pairs, Web.FormData.new(), fn {n, v}, f -> Web.FormData.append(f, n, v) end)

      expected = for {n, v} <- pairs, do: [String.replace_invalid(n), String.replace_invalid(v)]
      assert Enum.to_list(form) == expected

      parsed =
        await(Web.Response.form_data(Web.Response.new(form)))

      assert Enum.to_list(parsed) == expected
    end
  end

  # Random bytes with no CR, LF, or "%": the encoding changes each line
  # end to CR LF, and the parse decodes "%22" in a name.
  defp form_bytes do
    map(binary(max_length: 4), &String.replace(&1, ["\r", "\n", "%"], "x"))
  end

  test "set on a live form replaces the first entry with the name at its position" do
    boundary = "live-set-boundary"

    form =
      multipart_payload(boundary, [
        %{name: "a", value: "1"},
        %{name: "b", value: "2"},
        %{name: "a", value: "3"}
      ])
      |> Web.FormData.parse(boundary)

    assert form |> Web.FormData.set("a", "x") |> Enum.to_list() == [["a", "x"], ["b", "2"]]
  end

  test "append gives a blob the file name blob, and a file the given file name" do
    blob_form =
      Web.FormData.new()
      |> Web.FormData.append("upload", Web.Blob.new(["x"], type: "text/plain"))

    assert %Web.File{name: "blob", type: "text/plain"} =
             Web.FormData.get(blob_form, "upload")

    file = Web.File.new(["x"], "old.txt", type: "text/plain")
    updated = Web.FormData.new() |> Web.FormData.append("upload", file, "new.txt")
    assert %Web.File{name: "new.txt"} = Web.FormData.get(updated, "upload")
  end

  test "append keeps the name and the type of a file when no file name is given" do
    file = Web.File.new(["x"], "kept.txt", type: "text/plain")

    form =
      Web.FormData.new()
      |> Web.FormData.append("upload", file)

    assert %Web.File{name: "kept.txt", type: "text/plain"} =
             Web.FormData.get(form, "upload")
  end

  test "static files stream from blob parts when no live stream is attached" do
    file = Web.File.new(["hello"], "hello.txt", type: "text/plain")
    assert Web.TestBytes.join(Web.File.stream(file)) == "hello"
  end

  test "live forms drain before eager mutations" do
    boundary = "live-mutate-boundary"

    form =
      multipart_payload(boundary, [
        %{name: "a", value: "1"},
        %{name: "b", value: "2"}
      ])
      |> Web.FormData.parse(boundary)

    # Enum.to_list collects all entries as [name, value] pairs
    assert Enum.to_list(form) == [["a", "1"], ["b", "2"]]
    assert Enum.to_list(Web.FormData.entries(form)) == [["a", "1"], ["b", "2"]]

    # Mutations on a static form work eagerly
    static = %{form | coordinator: nil}
    appended = Web.FormData.append(static, "c", "3")
    assert Web.FormData.get(appended, "c") == "3"

    replaced = Web.FormData.set(static, "a", "9")
    assert Web.FormData.get(replaced, "a") == "9"

    deleted = Web.FormData.delete(static, "b")
    assert Web.FormData.has(deleted, "b") == false

    # Mutations directly on a still-live form trigger internal drain
    form2 =
      multipart_payload(boundary, [
        %{name: "a", value: "1"},
        %{name: "b", value: "2"}
      ])
      |> Web.FormData.parse(boundary)

    appended2 = Web.FormData.append(form2, "c", "3")
    assert Web.FormData.get(appended2, "c") == "3"
    assert Web.FormData.get(appended2, "a") == "1"

    form3 =
      multipart_payload(boundary, [
        %{name: "a", value: "1"},
        %{name: "b", value: "2"}
      ])
      |> Web.FormData.parse(boundary)

    replaced2 = Web.FormData.set(form3, "a", "9")
    assert Web.FormData.get(replaced2, "a") == "9"

    form4 =
      multipart_payload(boundary, [
        %{name: "a", value: "1"},
        %{name: "b", value: "2"}
      ])
      |> Web.FormData.parse(boundary)

    deleted2 = Web.FormData.delete(form4, "b")
    assert Web.FormData.has(deleted2, "b") == false
  end

  test "live forms return nil, false, and [] for missing fields after completion" do
    boundary = "missing-fields-boundary"

    form =
      multipart_payload(boundary, [
        %{name: "present", value: "1"}
      ])
      |> Web.FormData.parse(boundary)

    assert Web.FormData.get(form, "missing") == nil
    assert Web.FormData.has(form, "missing") == false
    assert Web.FormData.get_all(form, "missing") == []
  end

  test "empty multipart bodies parse successfully" do
    form = Web.FormData.parse("--empty-boundary--\r\n", "empty-boundary")
    assert Enum.to_list(Web.FormData.entries(form)) == []
  end

  test "freeze pattern snapshots a live form, keeps the bytes of its file, and releases resources" do
    boundary = "freeze-pattern-boundary"

    payload =
      multipart_payload(boundary, [
        %{name: "destination", value: "archive"},
        %{
          name: "payload",
          filename: "big.bin",
          content_type: "application/octet-stream",
          value: String.duplicate("z", 1024)
        },
        %{name: "after", value: "done"}
      ])

    {stream, _tracker} = tracked_source(byte_chunks(payload))
    live_form = Web.FormData.parse(stream, boundary)
    file = Web.FormData.get(live_form, "payload")
    file_stream_pid = Web.File.stream(file).controller_pid

    # Freeze a live coordinator into a static snapshot. The file keeps its
    # stream: the freeze puts the bytes that no reader took in its queue.
    frozen = Enum.into(%Web.FormData{}, live_form)

    assert frozen.coordinator == nil
    assert Web.FormData.get(frozen, "destination") == "archive"
    assert Web.FormData.get(frozen, "after") == "done"

    assert %Web.File{name: "big.bin", size: 1024} =
             frozen_file = Web.FormData.get(frozen, "payload")

    assert Web.File.stream(frozen_file).controller_pid == file_stream_pid

    assert_eventually(fn -> not Process.alive?(live_form.coordinator) end)
    assert_eventually(fn -> ReadableStream.locked?(stream) == false end)
    assert await(Web.Blob.text(frozen_file)) == String.duplicate("z", 1024)
  end

  test "a change of a live form keeps the bytes of each file that no reader took" do
    boundary = "change-keeps-files-boundary"

    payload =
      multipart_payload(boundary, [
        %{name: "read", filename: "read.txt", content_type: "text/plain", value: "read bytes"},
        %{name: "held", filename: "held.txt", content_type: "text/plain", value: "held bytes"},
        %{name: "later", filename: "later.txt", content_type: "text/plain", value: "later bytes"},
        %{name: "after", value: "done"}
      ])

    form = payload |> byte_chunks() |> ReadableStream.from() |> Web.FormData.parse(boundary)

    # The code reads the first file, and holds the second file.
    read = Web.FormData.get(form, "read")
    assert await(Web.Blob.text(read)) == "read bytes"
    held = Web.FormData.get(form, "held")

    changed = Web.FormData.append(form, "added", "x")
    assert changed.coordinator == nil
    assert Enum.map(changed, &hd/1) == ["read", "held", "later", "after", "added"]

    # The parser stops after the change. The owner of the form gets the
    # stream of the second file: the stream stays while its owner is alive.
    owner = self()
    assert_eventually(fn -> {:process, owner} in monitors(held.stream.controller_pid) end)

    # The reader took the bytes of the first file before the change. A read
    # of the file rejects, as before the change.
    assert %Web.File{size: 10} = read_after = Web.FormData.get(changed, "read")
    assert %Web.TypeError{} = catch_exit(await(Web.Blob.text(read_after)))

    # The second file keeps its stream, with all its bytes in the queue.
    assert %Web.File{size: 10} = held_after = Web.FormData.get(changed, "held")
    assert held_after.stream == held.stream
    assert await(Web.Blob.text(held)) == "held bytes"

    # The change found the third file: its bytes are in memory.
    assert %Web.File{stream: nil, size: 11, type: "text/plain"} =
             later = Web.FormData.get(changed, "later")

    assert await(Web.Blob.text(later)) == "later bytes"
    assert await(Web.Blob.text(later)) == "later bytes"
  end

  test "a change of a live form keeps the error of a file that the enumeration discarded" do
    boundary = "change-discarded-file-boundary"

    payload =
      multipart_payload(boundary, [
        %{name: "upload", filename: "f.txt", value: String.duplicate("d", 200)},
        %{name: "after", value: "done"}
      ])

    form = payload |> byte_chunks() |> ReadableStream.from() |> Web.FormData.parse(boundary)
    assert [["upload", %Web.File{}], ["after", "done"]] = Enum.to_list(form)

    changed = Web.FormData.delete(form, "after")
    assert %Web.File{size: 200} = file = Web.FormData.get(changed, "upload")
    assert %Web.TypeError{} = catch_exit(await(Web.Blob.text(file)))
  end

  test "discard on cancel drains the current file body and reaches subsequent fields" do
    boundary = "discard-boundary"

    form =
      multipart_payload(boundary, [
        %{name: "upload", filename: "discard.txt", content_type: "text/plain", value: "skip me"},
        %{name: "after", value: "visible"}
      ])
      |> Web.FormData.parse(boundary)

    file = Web.FormData.get(form, "upload")
    assert :ok = await(ReadableStream.cancel(Web.File.stream(file), :skip_part))
    assert Web.FormData.get(form, "after") == "visible"
  end

  test "discard on cancel drains tracked sources and reaches subsequent fields" do
    boundary = "tracked-discard-boundary"

    payload =
      multipart_payload(boundary, [
        %{
          name: "upload",
          filename: "discard.txt",
          content_type: "text/plain",
          value: String.duplicate("b", 64)
        },
        %{name: "after", value: "visible"}
      ])

    {stream, _tracker} = tracked_source(byte_chunks(payload))
    form = Web.FormData.parse(stream, boundary)
    file = Web.FormData.get(form, "upload")

    assert :ok = await(ReadableStream.cancel(Web.File.stream(file), :skip_part))
    assert Web.FormData.get(form, "after") == "visible"
  end

  test "live coordinator has and get_all resolve both discovered and later fields" do
    boundary = "rpc-boundary"

    form =
      multipart_payload(boundary, [
        %{name: "first", value: "one"},
        %{name: "upload", filename: "rpc.txt", content_type: "text/plain", value: "payload"},
        %{name: "tail", value: "a"},
        %{name: "tail", value: "b"}
      ])
      |> Web.FormData.parse(boundary)

    assert is_pid(form.coordinator)
    assert Web.FormData.has(form, "first") == true
    assert Web.FormData.has(form, "upload") == true
    file = Web.FormData.get(form, "upload")

    later_values = Task.async(fn -> Web.FormData.get_all(form, "tail") end)

    assert Web.TestBytes.join(Web.File.stream(file)) == "payload"
    assert Task.await(later_values) == ["a", "b"]
  end

  test "malformed header recovery releases the upstream lock" do
    boundary = "recover-boundary"

    stream =
      ReadableStream.from([
        "--#{boundary}\r\n",
        "Content-Disposition: form-data; name=\"field\""
      ])

    assert_raise Web.TypeError, ~r/part headers are incomplete/, fn ->
      Web.FormData.parse(stream, boundary)
    end

    assert_eventually(fn -> ReadableStream.locked?(stream) == false end)
  end

  test "coordinator ignores unrelated messages when no signal subscription is active" do
    boundary = "ignore-message-boundary"
    file_body = String.duplicate("x", 128)

    {stream, _tracker} =
      boundary
      |> multipart_payload([
        %{name: "upload", filename: "x.txt", content_type: "text/plain", value: file_body},
        %{name: "after", value: "ok"}
      ])
      |> byte_chunks()
      |> tracked_source()

    form =
      Web.FormData.parse(stream, boundary)

    file = Web.FormData.get(form, "upload")

    send(form.coordinator, :unrelated_message)

    assert_eventually(fn -> Process.alive?(form.coordinator) end)
    assert Web.TestBytes.join(Web.File.stream(file)) == file_body
    assert Web.FormData.get(form, "after") == "ok"
  end

  test "coordinator ignores unrelated messages while a signal subscription is active" do
    boundary = "ignore-signal-message-boundary"
    controller = Web.AbortController.new()
    file_body = String.duplicate("x", 128)

    {stream, _tracker} =
      boundary
      |> multipart_payload([
        %{name: "upload", filename: "x.txt", content_type: "text/plain", value: file_body},
        %{name: "after", value: "ok"}
      ])
      |> byte_chunks()
      |> tracked_source()

    form =
      Web.FormData.parse(stream, boundary, signal: controller.signal)

    file = Web.FormData.get(form, "upload")

    send(form.coordinator, :unrelated_message)

    assert_eventually(fn -> Process.alive?(form.coordinator) end)
    assert Web.TestBytes.join(Web.File.stream(file)) == file_body
    assert Web.FormData.get(form, "after") == "ok"
  end

  test "false-positive boundary prefixes inside file contents are preserved" do
    boundary = "false-positive-boundary"
    file_body = "abc\r\n--#{boundary}Xstill-file"

    form =
      multipart_payload(boundary, [
        %{name: "upload", filename: "false.txt", content_type: "text/plain", value: file_body}
      ])
      |> Web.FormData.parse(boundary)

    file = Web.FormData.get(form, "upload")
    assert Web.TestBytes.join(Web.File.stream(file)) == file_body
  end

  test "quoted filename parameters unescape quoted-string escapes" do
    boundary = "quoted-name-boundary"

    form =
      multipart_payload(boundary, [
        %{
          name: "upload",
          value: "payload",
          disposition: "form-data; name=\"upload\"; filename=\"a\\\"b.txt\""
        }
      ])
      |> Web.FormData.parse(boundary)

    assert %Web.File{name: "a\"b.txt"} = Web.FormData.get(form, "upload")
  end

  # A part with `filename*` and no `filename` is a field: the parser does
  # not decode the parameter, thus its bytes do not become a file name.
  test "a part with only the parameter filename* is a field" do
    for value <- [
          "iso-8859-1''%A3rates.txt",
          "utf-8''bad%ZZname.txt",
          "not-rfc5987",
          "x-custom''ab%20cd.txt",
          "UTF-8''a%00b%FF%2F",
          "\"..%2F..%2Fx\""
        ] do
      boundary = "filename-star-boundary"

      form =
        multipart_payload(boundary, [
          %{
            name: "upload",
            value: "payload",
            disposition: "form-data; name=\"upload\"; filename*=" <> value
          }
        ])
        |> Web.FormData.parse(boundary)

      assert Web.FormData.get(form, "upload") == "payload", value
    end
  end

  # The rules of the parser that the documentation of `Web.FormData` gives
  # as different from some other parsers.
  test "the last copy of a part header wins, padding is data, and names decode three escapes" do
    parse = fn body -> body |> Web.FormData.parse("B") |> Enum.to_list() end

    assert parse.(
             "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n" <>
               "Content-Disposition: form-data; name=\"b\"\r\n\r\n1\r\n--B--\r\n"
           ) == [["b", "1"]]

    assert parse.(
             "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--B \r\n" <>
               "Content-Disposition: form-data; name=\"c\"\r\n\r\n2\r\n--B--\r\n"
           ) == [["a", "1\r\n--B \r\nContent-Disposition: form-data; name=\"c\"\r\n\r\n2"]]

    assert_raise Web.TypeError, ~r/invalid opening boundary/, fn ->
      parse.("--B \r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--B--\r\n")
    end

    assert parse.(
             "--B\r\nContent-Disposition: form-data; name=\"a%22b%0Ac%0D%41\"\r\n\r\n1\r\n--B--\r\n"
           ) == [["a\"b\nc\r%41", "1"]]
  end

  property "the parameter filename* does not change the entry" do
    star_value = string(Enum.concat([?a..?z, [?%, ?', ?/, ?., ?-, ?\s], ?0..?9]), max_length: 24)

    check all(
            star <- star_value,
            filename <- one_of([constant(nil), string(?a..?z, min_length: 1, max_length: 8)]),
            star_first? <- boolean()
          ) do
      boundary = "filename-star-property"
      star_param = "; filename*=" <> star
      plain_param = if filename, do: "; filename=\"" <> filename <> "\"", else: ""

      params =
        if star_first?, do: star_param <> plain_param, else: plain_param <> star_param

      form =
        multipart_payload(boundary, [
          %{name: "upload", value: "payload", disposition: "form-data; name=\"upload\"" <> params}
        ])
        |> Web.FormData.parse(boundary)

      case filename do
        nil -> assert Web.FormData.get(form, "upload") == "payload"
        name -> assert %Web.File{name: ^name} = Web.FormData.get(form, "upload")
      end
    end
  end

  test "invalid multipart chunk types raise a type error" do
    stream = ReadableStream.from([123])

    assert_raise Web.TypeError, ~r/Multipart stream chunk must be binary/, fn ->
      Web.FormData.parse(stream, "chunks")
    end
  end

  test "multipart parser accepts scripted Uint8Array and iodata chunks" do
    boundary = "scripted-mixed-chunk-boundary"

    payload =
      multipart_payload(boundary, [
        %{name: "field", value: "value"}
      ])

    prefix = binary_part(payload, 0, 8)
    suffix = binary_part(payload, 8, byte_size(payload) - 8)
    uint8 = prefix |> Web.ArrayBuffer.new() |> Web.Uint8Array.new()

    stream = scripted_stream([{:ok, uint8}, {:ok, [suffix]}, :done])
    form = Web.FormData.parse(stream, boundary)

    assert Web.FormData.get(form, "field") == "value"
  end

  test "pre-aborted signals exit immediately without locking or reading the source" do
    {stream, tracker} = tracked_source(byte_chunks("ignored"))
    signal = Web.AbortSignal.abort(:already_aborted)

    # A new stream pulls its source one time, to fill its queue. The test
    # waits for that pull, thus it is not counted as a read of the parser.
    assert_eventually(fn -> source_pulls(tracker) == 1 end)
    pulls_before = settled_source_pulls(stream, tracker)

    assert :already_aborted = catch_exit(Web.FormData.parse(stream, "x", signal: signal))
    assert settled_source_pulls(stream, tracker) == pulls_before
    assert ReadableStream.locked?(stream) == false
  end

  test "tracked partial opening boundaries raise missing opening boundary at EOF" do
    {stream, _tracker} = tracked_source(["--sho"])

    assert_raise Web.TypeError, ~r/missing opening boundary/, fn ->
      Web.FormData.parse(stream, "short-boundary")
    end
  end

  test "invalid header lines raise a type error" do
    payload = "--bad-header\r\nOops\r\n\r\nvalue\r\n--bad-header--\r\n"

    assert_raise Web.TypeError, ~r/invalid header line/, fn ->
      Web.FormData.parse(payload, "bad-header")
    end
  end

  test "source errors while parsing headers propagate" do
    boundary = "header-error-boundary"

    stream =
      erroring_source(
        ["--#{boundary}\r\nContent-Disposition"],
        Web.TypeError.exception("header read failed")
      )

    assert_raise Web.TypeError, "header read failed", fn ->
      Web.FormData.parse(stream, boundary)
    end
  end

  test "generic source errors while parsing headers exit the caller" do
    boundary = "header-generic-error-boundary"

    stream =
      scripted_stream([
        {:ok, "--#{boundary}\r\nContent-Disposition"},
        {:error, :header_weird}
      ])

    assert :header_weird = catch_exit(Web.FormData.parse(stream, boundary))
  end

  test "missing content disposition raises a type error" do
    payload =
      "--missing-disposition\r\n" <>
        "Content-Type: text/plain\r\n\r\n" <>
        "value\r\n" <>
        "--missing-disposition--\r\n"

    assert_raise Web.TypeError, ~r/missing content-disposition/, fn ->
      Web.FormData.parse(payload, "missing-disposition")
    end
  end

  test "non form-data dispositions raise a type error" do
    payload =
      "--attachment-boundary\r\n" <>
        "Content-Disposition: attachment; name=\"file\"\r\n\r\n" <>
        "value\r\n" <>
        "--attachment-boundary--\r\n"

    assert_raise Web.TypeError, ~r/missing form-data disposition/, fn ->
      Web.FormData.parse(payload, "attachment-boundary")
    end
  end

  test "missing disposition names raise a type error" do
    payload =
      "--missing-name\r\n" <>
        "Content-Disposition: form-data; filename=\"x.txt\"\r\n\r\n" <>
        "value\r\n" <>
        "--missing-name--\r\n"

    assert_raise Web.TypeError, ~r/missing disposition name/, fn ->
      Web.FormData.parse(payload, "missing-name")
    end
  end

  # "Parse a multipart/form-data name" of the Fetch Standard gives the
  # bytes between the quotation marks: no bytes is an empty name, not a
  # failure.
  test "an empty disposition name is a name" do
    payload =
      "--empty-name\r\n" <>
        ~s(Content-Disposition: form-data; name=""; filename="x.txt"\r\n\r\n) <>
        "value\r\n" <>
        "--empty-name\r\n" <>
        ~s(Content-Disposition: form-data; name=""\r\n\r\n) <>
        "text\r\n" <>
        "--empty-name--\r\n"

    form = Web.FormData.parse(payload, "empty-name")
    assert [["", %Web.File{name: "x.txt"}], ["", "text"]] = Enum.to_list(form)

    form = Web.FormData.append(Web.FormData.new(), "", "v")
    assert Enum.to_list(await(Web.Response.form_data(Web.Response.new(form)))) == [["", "v"]]
  end

  test "incomplete header blocks raise a type error" do
    payload = "--incomplete\r\nContent-Disposition: form-data; name=\"field\""

    assert_raise Web.TypeError, ~r/part headers are incomplete/, fn ->
      Web.FormData.parse(payload, "incomplete")
    end
  end

  test "missing closing boundaries raise a type error" do
    payload = "--unterminated\r\nContent-Disposition: form-data; name=\"field\"\r\n\r\nvalue"

    assert_raise Web.TypeError, ~r/missing closing boundary/, fn ->
      Web.FormData.parse(payload, "unterminated")
    end
  end

  test "source errors while parsing field bodies propagate" do
    boundary = "field-error-boundary"

    stream =
      erroring_source(
        ["--#{boundary}\r\nContent-Disposition: form-data; name=\"field\"\r\n\r\nvalue"],
        Web.TypeError.exception("field read failed")
      )

    assert_raise Web.TypeError, "field read failed", fn ->
      Web.FormData.parse(stream, boundary)
    end
  end

  test "long truncated field bodies raise missing closing boundary after emitting data" do
    boundary = "long-field-boundary"

    stream =
      scripted_stream([
        {:ok,
         "--#{boundary}\r\nContent-Disposition: form-data; name=\"field\"\r\n\r\n" <>
           String.duplicate("h", 128)},
        :done
      ])

    assert_raise Web.TypeError, ~r/missing closing boundary/, fn ->
      Web.FormData.parse(stream, boundary)
    end
  end

  test "generic source errors while parsing long field bodies exit the caller" do
    boundary = "field-generic-error-boundary"

    stream =
      scripted_stream([
        {:ok,
         "--#{boundary}\r\nContent-Disposition: form-data; name=\"field\"\r\n\r\n" <>
           String.duplicate("i", 128)},
        {:error, :field_weird}
      ])

    assert :field_weird = catch_exit(Web.FormData.parse(stream, boundary))
  end

  test "invalid opening boundaries raise a type error" do
    payload = "--opening-boundary\rBAD"

    assert_raise Web.TypeError, ~r/invalid opening boundary/, fn ->
      Web.FormData.parse(payload, "opening-boundary")
    end
  end

  test "already locked upstream streams raise a type error" do
    stream = ReadableStream.__from__("payload")
    reader = ReadableStream.get_reader(stream)

    assert_raise Web.TypeError, "ReadableStream is already locked", fn ->
      Web.FormData.parse(stream, "locked-boundary")
    end

    assert :ok = ReadableStreamDefaultReader.release_lock(reader)
  end

  test "a body that a body function took raises a type error, with no crash report" do
    stream = ReadableStream.__from__("payload")
    assert await(Web.Response.text(%Web.Response{body: stream})) == "payload"

    log =
      capture_log(fn ->
        assert_raise Web.TypeError, "ReadableStream is already locked", fn ->
          Web.FormData.parse(stream, "used-boundary")
        end
      end)

    refute log =~ "error"
  end

  test "pid signals abort the coordinator and child stream" do
    boundary = "pid-signal-boundary"

    signal_pid =
      spawn(fn ->
        receive do
        end
      end)

    file_body = String.duplicate("p", 128)

    {stream, _tracker} =
      boundary
      |> multipart_payload([
        %{name: "upload", filename: "x.txt", content_type: "text/plain", value: file_body}
      ])
      |> byte_chunks()
      |> tracked_source()

    form = Web.FormData.parse(stream, boundary, signal: signal_pid)

    stream = form |> Web.FormData.get("upload") |> Web.File.stream()
    Process.exit(signal_pid, :pid_signal_abort)

    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
    assert_eventually(fn -> not Process.alive?(stream.controller_pid) end)
  end

  test "a form whose parser stopped raises TypeError for a field that it did not read" do
    boundary = "stopped-parser-boundary"

    {stream, _tracker} =
      boundary
      |> multipart_payload([
        %{name: "first", value: "a"},
        %{name: "second", value: "b"}
      ])
      |> byte_chunks()
      |> tracked_source()

    form = Web.FormData.parse(stream, boundary, signal: :stop_signal)
    send(form.coordinator, {:abort, :stop_signal, :stopped})
    assert_eventually(fn -> not Process.alive?(form.coordinator) end)

    assert_raise Web.TypeError, ~r/not available/, fn -> Web.FormData.get(form, "second") end
    assert_raise Web.TypeError, ~r/not available/, fn -> Enum.to_list(form) end
  end

  test "token signals abort the coordinator and child stream" do
    boundary = "token-signal-boundary"
    file_body = String.duplicate("p", 128)

    {stream, _tracker} =
      boundary
      |> multipart_payload([
        %{name: "upload", filename: "x.txt", content_type: "text/plain", value: file_body}
      ])
      |> byte_chunks()
      |> tracked_source()

    form = Web.FormData.parse(stream, boundary, signal: :token_signal)

    stream = form |> Web.FormData.get("upload") |> Web.File.stream()
    send(form.coordinator, {:abort, :token_signal, :token_abort})

    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
    assert_eventually(fn -> not Process.alive?(stream.controller_pid) end)
  end

  test "abort signals cancel child streams and upstream" do
    boundary = "signal-boundary"
    controller = Web.AbortController.new()
    file_body = String.duplicate("p", 128)

    {stream, tracker} =
      boundary
      |> multipart_payload([
        %{name: "upload", filename: "x.txt", content_type: "text/plain", value: file_body}
      ])
      |> byte_chunks()
      |> tracked_source()

    form = Web.FormData.parse(stream, boundary, signal: controller.signal)

    stream = form |> Web.FormData.get("upload") |> Web.File.stream()
    assert :ok = Web.AbortController.abort(controller, :signal_abort)
    assert_eventually(fn -> source_cancel_reason(tracker) == :signal_abort end)
    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
    assert_eventually(fn -> not Process.alive?(stream.controller_pid) end)
  end

  test "ambient abort signals cancel the coordinator, child stream, and upstream" do
    boundary = "ambient-signal-boundary"
    controller = AbortController.new()
    file_body = String.duplicate("p", 128)
    key = AsyncContext.ambient_signal_key()
    previous = Process.get(key)

    {stream, tracker} =
      boundary
      |> multipart_payload([
        %{name: "upload", filename: "x.txt", content_type: "text/plain", value: file_body}
      ])
      |> byte_chunks()
      |> tracked_source()

    form =
      try do
        Process.put(key, controller.signal)
        Web.FormData.parse(stream, boundary)
      after
        restore_ambient_signal(key, previous)
      end

    file_stream = form |> Web.FormData.get("upload") |> Web.File.stream()

    assert :ok = AbortController.abort(controller, :ambient_abort)
    assert_eventually(fn -> source_cancel_reason(tracker) == :ambient_abort end)
    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
    assert_eventually(fn -> not Process.alive?(file_stream.controller_pid) end)
  end

  test "multiple signal subscriptions ignore unrelated messages and honor explicit abort" do
    boundary = "multi-signal-ignore-boundary"
    explicit = AbortController.new()
    ambient = AbortController.new()
    file_body = String.duplicate("p", 128)
    key = AsyncContext.ambient_signal_key()
    previous = Process.get(key)

    {stream, tracker} =
      boundary
      |> multipart_payload([
        %{name: "upload", filename: "x.txt", content_type: "text/plain", value: file_body}
      ])
      |> byte_chunks()
      |> tracked_source()

    form =
      try do
        Process.put(key, ambient.signal)
        Web.FormData.parse(stream, boundary, signal: explicit.signal)
      after
        restore_ambient_signal(key, previous)
      end

    file_stream = form |> Web.FormData.get("upload") |> Web.File.stream()

    send(form.coordinator, {:unrelated, :message})
    # The coordinator handles the message before this request.
    _state = :sys.get_state(form.coordinator)
    assert Process.alive?(form.coordinator)

    assert :ok = AbortController.abort(explicit, :explicit_abort)
    assert_eventually(fn -> source_cancel_reason(tracker) == :explicit_abort end)
    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
    assert_eventually(fn -> not Process.alive?(file_stream.controller_pid) end)
    _ = AbortController.abort(ambient, :cleanup)
  end

  test "already-aborted explicit signal short-circuits when multiple signals are bound" do
    boundary = "multi-signal-aborted-boundary"
    ambient = AbortController.new()
    explicit = Web.AbortSignal.abort(:already_aborted)
    key = AsyncContext.ambient_signal_key()
    previous = Process.get(key)

    payload =
      multipart_payload(boundary, [
        %{name: "meta", value: "value"}
      ])

    try do
      Process.put(key, ambient.signal)

      assert catch_exit(Web.FormData.parse(payload, boundary, signal: explicit)) ==
               :already_aborted
    after
      restore_ambient_signal(key, previous)
    end

    _ = AbortController.abort(ambient, :cleanup)
  end

  test "token signals without an explicit reason default to aborted" do
    boundary = "token-default-boundary"
    file_body = String.duplicate("p", 128)

    {stream, _tracker} =
      boundary
      |> multipart_payload([
        %{name: "upload", filename: "x.txt", content_type: "text/plain", value: file_body}
      ])
      |> byte_chunks()
      |> tracked_source()

    form = Web.FormData.parse(stream, boundary, signal: :token_default_signal)

    stream = form |> Web.FormData.get("upload") |> Web.File.stream()
    send(form.coordinator, {:abort, :token_default_signal})

    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
    assert_eventually(fn -> not Process.alive?(stream.controller_pid) end)
  end

  test "abort signal process exits abort the coordinator" do
    boundary = "abort-signal-down-boundary"
    controller = Web.AbortController.new()
    file_body = String.duplicate("p", 128)

    {stream, _tracker} =
      boundary
      |> multipart_payload([
        %{name: "upload", filename: "x.txt", content_type: "text/plain", value: file_body}
      ])
      |> byte_chunks()
      |> tracked_source()

    form = Web.FormData.parse(stream, boundary, signal: controller.signal)

    stream = form |> Web.FormData.get("upload") |> Web.File.stream()
    Process.exit(controller.signal.pid, :signal_process_down)

    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
    assert_eventually(fn -> not Process.alive?(stream.controller_pid) end)
  end

  test "abort signal shutdown tuples abort the coordinator" do
    boundary = "abort-signal-shutdown-boundary"
    controller = Web.AbortController.new()
    file_body = String.duplicate("p", 128)

    {stream, _tracker} =
      boundary
      |> multipart_payload([
        %{name: "upload", filename: "x.txt", content_type: "text/plain", value: file_body}
      ])
      |> byte_chunks()
      |> tracked_source()

    form = Web.FormData.parse(stream, boundary, signal: controller.signal)

    stream = form |> Web.FormData.get("upload") |> Web.File.stream()
    Process.exit(controller.signal.pid, {:shutdown, {:aborted, :signal_shutdown}})

    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
    assert_eventually(fn -> not Process.alive?(stream.controller_pid) end)
  end

  test "a get after a cancel of the file stream raises the error of a body with no closing boundary" do
    boundary = "pending-discard-boundary"
    file_body = String.duplicate("a", 128)

    payload =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="upload"; filename="bad.txt"\r\n) <>
        "Content-Type: text/plain\r\n\r\n" <>
        file_body

    {stream, _tracker} = tracked_source(byte_chunks(payload))
    form = Web.FormData.parse(stream, boundary)

    file = Web.FormData.get(form, "upload")
    assert :ok = await(ReadableStream.cancel(Web.File.stream(file), :skip_part))

    assert_raise Web.TypeError, ~r/missing closing boundary/, fn ->
      Web.FormData.get(form, "after")
    end

    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
  end

  test "a get past a file part with no closing boundary raises, and the file stream gets the error" do
    boundary = "buffer-error-boundary"

    payload =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="upload"; filename="bad.txt"\r\n) <>
        "Content-Type: text/plain\r\n\r\n" <>
        String.duplicate("b", 128)

    {stream, _tracker} = tracked_source(byte_chunks(payload))
    form = Web.FormData.parse(stream, boundary)
    file = Web.FormData.get(form, "upload")
    reader = ReadableStream.get_reader(Web.File.stream(file))

    assert_raise Web.TypeError, ~r/missing closing boundary/, fn ->
      Web.FormData.get(form, "after")
    end

    # The stream has the bytes that the get read, and then the error: a
    # reader does not take a short file as complete.
    assert %Web.TypeError{message: message} = read_to_error(reader)
    assert message =~ "missing closing boundary"
  end

  test "a get raises the error of malformed parts after a file, and the file keeps its bytes" do
    boundary = "pending-header-boundary"

    payload =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="upload"; filename="bad.txt"\r\n) <>
        "Content-Type: text/plain\r\n\r\n" <>
        "payload\r\n" <>
        "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="after")

    {stream, _tracker} = tracked_source(byte_chunks(payload))
    form = Web.FormData.parse(stream, boundary)
    file = Web.FormData.get(form, "upload")
    reader = ReadableStream.get_reader(Web.File.stream(file))

    assert_raise Web.TypeError, ~r/part headers are incomplete/, fn ->
      Web.FormData.get(form, "after")
    end

    # The file part was complete before the error: its stream has all its
    # bytes and its end.
    assert read_rest(reader) == "payload"
    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
  end

  test "reading a malformed truncated file errors the child stream" do
    boundary = "truncated-file-boundary"
    file_body = String.duplicate("c", 128)

    payload =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="upload"; filename="bad.txt"\r\n) <>
        "Content-Type: text/plain\r\n\r\n" <>
        file_body

    {stream, _tracker} = tracked_source(byte_chunks(payload))
    form = Web.FormData.parse(stream, boundary)
    file = Web.FormData.get(form, "upload")

    result =
      Task.async(fn ->
        try do
          Web.TestBytes.join(Web.File.stream(file))
        rescue
          error in Web.TypeError -> {:raised, error}
        catch
          :exit, reason -> {:exit, reason}
        end
      end)
      |> Task.await()

    case result do
      {:exit, {{:shutdown, %Web.TypeError{message: message}}, _}} ->
        assert message =~ "missing closing boundary"

      # The child stream stopped before the read.
      {:raised, %Web.TypeError{}} ->
        assert true
    end

    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
  end

  test "source errors while reading file bodies propagate to file readers" do
    boundary = "file-error-boundary"
    file_body = String.duplicate("e", 128)

    payload =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="upload"; filename="bad.txt"\r\n) <>
        "Content-Type: text/plain\r\n\r\n" <>
        file_body

    {stream, _tracker} = tracked_source(byte_chunks(payload))
    form = Web.FormData.parse(stream, boundary)
    file = Web.FormData.get(form, "upload")
    ReadableStream.error(stream.controller_pid, Web.TypeError.exception("file read failed"))

    result =
      Task.async(fn ->
        try do
          {:ok, Web.TestBytes.join(Web.File.stream(file))}
        rescue
          e in Web.TypeError -> {:error, e}
        catch
          :exit, reason -> {:exit, reason}
        end
      end)
      |> Task.await()

    # The read must fail. The form of the failure depends on the time when
    # the child stream gets the error of the source.
    assert match?({:error, %Web.TypeError{}}, result) or match?({:exit, _reason}, result),
           "unexpected result: #{inspect(result)}"

    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
  end

  test "source errors while discarding a cancelled file propagate to a get" do
    boundary = "discard-error-boundary"
    file_body = String.duplicate("f", 128)

    payload =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="upload"; filename="bad.txt"\r\n) <>
        "Content-Type: text/plain\r\n\r\n" <>
        file_body

    {stream, _tracker} = tracked_source(byte_chunks(payload))
    form = Web.FormData.parse(stream, boundary)
    file = Web.FormData.get(form, "upload")

    assert :ok = await(ReadableStream.cancel(Web.File.stream(file), :skip_part))
    ReadableStream.error(stream.controller_pid, Web.TypeError.exception("discard read failed"))

    assert_raise Web.TypeError, "discard read failed", fn ->
      Web.FormData.get(form, "after")
    end
  end

  test "calling a dead coordinator raises TypeError in the caller" do
    boundary = "dead-coordinator-boundary"

    form =
      multipart_payload(boundary, [
        %{name: "field", value: "ok"}
      ])
      |> Web.FormData.parse(boundary)

    assert :ok = cancel_form(form, :normal)
    assert_raise Web.TypeError, ~r/not available/, fn -> Web.FormData.get(form, "field") end
  end

  test "cancel with nil or normal reason does not cancel the upstream source" do
    boundary = "nil-normal-cancel-boundary"

    payload =
      multipart_payload(boundary, [
        %{
          name: "upload",
          filename: "cancel.txt",
          content_type: "text/plain",
          value: String.duplicate("d", 64)
        }
      ])

    {stream_a, tracker_a} = tracked_source(byte_chunks(payload))
    form_a = Web.FormData.parse(stream_a, boundary)
    _file_a = Web.FormData.get(form_a, "upload")

    assert :ok = cancel_form(form_a, nil)
    assert source_cancel_reason(tracker_a) == nil
    assert_eventually(fn -> not Process.alive?(form_a.coordinator) end)

    {stream_b, tracker_b} = tracked_source(byte_chunks(payload))
    form_b = Web.FormData.parse(stream_b, boundary)
    _file_b = Web.FormData.get(form_b, "upload")

    assert :ok = cancel_form(form_b, :normal)
    assert source_cancel_reason(tracker_b) == nil
    assert_eventually(fn -> not Process.alive?(form_b.coordinator) end)
  end

  test "parser child_pull closes controllers for stale and discarded pulls" do
    boundary = "child-pull-close-boundary"

    form =
      multipart_payload(boundary, [
        %{
          name: "upload",
          filename: "x.txt",
          content_type: "text/plain",
          value: String.duplicate("g", 64)
        }
      ])
      |> Web.FormData.parse(boundary)

    _file = Web.FormData.get(form, "upload")

    stale_stream = ReadableStream.new()
    stale_reader = ReadableStream.get_reader(stale_stream)

    assert :ok =
             Web.FormData.Parser.child_pull(
               form.coordinator,
               999,
               :atomics.new(1, []),
               %Web.ReadableStreamDefaultController{pid: stale_stream.controller_pid}
             )

    assert :done = StreamEngine.read(stale_stream.controller_pid)
    assert :ok = ReadableStreamDefaultReader.release_lock(stale_reader)

    discarded_stream = ReadableStream.new()
    discarded_reader = ReadableStream.get_reader(discarded_stream)

    assert :ok = Web.FormData.Parser.child_cancel(form.coordinator, 1, :skip_part)

    assert :ok =
             Web.FormData.Parser.child_pull(
               form.coordinator,
               1,
               :atomics.new(1, []),
               %Web.ReadableStreamDefaultController{pid: discarded_stream.controller_pid}
             )

    assert :done = StreamEngine.read(discarded_stream.controller_pid)
    assert :ok = ReadableStreamDefaultReader.release_lock(discarded_reader)
  end

  test "parser child_pull closes controllers after parsing is done, and errors them after a stop" do
    boundary = "child-pull-done-boundary"

    form =
      multipart_payload(boundary, [
        %{name: "field", value: "ok"}
      ])
      |> Web.FormData.parse(boundary)

    closed_stream = ReadableStream.new()
    closed_reader = ReadableStream.get_reader(closed_stream)

    assert :ok =
             Web.FormData.Parser.child_pull(
               form.coordinator,
               1,
               :atomics.new(1, []),
               %Web.ReadableStreamDefaultController{pid: closed_stream.controller_pid}
             )

    assert :done = StreamEngine.read(closed_stream.controller_pid)
    assert :ok = ReadableStreamDefaultReader.release_lock(closed_reader)

    # A coordinator that is gone cannot give the rest of a file part: the
    # stream gets an error, not an end, thus a reader does not take a short
    # file as complete. The stream ends, thus it does not stay.
    cancel_form(form, :done)

    assert_eventually(fn -> not Process.alive?(form.coordinator) end)

    dead_stream = ReadableStream.new()
    dead_reader = ReadableStream.get_reader(dead_stream)

    assert :ok =
             Web.FormData.Parser.child_pull(
               form.coordinator,
               1,
               :atomics.new(1, []),
               %Web.ReadableStreamDefaultController{pid: dead_stream.controller_pid}
             )

    assert {:error, {:errored, %Web.TypeError{message: "The form data is not available." <> _}}} =
             StreamEngine.read(dead_stream.controller_pid)

    assert :ok = ReadableStreamDefaultReader.release_lock(dead_reader)
  end

  test "parser child_pull closes controllers for explicitly discarded active files" do
    boundary = "child-pull-discard-boundary"

    payload =
      multipart_payload(boundary, [
        %{
          name: "upload",
          filename: "x.txt",
          content_type: "text/plain",
          value: String.duplicate("z", 64)
        }
      ])

    {stream, _tracker} = tracked_source(byte_chunks(payload))
    form = Web.FormData.parse(stream, boundary)
    _file = Web.FormData.get(form, "upload")

    closed_stream = ReadableStream.new()
    closed_reader = ReadableStream.get_reader(closed_stream)

    assert :ok = Web.FormData.Parser.child_cancel(form.coordinator, 1, :skip_part)

    assert :ok =
             Web.FormData.Parser.child_pull(
               form.coordinator,
               1,
               :atomics.new(1, []),
               %Web.ReadableStreamDefaultController{pid: closed_stream.controller_pid}
             )

    assert :done = StreamEngine.read(closed_stream.controller_pid)
    assert :ok = ReadableStreamDefaultReader.release_lock(closed_reader)
  end

  test "parser helper calls exit on shutdown and generic call failures" do
    shutdown_pid = crash_on_call({:shutdown, :call_failed})
    generic_pid = crash_on_call(:call_failed)

    assert :call_failed = catch_exit(Web.FormData.Parser.get(shutdown_pid, "field"))
    assert {:call_failed, _} = catch_exit(Web.FormData.Parser.get(generic_pid, "field"))
  end

  test "parser helper calls exit when a gen_statem shuts down during the call" do
    {:ok, pid} = ShutdownCallMachine.start_link()

    assert :call_failed = catch_exit(Web.FormData.Parser.get(pid, "field"))
  end

  test "parser helper catches bare shutdown exits from linked gen_statem calls" do
    parent = self()

    spawn(fn ->
      Process.flag(:trap_exit, true)
      {:ok, pid} = :gen_statem.start_link(ShutdownCallMachine, :ok, [])
      send(parent, {:linked_shutdown_result, catch_exit(Web.FormData.Parser.get(pid, "field"))})
    end)

    assert_receive {:linked_shutdown_result, :call_failed}
  end

  test "parse exits when the source controller crashes during reader acquisition" do
    stream = %ReadableStream{controller_pid: crash_on_call(:reader_crash)}

    assert {:reader_crash, _} = catch_exit(Web.FormData.parse(stream, "reader-crash-boundary"))
  end

  test "parser start_link returns an error when startup crashes before replying" do
    capture_log(fn ->
      assert {:error, :function_clause} =
               Web.FormData.Parser.start_link(:invalid_source, "bad-boundary")
    end)
  end

  test "parser start_link returns an error when the owner helper crashes before replying" do
    stream = ReadableStream.__from__("")
    handler = CrashReport.attach(self())

    try do
      capture_log(fn ->
        assert {:error, _reason} =
                 Web.FormData.Parser.start_link(stream, "owner-crash-boundary", owner: 123)

        # The helper fails on purpose. The emulator gives its report to the
        # logger later: the test waits for the report in this capture.
        assert_receive {:crash_report, %{level: :error}}, 5_000
      end)
    after
      CrashReport.detach(handler)
    end
  end

  test "parser terminate normalizes normal and custom stop reasons" do
    data = %{
      signal_subscription: nil,
      current_file: nil,
      source_lock_released?: true,
      source_pid: self()
    }

    assert :ok = Web.FormData.Parser.terminate(:normal, :running, data)
    assert :ok = Web.FormData.Parser.terminate(:custom_stop, :running, data)
  end

  property "parses randomized chunked multipart text payloads" do
    check all(
            first <- string(:alphanumeric, min_length: 1, max_length: 32),
            second <- string(:alphanumeric, min_length: 1, max_length: 32),
            chunk_sizes <- list_of(integer(1..9), min_length: 1, max_length: 12)
          ) do
      boundary = "----prop-boundary"

      payload =
        multipart_payload(boundary, [
          %{name: "a", value: first},
          %{name: "b", value: second}
        ])

      stream = payload |> chunk_binary(chunk_sizes) |> ReadableStream.from()
      form_data = Web.FormData.parse(stream, boundary)

      assert Web.FormData.get(form_data, "a") == first
      assert Web.FormData.get(form_data, "b") == second
    end
  end

  test "boundary split exactly across chunks parses correctly" do
    boundary = "split-boundary"

    payload =
      multipart_payload(boundary, [
        %{name: "k", value: "v"}
      ])

    marker = "--" <> boundary <> "\r\n"
    split_at = byte_size(marker) - 1

    <<left::binary-size(^split_at), right::binary>> = payload
    stream = ReadableStream.from([left, right])

    parsed = Web.FormData.parse(stream, boundary)
    assert Web.FormData.get(parsed, "k") == "v"
  end

  test "all one-byte chunks preserve file routing and trailing field discovery" do
    boundary = "one-byte-boundary"

    payload =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="upload"; filename="tiny.txt"\r\n) <>
        "Content-Type: text/plain\r\n\r\n" <>
        "abc\r\n" <>
        "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="after"\r\n\r\n) <>
        "done\r\n" <>
        "--#{boundary}--\r\n"

    parsed = Web.FormData.parse(ReadableStream.from(byte_chunks(payload)), boundary)

    assert %Web.File{name: "tiny.txt"} = file = Web.FormData.get(parsed, "upload")
    assert Web.TestBytes.join(Web.File.stream(file)) == "abc"
    assert Web.FormData.get(parsed, "after") == "done"
  end

  property "micro chunker preserves 10KB file payloads one byte at a time" do
    check all(payload <- string(:alphanumeric, length: 10_240), max_runs: 5) do
      boundary = "micro-boundary"

      multipart =
        multipart_payload(boundary, [
          %{name: "upload", filename: "tenk.txt", content_type: "text/plain", value: payload},
          %{name: "tail", value: "ok"}
        ])

      form = Web.FormData.parse(ReadableStream.from(byte_chunks(multipart)), boundary)
      file = Web.FormData.get(form, "upload")

      assert Web.TestBytes.join(Web.File.stream(file)) == payload
      assert Web.FormData.get(form, "tail") == "ok"
    end
  end

  # ---------------------------------------------------------------------------
  # The boundary, the part headers, the field values, and the chunks
  # ---------------------------------------------------------------------------

  describe "the limits and the decode of a multipart body" do
    # RFC 2046, section 5.1.1, and RFC 7578: a boundary has 1 to 70
    # characters, and its last character is not a space. A space before
    # stays: the boundary is the value of the parameter with no change.
    test "parse takes a boundary of 1 to 70 bytes, and raises TypeError for a different size" do
      for boundary <- ["b", " b", "a b", String.duplicate("b", 70)] do
        payload = multipart_payload(boundary, [%{name: "a", value: "v"}])
        assert Web.FormData.get(Web.FormData.parse(payload, boundary), "a") == "v"
      end

      for boundary <- ["", "  ", "b ", String.duplicate("b", 71), String.duplicate("b", 10_000)] do
        stream = ReadableStream.from(["--b--\r\n"])

        assert_raise Web.TypeError, ~r/must have 1 to 70 bytes|must not end with a space/, fn ->
          Web.FormData.parse(stream, boundary)
        end

        # The parse does not take the lock of the source.
        refute ReadableStream.locked?(stream)
      end
    end

    test "a part header that is not UTF-8 raises TypeError, with no crash report" do
      boundary = "header-utf8-boundary"
      bad_name = <<"n", 0xFF>>
      bad_file = <<"f", 0xC3, ".txt">>

      log =
        capture_log(fn ->
          # The first part: the parse finds its headers before it returns.
          payload = multipart_payload(boundary, [%{name: bad_name, value: "v"}])

          assert_raise Web.TypeError, ~r/a part header is not UTF-8/, fn ->
            Web.FormData.parse(payload, boundary)
          end

          # A part after a file part: the parse stops at the file part. Then
          # a get, and the iteration, raise.
          for bad_part <- [
                %{name: bad_name, value: "w"},
                %{name: "f", filename: bad_file, value: "x"}
              ] do
            payload =
              multipart_payload(boundary, [
                %{name: "a", filename: "a.txt", value: "v"},
                bad_part
              ])

            form = Web.FormData.parse(payload, boundary)

            assert_raise Web.TypeError, ~r/a part header is not UTF-8/, fn ->
              Web.FormData.get(form, "missing")
            end

            form = Web.FormData.parse(payload, boundary)

            assert_raise Web.TypeError, ~r/a part header is not UTF-8/, fn ->
              Enum.to_list(form)
            end
          end
        end)

      # The tests of other modules run at the same time, and the log can
      # have their reports. Thus the checks find only a crash, or a report
      # of the error of this test.
      refute log =~ "terminating"
      refute log =~ "raised an exception"
      refute log =~ "not UTF-8"
    end

    # The steps of `formData()` of the Fetch Standard: the value of a field
    # is the UTF-8 decode without BOM of its bytes. The bytes of a file stay
    # as they are.
    property "the value of a field is the UTF-8 decode of its bytes, and a file keeps its bytes" do
      boundary = "decode-boundary"

      check all(
              bytes <-
                one_of([
                  binary(),
                  map(binary(), &(<<0xEF, 0xBB, 0xBF>> <> &1)),
                  map(
                    list_of(member_of([<<0xC3>>, <<0xA9>>, <<0xED, 0xA0, 0x80>>, "a"])),
                    &Enum.join/1
                  )
                ]),
              :binary.match(bytes, "\r\n--" <> boundary) == :nomatch
            ) do
        payload =
          multipart_payload(boundary, [
            %{name: "field", value: bytes},
            %{name: "upload", filename: "f.bin", value: bytes}
          ])

        form = Web.FormData.parse(payload, boundary)
        assert Web.FormData.get(form, "field") == String.replace_invalid(bytes, "�")
        assert read_file(Web.FormData.get(form, "upload")) == {:ok, bytes}
      end
    end

    # The parser finds the same parts in each split of the body into
    # chunks: a delimiter that is split, a "\r\n--" and the boundary with
    # other bytes after it (data, not a delimiter), and a body that is not
    # valid.
    property "the result of a parse does not depend on the chunks of the body" do
      boundary = "Bx"

      check all(
              parts <- list_of(form_part(), min_length: 1, max_length: 4),
              mutation <- body_mutation(),
              sizes <- list_of(integer(1..12), min_length: 1, max_length: 20),
              max_runs: 200
            ) do
        payload = parts |> then(&multipart_payload(boundary, &1)) |> mutate(mutation)
        names = parts |> Enum.map(& &1.name) |> Enum.uniq()
        chunks = chunk_binary(payload, sizes)

        assert iteration_outcome(chunks, boundary) == iteration_outcome([payload], boundary)
        assert get_outcome(chunks, boundary, names) == get_outcome([payload], boundary, names)
      end
    end
  end

  # A part with a value that has many false delimiters: "\r\n--" and the
  # boundary "Bx", with other bytes after it.
  defp form_part do
    gen all(
          name <- member_of(["a", "b"]),
          file? <- boolean(),
          pieces <- list_of(member_of(["\r\n--Bx", "\r\n--B", "\r\n", "-", "x", "\r", "Bx-"]))
        ) do
      value = Enum.join(pieces)

      if file?,
        do: %{name: name, filename: "f.bin", value: value},
        else: %{name: name, value: value}
    end
  end

  # A body that is not valid: a cut, or a byte that changes.
  defp body_mutation do
    frequency([
      {3, constant(:none)},
      {1, tuple({constant(:cut), integer(0..10_000)})},
      {1, tuple({constant(:flip), integer(0..10_000), integer(0..255)})}
    ])
  end

  defp mutate(payload, :none), do: payload
  defp mutate(payload, {:cut, at}), do: binary_part(payload, 0, rem(at, byte_size(payload)))

  defp mutate(payload, {:flip, at, byte}) do
    at = rem(at, byte_size(payload))
    <<before::binary-size(^at), _old, rest::binary>> = payload
    <<before::binary, byte, rest::binary>>
  end

  # The entries of an iteration. The iteration reads each file before the
  # next entry. A parse that fails gives a TypeError. Its message can
  # change with the time of a pull of the file stream: the pull or the
  # call can find the failure first. Thus the outcome has only the kind of
  # the failure.
  defp iteration_outcome(chunks, boundary) do
    form = Web.FormData.parse(ReadableStream.from(chunks), boundary)
    {:ok, Enum.map(form, fn [name, value] -> {name, entry_outcome(value)} end)}
  rescue
    Web.TypeError -> :type_error
  end

  # The values of a get of each name. A get goes past the file parts.
  defp get_outcome(chunks, boundary, names) do
    form = Web.FormData.parse(ReadableStream.from(chunks), boundary)

    values =
      for name <- names, do: {name, Enum.map(Web.FormData.get_all(form, name), &entry_outcome/1)}

    {:ok, values}
  rescue
    Web.TypeError -> :type_error
  end

  defp entry_outcome(%Web.File{} = file) do
    case read_file(file) do
      {:ok, bytes} -> {:file, bytes}
      {:error, _reason} -> :file_error
    end
  end

  defp entry_outcome(value), do: value

  test "multipart parser implementation is no longer public" do
    assert Code.ensure_loaded?(Web.Multipart.Parser) == false
  end

  # ---------------------------------------------------------------------------
  # Enumerable protocol coverage
  # ---------------------------------------------------------------------------

  test "Enumerable count and member? on static form fall back to linear scan" do
    form =
      Web.FormData.new()
      |> Web.FormData.append("a", "1")
      |> Web.FormData.append("b", "2")

    # These call Enumerable.count/1 and Enumerable.member?/2 which return
    # {:error, __MODULE__}, causing Enum to fall back to reduce-based counting.
    assert Enum.count(form) == 2
    assert Enum.member?(form, ["a", "1"]) == true
    assert Enum.member?(form, ["missing", "x"]) == false
    # Enum.slice uses Enumerable.slice/1 → {:error, __MODULE__} → linear fallback
    assert Enum.slice(form, 0, 1) == [["a", "1"]]
  end

  test "Enumerable iterate static form via Enum.to_list" do
    form =
      Web.FormData.new()
      |> Web.FormData.append("x", "hello")
      |> Web.FormData.append("y", "world")

    assert Enum.to_list(form) == [["x", "hello"], ["y", "world"]]
  end

  test "Enumerable early termination (halt) on live form via Enum.take" do
    boundary = "enum-take-boundary"

    form =
      multipart_payload(boundary, [
        %{name: "a", value: "1"},
        %{name: "b", value: "2"},
        %{name: "c", value: "3"}
      ])
      |> Web.FormData.parse(boundary)

    assert Enum.take(form, 1) == [["a", "1"]]

    cancel_form(form)
  end

  test "Enumerable suspend path on live form via Stream.zip" do
    boundary = "stream-zip-boundary"

    form =
      multipart_payload(boundary, [
        %{name: "a", value: "1"},
        %{name: "b", value: "2"}
      ])
      |> Web.FormData.parse(boundary)

    # Stream.zip triggers the {:suspend, acc} path in Enumerable.reduce/3
    # as it interleaves two producers.
    result = Stream.zip(form, [:x, :y]) |> Enum.to_list()
    assert result == [{["a", "1"], :x}, {["b", "2"], :y}]

    cancel_form(form)
  end

  test "Collectable builds static forms from tuple and list entries" do
    form =
      Enum.into(
        [{"a", "1"}, ["b", "2"]],
        %{Web.FormData.new() | boundary: "collect-static-boundary"}
      )

    assert Web.FormData.get(form, "a") == "1"
    assert Web.FormData.get(form, "b") == "2"
  end

  test "Collectable materializes live forms on completion" do
    boundary = "collect-live-boundary"

    live_form =
      multipart_payload(boundary, [
        %{name: "existing", value: "1"}
      ])
      |> Web.FormData.parse(boundary)

    collected = Enum.into([{"added", "2"}], live_form)

    assert collected.coordinator == nil
    assert Web.FormData.get(collected, "existing") == "1"
    assert Web.FormData.get(collected, "added") == "2"
  end

  test "Collectable raises on invalid entries and halts cleanly on upstream errors" do
    assert_raise ArgumentError,
                 ~r/Web\.FormData collectable expects \{name, value\} or \[name, value\]/,
                 fn ->
                   Enum.into([:bad], Web.FormData.new())
                 end

    stream =
      Stream.concat(
        [{"ok", "1"}],
        Stream.map([:boom], fn _ -> raise "collectable source failed" end)
      )

    assert_raise RuntimeError, "collectable source failed", fn ->
      Enum.into(stream, Web.FormData.new())
    end
  end

  # `Enum.into/2` adds its entries in one step at the end. The result and
  # the errors are those of a loop of `append/3`, also for a live form:
  # the first entry reads the rest of the body, and an `Enum.into/2` with
  # no entries reads it at the end.
  # The struct keeps the entries in the reverse sequence, thus `append/4`
  # costs constant time. Each result must be the result of the plain list
  # of the XMLHttpRequest Standard, also for a live form that a change
  # reads first.
  property "each operation gives the results of the entries as a plain list" do
    file = Web.File.new(["bytes"], "f.txt", type: "text/plain", last_modified: 1)
    name = member_of(["a", "b", "c"])
    value = one_of([string(:alphanumeric, max_length: 3), constant(file)])

    operation =
      one_of([
        tuple({constant(:append), name, value}),
        tuple({constant(:set), name, value}),
        tuple({constant(:delete), name})
      ])

    check all(
            initial <- list_of(tuple({name, string(:alphanumeric, max_length: 3)}), max_length: 4),
            operations <- list_of(operation, max_length: 25),
            live? <- boolean(),
            max_runs: 200
          ) do
      form =
        if live?,
          do: Web.FormData.parse(collect_body(initial), "B"),
          else: Enum.reduce(initial, Web.FormData.new(), &append_entry/2)

      {form, list} =
        Enum.reduce(operations, {form, initial}, fn
          {:append, name, value}, {form, list} ->
            {Web.FormData.append(form, name, value), list ++ [{name, value}]}

          {:set, name, value}, {form, list} ->
            {Web.FormData.set(form, name, value), model_set(list, name, value)}

          {:delete, name}, {form, list} ->
            {Web.FormData.delete(form, name), Enum.reject(list, &(elem(&1, 0) == name))}
        end)

      for name <- ["a", "b", "c", "x"] do
        values = for {^name, value} <- list, do: value
        assert Web.FormData.get(form, name) == List.first(values)
        assert Web.FormData.get_all(form, name) == values
        assert Web.FormData.has(form, name) == (values != [])
      end

      assert Enum.to_list(form) == Enum.map(list, &Tuple.to_list/1)
      assert form |> Web.FormData.keys() |> Enum.to_list() == Enum.map(list, &elem(&1, 0))
      assert form |> Web.FormData.values() |> Enum.to_list() == Enum.map(list, &elem(&1, 1))

      if operations != [] do
        assert inspect(form) ==
                 inspect_any(%Web.FormData{entries: list, boundary: form.boundary})

        assert form |> Encoder.encode() |> Enum.join() ==
                 model_encode(list, form.boundary)
      end

      cancel_form(form)
    end
  end

  defp model_set(list, name, value) do
    case Enum.split_while(list, &(elem(&1, 0) != name)) do
      {before, []} ->
        before ++ [{name, value}]

      {before, [_first | rest]} ->
        before ++ [{name, value} | Enum.reject(rest, &(elem(&1, 0) == name))]
    end
  end

  # The `multipart/form-data` encoding of the HTML Standard, for names and
  # values with no character to escape.
  defp model_encode(list, boundary) do
    parts =
      for {name, value} <- list do
        disposition = "--#{boundary}\r\nContent-Disposition: form-data; name=\"#{name}\""

        case value do
          %Web.File{} = file ->
            [
              disposition,
              "; filename=\"#{file.name}\"\r\nContent-Type: #{file.type}\r\n\r\n",
              Web.Blob.to_binary(file),
              "\r\n"
            ]

          text ->
            [disposition, "\r\n\r\n", text, "\r\n"]
        end
      end

    IO.iodata_to_binary([parts, "--#{boundary}--\r\n"])
  end

  # The `Inspect` of a struct with no implementation of its own. Elixir
  # 1.19 and later give the document with the options.
  defp inspect_any(struct) do
    doc =
      case Inspect.Any.inspect(struct, Inspect.Opts.new([])) do
        {doc, %Inspect.Opts{}} -> doc
        doc -> doc
      end

    doc |> Inspect.Algebra.format(:infinity) |> IO.iodata_to_binary()
  end

  property "Enum.into/2 gives the form and the error of a loop of append/3" do
    check all(
            initial <- list_of(collect_entry(), max_length: 4),
            items <- list_of(collect_item(), max_length: 8),
            live? <- boolean(),
            raise_at <- one_of([constant(nil), integer(0..8)])
          ) do
      items = with_source_error(items, raise_at)

      {collected, reference} =
        if live? do
          body = collect_body(initial)
          collected = Web.FormData.parse(body, "B")
          # Each parse gives a new random boundary.
          {collected, %{Web.FormData.parse(body, "B") | boundary: collected.boundary}}
        else
          form = Enum.reduce(initial, Web.FormData.new(), &append_entry/2)
          {form, form}
        end

      outcome = collect_outcome(fn -> Enum.into(items, collected) end)
      expected = collect_outcome(fn -> append_each(items, reference) end)
      assert outcome == expected

      cancel_form(collected)
      cancel_form(reference)
    end
  end

  test "Enum.into/2 reads the body of a live form at its first entry, as append/4" do
    boundary = "collect-order-boundary"

    # The parse stops at the headers of the file part. The body has no close
    # delimiter.
    live_form = fn ->
      [
        "--#{boundary}\r\nContent-Disposition: form-data; name=\"f\"; filename=\"f.txt\"\r\n",
        "\r\nbytes\r\n--#{boundary}\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1"
      ]
      |> ReadableStream.from()
      |> Web.FormData.parse(boundary)
    end

    # The first entry reads the rest of the body: the parse fails before
    # the conversion of the name of the second entry.
    for into <- [
          fn form -> Enum.into([{"b", "2"}, {%{}, "3"}], form) end,
          fn form ->
            form |> Web.FormData.append("b", "2") |> Web.FormData.append(%{}, "3")
          end
        ] do
      assert_raise Web.TypeError, ~r/missing closing boundary/, fn -> into.(live_form.()) end
    end

    # An item that is not a pair raises before the read of the body.
    form = live_form.()

    assert_raise ArgumentError, fn -> Enum.into([:bad], form) end
    assert Process.alive?(form.coordinator)
    cancel_form(form)
  end

  test "Parser.entries/1 materializes live forms and serves concurrent callers" do
    boundary = "parser-entries-boundary"

    payload =
      multipart_payload(boundary, [
        %{name: "field", value: "1"},
        %{name: "upload", filename: "file.txt", content_type: "text/plain", value: "payload"},
        %{name: "after", value: "done"}
      ])

    split_marker = "--#{boundary}\r\nContent-Disposition: form-data; name=\"upload\""
    {split_at, _} = :binary.match(payload, split_marker)
    first_chunk = binary_part(payload, 0, split_at)
    second_chunk = binary_part(payload, split_at, byte_size(payload) - split_at)

    parent = self()
    {:ok, pull_state} = Agent.start_link(fn -> :blocked end)

    stream =
      ReadableStream.new(%{
        start: fn controller ->
          Web.ReadableStreamDefaultController.enqueue(controller, first_chunk)
        end,
        pull: fn controller ->
          case Agent.get_and_update(pull_state, fn
                 :blocked -> {:blocked, :released}
                 :released -> {:released, :done}
                 :done -> {:done, :done}
               end) do
            :blocked ->
              send(parent, :parser_entries_pull)
              Web.ReadableStreamDefaultController.enqueue(controller, second_chunk)

            :released ->
              Web.ReadableStreamDefaultController.close(controller)

            :done ->
              Web.ReadableStreamDefaultController.close(controller)
          end
        end
      })

    form = Web.FormData.parse(stream, boundary)
    coordinator = form.coordinator

    # The coordinator is suspended. Thus the calls of the two tasks are in
    # its mailbox in a known sequence, before it handles one of them.
    :erlang.suspend_process(coordinator)
    waiter = Task.async(fn -> Web.FormData.Parser.entries(coordinator) end)
    assert_receive :parser_entries_pull
    assert_eventually(fn -> call_queued?(coordinator, waiter.pid) end)

    concurrent_waiter = Task.async(fn -> Web.FormData.Parser.entries(coordinator) end)
    assert_eventually(fn -> call_queued?(coordinator, concurrent_waiter.pid) end)
    :erlang.resume_process(coordinator)
    entries = Web.FormData.Parser.entries(coordinator)

    # The first call reads the rest of the body for each caller. No caller
    # got the file before: the file has all its bytes in memory, and no
    # stream.
    assert [
             {"field", "1"},
             {"upload", %Web.File{name: "file.txt", stream: nil} = file},
             {"after", "done"}
           ] = Task.await(waiter)

    assert [{"field", "1"}, {"upload", ^file}, {"after", "done"}] = Task.await(concurrent_waiter)
    assert [{"field", "1"}, {"upload", ^file}, {"after", "done"}] = entries
    assert await(Web.Blob.text(file)) == "payload"
  end

  test "drain_live keeps the bytes of a file part that no process read" do
    boundary = "drain-undiscovered-file-boundary"

    # The parse stops at the headers of the file part. The body comes one
    # byte at a time, thus the file stream has a part of the bytes at most.
    # The append puts the rest of the bytes in the queue of the stream.
    form =
      multipart_payload(boundary, [
        %{name: "field1", value: "val1"},
        %{name: "upload", filename: "f.txt", content_type: "text/plain", value: "file-content"},
        %{name: "after", value: "done"}
      ])
      |> byte_chunks()
      |> ReadableStream.from()
      |> Web.FormData.parse(boundary)

    appended = Web.FormData.append(form, "extra", "extra_val")

    assert Web.FormData.get(appended, "field1") == "val1"
    assert Web.FormData.get(appended, "after") == "done"
    assert Web.FormData.get(appended, "extra") == "extra_val"
    assert %Web.File{name: "f.txt", size: 12} = file = Web.FormData.get(appended, "upload")
    assert await(Web.Blob.text(file)) == "file-content"
  end

  test "Enumerable top-level halt and suspend pass-through on live form" do
    boundary = "enum-passthrough-boundary"

    form =
      multipart_payload(boundary, [%{name: "a", value: "1"}, %{name: "b", value: "2"}])
      |> Web.FormData.parse(boundary)

    # Top-level halt pass-through: required by the Enumerable protocol contract
    assert {:halted, :sentinel} =
             Enumerable.reduce(form, {:halt, :sentinel}, fn _, acc -> {:cont, acc} end)

    # Top-level suspend pass-through: used by Stream.zip / Stream.resource internals
    {:suspended, :sentinel, cont} =
      Enumerable.reduce(form, {:suspend, :sentinel}, fn _, acc -> {:cont, acc} end)

    # Resuming from suspended state completes normally
    {:done, _} = cont.({:cont, :sentinel})

    cancel_form(form)
  end

  test "drain_live with two file parts covers materializing-mode header parse" do
    boundary = "drain-two-files-boundary"

    form =
      multipart_payload(boundary, [
        %{name: "file1", filename: "f1.txt", content_type: "text/plain", value: "content1"},
        %{name: "file2", filename: "f2.txt", content_type: "text/plain", value: "content2"},
        %{name: "after", value: "done"}
      ])
      |> byte_chunks()
      |> ReadableStream.from()
      |> Web.FormData.parse(boundary)

    # The parser waits in the bytes of file1, which has a stream.
    _file = Web.FormData.get(form, "file1")

    # The append puts the bytes of file1 in the queue of its stream. The
    # append finds file2: the file has its bytes in memory, and no stream.
    result = Web.FormData.append(form, "extra", "val")

    assert Web.FormData.get(result, "after") == "done"
    assert Web.FormData.get(result, "extra") == "val"
    assert %Web.File{name: "f1.txt", size: 8} = file1 = Web.FormData.get(result, "file1")
    assert await(Web.Blob.text(file1)) == "content1"

    assert %Web.File{name: "f2.txt", size: 8, stream: nil, type: "text/plain"} =
             file2 = Web.FormData.get(result, "file2")

    assert Web.Blob.to_binary(file2) == "content2"
    assert await(Web.Blob.text(file2)) == "content2"
  end

  test "drain_live on truncated file propagates upstream error (L418)" do
    boundary = "drain-error-boundary"

    truncated_payload =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="upload"; filename="trunc.bin"\r\n) <>
        "Content-Type: application/octet-stream\r\n\r\n" <>
        String.duplicate("e", 64)

    form = Web.FormData.parse(truncated_payload, boundary)
    assert Process.alive?(form.coordinator)

    # Mutation triggers drain_live → Parser.materialize → hits EOF during file drain
    assert_raise Web.TypeError, ~r/missing closing boundary/, fn ->
      Web.FormData.append(form, "extra", "value")
    end
  end

  # ---------------------------------------------------------------------------
  # Micro-chunker stress tests (property-based)
  #
  # Feed valid multipart data one byte at a time, then verify Enumerable
  # iteration produces results identical to the source. This exercises every
  # possible split position for the sliding-window boundary scanner.
  # ---------------------------------------------------------------------------

  property "byte-by-byte field parsing: Enum.to_list matches source exactly" do
    check all(
            fields <-
              list_of(
                tuple(
                  {string(:alphanumeric, min_length: 1, max_length: 20),
                   string(:alphanumeric, min_length: 0, max_length: 50)}
                ),
                max_length: 8
              ),
            max_runs: 100
          ) do
      boundary = "prop-boundary"
      parts = Enum.map(fields, fn {name, value} -> %{name: name, value: value} end)
      payload = multipart_payload(boundary, parts)

      form =
        payload
        |> byte_chunks()
        |> ReadableStream.from()
        |> Web.FormData.parse(boundary)

      result = Enum.to_list(form)
      cancel_form(form)

      expected = Enum.map(fields, fn {name, value} -> [name, value] end)
      assert result == expected
    end
  end

  property "byte-by-byte file parsing: inline stream reading matches source" do
    check all(
            files <-
              list_of(
                tuple(
                  {string(:alphanumeric, min_length: 1, max_length: 10),
                   string(:alphanumeric, min_length: 1, max_length: 10),
                   string(:alphanumeric, min_length: 0, max_length: 100)}
                ),
                max_length: 4
              ),
            max_runs: 50
          ) do
      boundary = "prop-file-boundary"

      parts =
        Enum.map(files, fn {name, filename, content} ->
          %{name: name, filename: filename, content_type: "text/plain", value: content}
        end)

      payload = multipart_payload(boundary, parts)

      form =
        payload
        |> byte_chunks()
        |> ReadableStream.from()
        |> Web.FormData.parse(boundary)

      # Read each file's stream inline during iteration, before requesting
      # the next entry. This matches the correct streaming usage pattern.
      result =
        Enum.reduce(form, [], fn [name, value], acc ->
          content = value |> Web.File.stream() |> Web.TestBytes.join()
          acc ++ [{name, content}]
        end)

      cancel_form(form)

      expected = Enum.map(files, fn {name, _filename, content} -> {name, content} end)
      assert result == expected
    end
  end

  describe "the rules of tla/FormDataParser.tla" do
    # A source that gives its chunks for the reads of the parser, and then
    # stalls: it gives nothing more.
    defp stalling_source(chunks) do
      {:ok, queue} = Agent.start_link(fn -> chunks end)

      ReadableStream.new(
        %{
          pull: fn controller ->
            case Agent.get_and_update(queue, fn chunks -> {chunks, Enum.drop(chunks, 1)} end) do
              [chunk | _rest] -> Web.ReadableStreamDefaultController.enqueue(controller, chunk)
              [] -> :ok
            end
          end
        },
        high_water_mark: 0
      )
    end

    # The parser waits for the source in a read.
    defp reading?(coordinator) do
      match?(
        {:current_function, {Web.FormData.Parser, :await_read, 2}},
        Process.info(coordinator, :current_function)
      )
    end

    defp call_result(fun) do
      Task.async(fn ->
        try do
          {:ok, fun.()}
        rescue
          error -> {:raise, error}
        catch
          :exit, reason -> {:exit, reason}
        end
      end)
    end

    # The body has the headers of a file part and some bytes of the file,
    # and then the source stalls. The stream of the file takes the bytes
    # when it starts. The test holds the lock of the file stream, and reads
    # a chunk: the parser then waits for the source.
    defp stalled_form(opts \\ []) do
      boundary = "stalled-boundary"
      body = multipart_payload(boundary, [%{name: "upload", filename: "f.txt", value: "abc"}])
      {header_end, 4} = :binary.match(body, "\r\n\r\n")
      source = stalling_source([binary_part(body, 0, header_end + 4), String.duplicate("a", 100)])
      form = Web.FormData.parse(source, boundary, opts)
      %Web.File{stream: stream} = Web.FormData.get(form, "upload")
      reader = ReadableStream.get_reader(stream)
      assert %{done: false} = await(ReadableStreamDefaultReader.read(reader))
      assert_eventually(fn -> reading?(form.coordinator) end)
      {form, reader, source}
    end

    test "a cancel while the parser waits for a source that stalls is prompt" do
      {form, reader, _source} = stalled_form()
      waiter = call_result(fn -> Web.FormData.get(form, "missing") end)
      assert_eventually(fn -> call_queued?(form.coordinator, waiter.pid) end)

      assert :ok = cancel_form(form, :user_cancelled)
      assert Task.await(waiter) == {:exit, :user_cancelled}
      assert :user_cancelled = catch_exit(read_rest(reader))
      assert_eventually(fn -> not Process.alive?(form.coordinator) end)
    end

    test "an abort of the signal while the parser waits for a source that stalls is prompt" do
      controller = AbortController.new()
      {form, reader, _source} = stalled_form(signal: controller.signal)

      assert :ok = AbortController.abort(controller, :signal_abort)
      assert :signal_abort = catch_exit(read_rest(reader))
      assert_eventually(fn -> not Process.alive?(form.coordinator) end)

      # A message that is not the abort of the signal has no effect.
      {form, _reader, _source} = stalled_form(signal: AbortController.new().signal)
      send(form.coordinator, {:abort, make_ref(), :other})
      send(form.coordinator, {:DOWN, make_ref(), :process, self(), :other})

      assert_eventually(fn ->
        {:message_queue_len, 0} == Process.info(form.coordinator, :message_queue_len)
      end)

      assert reading?(form.coordinator)
      assert :ok = cancel_form(form)
    end

    test "the stop of the owner while the parser waits for a source that stalls is prompt" do
      owner = spawn(fn -> receive(do: (:stop -> :ok)) end)
      {form, reader, _source} = stalled_form(owner: owner)
      waiter = call_result(fn -> Web.FormData.get(form, "missing") end)
      assert_eventually(fn -> call_queued?(form.coordinator, waiter.pid) end)

      send(owner, :stop)

      assert {:raise, %Web.TypeError{message: "The form data is not available." <> _}} =
               Task.await(waiter)

      assert %Web.TypeError{} = catch_exit(read_rest(reader))
      assert_eventually(fn -> not Process.alive?(form.coordinator) end)
    end

    test "a source that stops while the parser waits for it fails the parse" do
      {form, reader, source} = stalled_form()
      Process.exit(source.controller_pid, :kill)
      assert :not_locked_by_reader = catch_exit(read_rest(reader))
      assert_eventually(fn -> not Process.alive?(form.coordinator) end)
    end

    test "the stop of the owner ends the file stream with a TypeError, also with no pull" do
      boundary = "owner-stop-boundary"
      owner = spawn(fn -> receive(do: (:stop -> :ok)) end)

      payload =
        multipart_payload(boundary, [
          %{name: "upload", filename: "f.txt", value: String.duplicate("a", 200)},
          %{name: "after", value: "done"}
        ])

      form = Web.FormData.parse(byte_chunks(payload), boundary, owner: owner)
      file = Web.FormData.get(form, "upload")
      _reader = ReadableStream.get_reader(file.stream)

      # The first pull of the stream is complete, and the parser waits for
      # a message.
      wait_for_idle_stream(file.stream.controller_pid)
      _state = :sys.get_state(form.coordinator)
      monitor = Signals.monitor(form.coordinator)

      send(owner, :stop)
      assert_receive {:DOWN, ^monitor, :process, _pid, :shutdown}

      # The stream has a chunk in its queue: it does not pull, thus only the
      # terminate of the parser ends it.
      assert_eventually(fn ->
        ReadableStream.__get_slots__(file.stream.controller_pid).state == :errored
      end)
    end

    test "an abort gives its reason to the reader of the file, not an end" do
      boundary = "abort-file-boundary"

      payload =
        multipart_payload(boundary, [
          %{name: "upload", filename: "f.txt", value: String.duplicate("a", 200)}
        ])

      form = Web.FormData.parse(byte_chunks(payload), boundary, signal: :abort_token)
      file = Web.FormData.get(form, "upload")
      reader = ReadableStream.get_reader(file.stream)
      assert %{done: false} = await(ReadableStreamDefaultReader.read(reader))

      # The abort comes to the coordinator, which errors the stream of the
      # file in its own process. Thus a chunk that is in the queue can come
      # first, but the reader gets the reason, not an end.
      send(form.coordinator, {:abort, :abort_token, :aborted})
      assert read_to_error(reader) == :aborted
    end

    test "a kill of the parser gives a TypeError to the reader of the file, not an end" do
      boundary = "kill-file-boundary"

      payload =
        multipart_payload(boundary, [
          %{name: "upload", filename: "f.txt", value: String.duplicate("a", 200)}
        ])

      form = Web.FormData.parse(byte_chunks(payload), boundary)
      file = Web.FormData.get(form, "upload")
      reader = ReadableStream.get_reader(file.stream)
      assert %{done: false} = await(ReadableStreamDefaultReader.read(reader))

      Process.exit(form.coordinator, :kill)

      assert %Web.TypeError{message: "The form data is not available." <> _} =
               catch_exit(read_rest(reader))
    end

    test "the iteration discards a file that no reader read, and keeps a file that a get read" do
      boundary = "iteration-discard-boundary"

      payload =
        multipart_payload(boundary, [
          %{name: "upload", filename: "f.txt", value: String.duplicate("a", 200)},
          %{name: "after", value: "done"}
        ])

      # The reader of a file that the iteration went past gets an error, not
      # an end.
      form = Web.FormData.parse(byte_chunks(payload), boundary)
      assert [["upload", %Web.File{} = file], ["after", "done"]] = Enum.to_list(form)
      assert {:error, _reason} = read_file(file)

      # A get of the field went past the file before the iteration: the
      # file keeps its bytes. No caller had the file, thus it has its bytes
      # in memory, and no stream.
      form = Web.FormData.parse(byte_chunks(payload), boundary)
      assert Web.FormData.get(form, "after") == "done"
      assert [["upload", %Web.File{stream: nil} = file], ["after", "done"]] = Enum.to_list(form)
      assert read_file(file) == {:ok, String.duplicate("a", 200)}
    end

    # StreamOnlyForCaller: the parser makes the stream of a file, a process,
    # only for a caller that gets the file before the end of its part.
    test "a file part that no caller gets starts no process, and its file keeps its bytes" do
      boundary = "lazy-stream-boundary"

      payload =
        multipart_payload(boundary, [
          %{name: "first", filename: "1.txt", value: "one"},
          %{name: "second", filename: "2.txt", value: "two"},
          %{name: "after", value: "done"}
        ])

      source = ReadableStream.from(byte_chunks(payload))
      form = Web.FormData.parse(source, boundary)
      assert file_streams(form, source) == []

      # A get of the field goes past the file parts.
      assert Web.FormData.get(form, "after") == "done"
      assert file_streams(form, source) == []

      assert [%Web.File{stream: nil} = first] = Web.FormData.get_all(form, "first")
      assert %Web.File{stream: nil, size: 3} = second = Web.FormData.get(form, "second")
      assert read_file(first) == {:ok, "one"}
      assert read_file(second) == {:ok, "two"}

      # A get of the file before the end of its part makes its stream.
      form = Web.FormData.parse(ReadableStream.from(byte_chunks(payload)), boundary)
      assert %Web.File{stream: %ReadableStream{}} = first = Web.FormData.get(form, "first")
      assert Web.FormData.get(form, "after") == "done"
      assert read_file(first) == {:ok, "one"}
    end

    # IterationStopsItsStream: the iteration stops the stream that it made
    # when it asks for a later entry, also when the part is complete. Thus
    # an iteration keeps one file stream at most.
    test "the iteration stops the stream that it made when it goes past the file" do
      boundary = "iteration-stop-boundary"

      payload =
        multipart_payload(boundary, [
          %{name: "upload", filename: "f.txt", value: "abc"},
          %{name: "after", value: "done"}
        ])

      form = Web.FormData.parse(ReadableStream.from(byte_chunks(payload)), boundary)
      assert [["upload", %Web.File{stream: %ReadableStream{} = stream}]] = Enum.take(form, 1)
      monitor = Process.monitor(stream.controller_pid)

      # The get puts the rest of the file part in the queue of the stream:
      # the part is complete, and the stream stays.
      assert Web.FormData.get(form, "after") == "done"
      refute_received {:DOWN, ^monitor, :process, _pid, _reason}
      assert Process.alive?(stream.controller_pid)

      assert [["upload", %Web.File{stream: ^stream}], ["after", "done"]] = Enum.to_list(form)
      assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
    end

    # A pull that the file stream started before a change of the form comes
    # to the parser after the parser stopped. The stream has its end and all
    # the bytes: the pull does not put it in the errored state.
    test "a pull that comes after the stop of the parser does not end a complete file stream" do
      boundary = "late-pull-boundary"

      payload =
        multipart_payload(boundary, [
          %{name: "upload", filename: "f.txt", value: String.duplicate("a", 200)},
          %{name: "after", value: "done"}
        ])

      form = Web.FormData.parse(byte_chunks(payload), boundary)
      file = Web.FormData.get(form, "upload")
      reader = ReadableStream.get_reader(file.stream)

      # The first pull of the stream puts a chunk in its queue. Then the
      # change comes first in the mailbox of the parser, and the pull next.
      # The read takes the chunk in the queue: the stream then pulls.
      wait_for_idle_stream(file.stream.controller_pid)
      coordinator = form.coordinator
      :erlang.suspend_process(coordinator)
      change = call_result(fn -> Web.FormData.append(form, "added", "x") end)
      assert_eventually(fn -> call_queued?(coordinator, change.pid) end)
      assert %{done: false, value: first} = await(ReadableStreamDefaultReader.read(reader))
      assert_eventually(fn -> pull_queued?(coordinator) end)
      :erlang.resume_process(coordinator)

      assert {:ok, %Web.FormData{coordinator: nil}} = Task.await(change)
      assert Web.Uint8Array.to_binary(first) <> read_rest(reader) == String.duplicate("a", 200)
    end
  end

  # Reads the stream of the file to its end: `{:ok, bytes}`, or the error
  # of the stream.
  defp read_file(%Web.File{} = file) do
    reader = ReadableStream.get_reader(Web.File.stream(file))
    {:ok, read_rest(reader)}
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  defp read_rest(reader) do
    case await(ReadableStreamDefaultReader.read(reader)) do
      %{done: true} -> ""
      %{value: chunk} -> Web.Uint8Array.to_binary(chunk) <> read_rest(reader)
    end
  end

  defp multipart_payload(boundary, parts) do
    body =
      Enum.map(parts, fn part ->
        disposition =
          case part do
            %{disposition: disposition} ->
              "Content-Disposition: #{disposition}\r\n"

            %{filename: filename} ->
              "Content-Disposition: form-data; name=\"#{part.name}\"; filename=\"#{filename}\"\r\n"

            _ ->
              "Content-Disposition: form-data; name=\"#{part.name}\"\r\n"
          end

        type_line =
          case part do
            %{content_type: type} -> "Content-Type: #{type}\r\n"
            _ -> ""
          end

        "--#{boundary}\r\n" <> disposition <> type_line <> "\r\n" <> part.value <> "\r\n"
      end)
      |> IO.iodata_to_binary()

    body <> "--#{boundary}--\r\n"
  end

  defp chunk_binary(binary, sizes) do
    do_chunk_binary(binary, sizes, sizes, [])
  end

  defp do_chunk_binary(<<>>, _sizes, _original_sizes, acc), do: Enum.reverse(acc)

  defp do_chunk_binary(binary, [], original_sizes, acc) do
    do_chunk_binary(binary, original_sizes, original_sizes, acc)
  end

  defp do_chunk_binary(binary, [size | rest_sizes], original_sizes, acc) do
    current_size = min(size, byte_size(binary))
    <<chunk::binary-size(^current_size), rest::binary>> = binary
    do_chunk_binary(rest, rest_sizes, original_sizes, [chunk | acc])
  end

  defp byte_chunks(binary) do
    for <<byte <- binary>>, do: <<byte>>
  end

  defp erroring_source(chunks_before_error, reason) do
    ReadableStream.new(%{
      start: fn controller ->
        Enum.each(chunks_before_error, fn chunk ->
          Web.ReadableStreamDefaultController.enqueue(controller, chunk)
        end)

        Web.ReadableStreamDefaultController.error(controller, reason)
      end
    })
  end

  defp crash_on_call(reason) do
    spawn(fn ->
      receive do
        {:"$gen_call", {_from, _ref}, _message} -> exit(reason)
      end
    end)
  end

  defp scripted_stream(read_responses) do
    pid =
      spawn(fn ->
        scripted_stream_loop(read_responses, false)
      end)

    %ReadableStream{controller_pid: pid}
  end

  defp scripted_stream_loop(read_responses, locked?) do
    receive do
      {:"$gen_call", {from, ref}, {:get_reader, _pid}} ->
        reply = if locked?, do: {:error, :already_locked}, else: {:ok, make_ref()}
        send(from, {ref, reply})
        scripted_stream_loop(read_responses, match?({:ok, _}, reply))

      {:"$gen_call", {from, ref}, {:read, _pid}} ->
        case read_responses do
          [reply | rest] ->
            send(from, {ref, reply})
            scripted_stream_loop(rest, locked?)

          [] ->
            send(from, {ref, :done})
            scripted_stream_loop([], locked?)
        end

      {:"$gen_call", {from, ref}, {:release_lock, :reader, _pid}} ->
        send(from, {ref, :ok})
        scripted_stream_loop(read_responses, false)

      {:"$gen_call", {from, ref}, _message} ->
        send(from, {ref, {:error, :unexpected}})
        scripted_stream_loop(read_responses, locked?)
    end
  end

  defp tracked_source(chunks) do
    {:ok, tracker} =
      Agent.start_link(fn ->
        %{chunks: chunks, pulls: 0, cancel_reason: nil}
      end)

    stream =
      ReadableStream.new(%{
        pull: fn controller ->
          case Agent.get_and_update(tracker, fn %{chunks: queued, pulls: pulls} = state ->
                 next_pulls = pulls + 1

                 case queued do
                   [chunk | rest] ->
                     {{:chunk, chunk}, %{state | chunks: rest, pulls: next_pulls}}

                   [] ->
                     {:done, %{state | pulls: next_pulls}}
                 end
               end) do
            {:chunk, chunk} -> Web.ReadableStreamDefaultController.enqueue(controller, chunk)
            :done -> Web.ReadableStreamDefaultController.close(controller)
          end
        end,
        cancel: fn reason ->
          Agent.update(tracker, fn state -> %{state | cancel_reason: reason} end)
        end
      })

    {stream, tracker}
  end

  defp source_pulls(tracker) do
    Agent.get(tracker, & &1.pulls)
  end

  # Waits until the source stream does no work before a read, and returns
  # the count of its pulls.
  defp settled_source_pulls(stream, tracker) do
    wait_for_idle_stream(stream.controller_pid)
    source_pulls(tracker)
  end

  # Waits until the parse does no work before a read, and returns the count
  # of the pulls of the source. The stream of the file pulls from the
  # coordinator, and the coordinator reads the source. Thus the test
  # examines them in this sequence. The source can be idle for a short time
  # while the coordinator reads for the file.
  defp settled_parse_pulls(form, file, stream, tracker) do
    wait_for_idle_stream(file.stream.controller_pid)
    _state = :sys.get_state(form.coordinator)
    settled_source_pulls(stream, tracker)
  end

  # Waits until a stream does not pull, and cannot start a pull before a
  # read: its queue is full, or it is closed.
  defp wait_for_idle_stream(pid) do
    assert_eventually(fn ->
      slots = ReadableStream.__get_slots__(pid)
      not slots.pulling and (slots.state != :readable or slots.desired_size <= 0)
    end)
  end

  # The file streams of the parser of `form`: each stream that the parser
  # made monitors the parser, its owner. The source also monitors the
  # parser: the parser holds its reader lock.
  defp file_streams(form, source) do
    {:monitored_by, pids} = Process.info(form.coordinator, :monitored_by)
    Enum.filter(pids, &(&1 != source.controller_pid and stream_process?(&1)))
  end

  defp stream_process?(pid) when is_pid(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> dictionary[:"$initial_call"] == {Web.Stream, :init, 1}
      nil -> false
    end
  end

  defp stream_process?(_port_or_resource), do: false

  defp monitors(pid) do
    {:monitors, monitors} = Process.info(pid, :monitors)
    monitors
  end

  # Tells if a pull of a file stream is in the mailbox of `pid`.
  defp pull_queued?(pid) do
    {:messages, messages} = Process.info(pid, :messages)
    Enum.any?(messages, &match?({:"$gen_call", _from, {:pull_file, _part_id, _controller}}, &1))
  end

  # Tells if a call from `caller` is in the mailbox of `pid`.
  defp call_queued?(pid, caller) do
    {:messages, messages} = Process.info(pid, :messages)
    Enum.any?(messages, &match?({:"$gen_call", {^caller, _tag}, _request}, &1))
  end

  defp source_cancel_reason(tracker) do
    Agent.get(tracker, & &1.cancel_reason)
  end

  defp restore_ambient_signal(key, nil), do: Process.delete(key)
  defp restore_ambient_signal(key, previous), do: Process.put(key, previous)

  # Stops the coordinator of a form and its file streams. The public API
  # has no cancel of a form: the coordinator stops with its owner.
  defp cancel_form(form, reason \\ :cancelled)

  defp cancel_form(%Web.FormData{coordinator: pid}, reason) when is_pid(pid),
    do: Web.FormData.Parser.cancel(pid, reason)

  defp cancel_form(%Web.FormData{}, _reason), do: :ok

  # The generators and the model of the property of `Enum.into/2`.

  # A name or a value that Web IDL converts to a string.
  defp collect_text do
    one_of([string(:alphanumeric, max_length: 3), constant(nil), integer(0..9), constant(:atom)])
  end

  defp collect_value do
    one_of([
      collect_text(),
      map(string(:alphanumeric, max_length: 3), &Web.Blob.new([&1], type: "text/plain")),
      map(string(:alphanumeric, max_length: 3), &Web.File.new([&1], "f.txt", last_modified: 1))
    ])
  end

  # An item of `Enum.into/2`: a pair, or an item that raises. A map does
  # not become a string.
  defp collect_item do
    frequency([
      {6, tuple({collect_text(), collect_value()})},
      {3, map(tuple({collect_text(), collect_value()}), &Tuple.to_list/1)},
      {1, member_of([:bad, {"a", "b", "c"}, ["a"]])},
      {1, member_of([{%{}, "v"}, ["n", %{}]])}
    ])
  end

  # An entry of the form before `Enum.into/2`: a field or a file.
  defp collect_entry do
    name = string(:alphanumeric, min_length: 1, max_length: 3)
    bytes = string(:alphanumeric, max_length: 3)

    one_of([
      tuple({name, bytes}),
      map(tuple({name, bytes}), fn {name, bytes} ->
        {name, Web.File.new([bytes], "f.txt", type: "text/plain", last_modified: 1)}
      end)
    ])
  end

  defp append_entry({name, value}, form), do: Web.FormData.append(form, name, value)

  # The entries as a multipart body with the boundary "B".
  defp collect_body(entries) do
    parts =
      Enum.map(entries, fn
        {name, %Web.File{} = file} ->
          [
            "--B\r\ncontent-disposition: form-data; name=\"#{name}\"; filename=\"#{file.name}\"",
            "\r\ncontent-type: #{file.type}\r\n\r\n",
            Web.Blob.to_binary(file),
            "\r\n"
          ]

        {name, value} ->
          ["--B\r\ncontent-disposition: form-data; name=\"#{name}\"\r\n\r\n", value, "\r\n"]
      end)

    IO.iodata_to_binary([parts, "--B--\r\n"])
  end

  # The items, with an error of the source at the index `raise_at`.
  defp with_source_error(items, nil), do: items

  defp with_source_error(items, raise_at) do
    failure = Stream.map([:raise], fn _item -> raise "source failed" end)
    Stream.concat(Enum.take(items, raise_at), failure)
  end

  # The model of `Enum.into/2`: `append/3` for each item. At the end, a
  # live form with no new entry reads the rest of its body: a delete of a
  # name that the body does not have does that.
  defp append_each(items, form) do
    form =
      Enum.reduce(items, form, fn
        {name, value}, form ->
          Web.FormData.append(form, name, value)

        [name, value], form ->
          Web.FormData.append(form, name, value)

        other, _form ->
          raise ArgumentError,
                "Web.FormData collectable expects {name, value} or [name, value], " <>
                  "got: #{inspect(other)}"
      end)

    if is_pid(form.coordinator), do: Web.FormData.delete(form, ""), else: form
  end

  # The form, with each file as its name, type, size, and bytes, or the
  # exception. A new file has a new id and time.
  defp collect_outcome(fun) do
    form = fun.()
    {:ok, %{form | entries: Enum.map(form.entries, &comparable_entry/1)}}
  rescue
    error -> {:raise, error.__struct__, Exception.message(error)}
  end

  defp comparable_entry({name, %Web.File{} = file}),
    do: {name, {:file, file.name, file.type, file.size, Web.Blob.to_binary(file)}}

  defp comparable_entry(entry), do: entry

  # The limit is long for a machine that is busy. The function returns when
  # the condition is true.
  defp assert_eventually(fun, attempts \\ 200)

  defp assert_eventually(fun, attempts) when attempts > 0 do
    if fun.() do
      assert true
    else
      Process.sleep(10)
      assert_eventually(fun, attempts - 1)
    end
  end

  defp assert_eventually(_fun, 0) do
    flunk("condition was not satisfied in time")
  end

  # Reads until a read fails, and returns the reason. A read that gives the
  # end fails the test.
  defp read_to_error(reader) do
    await(ReadableStreamDefaultReader.read(reader))
  catch
    :exit, reason -> reason
  else
    %{done: true} -> flunk("the reader got the end, not an error")
    %{done: false} -> read_to_error(reader)
  end
end

defmodule Web.FormDataEdgeTest do
  use ExUnit.Case, async: false

  alias Web.FormData.Parser
  alias Web.ReadableStream

  # ---------------------------------------------------------------------------
  # The setting form_data_max_header_size
  # ---------------------------------------------------------------------------

  describe "the limit of the header section of a part" do
    setup do
      previous = Application.fetch_env(:web, :form_data_max_header_size)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:web, :form_data_max_header_size, value)
          :error -> Application.delete_env(:web, :form_data_max_header_size)
        end
      end)
    end

    test "a header section of 256 KiB parses, and a larger section raises TypeError" do
      Application.delete_env(:web, :form_data_max_header_size)

      for chunks <- [&[&1], &chunk_binary(&1, [1_000])] do
        payload = header_payload(262_144)
        form = Web.FormData.parse(ReadableStream.from(chunks.(payload)), "limit")
        assert Web.FormData.get(form, "a") == "v"

        payload = header_payload(262_145)

        assert_raise Web.TypeError,
                     ~r/header section of a part is larger than 262144 bytes/,
                     fn ->
                       Web.FormData.parse(ReadableStream.from(chunks.(payload)), "limit")
                     end
      end
    end

    test "the setting sets the limit, and each split of the body gives the same result" do
      Application.put_env(:web, :form_data_max_header_size, 64)

      for {size, outcome} <- [{40, :ok}, {64, :ok}, {65, :error}, {200, :error}] do
        payload = header_payload(size)
        splits = for at <- 0..byte_size(payload), do: split_at(payload, at)

        for chunks <- [byte_chunks(payload) | splits] do
          assert header_outcome(chunks) == outcome, "#{size} bytes in #{inspect(chunks)}"
        end
      end
    end

    test "the parser does not wait for the end of a header section that is too large" do
      Application.put_env(:web, :form_data_max_header_size, 64)
      payload = header_payload(200)
      first = binary_part(payload, 0, 100)

      # The source gives 100 bytes, and then no more: the parser cannot find
      # the end of the section.
      source =
        ReadableStream.new(%{
          start: fn controller ->
            Web.ReadableStreamDefaultController.enqueue(controller, first)
          end,
          pull: fn _controller -> :ok end
        })

      assert_raise Web.TypeError, ~r/larger than 64 bytes/, fn ->
        Web.FormData.parse(source, "limit")
      end
    end

    test "the setting takes :infinity, and a value that is not a positive integer raises ArgumentError" do
      Application.put_env(:web, :form_data_max_header_size, :infinity)
      form = Web.FormData.parse(header_payload(300_000), "limit")
      assert Web.FormData.get(form, "a") == "v"

      for value <- [0, -1, 1.5, "64", nil] do
        Application.put_env(:web, :form_data_max_header_size, value)
        source = ReadableStream.from([header_payload(40)])

        assert_raise ArgumentError, ~r/setting :form_data_max_header_size/, fn ->
          Web.FormData.parse(source, "limit")
        end
      end
    end
  end

  # A body with one field: its header section has `size` bytes, without the
  # empty line at its end. The smallest section has 40 bytes.
  defp header_payload(size) do
    case size - 40 do
      0 ->
        header_section_payload(~s(Content-Disposition: form-data; name="a"))

      pad ->
        header_section_payload(
          ~s(Content-Disposition: form-data; name="a"\r\nX-Pad: ) <> :binary.copy("p", pad - 9)
        )
    end
  end

  defp header_section_payload(headers),
    do: "--limit\r\n" <> headers <> "\r\n\r\nv\r\n--limit--\r\n"

  defp header_outcome(chunks) do
    form = Web.FormData.parse(ReadableStream.from(chunks), "limit")
    if Web.FormData.get(form, "a") == "v", do: :ok, else: :wrong_value
  rescue
    error in Web.TypeError ->
      if error.message =~ "larger than 64 bytes", do: :error, else: {:error, error.message}
  end

  defp split_at(payload, at) do
    <<left::binary-size(^at), right::binary>> = payload
    Enum.reject([left, right], &(&1 == ""))
  end

  test "caller death tears down the live coordinator tree" do
    parent = self()
    boundary = "caller-death-boundary"
    file_body = String.duplicate("x", 256)

    caller =
      spawn(fn ->
        {stream, _tracker} =
          boundary
          |> multipart_payload([
            %{name: "upload", filename: "x.txt", content_type: "text/plain", value: file_body},
            %{name: "after", value: "ok"}
          ])
          |> chunk_binary([64])
          |> tracked_source()

        form = Web.FormData.parse(stream, boundary)
        file = Web.FormData.get(form, "upload")
        child_stream = Web.File.stream(file)

        send(parent, {:live_form, self(), form.coordinator, child_stream.controller_pid})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:live_form, ^caller, coordinator, child_pid}
    assert Process.alive?(coordinator)
    assert Process.alive?(child_pid)

    Process.exit(caller, :kill)

    assert_eventually(fn -> not Process.alive?(coordinator) end)
    assert_eventually(fn -> not Process.alive?(child_pid) end)
  end

  test "field-only forms complete and remain enumerable" do
    boundary = "terminal-snapshot-boundary"

    form =
      multipart_payload(boundary, [
        %{name: "a", value: "1"},
        %{name: "b", value: "2"}
      ])
      |> Web.FormData.parse(boundary)

    # Coordinator stays alive - no auto-stop
    assert Process.alive?(form.coordinator)
    assert Enum.to_list(Web.FormData.entries(form)) == [["a", "1"], ["b", "2"]]
    assert Web.FormData.get(form, "a") == "1"

    # Enumerable iteration yields [name, value] pairs
    assert Enum.to_list(form) == [["a", "1"], ["b", "2"]]

    # Coordinator still alive after iteration
    assert Process.alive?(form.coordinator)

    # Mutation on a live form drains the coordinator internally
    appended = Web.FormData.append(form, "c", "3")
    assert Enum.to_list(Web.FormData.entries(appended)) == [["a", "1"], ["b", "2"], ["c", "3"]]

    # Internal drain stops the coordinator
    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
  end

  @tag timeout: 120_000
  test "Enum.to_list over large unread file discards body and collects all entries" do
    boundary = "materialize-drain-boundary"
    file_size = 10 * 1024 * 1024
    file_body = String.duplicate("z", file_size)

    {stream, _tracker} =
      boundary
      |> multipart_payload([
        %{
          name: "upload",
          filename: "large.bin",
          content_type: "application/octet-stream",
          value: file_body
        },
        %{name: "after", value: "done"}
      ])
      |> chunk_binary([65_536])
      |> tracked_source()

    form = Web.FormData.parse(stream, boundary)

    assert Process.alive?(form.coordinator)

    # Enum.to_list auto-discards the unread file body when advancing to the next entry
    entries =
      Task.async(fn -> Enum.to_list(form) end)
      |> Task.await(30_000)

    assert [["upload", %Web.File{name: "large.bin"}], ["after", "done"]] = entries

    # Coordinator is still alive after iteration; cancel to free resources
    cancel_form(form)
    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
  end

  test "cancel releases the upstream lock" do
    boundary = "materialize-release-lock-boundary"

    {stream, _tracker} =
      boundary
      |> multipart_payload([
        %{
          name: "upload",
          filename: "x.txt",
          content_type: "text/plain",
          value: String.duplicate("y", 4096)
        },
        %{name: "after", value: "done"}
      ])
      |> chunk_binary([128])
      |> tracked_source()

    form = Web.FormData.parse(stream, boundary)
    _file = Web.FormData.get(form, "upload")

    assert ReadableStream.locked?(stream)

    cancel_form(form, :done)

    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
    assert_eventually(fn -> ReadableStream.locked?(stream) == false end)
  end

  @tag timeout: 120_000
  test "1,000 Enum.to_list + cancel calls terminate all coordinator pids" do
    boundary = "coordinator-leak-boundary"
    payload = multipart_payload(boundary, [%{name: "field", value: "ok"}])

    coordinators =
      for _ <- 1..1000 do
        form = Web.FormData.parse(payload, boundary)
        _ = Enum.to_list(form)
        cancel_form(form)
        form.coordinator
      end

    assert_eventually(
      fn ->
        live_pids = MapSet.new(Process.list())
        Enum.all?(coordinators, fn pid -> not MapSet.member?(live_pids, pid) end)
      end,
      200
    )
  end

  test "Enum.to_list with two file parts discards both and returns all entries" do
    boundary = "two-file-materialize-boundary"
    content1 = String.duplicate("a", 256)
    content2 = String.duplicate("b", 128)

    payload =
      multipart_payload(boundary, [
        %{
          name: "file1",
          filename: "first.bin",
          content_type: "application/octet-stream",
          value: content1
        },
        %{
          name: "file2",
          filename: "second.bin",
          content_type: "application/octet-stream",
          value: content2
        },
        %{name: "tail", value: "end"}
      ])

    form = Web.FormData.parse(payload, boundary)
    entries = Enum.to_list(form)

    assert [
             ["file1", %Web.File{name: "first.bin"}],
             ["file2", %Web.File{name: "second.bin"}],
             ["tail", "end"]
           ] = entries

    cancel_form(form)
    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
  end

  test "Enum.to_list propagates upstream errors during file discard" do
    boundary = "materialize-error-drain-boundary"

    # Truncated payload: file headers are complete (so await_ready succeeds),
    # but the body has no closing boundary (so discard hits EOF).
    truncated_payload =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="upload"; filename="error.bin"\r\n) <>
        "Content-Type: application/octet-stream\r\n\r\n" <>
        String.duplicate("e", 64)

    form = Web.FormData.parse(truncated_payload, boundary)
    assert Process.alive?(form.coordinator)

    # Calling next_entry(1) triggers auto-discard which hits the truncated EOF
    assert_raise Web.TypeError, ~r/missing closing boundary/, fn ->
      Enum.to_list(form)
    end
  end

  test "byte-by-byte feed through Enum.to_list returns correct entries" do
    boundary = "byte-by-byte-materialize-boundary"
    field_value = "hello world"
    file_content = String.duplicate("x", 512)

    payload =
      multipart_payload(boundary, [
        %{name: "field", value: field_value},
        %{
          name: "upload",
          filename: "big.bin",
          content_type: "application/octet-stream",
          value: file_content
        },
        %{name: "tail", value: "end"}
      ])

    form = Web.FormData.parse(ReadableStream.from(byte_chunks(payload)), boundary)
    entries = Enum.to_list(form)

    assert [["field", ^field_value], ["upload", %Web.File{name: "big.bin"}], ["tail", "end"]] =
             entries

    cancel_form(form)
    assert_eventually(fn -> not Process.alive?(form.coordinator) end)
  end

  test "Enum.to_list not blocked by active file stream reader" do
    boundary = "deadlock-blocked-boundary"
    file_body = String.duplicate("q", 128)

    payload =
      multipart_payload(boundary, [
        %{name: "upload", filename: "blocked.txt", content_type: "text/plain", value: file_body},
        %{name: "after", value: "done"}
      ])

    {stream, _} = tracked_source(byte_chunks(payload))
    form = Web.FormData.parse(stream, boundary)
    file = Web.FormData.get(form, "upload")

    test = self()

    # Start a reader task that will block partway through the file stream:
    # after the first chunk, it waits for the test.
    reader_task =
      Task.async(fn ->
        try do
          body =
            file
            |> Web.File.stream()
            |> Stream.with_index()
            |> Stream.map(fn
              {chunk, 0} ->
                send(test, :file_reader_blocked)
                receive do: (:continue -> chunk)

              {chunk, _index} ->
                chunk
            end)
            |> Web.TestBytes.join()

          {:ok, body}
        rescue
          # The discard interrupts the reader: its next read raises an error.
          error in Web.TypeError -> {:error, error}
        catch
          :exit, reason -> {:exit, reason}
        end
      end)

    assert_receive :file_reader_blocked

    # Enum.to_list must not deadlock even with the blocked reader:
    # advancing to the next entry auto-discards the file stream,
    # which unblocks and cancels the reader task.
    entries =
      Task.async(fn -> Enum.to_list(form) end)
      |> Task.await(5_000)

    assert [[_, %Web.File{name: "blocked.txt"}], ["after", "done"]] = entries

    cancel_form(form)

    # The blocked reader is interrupted by the discard
    send(reader_task.pid, :continue)
    Task.await(reader_task, 2_000)
  end

  defp multipart_payload(boundary, parts) do
    body =
      Enum.map(parts, fn part ->
        disposition =
          case part do
            %{disposition: disposition} ->
              "Content-Disposition: #{disposition}\r\n"

            %{filename: filename} ->
              "Content-Disposition: form-data; name=\"#{part.name}\"; filename=\"#{filename}\"\r\n"

            _ ->
              "Content-Disposition: form-data; name=\"#{part.name}\"\r\n"
          end

        type_line =
          case part do
            %{content_type: type} -> "Content-Type: #{type}\r\n"
            _ -> ""
          end

        "--#{boundary}\r\n" <> disposition <> type_line <> "\r\n" <> part.value <> "\r\n"
      end)
      |> IO.iodata_to_binary()

    body <> "--#{boundary}--\r\n"
  end

  defp chunk_binary(binary, sizes) do
    do_chunk_binary(binary, sizes, sizes, [])
  end

  defp do_chunk_binary(<<>>, _sizes, _original_sizes, acc), do: Enum.reverse(acc)

  defp do_chunk_binary(binary, [], original_sizes, acc) do
    do_chunk_binary(binary, original_sizes, original_sizes, acc)
  end

  defp do_chunk_binary(binary, [size | rest_sizes], original_sizes, acc) do
    current_size = min(size, byte_size(binary))
    <<chunk::binary-size(^current_size), rest::binary>> = binary
    do_chunk_binary(rest, rest_sizes, original_sizes, [chunk | acc])
  end

  defp byte_chunks(binary) do
    for <<byte <- binary>>, do: <<byte>>
  end

  defp tracked_source(chunks) do
    {:ok, tracker} =
      Agent.start_link(fn ->
        %{chunks: chunks, pulls: 0, cancel_reason: nil}
      end)

    stream =
      ReadableStream.new(%{
        pull: fn controller ->
          case Agent.get_and_update(tracker, fn %{chunks: queued, pulls: pulls} = state ->
                 next_pulls = pulls + 1

                 case queued do
                   [chunk | rest] ->
                     {{:chunk, chunk}, %{state | chunks: rest, pulls: next_pulls}}

                   [] ->
                     {:done, %{state | pulls: next_pulls}}
                 end
               end) do
            {:chunk, chunk} -> Web.ReadableStreamDefaultController.enqueue(controller, chunk)
            :done -> Web.ReadableStreamDefaultController.close(controller)
          end
        end,
        cancel: fn reason ->
          Agent.update(tracker, fn state -> %{state | cancel_reason: reason} end)
        end
      })

    {stream, tracker}
  end

  # Stops the coordinator of a form and its file streams. The public API
  # has no cancel of a form: the coordinator stops with its owner.
  defp cancel_form(form, reason \\ :cancelled)

  defp cancel_form(%Web.FormData{coordinator: pid}, reason) when is_pid(pid),
    do: Parser.cancel(pid, reason)

  defp cancel_form(%Web.FormData{}, _reason), do: :ok

  # The limit is long for a machine that is busy. The function returns when
  # the condition is true.
  defp assert_eventually(fun, attempts \\ 200)

  defp assert_eventually(fun, attempts) when attempts > 0 do
    if fun.() do
      assert true
    else
      Process.sleep(10)
      assert_eventually(fun, attempts - 1)
    end
  end

  defp assert_eventually(_fun, 0) do
    flunk("condition was not satisfied in time")
  end
end
