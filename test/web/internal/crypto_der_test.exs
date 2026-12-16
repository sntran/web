defmodule Web.Internal.Crypto.DERTest do
  # The reader and the writer of DER for the key formats of the Web
  # Cryptography API: see `Web.Internal.Crypto.DER`. The reader refuses each
  # encoding that DER does not allow.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Internal.Crypto.DER
  alias Web.Test.Cost

  @long :binary.copy("a", 200)

  describe "single/1" do
    test "reads one element, with the short and the long form of the length" do
      assert DER.single(<<0x04, 2, "ab">>) == {:ok, 0x04, "ab"}
      assert DER.single(<<0x04, 0x81, 200, @long::binary>>) == {:ok, 0x04, @long}
      assert DER.single(DER.element(0x04, @long)) == {:ok, 0x04, @long}

      assert DER.element(0x04, :binary.copy("a", 300)) |> binary_part(0, 4) ==
               <<0x04, 0x82, 1, 44>>
    end

    test "refuses bytes after the element, a short content, and a tag of more than one byte" do
      assert DER.single(<<0x04, 2, "ab", 0>>) == :error
      assert DER.single(<<0x04, 3, "ab">>) == :error
      assert DER.single(<<0x1F, 1, 0>>) == :error
      assert DER.single(<<>>) == :error
    end

    test "refuses a length that is not in its shortest form" do
      # The long form of a length below 128.
      assert DER.single(<<0x04, 0x81, 2, "ab">>) == :error
      # A zero byte at the start of a long form.
      assert DER.single(<<0x04, 0x82, 0, 200, @long::binary>>) == :error
      # The indefinite form, and a length of more than 4 bytes.
      assert DER.single(<<0x04, 0x80, "ab", 0, 0>>) == :error
      assert DER.single(<<0x04, 0x85, 0, 0, 0, 0, 2, "ab">>) == :error
    end
  end

  describe "sequence/1 and elements/1" do
    test "reads the elements of a SEQUENCE" do
      bytes = DER.sequence_of([DER.encode_integer(5), DER.encode_null()])
      assert DER.sequence(bytes) == {:ok, [{0x02, <<5>>}, {0x05, <<>>}]}
      assert DER.elements(<<>>) == {:ok, []}
    end

    test "refuses an element that is not a SEQUENCE, and a bad element in it" do
      assert DER.sequence(<<0x04, 0>>) == :error
      assert DER.sequence(<<0x30, 2, 0x04, 5>>) == :error
    end
  end

  describe "integer/1 and bit_string/1" do
    test "read a non-negative INTEGER in its shortest form" do
      assert DER.integer(<<0>>) == {:ok, 0}
      assert DER.integer(<<0, 0x80>>) == {:ok, 128}
      assert DER.integer(<<1, 0, 1>>) == {:ok, 65_537}
      assert DER.encode_integer(128) == <<0x02, 2, 0, 0x80>>
      assert DER.encode_integer(0) == <<0x02, 1, 0>>
    end

    test "refuse a zero byte that is not necessary, a negative value, and no content" do
      assert DER.integer(<<0, 0x7F>>) == :error
      assert DER.integer(<<0x80>>) == :error
      assert DER.integer(<<>>) == :error
    end

    test "a BIT STRING must have no unused bits" do
      assert DER.bit_string(<<0, "ab">>) == {:ok, "ab"}
      assert DER.bit_string(<<1, "ab">>) == :error
      assert DER.bit_string(<<>>) == :error
    end
  end

  describe "oid/1" do
    test "reads the arcs of each first arc" do
      for arcs <- [{1, 2, 840, 113_549, 1, 1, 1}, {0, 39}, {1, 0}, {2, 999, 3}, {1, 3, 101, 112}] do
        assert DER.oid(content(DER.encode_oid(arcs))) == {:ok, arcs}
      end
    end

    test "refuses no content, a value that is not in its shortest form, and a cut value" do
      assert DER.oid(<<>>) == :error
      assert DER.oid(<<0x2A, 0x80, 0x01>>) == :error
      assert DER.oid(<<0x2A, 0x86>>) == :error
    end

    test "reads a content of 128 bytes and refuses a longer content" do
      arc = :binary.copy(<<0x81>>, 126) <> <<0x01>>
      {:ok, {1, 2, value}} = DER.oid(<<0x2A, arc::binary>>)

      assert DER.oid(content(DER.encode_oid({1, 2, value}))) == {:ok, {1, 2, value}}
      assert DER.oid(<<0x2A, 0x81, arc::binary>>) == :error
      assert DER.oid(:binary.copy(<<0x2A>>, 129)) == :error
    end

    # The decode of an arc of many bytes shifts a large integer for each
    # byte. With no limit of the size, the cost grows as the square of the
    # size.
    test "the cost of a long content does not grow with its size" do
      cost = fn size ->
        content = <<0x2A>> <> :binary.copy(<<0xFF>>, size) <> <<0x01>>
        Cost.reductions(fn -> DER.oid(content) end)
      end

      largest = cost.(126)
      assert cost.(1_000) <= largest
      assert cost.(100_000) <= largest
    end

    property "reads the arcs of a content of at most 128 bytes, and refuses a longer content" do
      check all(
              first <- integer(0..2),
              second <- integer(0..39),
              rest <- list_of(one_of([integer(0..200), integer(0..(2 ** 400))]), max_length: 12),
              max_runs: 200
            ) do
        arcs = List.to_tuple([first, second | rest])
        content = content(DER.encode_oid(arcs))

        if byte_size(content) <= 128 do
          assert DER.oid(content) == {:ok, arcs}
        else
          assert DER.oid(content) == :error
        end
      end
    end
  end

  describe "the cost of the reader" do
    # Each step of the reader takes a part of the data once: the cost grows
    # in proportion to the size of the data.
    test "grows in proportion to the count of elements and to the size of a content" do
      sequence = fn count ->
        bytes = DER.sequence_of(List.duplicate(DER.encode_integer(1), count))
        Cost.reductions(fn -> {:ok, _elements} = DER.sequence(bytes) end)
      end

      integer = fn size ->
        bytes = DER.element(0x02, <<1>> <> :binary.copy(<<0xAB>>, size))

        Cost.reductions(fn ->
          {:ok, 0x02, content} = DER.single(bytes)
          {:ok, _value} = DER.integer(content)
        end)
      end

      assert sequence.(100_000) <= 15 * sequence.(10_000)
      assert integer.(1_000_000) <= 15 * integer.(100_000)
    end
  end

  describe "algorithm/2, spki/1, and pkcs8/1" do
    @rsa {1, 2, 840, 113_549, 1, 1, 1}

    test "read the parameters of an algorithm identifier" do
      oid = DER.encode_oid(@rsa)
      read = fn items -> DER.algorithm(0x30, content(DER.sequence_of(items))) end

      assert read.([oid]) == {:ok, @rsa, :absent}
      assert read.([oid, DER.encode_null()]) == {:ok, @rsa, :null}
      assert read.([oid, DER.encode_integer(1)]) == {:ok, @rsa, {0x02, <<1>>}}
      assert read.([]) == :error
      assert read.([DER.encode_null()]) == :error
      assert DER.algorithm(0x04, content(DER.encode_oid(@rsa))) == :error
    end

    test "spki/1 reads a SubjectPublicKeyInfo and refuses other data" do
      assert DER.spki(DER.encode_spki(@rsa, DER.encode_null(), "key")) ==
               {:ok, @rsa, :null, "key"}

      assert DER.spki(DER.sequence_of([DER.encode_null(), DER.encode_bit_string("key")])) ==
               :error

      assert DER.spki(DER.encode_null()) == :error
    end

    test "pkcs8/1 reads the version 0 and 1, with the optional fields of each" do
      attributes = DER.element(0xA0, DER.sequence_of([]))
      public = DER.element(0x81, <<0, "public">>)
      read = fn version, fields -> DER.pkcs8(pkcs8(version, fields)) end

      assert DER.pkcs8(DER.encode_pkcs8(@rsa, nil, "key")) == {:ok, @rsa, :absent, "key"}
      assert read.(0, [attributes]) == {:ok, @rsa, :absent, "key"}
      assert read.(1, [attributes, public]) == {:ok, @rsa, :absent, "key"}
      assert read.(1, [public]) == {:ok, @rsa, :absent, "key"}

      # The public key is only in version 1, after the attributes.
      assert read.(0, [public]) == :error
      assert read.(1, [public, attributes]) == :error
      assert read.(2, []) == :error
      assert DER.pkcs8(DER.encode_null()) == :error
    end
  end

  defp content(element) do
    {:ok, _tag, content} = DER.single(element)
    content
  end

  defp pkcs8(version, fields) do
    DER.sequence_of([
      DER.encode_integer(version),
      DER.sequence_of([DER.encode_oid(@rsa)]),
      DER.encode_octet_string("key") | fields
    ])
  end
end
