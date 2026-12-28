defmodule Web.Test.QuickJS.Server.Pipes do
  @moduledoc false

  # The pipes of `wptserve` (`tools/wptserve/wptserve/pipes.py`): functions
  # that change a response before the server writes it. A file with `.sub.`
  # in its name gets the pipe `sub`, and the parameter `pipe` of the query
  # adds pipes, for example `pipe=status(404)|header(X-A,1)`.
  #
  # The pipes are `status(code)`, `header(name, value, append)`,
  # `trickle(delays)`, `sub(escape)`, `slice(start, end)`, and `gzip`.

  alias Web.Test.QuickJS.Server.Response
  alias Web.Test.QuickJS.Server.Substitution

  @markup [".html", ".htm", ".xht", ".xhtml", ".xml", ".svg"]

  @doc """
  Applies the pipes of a file at `path` and of the query of the request, as
  `wrap_pipeline` of `wptserve/handlers.py` does. `context` is the context of
  `Substitution.template/3` for the request.
  """
  def wrap(path, request_url, %Response{} = response, context) do
    pipes =
      if String.contains?(path, ".sub.") do
        escape = if Path.extname(path) in @markup, do: "html", else: "none"
        ["sub(#{escape})"]
      else
        []
      end

    pipes =
      case query_pipe(request_url) do
        nil -> pipes
        pipe -> pipes ++ [pipe]
      end

    case pipes do
      [] -> response
      pipes -> run(Enum.join(pipes, "|"), response, context)
    end
  end

  # The last value of the parameter `pipe`, as the `parse_qs` of
  # `wptserve/handlers.py` gives it: a pair with no value is not there, and
  # the value is UTF-8.
  defp query_pipe(url) do
    query =
      case String.split(url, "?", parts: 2) do
        [_url, query] -> query
        [_url] -> ""
      end

    query
    |> String.split("&")
    |> Enum.flat_map(fn pair ->
      case String.split(pair, "=", parts: 2) do
        [name, value] when value != "" -> [{unquote_text(name), unquote_text(value)}]
        _other -> []
      end
    end)
    |> Enum.filter(fn {name, _value} -> name == "pipe" end)
    |> List.last()
    |> case do
      {_name, value} -> value
      nil -> nil
    end
  end

  # `unquote_plus` of Python: `+` is a space, the bytes of `%XX` are UTF-8,
  # and a byte that is not UTF-8 is U+FFFD.
  defp unquote_text(text),
    do:
      text
      |> String.replace("+", " ")
      |> Substitution.percent_decode()
      |> String.replace_invalid()

  @doc "Applies the pipes of `pipe_string` to the response."
  def run(pipe_string, %Response{} = response, context) do
    pipe_string
    |> parse()
    |> Enum.reduce(response, fn {name, args}, acc -> pipe(name, args, acc, context) end)
  end

  @doc """
  The functions and their arguments of a pipe string, as `PipeTokenizer`
  reads them: `name(argument, ...)` separated by `|`. A `\\` takes the next
  character, and `\\n`, `\\r`, and `\\t` are the control characters.
  """
  def parse(string), do: name_state(string, "", [])

  defp name_state("", "", functions), do: Enum.reverse(functions)
  defp name_state("", name, functions), do: Enum.reverse([{name, []} | functions])

  defp name_state("(" <> rest, name, functions),
    do: argument_state(rest, "", [{name, []} | functions])

  defp name_state("|" <> rest, "", functions), do: name_state(rest, "", functions)

  defp name_state("|" <> rest, name, functions),
    do: name_state(rest, "", [{name, []} | functions])

  defp name_state(<<char::utf8, rest::binary>>, name, functions),
    do: name_state(rest, name <> <<char::utf8>>, functions)

  defp argument_state("", argument, functions),
    do: add_argument(functions, argument) |> Enum.reverse()

  defp argument_state("\\" <> <<char::utf8, rest::binary>>, argument, functions) do
    escaped =
      case char do
        ?n -> "\n"
        ?r -> "\r"
        ?t -> "\t"
        char -> <<char::utf8>>
      end

    argument_state(rest, argument <> escaped, functions)
  end

  defp argument_state("," <> rest, argument, functions),
    do: argument_state(rest, "", add_argument(functions, argument))

  defp argument_state(")" <> rest, argument, functions),
    do: name_state(rest, "", add_argument(functions, argument))

  defp argument_state(<<char::utf8, rest::binary>>, argument, functions),
    do: argument_state(rest, argument <> <<char::utf8>>, functions)

  defp add_argument([{name, args} | functions], argument),
    do: [{name, args ++ [argument]} | functions]

  defp pipe("status", [code], response, _context),
    do: Response.status(response, String.to_integer(code))

  defp pipe("header", [name, value], response, _context),
    do: Response.set_header(response, name, isomorphic(value))

  defp pipe("header", [name, value, append], response, _context) do
    if boolean(append),
      do: Response.append_header(response, name, isomorphic(value)),
      else: Response.set_header(response, name, isomorphic(value))
  end

  defp pipe("trickle", [delays], response, _context), do: trickle(delays, response)

  defp pipe("sub", args, response, context) do
    escape =
      case args do
        [] -> "html"
        [escape] -> escape
      end

    %{response | content: Substitution.template(resolve(response), context, escape)}
  end

  defp pipe("slice", [first | rest], response, _context) do
    content = resolve(response)
    size = byte_size(content)
    start = bound(nullable(first), size, 0)
    stop = bound(nullable(List.first(rest)), size, size)
    content = if stop > start, do: binary_part(content, start, stop - start), else: ""

    %{response | content: content}
    |> Response.set_header("Content-Length", byte_size(content))
  end

  defp pipe("gzip", [], response, _context) do
    content = :zlib.gzip(resolve(response))

    %{response | content: content}
    |> Response.set_header("Content-Encoding", "gzip")
    |> Response.set_header("Content-Length", byte_size(content))
  end

  defp pipe(name, args, _response, _context),
    do: raise(ArgumentError, "the runner has no pipe #{name}/#{length(args)}")

  # The bytes of a header value that comes from text, as `isomorphic_encode`
  # of `wptserve`: each character is one byte of ISO-8859-1.
  defp isomorphic(text) do
    case :unicode.characters_to_binary(text, :utf8, :latin1) do
      bytes when is_binary(bytes) -> bytes
      _error -> raise ArgumentError, "the value #{inspect(text)} is not ISO-8859-1"
    end
  end

  defp boolean(text) do
    case String.downcase(text) do
      value when value in ["true", "1"] -> true
      value when value in ["false", "0"] -> false
      _other -> raise ArgumentError, "#{inspect(text)} is not a boolean"
    end
  end

  defp nullable(nil), do: nil

  defp nullable(text) do
    if String.downcase(text) == "null", do: nil, else: String.to_integer(text)
  end

  # A bound of a slice of Python: a negative number counts from the end.
  defp bound(nil, _size, default), do: default
  defp bound(value, size, _default) when value < 0, do: max(size + value, 0)
  defp bound(value, size, _default), do: min(value, size)

  @doc """
  All the bytes of the content, as `resolve_content` of `wptserve`: a part
  `{:sleep, ms}` waits.
  """
  def resolve(%Response{content: content}) when is_binary(content), do: content
  def resolve(%Response{content: {:file, bytes}}), do: bytes

  def resolve(%Response{content: parts}) when is_list(parts) do
    Enum.map_join(parts, fn
      {:sleep, ms} ->
        Process.sleep(ms)
        ""

      function when is_function(function, 0) ->
        function.()

      bytes ->
        bytes
    end)
  end

  # `trickle`: the content in parts with delays. `d<seconds>` waits, a
  # number sends that number of bytes, and `r<N>` at the end repeats the N
  # items before it until all the content is sent. Items of the same kind
  # next to each other add up.
  defp trickle(delays, response) do
    case parse_delays(delays) do
      [] ->
        response

      items ->
        content = resolve(response)

        response =
          if Enum.any?(["Cache-Control", "Pragma", "Expires"], &Response.header?(response, &1)) do
            response
          else
            response
            |> Response.set_header("Cache-Control", "no-cache, no-store, must-revalidate")
            |> Response.set_header("Pragma", "no-cache")
            |> Response.set_header("Expires", "0")
          end

        {parts, _offset} = add_content(items, content, 0, false)
        %{response | content: parts}
    end
  end

  defp parse_delays(delays) do
    delays
    |> String.split(":")
    |> Enum.map(fn
      "d" <> value -> {:delay, seconds(value)}
      "r" <> value -> {:repeat, even!(String.to_integer(value))}
      value -> {:bytes, String.to_integer(value)}
    end)
    |> Enum.chunk_by(&elem(&1, 0))
    |> Enum.map(fn [{type, _value} | _rest] = items ->
      {type, items |> Enum.map(&elem(&1, 1)) |> Enum.sum()}
    end)
  end

  defp seconds(value) do
    {seconds, ""} = Float.parse(value)
    round(seconds * 1000)
  end

  defp even!(value) when rem(value, 2) == 0, do: value
  defp even!(value), do: raise(ArgumentError, "the repeat #{value} of trickle is not even")

  defp add_content(items, content, offset, repeat?) do
    last = length(items) - 1

    {parts, offset} =
      items
      |> Enum.with_index()
      |> Enum.reduce({[], offset}, fn
        {{:bytes, count}, _index}, {parts, offset} ->
          {[slice(content, offset, count) | parts], offset + count}

        {{:delay, ms}, _index}, {parts, offset} ->
          {[{:sleep, ms} | parts], offset}

        {{:repeat, count}, ^last}, {parts, offset} ->
          repeated = Enum.slice(items, -(count + 1), count)

          unless Enum.any?(repeated, &match?({:bytes, value} when value > 0, &1)),
            do: raise(ArgumentError, "the repeated part of trickle sends no byte")

          {more, offset} = repeat(repeated, content, offset)
          {Enum.reverse(more, parts), offset}

        {{:repeat, _count}, _index}, acc ->
          acc
      end)

    parts =
      if not repeat? and offset < byte_size(content),
        do: [slice(content, offset, byte_size(content)) | parts],
        else: parts

    {Enum.reverse(parts), offset}
  end

  defp repeat(items, content, offset) when offset < byte_size(content) do
    {parts, offset} = add_content(items, content, offset, true)
    {more, offset} = repeat(items, content, offset)
    {parts ++ more, offset}
  end

  defp repeat(_items, _content, offset), do: {[], offset}

  defp slice(content, offset, _count) when offset >= byte_size(content), do: ""

  defp slice(content, offset, count),
    do: binary_part(content, offset, min(count, byte_size(content) - offset))
end
