defmodule Web.CryptoTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.ArrayBuffer
  alias Web.Crypto
  alias Web.DOMException
  alias Web.QuotaExceededError
  alias Web.RangeError
  alias Web.TypeError
  alias Web.Uint8Array

  doctest Web.Crypto

  describe "get_random_values/1" do
    test "fills the view and keeps the identity of the buffer" do
      buffer = ArrayBuffer.new(64)
      input = Uint8Array.new(buffer)
      view = Crypto.get_random_values(input)

      assert view.byte_length == 64
      assert Uint8Array.identity(view) == Uint8Array.identity(input)
      assert ArrayBuffer.identity(view.buffer) == ArrayBuffer.identity(buffer)
      # 64 random bytes are all zero only with a chance of 2^-512.
      assert to_string(view) != :binary.copy(<<0>>, 64)
    end

    test "fills only the bytes of the view" do
      view = Uint8Array.new(ArrayBuffer.new(10), 3, 4)
      result = Crypto.get_random_values(view)

      assert <<0, 0, 0, _random::binary-size(4), 0, 0, 0>> = to_string(result.buffer)
      assert {result.byte_offset, result.byte_length} == {3, 4}
    end

    test "gives different bytes at each call" do
      view = Uint8Array.new(ArrayBuffer.new(32))
      first = to_string(Crypto.get_random_values(view))
      second = to_string(Crypto.get_random_values(view))
      assert first != second
    end

    test "accepts 65536 bytes and refuses 65537 bytes with QuotaExceededError" do
      view = Crypto.get_random_values(Uint8Array.new(ArrayBuffer.new(65_536)))
      assert view.byte_length == 65_536

      error =
        assert_raise QuotaExceededError, fn ->
          Crypto.get_random_values(Uint8Array.new(ArrayBuffer.new(65_537)))
        end

      assert error.name == "QuotaExceededError"
      assert error.code == 22
      assert error.quota == nil
      assert error.requested == nil
      assert error.message == "The view has 65537 bytes: the limit is 65536 bytes."
    end

    test "gives an empty view and a view of a detached buffer back" do
      empty = Uint8Array.new(ArrayBuffer.new(0))
      assert Crypto.get_random_values(empty) == empty

      view = Uint8Array.new(ArrayBuffer.new(8))
      _detached = ArrayBuffer.detach(view.buffer)
      assert Crypto.get_random_values(view) == view
    end

    # WebIDL refuses a view of a resizable buffer: the argument has no
    # [AllowResizable].
    test "refuses a view of a resizable buffer with a TypeError" do
      buffer = ArrayBuffer.new(4, max_byte_length: 8)

      for view <- [Uint8Array.new(buffer), Uint8Array.new(buffer, 0, 2)] do
        assert_raise Web.TypeError, ~r/resizable/, fn -> Crypto.get_random_values(view) end
      end
    end

    test "refuses a value that is not an array of integers with TypeMismatchError" do
      for value <- [ArrayBuffer.new(4), "bytes", [1, 2], nil] do
        error = assert_raise DOMException, fn -> Crypto.get_random_values(value) end
        assert error.name == "TypeMismatchError"
      end
    end
  end

  describe "random_uuid/1" do
    property "gives a version 4 UUID of RFC 9562" do
      check all(_index <- StreamData.integer(1..100)) do
        uuid = Crypto.random_uuid()

        assert uuid =~
                 ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/
      end
    end

    test "gives a new value at each call" do
      uuids = for _index <- 1..1000, do: Crypto.random_uuid()
      assert length(Enum.uniq(uuids)) == 1000
    end

    test "takes the version of a dictionary: 4 is the default" do
      for options <- [[], %{}, [version: 4], %{version: 4}, [version: nil], [other: 7]] do
        assert String.at(Crypto.random_uuid(options), 14) == "4"
      end

      for options <- [[version: 7], %{version: 7}] do
        assert String.at(Crypto.random_uuid(options), 14) == "7"
      end
    end

    test "refuses a different version, and options that are not a dictionary" do
      for version <- [1, 5, 8, 7.0, "7", :v7] do
        error = assert_raise RangeError, fn -> Crypto.random_uuid(version: version) end
        assert error.message == "The version of a UUID must be 4 or 7, got: #{inspect(version)}"
      end

      for options <- [7, nil, "7", [7], [{"version", 7}]] do
        assert_raise TypeError, ~r/options must be a keyword list or a map/, fn ->
          Crypto.random_uuid(options)
        end
      end
    end
  end

  # `randomUUIDv7()` of issue 561 of the Web Cryptography API, as an option.
  describe "random_uuid/1 with the version 7" do
    test "gives a version 7 UUID of RFC 9562 with the time of the call" do
      for _index <- 1..200 do
        before = System.system_time(:millisecond)
        uuid = Crypto.random_uuid(version: 7)
        time = uuid_time(uuid)

        assert uuid =~
                 ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/

        # Many calls of other tests at the same time can put the time some
        # milliseconds ahead of the clock.
        assert time in before..(System.system_time(:millisecond) + 1_000)//1
      end
    end

    # RFC 9562, section 6.2: 20,000 calls have many calls in one millisecond.
    test "gives values in the sequence of the calls" do
      uuids = for _index <- 1..20_000, do: Crypto.random_uuid(version: 7)

      assert uuids == uuids |> Enum.sort() |> Enum.uniq()
    end

    test "gives different values, in the sequence of the calls of each process" do
      lists =
        1..8
        |> Enum.map(fn _index ->
          Task.async(fn -> for _index <- 1..5_000, do: Crypto.random_uuid(version: 7) end)
        end)
        |> Task.await_many()

      for uuids <- lists, do: assert(uuids == Enum.sort(uuids))
      assert lists |> Enum.concat() |> Enum.uniq() |> length() == 40_000
    end

    # Each of the 62 random bits has the two values in 200 calls: a bit that
    # does not change has the probability 2^-199.
    test "has 62 random bits" do
      fields =
        for _index <- 1..200 do
          <<_time::48, 7::4, _fraction::12, 2::2, value::62>> =
            uuid_bytes(Crypto.random_uuid(version: 7))

          value
        end

      assert Enum.reduce(fields, 0, &Bitwise.bor/2) == Bitwise.bsl(1, 62) - 1
      assert Enum.reduce(fields, &Bitwise.band/2) == 0
      assert length(Enum.uniq(fields)) == 200
    end

    defp uuid_bytes(uuid), do: uuid |> String.replace("-", "") |> Base.decode16!(case: :lower)

    defp uuid_time(uuid) do
      <<time::48, _random::80>> = uuid_bytes(uuid)
      time
    end
  end

  describe "subtle/0" do
    test "gives the struct of SubtleCrypto" do
      assert Crypto.subtle() == %Web.SubtleCrypto{}
    end
  end

  describe "structured data" do
    test "Crypto and SubtleCrypto are not serializable" do
      for value <- [%Crypto{}, %Web.SubtleCrypto{}] do
        error = assert_raise DOMException, fn -> Web.structured_clone(value) end
        assert error.name == "DataCloneError"
      end
    end
  end
end
