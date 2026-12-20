defmodule Web.ArrayBufferResizableTest do
  # The resizable ArrayBuffer of ECMAScript 2024, and the views that track
  # its length.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web.Test.Dynamic, only: [dynamic: 1]

  alias Web.ArrayBuffer
  alias Web.RangeError
  alias Web.TypeError
  alias Web.Uint8Array

  @max_index 2 ** 53 - 1

  defp resizable(data, max), do: ArrayBuffer.new(data, max_byte_length: max)

  defp getters(view),
    do: {Uint8Array.byte_offset(view), Uint8Array.byte_length(view), Uint8Array.length(view)}

  describe "new/2" do
    test "makes a resizable buffer, and allocates only the length" do
      buffer = ArrayBuffer.new(3, max_byte_length: @max_index)

      assert ArrayBuffer.resizable?(buffer)
      assert ArrayBuffer.max_byte_length(buffer) == @max_index
      assert ArrayBuffer.byte_length(buffer) == 3
      assert to_string(buffer) == <<0, 0, 0>>
      assert byte_size(buffer.data) == 3
      refute ArrayBuffer.detached?(buffer)

      from_binary = ArrayBuffer.new("abc", %{max_byte_length: 5})
      assert ArrayBuffer.resizable?(from_binary)
      assert {to_string(from_binary), ArrayBuffer.max_byte_length(from_binary)} == {"abc", 5}
      assert ArrayBuffer.byte_length(ArrayBuffer.new(0, max_byte_length: 0)) == 0
    end

    test "with no maximum length makes a buffer with a fixed length" do
      for options <- [[], [max_byte_length: nil], %{}, [other: 1]] do
        buffer = ArrayBuffer.new("ab", options)

        refute ArrayBuffer.resizable?(buffer)
        assert ArrayBuffer.max_byte_length(buffer) == 2
        assert is_reference(ArrayBuffer.identity(buffer))
        assert to_string(buffer) == "ab"
      end

      assert to_string(ArrayBuffer.new(2, [])) == <<0, 0>>
    end

    test "checks the maximum length before it allocates the bytes" do
      assert_raise RangeError, "The length 4 is larger than the maximum length 3.", fn ->
        ArrayBuffer.new(4, max_byte_length: 3)
      end

      assert_raise RangeError, ~r/larger than the maximum length/, fn ->
        ArrayBuffer.new("abcd", max_byte_length: 3)
      end

      # The VM cannot allocate this length: the check comes first.
      assert_raise RangeError, ~r/larger than the maximum length/, fn ->
        ArrayBuffer.new(@max_index, max_byte_length: 1)
      end

      # ToIndex(length) comes before the check of the maximum length.
      assert_raise RangeError, ~r/byte length must be from 0 to 2\^53 - 1/, fn ->
        ArrayBuffer.new(2 ** 60, max_byte_length: 1)
      end
    end

    test "refuses a maximum length that is not an index, and options that are not valid" do
      assert_raise RangeError, "The maximum length must be from 0 to 2^53 - 1, got: -1", fn ->
        ArrayBuffer.new(0, max_byte_length: -1)
      end

      assert_raise RangeError, ~r/from 0 to 2\^53 - 1/, fn ->
        ArrayBuffer.new(0, max_byte_length: @max_index + 1)
      end

      assert_raise TypeError, "The maximum length must be an integer, got: 1.5", fn ->
        ArrayBuffer.new(0, max_byte_length: 1.5)
      end

      for options <- [[1], :options] do
        assert_raise TypeError, ~r/must be a keyword list or a map/, fn ->
          ArrayBuffer.new(0, Process.get(:no_key, options))
        end
      end

      # The length is checked first, as ToIndex(length) of the constructor.
      assert_raise Web.RangeError, ~r/byte length must be/, fn ->
        ArrayBuffer.new(-1, max_byte_length: -1)
      end

      # A first argument that is not a binary or an integer raises as for
      # new/1, before the options.
      for input <- [:bytes, 1.5, nil] do
        assert_raise TypeError, ~r/must be a binary or a byte length/, fn ->
          ArrayBuffer.new(Process.get(:no_key, input), Process.get(:no_key, :options))
        end
      end
    end
  end

  describe "resize/2" do
    test "adds zero bytes or cuts the bytes, and each copy sees the new length" do
      buffer = resizable("abcd", 8)
      copy = buffer

      grown = ArrayBuffer.resize(buffer, 6)
      assert grown.data == <<"abcd", 0, 0>>

      for value <- [buffer, copy, grown] do
        assert ArrayBuffer.byte_length(value) == 6
        assert to_string(value) == <<"abcd", 0, 0>>
      end

      shrunk = ArrayBuffer.resize(grown, 1)

      for value <- [buffer, grown, shrunk] do
        assert ArrayBuffer.byte_length(value) == 1
        assert to_string(value) == "a"
        assert ArrayBuffer.max_byte_length(value) == 8
      end

      assert ArrayBuffer.identity(shrunk) == ArrayBuffer.identity(buffer)
      assert to_string(ArrayBuffer.resize(shrunk, 0)) == ""

      # The bytes of the length 0 are no bytes: a grow after it gives zeros.
      assert to_string(ArrayBuffer.resize(buffer, 8)) == <<0::64>>
    end

    test "is visible in a different process, and from a different process" do
      buffer = resizable("abcd", 8)
      test = self()

      holder =
        spawn(fn ->
          receive do
            :check -> send(test, {:length, ArrayBuffer.byte_length(buffer), to_string(buffer)})
          end
        end)

      Task.await(Task.async(fn -> ArrayBuffer.resize(buffer, 2) end))
      assert ArrayBuffer.byte_length(buffer) == 2

      send(holder, :check)
      assert_receive {:length, 2, "ab"}
    end

    test "of a copy that has an old length uses the length of the buffer" do
      buffer = resizable("abcd", 8)
      shrunk = ArrayBuffer.resize(buffer, 2)

      # The struct `buffer` has the length 4. The bytes after the length 2
      # of the buffer are zeros in the result, as in ECMAScript.
      grown = ArrayBuffer.resize(buffer, 6)
      assert grown.data == <<"ab", 0, 0, 0, 0>>
      assert to_string(shrunk) == <<"ab", 0, 0, 0, 0>>

      # A different copy that was made before the shrink has its own bytes
      # between the two lengths: see the moduledoc.
      assert to_string(buffer) == <<"abcd", 0, 0>>
    end

    test "from many processes at the same time gives each process zeros after the bytes" do
      buffer = resizable(:binary.copy("x", 64), 128)
      lengths = Enum.map(1..32, &(&1 * 4))

      results =
        lengths
        |> Enum.map(fn length -> Task.async(fn -> ArrayBuffer.resize(buffer, length) end) end)
        |> Task.await_many()

      for {result, length} <- Enum.zip(results, lengths) do
        assert byte_size(result.data) == length
        assert result.data =~ ~r/\Ax*\x00*\z/
      end

      assert ArrayBuffer.byte_length(buffer) in lengths
    end

    test "refuses a length above the maximum length, and a length that is not an index" do
      buffer = resizable("ab", 4)

      assert_raise RangeError, "The length 5 is larger than the maximum length 4.", fn ->
        ArrayBuffer.resize(buffer, 5)
      end

      assert_raise RangeError, "The length must be from 0 to 2^53 - 1, got: -1", fn ->
        ArrayBuffer.resize(buffer, -1)
      end

      assert_raise TypeError, "The length must be an integer, got: 1.0", fn ->
        ArrayBuffer.resize(buffer, dynamic(1.0))
      end

      assert ArrayBuffer.byte_length(buffer) == 2
    end

    test "refuses a buffer with a fixed length" do
      assert_raise TypeError, "Cannot resize an ArrayBuffer with a fixed length", fn ->
        ArrayBuffer.resize(ArrayBuffer.new("ab"), 1)
      end
    end

    test "refuses a detached buffer, also before the check of the maximum length" do
      buffer = resizable("ab", 4)
      detached = ArrayBuffer.detach(buffer)

      for value <- [buffer, detached], length <- [1, 5] do
        assert_raise TypeError, "Cannot resize a detached ArrayBuffer", fn ->
          ArrayBuffer.resize(value, length)
        end
      end
    end
  end

  describe "the detach of a resizable buffer" do
    test "makes each copy detached, with the length 0 and the maximum length 0" do
      buffer = resizable("abcd", 8)
      grown = ArrayBuffer.resize(buffer, 6)
      detached = ArrayBuffer.detach(buffer)

      assert detached.data == <<>>

      for value <- [buffer, grown, detached] do
        assert ArrayBuffer.detached?(value)
        assert ArrayBuffer.resizable?(value)
        assert ArrayBuffer.byte_length(value) == 0
        assert ArrayBuffer.max_byte_length(value) == 0

        assert_raise TypeError, "Cannot access a detached ArrayBuffer", fn ->
          to_string(value)
        end
      end
    end
  end

  describe "transfer/2" do
    test "keeps the resizable state and the maximum length" do
      buffer = resizable("abcd", 8)
      moved = ArrayBuffer.transfer(buffer)

      assert to_string(moved) == "abcd"
      assert ArrayBuffer.resizable?(moved)
      assert ArrayBuffer.max_byte_length(moved) == 8
      assert ArrayBuffer.detached?(buffer)
      refute ArrayBuffer.identity(moved) == ArrayBuffer.identity(buffer)

      grown = ArrayBuffer.transfer(moved, 8)
      assert to_string(grown) == <<"abcd", 0, 0, 0, 0>>
      assert to_string(ArrayBuffer.resize(grown, 2)) == "ab"
    end

    test "uses the length of the buffer, also after a resize of a different copy" do
      buffer = resizable("abcd", 8)
      _grown = ArrayBuffer.resize(buffer, 6)
      assert to_string(ArrayBuffer.transfer(buffer)) == <<"abcd", 0, 0>>
    end

    test "refuses a length above the maximum length, and the buffer stays attached" do
      buffer = resizable("abcd", 8)

      assert_raise RangeError, "The length 9 is larger than the maximum length 8.", fn ->
        ArrayBuffer.transfer(buffer, 9)
      end

      refute ArrayBuffer.detached?(buffer)
      _moved = ArrayBuffer.transfer(buffer)

      # The check of the detached state comes first.
      assert_raise TypeError, "Cannot transfer a detached ArrayBuffer", fn ->
        ArrayBuffer.transfer(buffer, 9)
      end
    end
  end

  describe "transfer_to_fixed_length/2" do
    test "makes a buffer with a fixed length, from a resizable buffer" do
      buffer = resizable("abcd", 8)
      fixed = ArrayBuffer.transfer_to_fixed_length(buffer, 6)

      refute ArrayBuffer.resizable?(fixed)
      assert to_string(fixed) == <<"abcd", 0, 0>>
      assert ArrayBuffer.max_byte_length(fixed) == 6
      assert ArrayBuffer.detached?(buffer)

      assert_raise TypeError, "Cannot resize an ArrayBuffer with a fixed length", fn ->
        ArrayBuffer.resize(fixed, 1)
      end

      # The maximum length of the old buffer is not a limit.
      assert to_string(ArrayBuffer.transfer_to_fixed_length(resizable("ab", 2), 4)) ==
               <<"ab", 0, 0>>
    end

    test "moves the bytes of a buffer with a fixed length" do
      buffer = ArrayBuffer.new("xyz")
      assert to_string(ArrayBuffer.transfer_to_fixed_length(buffer)) == "xyz"
      assert ArrayBuffer.detached?(buffer)
      assert to_string(ArrayBuffer.transfer_to_fixed_length(ArrayBuffer.new("xy"), 1)) == "x"
    end

    test "refuses a detached buffer and a length that is not valid" do
      buffer = resizable("ab", 4)
      _moved = ArrayBuffer.transfer(buffer)

      assert_raise TypeError, "Cannot transfer a detached ArrayBuffer", fn ->
        ArrayBuffer.transfer_to_fixed_length(buffer)
      end

      assert_raise TypeError, ~r/new length must be an integer/, fn ->
        ArrayBuffer.transfer_to_fixed_length(ArrayBuffer.new("a"), 1.5)
      end

      assert_raise RangeError, ~r/new length must be from 0 to 2\^53 - 1/, fn ->
        ArrayBuffer.transfer_to_fixed_length(ArrayBuffer.new("a"), -1)
      end
    end
  end

  describe "replace/3 of a resizable buffer" do
    test "writes into the bytes of the length of the buffer" do
      buffer = resizable("abcd", 8)
      _grown = ArrayBuffer.resize(buffer, 6)
      replaced = ArrayBuffer.replace(buffer, 4, "ef")

      assert to_string(replaced) == "abcdef"
      assert ArrayBuffer.identity(replaced) == ArrayBuffer.identity(buffer)
      assert ArrayBuffer.max_byte_length(replaced) == 8
    end

    test "of a detached copy uses the bytes of the copy, as for a fixed length" do
      buffer = resizable("abcd", 8)
      _detached = ArrayBuffer.detach(buffer)
      assert ArrayBuffer.replace(buffer, 0, "z").data == "zbcd"
    end
  end

  describe "a resizable buffer from a different node" do
    # A reference that is not an `:atomics` array on this node.
    defp foreign(data, max),
      do: %ArrayBuffer{id: {make_ref(), max}, data: data, byte_length: byte_size(data)}

    test "has the length of its bytes, and a resize changes only the copy" do
      buffer = foreign("abcd", 8)

      assert ArrayBuffer.resizable?(buffer)
      refute ArrayBuffer.detached?(buffer)
      assert ArrayBuffer.byte_length(buffer) == 4
      assert ArrayBuffer.max_byte_length(buffer) == 8
      assert to_string(buffer) == "abcd"

      grown = ArrayBuffer.resize(buffer, 6)
      assert to_string(grown) == <<"abcd", 0, 0>>
      assert ArrayBuffer.byte_length(grown) == 6
      assert ArrayBuffer.byte_length(buffer) == 4
      assert to_string(Uint8Array.new(buffer, 1)) == "bcd"
    end

    test "is never detached" do
      buffer = foreign("abcd", 8)

      assert ArrayBuffer.detach(buffer).data == <<>>
      refute ArrayBuffer.detached?(buffer)
      assert to_string(ArrayBuffer.transfer(buffer)) == "abcd"
    end
  end

  describe "a view of a resizable buffer" do
    test "with no length tracks the length of the buffer" do
      buffer = resizable("abcd", 8)
      view = Uint8Array.new(buffer, 1)

      assert view.byte_length == :auto
      assert getters(view) == {1, 3, 3}
      assert to_string(view) == "bcd"

      grown = ArrayBuffer.resize(buffer, 6)
      assert getters(view) == {1, 5, 5}
      assert to_string(view) == <<"bcd", 0, 0>>

      at_end = ArrayBuffer.resize(grown, 1)
      assert getters(view) == {1, 0, 0}
      assert to_string(view) == ""

      _empty = ArrayBuffer.resize(at_end, 0)
      assert getters(view) == {0, 0, 0}
      assert inspect(view) == "#Web.Uint8Array<out of bounds>"

      assert_raise TypeError, "The Uint8Array is out of the bounds of its ArrayBuffer", fn ->
        to_string(view)
      end
    end

    test "with a length goes out of bounds when the buffer ends before the view" do
      buffer = resizable("abcdef", 8)
      view = Uint8Array.new(buffer, 2, 2)
      assert {view.byte_length, getters(view)} == {2, {2, 2, 2}}

      shrunk = ArrayBuffer.resize(buffer, 3)
      assert getters(view) == {0, 0, 0}
      assert inspect(view) == "#Web.Uint8Array<out of bounds>"
      assert_raise TypeError, ~r/out of the bounds/, fn -> to_string(view) end

      _grown = ArrayBuffer.resize(shrunk, 4)
      assert getters(view) == {2, 2, 2}
      assert to_string(view) == "cd"
      assert inspect(view) == ~s(#Web.Uint8Array<"cd">)
    end

    test "of a detached buffer has the offset 0 and the length 0" do
      buffer = resizable("abcd", 8)
      views = [Uint8Array.new(buffer, 1), Uint8Array.new(buffer, 1, 2)]
      _moved = ArrayBuffer.transfer(buffer)

      for view <- views do
        assert getters(view) == {0, 0, 0}
        assert inspect(view) == "#Web.Uint8Array<detached>"

        assert_raise TypeError, "Cannot access a detached ArrayBuffer", fn ->
          to_string(view)
        end
      end
    end

    test "checks the offset and the length against the length of the buffer" do
      buffer = resizable("abcd", 8)

      assert_raise Web.RangeError, "The byte offset 5 is out of the buffer", fn ->
        Uint8Array.new(buffer, 5)
      end

      assert_raise Web.RangeError, "The length 3 is out of the buffer", fn ->
        Uint8Array.new(buffer, 2, 3)
      end

      assert Uint8Array.byte_length(Uint8Array.new(buffer, 4)) == 0
    end

    test "is read with the length of the buffer by base64 and hex" do
      buffer = resizable(2, 8)
      view = Uint8Array.new(buffer)
      _grown = ArrayBuffer.resize(buffer, 4)

      {result, changed} = Uint8Array.set_from_hex(view, "0102030405")
      assert result == %{read: 8, written: 4}
      assert to_string(changed) == <<1, 2, 3, 4>>
      assert Uint8Array.to_base64(changed) == "AQIDBA=="
      assert Uint8Array.to_hex(changed) == "01020304"

      {result, _changed} = Uint8Array.set_from_base64(view, "AQID")
      assert result == %{read: 4, written: 3}
    end

    test "out of bounds is refused by base64 and hex" do
      buffer = resizable("abcd", 8)
      view = Uint8Array.new(buffer, 0, 4)
      _shrunk = ArrayBuffer.resize(buffer, 2)

      for write <- [
            fn -> Uint8Array.set_from_base64(view, "AA") end,
            fn -> Uint8Array.set_from_hex(view, "00") end,
            fn -> Uint8Array.to_base64(view) end,
            fn -> Uint8Array.to_hex(view) end
          ] do
        assert_raise TypeError, "The Uint8Array is out of the bounds of its ArrayBuffer", write
      end
    end

    test "has the size of its length now in a ByteLengthQueuingStrategy" do
      %{size: size} = Web.ByteLengthQueuingStrategy.new(high_water_mark: 1)
      buffer = resizable("abcd", 8)
      view = Uint8Array.new(buffer)
      _grown = ArrayBuffer.resize(buffer, 7)

      assert size.(view) == 7
      assert size.(buffer) == 7
      assert size.(Uint8Array.new(ArrayBuffer.new("abc"), 1)) == 2
    end
  end

  describe "a view of a buffer with a fixed length" do
    test "has the getters of its fields" do
      view = Uint8Array.new(ArrayBuffer.new("hello"), 1, 3)
      assert getters(view) == {1, 3, 3}
      assert Uint8Array.byte_length(Uint8Array.new(ArrayBuffer.new("hello"))) == 5
    end
  end

  describe "properties" do
    property "each copy reads the bytes of the last resize, and zeros after its own bytes" do
      check all(
              data <- binary(max_length: 16),
              lengths <- list_of(integer(0..16), max_length: 6)
            ) do
        buffer = resizable(data, 16)

        # `model` is the content of the buffer in ECMAScript.
        {last, model} =
          Enum.reduce(lengths, {buffer, data}, fn length, {current, model} ->
            {ArrayBuffer.resize(current, length), fit(model, length)}
          end)

        assert to_string(last) == model
        assert ArrayBuffer.byte_length(buffer) == byte_size(model)
        assert to_string(buffer) == fit(data, byte_size(model))
        assert to_string(Uint8Array.new(buffer)) == to_string(buffer)
      end
    end

    property "a view of a resizable buffer reads the same bytes as a view of a copy" do
      check all(
              data <- binary(max_length: 16),
              length <- integer(0..16),
              offset <- integer(0..byte_size(data)),
              view_length <- one_of([constant(nil), integer(0..(byte_size(data) - offset))])
            ) do
        buffer = resizable(data, 16)
        view = Uint8Array.new(buffer, offset, view_length)
        resized = ArrayBuffer.resize(buffer, length)
        bytes = to_string(resized)
        end_of_view = offset + (view_length || 0)

        cond do
          view_length == nil and offset <= length ->
            assert to_string(view) == binary_part(bytes, offset, length - offset)

          is_integer(view_length) and end_of_view <= length ->
            assert to_string(view) == binary_part(bytes, offset, view_length)

          true ->
            assert getters(view) == {0, 0, 0}
        end
      end
    end
  end

  defp fit(data, length) when length <= byte_size(data), do: binary_part(data, 0, length)
  defp fit(data, length), do: data <> :binary.copy(<<0>>, length - byte_size(data))
end
