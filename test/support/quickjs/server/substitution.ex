defmodule Web.Test.QuickJS.Server.Substitution do
  @moduledoc false

  # The substitution of `wptserve` (`template` in
  # `tools/wptserve/wptserve/pipes.py`): each `{{...}}` of a file of WPT is
  # an expression on the configuration of the server and on the request. The
  # server applies it to a file with `.sub.` in its name and to the pipe
  # `sub`. The bridge applies it to a helper script with `.sub.` in its name,
  # such as `/common/get-host-info.sub.js`, with the URL of the script.
  #
  # An expression is a sequence of tokens, as the scanner of `wptserve`
  # reads them:
  #
  #   * `$name:` puts the value of the expression in the variable `$name`;
  #   * `name` or `$name`, the first token: a variable, a function, or a
  #     field (`host`, `domains`, `hosts`, `ports`, `location`, `headers`,
  #     `GET`, and `url_base`);
  #   * `[key]` takes a member of the value: an integer key is an index;
  #   * `(a, b)` calls the function with the arguments.
  #
  # The functions are `uuid()`, `file_hash(algorithm, path)`, and
  # `header_or_default(name, default)`. `fs_path` gives a path of the file
  # system of the server of WPT: the runner has no such tree, thus it is an
  # error, as each unknown name is.

  @tokens [
    {:var, ~r/\A\$\w+:/},
    {:ident, ~r/\A\$?\w+/},
    {:index, ~r/\A\[[^\]]*\]/},
    {:arguments, ~r/\A\([^)]*\)/}
  ]

  @algorithms %{
    "md5" => :md5,
    "sha1" => :sha,
    "sha224" => :sha224,
    "sha256" => :sha256,
    "sha384" => :sha384,
    "sha512" => :sha512
  }

  @doc """
  Replaces each `{{...}}` of `content` with the value of its expression.
  `escape` is `"html"` (the default of `wptserve`) or `"none"`.

  `context` has these keys:

    * `:config`: a map with the fields `"host"`, `"domains"`, `"hosts"`,
      and `"ports"` of the server;
    * `:url`: the URL of the request;
    * `:headers`: the headers of the request, a list of pairs;
    * `:file`: a function that gives `{:ok, bytes}` or `:error` for a path
      from the root of WPT (for `file_hash`).

  Raises `ArgumentError` for an expression that is not correct.
  """
  def template(content, context, escape \\ "html") when is_binary(content) do
    {parts, _variables} =
      ~r/{{([^}]*)}}/
      |> Regex.split(content, include_captures: true)
      |> Enum.map_reduce(%{}, fn part, variables ->
        case Regex.run(~r/\A{{([^}]*)}}\z/, part) do
          [_part, expression] -> replace(expression, context, escape, variables)
          nil -> {part, variables}
        end
      end)

    IO.iodata_to_binary(parts)
  end

  defp replace(expression, context, escape, variables) do
    tokens = tokenize(expression, [])

    {variable, tokens} =
      case tokens do
        [{:var, name} | rest] -> {name, rest}
        _tokens -> {nil, tokens}
      end

    value =
      case tokens do
        [{:ident, name} | rest] ->
          Enum.reduce(rest, first(name, context, variables), &apply_token/2)

        other ->
          raise ArgumentError, "an expression must start with a name: #{inspect(other)}"
      end

    text = text(value)
    variables = if variable, do: Map.put(variables, variable, text), else: variables
    {escape(text, escape), variables}
  end

  # The scanner of `wptserve` stops at the first character that no token
  # matches, and keeps the tokens before it.
  defp tokenize("", tokens), do: Enum.reverse(tokens)

  defp tokenize(text, tokens) do
    Enum.find_value(@tokens, Enum.reverse(tokens), fn {type, regex} ->
      case Regex.run(regex, text) do
        [match] ->
          rest = binary_part(text, byte_size(match), byte_size(text) - byte_size(match))
          tokenize(rest, [token(type, match) | tokens])

        nil ->
          nil
      end
    end)
  end

  defp token(:var, match), do: {:var, String.trim_trailing(match, ":")}
  defp token(:ident, match), do: {:ident, match}

  defp token(:index, match) do
    key = binary_part(match, 1, byte_size(match) - 2)

    case Integer.parse(key) do
      {index, ""} -> {:index, index}
      _other -> {:index, key}
    end
  end

  defp token(:arguments, match) do
    case binary_part(match, 1, byte_size(match) - 2) do
      "" -> {:arguments, []}
      arguments -> {:arguments, Regex.split(~r/,\s*/, arguments)}
    end
  end

  defp first(name, context, variables) do
    case Map.fetch(variables, name) do
      {:ok, value} -> value
      :error -> builtin(name, context)
    end
  end

  # The names that `wptserve` gives a template, in the sequence of its
  # checks: the functions, the request, the config, and the location.
  defp builtin("uuid", _context), do: {:function, fn [] -> uuid() end}
  defp builtin("file_hash", context), do: {:function, &file_hash(&1, context)}
  defp builtin("header_or_default", context), do: {:function, &header_or_default(&1, context)}
  defp builtin("headers", context), do: {:headers, context.headers}
  defp builtin("GET", context), do: {:query, query(context.url)}

  defp builtin(name, %{config: config}) when is_map_key(config, name),
    do: Map.fetch!(config, name)

  defp builtin("location", context), do: location(context.url)
  defp builtin("url_base", _context), do: "/"
  defp builtin(name, _context), do: raise(ArgumentError, "the template has no variable #{name}")

  defp apply_token({:index, key}, {:headers, headers}) do
    case header(headers, key) do
      nil -> raise ArgumentError, "the request has no header #{key}"
      value -> value
    end
  end

  # `GET[name]` is the first value of the parameter, or "".
  defp apply_token({:index, key}, {:query, query}) do
    case List.keyfind(query, to_string(key), 0) do
      {_key, value} -> value
      nil -> ""
    end
  end

  defp apply_token({:index, key}, %{} = map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> raise ArgumentError, "no member #{inspect(key)}"
    end
  end

  defp apply_token({:index, index}, list) when is_list(list) and is_integer(index) do
    case Enum.fetch(list, index) do
      {:ok, value} -> value
      :error -> raise ArgumentError, "no index #{index}"
    end
  end

  defp apply_token({:arguments, arguments}, {:function, function}), do: function.(arguments)

  defp apply_token(token, value),
    do: raise(ArgumentError, "the token #{inspect(token)} does not apply to #{inspect(value)}")

  defp text(value) when is_integer(value), do: Integer.to_string(value)
  defp text(value) when is_binary(value), do: value
  defp text(value), do: raise(ArgumentError, "the value #{inspect(value)} is not a text")

  # `html.escape(value, quote=True)` of Python.
  defp escape(text, "html") do
    for <<byte <- text>>, into: "" do
      case byte do
        ?& -> "&amp;"
        ?< -> "&lt;"
        ?> -> "&gt;"
        ?" -> "&quot;"
        ?' -> "&#x27;"
        byte -> <<byte>>
      end
    end
  end

  defp escape(text, "none"), do: text

  # The parts of the URL of the request, as `urlsplit` of Python gives
  # them. The query has its `?` also when it is empty.
  defp location(url) do
    uri = URI.parse(url)
    port = uri.port
    hostname = String.downcase(uri.host)

    %{
      "server" => "#{uri.scheme}://#{hostname}:#{port}",
      "scheme" => uri.scheme,
      "host" => "#{hostname}:#{port}",
      "hostname" => hostname,
      "port" => port,
      "path" => uri.path || "",
      "pathname" => uri.path || "",
      "query" => "?" <> (uri.query || "")
    }
  end

  @doc """
  The parameters of the query of `url`, as `parse_qsl` of Python gives them
  with `keep_blank_values` and ISO-8859-1: a list of pairs of bytes, in their
  sequence.
  """
  def query(url) when is_binary(url) do
    case String.split(url, "?", parts: 2) do
      [_before, query] -> parse_query(query |> String.split("#") |> hd())
      [_url] -> []
    end
  end

  @doc "Parses a query string as `parse_qsl` of Python, with blank values."
  def parse_query(query) when is_binary(query) do
    for pair <- String.split(query, "&"), pair != "" do
      case String.split(pair, "=", parts: 2) do
        [name, value] -> {unquote_plus(name), unquote_plus(value)}
        [name] -> {unquote_plus(name), ""}
      end
    end
  end

  # `unquote_plus` of Python: `+` is a space, and each `%XX` is its byte.
  defp unquote_plus(text), do: percent_decode(String.replace(text, "+", " "))

  @doc """
  `unquote_to_bytes` of Python: each `%XX` is its byte. A `%` with no two
  hexadecimal digits stays.
  """
  def percent_decode(text) when is_binary(text), do: unquote_bytes(text, "")

  defp unquote_bytes(<<?%, high, low, rest::binary>>, acc)
       when high in ~c"0123456789abcdefABCDEF" and low in ~c"0123456789abcdefABCDEF",
       do: unquote_bytes(rest, <<acc::binary, String.to_integer(<<high, low>>, 16)>>)

  defp unquote_bytes(<<byte, rest::binary>>, acc), do: unquote_bytes(rest, <<acc::binary, byte>>)
  defp unquote_bytes("", acc), do: acc

  @doc """
  The value of a header of a request, as `request.headers.get` of
  `wptserve`: the name is not case-sensitive, and the values of a name that
  comes more than one time are joined with ", ". Returns `nil` for a name
  that the request does not have.
  """
  def header(headers, name) do
    name = String.downcase(to_string(name))

    case for({key, value} <- headers, String.downcase(key) == name, do: value) do
      [] -> nil
      [value] -> value
      values -> Enum.map_join(values, ", ", &String.trim/1)
    end
  end

  defp uuid do
    <<a::48, _version::4, b::12, _variant::2, c::62>> = :crypto.strong_rand_bytes(16)
    <<value::128>> = <<a::48, 4::4, b::12, 2::2, c::62>>
    hex = value |> Integer.to_string(16) |> String.pad_leading(32, "0") |> String.downcase()

    <<p1::binary-8, p2::binary-4, p3::binary-4, p4::binary-4, p5::binary-12>> = hex
    Enum.join([p1, p2, p3, p4, p5], "-")
  end

  # The hash of a file of WPT, in Base64. The path is from the root of WPT.
  defp file_hash([algorithm, path], context) do
    hash =
      case Map.fetch(@algorithms, algorithm) do
        {:ok, hash} -> hash
        :error -> raise ArgumentError, "the algorithm #{algorithm} is not supported"
      end

    case context.file.(path) do
      {:ok, bytes} -> Base.encode64(:crypto.hash(hash, bytes))
      :error -> raise ArgumentError, "no file #{path} for the hash"
    end
  end

  defp header_or_default([name, default], context),
    do: header(context.headers, name) || default
end
