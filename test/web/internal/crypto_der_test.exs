defmodule Web.Internal.Crypto.DERTest do
  # The reader and the writer of DER for the key formats of the Web
  # Cryptography API: see `Web.Internal.Crypto.DER`. The reader refuses each
  # encoding that DER does not allow.
  use ExUnit.Case, async: true

  alias Web.Internal.Crypto.DER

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
