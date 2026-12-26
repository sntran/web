defmodule Web.Internal.EventStreamTest do
  # The parser of an event stream: the steps "interpret an event stream" of
  # the HTML Standard. A reference parser that follows the text of the
  # Standard on all the stream at once gives the expected actions.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.EventStream

  @max_retry 4_294_967_295

  # Parses the chunks, one at a time, and gives all the actions.
  defp parse(chunks, last_event_id \\ "", limit \\ :infinity) do
    {actions, _parser} =
      Enum.reduce(chunks, {[], EventStream.new(last_event_id, limit)}, fn chunk, {acc, parser} ->
        {actions, parser} = EventStream.parse(parser, chunk)
        {acc ++ actions, parser}
      end)

    actions
  end

  # The events of the actions, as `{type, data, id}`.
  defp events(actions) do
    for {:dispatch, id, type, data} <- actions, data != nil, do: {type, data, id}
  end

  # ---------------------------------------------------------------------------
  # The reference parser
  # ---------------------------------------------------------------------------

  # The text of the Standard on the full stream: "UTF-8 decode" (the
  # decoder of `Web.TextDecoder`), then each line, with the data buffer as a
  # string.
  defp reference(bytes, last_event_id \\ "") do
    text = Web.TextDecoder.decode(Web.TextDecoder.new(), bytes)
    lines = text |> String.split(~r/\r\n|\r|\n/) |> Enum.drop(-1)
    state = %{data: "", type: "", id: last_event_id, actions: []}
    Enum.reduce(lines, state, &reference_line/2).actions |> Enum.reverse()
  end

  # The steps "dispatch the event": the last event ID string is the last
  # event ID buffer (step 1), then an empty data buffer gives no event (step
  # 2).
  defp reference_line("", %{data: ""} = state) do
    %{state | type: "", actions: [{:dispatch, state.id, nil, nil} | state.actions]}
  end

  defp reference_line("", state) do
    data = String.replace_suffix(state.data, "\n", "")
    type = if state.type == "", do: "message", else: state.type
    %{state | data: "", type: "", actions: [{:dispatch, state.id, type, data} | state.actions]}
  end

  defp reference_line(":" <> _comment, state), do: state

  defp reference_line(line, state) do
    case String.split(line, ":", parts: 2) do
      [name, " " <> value] -> reference_field(name, value, state)
      [name, value] -> reference_field(name, value, state)
      [name] -> reference_field(name, "", state)
    end
  end

  # The steps "process the field".
  defp reference_field("event", value, state), do: %{state | type: value}
  defp reference_field("data", value, state), do: %{state | data: state.data <> value <> "\n"}

  defp reference_field("id", value, state) do
    if String.contains?(value, <<0>>), do: state, else: %{state | id: value}
  end

  # The library keeps a reconnection time of 4294967295 ms at most: the
  # longest time of a timer of Erlang/OTP.
  defp reference_field("retry", value, state) do
    if value =~ ~r/\A[0-9]+\z/,
      do: %{
        state
        | actions: [{:retry, min(String.to_integer(value), @max_retry)} | state.actions]
      },
      else: state
  end

  defp reference_field(_name, _value, state), do: state

  # ---------------------------------------------------------------------------
  # Generators
  # ---------------------------------------------------------------------------

  defp line_end, do: member_of(["\r\n", "\n", "\r"])

  defp value do
    one_of([
      member_of(["", " ", "  x", "a b", "1", "042", "1a", "-1", "é", "€", "😀", "x:y", <<0>>]),
      member_of([<<0xE2, 0x82>>, <<0xF0, 0x80>>, <<0xFF>>, <<0xEF, 0xBB, 0xBF>>, <<0xC3>>]),
      string(:printable, max_length: 6),
      string(?0..?9, min_length: 9, max_length: 14),
      binary(max_length: 4)
    ])
  end

  defp line do
    one_of([
      constant(""),
      map(value(), &(":" <> &1)),
      tuple(
        {member_of(["data", "event", "id", "retry", "dat", "Data", "", "x y"]), separator(),
         value()}
      )
      |> map(fn {name, separator, value} -> name <> separator <> value end)
    ])
  end

  defp separator, do: member_of([":", ": ", ":  ", ""])

  # A stream: lines with their line ends, maybe a BOM before them, and maybe
  # a line with no end at the end.
  defp stream do
    gen all(
          bom <- member_of(["", <<0xEF, 0xBB, 0xBF>>, <<0xEF, 0xBB>>, <<0xEF>>]),
          lines <- list_of(tuple({line(), line_end()}), max_length: 14),
          tail <- one_of([constant(""), value()])
        ) do
      IO.iodata_to_binary([bom, Enum.map(lines, &Tuple.to_list/1), tail])
    end
  end

  # Splits a binary at random positions.
  defp split(binary, []), do: [binary]

  defp split(binary, [size | sizes]) do
    size = min(size, byte_size(binary))
    <<head::binary-size(^size), rest::binary>> = binary
    [head | split(rest, sizes)]
  end

  # ---------------------------------------------------------------------------
  # Properties
  # ---------------------------------------------------------------------------

  describe "properties" do
    property "the actions are those of the text of the Standard on all the stream" do
      check all(bytes <- stream(), id <- member_of(["", "7"])) do
        assert parse([bytes], id) == reference(bytes, id)
      end
    end

    property "each split of the stream into chunks gives the same actions" do
      check all(
              bytes <- stream(),
              sizes <- list_of(integer(0..6), max_length: 20)
            ) do
        assert parse(split(bytes, sizes)) == parse([bytes])
      end
    end

    property "a stream of random bytes in random chunks gives the actions of the reference" do
      check all(
              bytes <- binary(max_length: 40),
              sizes <- list_of(integer(0..5), max_length: 10)
            ) do
        assert parse(split(bytes, sizes)) == reference(bytes)
      end
    end

    property "a stream of one byte in each chunk gives the same actions" do
      check all(bytes <- stream()) do
        assert parse(for <<byte <- bytes>>, do: <<byte>>) == parse([bytes])
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The examples of the Standard (section 9.2.4)
  # ---------------------------------------------------------------------------

  describe "the examples of the Standard" do
    test "a stock ticker with two events" do
      stream = "data: YHOO\ndata: +2\ndata: 10\n\n"
      assert events(parse([stream])) == [{"message", "YHOO\n+2\n10", ""}]
    end

    test "four blocks: a comment, an ID, two events, and a block with no data" do
      stream =
        ": test stream\n\ndata: first event\nid: 1\n\ndata:second event\nid\n\ndata:  third event\n"

      assert parse([stream]) == [
               {:dispatch, "", nil, nil},
               {:dispatch, "1", "message", "first event"},
               {:dispatch, "", "message", "second event"}
             ]
    end

    test "an incomplete event at the end of the stream does not dispatch" do
      assert events(parse(["data:  third event\n"])) == []
      assert events(parse(["data: x\n\ndata: y"])) == [{"message", "x", ""}]
    end

    test "a field with no colon, and an empty data field" do
      assert events(parse(["data\n\ndata\ndata\n\ndata:\n"])) == [
               {"message", "", ""},
               {"message", "\n", ""}
             ]
    end

    test "one space after the colon goes away, not two" do
      assert events(parse(["data:test\n\ndata: test\n\ndata:  test\n\n"])) == [
               {"message", "test", ""},
               {"message", "test", ""},
               {"message", " test", ""}
             ]
    end
  end

  # ---------------------------------------------------------------------------
  # The steps
  # ---------------------------------------------------------------------------

  describe "the line ends" do
    test "CRLF, LF, and CR end a line" do
      assert events(parse(["data:a\r\n\r\ndata:b\n\ndata:c\r\rdata:d\r\n\n"])) == [
               {"message", "a", ""},
               {"message", "b", ""},
               {"message", "c", ""},
               {"message", "d", ""}
             ]
    end

    test "a CR at the end of a chunk and an LF at the start of the next chunk are one line end" do
      assert events(parse(["data:a\r", "\ndata:b\r", "\n\r", "\n"])) == [{"message", "a\nb", ""}]
    end

    test "a CR at the end of a chunk ends its line at once" do
      {actions, parser} = EventStream.parse(EventStream.new(), "data:a\r\r")
      assert events(actions) == [{"message", "a", ""}]
      assert {[], _parser} = EventStream.parse(parser, "\n")
    end

    test "a CR at the end of a chunk and no bytes in the next chunk keep the state" do
      assert events(parse(["data:a\r", "", "\n", "\n"])) == [{"message", "a", ""}]
    end

    test "a line in many chunks is one line" do
      assert events(parse(["da", "ta", ":", " he", "llo", "\n", "\n"])) == [
               {"message", "hello", ""}
             ]
    end
  end

  describe "the byte order mark" do
    test "a BOM at the start goes away" do
      assert events(parse([<<0xEF, 0xBB, 0xBF>> <> "data:a\n\n"])) == [{"message", "a", ""}]
    end

    test "a BOM in three chunks goes away" do
      assert events(parse([<<0xEF>>, <<0xBB>>, <<0xBF, "data:a\n\n">>])) == [{"message", "a", ""}]
    end

    test "a second BOM is a part of the line: the field name is not data" do
      bom = <<0xEF, 0xBB, 0xBF>>
      assert events(parse([bom <> bom <> "data:a\n\ndata:b\n\n"])) == [{"message", "b", ""}]
    end

    test "a BOM after the first bytes is text" do
      assert events(parse(["data:" <> <<0xEF, 0xBB, 0xBF>> <> "\n\n"])) == [
               {"message", "\uFEFF", ""}
             ]
    end

    test "the start of a BOM, then other bytes, is text that is not valid" do
      assert events(parse([<<0xEF, 0xBB>>, "\ndata:a\n\n"])) == [{"message", "a", ""}]
      assert events(parse([<<0xEF>>, "data:a\n\n"])) == []
    end

    test "an empty first chunk waits for the BOM" do
      assert events(parse(["", <<0xEF, 0xBB, 0xBF>>, "data:a\n\n"])) == [{"message", "a", ""}]
    end
  end

  describe "UTF-8 decode" do
    test "each sequence that is not valid becomes U+FFFD" do
      assert events(parse([<<"data:", 0xE2, 0x82, "a", 0xFF, "\n\n">>])) == [
               {"message", "\uFFFDa\uFFFD", ""}
             ]
    end

    test "a character in two chunks is one character" do
      assert events(parse([<<"data:", 0xE2, 0x82>>, <<0xAC, "\n\n">>])) == [{"message", "€", ""}]
    end

    test "the type and the ID are decoded" do
      assert events(parse([<<"event:", 0xFF, "\nid:", 0xC3, "\ndata\n\n">>])) == [
               {"\uFFFD", "", "\uFFFD"}
             ]
    end

    test "a value of a large chunk does not keep the chunk" do
      chunk = "data:a\n\n" <> String.duplicate("x", 1000)
      [{"message", data, ""}] = events(parse([chunk]))
      assert :binary.referenced_byte_size(data) == 1
    end
  end

  describe "the fields" do
    test "event sets the type of the next event only" do
      assert events(parse(["event:add\ndata:1\n\ndata:2\n\n"])) == [
               {"add", "1", ""},
               {"message", "2", ""}
             ]
    end

    test "an empty event field gives the type message" do
      assert events(parse(["event\ndata:1\n\nevent:\ndata:2\n\n"])) == [
               {"message", "1", ""},
               {"message", "2", ""}
             ]
    end

    test "the last event field of a block sets the type" do
      assert events(parse(["event:a\nevent:b\ndata\n\n"])) == [{"b", "", ""}]
    end

    test "an id field sets the ID of the event and of the events after it" do
      assert events(parse(["id:1\ndata:a\n\ndata:b\n\nid\ndata:c\n\n"])) == [
               {"message", "a", "1"},
               {"message", "b", "1"},
               {"message", "c", ""}
             ]
    end

    test "an id field with U+0000 has no effect" do
      assert events(parse(["id:1\n\nid:2\u00003\ndata:a\n\n"])) == [{"message", "a", "1"}]
    end

    test "the last event ID buffer starts with the given ID" do
      assert events(parse(["data:a\n\n"], "5")) == [{"message", "a", "5"}]
    end

    test "a block with no data sets the last event ID string, and has no event" do
      assert parse(["id:9\n\n"]) == [{:dispatch, "9", nil, nil}]
    end

    test "a block with no data clears the event type" do
      assert events(parse(["event:a\n\ndata:x\n\n"])) == [{"message", "x", ""}]
    end

    test "retry with ASCII digits only changes the reconnection time" do
      assert parse(["retry:1000\nretry: 0\nretry:0012\n"]) == [
               {:retry, 1000},
               {:retry, 0},
               {:retry, 12}
             ]
    end

    test "retry with other characters has no effect" do
      assert parse(["retry\nretry:\nretry:1a\nretry:-1\nretry:1.5\nretry:١\nretry: 1 \n"]) == []
    end

    test "a retry value larger than 4294967295 gives 4294967295" do
      assert parse(["retry:4294967295\nretry:4294967296\nretry:9999999999\n"]) == [
               {:retry, @max_retry},
               {:retry, @max_retry},
               {:retry, @max_retry}
             ]
    end

    test "a retry value with more than 10 digits after its leading zeros gives 4294967295" do
      assert parse(["retry:99999999999999999999\nretry:10000000000\n"]) == [
               {:retry, @max_retry},
               {:retry, @max_retry}
             ]
    end

    test "the leading zeros of a retry value do not count" do
      zeros = :binary.copy("0", 100)

      assert parse(["retry:#{zeros}3000\nretry:#{zeros}\nretry:#{zeros}4294967295\n"]) == [
               {:retry, 3000},
               {:retry, 0},
               {:retry, @max_retry}
             ]
    end

    # `String.to_integer/1` raises `SystemLimitError` for more than
    # approximately 1262000 digits, and its cost grows faster than the
    # length. The parser does not convert such a value.
    test "a retry value with two million digits gives 4294967295 with no conversion" do
      digits = :binary.copy("9", 2_000_000)
      assert parse(["retry: ", digits, "\ndata: x\n\n"]) |> hd() == {:retry, @max_retry}
    end

    property "a retry value is its integer, at most 4294967295" do
      check all(
              zeros <- string(?0..?0, max_length: 12),
              digits <- string(?0..?9, min_length: 1, max_length: 24)
            ) do
        value = zeros <> digits
        expected = min(String.to_integer(value), @max_retry)
        assert parse(["retry:", value, "\n"]) == [{:retry, expected}]
      end
    end

    test "names are compared with case" do
      assert events(parse(["Data:a\nDATA:b\nevent :x\ndata:c\n\n"])) == [{"message", "c", ""}]
    end

    test "a field with an unknown name has no effect" do
      assert events(parse(["foo:bar\ndata:a\n\n"])) == [{"message", "a", ""}]
    end

    test "a comment has no effect" do
      assert events(parse([":data:a\n\n:\ndata:b\n\n"])) == [{"message", "b", ""}]
    end
  end

  # ---------------------------------------------------------------------------
  # The limit of a line and of the data of one event
  # ---------------------------------------------------------------------------

  # True when a line of the stream, or the data of one event, is larger
  # than the limit. The sizes are in bytes, before "UTF-8 decode". A BOM
  # at the start is not a part of a line, and the line with no end at the
  # end of the stream counts. The start of a BOM, with no more bytes, is
  # not a line yet.
  defp too_large?(bytes, _limit) when bytes in [<<0xEF>>, <<0xEF, 0xBB>>], do: false

  defp too_large?(bytes, limit) do
    text =
      case bytes do
        <<0xEF, 0xBB, 0xBF, rest::binary>> -> rest
        bytes -> bytes
      end

    lines = String.split(text, ~r/\r\n|\r|\n/)

    Enum.any?(lines, &(byte_size(&1) > limit)) or
      lines
      |> Enum.drop(-1)
      |> Enum.scan(nil, &data_size/2)
      |> Enum.any?(&(&1 != nil and &1 > limit))
  end

  # The size of the data buffer after a line, with no LF at its end. nil
  # is an empty data buffer.
  defp data_size("", _size), do: nil

  defp data_size(line, size) do
    case String.split(line, ":", parts: 2) do
      ["data", " " <> value] -> data_size_add(size, value)
      ["data", value] -> data_size_add(size, value)
      ["data"] -> data_size_add(size, "")
      _other -> size
    end
  end

  defp data_size_add(nil, value), do: byte_size(value)
  defp data_size_add(size, value), do: size + 1 + byte_size(value)

  # A stream of short fields `data` and some blank lines: the data of an
  # event can be larger than each line.
  defp data_stream do
    line = one_of([constant(""), map(string(?a..?c, max_length: 4), &("data:" <> &1))])
    map(list_of(line, max_length: 12), &Enum.map_join(&1, "\n", fn line -> line end))
  end

  describe "the limit" do
    property "the parser stops with :too_large only when a line or data is larger" do
      check all(
              bytes <- one_of([stream(), data_stream()]),
              limit <- integer(1..40),
              sizes <- list_of(integer(0..6), max_length: 20)
            ) do
        limited = parse(split(bytes, sizes), "", limit)
        full = parse([bytes])

        if too_large?(bytes, limit) do
          # The actions before the stop are those with no limit.
          assert List.last(limited) == :too_large
          before = Enum.drop(limited, -1)
          assert before == Enum.take(full, length(before))
        else
          assert limited == full
        end
      end
    end

    test "a line larger than the limit gives :too_large, after the actions before it" do
      {actions, parser} = EventStream.parse(EventStream.new("", 10), "data:a\n\ndata:123456\n")
      assert actions == [{:dispatch, "", "message", "a"}, :too_large]
      assert %{phase: :stopped, pending: "", data: nil} = parser
    end

    test "a line with no end that grows larger than the limit gives :too_large" do
      {[], parser} = EventStream.parse(EventStream.new("", 10), "data:")
      {[], parser} = EventStream.parse(parser, "12345")
      assert parser.pending == "data:12345"
      assert {[:too_large], %{pending: ""}} = EventStream.parse(parser, "6")
    end

    test "data larger than the limit gives :too_large, and the parser keeps no data" do
      {[], parser} = EventStream.parse(EventStream.new("", 10), "data:12345\n")
      assert parser.data == "12345"
      {[], parser} = EventStream.parse(parser, "data:1234\n")
      assert parser.data == "12345\n1234"
      assert {[:too_large], %{data: nil}} = EventStream.parse(parser, "data:\n")
    end

    test "a line and data of the size of the limit are accepted" do
      chunk = "data:1234567890\n\ndata:1234567\ndata:1234567\n\n"

      assert parse([chunk], "", 15) == [
               {:dispatch, "", "message", "1234567890"},
               {:dispatch, "", "message", "1234567\n1234567"}
             ]
    end

    test "after :too_large, the parser gives no actions" do
      {[:too_large], parser} = EventStream.parse(EventStream.new("", 5), "data:1\n")
      assert EventStream.parse(parser, "\n\nretry:1\n") == {[], parser}
    end

    test "a BOM at the start is not a part of the first line" do
      assert parse([<<0xEF, 0xBB, 0xBF>> <> "data:1\n\n"], "", 6) == [
               {:dispatch, "", "message", "1"}
             ]
    end

    test "the limit :infinity is the default" do
      assert EventStream.new().limit == :infinity
      assert EventStream.new("7").limit == :infinity
    end
  end
end
