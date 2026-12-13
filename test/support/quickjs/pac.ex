defmodule Web.Test.QuickJS.PAC do
  @moduledoc false

  # The proxy of a file with `// META: pac=...`. WPT gives the browser a
  # proxy auto-config (PAC) file for the page of the test: the function
  # `FindProxyForURL` of the file gives the proxy of each URL, and the
  # proxy is `wptserve`. Thus a host that has no address (for example
  # `bad-port.wpt`) gets the responses of `wptserve`.
  #
  # The library has no PAC: its proxy is the setting
  # `config :web, proxy: ...`. For the time of the run of the file, the
  # bridge puts a setting that gives the same routes for the hosts of the
  # server of the run:
  #
  #   * QuickJS runs the PAC file (`test/support/wpt/quickjs/pac.js`) for
  #     each host name of the server. The hosts with the result "DIRECT"
  #     are the `no_proxy` list of the setting.
  #   * Each other host uses the proxy: the first HTTP port of the server
  #     of the run, which is a proxy as `wptserve` is (see
  #     `Web.Test.QuickJS.Server`). The PAC files of WPT name only
  #     `wptserve`. A PAC file of WPT can name the HTTPS port of
  #     `wptserve` with TLS to the proxy: the library and the server have
  #     only the HTTP proxy, thus the setting names the HTTP port.
  #   * The setting has only the kind `:http`: the `http:` and `ws:` URLs.
  #     The server has no TLS, thus a tunnel for an `https:` or `wss:` URL
  #     cannot work. The connections of the other kinds stay direct, as
  #     the runner downloads the files of WPT with `https:` URLs.
  #
  # The setting is for each process of the VM. Thus a file with
  # `META: pac` must be in a test module with `async: false`.

  alias Web.Test.QuickJS
  alias Web.Test.QuickJS.Server

  @program Path.expand("../wpt/quickjs/pac.js", __DIR__)

  @doc """
  The setting `:proxy` of the library for the text of a PAC file and the
  server of the run.
  """
  def setting(text, %Server{} = server) do
    [http: Server.origin(server), no_proxy: direct_hosts(text, Server.host_names())]
  end

  @doc """
  The hosts for which the PAC file gives "DIRECT". A name entry of a
  `no_proxy` list is also for each subdomain of the name: thus a host that
  uses the proxy and is a subdomain of a direct host is an error.
  """
  def direct_hosts(text, hosts) do
    input = JSON.encode!(%{source: text, hosts: hosts})

    case System.cmd(QuickJS.path!(), [@program, input], stderr_to_stdout: true) do
      {output, 0} ->
        direct = JSON.decode!(output)
        check_subdomains!(hosts -- direct, direct)
        direct

      {output, _status} ->
        raise ArgumentError, "the PAC file failed in QuickJS: #{output}"
    end
  end

  defp check_subdomains!(proxied, direct) do
    for host <- proxied, parent <- direct, String.ends_with?(host, "." <> parent) do
      raise ArgumentError,
            "the PAC file gives a proxy to #{host} and no proxy to #{parent}: " <>
              "a no_proxy list cannot give these routes"
    end

    :ok
  end

  @doc """
  Runs `fun` with the setting `:proxy` of the library, then puts back the
  setting from before. A `nil` setting changes nothing: the file has no
  `META: pac`.
  """
  def use(nil, fun), do: fun.()

  def use(setting, fun) do
    previous = Application.fetch_env(:web, :proxy)
    Application.put_env(:web, :proxy, setting)

    try do
      fun.()
    after
      case previous do
        {:ok, value} -> Application.put_env(:web, :proxy, value)
        :error -> Application.delete_env(:web, :proxy)
      end
    end
  end
end
