defmodule Web.Headers do
  @moduledoc """
  A list of the headers of a request or a response, as `Headers` of the
  Fetch Standard.

  A header name is not case-sensitive, and each function that gives a name
  gives it in lower case. A name can have more than one value.

  The header list keeps the case of the first name that `new/1`, `append/3`,
  or `set/3` gets, as the Fetch Standard specifies. Only a request on
  HTTP/1.1 shows it: `Web.fetch/2` with `headers: %{"X-Name" => "1"}` sends
  `X-Name: 1`. HTTP/2 permits only names in lower case. A `Web.Headers` in
  the option `:headers` is an iterable: it gives its names in lower case,
  and the request sends them so.

  Each function validates its input as the Fetch Standard specifies:

    * A name or a value becomes a string, as Web IDL converts a value to a
      `ByteString`: `nil` is the JavaScript `null`, thus the text `"null"`,
      and a number is its text.
    * A header name must be an HTTP token. A name that is not a token raises
      `Web.TypeError`.
    * A header value has its leading and trailing HTTP whitespace removed.
      A value that contains a NUL, CR, or LF character raises
      `Web.TypeError`.

  ## The guard

  The field `guard` is the headers guard of the Fetch Standard: `"none"` or
  `"immutable"`. The headers of `Web.Response.error/0`, of
  `Web.Response.redirect/2`, and of a response of `Web.fetch/2` have the
  guard `"immutable"`: `append/3`, `set/3`, and `delete/2` raise
  `Web.TypeError` for them. `new/1` always gives the guard `"none"`, thus
  `Web.Headers.new(response.headers)` is a copy that you can change.

  A server runtime has no guard for the forbidden header names, as Node.js
  and Deno. Thus this library does not have the guards `"request"`,
  `"request-no-cors"`, and `"response"`. But `Web.fetch/2` refuses some
  fields that change the framing or the connection of a request, as the
  `fetch` of Node.js does: `Transfer-Encoding`, `Keep-Alive`, `Upgrade`,
  `Expect`, a `Connection` that is not `close` or `keep-alive`, and a
  `Content-Length` that is not the length of the body. The fetch then
  rejects with `Web.TypeError`, and makes no connection. See "The header
  fields" in `Web.fetch/2`.

  ## Elixir protocols

  The library adds these protocols to the Standard:

    * `Enumerable` - the pairs of `entries/1`, as `{name, value}` tuples;
    * `Collectable` - `Enum.into/2` appends each `{name, value}` tuple or
      `[name, value]` list with the steps of `append/3`: the other values of
      the name stay;
    * `Access` - `headers[name]` is `get/2`, and `put_in/2` is `set/3`;
    * `Inspect` - the values of `authorization`, `cookie`, `set-cookie`,
      and `proxy-authorization` show as `"[REDACTED]"`. The message of an
      error for a value of these fields that is not valid also shows
      `"[REDACTED]"`. The values of `location`, `content-location`, and
      `referer` are URLs: `"[REDACTED]"` shows in the place of the
      password of each URL, and the user name stays. A relative URL, for
      example `//user:secret@example.com/`, also shows no password. The
      getters give the values as they are.

  ## Examples

      iex> headers = Web.Headers.new(%{"Accept" => "text/html"})
      iex> headers["accept"]
      "text/html"
      iex> put_in(headers["x-id"], 7) |> Enum.to_list()
      [{"accept", "text/html"}, {"x-id", "7"}]
      iex> Enum.into([{"Accept", "*/*"}, {"x-id", 7}], headers) |> Enum.to_list()
      [{"accept", "text/html, */*"}, {"x-id", "7"}]
      iex> inspect(Web.Headers.new([{"Authorization", "Bearer abc"}]))
      ~s(#Web.Headers<[{"authorization", "[REDACTED]"}]>)
      iex> inspect(Web.Headers.new([{"Location", "https://user:secret@example.com/"}]))
      ~s(#Web.Headers<[{"location", "https://user:[REDACTED]@example.com/"}]>)

      iex> headers = Web.Response.error().headers
      iex> headers.guard
      "immutable"
      iex> Web.Headers.append(headers, "x-name", "value")
      ** (Web.TypeError) The headers are immutable.
      iex> Web.Headers.new(headers) |> Web.Headers.append("x-name", "value") |> Web.Headers.get("x-name")
      "value"
  """

  @behaviour Access

  alias Web.Internal.Ascii
  alias Web.Internal.Iterable
  alias Web.Internal.Secret

  @set_cookie "set-cookie"

  # The field `data` has the values of each name in the reverse sequence:
  # the last value is the head of the list. Thus `append/3` adds a value in
  # constant time, and each read reverses the list of the name.
  #
  # The field `names` has the name in the case of its first `append/3` or
  # `set/3`, for each name that is not in lower case.
  defstruct data: %{}, names: %{}, guard: "none"

  @typedoc "A header name, in lower case."
  @type header_name :: String.t()
  @typedoc "A header value."
  @type header_value :: String.t()
  @typedoc "The headers. The fields `data` and `names` are private."
  @type t :: %__MODULE__{
          data: %{header_name() => [header_value()]},
          names: %{header_name() => String.t()},
          guard: String.t()
        }

  @doc """
  Makes headers, as the constructor `new Headers(init)` of the Fetch
  Standard. The argument is a `Web.Headers`, a map, or an enumerable of
  pairs, for example a list or a `Web.URLSearchParams`. A pair is a tuple
  or a list of two items.

  Raises `Web.TypeError` for a different argument, for an item that does
  not have two items, and for a name or a value that is not valid.

  The new struct has the guard `"none"`, as the `Headers` constructor of the
  Fetch Standard specifies: a copy of immutable headers can change.

  ## Examples

      iex> Web.Headers.new([{"a", "1"}, ["b", 2], {"A", "3"}]) |> Enum.to_list()
      [{"a", "1, 3"}, {"b", "2"}]
  """
  @spec new(t() | Enumerable.t()) :: t()
  def new(headers \\ %{})
  # `HeadersInit` has no `Headers` object: Web IDL reads the object as an
  # iterable, whose names are in lower case.
  def new(%__MODULE__{} = headers), do: %{headers | names: %{}, guard: "none"}

  # The steps "fill" of the Fetch Standard append each pair in its
  # sequence. Each value goes to the head of the list of its name, as
  # `append/3`: the cost is linear also for many pairs of one name.
  def new(headers) do
    if not enumerable?(headers) do
      raise Web.TypeError,
            "Headers must be a Web.Headers struct, a map, or an enumerable of pairs, " <>
              "got: #{Secret.shown(headers)}"
    end

    Enum.reduce(headers, %__MODULE__{}, fn item, headers ->
      {name, value} = pair!(item)
      {lower_name, name} = names!(name)
      add(headers, lower_name, name, normalize_value(lower_name, value))
    end)
  end

  @doc false
  # A copy of the header list, with the names in their case and with the
  # guard "none", for the constructor of `Web.Request` with an input request.
  @spec __copy__(t()) :: t()
  def __copy__(%__MODULE__{} = headers), do: %{headers | guard: "none"}

  # The protocol has an implementation for each function, but only a function
  # of arity 2 is an enumerable, for example the result of `Stream.unfold/2`.
  defp enumerable?(value) when is_function(value), do: is_function(value, 2)
  defp enumerable?(value), do: Enumerable.impl_for(value) != nil

  # A map gives tuples. A sequence of sequences gives lists.
  defp pair!({_name, _value} = pair), do: pair
  defp pair!([name, value]), do: {name, value}

  defp pair!(item) do
    raise Web.TypeError,
          "Each header must be a pair of a name and a value, got: #{Secret.shown(item)}"
  end

  @doc false
  # The step of the `Collectable` for one item.
  @spec __append_pair__(t(), term()) :: t()
  def __append_pair__(%__MODULE__{} = headers, item) do
    {name, value} = pair!(item)
    append(headers, name, value)
  end

  @doc false
  # The headers of a response from the HTTP client. The client gives each
  # name in lower case, and it refuses a response with a name or a value
  # that is not valid, for example a value with a NUL byte. Thus the names
  # and the values need no second check.
  #
  # The cost is linear in the number of field lines, also for many lines of
  # one name: see `new/1`.
  @spec __network__([{String.t(), String.t()}]) :: t()
  def __network__(list) when is_list(list) do
    %__MODULE__{
      data: Enum.reduce(list, %{}, fn {name, value}, data -> prepend(data, name, value) end)
    }
  end

  # A value goes to the head of the list of its name: the list is in the
  # reverse sequence. See the field `data`.
  defp prepend(data, name, value) do
    case data do
      %{^name => values} -> %{data | name => [value | values]}
      %{} -> Map.put(data, name, [value])
    end
  end

  # The step "append" of a header list: the name of the first field stays.
  defp add(%__MODULE__{data: data} = headers, lower_name, name, value) do
    case data do
      %{^lower_name => values} ->
        %{headers | data: %{data | lower_name => [value | values]}}

      %{} ->
        put_name(%{headers | data: Map.put(data, lower_name, [value])}, lower_name, name)
    end
  end

  defp put_name(headers, name, name), do: headers

  defp put_name(headers, lower_name, name),
    do: %{headers | names: Map.put(headers.names, lower_name, name)}

  # The values of a name in their sequence.
  defp in_sequence(values), do: :lists.reverse(values)

  @doc false
  # The headers with the guard "immutable", for a response of the Fetch
  # Standard that the code must not change.
  @spec __immutable__(t()) :: t()
  def __immutable__(%__MODULE__{} = headers), do: %{headers | guard: "immutable"}

  @doc false
  # `has/2` for a name of this library, which is in lower case.
  @spec __has_lower__(t(), String.t()) :: boolean()
  def __has_lower__(%__MODULE__{data: data}, lower_name), do: Map.has_key?(data, lower_name)

  @doc false
  # `get/2` for a name in lower case, which can also be a name that is not
  # valid, for example from the header `Vary` of a server.
  @spec __get_lower__(t(), String.t()) :: String.t() | nil
  def __get_lower__(%__MODULE__{data: data}, lower_name) do
    case data do
      %{^lower_name => values} -> join_values(in_sequence(values))
      %{} -> nil
    end
  end

  @doc false
  # The steps "if the header list does not contain name, then append (name,
  # value)", for a name and a value of this library. The name has the case
  # that the Standard gives it.
  @spec __put_new__(t(), String.t(), String.t()) :: t()
  def __put_new__(%__MODULE__{data: data} = headers, name, value) do
    lower_name = Ascii.downcase(name)

    if Map.has_key?(data, lower_name),
      do: headers,
      else: add(headers, lower_name, name, value)
  end

  @doc """
  Adds a value to a header name, as `append(name, value)` of the Fetch
  Standard. The other values of the name stay. Returns the new headers.

  Raises `Web.TypeError` for headers with the guard `"immutable"`.

  The time of a call does not grow with the number of values of the name.
  """
  @spec append(t(), term(), term()) :: t()
  def append(%__MODULE__{} = headers, name, value) do
    {lower_name, name} = names!(name)
    value = normalize_value(lower_name, value)
    :ok = check_guard!(headers)
    add(headers, lower_name, name, value)
  end

  @doc """
  Removes each value of a header name, as `delete(name)` of the Fetch
  Standard. Returns the new headers.

  Raises `Web.TypeError` for headers with the guard `"immutable"`.
  """
  @spec delete(t(), term()) :: t()
  def delete(%__MODULE__{data: data, names: names} = headers, name) do
    lower_name = normalize_name(name)
    :ok = check_guard!(headers)
    %{headers | data: Map.delete(data, lower_name), names: Map.delete(names, lower_name)}
  end

  @doc """
  Returns the values of a header name as one string, joined with `", "`,
  as `get(name)` of the Fetch Standard. Returns `nil` (null) when the headers
  do not have the name.

  ## Examples

      iex> headers = Web.Headers.new([{"accept", "text/html"}, {"Accept", "*/*"}])
      iex> {Web.Headers.get(headers, "ACCEPT"), Web.Headers.get(headers, "x-missing")}
      {"text/html, */*", nil}
  """
  @spec get(t(), term()) :: String.t() | nil
  def get(%__MODULE__{data: data}, name) do
    normalized_name = normalize_name(name)

    case Map.get(data, normalized_name) do
      nil -> nil
      values -> join_values(in_sequence(values))
    end
  end

  @doc """
  Returns the values of the header `set-cookie` as a list, as
  `getSetCookie()` of the Fetch Standard. The values are not joined.

  ## Examples

      iex> headers = Web.Headers.new([{"set-cookie", "a=1"}, {"set-cookie", "b=2"}])
      iex> {Web.Headers.get_set_cookie(headers), Web.Headers.get(headers, "set-cookie")}
      {["a=1", "b=2"], "a=1, b=2"}
  """
  @spec get_set_cookie(t()) :: [String.t()]
  def get_set_cookie(%__MODULE__{data: data}) do
    data |> Map.get(@set_cookie, []) |> in_sequence()
  end

  @doc """
  Returns `true` if the headers have the name, as `has(name)` of the Fetch
  Standard.
  """
  @spec has(t(), term()) :: boolean()
  def has(%__MODULE__{data: data}, name) do
    Map.has_key?(data, normalize_name(name))
  end

  @doc """
  Sets the value of a header name, as `set(name, value)` of the Fetch
  Standard. The value replaces each other value of the name. Returns the
  new headers.

  Raises `Web.TypeError` for headers with the guard `"immutable"`.
  """
  @spec set(t(), term(), term()) :: t()
  def set(%__MODULE__{data: data} = headers, name, value) do
    {lower_name, name} = names!(name)
    value = normalize_value(lower_name, value)
    :ok = check_guard!(headers)

    # The step "set" of a header list keeps the name of the first field.
    if Map.has_key?(data, lower_name),
      do: %{headers | data: %{data | lower_name => [value]}},
      else: add(headers, lower_name, name, value)
  end

  # The steps of `append`, `delete`, and `set` of the Fetch Standard: the
  # name and the value are validated first, then the guard "immutable"
  # throws a `TypeError`.
  defp check_guard!(%__MODULE__{guard: "immutable"}) do
    raise Web.TypeError, "The headers are immutable."
  end

  defp check_guard!(_headers), do: :ok

  @doc false
  # The header list with one tuple for each value, and no join of the
  # values. The names are in lower case. See `__fields__/2`.
  @spec to_list(t()) :: [{String.t(), String.t()}]
  def to_list(%__MODULE__{data: data}) do
    data
    |> Enum.sort_by(fn {name, _values} -> name end)
    |> Enum.flat_map(fn {name, values} ->
      values |> in_sequence() |> Enum.map(fn value -> {name, value} end)
    end)
  end

  @doc false
  # The header fields on the network, from the fields of `to_list/1`, which
  # the HTTP client checked. The names have the case of the header list. The
  # values of a name go in one field, as in the browsers and in the "get"
  # of the Fetch Standard: RFC 9110 (section 5.3) gives the two forms the
  # same meaning. The values of `Cookie` have "; " between them (RFC 9113,
  # section 8.2.3), and each `Set-Cookie` is a field of its own.
  @spec __fields__(t(), [{String.t(), String.t()}]) :: [{String.t(), String.t()}]
  def __fields__(%__MODULE__{names: names}, fields), do: fields(fields, names)

  defp fields([{name, _value}, {name, _next} | _rest] = fields, names)
       when name != "set-cookie" do
    {same, rest} = Enum.split_while(fields, &(elem(&1, 0) == name))
    separator = if name == "cookie", do: "; ", else: ", "
    value = Enum.map_join(same, separator, &elem(&1, 1))
    [{Map.get(names, name, name), value} | fields(rest, names)]
  end

  defp fields([{name, value} | rest], names),
    do: [{Map.get(names, name, name), value} | fields(rest, names)]

  defp fields([], _names), do: []

  @doc """
  Returns the headers as an enumerable of `{name, value}` tuples, as
  `entries()` of the iterable of the Fetch Standard. The Standard gives
  `[name, value]` arrays.

  The steps "sort and combine" of the Standard make the pairs: the names
  are in lower case and in their sort sequence. The values of a name are
  joined with `", "`, but each value of `set-cookie` is a pair of its own.

  ## Examples

      iex> headers = Web.Headers.new([{"B", "2"}, {"a", "1"}, {"b", "3"}])
      iex> headers |> Web.Headers.entries() |> Enum.to_list()
      [{"a", "1"}, {"b", "2, 3"}]
  """
  @spec entries(t()) :: Enumerable.t()
  def entries(%__MODULE__{} = headers) do
    headers
    |> normalized_entries()
    |> Stream.map(& &1)
  end

  @doc """
  Returns the names of the pairs of `entries/1`, as `keys()` of the
  iterable of the Fetch Standard.
  """
  @spec keys(t()) :: Enumerable.t()
  def keys(%__MODULE__{} = headers) do
    headers
    |> normalized_entries()
    |> Stream.map(&elem(&1, 0))
  end

  @doc """
  Returns the values of the pairs of `entries/1`, as `values()` of the
  iterable of the Fetch Standard.
  """
  @spec values(t()) :: Enumerable.t()
  def values(%__MODULE__{} = headers) do
    headers
    |> normalized_entries()
    |> Stream.map(&elem(&1, 1))
  end

  @doc """
  Calls `callback` for each pair of `entries/1`, as `forEach()` of the
  iterable of the Fetch Standard. Returns `:ok`.

  The callback gets the value, the name, and the headers, in this
  sequence, as Web IDL specifies. A callback of arity 0, 1, or 2 gets the
  first arguments, as a JavaScript function that ignores the other
  arguments. Each other callback raises `Web.TypeError`.

  ## Examples

      iex> headers = Web.Headers.new([{"b", "2"}, {"A", "1"}])
      iex> Web.Headers.for_each(headers, fn value, name -> send(self(), {name, value}) end)
      :ok
      iex> {:messages, messages} = Process.info(self(), :messages)
      iex> messages
      [{"a", "1"}, {"b", "2"}]
  """
  @spec for_each(t(), function()) :: :ok
  def for_each(%__MODULE__{} = headers, callback) do
    headers |> normalized_entries() |> Iterable.for_each(headers, callback)
  end

  @impl Access
  def fetch(%__MODULE__{} = headers, key) do
    if has(headers, key) do
      {:ok, get(headers, key)}
    else
      :error
    end
  end

  @impl Access
  def get_and_update(%__MODULE__{} = headers, key, fun) do
    current = get(headers, key)

    case fun.(current) do
      {get_value, new_value} -> {get_value, set(headers, key, new_value)}
      :pop -> {current, delete(headers, key)}
    end
  end

  @impl Access
  def pop(%__MODULE__{} = headers, key) do
    {get(headers, key), delete(headers, key)}
  end

  @doc false
  @spec enumerable_entries(t()) :: [{String.t(), String.t()}]
  def enumerable_entries(%__MODULE__{} = headers) do
    normalized_entries(headers)
  end

  # The steps "sort and combine" of the Fetch Standard: the names in their
  # sequence, each value of `set-cookie` as a pair of its own, and the values
  # of each other name joined.
  defp normalized_entries(%__MODULE__{data: data}) do
    data
    |> Enum.sort_by(fn {name, _values} -> name end)
    |> Enum.flat_map(fn
      {@set_cookie, values} -> values |> in_sequence() |> Enum.map(&{@set_cookie, &1})
      {name, values} -> [{name, join_values(in_sequence(values))}]
    end)
  end

  defp join_values([value]), do: value
  defp join_values(values), do: Enum.join(values, ", ")

  @doc false
  # Returns `true` if `value` is an HTTP token (RFC 9110).
  @spec token?(term()) :: boolean()
  def token?(value), do: Ascii.token?(value)

  # A header name is an HTTP token. The map keeps it in lower case. Web IDL
  # converts a name to a `ByteString`: `nil` is the JavaScript `null`, thus
  # the text "null", and a number is its text.
  defp names!(name) do
    text = name_text(name)
    {lower_name(text), text}
  end

  defp normalize_name(name), do: name |> name_text() |> lower_name()

  defp name_text(name) when is_binary(name), do: name
  defp name_text(nil), do: "null"
  defp name_text(name) when is_atom(name) or is_number(name), do: to_string(name)
  defp name_text(name), do: raise(Web.TypeError, "Invalid header name: #{inspect(name)}")

  defp lower_name(text) do
    case Ascii.downcase_token(text) do
      :error -> raise Web.TypeError, "Invalid header name: #{inspect(text)}"
      lower_name -> lower_name
    end
  end

  @http_whitespace [?\t, ?\n, ?\r, ?\s]

  # The message of an error shows no value of a field with credentials
  # (`Authorization`, `Proxy-Authorization`, `Cookie`, and `Set-Cookie`):
  # see `Web.Internal.Secret`.
  defp normalize_value(name, value) when is_binary(value) do
    value = value |> trim_leading_whitespace() |> trim_trailing_whitespace()

    if forbidden_value_byte?(value) do
      raise Web.TypeError, "Invalid header value: #{Secret.field_value(name, value)}"
    else
      value
    end
  end

  defp normalize_value(_name, nil), do: "null"

  defp normalize_value(name, value) when is_number(value) or is_atom(value) do
    normalize_value(name, to_string(value))
  end

  defp normalize_value(name, value) do
    raise Web.TypeError, "Invalid header value: #{Secret.field_value(name, value)}"
  end

  # One search of the binary, with no function call for each byte.
  defp forbidden_value_byte?(value), do: :binary.match(value, [<<0>>, "\r", "\n"]) != :nomatch

  defp trim_leading_whitespace(<<byte, rest::binary>>) when byte in @http_whitespace,
    do: trim_leading_whitespace(rest)

  defp trim_leading_whitespace(value), do: value

  defp trim_trailing_whitespace(value) do
    size = byte_size(value)

    if size > 0 and :binary.last(value) in @http_whitespace do
      value |> binary_part(0, size - 1) |> trim_trailing_whitespace()
    else
      value
    end
  end
