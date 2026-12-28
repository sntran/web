defmodule Web.SubtleCryptoVectorsTest do
  # The test vectors of the RFCs and of NIST for the algorithms of
  # `Web.SubtleCrypto`.
  use ExUnit.Case, async: true

  alias Web.SubtleCrypto

  # ---------------------------------------------------------------------------
  # Digests
  # ---------------------------------------------------------------------------

  describe "digest (FIPS 180-4 and FIPS 202, the message \"abc\")" do
    test "gives the digest of each hash function" do
      vectors = [
        {"SHA-1", "a9993e364706816aba3e25717850c26c9cd0d89d"},
        {"SHA-256", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"},
        {"SHA-384",
         "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7"},
        {"SHA-512",
         "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"},
        {"SHA3-256", "3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532"},
        {"SHA3-384",
         "ec01498288516fc926459f58e2c6ad8df9b473cb0fc08c2596da7cf0e49be4b298d88cea927ac7f539f1edf228376d25"},
        {"SHA3-512",
         "b751850b1a57168a5693cd924b6b096e08f621827444f70d884f5d0240d2712e10e116e9192af3c91a7ec57647e3934057340b4cf408d5a56592f8274eec53f0"}
      ]

      for {name, digest} <- vectors do
        assert hex(SubtleCrypto.digest(name, "abc")) == digest, name
      end
    end
  end

  # ---------------------------------------------------------------------------
  # HMAC (RFC 4231)
  # ---------------------------------------------------------------------------

  describe "HMAC (RFC 4231)" do
    @hmac_vectors [
      # Test case 1.
      {:binary.copy(<<0x0B>>, 20), "Hi There", "SHA-256",
       "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"},
      {:binary.copy(<<0x0B>>, 20), "Hi There", "SHA-384",
       "afd03944d84895626b0825f4ab46907f15f9dadbe4101ec682aa034c7cebc59cfaea9ea9076ede7f4af152e8b2fa9cb6"},
      {:binary.copy(<<0x0B>>, 20), "Hi There", "SHA-512",
       "87aa7cdea5ef619d4ff0b4241a1d6cb02379f4e2ce4ec2787ad0b30545e17cdedaa833b7d6b8a702038b274eaea3f4e4be9d914eeb61f1702e696c203a126854"},
      # Test case 2: a key shorter than the output.
      {"Jefe", "what do ya want for nothing?", "SHA-256",
       "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"},
      {"Jefe", "what do ya want for nothing?", "SHA-512",
       "164b7a7bfcf819e2e395fbe73b56e0a387bd64222e831fd610270cd7ea2505549758bf75c05a994a6d034f65f8f0e6fdcaeab1a34d4a6b4b636e070a38bce737"},
      # Test case 3.
      {:binary.copy(<<0xAA>>, 20), :binary.copy(<<0xDD>>, 50), "SHA-256",
       "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe"},
      # Test case 4.
      {Enum.into(1..25, <<>>, &<<&1>>), :binary.copy(<<0xCD>>, 50), "SHA-256",
       "82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b"},
      # Test case 6: a key longer than the block.
      {:binary.copy(<<0xAA>>, 131), "Test Using Larger Than Block-Size Key - Hash Key First",
       "SHA-256", "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"},
      {:binary.copy(<<0xAA>>, 131), "Test Using Larger Than Block-Size Key - Hash Key First",
       "SHA-512",
       "80b24263c7c1a3ebb71493c1dd7be8b49b46d1f41b4aeec1121b013783f8f3526b56d037e05f2598bd0fd2215d6a1e5295e64f73f63f0aec8b915a985d786598"},
      # Test case 7.
      {:binary.copy(<<0xAA>>, 131),
       "This is a test using a larger than block-size key and a larger than block-size data. The key needs to be hashed before being used by the HMAC algorithm.",
       "SHA-256", "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2"}
    ]

    test "sign gives the MAC, and verify accepts it" do
      for {key_bytes, data, hash, mac} <- @hmac_vectors do
        algorithm = %{name: "HMAC", hash: hash}

        key =
          await(SubtleCrypto.import_key("raw", key_bytes, algorithm, false, ["sign", "verify"]))

        assert hex(SubtleCrypto.sign("HMAC", key, data)) == mac
        assert await(SubtleCrypto.verify("HMAC", key, Base.decode16!(mac, case: :lower), data))
      end
    end

    test "verify refuses a changed MAC, a short MAC, and a long MAC" do
      {key_bytes, data, hash, mac} = hd(@hmac_vectors)

      key =
        await(
          SubtleCrypto.import_key("raw", key_bytes, %{name: "HMAC", hash: hash}, false, ["verify"])
        )

      <<first, rest::binary>> = mac = Base.decode16!(mac, case: :lower)

      refute await(
               SubtleCrypto.verify("HMAC", key, <<Bitwise.bxor(first, 1), rest::binary>>, data)
             )

      refute await(SubtleCrypto.verify("HMAC", key, binary_part(mac, 0, 31), data))
      refute await(SubtleCrypto.verify("HMAC", key, mac <> <<0>>, data))
      refute await(SubtleCrypto.verify("HMAC", key, mac, data <> "!"))
    end
  end

  # ---------------------------------------------------------------------------
  # HKDF (RFC 5869)
  # ---------------------------------------------------------------------------

  describe "HKDF (RFC 5869)" do
    test "derive_bits gives the output key material" do
      range = fn first, last -> Enum.into(first..last, <<>>, &<<&1>>) end

      vectors = [
        # Test case 1.
        {"SHA-256", :binary.copy(<<0x0B>>, 22), range.(0x00, 0x0C), range.(0xF0, 0xF9), 42,
         "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"},
        # Test case 2: longer inputs and outputs.
        {"SHA-256", range.(0x00, 0x4F), range.(0x60, 0xAF), range.(0xB0, 0xFF), 82,
         "b11e398dc80327a1c8e7f78c596a49344f012eda2d4efad8a050cc4c19afa97c59045a99cac7827271cb41c65e590e09da3275600c2f09b8367793a9aca3db71cc30c58179ec3e87c14c01d5c1f3434f1d87"},
        # Test case 3: an empty salt and info.
        {"SHA-256", :binary.copy(<<0x0B>>, 22), "", "", 42,
         "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8"},
        # Test case 4: SHA-1.
        {"SHA-1", :binary.copy(<<0x0B>>, 11), range.(0x00, 0x0C), range.(0xF0, 0xF9), 42,
         "085a01ea1b10f36933068b56efa5ad81a4f14b822f5b091568a9cdd4f155fda2c22e422478d305f3f896"},
        # Test case 7: SHA-1 with an empty salt.
        {"SHA-1", :binary.copy(<<0x0C>>, 22), "", "", 42,
         "2c91117204d745f3500d636a62f64f0ab3bae548aa53d423b0d1f27ebba6f5e5673a081d70cce7acfc48"}
      ]

      for {hash, ikm, salt, info, length, okm} <- vectors do
        key = await(SubtleCrypto.import_key("raw", ikm, "HKDF", false, ["deriveBits"]))
        algorithm = %{name: "HKDF", hash: hash, salt: salt, info: info}
        assert hex(SubtleCrypto.derive_bits(algorithm, key, length * 8)) == okm
      end
    end

    test "the length must be a multiple of 8, and at most 255 times the hash size" do
      key = await(SubtleCrypto.import_key("raw", "ikm", "HKDF", false, ["deriveBits"]))
      algorithm = %{name: "HKDF", hash: "SHA-256", salt: "", info: ""}

      assert byte_size(bytes(SubtleCrypto.derive_bits(algorithm, key, 255 * 32 * 8))) == 8160
      assert bytes(SubtleCrypto.derive_bits(algorithm, key, 0)) == ""
      assert_reject("OperationError", SubtleCrypto.derive_bits(algorithm, key, 255 * 32 * 8 + 8))
      assert_reject("OperationError", SubtleCrypto.derive_bits(algorithm, key, 12))
      assert_reject("OperationError", SubtleCrypto.derive_bits(algorithm, key))

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.derive_bits(%{algorithm | hash: "SHA3-256"}, key, 256)
      )
    end
  end

  # ---------------------------------------------------------------------------
  # PBKDF2 (RFC 6070)
  # ---------------------------------------------------------------------------

  describe "PBKDF2 (RFC 6070)" do
    test "derive_bits gives the derived key of HMAC-SHA1" do
      vectors = [
        {"password", "salt", 1, 20, "0c60c80f961f0e71f3a9b524af6012062fe037a6"},
        {"password", "salt", 2, 20, "ea6c014dc72d6f8ccd1ed92ace1d41f0d8de8957"},
        {"password", "salt", 4096, 20, "4b007901b765489abead49d926f721d065a429c1"},
        {"passwordPASSWORDpassword", "saltSALTsaltSALTsaltSALTsaltSALTsalt", 4096, 25,
         "3d2eec4fe41c849b80c8d83662c0e44a8b291a964cf2f07038"},
        {"pass\0word", "sa\0lt", 4096, 16, "56fa6aa75548099dcc37d7f03425e0c3"}
      ]

      for {password, salt, iterations, length, derived} <- vectors do
        key = await(SubtleCrypto.import_key("raw", password, "PBKDF2", false, ["deriveBits"]))
        algorithm = %{name: "PBKDF2", hash: "SHA-1", salt: salt, iterations: iterations}
        assert hex(SubtleCrypto.derive_bits(algorithm, key, length * 8)) == derived
      end
    end

    test "the iterations and the length have limits" do
      key = await(SubtleCrypto.import_key("raw", "password", "PBKDF2", false, ["deriveBits"]))
      algorithm = %{name: "PBKDF2", hash: "SHA-256", salt: "salt", iterations: 1}

      assert bytes(SubtleCrypto.derive_bits(algorithm, key, 0)) == ""

      assert_reject(
        "OperationError",
        SubtleCrypto.derive_bits(%{algorithm | iterations: 0}, key, 256)
      )

      assert_reject("OperationError", SubtleCrypto.derive_bits(algorithm, key, 255))
      assert_reject("OperationError", SubtleCrypto.derive_bits(algorithm, key, nil))

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.derive_bits(%{algorithm | hash: "SHA3-512"}, key, 0)
      )

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.derive_bits(%{algorithm | hash: "SHA3-512"}, key, 8)
      )
    end
  end

  # ---------------------------------------------------------------------------
  # AES-KW (RFC 3394)
  # ---------------------------------------------------------------------------

  describe "AES-KW (RFC 3394, section 4)" do
    @kek Base.decode16!("000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F")
    @key_data Base.decode16!("00112233445566778899AABBCCDDEEFF000102030405060708090A0B0C0D0E0F")

    test "wraps and unwraps the key data" do
      vectors = [
        {16, 16, "1FA68B0A8112B447AEF34BD8FB5A7B829D3E862371D2CFE5"},
        {24, 16, "96778B25AE6CA435F92B5B97C050AED2468AB8A17AD84E5D"},
        {32, 16, "64E8C3F9CE0F5BA263E9777905818A2A93C8191E7D6E8AE7"},
        {24, 24, "031D33264E15D33268F24EC260743EDCE1C6C7DDEE725A936BA814915C6762D2"},
        {32, 24, "A8F9BC1612C68B3FF6E6F4FBE30E71E4769C8B80A32CB8958CD5D17D6B254DA1"},
        {32, 32,
         "28C9F404C4B810F4CBCCB35CFB87F8263F5786E2D80ED326CBC7F0E71A99F43BFB988B9B7A02DD21"}
      ]

      for {kek_size, data_size, wrapped} <- vectors do
        kek = binary_part(@kek, 0, kek_size)
        data = binary_part(@key_data, 0, data_size)

        kek =
          await(SubtleCrypto.import_key("raw", kek, "AES-KW", false, ["wrapKey", "unwrapKey"]))

        key = await(SubtleCrypto.import_key("raw", data, "AES-CBC", true, ["encrypt"]))

        assert hex(SubtleCrypto.wrap_key("raw", key, kek, "AES-KW"), :upper) == wrapped

        unwrapped =
          await(
            SubtleCrypto.unwrap_key(
              "raw",
              Base.decode16!(wrapped),
              kek,
              "AES-KW",
              "AES-CBC",
              true,
              ["decrypt"]
            )
          )

        assert bytes(SubtleCrypto.export_key("raw", unwrapped)) == data
      end
    end

    test "a changed byte fails the integrity check with OperationError" do
      kek =
        await(
          SubtleCrypto.import_key("raw", binary_part(@kek, 0, 16), "AES-KW", false, ["unwrapKey"])
        )

      <<first, rest::binary>> = Base.decode16!("1FA68B0A8112B447AEF34BD8FB5A7B829D3E862371D2CFE5")

      for data <- [
            <<Bitwise.bxor(first, 1), rest::binary>>,
            binary_part(rest, 0, 16),
            rest <> "1234567"
          ] do
        assert_reject(
          "OperationError",
          SubtleCrypto.unwrap_key("raw", data, kek, "AES-KW", "AES-CBC", true, ["decrypt"])
        )
      end
    end
  end

  # ---------------------------------------------------------------------------
  # AES-GCM (the test cases of "The Galois/Counter Mode of Operation")
  # ---------------------------------------------------------------------------

  describe "AES-GCM (NIST test cases)" do
    @gcm_key Base.decode16!("feffe9928665731c6d6a8f9467308308", case: :lower)
    @gcm_iv Base.decode16!("cafebabefacedbaddecaf888", case: :lower)
    @gcm_plaintext Base.decode16!(
                     "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a721c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39",
                     case: :lower
                   )
    @gcm_aad Base.decode16!("feedfacedeadbeeffeedfacedeadbeefabaddad2", case: :lower)

    test "gives the ciphertext and the tag" do
      vectors = [
        # Test case 2.
        {:binary.copy(<<0>>, 16), :binary.copy(<<0>>, 12), :binary.copy(<<0>>, 16), nil,
         "0388dace60b6a392f328c2b971b2fe78", "ab6e47d42cec13bdf53a67b21257bddf"},
        # Test case 4: 128 bits, with additional data.
        {@gcm_key, @gcm_iv, @gcm_plaintext, @gcm_aad,
         "42831ec2217774244b7221b784d0d49ce3aa212f2c02a4e035c17e2329aca12e21d514b25466931c7d8f6a5aac84aa051ba30b396a0aac973d58e091",
         "5bc94fbc3221a5db94fae95ae7121a47"},
        # Test case 16: 256 bits, with additional data.
        {@gcm_key <> @gcm_key, @gcm_iv, @gcm_plaintext, @gcm_aad,
         "522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f662",
         "76fc6ece0f4e1768cddf8853bb2d551b"}
      ]

      for {key_bytes, iv, plaintext, aad, ciphertext, tag} <- vectors do
        key =
          await(
            SubtleCrypto.import_key("raw", key_bytes, "AES-GCM", false, ["encrypt", "decrypt"])
          )

        algorithm = %{name: "AES-GCM", iv: iv, additional_data: aad}

        assert hex(SubtleCrypto.encrypt(algorithm, key, plaintext)) == ciphertext <> tag

        data = Base.decode16!(ciphertext <> tag, case: :lower)
        assert bytes(SubtleCrypto.decrypt(algorithm, key, data)) == plaintext

        # A tag of 96 bits is the first 96 bits of the full tag.
        short = Map.put(algorithm, :tag_length, 96)

        assert hex(SubtleCrypto.encrypt(short, key, plaintext)) ==
                 ciphertext <> binary_part(tag, 0, 24)
      end
    end

    test "a changed byte, a wrong additional data, or a short input fails with OperationError" do
      key = await(SubtleCrypto.import_key("raw", @gcm_key, "AES-GCM", false, ["decrypt"]))
      algorithm = %{name: "AES-GCM", iv: @gcm_iv, additional_data: @gcm_aad}

      <<first, rest::binary>> =
        Base.decode16!(
          "42831ec2217774244b7221b784d0d49ce3aa212f2c02a4e035c17e2329aca12e21d514b25466931c7d8f6a5aac84aa051ba30b396a0aac973d58e0915bc94fbc3221a5db94fae95ae7121a47",
          case: :lower
        )

      error =
        rejection(SubtleCrypto.decrypt(algorithm, key, <<Bitwise.bxor(first, 1), rest::binary>>))

      assert error.name == "OperationError"

      assert_reject(
        "OperationError",
        SubtleCrypto.decrypt(%{algorithm | additional_data: ""}, key, <<first, rest::binary>>)
      )

      assert_reject("OperationError", SubtleCrypto.decrypt(algorithm, key, "short"))
    end

    test "the tag length must be a length of the Standard, and the IV must be supported" do
      key =
        await(SubtleCrypto.import_key("raw", @gcm_key, "AES-GCM", false, ["encrypt", "decrypt"]))

      for tag_length <- [0, 8, 33, 100] do
        algorithm = %{name: "AES-GCM", iv: @gcm_iv, tag_length: tag_length}
        assert_reject("OperationError", SubtleCrypto.encrypt(algorithm, key, "data"))

        assert_reject(
          "OperationError",
          SubtleCrypto.decrypt(algorithm, key, :binary.copy(<<0>>, 32))
        )
      end

      for iv <- ["", :binary.copy(<<1>>, 129)] do
        assert_reject(
          "OperationError",
          SubtleCrypto.encrypt(%{name: "AES-GCM", iv: iv}, key, "data")
        )
      end

      for iv <- [<<1>>, :binary.copy(<<1>>, 128)] do
        ciphertext = await(SubtleCrypto.encrypt(%{name: "AES-GCM", iv: iv}, key, "data"))
        assert bytes(SubtleCrypto.decrypt(%{name: "AES-GCM", iv: iv}, key, ciphertext)) == "data"
      end
    end
  end

  # ---------------------------------------------------------------------------
  # AES-CBC and AES-CTR (NIST SP 800-38A)
  # ---------------------------------------------------------------------------

  describe "AES-CBC and AES-CTR (NIST SP 800-38A, F.2.1 and F.5.1)" do
    @sp_key Base.decode16!("2b7e151628aed2a6abf7158809cf4f3c", case: :lower)
    @sp_plaintext Base.decode16!(
                    "6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51",
                    case: :lower
                  )

    test "AES-CBC gives the blocks of the vector and a block of padding" do
      key =
        await(SubtleCrypto.import_key("raw", @sp_key, "AES-CBC", false, ["encrypt", "decrypt"]))

      algorithm = %{name: "AES-CBC", iv: Enum.into(0..15, <<>>, &<<&1>>)}
      ciphertext = bytes(SubtleCrypto.encrypt(algorithm, key, @sp_plaintext))

      assert byte_size(ciphertext) == 48

      assert Base.encode16(binary_part(ciphertext, 0, 32), case: :lower) ==
               "7649abac8119b246cee98e9b12e9197d5086cb9b507219ee95db113a917678b2"

      assert bytes(SubtleCrypto.decrypt(algorithm, key, ciphertext)) == @sp_plaintext
    end

    test "AES-CBC refuses bad padding, a bad length, and a bad IV with OperationError" do
      key =
        await(SubtleCrypto.import_key("raw", @sp_key, "AES-CBC", false, ["encrypt", "decrypt"]))

      iv = Enum.into(0..15, <<>>, &<<&1>>)
      algorithm = %{name: "AES-CBC", iv: iv}
      # The plaintext of these blocks has the last byte 0, 17, or 3 with a
      # different byte before it: not a padding of PKCS #7.
      for padding <- [<<0>>, <<17>>, <<1, 3, 3>>] do
        block = binary_part(:binary.copy(<<9>>, 16), 0, 16 - byte_size(padding)) <> padding

        ecb =
          :crypto.crypto_one_time(:aes_128_cbc, @sp_key, iv, block, encrypt: true, padding: :none)

        assert_reject("OperationError", SubtleCrypto.decrypt(algorithm, key, ecb))
      end

      assert_reject("OperationError", SubtleCrypto.decrypt(algorithm, key, ""))

      assert_reject(
        "OperationError",
        SubtleCrypto.decrypt(algorithm, key, :binary.copy(<<0>>, 17))
      )

      assert_reject(
        "OperationError",
        SubtleCrypto.encrypt(%{algorithm | iv: "short"}, key, "data")
      )

      assert_reject(
        "OperationError",
        SubtleCrypto.decrypt(%{algorithm | iv: "short"}, key, :binary.copy(<<0>>, 16))
      )
    end

    test "AES-CTR gives the blocks of the vector" do
      key =
        await(SubtleCrypto.import_key("raw", @sp_key, "AES-CTR", false, ["encrypt", "decrypt"]))

      counter = Base.decode16!("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff", case: :lower)
      algorithm = %{name: "AES-CTR", counter: counter, length: 64}

      assert hex(SubtleCrypto.encrypt(algorithm, key, @sp_plaintext)) ==
               "874d6191b620e3261bef6864990db6ce9806f66b7970fdff8617187bb9fffdff"

      ciphertext = bytes(SubtleCrypto.encrypt(algorithm, key, @sp_plaintext))
      assert bytes(SubtleCrypto.decrypt(algorithm, key, ciphertext)) == @sp_plaintext
    end

    test "AES-CTR wraps the counter in its length, and keeps the other bits" do
      key = await(SubtleCrypto.import_key("raw", @sp_key, "AES-CTR", false, ["encrypt"]))
      counter = Base.decode16!("00000000000000000000000000000fff", case: :lower)
      data = :binary.copy(<<0>>, 48)

      result =
        bytes(SubtleCrypto.encrypt(%{name: "AES-CTR", counter: counter, length: 8}, key, data))

      # The counter blocks are ...0fff, then ...0f00 and ...0f01: the low 8
      # bits wrap, and the bit above them does not change.
      blocks = for low <- [0xFF, 0x00, 0x01], do: <<0::112, 0x0F, low>>
      expected = :crypto.crypto_one_time(:aes_128_ecb, @sp_key, Enum.join(blocks), true)
      assert result == expected

      # With a length of 128 bits, the full block is the counter.
      full =
        bytes(SubtleCrypto.encrypt(%{name: "AES-CTR", counter: counter, length: 128}, key, data))

      blocks = for value <- [0xFFF, 0x1000, 0x1001], do: <<value::128>>
      assert full == :crypto.crypto_one_time(:aes_128_ecb, @sp_key, Enum.join(blocks), true)
    end

    test "AES-CTR refuses a counter that repeats, and bad parameters" do
      key = await(SubtleCrypto.import_key("raw", @sp_key, "AES-CTR", false, ["encrypt"]))
      counter = :binary.copy(<<0>>, 16)

      # A length of 1 bit gives two counter blocks.
      assert byte_size(
               bytes(
                 SubtleCrypto.encrypt(
                   %{name: "AES-CTR", counter: counter, length: 1},
                   key,
                   :binary.copy(<<0>>, 32)
                 )
               )
             ) == 32

      assert_reject(
        "OperationError",
        SubtleCrypto.encrypt(
          %{name: "AES-CTR", counter: counter, length: 1},
          key,
          :binary.copy(<<0>>, 33)
        )
      )

      assert_reject(
        "OperationError",
        SubtleCrypto.encrypt(%{name: "AES-CTR", counter: counter, length: 0}, key, "data")
      )

      assert_reject(
        "OperationError",
        SubtleCrypto.encrypt(%{name: "AES-CTR", counter: counter, length: 129}, key, "data")
      )

      assert_reject(
        "OperationError",
        SubtleCrypto.encrypt(%{name: "AES-CTR", counter: "short", length: 64}, key, "data")
      )

      assert bytes(
               SubtleCrypto.encrypt(%{name: "AES-CTR", counter: counter, length: 64}, key, "")
             ) == ""
    end
  end

  # ---------------------------------------------------------------------------
  # ChaCha20-Poly1305 (RFC 8439)
  # ---------------------------------------------------------------------------

  describe "ChaCha20-Poly1305 (RFC 8439, section 2.8.2)" do
    test "gives the ciphertext and the tag" do
      key_bytes = Enum.into(0x80..0x9F, <<>>, &<<&1>>)
      iv = Base.decode16!("070000004041424344454647")
      aad = Base.decode16!("50515253C0C1C2C3C4C5C6C7")

      plaintext =
        "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it."

      expected =
        "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d63dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b3692ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc3ff4def08e4b7a9de576d26586cec64b6116" <>
          "1ae10b594f09e26a7e902ecbd0600691"

      key =
        await(
          SubtleCrypto.import_key("raw-secret", key_bytes, "ChaCha20-Poly1305", false, [
            "encrypt",
            "decrypt"
          ])
        )

      algorithm = %{name: "ChaCha20-Poly1305", iv: iv, additional_data: aad}

      assert hex(SubtleCrypto.encrypt(algorithm, key, plaintext)) == expected

      data = Base.decode16!(expected, case: :lower)
      assert bytes(SubtleCrypto.decrypt(algorithm, key, data)) == plaintext

      assert bytes(SubtleCrypto.decrypt(Map.put(algorithm, :tag_length, 128), key, data)) ==
               plaintext

      <<first, rest::binary>> = data

      assert_reject(
        "OperationError",
        SubtleCrypto.decrypt(algorithm, key, <<Bitwise.bxor(first, 1), rest::binary>>)
      )

      assert_reject("OperationError", SubtleCrypto.decrypt(algorithm, key, "short"))

      assert_reject(
        "OperationError",
        SubtleCrypto.encrypt(%{algorithm | iv: "short"}, key, plaintext)
      )

      assert_reject(
        "OperationError",
        SubtleCrypto.encrypt(Map.put(algorithm, :tag_length, 96), key, plaintext)
      )
    end
  end

  # ---------------------------------------------------------------------------
  # Ed25519 and Ed448 (RFC 8032)
  # ---------------------------------------------------------------------------

  describe "Ed25519 and Ed448 (RFC 8032, sections 7.1 and 7.4)" do
    test "sign gives the signature of the vector, and verify accepts it" do
      vectors = [
        {"Ed25519", "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
         "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a", "",
         "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"},
        {"Ed25519", "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
         "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c", "72",
         "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"},
        {"Ed25519", "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7",
         "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025", "af82",
         "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a"},
        {"Ed448",
         "6c82a562cb808d10d632be89c8513ebf6c929f34ddfa8c9f63c9960ef6e348a3528c8a3fcc2f044e39a3fc5b94492f8f032e7549a20098f95b",
         "5fd7449b59b461fd2ce787ec616ad46a1da1342485a70e1f8a0ea75d80e96778edf124769b46c7061bd6783df1e50f6cd1fa1abeafe8256180",
         "",
         "533a37f6bbe457251f023c0d88f976ae2dfb504a843e34d2074fd823d41a591f2b233f034f628281f2fd7a22ddd47d7828c59bd0a21bfd3980ff0d2028d4b18a9df63e006c5d1c2d345b925d8dc00b4104852db99ac5c7cdda8530a113a0f4dbb61149f05a7363268c71d95808ff2e652600"}
      ]

      for {name, secret, public, message, signature} <- vectors do
        [secret, public, message, signature] =
          Enum.map([secret, public, message, signature], &decode/1)

        jwk = %{kty: "OKP", crv: name, x: base64url(public), d: base64url(secret)}
        private_key = await(SubtleCrypto.import_key("jwk", jwk, name, false, ["sign"]))
        public_key = await(SubtleCrypto.import_key("raw", public, name, false, ["verify"]))

        assert bytes(SubtleCrypto.sign(name, private_key, message)) == signature
        assert await(SubtleCrypto.verify(name, public_key, signature, message))
        refute await(SubtleCrypto.verify(name, public_key, signature, message <> "x"))

        refute await(
                 SubtleCrypto.verify(
                   name,
                   public_key,
                   binary_part(signature, 1, byte_size(signature) - 1),
                   message
                 )
               )
      end
    end

    # Ed25519: the cases 0 to 3 of the file eddsa_vectors.js of WPT. Ed448:
    # signatures with a point of order 4 (y = 0) that OpenSSL 3.0 accepts.
    test "verify gives false for a public key or an R of small order" do
      ed25519_small = "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa"
      ed25519_mixed = "f7badec5b8abeaf699583992219b7b223f1df3fbbea919844e3f7c554a43dd43"
      ed25519_good = "cdb267ce40c5cd45306fa5d2f29731459387dbf9eb933b7bd5aed9a765b88d4d"
      ed448_small = String.duplicate("00", 57)

      ed448_public =
        "18e2f925aef56fc05910474593ee84c932bc7ea4d352a3416f72d115e60eb58c" <>
          "d862f73ac50886fbaad6354a4eeb01fd9f740491fb11f59580"

      for {name, public, signature, message, verified} <- [
            {"Ed25519", ed25519_small,
             "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a" <>
               String.duplicate("00", 32),
             "8c93255d71dcab10e8f379c26200f3c7bd5f09d9bc3068d3ef4edeb4853022b6", false},
            {"Ed25519", ed25519_small,
             "f7badec5b8abeaf699583992219b7b223f1df3fbbea919844e3f7c554a43dd43" <>
               "a5bb704786be79fc476f91d3f3f89b03984d8068dcf1bb7dfc6637b45450ac04",
             "9bd9f44f4dcc75bd531b56b2cd280b0bb38fc1cd6d1230e14861d861de092e79", false},
            {"Ed25519", ed25519_mixed,
             "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa" <>
               "8c4bd45aecaca5b24fb97bc10ac27ac8751a7dfe1baff8b953ec9f5833ca260e",
             "aebf3f2601a0c8c5d39cc7d8911642f740b78168218da8471772b35f9d35b9ab", false},
            {"Ed25519", ed25519_good,
             "9046a64750444938de19f227bb80485e92b83fdb4b6506c160484c016cc1852f" <>
               "87909e14428a7a1d62e9f22f3d3ad7802db02eb2e688b6c52fcd6648a98bd009",
             "9bd9f44f4dcc75bd531b56b2cd280b0bb38fc1cd6d1230e14861d861de092e79", true},
            {"Ed448", ed448_small,
             ed448_public <>
               "b6c44eee071e703a222ce2f2b4dec95de11e3f282a25a8db192437a9df412b4b" <>
               "d61e36e6d6e3f1d8a2317d23be605f52c65230caeac9763900", Base.encode16("m1"), false},
            {"Ed448", ed448_public,
             ed448_small <>
               "94ad4e20fdf62e8523e6cc6841b629c8be0e491a6cf64875ba3057e1922fc659" <>
               "aec48ef7cd71c859e4d7a8fe23a00fa42393bc980169e12900", Base.encode16("m"), false}
          ] do
        key = await(SubtleCrypto.import_key("raw", decode(public), name, false, ["verify"]))

        assert await(SubtleCrypto.verify(name, key, decode(signature), decode(message))) ==
                 verified
      end
    end

    test "a context of Ed448 that is not empty is not supported" do
      pair = await(SubtleCrypto.generate_key("Ed448", false, ["sign", "verify"]))

      signature =
        await(SubtleCrypto.sign(%{name: "Ed448", context: ""}, pair.private_key, "data"))

      assert await(
               SubtleCrypto.verify(
                 %{name: "Ed448", context: nil},
                 pair.public_key,
                 signature,
                 "data"
               )
             )

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.sign(%{name: "Ed448", context: "ctx"}, pair.private_key, "data")
      )

      assert_reject(
        "NotSupportedError",
        SubtleCrypto.verify(%{name: "Ed448", context: "ctx"}, pair.public_key, signature, "data")
      )
    end
  end

  # ---------------------------------------------------------------------------
  # X25519 and X448 (RFC 7748, sections 6.1 and 6.2)
  # ---------------------------------------------------------------------------

  describe "X25519 and X448 (RFC 7748, section 6)" do
    test "derive_bits gives the shared secret of the vector" do
      vectors = [
        {"X25519", "77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a",
         "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a",
         "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f",
         "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742"},
        {"X448",
         "9a8f4925d1519f5775cf46b04b5800d4ee9ee8bae8bc5565d498c28dd9c9baf574a9419744897391006382a6f127ab1d9ac2d8c0a598726b",
         "9b08f7cc31b7e3e67d22d5aea121074a273bd2b83de09c63faa73d2c22c5d9bbc836647241d953d40c5b12da88120d53177f80e532c41fa0",
         "3eb7a829b0cd20f5bcfc0b599b6feccf6da4627107bdb0d4f345b43027d8b972fc3e34fb4232a13ca706dcb57aec3dae07bdc1c67bf33609",
         "07fff4181ac6cc95ec1c16a94a0f74d12da232ce40a77552281d282bb60c0b56fd2464c335543936521c24403085d59a449a5037514a879d"}
      ]

      for {name, secret, public, peer, shared} <- vectors do
        [secret, public, peer] = Enum.map([secret, public, peer], &decode/1)
        jwk = %{kty: "OKP", crv: name, x: base64url(public), d: base64url(secret)}
        private_key = await(SubtleCrypto.import_key("jwk", jwk, name, false, ["deriveBits"]))
        peer_key = await(SubtleCrypto.import_key("raw", peer, name, false, []))
        algorithm = %{name: name, public: peer_key}

        assert hex(SubtleCrypto.derive_bits(algorithm, private_key, nil)) == shared
        assert hex(SubtleCrypto.derive_bits(algorithm, private_key)) == shared

        assert hex(SubtleCrypto.derive_bits(algorithm, private_key, 16)) ==
                 binary_part(shared, 0, 4)
      end
    end

    test "a public key of small order gives an OperationError" do
      pair = await(SubtleCrypto.generate_key("X25519", false, ["deriveBits"]))
      zero = await(SubtleCrypto.import_key("raw", :binary.copy(<<0>>, 32), "X25519", false, []))

      assert_reject(
        "OperationError",
        SubtleCrypto.derive_bits(%{name: "X25519", public: zero}, pair.private_key, nil)
      )
    end
  end

  # ---------------------------------------------------------------------------
  # ECDSA (RFC 6979) and ECDH (RFC 5903)
  # ---------------------------------------------------------------------------

  describe "ECDSA (RFC 6979, A.2.5) and ECDH (RFC 5903, section 8.1)" do
    test "verify accepts the signature r || s of the vector" do
      x = "60fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb6"
      y = "7903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299"
      r = "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716"
      s = "f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8"
      point = decode("04" <> x <> y)
      algorithm = %{name: "ECDSA", named_curve: "P-256"}
      key = await(SubtleCrypto.import_key("raw", point, algorithm, false, ["verify"]))
      params = %{name: "ECDSA", hash: "SHA-256"}

      assert await(SubtleCrypto.verify(params, key, decode(r <> s), "sample"))
      refute await(SubtleCrypto.verify(params, key, decode(r <> s), "samples"))
      refute await(SubtleCrypto.verify(params, key, decode(r <> s <> "00"), "sample"))

      refute await(
               SubtleCrypto.verify(%{params | hash: "SHA-384"}, key, decode(r <> s), "sample")
             )
    end

    test "sign gives r || s that the vector key verifies" do
      d = "c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721"
      x = "60fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb6"
      y = "7903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299"

      jwk = %{
        kty: "EC",
        crv: "P-256",
        x: base64url(decode(x)),
        y: base64url(decode(y)),
        d: base64url(decode(d))
      }

      algorithm = %{name: "ECDSA", named_curve: "P-256"}
      private_key = await(SubtleCrypto.import_key("jwk", jwk, algorithm, false, ["sign"]))

      public_key =
        await(SubtleCrypto.import_key("jwk", Map.delete(jwk, :d), algorithm, false, ["verify"]))

      params = %{name: "ECDSA", hash: "SHA-256"}

      signature = bytes(SubtleCrypto.sign(params, private_key, "sample"))
      assert byte_size(signature) == 64
      assert await(SubtleCrypto.verify(params, public_key, signature, "sample"))
    end

    test "ECDH derive_bits gives the shared x coordinate of the vector" do
      i = "c88f01f510d9ac3f70a292daa2316de544e9aab8afe84049c62a9c57862d1433"
      gix = "dad0b65394221cf9b051e1feca5787d098dfe637fc90b9ef945d0c3772581180"
      giy = "5271a0461cdb8252d61f1c456fa3e59ab1f45b33accf5f58389e0577b8990bb3"
      grx = "d12dfb5289c8d4f81208b70270398c342296970a0bccb74c736fc7554494bf63"
      gry = "56fbf3ca366cc23e8157854c13c58d6aac23f046ada30f8353e74f33039872ab"
      shared = "d6840f6b42f6edafd13116e0e12565202fef8e9ece7dce03812464d04b9442de"

      algorithm = %{name: "ECDH", named_curve: "P-256"}

      jwk = %{
        kty: "EC",
        crv: "P-256",
        x: base64url(decode(gix)),
        y: base64url(decode(giy)),
        d: base64url(decode(i))
      }

      private_key = await(SubtleCrypto.import_key("jwk", jwk, algorithm, false, ["deriveBits"]))

      peer =
        await(SubtleCrypto.import_key("raw", decode("04" <> grx <> gry), algorithm, false, []))

      assert hex(SubtleCrypto.derive_bits(%{name: "ECDH", public: peer}, private_key, 256)) ==
               shared

      # 12 bits: the last 4 bits of the second byte are zero.
      <<first, second, _rest::binary>> = decode(shared)
      expected = <<first, Bitwise.band(second, 0xF0)>>

      assert bytes(SubtleCrypto.derive_bits(%{name: "ECDH", public: peer}, private_key, 12)) ==
               expected

      assert_reject(
        "OperationError",
        SubtleCrypto.derive_bits(%{name: "ECDH", public: peer}, private_key, 264)
      )
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp await(promise), do: Web.await(promise)
  defp bytes(promise), do: to_string(await(promise))
  defp hex(promise, case \\ :lower), do: Base.encode16(bytes(promise), case: case)
  defp decode(hex), do: Base.decode16!(hex, case: :mixed)
  defp base64url(bytes), do: Base.url_encode64(bytes, padding: false)
  defp rejection(promise), do: catch_exit(Web.await(promise))

  defp assert_reject(name, promise) do
    assert %Web.DOMException{name: ^name} = rejection(promise)
  end
end
