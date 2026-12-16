defmodule Web.ResolverTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Web.Resolver
  alias Web.URL

  property "resolves the HTTP schemes to the HTTP dispatcher" do
    check all(path <- string(:alphanumeric)) do
      assert Resolver.resolve(URL.new("http://example.com/#{path}")) == Web.Dispatcher.HTTP
      assert Resolver.resolve(URL.new("https://example.com/#{path}")) == Web.Dispatcher.HTTP
    end
  end

  property "resolves a blob URL to the dispatcher of blob URLs" do
    check all(path <- string(:alphanumeric)) do
      assert Resolver.resolve(URL.new("blob:null/#{path}")) == Web.Dispatcher.Blob
      assert Resolver.resolve(URL.new("BLOB:#{path}")) == Web.Dispatcher.Blob
    end
  end

  # The Fetch Standard has no scheme `tcp:` and no remote of rclone: such a
  # URL goes to the steps "scheme fetch", which give a network error.
  property "resolves each other scheme to the steps scheme fetch" do
    check all(path <- string(:alphanumeric)) do
      for scheme <- ["tcp", "remote", "foo", "ws", "file"] do
        assert Resolver.resolve(URL.new("#{scheme}://localhost/#{path}")) ==
                 Web.Dispatcher.Scheme
      end

      assert Resolver.resolve(URL.new("remote:#{path}")) == Web.Dispatcher.Scheme
    end

    for url <- ["about:blank", "data:,x", "file:///etc/hosts"] do
      assert Resolver.resolve(URL.new(url)) == Web.Dispatcher.Scheme
    end
  end
end