end

defimpl Enumerable, for: Web.Headers do
  def count(%Web.Headers{} = headers), do: {:ok, length(Web.Headers.enumerable_entries(headers))}

  def member?(%Web.Headers{} = headers, entry) do
    {:ok, entry in Web.Headers.enumerable_entries(headers)}
  end

  def slice(_headers), do: {:error, __MODULE__}

  def reduce(%Web.Headers{} = headers, acc, fun) do
    Enumerable.List.reduce(Web.Headers.enumerable_entries(headers), acc, fun)
  end
end

defimpl Collectable, for: Web.Headers do
  def into(%Web.Headers{} = headers) do
    {headers,
     fn
       headers, {:cont, item} -> Web.Headers.__append_pair__(headers, item)
       headers, :done -> headers
       _headers, :halt -> :ok
     end}
  end
end

defimpl Inspect, for: Web.Headers do
  import Inspect.Algebra

  @redacted_names MapSet.new(["authorization", "cookie", "set-cookie", "proxy-authorization"])

  # Each value of `location`, `content-location`, and `referer` is a URL:
  # `Web.Internal.Secret.term/1` puts the fixed text in the place of its
  # password before the values are joined. The values of the struct do not
  # change.
  def inspect(%Web.Headers{data: data} = headers, opts) do
    data = Map.new(data, &Web.Internal.Secret.term/1)

    entries =
      %{headers | data: data}
      |> Web.Headers.enumerable_entries()
      |> Enum.map(fn {name, value} ->
        if MapSet.member?(@redacted_names, name) do
          {name, "[REDACTED]"}
        else
          {name, value}
        end
      end)

    concat(["#Web.Headers<", to_doc(entries, opts), ">"])
  end
end
