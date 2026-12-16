defmodule Web.URL.IPTest do
  use ExUnit.Case, async: true

  alias Web.URL.IP

  test "ip helpers cover invalid bracketed and non-ipv6 colon hosts" do
    assert IP.split_host_and_port("[::1") == {"[::1", ""}
    assert IP.split_host_and_port("[bad]:80") == {"[bad]:80", ""}

    refute IP.valid_host?("[bad]", "http:")
    assert IP.valid_host?(".", "file:")
    assert IP.valid_host?("..", "file:")
    assert IP.normalize_host(".", "file:") == ""
    assert IP.normalize_host("..", "file:") == ""
    assert IP.normalize_host("AB:CD:ZZ", "custom:") == "ab:cd:zz"
    assert IP.normalize_host("9999999999999", "http:") == "9999999999999"
  end

  test "an IPv4 number has its value also with many leading zeros" do
    zeros = String.duplicate("0", 100)

    assert IP.normalize_host("0x" <> zeros <> "ffffffff", "http:") == "255.255.255.255"
    assert IP.normalize_host("0" <> zeros <> "37777777777", "http:") == "255.255.255.255"
    assert IP.normalize_host("4294967295", "http:") == "255.255.255.255"
    assert IP.normalize_host("0x" <> zeros, "http:") == "0.0.0.0"
    assert IP.valid_host?("0x" <> zeros <> "ffffffff", "http:")
  end

  test "an IPv4 number of more than 2^32 - 1 is a failure, also with many digits" do
    for host <- [
          "4294967296",
          "0x100000000",
          "040000000000",
          "1.0x" <> String.duplicate("f", 9),
          "1." <> String.duplicate("9", 11),
          "1.0" <> String.duplicate("7", 12),
          "1.2.3." <> String.duplicate("9", 2_100_000)
        ] do
      refute IP.valid_host?(host, "http:"), host
    end
  end
end
