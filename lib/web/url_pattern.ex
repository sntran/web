defmodule Web.URLPattern do
  @moduledoc """
  An implementation of `URLPattern` of the WHATWG URL Pattern Standard.

  `new/2` and `new/3` compile a pattern string, or a map of the patterns
  of the components (a `URLPatternInit`). `test/3` and `exec/3` match a URL
  with the pattern, and `exec/3` gives the groups of each component.

  ## Pattern syntax

    * `:name` is a named group. It matches up to the next separator of the
      component: "/" in the pathname, and "." in the hostname.
    * `:name(regexp)` is a named group with a regular expression.
    * `(regexp)` is a group with a regular expression and a number as its
      name: `"0"`, `"1"`, and so on.
    * `*` is a group that matches all characters. Its name is a number.
    * `?` (optional), `+` (one or more), and `*` (zero or more) after a
      group are modifiers.
    * `{...}` groups text without a capture, for example `{/prefix}?`.

  The regular expressions have the syntax of ECMAScript with the flag `v`.
  With this flag, the characters `( ) [ ] { } / - \\ |` in a class need a
  `\\`: write `[^\\/]+`, not `[^/]+`.

  The pattern string of each component (for example `pattern.pathname`) is
  the canonical text that the Standard specifies: `/foo/(.*)` becomes
  `/foo/*`, and `{/bar}` becomes `/bar`.

  An error of a pattern raises `Web.TypeError`, as the Standard specifies.
  The message tells the component, the group, the place (the character,
  from 1), and the reason:

      iex> Web.URLPattern.new(%{pathname: "/books/:id([^/]+)"})
      ** (Web.TypeError) The regular expression "[^/]+" of the group "id" in the pathname pattern "/books/:id([^/]+)" is not valid at character 3: a "/" in a class needs a "\\" before it.

  A pattern can be a module attribute, and a value that a macro puts in
  code (`Macro.escape/1`). The code makes the pattern from the pattern
  string of each component the first time, and then gives the same
  pattern with no copy:

      @hello URLPattern.new(%{pathname: "/hello/:name"})

      def fetch(request, _event) do
        case URLPattern.exec(@hello, Request.url(request)) do
          nil -> Response.new("Not Found", status: 404)
          match -> Response.json(%{hello: match.pathname.groups["name"]})
        end
      end

  ## The time of a match

  A match costs time that is linear in the length of the input. The
  regular expressions match with a Pike VM (a Thompson NFA that keeps the
  groups), not with backtracking: a pattern such as `"/:name.:ext"` or
  `"/((?:a+)+)"` cannot use the processor for a long time, also with an
  input from an attacker. The groups are the groups of ECMAScript.

  A regular expression with a backreference (`\\1` or `\\k<name>`), a
  lookahead, a lookbehind, or a string of more or less than one character
  in a class (`[\\q{ab}]`) needs backtracking. A quantifier with a large
  count, such as `(?:a{100}){100}`, also needs backtracking.

  A match has a limit of steps: the setting
  `config :web, url_pattern_match_limit: steps`, 1,000,000 by default. A match
  that needs more steps raises `Web.RangeError`. Thus `test/3` and `exec/3`
  never give a wrong result. The limit is for a pattern from a person that you
  do not trust:

    * With backtracking, 1,000,000 steps need approximately 20 ms.
    * With no backtracking, a step is one state of the pattern at one character
      of the input. `"/:a.:b"` needs approximately 11 steps for each
      character, and a pattern with 500 quantifiers can need 1,000. The time
      of 1,000,000 steps is from 50 ms to 1 second: a larger pattern needs more
      time for a step. An input can always use 32 steps for each of its bytes,
      also when this is more than the limit: a long input is no error for a
      usual pattern.

  ## Examples

      iex> pattern = Web.URLPattern.new(%{pathname: "/users/:id"})
      iex> Web.URLPattern.test(pattern, "https://example.com/users/42")
      true

      iex> pattern = Web.URLPattern.new(%{pathname: "/users/:id"})
      iex> result = Web.URLPattern.exec(pattern, "https://example.com/users/42")
      iex> result[:pathname][:groups]
      %{"id" => "42"}

      iex> Web.URLPattern.new(%{pathname: "/foo/(.*)"}).pathname
      "/foo/*"
  """

  alias Web.URL
  alias Web.URLPattern.{Cache, Canonical, Compiler, ConstructorString, Init}

  @components [:protocol, :username, :password, :hostname, :port, :pathname, :search, :hash]

  @default_options %{delimiter: "", prefix: "", ignore_case: false}
  @hostname_options %{delimiter: ".", prefix: "", ignore_case: false}
  @pathname_options %{delimiter: "/", prefix: "/", ignore_case: false}

  defstruct protocol: "*",
            username: "*",
            password: "*",
            hostname: "*",
            port: "*",
            pathname: "*",
            search: "*",
            hash: "*",
            # The component of the Standard for each component name: the
            # regular expression, the group name list, and the part list. A
            # component with the pattern string "*" is not in this map: see
            # `compile/4`.
            compiled: %{},
            ignore_case: false

  @typedoc """
  The result of one component, as `URLPatternComponentResult`: the input
  of the component, and the value of each group.
  """
  @type component_result :: %{
          input: String.t(),
          groups: %{optional(String.t()) => String.t() | nil}
        }

  @typedoc """
  The result of `exec/3`, as `URLPatternResult`: the inputs, and the result
  of each component.
  """
  @type result :: %{
          protocol: component_result(),
          username: component_result(),
          password: component_result(),
          hostname: component_result(),
          port: component_result(),
          pathname: component_result(),
          search: component_result(),
          hash: component_result(),
          inputs: list()
        }

  @typedoc """
  A pattern. The fields from `protocol` to `hash` are the attributes of the
  Standard: the pattern string of each component. The fields `compiled`
  and `ignore_case` are private.
  """
  @type t :: %__MODULE__{
          protocol: String.t(),
          username: String.t(),
          password: String.t(),
          hostname: String.t(),
          port: String.t(),
          pathname: String.t(),
          search: String.t(),
          hash: String.t(),
          compiled: map(),
          ignore_case: boolean()
        }

  # ---------------------------------------------------------------------------
  # new/3
  # ---------------------------------------------------------------------------

  @doc """
  Compiles a URL pattern: the constructor of `URLPattern`.

  The Standard has two forms of the constructor: `new(input, options)` and
  `new(input, base_url, options)`.

  `input` can be:

    * a pattern string (the constructor string of the Standard), for
      example `"https://example.com/:path"`. A relative pattern string
      needs a base URL.
    * a map of the patterns of the components (a `URLPatternInit`), for
      example `%{pathname: "/users/:id", hostname: "example.com"}`. The key
      `:base_url` gives the base URL. A component that is not in the map
      matches all values, or comes from the base URL.

  `base_url` is the base URL of a pattern string. `options` is a map, the
  dictionary `URLPatternOptions`:

    * `:ignore_case` - `true` for a match that ignores the case. The
      default is `false`.

  Raises `Web.TypeError` when the pattern is not valid, when a relative
  pattern string has no base URL, when a map has a base URL in the
  argument `base_url`, and when a string is not valid UTF-8.

  ## Examples

      iex> p = Web.URLPattern.new("https://example.com/*")
      iex> Web.URLPattern.test(p, "https://example.com/page")
      true

      iex> p = Web.URLPattern.new("/books/:id", "https://example.com")
      iex> {p.hostname, p.pathname}
      {"example.com", "/books/:id"}

      iex> p = Web.URLPattern.new("/Books/:id", "https://example.com", %{ignore_case: true})
      iex> Web.URLPattern.test(p, "https://example.com/books/7")
      true

      iex> p = Web.URLPattern.new(%{pathname: "/foo/:bar"})
      iex> result = Web.URLPattern.exec(p, %{pathname: "/foo/baz"})
      iex> result[:pathname][:groups]
      %{"bar" => "baz"}

      iex> Web.URLPattern.new("/foo")
      ** (Web.TypeError) A relative pattern string needs a base URL.
  """
  @spec new(String.t() | map(), String.t() | map()) :: t()
  def new(input \\ %{}, options \\ %{})

  def new(input, base_url) when is_binary(base_url), do: new(input, base_url, %{})
  def new(input, options) when is_map(options), do: construct(input, nil, options)

  @doc """
  Compiles a URL pattern from a pattern string and its base URL. See
  `new/2`.
  """
  @spec new(String.t() | map(), String.t(), map()) :: t()
  def new(input, base_url, options) when is_binary(base_url) and is_map(options),
    do: construct(input, base_url, options)

  @doc false
  # The code of a pattern in a module attribute, or in a value that a macro
  # puts in code. The compiled regular expressions of `:re` have a
  # reference on Erlang/OTP 28 and later, and the code cannot keep a
  # reference. Thus the code makes the pattern again from the pattern
  # string of each component. These strings are processed: the code
  # compiles them with no second processing, which can change them (a
  # pattern `{http}` with the port 80 keeps its port, but the protocol
  # `http` would clear it). The pattern strings that the Standard generates
  # give the same parts again. See "Escaping values with references" in
  # `Macro.escape/2`.
  def __escape__(%__MODULE__{} = pattern) do
    components = Map.new(@components, &{&1, Map.fetch!(pattern, &1)})

    quote do
      Web.URLPattern.__load__(unquote(Macro.escape(components)), unquote(pattern.ignore_case))
    end
  end

  @doc false
  # The pattern of `__escape__/1`. A module attribute is in the code of
  # each function that uses it, thus this function runs at each call. The
  # pattern is compiled one time, and stays in `:persistent_term`: a read
  # does not copy it. The number of the patterns is the number of the
  # module attributes, which is small.
  @spec __load__(map(), boolean()) :: t()
  def __load__(components, ignore_case) when is_map(components) and is_boolean(ignore_case) do
    key = {__MODULE__, components, ignore_case}

    case :persistent_term.get(key, nil) do
      nil ->
        :persistent_term.put(key, compile_components(components, ignore_case))
        :persistent_term.get(key)

      pattern ->
        pattern
    end
  end

  # The compiled patterns are in a cache: a pattern of a route is compiled
  # one time.
  defp construct(input, base_url, options) when is_binary(input) or is_map(input) do
    ignore_case = Map.get(options, :ignore_case, false) == true
    key = {input, base_url, ignore_case}

    case Cache.get(key) do
      {:ok, pattern} ->
        pattern

      :miss ->
        pattern = create(input, base_url, ignore_case)
        Cache.put(key, pattern)
        pattern
    end
  end

  # "Create a URL pattern".
  defp create(input, base_url, ignore_case) do
    wildcards = Map.new(@components, &{&1, "*"})

    processed =
      Map.merge(wildcards, input |> create_init(base_url) |> Init.process(:pattern, %{}))

    default_port = Canonical.default_port(processed.protocol)

    processed =
      if default_port != nil and processed.port == Integer.to_string(default_port),
        do: %{processed | port: ""},
        else: processed

    compile_components(processed, ignore_case)
  end

  # The steps of "create a URL pattern" after the processed init: the
  # component of each pattern string.
  defp compile_components(processed, ignore_case) do
    protocol = compile(processed.protocol, &Canonical.protocol/1, @default_options, :protocol)

    hostname =
      if ipv6_pattern?(processed.hostname),
        do: compile(processed.hostname, &Canonical.ipv6_hostname/1, @hostname_options, :hostname),
        else: compile(processed.hostname, &Canonical.hostname/1, @hostname_options, :hostname)

    # Only the pathname, the search, and the hash ignore the case.
    options = %{@default_options | ignore_case: ignore_case}
    path_options = %{@pathname_options | ignore_case: ignore_case}

    pathname =
      if special_protocol?(protocol),
        do: compile(processed.pathname, &Canonical.pathname/1, path_options, :pathname),
        else: compile(processed.pathname, &Canonical.opaque_pathname/1, options, :pathname)

    components = %{
      protocol: protocol,
      username: compile(processed.username, &Canonical.userinfo/1, @default_options, :username),
      password: compile(processed.password, &Canonical.userinfo/1, @default_options, :password),
      hostname: hostname,
      port: compile(processed.port, &Canonical.port/1, @default_options, :port),
      pathname: pathname,
      search: compile(processed.search, &Canonical.search/1, options, :search),
      hash: compile(processed.hash, &Canonical.hash/1, options, :hash)
    }

    compiled = Map.reject(components, fn {_key, component} -> component == nil end)

    struct(
      %__MODULE__{compiled: compiled, ignore_case: ignore_case},
      Map.new(compiled, fn {key, component} -> {key, component.pattern} end)
    )
  end

  # Most components of most patterns are "*". Such a component matches each
  # input, and its only group is "0" with all the input: it needs no regular
  # expression. Its result is `nil`, and the fields of the struct have "*" as
  # their default. The regular expression of the Standard is `^(.*)$`, and
  # `.` does not match a line terminator. But the value of a component of a
  # URL has no line terminator: the URL parser removes it or encodes it.
  defp compile("*", _encode, _options, _component), do: nil

  defp compile(pattern, encode, options, component),
    do: Compiler.compile(pattern, encode, options, component)

  defp create_init(input, base_url) when is_binary(input) do
    if not String.valid?(input),
      do: raise(Web.TypeError, "The pattern string is not valid UTF-8.")

    init = ConstructorString.parse(input)

    cond do
      base_url != nil -> Map.put(init, :base_url, base_url)
      Map.has_key?(init, :protocol) -> init
      true -> raise Web.TypeError, "A relative pattern string needs a base URL."
    end
  end

  defp create_init(input, nil), do: Init.normalize(input)

  defp create_init(_input, _base_url),
    do: raise(Web.TypeError, "A URLPatternInit has its base URL in the key :base_url.")

  # "Hostname pattern is an IPv6 address".
  defp ipv6_pattern?(<<?[, _rest::binary>>), do: true
  defp ipv6_pattern?(<<char, ?[, _rest::binary>>) when char in [?{, ?\\], do: true
  defp ipv6_pattern?(_input), do: false

  # "Protocol component matches a special scheme".
  defp special_protocol?(nil), do: true

  defp special_protocol?(protocol),
    do: Enum.any?(~w(ftp file http https ws wss), &(Compiler.match(protocol, &1) != nil))

  # ---------------------------------------------------------------------------
  # Attributes
  # ---------------------------------------------------------------------------

  @doc """
  Returns `true` when a component of the pattern has a group with a
  regular expression: the attribute `hasRegExpGroups`.

  ## Examples

      iex> Web.URLPattern.has_reg_exp_groups?(Web.URLPattern.new(%{pathname: "/:id(\\\\d+)"}))
      true

      iex> Web.URLPattern.has_reg_exp_groups?(Web.URLPattern.new(%{pathname: "/:id"}))
      false
  """
  @spec has_reg_exp_groups?(t()) :: boolean()
  def has_reg_exp_groups?(%__MODULE__{compiled: compiled}),
    do: Enum.any?(compiled, fn {_name, component} -> component.has_regexp_groups end)

  # ---------------------------------------------------------------------------
  # test/3 and exec/3
  # ---------------------------------------------------------------------------

  @doc """
  Returns `true` when the input matches the pattern.

  The input is a URL string, a `Web.URL`, or a map of the components (a
  `URLPatternInit`). A relative URL string needs `base_url`.

  ## Examples

      iex> p = Web.URLPattern.new(%{pathname: "/foo/:bar"})
      iex> Web.URLPattern.test(p, %{pathname: "/foo/baz"})
      true

      iex> p = Web.URLPattern.new(%{pathname: "/foo/:bar"})
      iex> Web.URLPattern.test(p, %{pathname: "/other"})
      false
  """
  @spec test(t(), String.t() | map() | URL.t(), String.t() | nil) :: boolean()
  def test(%__MODULE__{} = pattern, input \\ %{}, base_url \\ nil),
    do: exec(pattern, input, base_url) != nil

  @doc """
  Matches the input with the pattern: the method `exec`.

  Returns `nil` when the input does not match. Otherwise returns a map with
  the key `:inputs` (the input, and the base URL when it is given) and a
  key for each component: `%{input: String.t(), groups: map()}`. A group
  that does not take part in the match has the value `nil`.

  The input is a URL string, a `Web.URL`, a `Web.Request`, or a map of the
  components (a `URLPatternInit`). A relative URL string needs `base_url`.
  An input that is not valid does not match, also an input with a string
  that is not valid UTF-8. Raises `Web.TypeError` when the input is a map
  and `base_url` is given.

  The match of a `Web.Request` uses its URL, and does not read its body.

  ## Examples

      iex> p = Web.URLPattern.new(%{pathname: "/u/:id"})
      iex> Web.URLPattern.exec(p, "https://x.com/u/7")[:pathname][:groups]
      %{"id" => "7"}

      iex> p = Web.URLPattern.new(%{pathname: "/u/:id"})
      iex> Web.URLPattern.exec(p, "/u/7", "https://x.com")[:inputs]
      ["/u/7", "https://x.com"]
  """
  @spec exec(t(), String.t() | map() | URL.t(), String.t() | nil) :: result() | nil
  def exec(%__MODULE__{} = pattern, input \\ %{}, base_url \\ nil) do
    case match_input(input, base_url) do
      {:ok, values, inputs} -> match_components(pattern, values, inputs)
      :error -> nil
    end
  end

  # The steps of "match" that give the value of each component.
  defp match_input(%Web.Request{url: url}, base_url), do: match_input(url, base_url)
  defp match_input(%URL{} = url, _base_url), do: {:ok, url_values(url), [URL.href(url)]}

  defp match_input(input, nil) when is_binary(input) do
    case URL.parse(input) do
      %URL{} = url -> {:ok, url_values(url), [input]}
      nil -> :error
    end
  end

  defp match_input(input, base_url) when is_binary(input) and is_binary(base_url) do
    with %URL{} = base <- URL.parse(base_url),
         %URL{} = url <- URL.parse(input, base) do
      {:ok, url_values(url), [input, base_url]}
    else
      nil -> :error
    end
  end

  defp match_input(input, nil) when is_map(input) and not is_struct(input) do
    defaults = Map.new(@components, fn key -> {key, ""} end)
    {:ok, input |> Init.normalize() |> Init.process(:url, defaults), [input]}
  rescue
    Web.TypeError -> :error
  end

  defp match_input(input, base_url) when is_map(input) and is_binary(base_url),
    do: raise(Web.TypeError, "A URLPatternInit has its base URL in the key :base_url.")

  defp match_input(_input, _base_url), do: :error

  defp url_values(%URL{} = url) do
    %{
      protocol: Init.scheme(url),
      username: url.username,
      password: url.password,
      hostname: URL.hostname(url),
      port: url.port,
      pathname: URL.pathname(url),
      search: Init.query(url),
      hash: Init.fragment(url)
    }
  end

  defp match_components(pattern, values, inputs) do
    Enum.reduce_while(@components, %{inputs: inputs}, fn key, result ->
      input = Map.fetch!(values, key)

      case match_component(pattern.compiled, key, input) do
        nil -> {:halt, nil}
        groups -> {:cont, Map.put(result, key, %{input: input, groups: groups})}
      end
    end)
  end

  defp match_component(compiled, key, input) do
    case compiled do
      %{^key => component} -> Compiler.match(component, input)
      _any_input -> %{"0" => input}
    end
  end
end
