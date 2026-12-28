defmodule Web.Test.QuickJS.Server.Request do
  @moduledoc false

  # A request to the server of WPT, with the members of the request of
  # `wptserve` (`tools/wptserve/wptserve/request.py`) that the handlers use.
  # The names and the values of the headers and of the query are bytes, as
  # in `wptserve`.

  alias Web.Test.QuickJS.Server.Substitution

  defstruct [
    :method,
    :target,
    :path,
    :url,
    :protocol,
    :server,
    headers: [],
    body: ""
  ]

  @doc """
  The first value of the parameter `name` of the query, as
  `request.GET.first`. With no default, a missing parameter is an error.
  """
  def first(%__MODULE__{} = request, name) do
    case List.keyfind(query(request), name, 0) do
      {_name, value} -> value
      nil -> raise ArgumentError, "the query has no parameter #{name}"
    end
  end

  def first(%__MODULE__{} = request, name, default) do
    case List.keyfind(query(request), name, 0) do
      {_name, value} -> value
      nil -> default
    end
  end

  @doc "True when the query has the parameter `name`, as `name in request.GET`."
  def has?(%__MODULE__{} = request, name), do: List.keymember?(query(request), name, 0)

  @doc "The parameters of the query, a list of pairs of bytes."
  def query(%__MODULE__{url: url}), do: Substitution.query(url)

  @doc """
  The value of the header `name`, as `request.headers.get`: the name is not
  case-sensitive, and more than one value is joined with ", ".
  """
  def header(%__MODULE__{headers: headers}, name, default \\ nil),
    do: Substitution.header(headers, name) || default

  @doc "True when the request has the header `name`."
  def header?(%__MODULE__{} = request, name), do: header(request, name) != nil

  @doc """
  The directory of the path of the request, with a `/` at the end: the
  stash path of a handler such as `stash-take.py`.
  """
  def dir(%__MODULE__{path: path}) do
    path |> String.split("/") |> Enum.drop(-1) |> Enum.join("/") |> Kernel.<>("/")
  end
end
