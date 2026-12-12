defmodule Web.Internal.Address do
  @moduledoc false

  # The address of a host: its tuple for `Web.Socket.Transport`, and its
  # text.
  #
  # `:gen_tcp.connect/4` looks up a host that is a charlist as a name, also
  # when the charlist is an IP address: `~c"127.0.0.1"` takes approximately
  # 300 µs, and the tuple `{127, 0, 0, 1}` takes 90 µs. Without the option
  # `:inet6`, it does not try an IPv6 address such as `~c"::1"`: the result
  # is `{:error, :nxdomain}`. A tuple of 8 numbers selects IPv6.
  #
  # Thus an IP address goes to the connect as a tuple: see `ip/1`.
  # `Web.Socket.Transport` looks up the addresses of a name.

  @doc """
  The IP address of a host, or `:error` for a name. An IPv6 address can
  have the brackets of a URL, such as `"[::1]"`.
  """
  @spec ip(String.t()) :: {:ok, :inet.ip_address()} | :error
  def ip("[" <> rest) do
    case String.split(rest, "]") do
      [address, ""] -> ipv6(address)
      _other -> :error
    end
  end

  def ip(host) when is_binary(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, address} -> {:ok, address}
      {:error, _reason} -> :error
    end
  end

  defp ipv6(address) do
    case :inet.parse_ipv6strict_address(String.to_charlist(address)) do
      {:ok, address} -> {:ok, address}
      {:error, _reason} -> :error
    end
  end

  @doc ~S(The host with no brackets: `"[::1]"` is `"::1"`.)
  @spec hostname(String.t()) :: String.t()
  def hostname("[" <> rest), do: String.trim_trailing(rest, "]")
  def hostname(host), do: host

  @doc """
  The text of a host and a port, with brackets for an IPv6 address. The
  host is a text, or an address tuple.
  """
  @spec format(String.t() | :inet.ip_address(), :inet.port_number()) :: String.t()
  def format(address, port) when is_tuple(address),
    do: address |> :inet.ntoa() |> List.to_string() |> format(port)

  def format(host, port) do
    if String.contains?(host, ":") and not String.starts_with?(host, "["),
      do: "[#{host}]:#{port}",
      else: "#{host}:#{port}"
  end
end
