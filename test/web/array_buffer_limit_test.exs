defmodule Web.ArrayBufferLimitTest do
  # The largest length that the library allocates for a buffer: the setting
  # `:max_array_buffer_length` (audit L-14). The step CreateByteDataBlock
  # of ECMAScript throws a RangeError when it cannot allocate the bytes,
  # and a failed allocation of the VM stops the node. The tests change the
  # setting, thus they do not run at the same time as other tests.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Web.ArrayBuffer
  alias Web.RangeError
  alias Web.TypeError

  @max_index 2 ** 53 - 1

  setup do
    previous = Application.fetch_env(:web, :max_array_buffer_length)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:web, :max_array_buffer_length, value)
        :error -> Application.delete_env(:web, :max_array_buffer_length)
      end
    end)
  end

  defp set_limit(limit), do: Application.put_env(:web, :max_array_buffer_length, limit)

  defp limit_error(fun) do
    error = assert_raise RangeError, fun
    assert error.message =~ "the setting :max_array_buffer_length"
  end

  test "the default is 4 GiB, and a length above it raises before the allocation" do
    # The check works with a small setting first: the length 2^53 - 1
    # below must not get to the allocation.
    set_limit(1)
    limit_error(fn -> ArrayBuffer.new(2) end)

    Application.delete_env(:web, :max_array_buffer_length)
    assert Web.Application.max_array_buffer_length() == 4_294_967_296

    # Before, `:binary.copy/2` got this length, and the VM stopped.
    for length <- [4_294_967_297, @max_index] do
      limit_error(fn -> ArrayBuffer.new(length) end)
      limit_error(fn -> ArrayBuffer.new(length, max_byte_length: @max_index) end)
      limit_error(fn -> ArrayBuffer.transfer(ArrayBuffer.new("hi"), length) end)
    end

    buffer = ArrayBuffer.new(0, max_byte_length: @max_index)
    limit_error(fn -> ArrayBuffer.resize(buffer, @max_index) end)
  end

  test "new/1 and new/2 with a length up to the setting" do
    set_limit(16)
    assert ArrayBuffer.byte_length(ArrayBuffer.new(16)) == 16
    limit_error(fn -> ArrayBuffer.new(17) end)

    assert ArrayBuffer.byte_length(ArrayBuffer.new(16, max_byte_length: 32)) == 16
    limit_error(fn -> ArrayBuffer.new(17, max_byte_length: 32) end)

    # The maximum length is not allocated, and a binary is in memory
    # already: they have no limit.
    assert ArrayBuffer.max_byte_length(ArrayBuffer.new(0, max_byte_length: @max_index)) ==
             @max_index

    bytes = :binary.copy("a", 40)
    assert to_string(ArrayBuffer.new(bytes)) == bytes
    assert to_string(ArrayBuffer.new(bytes, max_byte_length: 64)) == bytes

    # The check of the maximum length comes first, as in ECMAScript.
    assert_raise RangeError, ~r/larger than the maximum length 20/, fn ->
      ArrayBuffer.new(30, max_byte_length: 20)
    end

    set_limit(0)
    assert ArrayBuffer.byte_length(ArrayBuffer.new(0)) == 0
    limit_error(fn -> ArrayBuffer.new(1) end)
  end

  test "resize/2 up to the setting, after the checks of ECMAScript" do
    set_limit(16)
    buffer = ArrayBuffer.new("abc", max_byte_length: 64)

    assert to_string(ArrayBuffer.resize(buffer, 16)) == "abc" <> :binary.copy(<<0>>, 13)
    limit_error(fn -> ArrayBuffer.resize(buffer, 17) end)
    assert ArrayBuffer.byte_length(buffer) == 16

    assert_raise RangeError, ~r/larger than the maximum length 64/, fn ->
      ArrayBuffer.resize(buffer, 65)
    end

    # A detached buffer raises TypeError before the checks of the length.
    _moved = ArrayBuffer.transfer(buffer)

    for length <- [17, 65] do
      assert_raise TypeError, "Cannot resize a detached ArrayBuffer", fn ->
        ArrayBuffer.resize(buffer, length)
      end
    end
  end

  test "transfer/2 and transfer_to_fixed_length/2 up to the setting" do
    set_limit(16)

    for transfer <- [&ArrayBuffer.transfer/2, &ArrayBuffer.transfer_to_fixed_length/2],
        buffer <- [ArrayBuffer.new("abc"), ArrayBuffer.new("abc", max_byte_length: 64)] do
      limit_error(fn -> transfer.(buffer, 17) end)
      # The buffer stays attached when a check fails.
      refute ArrayBuffer.detached?(buffer)
      assert ArrayBuffer.byte_length(transfer.(buffer, 16)) == 16
      assert ArrayBuffer.detached?(buffer)

      # A detached buffer raises TypeError before the check of the length.
      assert_raise TypeError, "Cannot transfer a detached ArrayBuffer", fn ->
        transfer.(buffer, 17)
      end
    end

    # A transfer with no new length keeps the bytes: no allocation.
    large = ArrayBuffer.new(:binary.copy("a", 40))
    assert ArrayBuffer.byte_length(ArrayBuffer.transfer(large)) == 40
  end

  test "a setting that is not an integer from 0 to 2^53 - 1 raises ArgumentError" do
    for value <- [-1, @max_index + 1, :infinity, "4096", 1.5] do
      set_limit(value)

      assert_raise ArgumentError, ~r/setting :max_array_buffer_length of :web/, fn ->
        ArrayBuffer.new(1)
      end
    end

    set_limit(@max_index)
    assert ArrayBuffer.byte_length(ArrayBuffer.new(1)) == 1
  end

  # The model: ToIndex, then the maximum length, then the setting. An
  # operation that raises does not change the buffer.
  property "each operation with a length allocates only up to the setting" do
    check all(
            limit <- integer(0..48),
            length <-
              frequency([
                {12, integer(0..64)},
                {1, integer(-3..-1)},
                {1, constant(@max_index + 1)},
                {1, constant(2 ** 64)}
              ]),
            max <- one_of([constant(nil), integer(0..64)]),
            operation <- member_of([:new, :resize, :transfer, :transfer_to_fixed_length]),
            max_runs: 300
          ) do
      set_limit(limit)
      start = min(limit, max || limit)

      buffer =
        if max, do: ArrayBuffer.new(start, max_byte_length: max), else: ArrayBuffer.new(start)

      expected =
        cond do
          operation == :resize and max == nil -> :fixed
          length not in 0..@max_index -> :index
          max != nil and operation in [:new, :resize, :transfer] and length > max -> :max
          length > limit -> :limit
          true -> :ok
        end

      result =
        try do
          case operation do
            :new when max == nil -> ArrayBuffer.new(length)
            :new -> ArrayBuffer.new(length, max_byte_length: max)
            :resize -> ArrayBuffer.resize(buffer, length)
            :transfer -> ArrayBuffer.transfer(buffer, length)
            :transfer_to_fixed_length -> ArrayBuffer.transfer_to_fixed_length(buffer, length)
          end
        rescue
          error in [RangeError, TypeError] -> error
        end

      case expected do
        :ok ->
          assert ArrayBuffer.byte_length(result) == length
          assert byte_size(to_string(result)) == length

        :limit ->
          assert %RangeError{message: message} = result
          assert message =~ "the setting :max_array_buffer_length"
          assert ArrayBuffer.byte_length(buffer) == start

        :max ->
          assert %RangeError{message: message} = result
          assert message =~ "larger than the maximum length"
          assert ArrayBuffer.byte_length(buffer) == start

        :index ->
          assert %RangeError{message: message} = result
          assert message =~ "must be from 0 to 2^53 - 1"
          assert ArrayBuffer.byte_length(buffer) == start

        :fixed ->
          assert %TypeError{} = result
      end
    end
  end
end
