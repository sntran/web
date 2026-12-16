# Runs the files of web-platform-tests for the Web Cryptography API, with
# no change, in QuickJS against the library: `crypto`, `Crypto`,
# `SubtleCrypto`, and `CryptoKey`, with the Secure Curves and the Modern
# Algorithms. See `Web.Test.QuickJS.Bridge`, and `Web.Test.QuickJS.WPT`
# for the lists of expected results.
#
# A file with `.https.` in its name runs in a secure context. Not in the
# list: the file of HTML
# `secure_context/crypto-subtle-secure-context-available.https.sub.html`.
#
# ExUnit runs the tests of a module one after the other, and the modules
# at the same time. Thus the files are in some modules: each module takes
# at most about 45 seconds. A file with the lines `// META: variant=...`
# (PBKDF2, HKDF, and the generation of RSA keys) runs as its variants, as
# WPT runs it: each variant runs a part of the tests of the file, and the
# variants together run all the tests of the file.
groups = [
  # The files at the top of `WebCryptoAPI/`, the digests, the signatures,
  # the serialization, and the Secure Curves.
  {Web.WPT.QuickJS.WebCryptoTest,
   [
     "WebCryptoAPI/algorithm-discards-context.https.window.js",
     "WebCryptoAPI/crypto_key_cached_slots.https.any.js",
     "WebCryptoAPI/digest/digest.https.any.js",
     "WebCryptoAPI/export-key-error-order.https.any.js",
     "WebCryptoAPI/getRandomValues.any.js",
     "WebCryptoAPI/historical.any.js",
     "WebCryptoAPI/idlharness.https.any.js",
     "WebCryptoAPI/import_export/crashtests/importKey-unsettled-promise.https.any.js",
     "WebCryptoAPI/normalize-algorithm-name.https.any.js",
     "WebCryptoAPI/randomUUID.https.any.js",
     "WebCryptoAPI/secure-curves/derive_bits_keys/cfrg_curves_bits_curve448.https.any.js",
     "WebCryptoAPI/secure-curves/derive_bits_keys/cfrg_curves_keys_curve448.https.any.js",
     "WebCryptoAPI/secure-curves/generateKey/failures_Ed448.https.any.js",
     "WebCryptoAPI/secure-curves/generateKey/failures_X448.https.any.js",
     "WebCryptoAPI/secure-curves/generateKey/successes_Ed448.https.any.js",
     "WebCryptoAPI/secure-curves/generateKey/successes_X448.https.any.js",
     "WebCryptoAPI/secure-curves/idlharness.https.any.js",
     "WebCryptoAPI/secure-curves/import_export/okp_importKey_Ed448.https.any.js",
     "WebCryptoAPI/secure-curves/import_export/okp_importKey_X448.https.any.js",
     "WebCryptoAPI/secure-curves/import_export/okp_importKey_failures_Ed448.https.any.js",
     "WebCryptoAPI/secure-curves/import_export/okp_importKey_failures_X448.https.any.js",
     "WebCryptoAPI/secure-curves/serialization/ed448.https.any.js",
     "WebCryptoAPI/secure-curves/serialization/x448.https.any.js",
     "WebCryptoAPI/secure-curves/sign_verify/eddsa_curve448.https.any.js",
     "WebCryptoAPI/serialization/aes-cbc.https.any.js",
     "WebCryptoAPI/serialization/aes-ctr.https.any.js",
     "WebCryptoAPI/serialization/aes-gcm.https.any.js",
     "WebCryptoAPI/serialization/aes-kw.https.any.js",
     "WebCryptoAPI/serialization/ecdh.https.any.js",
     "WebCryptoAPI/serialization/ecdsa.https.any.js",
     "WebCryptoAPI/serialization/ed25519.https.any.js",
     "WebCryptoAPI/serialization/hmac.https.any.js",
     "WebCryptoAPI/serialization/rsa-oaep.https.any.js",
     "WebCryptoAPI/serialization/rsa-pss.https.any.js",
     "WebCryptoAPI/serialization/rsassa-pkcs1-v1_5.https.any.js",
     "WebCryptoAPI/serialization/x25519.https.any.js",
     "WebCryptoAPI/sharedarraybuffer.https.any.js",
     "WebCryptoAPI/sign_verify/ecdsa.https.any.js",
     "WebCryptoAPI/sign_verify/eddsa_curve25519.https.any.js",
     "WebCryptoAPI/sign_verify/eddsa_small_order_points.https.any.js",
     "WebCryptoAPI/sign_verify/hmac.https.any.js",
     "WebCryptoAPI/sign_verify/rsa_pkcs.https.any.js",
     "WebCryptoAPI/sign_verify/rsa_pss.https.any.js"
   ]},
  # The import and the export of keys.
  {Web.WPT.QuickJS.WebCryptoImportExportTest,
   [
     "WebCryptoAPI/import_export/ec_importKey.https.any.js",
     "WebCryptoAPI/import_export/ec_importKey_failures_ECDH.https.any.js",
     "WebCryptoAPI/import_export/ec_importKey_failures_ECDSA.https.any.js",
     "WebCryptoAPI/import_export/jwk_key_ops_duplicates.https.any.js",
     "WebCryptoAPI/import_export/okp_fixed_length.https.any.js",
     "WebCryptoAPI/import_export/okp_importKey_Ed25519.https.any.js",
     "WebCryptoAPI/import_export/okp_importKey_X25519.https.any.js",
     "WebCryptoAPI/import_export/okp_importKey_failures_Ed25519.https.any.js",
     "WebCryptoAPI/import_export/okp_importKey_failures_X25519.https.any.js",
     "WebCryptoAPI/import_export/okp_malformed_asn1.https.any.js",
     "WebCryptoAPI/import_export/rsa_importKey.https.any.js",
     "WebCryptoAPI/import_export/symmetric_importKey.https.any.js"
   ]},
  # The encryption, and the wrap of keys.
  {Web.WPT.QuickJS.WebCryptoEncryptTest,
   [
     "WebCryptoAPI/encrypt_decrypt/aes_cbc.https.any.js",
     "WebCryptoAPI/encrypt_decrypt/aes_cbc_invalid_length.https.any.js",
     "WebCryptoAPI/encrypt_decrypt/aes_ctr.https.any.js",
     "WebCryptoAPI/encrypt_decrypt/aes_gcm.https.any.js",
     "WebCryptoAPI/encrypt_decrypt/aes_gcm_256_iv.https.any.js",
     "WebCryptoAPI/encrypt_decrypt/rsa_oaep.https.any.js",
     "WebCryptoAPI/wrapKey_unwrapKey/aes_kw_unwrapKey_failures.https.any.js",
     "WebCryptoAPI/wrapKey_unwrapKey/wrapKey_unwrapKey.https.any.js"
   ]},
  # The errors of the generation of keys.
  {Web.WPT.QuickJS.WebCryptoGenerateKeyFailuresTest,
   [
     "WebCryptoAPI/generateKey/failures_AES-CBC.https.any.js",
     "WebCryptoAPI/generateKey/failures_AES-CTR.https.any.js",
     "WebCryptoAPI/generateKey/failures_AES-GCM.https.any.js",
     "WebCryptoAPI/generateKey/failures_AES-KW.https.any.js",
     "WebCryptoAPI/generateKey/failures_ECDH.https.any.js",
     "WebCryptoAPI/generateKey/failures_ECDSA.https.any.js",
     "WebCryptoAPI/generateKey/failures_Ed25519.https.any.js",
     "WebCryptoAPI/generateKey/failures_HMAC.https.any.js",
     "WebCryptoAPI/generateKey/failures_RSA-OAEP.https.any.js",
     "WebCryptoAPI/generateKey/failures_RSA-PSS.https.any.js",
     "WebCryptoAPI/generateKey/failures_RSASSA-PKCS1-v1_5.https.any.js",
     "WebCryptoAPI/generateKey/failures_X25519.https.any.js",
     "WebCryptoAPI/generateKey/failures_bad_algorithm.https.any.js"
   ]},
  # The generation of keys, but for RSA-OAEP.
  {Web.WPT.QuickJS.WebCryptoGenerateKeySuccessesTest,
   [
     "WebCryptoAPI/generateKey/successes_AES-CBC.https.any.js",
     "WebCryptoAPI/generateKey/successes_AES-CTR.https.any.js",
     "WebCryptoAPI/generateKey/successes_AES-GCM.https.any.js",
     "WebCryptoAPI/generateKey/successes_AES-KW.https.any.js",
     "WebCryptoAPI/generateKey/successes_ECDH.https.any.js",
     "WebCryptoAPI/generateKey/successes_ECDSA.https.any.js",
     "WebCryptoAPI/generateKey/successes_Ed25519.https.any.js",
     "WebCryptoAPI/generateKey/successes_HMAC.https.any.js",
     "WebCryptoAPI/generateKey/successes_RSA-PSS.https.any.js?1-10",
     "WebCryptoAPI/generateKey/successes_RSA-PSS.https.any.js?11-20",
     "WebCryptoAPI/generateKey/successes_RSA-PSS.https.any.js?21-30",
     "WebCryptoAPI/generateKey/successes_RSA-PSS.https.any.js?31-last",
     "WebCryptoAPI/generateKey/successes_RSASSA-PKCS1-v1_5.https.any.js?1-10",
     "WebCryptoAPI/generateKey/successes_RSASSA-PKCS1-v1_5.https.any.js?11-20",
     "WebCryptoAPI/generateKey/successes_RSASSA-PKCS1-v1_5.https.any.js?21-30",
     "WebCryptoAPI/generateKey/successes_RSASSA-PKCS1-v1_5.https.any.js?31-last",
     "WebCryptoAPI/generateKey/successes_X25519.https.any.js"
   ]},
  # The generation of RSA-OAEP keys: many RSA keys.
  {Web.WPT.QuickJS.WebCryptoRsaOaepKeysTest,
   [
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?1-10",
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?11-20",
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?21-30",
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?31-40",
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?41-50",
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?51-60",
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?61-70",
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?71-80",
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?81-90",
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?91-100",
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?101-110",
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?111-120",
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?121-130",
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?131-140",
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?141-150",
     "WebCryptoAPI/generateKey/successes_RSA-OAEP.https.any.js?151-last"
   ]},
  # The derivation of bits and keys, but for PBKDF2.
  {Web.WPT.QuickJS.WebCryptoDeriveTest,
   [
     "WebCryptoAPI/derive_bits_keys/cfrg_curves_bits_curve25519.https.any.js",
     "WebCryptoAPI/derive_bits_keys/cfrg_curves_keys_curve25519.https.any.js",
     "WebCryptoAPI/derive_bits_keys/derive_key_and_encrypt.https.any.js",
     "WebCryptoAPI/derive_bits_keys/derived_bits_length.https.any.js",
     "WebCryptoAPI/derive_bits_keys/ecdh_bits.https.any.js",
     "WebCryptoAPI/derive_bits_keys/ecdh_keys.https.any.js",
     "WebCryptoAPI/derive_bits_keys/hkdf.https.any.js?1-1000",
     "WebCryptoAPI/derive_bits_keys/hkdf.https.any.js?1001-2000",
     "WebCryptoAPI/derive_bits_keys/hkdf.https.any.js?2001-3000",
     "WebCryptoAPI/derive_bits_keys/hkdf.https.any.js?3001-last"
   ]},
  # PBKDF2, the variants 1 to 3 of 9.
  {Web.WPT.QuickJS.WebCryptoPbkdf2PartOneTest,
   [
     "WebCryptoAPI/derive_bits_keys/pbkdf2.https.any.js?1-1000",
     "WebCryptoAPI/derive_bits_keys/pbkdf2.https.any.js?1001-2000",
     "WebCryptoAPI/derive_bits_keys/pbkdf2.https.any.js?2001-3000"
   ]},
  # PBKDF2, the variants 4 to 6 of 9.
  {Web.WPT.QuickJS.WebCryptoPbkdf2PartTwoTest,
   [
     "WebCryptoAPI/derive_bits_keys/pbkdf2.https.any.js?3001-4000",
     "WebCryptoAPI/derive_bits_keys/pbkdf2.https.any.js?4001-5000",
     "WebCryptoAPI/derive_bits_keys/pbkdf2.https.any.js?5001-6000"
   ]},
  # PBKDF2, the variants 7 to 9 of 9.
  {Web.WPT.QuickJS.WebCryptoPbkdf2PartThreeTest,
   [
     "WebCryptoAPI/derive_bits_keys/pbkdf2.https.any.js?6001-7000",
     "WebCryptoAPI/derive_bits_keys/pbkdf2.https.any.js?7001-8000",
     "WebCryptoAPI/derive_bits_keys/pbkdf2.https.any.js?8001-last"
   ]},
  # The generation of keys of the Modern Algorithms.
  {Web.WPT.QuickJS.WebCryptoModernGenerateKeyTest,
   [
     "WebCryptoAPI/modern-algos/generateKey/failures_AES-OCB.https.any.js",
     "WebCryptoAPI/modern-algos/generateKey/failures_Hybrid-KEM.https.any.js",
     "WebCryptoAPI/modern-algos/generateKey/failures_ML-DSA.https.any.js",
     "WebCryptoAPI/modern-algos/generateKey/failures_ML-KEM.https.any.js",
     "WebCryptoAPI/modern-algos/generateKey/failures_chacha20_poly1305.https.any.js",
     "WebCryptoAPI/modern-algos/generateKey/failures_kmac.https.any.js",
     "WebCryptoAPI/modern-algos/generateKey/successes_AES-OCB.https.any.js",
     "WebCryptoAPI/modern-algos/generateKey/successes_Hybrid-KEM.https.any.js",
     "WebCryptoAPI/modern-algos/generateKey/successes_ML-DSA.https.any.js",
     "WebCryptoAPI/modern-algos/generateKey/successes_ML-KEM.https.any.js",
     "WebCryptoAPI/modern-algos/generateKey/successes_chacha20_poly1305.https.any.js",
     "WebCryptoAPI/modern-algos/generateKey/successes_kmac.https.any.js"
   ]},
  # The other files of the Modern Algorithms.
  {Web.WPT.QuickJS.WebCryptoModernTest,
   [
     "WebCryptoAPI/modern-algos/derive_bits_keys/argon2.https.any.js",
     "WebCryptoAPI/modern-algos/digest/cshake.https.any.js",
     "WebCryptoAPI/modern-algos/digest/kangarootwelve.https.any.js",
     "WebCryptoAPI/modern-algos/digest/sha3.https.any.js",
     "WebCryptoAPI/modern-algos/digest/turboshake.https.any.js",
     "WebCryptoAPI/modern-algos/encap_decap/encap_decap_bits.https.any.js",
     "WebCryptoAPI/modern-algos/encap_decap/encap_decap_keys.https.any.js",
     "WebCryptoAPI/modern-algos/encrypt_decrypt/aes_ocb.https.any.js",
     "WebCryptoAPI/modern-algos/encrypt_decrypt/chacha20_poly1305.https.any.js",
     "WebCryptoAPI/modern-algos/getPublicKey.https.any.js",
     "WebCryptoAPI/modern-algos/idlharness.https.any.js",
     "WebCryptoAPI/modern-algos/import_export/AES-OCB_importKey.https.any.js",
     "WebCryptoAPI/modern-algos/import_export/Argon2_importKey.https.any.js",
     "WebCryptoAPI/modern-algos/import_export/ChaCha20-Poly1305_importKey.https.any.js",
     "WebCryptoAPI/modern-algos/import_export/Hybrid-KEM_importKey.https.any.js",
     "WebCryptoAPI/modern-algos/import_export/KMAC_importKey.https.any.js",
     "WebCryptoAPI/modern-algos/import_export/ML-DSA_importKey.https.any.js",
     "WebCryptoAPI/modern-algos/import_export/ML-KEM_importKey.https.any.js",
     "WebCryptoAPI/modern-algos/import_export/raw_format_aliases.https.any.js",
     "WebCryptoAPI/modern-algos/serialization/aes-ocb.https.any.js",
     "WebCryptoAPI/modern-algos/serialization/chacha20-poly1305.https.any.js",
     "WebCryptoAPI/modern-algos/serialization/hybridkem.https.window.js",
     "WebCryptoAPI/modern-algos/serialization/kmac.https.any.js",
     "WebCryptoAPI/modern-algos/serialization/mldsa.https.any.js",
     "WebCryptoAPI/modern-algos/serialization/mlkem.https.any.js",
     "WebCryptoAPI/modern-algos/sign_verify/kmac.https.any.js",
     "WebCryptoAPI/modern-algos/sign_verify/mldsa.https.any.js",
     "WebCryptoAPI/modern-algos/supports-modern.https.any.js",
     "WebCryptoAPI/modern-algos/supports.https.any.js"
   ]}
]

# The lists of the files of ML-KEM and ML-DSA are the results of a node
# whose `:crypto` has these algorithms (OpenSSL 3.5 or later). With the tag,
# the files do not run on another node: see `test/test_helper.exs`.
ml_tags = [
  ml_kem: ~r/ML-KEM|mlkem|encap_decap|getPublicKey|supports-modern/,
  ml_dsa: ~r/ML-DSA|mldsa|getPublicKey|supports-modern/
]

for {module, files} <- groups do
  defmodule module do
    use ExUnit.Case, async: true

    # A file of WPT can have thousands of tests, and WPT gives some files a
    # long time limit (`META: timeout=long`).
    @moduletag timeout: 300_000

    alias Web.Test.QuickJS.WPT

    for path <- files do
      @tag for {tag, regex} <- ml_tags, path =~ regex, do: {tag, true}
      test path do
        WPT.check!(unquote(path))
      end
    end
  end
end
