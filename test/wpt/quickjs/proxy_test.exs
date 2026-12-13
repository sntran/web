defmodule Web.WPT.QuickJS.ProxyTest do
  # The proxy auto-config (PAC) file of a file of WPT (`// META: pac=...`):
  # see `Web.Test.QuickJS.PAC`. For the time of the run of such a file, the
  # bridge puts the setting `:proxy` of the library, and the server of the
  # run is the proxy. The setting applies to the application, thus the
  # module cannot run at the same time as other tests.
  #
  # `fetch/api/request/request-bad-port.any.js` also has `META: pac`: it is
  # in `Web.WPT.QuickJS.FetchTest`, which has `async: false` too.
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000
  @moduletag :capture_log

  alias Web.Test.QuickJS.PAC
  alias Web.Test.QuickJS.Server
  alias Web.Test.QuickJS.WPT

  # `websockets/resources/https-proxy.sub.pac` and
  # `common/proxy-all.sub.pac` of WPT, after the substitution.
  @https_proxy """
  function FindProxyForURL(url, host) {
    if (dnsDomainIs(host, '.wpt')) {
      return "HTTPS web-platform.test:8443";
    }
    return "DIRECT";
  }
  """
  @proxy_all """
  function FindProxyForURL(url, host) {
    return "PROXY web-platform.test:8000"
  }
  """

  # "Basic check" connects through the proxy of the PAC file, and the
  # bridge puts back the setting after the run. The socket of a URL with a
  # bad port fires its event `error` before the test adds its listener,
  # thus the test times out. Its process can stop before `WebSocket.new/2`
  # returns: the constructor gives the socket with no error (see
  # `Web.Test.QuickJS.Bridge.join_run/1`).
  test "websockets/Create-blocked-port.any.js" do
    previous = Application.fetch_env(:web, :proxy)
    run = WPT.check!("websockets/Create-blocked-port.any.js")
    assert Application.fetch_env(:web, :proxy) == previous

    assert {"PASS", _message} = run.results["Basic check"]
    assert map_size(run.results) == 84

    for {name, result} <- run.results, name != "Basic check" do
      assert {name, result} == {name, {"TIMEOUT", "Test timed out"}}
    end
  end

  describe "PAC.direct_hosts/2" do
    test "gives the hosts with the result DIRECT" do
      hosts = [
        "web-platform.test",
        "bad-port.wpt",
        "www.not-web-platform.test",
        "xwpt",
        "a.wpt.b"
      ]

      assert PAC.direct_hosts(@https_proxy, hosts) ==
               ["web-platform.test", "www.not-web-platform.test", "xwpt", "a.wpt.b"]

      assert PAC.direct_hosts(@proxy_all, hosts) == []
      assert PAC.direct_hosts(@https_proxy, []) == []
    end

    test "reads only the first entry of the result" do
      text = """
      function FindProxyForURL(url, host) {
        if (url !== "http://" + host + "/") return "DIRECT";
        return host === "a.test" ? " direct ; PROXY p:1" : "PROXY p:1; DIRECT";
      }
      """

      assert PAC.direct_hosts(text, ["a.test", "b.test"]) == ["a.test"]
    end

    test "fails for a PAC file that QuickJS cannot run" do
      text =
        ~s|function FindProxyForURL(url, host) { return isInNet(host, "10.0.0.0", "255.0.0.0") }|

      assert_raise ArgumentError, ~r/the PAC file failed in QuickJS: .*isInNet/s, fn ->
        PAC.direct_hosts(text, ["a.test"])
      end

      assert_raise ArgumentError, ~r/the PAC file failed in QuickJS/, fn ->
        PAC.direct_hosts("function (", ["a.test"])
      end
    end

    test "fails for a proxy of a subdomain of a direct host" do
      text = """
      function FindProxyForURL(url, host) {
        return dnsDomainIs(host, "www.a.test") ? "PROXY p:1" : "DIRECT";
      }
      """

      assert PAC.direct_hosts(text, ["www.b.test", "b.test"]) == ["www.b.test", "b.test"]

      assert_raise ArgumentError, ~r/a proxy to www\.a\.test and no proxy to a\.test/, fn ->
        PAC.direct_hosts(text, ["a.test", "www.a.test"])
      end
    end
  end

  describe "PAC.setting/2" do
    test "sends the http: and ws: URLs of the other hosts to the server of the run" do
      server = Server.start(read: &Map.fetch(%{"document.txt" => "A document\n"}, &1))
      on_exit(fn -> Server.stop(server) end)

      setting = PAC.setting(@https_proxy, server)
      assert setting == [http: Server.origin(server), no_proxy: Server.host_names()]
      assert PAC.setting(@proxy_all, server) == [http: Server.origin(server), no_proxy: []]

      response =
        PAC.use(setting, fn ->
          Web.await(Web.fetch("http://bad-port.wpt:30303/document.txt"))
        end)

      assert response.status == 200
      assert Web.await(Web.Response.text(response)) == "A document\n"
    end
  end

  describe "PAC.use/2" do
    test "puts the setting for the time of the function, then the setting from before" do
      previous = Application.fetch_env(:web, :proxy)
      on_exit(fn -> restore(previous) end)

      Application.put_env(:web, :proxy, :system)

      assert PAC.use([http: "http://p:1"], fn -> Application.get_env(:web, :proxy) end) ==
               [http: "http://p:1"]

      assert Application.fetch_env(:web, :proxy) == {:ok, :system}

      Application.delete_env(:web, :proxy)

      assert_raise RuntimeError, fn ->
        PAC.use([http: "http://p:1"], fn -> raise "stop" end)
      end

      assert Application.fetch_env(:web, :proxy) == :error

      Application.put_env(:web, :proxy, nil)
      assert PAC.use(nil, fn -> Application.fetch_env(:web, :proxy) end) == {:ok, nil}
    end
  end

  defp restore({:ok, value}), do: Application.put_env(:web, :proxy, value)
  defp restore(:error), do: Application.delete_env(:web, :proxy)
end
