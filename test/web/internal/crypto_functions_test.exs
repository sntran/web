defmodule Web.Internal.Crypto.FunctionsTest do
  # The probe of the functions of `:crypto` that Crypto 5.11 (Erlang/OTP
  # 29.2) adds for ML-DSA: see `Web.Internal.Crypto.MLDSA.functions/0`.
  # The tags of `test/test_helper.exs` come from the same probe. Thus this
  # test compares the probe with a different source: the version of
  # `:crypto`, and the algorithms of `:crypto.supports/0`. It runs on each
  # node.
  use ExUnit.Case, async: true

  alias Web.Internal.Crypto.MLDSA

  test "the probe finds the two functions only with ML-DSA and Crypto 5.11 or later" do
    version =
      :crypto
      |> Application.spec(:vsn)
      |> to_string()
      |> String.split(".")
      |> Enum.map(&String.to_integer/1)

    ml_dsa? = :mldsa44 in Keyword.get(:crypto.supports(), :public_keys, [])

    # A later maintenance version of Crypto 5.10 or earlier can get the two
    # functions. Then the probe is correct, and this test must get that
    # version.
    expected = ml_dsa? and version >= [5, 11]

    assert MLDSA.functions() == %{seed: expected, context: expected}
  end
end
