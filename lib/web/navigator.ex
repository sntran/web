defmodule Web.Navigator do
  @moduledoc """
  The object `navigator` of the global object, as `Navigator` of the HTML
  Standard, with the members that a server runtime has: `user_agent/0`,
  which the Minimum Common API of WinterTC asks for, and `locks/0` of the
  Web Locks API.

  The functions have no argument for the object: the struct is the empty
  `Navigator` object.

  ## Examples

      iex> Web.Navigator.user_agent() == "web/" <> to_string(Application.spec(:web, :vsn))
      true
      iex> Web.Navigator.locks()
      %Web.LockManager{}
  """

  alias Web.Dispatcher.HTTP

  defstruct []

  @typedoc "The `Navigator` object."
  @type t :: %__MODULE__{}

  @doc """
  Gives the default `User-Agent` value of the runtime, as
  `navigator.userAgent`: the value of the header `User-Agent` that
  `Web.fetch/2` sends when the request has no such header.
  """
  @spec user_agent() :: String.t()
  def user_agent, do: HTTP.user_agent()

  @doc """
  Gives the `LockManager` object of the node, as `navigator.locks`. See
  `Web.LockManager`.
  """
  @spec locks() :: Web.LockManager.t()
  def locks, do: %Web.LockManager{}
end
