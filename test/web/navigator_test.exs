defmodule Web.NavigatorTest do
  use ExUnit.Case, async: true

  alias Web.Dispatcher.HTTP
  alias Web.Navigator

  doctest Web.Navigator

  test "the user agent is the default value of the header User-Agent of fetch" do
    assert Navigator.user_agent() == HTTP.user_agent()
    assert Navigator.user_agent() =~ ~r{\Aweb/\d+\.\d+\.\d+ \(Elixir [^;()]+; OTP \d+\)\z}
  end

  test "locks gives the LockManager object" do
    assert Navigator.locks() == %Web.LockManager{}
  end
end
