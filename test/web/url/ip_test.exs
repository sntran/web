defmodule Web.URL.IPTest do
  use ExUnit.Case, async: true

  alias Web.URL.IP

  test "split_host_and_port/1 keeps the brackets of an IPv6 address" do
    assert IP.split_host_and_port("[::1]:80") == {"[::1]", "80"}
    assert IP.split_host_and_port("[bad]:80") == {"[bad]", "80"}
    assert IP.split_host_and_port("[::1") == {"[::1", ""}
    assert IP.split_host_and_port("a.example:80/path") == {"a.example", "80"}
  end

  test "parse_host/2 gives the host of a file URL" do
    assert IP.parse_host(".", "file:") == {:ok, "."}
    assert IP.parse_host("..", "file:") == {:ok, ".."}
    assert IP.parse_host("LocalHost", "file:") == {:ok, ""}
    assert IP.parse_host("%6Cocalhost", "file:") == {:ok, ""}
    assert IP.parse_host("", "file:") == {:ok, ""}
  end

  test "parse_host/2 gives an opaque host or an IPv6 address for a scheme that is not special" do
    assert IP.parse_host("AB%41é", "custom:") == {:ok, "AB%41%C3%A9"}
    assert IP.parse_host("[0:0::1]", "custom:") == {:ok, "::1"}
    assert IP.parse_host("ab:cd", "custom:") == :error
    assert IP.parse_host("[evil.com]", "custom:") == :error
  end

  test "parse_host/2 gives a failure for text that is not UTF-8 after the percent-decode" do
    assert IP.parse_host("%FF", "http:") == :error
    assert IP.parse_host(<<0xE9::utf8, 0xFE>>, "http:") == :error
    assert IP.parse_host("%C3%A9", "http:") == {:ok, "xn--9ca"}
  end

  test "an IPv6 address has the syntax of the URL Standard" do
    assert IP.parse_host("[0:0::1]", "http:") == {:ok, "::1"}
    assert IP.parse_host("[1:0:0:2::3]", "http:") == {:ok, "1:0:0:2::3"}
    assert IP.parse_host("[1:2:3:4:5:6:7:8]", "http:") == {:ok, "1:2:3:4:5:6:7:8"}
    # A zone identifier, and a "]" that is not at the end.
    assert IP.parse_host("[fe80::1%eth0]", "http:") == :error
    assert IP.parse_host("[fe80::1%25eth0]", "http:") == :error
    assert IP.parse_host("[::1]x", "http:") == :error
  end

  test "an IPv4 number has its value also with many leading zeros" do
    zeros = String.duplicate("0", 100)

    assert IP.parse_host("0x" <> zeros <> "ffffffff", "http:") == {:ok, "255.255.255.255"}
    assert IP.parse_host("0" <> zeros <> "37777777777", "http:") == {:ok, "255.255.255.255"}
    assert IP.parse_host("4294967295", "http:") == {:ok, "255.255.255.255"}
    assert IP.parse_host("0x" <> zeros, "http:") == {:ok, "0.0.0.0"}
  end

  test "an IPv4 number of more than 2^32 - 1 is a failure, also with many digits" do
    for host <- [
          "4294967296",
          "9999999999999",
          "0x100000000",
          "040000000000",
          "1.0x" <> String.duplicate("f", 9),
          "1." <> String.duplicate("9", 11),
          "1.0" <> String.duplicate("7", 12),
          "1.2.3." <> String.duplicate("9", 2_100_000)
        ] do
      assert IP.parse_host(host, "http:") == :error, host
    end
  end
end
