defmodule Web.SubtleCryptoMLDSATest do
  # ML-DSA-44, ML-DSA-65, and ML-DSA-87 of the Modern Algorithms in the Web
  # Cryptography API. `:crypto` has ML-DSA only with OpenSSL 3.5 or later:
  # see `test/test_helper.exs`.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.ArrayBuffer
  alias Web.CryptoKey
  alias Web.DOMException
  alias Web.SubtleCrypto
  alias Web.TypeError

  @moduletag :ml_dsa

  # Each parameter set: the name, the sizes in bytes of the public key and
  # of a signature, the first bytes of its SubjectPublicKeyInfo and of its
  # PrivateKeyInfo, and the seed of
  # `WebCryptoAPI/modern-algos/import_export/ML-DSA_importKey_fixtures.js`
  # of WPT.
  @sets [
    {"ML-DSA-44", 1312, 2420, "30820532300b06096086480165030403110382052100",
     "3034020100300b060960864801650304031104228020",
     "99155f633096da7cbe087a8948b84f767b10f901c823c240b1dd2bc87005c93e"},
    {"ML-DSA-65", 1952, 3309, "308207b2300b0609608648016503040312038207a100",
     "3034020100300b060960864801650304031204228020",
     "84a4894b7b46a4b2039cce10c31a85bab0c36630fe231d42671143982607828b"},
    {"ML-DSA-87", 2592, 4627, "30820a32300b060960864801650304031303820a2100",
     "3034020100300b060960864801650304031304228020",
     "a1506d914c6d658c7527e43397dd6d4c25f6a47974335a4cd03bfe6983441251"}
  ]

  @names Enum.map(@sets, &elem(&1, 0))

  # The public key of the seed of ML-DSA-44 and the signature of the
  # message of `WebCryptoAPI/modern-algos/sign_verify/ML-DSA_vectors.js`
  # of WPT. The expanded private key of the seed comes from OpenSSL 3.6
  # (`EVP_PKEY_fromdata()` with the parameter "seed"): `:crypto` cannot
  # make it.
  @public """
  VZjVRMYUsVTIvCFoJKHBf+KXMGt6v1lWvAP1xxJPqMDa2t/jVIUpuwm3Dt6biVRvimHqmDQP
  oy/j2hMU5V1j/JvVHvGe09W/m0nTkTvCS4wDoZWLMKybrHjqjk9OdNe4MraiwF3ds9hGulxd
  M749rWnOCdA0NtD8c7CSdhcABSmXefH2wc7UoLUHY9xOYHuOI2sl2oqL5M+mhFckdPuuCinE
  qxrUWtXfjVfoOy6tEPetBNul6gjZ6aMNCqAWV+gCCVyxI0M3aDPM51HRPh91OI1ObZR2v13B
  Ox5Y7ROpDguWZteQRfYgn24xS07hebjO6n6rpCvt9D9TRojV9Hm4Isn5X0ClYw7D5xJ5FJxQ
  54XFAF7DFvv/rtVnS1g6ikIlVaIP8h0xk7+jqm3DFj/FlXVkJFFzy34+VmfBtkXu6aI++ISe
  1NC7f9TGqfUamRzPVUGRyBfEJkAxNum5SJxW5n+YbLjwbQhn5M6OSUrWNLbLUsmvvG8q6Aix
  gy/tXHjSfDC514kkRqKkdwCbFDkhG9xN/um+aocVwjnuX6JOpCHS1ytkYOhXEytB8LcRg/dh
  8Qdvnyj8LeRMRy5VtTYph6KQ44B5rc93NhPFF+ewfb4gTDwiGKAqSb58YwUJ1gbcsc5P3gqO
  +j+zQxWfOX7vHO7wa0+5ruiokoDldxMVIe/BKrKYfBjLg8FdogLQ5xTL6C82cv/sYWOcD6BL
  PG87IxnmK1uqoUpGs7T7R8XwaConys4Mc/mKN/zYPbl5TImsplhcghI0Qw27MZPUTUo4O3tj
  zSSJYG+UeZ0CU/ZWnJhirE301uG48HmQONWhK0MEoWjKW4b3bBguuz/YMn14EdgW5Jz9B7QP
  grRIR6kD7PcLqiBM7OGF+hTryI9ZGZ4xnqTV3VF48ZbSE0+lGCOqtvL/j6uUjCnPumLgEJjg
  Jm6vqW+EybJyGcQylZ7BtGW3XG2DZnd7TmvfBAHOjILtzSQStMWaGuyMreZlI715aBVLUeC6
  1FFrQvTrQFrOJywrors/5dmauZ0YffxbiDsvtshJE4mEURDq49IgEKC8+hu+pDX028exknUy
  Y0jrJZpIM8s9J+YihHXZp8kqEUxIZ6xdqR1MWLLiIDW+PNKEccYaRrMvIrhYstABxFmIpyEm
  Cf9Zyhtd5WTAGOrIun3n1LwLHTO9RpOw51EQcpifFXy50DJK03HPIzatzYU0p8dXnnghzKOS
  6RU9HGYw6LgP2+7w197vA260X2eT7Ao5w5/nMlyRpSzMebsJ0lBW+6mE7PgXz97jDTUBWEVp
  De7K+8L1DiYB9Z3UorbZ5nOLr9vHSny6ngPcV9yxVQ06qN8G7pxQeSymsAAwYkZdTjLAELoC
  6WlpeMMRZI3WnpA/BFi+ZdE3dy6AdeF5zMMTPap0++HmHBv5VMPgvjzUUwOUzARnMumvzy8z
  2E/7llGrB5E3vLvZyJv2VSp7EnDAdKMou4TA0rxqddm5t8ohC80KPTQPQoN5cBpgpvEBRM5Q
  XIRTWX6HnQTKEAWDcD446rDVd83LEWqcdfuHFUnb7gNYFUeIdgAHapfI3bPOMsYbdrUbVSP4
  LDkP3WF5BKdvts/DNIbDgK1vYpgdisWvq/fCFIbR6F4Ry4se7bvzELQraexCr6qLGGMc4Y1g
  +ncAb9Qi2SqGWE5MfqmoO5pdNiuhHW98O+E0VpMml6Ekd8ykeS66QVRGJg/LMKjr5x43XyQK
  FKZtCBJt+9VSjvAx+bRORQ==
  """

  @signature """
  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
  """

  @expanded """
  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
  Y9/IM1idBtcf81F8IOH68h2J2EMbxw==
  """
  @message "ML-DSA test message for signing and verification. This is a test of ML-DSA implementation."

  # The public key of `ML_DSA_44_1` of Wycheproof (C2SP), and its
  # signatures of the message "Hello world" with the context "Context" and
  # with a context of 255 bytes "A": the vectors 3 and 4 of
  # `testvectors_v1/mldsa_44_standard_verify_test.json`.
  @wycheproof_public """
  25rGdwjyug+sH5K9gC+b6J7KuWb+71mHKhqayQsRERcKVhKQroaxOWjyUGAjwBS6CfpEmibk
  6dNVlec5hlBsyHkOTQepTWxzb3rnjMXj488CXOBqCSUr75f+kulMvRB7GETRp8aQ2Iv/npM2
  +PWOC9XuOE3px/+7FJpvzYfHcohgHYhD4o4MemAUnQLrxXsYPDmIjZi2HNitSBNd24oWZnQ7
  ton0TBqS1SAXtqj6ST7rg53/sIappsOZsZSlLw5BZMlv+KKlQzfeJDUKhmtf5BlSV3eOclES
  IXePHq5fqT7TUy9pa5sHZ63thfYuoxECfH9fxBgtzShkscJr1tz3Lr3t9wRxMnvg6hwq5T5G
  SJxtvvpRKnj9174K062han97Hs5JgXtEhooswjS/26VWwyzJLsLF6KXSBvLk7jctQWgeZ9G3
  57AGGHDFf2APr8qF+YrtjOS6drupYfntVuVjIg087YU7ayjnUn2g4JEryTKiPIurgRQpu7TU
  mydwvNpEq7kysRwKWGZAn845/tK0Wchsj24asK78WHlQP0shpJtLLeZ2DJtqrwQRRKZWomrz
  n0V44dSC3cE2DvdR2XhLhg7Dc9QVNg/pnzLhJqKsEkNDDovtG8kLGbPSGcJxLtz4HES0Mx9k
  IQiOZitpXh/Y+lCR9harYK9w8Vm2M2jxrGDXeyee1H738k7CBEu2wrx22TPs1Wj35mM5Kvwd
  M1q6xsA2cK34d0fd6QBS9c1F99MPQ6TcPFAM62WPziNcFxJAusobWhRzPXdLlBbFQPU+uDSB
  r8mDRLEqQwnmIisI2XhDBGdJcBAxTG9rjK9lNhwhYQY5UnWmfXUA28Eg95GMb423qmP6lltK
  IscNyI9yfXaM4r/HWX/UcBhOHFmmsuEgTMjD0FLFlNV3HgzMjPsZH0cDixwGcvB8r0dHVi09
  dqmBb7He8Tkc8PBfzb8qDrbCGsJLJudO5AMTPoCnkxPdsCwfo4bG3R1CAZU0PjoQSv9tYIh/
  cwT6nju1m7Vfgg3YWxRFxU6aONwcfzuI6zap9I0TRV5RyTSCX/PNi+2ytUIjRBIDme74OjYL
  g0QOvdjqbgHJUVnjc1u0QIUAyqeFykBJiRxzMcTqMa2QYOznaP0znmkE+I4nutOyiEVoe+LM
  kxTzAP2lb+P/JQjlTFkSOwaPhv4AIT1a+NobFzVCPtaI8JfDBtvBIbgfUy/K+HLZ+AWWZCKV
  1uS+rUeGRAgWGKuQOznptefMC18nQtgzexjUrUeI23RD6UbK/BdipdqEBw6ML9htbGM/C0Tu
  I0uhG54UQMlKCNBDcBUnlpBAU1MFkCD9L1jxXasYdUF3JErfuBzqt5x4QL84hKPTZK/IxFOk
  Jf2MU3jqp0RfjGJWv70DpmxT6M8n4sUvFO8ylK/nnNpAj13/kzygIRp4pOO+PZqTJVjtce0Z
  u7V/h5N/o9SngShJH/CWomEEW90YYyXELKqMdWQZWk0kmaHBfSGlLRqs0iHZyKGGaWOiA5Dy
  /UPc9WswihwBw4CR/T4EwStpXeSX1IvMJo1QywvteTuOaTfo1TOv1WhSHxyTd6OATTjnhWdN
  fOho0omTjjPdpu3HbSWxX8s4hSt4A8/mLwjZ+9BwlXxObxNJc5ZMncAJmFyFAefY9y5+woXV
  KJ/dB/ZNYqyqlzewOe+nqdHRdVd8a8+d3c9pKHevOOdSY76+JFMVW+YfByPCdDiKUyq+Kd1w
  I+MnCF9MndpBg5t7M1ernQ==
  """

  @wycheproof_context """
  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
  """

  @wycheproof_longest_context """
  2TLLV4PQub62Tm12NEG+kPeQzzH95t06IU8R568PQJ812w/BZOXYzca8gOKbxhAdws558OYT
  sxxQD7NYjPRvS2ODcla7mYP/XIWPo3OjkOPvXoDCQ+BVnU9q1YtlutonnZlXl6jqwJy8p27/
  bPbS+rCqdVOMTqkfbI8835MePV1IC3klbOLX3FssoKtfdOR2i0GwajWiWm1WkBB19VLMRjZb
  /kxUKNIuhQVDnPZbIWUmEWTA51NaKFGEeZBqXJT8jRtQ+suAoWvBioH8IaeB1a0hrqPCTlQN
  WY5epLwlNNrbEr1uqNYNOP0Frd89pCgHtOzZ2Vr17IUfZ/BSF7ERJHtLaXY9dHJjHDkwX0r1
  CyBxD5oZRYXS7yhSretUfouMB0Wv+xdBb96jkvr2EoVaQ2zq1h1JYmvSv9e2+6egBTNktyXy
  T9yca6rZFycxhLDBIlJsvRoZ4dck//GdRFW1KyqmYsa/erVNFMX+M7tvbnuvHhRX8B+syYdq
  5VrgYBc+X4URLX+srEisW7oSMlInsrGEyllqE7kkFlqi8Pw3wx0bu7fgAWDCMSFjDeHJa4Nh
  zX3qHMpiVw6qRwNXAHCeK5sseFZom1FoThL56N0B8cKCmq82dWx4UciK+ilwzNYGfKEo0Are
  iuFAD70/84ah14dCdhmU/kSulkuDyCc6XWMoRHITMqPIufjaBVpaSkCoGDyB51myAp6xFrRN
  n60BM90uMvnJ3DLOUmDJhMynLksR10WKEvvdM5FWGO8+wYchoRYAgxqttZUd2UcMVaOOxF/K
  FMM7OmdsdBbjuq+sFNWLC6bPltoopdNm9kas8vofe4OMxpVzFOqPAIS0kS4vZ3I0OUTsWK5g
  7a55Ajvk8MyiuhWC5YglaVRJ7cUxDV1mz/b/87ume1Jl+ouOxgxGwke40NswF41onzvhUsb0
  +rCaRkJycfBk1WP0Pca25brg7jGAM4IZAOEHvfee8+hUTw2ipSlrawupkVC4oab4P0/PGAfX
  b/K0sGhyKjn9P2P2yZrg/PX4VrJTq6P4TXys+pvQFetZ/k+qF/BEVbZHPfl5BXH+GJXXrCL4
  EOJ8I4yPdggNg+Git/jBsyrfxwODiOQ2aCdNSoq9YxqtJxIodfiGJznPNB1h/QRxvJjW+2w1
  lIPcFKZm3+AkM/QI3sHx+xnCios+zxOTNqY5sPYcdEgCcHI+Ot/ig+WCLEHOIIzYSdz4JA0o
  y0vTmtbFL9Eo9tZmxBH5fx5RRxUEhxRMIxv9OCiShm+sWYaJ2eN16DiTrZMfAUjIrn5CUr1u
  eOsuOJexNSuUQZBcyAnxRjgAYxcGgK44PJZr6mwmuj/Jb4nOzkA/WwoE7nd2zpTKqRLpv3gV
  KvugDXQs8s4Bi7xB8H6BlarlXu7Wd1U5Cz2uUUoayjAn2wGxxbm6/sDCC5pelpWHk4Qx1seq
  h4yJb+k9VEUHKJ5u6lQQ8Nj3S3Z7wKAIaf2thcPiaEGTEcXpJhwrdlR1v67XqkbD87Oh5N9g
  xDtMCESqF5SmlkzmoLcJaOYVQWD0SbyAhYwHx9b3qnyDTPsbiudXrSWGoxOzLm18TzINkAQi
  qT7l5Um1vsIkSrnULfShgjcnuXUvHipzIS4+mK4tb/x7nOzYPiusL760RHhmAUz+/1G6AY4a
  WqgtRhSnRCnKnqY4Jycgif9jsw6EH3m2KbMz6Ard+uR2ef/lRCLduScyWOAJf93OhkmIcxTL
  WRzvh7tyuKp179IgvChbNwnm4UdHUsF+cLYlAdKeyjeKv+9/D64NdMoVhL4VqrDzM4jfHb2R
  zB+e7yccU/5UTT8ZjOueoZdyGK1J4XgIn+iuS+GD2D8kYt7C7lKr07Umv/WzdiFBV0B9iAjQ
  A+nvEvwFwity0ntZSR22MoYbUPd/0/awXf6xNn8rt7RWtSGXCQcU4s1SCV1GkJmggTVcK0gG
  vvCMfYvZ1GC+BtHv+jjxjzXl32SBIhzw949OUuwdWOYb7cbLIPEbeotgFRPZXfIXZ2w+Evus
  PlgCiHbdLwORXocX9oGlUJt6DH71otEIXkFUJ+i2GeitBxJTyUnYM5+YqACzLE3ZipTEhCLE
  Paf8qSHPkiIKPawVTD115VaBSv2UFlhcIY0NKXNBrf+rll4/7PN3Kaf+Vim+3aD+/k1eRp5t
  04BXf0VYBYKLvG9p/JL3jPCQj2DMQb5tuvIn6V14qPLG18BmGlYnzw86AxwR2IJM3wyGH9+J
  z0NB/Wvvu0DtREH1vzuX/9NCrwLL+FzKGBf27WkyjwV+OAV9SxcJY1JlsIXEbFXhyyfj5UoM
  66tMkZIn/EUnfvwI7DeAM6g95eHf/+27SB/G12+FRFcqAHLnIGae1TRBI0lwIc5N2pQ0qjwn
  o+VwJi+2aB76LSzGi1fvPaYJ3PaJLbnsmL5dBlyxDNCGsRZHSOXQQ0IUunNR7JvO+xRSJ5Fc
  PPsm+07gRkpWNdl4WJXJnrTRS3Uf6Qe1C5u0MyzFWqq0YEky/t50mLw7XApcjZaP7cVD0fsv
  r1kaQe9U6fSLxYcre2nKe4bhN/CRVizPoQ/plN+9z4uxuP0fzydqQgemn3RghxlPsx1dk2iS
  y5/8nyPtJlGAHuLXCiQC5Ke1tI55S3nRWH9Pq2ymAb45NtXtcJn2AGctzmRtAgaffViHM/TL
  ZXxj0OlTsJnGgGOd3tHH3ZefOUGcz7oOd88hsSiLZfQtadlSIp7aWsNTtTmCAcsd2PVGMwW6
  QntlpzHzWNKFd2Wib45CLZAMHZsFyoA2tTC3rNfn9LLJcZ8tNVmnse/0kwHq3xg4qRbxR9xp
  XWov+NTOxp/k+1zouU7oElGgLUvRPAcve1OgQ8TRRNkl+EN5zDF8/QhswJQVlUKw0lwSqUi3
  a8lohg8WYdMmqXm+JiV8/wEh6+PR9axPxHyual1ArdITa644x+PzB0jDoZZ7vRE9UpTTGOxk
  jQSyMhgt3925EGjdvxEiY1Vy2tOXWwjPIjaRt9Q2UonJ43cY+VSj11zbFi972N9m04ZR54F8
  nQkoLAktE7aWp4XpiLoFTOmQyRLYPSTHWZ4SW196+lkXdjbr67RWTNmb9NWiCWLaja9oAOXR
  E0z+AmUguVvu2WCqWZAJDhMbLUJUaHN7hImjqbvH1AsNExkaJSo8Wl94hsDD1u4GCxYoKy9D
  SVlyeYmRpq7O3eb4DhccIS5EWGBoc3h9haCio8DGx9Pe6PEAAAAAABEhNEs=
  """

  setup_all do
    pairs = Map.new(@names, &{&1, await(SubtleCrypto.generate_key(&1, true, ["sign", "verify"]))})
    %{pairs: pairs}
  end

  # ---------------------------------------------------------------------------
  # Signatures
  # ---------------------------------------------------------------------------

  describe "sign/3 and verify/4" do
    test "sign with a generated key, and the signature has the size of the set", %{pairs: pairs} do
      for {name, _size, signature_size, _spki, _pkcs8, _seed} <- @sets do
        %{public_key: public, private_key: private} = pairs[name]
        signature = await(SubtleCrypto.sign(name, private, @message))

        assert %ArrayBuffer{} = signature
        assert ArrayBuffer.byte_length(signature) == signature_size
        assert await(SubtleCrypto.verify(%{name: name}, public, signature, @message))
        refute await(SubtleCrypto.verify(name, public, signature, @message <> "."))
      end
    end

    test "each signature is different: the signature is hedged", %{pairs: pairs} do
      private = pairs["ML-DSA-44"].private_key
      first = bytes(SubtleCrypto.sign("ML-DSA-44", private, "data"))
      assert first != bytes(SubtleCrypto.sign("ML-DSA-44", private, "data"))
    end

    test "verify the signature of WPT with the public key of WPT" do
      for {format, data} <- [
            {"raw-public", public_44()},
            {"spki", spki_44()},
            {"jwk", jwk_44(:public)}
          ] do
        key = await(import(format, data, "ML-DSA-44", ["verify"]))
        assert await(SubtleCrypto.verify("ML-DSA-44", key, signature_44(), @message))
        refute await(SubtleCrypto.verify("ML-DSA-44", key, signature_44(), "other"))
      end
    end

    test "a signature with the seed of WPT verifies with the public key of WPT" do
      private = await(import("raw-seed", seed("ML-DSA-44"), "ML-DSA-44", ["sign"]))
      public = await(import("raw-public", public_44(), "ML-DSA-44", ["verify"]))
      signature = await(SubtleCrypto.sign("ML-DSA-44", private, "data"))
      assert await(SubtleCrypto.verify("ML-DSA-44", public, signature, "data"))
    end

    test "a changed signature or a signature of a wrong size gives false", %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-DSA-65"]
      <<first, rest::binary>> = signature = bytes(SubtleCrypto.sign("ML-DSA-65", private, "data"))

      for changed <- [<<Bitwise.bxor(first, 1), rest::binary>>, rest, signature <> <<0>>, ""] do
        refute await(SubtleCrypto.verify("ML-DSA-65", public, changed, "data"))
      end
    end

    test "a public key that is not valid gives false" do
      key = await(import("raw-public", :binary.copy(<<0xFF>>, 1312), "ML-DSA-44", ["verify"]))
      refute await(SubtleCrypto.verify("ML-DSA-44", key, signature_44(), @message))
    end

    test "an empty context is the context of the algorithm with no context", %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-DSA-87"]

      for context <- ["", ArrayBuffer.new(""), Web.Uint8Array.new(ArrayBuffer.new(""))] do
        algorithm = %{name: "ML-DSA-87", context: context}
        signature = await(SubtleCrypto.sign(algorithm, private, "data"))
        assert await(SubtleCrypto.verify("ML-DSA-87", public, signature, "data"))
        assert await(SubtleCrypto.verify(algorithm, public, signature, "data"))
      end
    end

    # Crypto 5.10 and earlier.
    @tag :no_ml_dsa_context
    test "a context that is not empty is a NotSupportedError: :crypto has no context string",
         %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-DSA-44"]

      for context <- ["c", ArrayBuffer.new(:binary.copy("c", 255))] do
        algorithm = %{name: "ML-DSA-44", context: context}

        assert %DOMException{name: "NotSupportedError", message: message} =
                 reason(SubtleCrypto.sign(algorithm, private, "data"))

        assert message == "The library does not support a context of ML-DSA."
        assert_reject("NotSupportedError", SubtleCrypto.verify(algorithm, public, "", "data"))
      end
    end

    @tag :ml_dsa_context
    test "a signature with a context verifies only with the same context", %{pairs: pairs} do
      for name <- @names, context <- ["c", Web.Uint8Array.new(ArrayBuffer.new(<<0::2040>>))] do
        %{public_key: public, private_key: private} = pairs[name]
        algorithm = %{name: name, context: context}
        signature = await(SubtleCrypto.sign(algorithm, private, "data"))

        assert await(SubtleCrypto.verify(algorithm, public, signature, "data"))
        refute await(SubtleCrypto.verify(name, public, signature, "data"))
        refute await(SubtleCrypto.verify(%{name: name, context: "d"}, public, signature, "data"))
        refute await(SubtleCrypto.verify(algorithm, public, signature, "other"))

        # A signature with no context does not verify with a context.
        signature = await(SubtleCrypto.sign(name, private, "data"))
        refute await(SubtleCrypto.verify(algorithm, public, signature, "data"))
      end
    end

    # The vectors 3 and 4 of `mldsa_44_standard_verify_test.json` of
    # Wycheproof (C2SP): the context "Context", and a context of 255 bytes.
    @tag :ml_dsa_context
    test "verify the signatures of Wycheproof with a context" do
      key = await(import("raw-public", wycheproof(:public), "ML-DSA-44", ["verify"]))

      for {context, signature} <- [
            {"Context", wycheproof(:context)},
            {:binary.copy("A", 255), wycheproof(:longest_context)}
          ] do
        algorithm = %{name: "ML-DSA-44", context: context}
        assert await(SubtleCrypto.verify(algorithm, key, signature, "Hello world"))
        refute await(SubtleCrypto.verify("ML-DSA-44", key, signature, "Hello world"))

        refute await(
                 SubtleCrypto.verify(
                   %{algorithm | context: "context"},
                   key,
                   signature,
                   "Hello world"
                 )
               )
      end
    end

    # A key from the form "both" has the seed and the expanded private key.
    # A signature with the expanded key costs less: see
    # `Web.Internal.Crypto.MLDSA`.
    test "sign/3 signs with the expanded private key when the key has it" do
      data = pkcs8("ML-DSA-44", both(seed("ML-DSA-44"), expanded_44()))
      key = await(import("pkcs8", data, "ML-DSA-44", ["sign"]))
      # A process does not get the trace messages of its own calls: a
      # second process gets them, and sends them to the test.
      test = self()
      tracer = spawn_link(fn -> forward(test) end)
      session = :trace.session_create(__MODULE__, tracer, [])

      try do
        1 = :trace.process(session, self(), true, [:call])
        1 = :trace.function(session, {:crypto, :sign, 5}, true, [:local])
        signature = await(SubtleCrypto.sign("ML-DSA-44", key, "data"))

        assert_receive {:trace, _pid, :call, {:crypto, :sign, [:mldsa44, :none, _, private, []]}}
        assert private == expanded_44()
        assert await(SubtleCrypto.verify("ML-DSA-44", public_key(public_44()), signature, "data"))
      after
        :trace.session_destroy(session)
        Process.unlink(tracer)
        Process.exit(tracer, :kill)
      end
    end

    test "a context of more than 255 bytes is an OperationError", %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-DSA-44"]
      algorithm = %{name: "ML-DSA-44", context: :binary.copy("c", 256)}
      assert_reject("OperationError", SubtleCrypto.sign(algorithm, private, "data"))
      assert_reject("OperationError", SubtleCrypto.verify(algorithm, public, "", "data"))
    end

    test "a context that is not a buffer is a TypeError", %{pairs: pairs} do
      private = pairs["ML-DSA-44"].private_key
      algorithm = %{name: "ML-DSA-44", context: 12}
      assert_reject(TypeError, SubtleCrypto.sign(algorithm, private, "data"))
    end

    test "a key of an other algorithm, of the wrong type, or with no usage is an InvalidAccessError",
         %{pairs: pairs} do
      %{public_key: public, private_key: private} = pairs["ML-DSA-44"]
      no_usage = await(import("raw-public", public_44(), "ML-DSA-44", []))

      cases = [
        SubtleCrypto.sign("ML-DSA-65", private, "data"),
        SubtleCrypto.verify("ML-DSA-65", public, "", "data"),
        SubtleCrypto.sign("ML-DSA-44", public, "data"),
        SubtleCrypto.verify("ML-DSA-44", private, "", "data"),
        SubtleCrypto.verify("ML-DSA-44", no_usage, signature_44(), @message),
        # The usages of the other type: no import or generation gives them.
        SubtleCrypto.sign("ML-DSA-44", %{public | usages: ["sign"]}, "data"),
        SubtleCrypto.verify("ML-DSA-44", %{private | usages: ["verify"]}, "", "data")
      ]

      for promise <- cases do
        assert_reject("InvalidAccessError", promise)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Keys
  # ---------------------------------------------------------------------------

  describe "generate_key/3" do
    test "makes a key pair of each parameter set", %{pairs: pairs} do
      for {name, size, _signature, _spki, _pkcs8, _seed} <- @sets do
        %{public_key: public, private_key: private} = pairs[name]

        assert %CryptoKey{type: "public", extractable: true, usages: ["verify"]} = public
        assert %CryptoKey{type: "private", extractable: true, usages: ["sign"]} = private
        assert {public.algorithm, private.algorithm} == {%{name: name}, %{name: name}}
        assert byte_size(bytes(SubtleCrypto.export_key("raw-public", public))) == size
      end
    end

    test "refuses a usage of an other kind, and a private key with no usage" do
      for usages <- [["encrypt"], ["sign", "deriveBits"], [], ["verify"]] do
        assert_reject("SyntaxError", SubtleCrypto.generate_key("ML-DSA-44", true, usages))
      end
    end

    # Crypto 5.10 and earlier.
    @tag :no_ml_dsa_seed
    test "an export of a generated private key is an OperationError: :crypto does not give its seed",
         %{pairs: pairs} do
      private = pairs["ML-DSA-44"].private_key

      for format <- ["pkcs8", "raw-seed", "jwk"] do
        assert %DOMException{name: "OperationError", message: message} =
                 reason(SubtleCrypto.export_key(format, private))

        assert message == "The library does not know the seed of the ML-DSA key."
      end
    end

    @tag :ml_dsa_seed
    test "a generated private key exports its seed in each format, and the seed gives the same key",
         %{pairs: pairs} do
      for {name, _size, _signature, _spki, pkcs8_head, _seed} <- @sets do
        %{public_key: public, private_key: private} = pairs[name]
        seed = bytes(SubtleCrypto.export_key("raw-seed", private))
        raw_public = bytes(SubtleCrypto.export_key("raw-public", public))

        assert byte_size(seed) == 32
        assert bytes(SubtleCrypto.export_key("pkcs8", private)) == hex(pkcs8_head) <> seed

        assert await(SubtleCrypto.export_key("jwk", private)) == %{
                 kty: "AKP",
                 alg: name,
                 pub: Base.url_encode64(raw_public, padding: false),
                 priv: Base.url_encode64(seed, padding: false),
                 key_ops: ["sign"],
                 ext: true
               }

        imported = await(import("raw-seed", seed, name, ["sign"]))
        assert imported.material == private.material
      end
    end

    test "get_public_key/2 gives the public key of a generated private key", %{pairs: pairs} do
      for name <- @names do
        %{public_key: public, private_key: private} = pairs[name]
        key = await(SubtleCrypto.get_public_key(private, ["verify"]))

        assert %CryptoKey{type: "public", extractable: true, usages: ["verify"]} = key
        assert key.algorithm == %{name: name}
        assert key.material == public.material
      end
    end
  end

  describe "import_key/5 and export_key/2 of a public key" do
    test "give the same key in the formats raw-public, spki, and jwk", %{pairs: pairs} do
      for {name, _size, _signature, spki_head, _pkcs8, _seed} <- @sets do
        public = pairs[name].public_key
        raw = bytes(SubtleCrypto.export_key("raw-public", public))
        spki = bytes(SubtleCrypto.export_key("spki", public))
        jwk = await(SubtleCrypto.export_key("jwk", public))

        # The SubjectPublicKeyInfo of RFC 9881, as in WPT.
        assert spki == Base.decode16!(spki_head, case: :lower) <> raw

        assert jwk == %{
                 kty: "AKP",
                 alg: name,
                 pub: Base.url_encode64(raw, padding: false),
                 key_ops: ["verify"],
                 ext: true
               }

        for {format, data} <- [{"raw-public", raw}, {"spki", spki}, {"jwk", jwk}] do
          key = await(import(format, data, name, ["verify"]))
          assert %CryptoKey{type: "public", usages: ["verify"]} = key
          assert key.algorithm == %{name: name}
          assert key.material == public.material
        end
      end
    end

    test "the public key of WPT gives the SubjectPublicKeyInfo of WPT" do
      key = await(import("raw-public", public_44(), "ML-DSA-44", []))
      assert bytes(SubtleCrypto.export_key("spki", key)) == spki_44()

      assert await(SubtleCrypto.export_key("jwk", key)) ==
               Map.merge(jwk_44(:public), %{key_ops: [], ext: true})
    end

    test "a key of a wrong size or of an other algorithm is a DataError" do
      short = binary_part(public_44(), 0, 1311)

      cases = [
        {"raw-public", short, "ML-DSA-44"},
        {"raw-public", public_44(), "ML-DSA-65"},
        {"spki", spki_44(), "ML-DSA-65"},
        {"spki", public_44(), "ML-DSA-44"},
        {"jwk", %{jwk_44(:public) | pub: Base.url_encode64(short, padding: false)}, "ML-DSA-44"}
      ]

      for {format, data, name} <- cases do
        assert_reject("DataError", import(format, data, name, ["verify"]))
      end
    end

    test "a JSON Web Key with a wrong member is a DataError" do
      jwk = jwk_44(:public)

      cases = [
        Map.put(jwk, :kty, "OKP"),
        Map.put(jwk, :alg, "ML-DSA-65"),
        Map.delete(jwk, :alg),
        Map.put(jwk, :use, "enc"),
        Map.put(jwk, :key_ops, ["sign"]),
        Map.put(jwk, :ext, false),
        Map.delete(jwk, :pub)
      ]

      for data <- cases do
        assert_reject("DataError", import("jwk", data, "ML-DSA-44", ["verify"]))
      end

      assert %CryptoKey{} =
               await(import("jwk", Map.put(jwk, :use, "sig"), "ML-DSA-44", ["verify"]))
    end

    test "a usage of a private key is a SyntaxError" do
      for {format, data} <- [
            {"raw-public", public_44()},
            {"spki", spki_44()},
            {"jwk", jwk_44(:public)}
          ] do
        assert_reject("SyntaxError", import(format, data, "ML-DSA-44", ["sign"]))
      end
    end

    test "an other format is a NotSupportedError, and a format of a private key an InvalidAccessError",
         %{pairs: pairs} do
      public = pairs["ML-DSA-44"].public_key

      for format <- ["raw", "raw-secret", "raw-private"] do
        assert_reject("NotSupportedError", import(format, public_44(), "ML-DSA-44", ["verify"]))
        assert_reject("NotSupportedError", SubtleCrypto.export_key(format, public))
      end

      for format <- ["pkcs8", "raw-seed"] do
        assert_reject("InvalidAccessError", SubtleCrypto.export_key(format, public))
      end
    end
  end

  describe "import_key/5 and export_key/2 of a private key from a seed" do
    test "the formats raw-seed and pkcs8 give the seed of WPT" do
      for {name, _size, _signature, _spki, pkcs8_head, _seed} <- @sets do
        seed = seed(name)
        pkcs8 = Base.decode16!(pkcs8_head, case: :lower) <> seed

        for {format, data} <- [{"raw-seed", seed}, {"pkcs8", pkcs8}] do
          key = await(import(format, data, name, ["sign"]))
          assert %CryptoKey{type: "private", extractable: true, usages: ["sign"]} = key
          assert key.algorithm == %{name: name}
          assert bytes(SubtleCrypto.export_key("raw-seed", key)) == seed
          assert bytes(SubtleCrypto.export_key("pkcs8", key)) == pkcs8
        end
      end
    end

    @tag :ml_dsa_seed
    test "a key from the seed of WPT has the public key of WPT" do
      seed = seed("ML-DSA-44")

      for {format, data} <- [
            {"raw-seed", seed},
            {"pkcs8", pkcs8("ML-DSA-44", <<0x80, 32>> <> seed)}
          ] do
        key = await(import(format, data, "ML-DSA-44", ["sign"]))
        public = await(SubtleCrypto.get_public_key(key, ["verify"]))

        assert bytes(SubtleCrypto.export_key("raw-public", public)) == public_44()

        assert await(SubtleCrypto.export_key("jwk", key)) ==
                 Map.merge(jwk_44(:private), %{key_ops: ["sign"], ext: true})

        # The expanded private key of OpenSSL 3.6 for the same seed.
        assert key.material.private == expanded_44()

        signature = await(SubtleCrypto.sign("ML-DSA-44", key, "data"))
        assert await(SubtleCrypto.verify("ML-DSA-44", public, signature, "data"))
      end
    end

    # Crypto 5.10 and earlier.
    @tag :no_ml_dsa_seed
    test "a key from a seed alone has no public key: :crypto cannot make it" do
      key = await(import("raw-seed", seed("ML-DSA-65"), "ML-DSA-65", ["sign"]))

      for promise <- [
            SubtleCrypto.get_public_key(key, ["verify"]),
            SubtleCrypto.export_key("jwk", key)
          ] do
        assert %DOMException{name: "OperationError", message: message} = reason(promise)
        assert message == "The library does not know the public key of the ML-DSA seed."
      end
    end

    test "a seed of a wrong size is a DataError" do
      for seed <- ["", :binary.copy(<<1>>, 31), :binary.copy(<<1>>, 33), :binary.copy(<<1>>, 64)] do
        assert_reject("DataError", import("raw-seed", seed, "ML-DSA-44", ["sign"]))
        pkcs8 = pkcs8("ML-DSA-44", <<0x80, byte_size(seed), seed::binary>>)
        assert_reject("DataError", import("pkcs8", pkcs8, "ML-DSA-44", ["sign"]))
        jwk = %{jwk_44(:private) | priv: Base.url_encode64(seed, padding: false)}
        assert_reject("DataError", import("jwk", jwk, "ML-DSA-44", ["sign"]))
      end
    end

    test "a PrivateKeyInfo in the expanded form is a NotSupportedError" do
      data = pkcs8("ML-DSA-44", octet_string(expanded_44()))

      assert %DOMException{name: "NotSupportedError", message: message} =
               reason(import("pkcs8", data, "ML-DSA-44", ["sign"]))

      assert message == "The library does not support an expanded ML-DSA key."
    end

    test "a PrivateKeyInfo that is not an ML-DSA private key is a DataError" do
      seed = seed("ML-DSA-44")

      cases = [
        pkcs8("ML-DSA-44", <<0x80, 32, seed::binary, 0>>),
        pkcs8("ML-DSA-44", <<0x81, 32, seed::binary>>),
        pkcs8("ML-DSA-65", <<0x80, 32, seed::binary>>),
        "not DER"
      ]

      for data <- cases do
        assert_reject("DataError", import("pkcs8", data, "ML-DSA-44", ["sign"]))
      end
    end

    test "a usage of a public key is a SyntaxError" do
      seed = seed("ML-DSA-44")
      pkcs8 = pkcs8("ML-DSA-44", <<0x80, 32, seed::binary>>)

      for {format, data} <- [{"raw-seed", seed}, {"pkcs8", pkcs8}, {"jwk", jwk_44(:private)}] do
        assert_reject("SyntaxError", import(format, data, "ML-DSA-44", ["verify"]))
      end
    end

    test "a key that is not extractable is an InvalidAccessError" do
      key =
        await(
          SubtleCrypto.import_key("raw-seed", seed("ML-DSA-44"), "ML-DSA-44", false, ["sign"])
        )

      assert_reject("InvalidAccessError", SubtleCrypto.export_key("raw-seed", key))
    end
  end

  describe "a private key with the seed and the public key" do
    test "the JSON Web Key of WPT gives the seed and the public key" do
      key = await(import("jwk", jwk_44(:private), "ML-DSA-44", ["sign"]))

      assert await(SubtleCrypto.export_key("jwk", key)) ==
               Map.merge(jwk_44(:private), %{key_ops: ["sign"], ext: true})

      assert bytes(SubtleCrypto.export_key("raw-seed", key)) == seed("ML-DSA-44")
      public = await(SubtleCrypto.get_public_key(key, ["verify"]))
      assert bytes(SubtleCrypto.export_key("raw-public", public)) == public_44()

      signature = await(SubtleCrypto.sign("ML-DSA-44", key, "data"))
      assert await(SubtleCrypto.verify("ML-DSA-44", public, signature, "data"))
    end

    test "a JSON Web Key whose public key is not the key of the seed is a DataError",
         %{pairs: pairs} do
      other = bytes(SubtleCrypto.export_key("raw-public", pairs["ML-DSA-44"].public_key))

      cases = [
        %{jwk_44(:private) | pub: Base.url_encode64(other, padding: false)},
        %{jwk_44(:private) | priv: Base.url_encode64(:binary.copy(<<7>>, 32), padding: false)}
      ]

      for jwk <- cases do
        assert %DOMException{name: "DataError", message: message} =
                 reason(import("jwk", jwk, "ML-DSA-44", ["sign"]))

        assert message == "The public key does not match the seed."
      end

      # A private JSON Web Key must have the public key.
      assert_reject(
        "DataError",
        import("jwk", Map.delete(jwk_44(:private), :pub), "ML-DSA-44", ["sign"])
      )
    end

    test "unwrap_key/7 gives the key that wrap_key/4 wraps in the format jwk" do
      key = await(import("jwk", jwk_44(:private), "ML-DSA-44", ["sign"]))
      usages = ["wrapKey", "unwrapKey"]
      aes = await(SubtleCrypto.generate_key(%{name: "AES-GCM", length: 128}, false, usages))
      params = %{name: "AES-GCM", iv: :binary.copy(<<1>>, 12)}
      wrapped = await(SubtleCrypto.wrap_key("jwk", key, aes, params))

      unwrapped =
        await(SubtleCrypto.unwrap_key("jwk", wrapped, aes, params, "ML-DSA-44", true, ["sign"]))

      assert unwrapped.material == key.material
    end

    test "a member pub or priv that is not a string raises Web.TypeError at once" do
      for member <- [:pub, :priv] do
        jwk = Map.put(jwk_44(:private), member, 42)

        assert_raise TypeError, fn ->
          SubtleCrypto.import_key("jwk", jwk, "ML-DSA-44", true, ["sign"])
        end
      end
    end

    test "a PrivateKeyInfo in the form both gives the seed and the public key" do
      data = pkcs8("ML-DSA-44", both(seed("ML-DSA-44"), expanded_44()))
      key = await(import("pkcs8", data, "ML-DSA-44", ["sign"]))

      # The export gives the seed form of the draft.
      assert bytes(SubtleCrypto.export_key("raw-seed", key)) == seed("ML-DSA-44")
      assert await(SubtleCrypto.export_key("jwk", key)).pub == jwk_44(:public).pub
      public = await(SubtleCrypto.get_public_key(key, []))
      assert bytes(SubtleCrypto.export_key("raw-public", public)) == public_44()
    end

    # The check of the seed of RFC 9881: the expanded key of the seed must
    # be the expanded key of the data. The value K of the expanded key
    # (after rho) is a key of the signature, and the public key does not
    # depend on it: only the check of the seed finds a changed K.
    @tag :ml_dsa_seed
    test "a PrivateKeyInfo in the form both whose expanded key is not the key of the seed is a DataError" do
      seed = seed("ML-DSA-44")
      <<rho::binary-size(32), k, rest::binary>> = expanded_44()

      for expanded <- [<<rho::binary, Bitwise.bxor(k, 1), rest::binary>>, expanded_44() <> <<0>>] do
        assert %DOMException{name: "DataError", message: message} =
                 reason(
                   import("pkcs8", pkcs8("ML-DSA-44", both(seed, expanded)), "ML-DSA-44", ["sign"])
                 )

        assert message == "The expanded private key does not match the seed."
      end
    end

    test "a PrivateKeyInfo in the form both with keys that do not match is a DataError" do
      seed = seed("ML-DSA-44")
      expanded = expanded_44()
      # The value tr of the expanded key is after rho, K: 64 bytes.
      <<head::binary-size(64), tr, rest::binary>> = expanded
      changed_tr = <<head::binary, Bitwise.bxor(tr, 1), rest::binary>>

      cases = [
        both(:binary.copy(<<7>>, 32), expanded),
        both(seed, changed_tr),
        both(seed, binary_part(expanded, 0, 2559)),
        both(seed, expanded <> <<0>>),
        both(binary_part(seed, 0, 31), expanded),
        octet_string(seed) <> octet_string(expanded),
        <<0x30, 34, 0x04, 32, seed::binary>>
      ]

      for private <- cases do
        assert_reject(
          "DataError",
          import("pkcs8", pkcs8("ML-DSA-44", private), "ML-DSA-44", ["sign"])
        )
      end
    end
  end

  # ---------------------------------------------------------------------------
  # supports/3
  # ---------------------------------------------------------------------------

  describe "supports/3" do
    test "gives true for each operation of ML-DSA" do
      for name <- @names,
          operation <- ["generateKey", "importKey", "exportKey", "getPublicKey", "sign", "verify"] do
        assert SubtleCrypto.supports(operation, name), "#{operation} #{name}"
      end

      refute SubtleCrypto.supports("encapsulateBits", "ML-DSA-44")
      refute SubtleCrypto.supports("deriveBits", "ML-DSA-44")
    end

    # Crypto 5.10 and earlier.
    @tag :no_ml_dsa_context
    test "gives false for a context that is not empty" do
      assert SubtleCrypto.supports("sign", %{name: "ML-DSA-44", context: ""})
      refute SubtleCrypto.supports("sign", %{name: "ML-DSA-44", context: "c"})

      refute SubtleCrypto.supports("verify", %{name: "ML-DSA-65", context: :binary.copy("c", 256)})
    end

    @tag :ml_dsa_context
    test "gives true for a context of at most 255 bytes" do
      for name <- @names, operation <- ["sign", "verify"] do
        assert SubtleCrypto.supports(operation, %{name: name, context: ""})
        assert SubtleCrypto.supports(operation, %{name: name, context: "c"})
        assert SubtleCrypto.supports(operation, %{name: name, context: :binary.copy("c", 255)})
        refute SubtleCrypto.supports(operation, %{name: name, context: :binary.copy("c", 256)})
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Properties
  # ---------------------------------------------------------------------------

  describe "properties" do
    property "verify/4 gives true for the signature of sign/3, and false for a changed message",
             %{pairs: pairs} do
      check all(
              name <- member_of(@names),
              message <- binary(max_length: 64),
              index <- integer(0..63),
              bit <- integer(0..7),
              max_runs: 15
            ) do
        %{public_key: public, private_key: private} = pairs[name]
        signature = bytes(SubtleCrypto.sign(name, private, message))
        assert await(SubtleCrypto.verify(name, public, signature, message))

        changed = change(message, index, bit)
        refute await(SubtleCrypto.verify(name, public, signature, changed))
      end
    end

    property "the export and the import of a key give the same key" do
      check all(
              name <- member_of(@names),
              seed <- binary(length: 32),
              format <- member_of(["raw-seed", "pkcs8"]),
              max_runs: 9
            ) do
        key = await(import("raw-seed", seed, name, ["sign"]))
        data = bytes(SubtleCrypto.export_key(format, key))
        assert await(import(format, data, name, ["sign"])).material == key.material
      end
    end

    @tag :ml_dsa_seed
    property "a generated key exports its seed, and the import of the seed gives the same key" do
      check all(
              name <- member_of(@names),
              format <- member_of(["raw-seed", "pkcs8", "jwk"]),
              max_runs: 9
            ) do
        pair = await(SubtleCrypto.generate_key(name, true, ["sign", "verify"]))
        data = await(SubtleCrypto.export_key(format, pair.private_key))
        key = await(import(format, data, name, ["sign"]))

        public = await(SubtleCrypto.get_public_key(key, ["verify"]))
        assert public.material == pair.public_key.material

        signature = await(SubtleCrypto.sign(name, key, "data"))
        assert await(SubtleCrypto.verify(name, pair.public_key, signature, "data"))
      end
    end

    @tag :ml_dsa_context
    property "a signature with a context verifies only with the same context", %{pairs: pairs} do
      check all(
              name <- member_of(@names),
              context <- binary(max_length: 255),
              other <- binary(max_length: 255),
              context != other,
              max_runs: 15
            ) do
        %{public_key: public, private_key: private} = pairs[name]
        signature = bytes(SubtleCrypto.sign(%{name: name, context: context}, private, "data"))

        assert await(
                 SubtleCrypto.verify(%{name: name, context: context}, public, signature, "data")
               )

        refute await(
                 SubtleCrypto.verify(%{name: name, context: other}, public, signature, "data")
               )
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp public_44, do: Base.decode64!(@public, ignore: :whitespace)
  defp public_key(raw), do: await(import("raw-public", raw, "ML-DSA-44", ["verify"]))
  defp hex(text), do: Base.decode16!(text, case: :lower)

  defp forward(pid) do
    receive do
      message ->
        send(pid, message)
        forward(pid)
    end
  end

  defp wycheproof(:public), do: Base.decode64!(@wycheproof_public, ignore: :whitespace)
  defp wycheproof(:context), do: Base.decode64!(@wycheproof_context, ignore: :whitespace)

  defp wycheproof(:longest_context),
    do: Base.decode64!(@wycheproof_longest_context, ignore: :whitespace)

  defp signature_44, do: Base.decode64!(@signature, ignore: :whitespace)
  defp expanded_44, do: Base.decode64!(@expanded, ignore: :whitespace)

  defp spki_44 do
    {_name, _size, _signature, head, _pkcs8, _seed} = List.keyfind(@sets, "ML-DSA-44", 0)
    Base.decode16!(head, case: :lower) <> public_44()
  end

  defp jwk_44(:public),
    do: %{kty: "AKP", alg: "ML-DSA-44", pub: Base.url_encode64(public_44(), padding: false)}

  defp jwk_44(:private),
    do: Map.put(jwk_44(:public), :priv, Base.url_encode64(seed("ML-DSA-44"), padding: false))

  defp seed(name) do
    {^name, _size, _signature, _spki, _pkcs8, seed} = List.keyfind(@sets, name, 0)
    Base.decode16!(seed, case: :lower)
  end

  # A change of one bit of the message, or one byte more for an empty
  # message.
  defp change("", _index, bit), do: <<bit>>

  defp change(message, index, bit) do
    index = rem(index, byte_size(message))
    <<head::binary-size(^index), byte, rest::binary>> = message
    <<head::binary, Bitwise.bxor(byte, Bitwise.bsl(1, bit)), rest::binary>>
  end

  defp import(format, data, name, usages),
    do: SubtleCrypto.import_key(format, data, name, true, usages)

  # A PrivateKeyInfo with the object identifier of `name`, and the bytes of
  # the private key.
  defp pkcs8(name, private) do
    {^name, _size, _signature, _spki, head, _seed} = List.keyfind(@sets, name, 0)
    # The version and the AlgorithmIdentifier, after the tag and the length.
    prefix = binary_part(Base.decode16!(head, case: :lower), 2, 16)
    content = prefix <> octet_string(private)
    <<0x30>> <> der_length(byte_size(content)) <> content
  end

  # The form both of RFC 9881: a SEQUENCE of the seed and of the expanded key.
  defp both(seed, expanded) do
    content = octet_string(seed) <> octet_string(expanded)
    <<0x30>> <> der_length(byte_size(content)) <> content
  end

  defp octet_string(bytes), do: <<0x04>> <> der_length(byte_size(bytes)) <> bytes

  defp der_length(size) when size < 128, do: <<size>>
  defp der_length(size) when size < 256, do: <<0x81, size>>
  defp der_length(size), do: <<0x82, size::16>>

  defp await(promise), do: Web.await(promise)
  defp bytes(promise), do: to_string(await(promise))

  defp reason(promise), do: catch_exit(Web.await(promise))

  defp assert_reject(name, promise) when is_binary(name) do
    assert %DOMException{name: ^name} = reason(promise)
  end

  defp assert_reject(module, promise) when is_atom(module) do
    assert %^module{} = reason(promise)
  end
end
