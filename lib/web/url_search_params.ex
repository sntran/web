defmodule Web.URLSearchParams do
  @moduledoc """
  The pairs of a query, as `URLSearchParams` of the URL Standard.

  The struct is a value: each function that changes the pairs returns a
  new struct. The pairs keep their sequence.

  The struct is an `Enumerable` of `{name, value}` tuples, as the iterable
  of the Standard. Thus `Enum.to_list/1` gives the pairs. The struct is also
  a `Collectable`: `Enum.into/2` adds each `{name, value}` tuple or
  `[name, value]` list at the end, with the steps of `append/3`.

      iex> params = Web.URLSearchParams.new("a=1")
      iex> Enum.into([{"b", 2}, ["a", "3"]], params) |> Web.URLSearchParams.to_string()
      "a=1&b=2&a=3"

  A name or a value becomes a string, as Web IDL converts a value to a
  `USVString`: `nil` is the JavaScript `null`, thus the text `"null"`. The
  optional value of `delete/3` and `has/3` is the exception: `nil` there is
  a value that is not given. Bytes that are not UTF-8 become U+FFFD, as the
  UTF-8 decode of the Encoding Standard gives. This conversion also occurs
  for the query string of `new/1`, before the parser reads it. Thus
  `append/3` and the parser give the same pairs: a byte `0xFF` becomes
  `%EF%BF%BD` in `to_string/1`, not `%FF`.

  The struct also has the `Access` behaviour: `params["name"]` gives the
  first value of the name, as `get/2`.
  """

  import Kernel, except: [to_string: 1]

  alias Web.Internal.Iterable
  alias Web.URL.Encoding

  defguardp form_safe?(char)
            when char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char in [?*, ?-, ?., ?_]

  # `url_query` is internal: the query of the URL that the list comes from,
  # or `nil`. Each change of the list sets it to `nil`. Thus `Web.URL`
  # knows that the list changed, also when the new list is equal to the old
  # list, and runs the "update steps" of the URL Standard.
  #
  # `pairs` has the pairs in the reverse sequence: the last pair is the head
  # of the list. Thus `append/3` adds a pair in constant time. A function
  # that needs the sequence reverses the list one time.
  defstruct pairs: [], url_query: nil

  @typedoc "A pair of a name and a value."
  @type pair :: {String.t(), String.t()}

  @typedoc "The pairs of a query. The fields are private: use the functions."
  @type t :: %__MODULE__{pairs: [pair()], url_query: String.t() | nil}

  @doc """
  Makes the pairs of a query, as the constructor `new URLSearchParams(init)`.

  The value can be one of these:

    * A query string. The parser of `application/x-www-form-urlencoded`
      reads it. A "?" at the start goes away, and an empty part between two
      "&" gives no pair.
    * A map. Each key and its value make a pair.
    * A list of pairs. A pair is a tuple or a list of two items. Raises
      `Web.TypeError` for an item that does not have two items.

  ## Examples

      iex> params = Web.URLSearchParams.new("foo=bar&foo=baz")
      iex> Web.URLSearchParams.get_all(params, "foo")
      ["bar", "baz"]

      iex> Web.URLSearchParams.new("?&a=1&&b") |> Enum.to_list()
      [{"a", "1"}, {"b", ""}]

      iex> Web.URLSearchParams.new([["a", "1"], {"b", "2"}]) |> Web.URLSearchParams.to_string()
      "a=1&b=2"

      iex> Web.URLSearchParams.new([["a"]])
      ** (Web.TypeError) Each item of the sequence must have two items, not ["a"].
  """
  @spec new(String.t() | map() | Enumerable.t() | nil) :: t()
  def new(init \\ "")

  def new(nil), do: new("")

  def new(init) do
    %__MODULE__{pairs: init |> normalize_init() |> :lists.reverse()}
  end

  @doc false
  # The query object of a URL: the parser reads the query of the URL. A "?"
  # at the start is a part of the first name, as the URL Standard specifies.
  # Only the constructor removes it.
  @spec __parse__(String.t()) :: t()
  def __parse__(query) when is_binary(query),
    do: %__MODULE__{pairs: query |> form_parse() |> :lists.reverse(), url_query: query}

  @doc """
  Adds a pair at the end, as `append(name, value)`.

  The time of a call does not grow with the number of pairs.

  ## Examples

      iex> params = Web.URLSearchParams.new()
      iex> params = Web.URLSearchParams.append(params, "foo", "1")
      iex> params = Web.URLSearchParams.append(params, "foo", "2")
      iex> Web.URLSearchParams.get_all(params, "foo")
      ["1", "2"]
  """
  @spec append(t(), String.t(), String.t()) :: t()
  def append(%__MODULE__{} = params, name, value) do
    update(params, [{usv_string(name), usv_string(value)} | params.pairs])
  end

  @doc false
  # The step of the `Collectable` for one item.
  @spec __append_pair__(t(), term()) :: t()
  def __append_pair__(%__MODULE__{} = params, item),
    do: update(params, [pair!(item) | params.pairs])

  @doc """
  Deletes each pair that has the given name, as `delete(name, value)`.
  With a value, deletes only each pair that has the name and the value. A `nil` value is the same as no
  value.

  ## Examples

      iex> params = Web.URLSearchParams.new("foo=bar&baz=qux")
      iex> params = Web.URLSearchParams.delete(params, "foo")
      iex> Web.URLSearchParams.has(params, "foo")
      false

      iex> params = Web.URLSearchParams.new("a=1&a=2&a=1")
      iex> Web.URLSearchParams.delete(params, "a", "1") |> Web.URLSearchParams.to_string()
      "a=2"
  """
  @spec delete(t(), String.t(), String.t() | nil) :: t()
  def delete(%__MODULE__{} = params, name, value \\ nil) do
    update(params, Enum.reject(params.pairs, matcher(name, value)))
  end

  @doc """
  Returns the value of the first pair with the given name, as
  `get(name)`, or `nil` when no pair has the name.

  ## Examples

      iex> params = Web.URLSearchParams.new("foo=bar&foo=baz")
      iex> Web.URLSearchParams.get(params, "foo")
      "bar"
  """
  @spec get(t(), String.t()) :: String.t() | nil
  def get(%__MODULE__{} = params, name) do
    name = usv_string(name)

    # The first pair with the name is the last pair in the reverse list.
    Enum.reduce(params.pairs, nil, fn
      {^name, value}, _found -> value
      _pair, found -> found
    end)
  end

  @doc """
  Returns the values of the pairs with the given name, as `getAll(name)`.

  ## Examples

      iex> params = Web.URLSearchParams.new("foo=bar&foo=baz")
      iex> Web.URLSearchParams.get_all(params, "foo")
      ["bar", "baz"]
  """
  @spec get_all(t(), String.t()) :: [String.t()]
  def get_all(%__MODULE__{} = params, name) do
    name = usv_string(name)

    # A reduce of the reverse list gives the values in their sequence.
    Enum.reduce(params.pairs, [], fn
      {^name, value}, values -> [value | values]
      _pair, values -> values
    end)
  end

  @doc """
  Returns `true` if a pair has the given name, as `has(name, value)`. With
  a value, returns `true` only if a pair has the name and the value. A `nil` value is the same as no
  value.

  ## Examples

      iex> params = Web.URLSearchParams.new("foo=bar")
      iex> Web.URLSearchParams.has(params, "foo")
      true
      iex> Web.URLSearchParams.has(params, "baz")
      false
      iex> Web.URLSearchParams.has(params, "foo", "bar")
      true
      iex> Web.URLSearchParams.has(params, "foo", "baz")
      false
  """
  @spec has(t(), String.t(), String.t() | nil) :: boolean()
  def has(%__MODULE__{} = params, name, value \\ nil) do
    Enum.any?(params.pairs, matcher(name, value))
  end

  @doc """
  Returns the number of pairs, as the attribute `size`.

  ## Examples

      iex> params = Web.URLSearchParams.new("a=1&b=2&a=3")
      iex> Web.URLSearchParams.size(params)
      3
  """
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{} = params), do: length(params.pairs)

  @doc """
  Sets the value of the name, as `set(name, value)`. The first pair with
  the name gets the value, and the other pairs with the name go away. With
  no pair with the name, the function adds a pair at the end.

  ## Examples

      iex> params = Web.URLSearchParams.new("foo=bar&foo=baz")
      iex> params = Web.URLSearchParams.set(params, "foo", "new")
      iex> Web.URLSearchParams.get_all(params, "foo")
      ["new"]
  """
  @spec set(t(), String.t(), String.t()) :: t()
  def set(%__MODULE__{} = params, name, value) do
    name = usv_string(name)
    value = usv_string(value)

    # The reduce reads the pairs in their sequence, and gives the new list
    # in the reverse sequence.
    {pairs, seen?} =
      Enum.reduce(to_list(params), {[], false}, fn
        {^name, _existing}, {acc, false} -> {[{name, value} | acc], true}
        {^name, _existing}, {acc, true} -> {acc, true}
        pair, {acc, seen?} -> {[pair | acc], seen?}
      end)

    update(params, if(seen?, do: pairs, else: [{name, value} | pairs]))
  end

  @doc """
  Sorts the pairs by name, as `sort()`. The sort compares the UTF-16 code
  units of the names, as JavaScript does. The pairs with the same name keep
  their sequence.

  ## Examples

      iex> params = Web.URLSearchParams.new("c=3&a=1&b=2&a=0")
      iex> Web.URLSearchParams.sort(params) |> Web.URLSearchParams.to_string()
      "a=1&a=0&b=2&c=3"

      iex> params = Web.URLSearchParams.new("\uFB03&\u{1F308}")
      iex> Web.URLSearchParams.sort(params) |> Enum.to_list()
      [{"\u{1F308}", ""}, {"\uFB03", ""}]
  """
  @spec sort(t()) :: t()
  def sort(%__MODULE__{} = params) do
    # The sort of Enum.sort_by/2 is stable: it sorts the pairs in their
    # sequence.
    sorted = params |> to_list() |> Enum.sort_by(fn {name, _value} -> code_units(name) end)
    update(params, :lists.reverse(sorted))
  end

  @doc """
  Returns the pairs as a string in the format
  `application/x-www-form-urlencoded`, as the stringifier of the Standard. ASCII letters, digits, "*", "-", ".",
  and "_" stay. A space becomes "+". Each other byte of the UTF-8 text
  becomes "%" and two hexadecimal digits.

  ## Examples

      iex> params = Web.URLSearchParams.new([{"foo", "bar"}, {"baz", "qux"}])
      iex> Web.URLSearchParams.to_string(params)
      "foo=bar&baz=qux"

      iex> params = Web.URLSearchParams.new([{"a b", "*-._~é"}])
      iex> Web.URLSearchParams.to_string(params)
      "a+b=*-._%7E%C3%A9"
  """
  @spec to_string(t()) :: String.t()
  def to_string(%__MODULE__{} = params) do
    Enum.map_join(to_list(params), "&", fn {name, value} ->
      form_encode(name) <> "=" <> form_encode(value)
    end)
  end

  @doc """
  Returns the pairs, as `entries()` of the iterable of the URL Standard:
  an enumerable of `{name, value}` tuples. The struct itself is the same
  enumerable.

  ## Examples

      iex> params = Web.URLSearchParams.new("a=1&b=2")
      iex> params |> Web.URLSearchParams.entries() |> Enum.to_list()
      [{"a", "1"}, {"b", "2"}]
  """
  @spec entries(t()) :: Enumerable.t()
  def entries(%__MODULE__{} = params), do: Stream.map(to_list(params), & &1)

  @doc """
  Returns the names of the pairs, as `keys()` of the iterable of the URL
  Standard. A name of more than one pair comes one time for each pair.

  ## Examples

      iex> params = Web.URLSearchParams.new("a=1&b=2&a=3")
      iex> params |> Web.URLSearchParams.keys() |> Enum.to_list()
      ["a", "b", "a"]
  """
  @spec keys(t()) :: Enumerable.t()
  def keys(%__MODULE__{} = params), do: Stream.map(to_list(params), &elem(&1, 0))

  @doc """
  Returns the values of the pairs, as `values()` of the iterable of the URL
  Standard.

  ## Examples

      iex> params = Web.URLSearchParams.new("a=1&b=2&a=3")
      iex> params |> Web.URLSearchParams.values() |> Enum.to_list()
      ["1", "2", "3"]
  """
  @spec values(t()) :: Enumerable.t()
  def values(%__MODULE__{} = params), do: Stream.map(to_list(params), &elem(&1, 1))

  @doc """
  Calls `callback` for each pair, as `forEach()` of the iterable of the URL
  Standard. Returns `:ok`.

  The callback gets the value, the name, and the struct, in this sequence,
  as Web IDL specifies. A callback of arity 0, 1, or 2 gets the first
  arguments, as a JavaScript function that ignores the other arguments.
  Each other callback raises `Web.TypeError`.

  ## Examples

      iex> params = Web.URLSearchParams.new("a=1&b=2")
      iex> Web.URLSearchParams.for_each(params, fn value, name -> send(self(), {name, value}) end)
      :ok
      iex> {:messages, messages} = Process.info(self(), :messages)
      iex> messages
      [{"a", "1"}, {"b", "2"}]
  """
  @spec for_each(t(), function()) :: :ok
  def for_each(%__MODULE__{} = params, callback),
    do: Iterable.for_each(to_list(params), params, callback)

  @doc false
  # The list of the pairs. Use `Enum.to_list/1`: the struct is an
  # `Enumerable` of its pairs, as the iterable of the Standard.
  @spec to_list(t()) :: [pair()]
  def to_list(%__MODULE__{} = params), do: :lists.reverse(params.pairs)

  @doc false
  def fetch(%__MODULE__{} = params, key) do
    case get(params, key) do
      nil -> :error
      value -> {:ok, value}
    end
  end

  @doc false
  def get_and_update(%__MODULE__{} = params, key, function) do
    current = get(params, key)

    case function.(current) do
      {get_value, nil} ->
        {get_value, delete(params, key)}

      {get_value, new_value} ->
        {get_value, set(params, key, new_value)}

      :pop ->
        {current, delete(params, key)}
    end
  end

  @doc false
  def pop(%__MODULE__{} = params, key) do
    current = get(params, key)
    {current, delete(params, key)}
  end

  # The conversion of Web IDL to a `USVString`: `nil` is the JavaScript
  # `null`, which becomes the text "null". A string of JavaScript has no
  # bytes that are not UTF-8: each sequence of such bytes becomes U+FFFD,
  # as the UTF-8 decode of the Encoding Standard gives.
  defp usv_string(nil), do: "null"
  defp usv_string(value), do: value |> Kernel.to_string() |> replace_invalid()

  defp replace_invalid(text),
    do: if(String.valid?(text), do: text, else: String.replace_invalid(text, "\uFFFD"))

  # A change of the list: the list is not the query of its URL now.
  defp update(params, pairs), do: %{params | pairs: pairs, url_query: nil}

  # A query string is a `USVString`: the conversion occurs before the
  # parse, as in the constructor of the Standard.
  defp normalize_init(init) when is_binary(init) do
    case replace_invalid(init) do
      "?" <> query -> form_parse(query)
      query -> form_parse(query)
    end
  end

  defp normalize_init(init), do: Enum.map(init, &pair!/1)

  # A map gives tuples. A sequence of sequences gives lists.
  defp pair!({name, value}), do: {usv_string(name), usv_string(value)}
  defp pair!([name, value]), do: {usv_string(name), usv_string(value)}

  defp pair!(item) do
    raise Web.TypeError, "Each item of the sequence must have two items, not #{inspect(item)}."
  end

  # A function that finds the pairs with the name, and with the value when
  # the value is not nil.
  defp matcher(name, nil) do
    name = usv_string(name)
    fn {key, _value} -> key == name end
  end

  defp matcher(name, value) do
    pair = {usv_string(name), usv_string(value)}
    &(&1 == pair)
  end

  # The parser of `application/x-www-form-urlencoded` in the URL Standard.
  # An empty sequence between two "&" gives no pair.
  defp form_parse(input) do
    for sequence <- :binary.split(input, "&", [:global]), sequence != "" do
      case :binary.split(sequence, "=") do
        [name, value] -> {form_decode(name), form_decode(value)}
        [name] -> {form_decode(name), ""}
      end
    end
  end

  # Each "+" becomes a space. Then the percent-decode, and the UTF-8 decode
  # without BOM: each sequence of bytes that is not valid UTF-8 becomes
  # U+FFFD. A byte order mark stays.
  defp form_decode(bytes) do
    bytes
    |> :binary.replace("+", " ", [:global])
    |> Encoding.percent_decode()
    |> replace_invalid()
  end

  # The serializer of `application/x-www-form-urlencoded`, with the
  # percent-encode set of the same name.
  defp form_encode(text) do
    for <<byte <- text>>, into: "", do: form_encode_byte(byte)
  end

  defp form_encode_byte(byte) when form_safe?(byte), do: <<byte>>
  defp form_encode_byte(?\s), do: "+"
  defp form_encode_byte(byte), do: "%" <> Base.encode16(<<byte>>)

  # The UTF-16 code units of a name, in big-endian byte order: the bytes
  # sort in the sequence of the code units. Each name is valid UTF-8: see
  # `usv_string/1` and `form_decode/1`.
  defp code_units(name), do: :unicode.characters_to_binary(name, :utf8, :utf16)
end

defimpl Enumerable, for: Web.URLSearchParams do
  # The private list of the pairs is in the reverse sequence: the count and
  # a member do not depend on the sequence.
  def count(params), do: {:ok, length(params.pairs)}

  def member?(params, value), do: {:ok, value in params.pairs}

  def reduce(params, acc, fun) do
    Enumerable.List.reduce(Web.URLSearchParams.to_list(params), acc, fun)
  end

  def slice(_params), do: {:error, __MODULE__}
end

defimpl Collectable, for: Web.URLSearchParams do
  def into(%Web.URLSearchParams{} = params) do
    {params,
     fn
       params, {:cont, item} -> Web.URLSearchParams.__append_pair__(params, item)
       params, :done -> params
       _params, :halt -> :ok
     end}
  end
end

defimpl String.Chars, for: Web.URLSearchParams do
  def to_string(params), do: Web.URLSearchParams.to_string(params)
end

defimpl Inspect, for: Web.URLSearchParams do
  # The struct with its pairs in their sequence: the private list is in the
  # reverse sequence.
  def inspect(params, opts),
    do: Inspect.Any.inspect(%{params | pairs: Web.URLSearchParams.to_list(params)}, opts)
end
