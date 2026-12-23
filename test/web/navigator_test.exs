defmodule Web.NavigatorTest do
  use ExUnit.Case, async: true

  alias Web.Dispatcher.HTTP
  alias Web.Navigator

  doctest Web.Navigator

  test "the user agent is the default value of the header User-Agent of fetch" do
    assert Navigator.user_agent() == HTTP.user_agent()
    assert Navigator.user_agent() =~ ~r{\Aweb/\d+\.\d+\.\d+\z}
  end

  # A request to a server on the Internet must not give the versions of
  # Elixir and Erlang/OTP to an attacker.
  test "the user agent does not tell the versions of Elixir and Erlang/OTP" do
    refute Navigator.user_agent() =~ System.version()
    refute Navigator.user_agent() =~ ~r{Elixir|OTP}
  end

  test "locks gives the LockManager object" do
    assert Navigator.locks() == %Web.LockManager{}
  end
end
