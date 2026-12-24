defmodule Web.Uint8ArrayTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.ArrayBuffer
  alias Web.Uint8Array

  test "new/3 defaults length to remaining bytes" do
    buffer = ArrayBuffer.new("hello")
    uint8 = Uint8Array.new(buffer, 2)

    assert uint8.byte_offset == 2
    assert uint8.byte_length == 3
    assert to_string(uint8) == "llo"
  end

  test "new/3 raises on invalid offset" do
    buffer = ArrayBuffer.new("hello")

    assert_raise Web.RangeError, "The byte offset 6 is out of the buffer", fn ->
      Uint8Array.new(buffer, 6)
    end
  end

  test "the constant BYTES_PER_ELEMENT is the size of one element" do
    assert Uint8Array.bytes_per_element() == 1
    view = Uint8Array.from("hello")
    assert byte_size(to_string(view)) == view.byte_length * Uint8Array.bytes_per_element()
  end

  test "new/3 raises on invalid length" do
    buffer = ArrayBuffer.new("hello")

    assert_raise Web.RangeError, "The length 2 is out of the buffer", fn ->
      Uint8Array.new(buffer, 4, 2)
    end
  end

  # The constructor `%TypedArray%` of ECMAScript.
  describe "new with a source that is not a buffer" do
    test "makes a view with no bytes" do
      view = Uint8Array.new()
      assert {to_string(view), Uint8Array.length(view), view.byte_offset} == {"", 0, 0}
    end

    test "makes a view with a number of zero bytes" do
      for length <- [0, 1, 12] do
        view = Uint8Array.new(length)
        assert to_string(view) == :binary.copy(<<0>>, length)
        assert ArrayBuffer.byte_length(view.buffer) == length
      end

      assert 12 |> Uint8Array.new() |> Web.Crypto.get_random_values() |> Uint8Array.length() == 12
    end

    test "refuses a length that is not possible" do
      for length <- [-1, 2 ** 53] do
        assert_raise Web.RangeError, ~r/must be from 0 to 2\^53 - 1/, fn ->
          Uint8Array.new(length)
        end
      end
    end

    test "copies the bytes of a view" do
      source = Uint8Array.new(ArrayBuffer.new("hello"), 1, 3)
      copy = Uint8Array.new(source)
      assert {to_string(copy), copy.byte_offset} == {"ell", 0}
      assert ArrayBuffer.byte_length(copy.buffer) == 3

      ArrayBuffer.transfer(source.buffer)
      assert to_string(copy) == "ell"
      assert_raise Web.TypeError, fn -> Uint8Array.new(source) end
    end

    test "refuses a view that is out of the bounds of its buffer" do
      buffer = ArrayBuffer.new("abcd", max_byte_length: 8)
      view = Uint8Array.new(buffer, 1, 3)
      ArrayBuffer.resize(buffer, 2)
      assert_raise Web.TypeError, fn -> Uint8Array.new(view) end
    end

    test "takes the numbers of each enumerable" do
      for source <- [[1, 2, 3], 1..3, Stream.map(0..2, &(&1 + 1)), Web.Iterator.from([1, 2, 3])] do
        assert source |> Uint8Array.new() |> to_string() == <<1, 2, 3>>
      end

      assert [] |> Uint8Array.new() |> to_string() == ""
      assert 1..0//1 |> Uint8Array.new() |> to_string() == ""
    end

    test "uses the offset and the length only for a buffer" do
      assert [1, 2, 3] |> Uint8Array.new(1, 1) |> to_string() == <<1, 2, 3>>
      assert 2 |> Uint8Array.new(1) |> to_string() == <<0, 0>>
    end

    test "refuses each other value" do
      for source <- [nil, :a, 1.5, "hello", {1, 2}] do
        error = assert_raise Web.TypeError, fn -> Uint8Array.new(source) end
        assert error.message =~ "The source of a Uint8Array must be"
      end

      for source <- [["a"], [1, nil], [[1]], %{a: 1}] do
        error = assert_raise Web.TypeError, fn -> Uint8Array.new(source) end
        assert error.message =~ "An element of a Uint8Array must be a number"
      end
    end

    property "converts each number as ToUint8" do
      number = one_of([integer(), integer(-(2 ** 70)..(2 ** 70)), float()])

      check all(numbers <- list_of(number)) do
        bytes = Enum.map(numbers, &(&1 |> trunc() |> Integer.mod(256)))
        assert numbers |> Uint8Array.new() |> to_string() == :binary.list_to_bin(bytes)
      end
    end
  end
end
