defmodule Web.URL.Parser do
  @moduledoc false

  defguardp alpha?(char) when char in ?A..?Z or char in ?a..?z
  defguardp upper?(char) when char in ?A..?Z

  alias Web.Internal.Ascii
  alias Web.URL.{Encoding, IP, URIParser}

  @spec parse(String.t(), String.t() | map() | nil) :: {:ok, map()} | {:error, String.t()}
  def parse(input, base \\ nil) when is_binary(input) do
    source =
      input
      |> Encoding.trim_c0_whitespace()
      |> Encoding.strip_tab_newline()

    with {:ok, base} <- parse_base(base) do
      do_parse(source, base)
    end
  end

  # The URL Standard parses the text of the base first: a base that is not
  # a valid URL is a failure. Thus the steps below get the serialization
  # of a valid URL, for example "http://a.example/" for the base
  # " HTTP://A.example".
  defp parse_base(base) when is_binary(base) do
    case Web.URL.parse(base) do
      nil -> {:error, "Invalid base URL"}
      url -> {:ok, url}
    end
  end

  defp parse_base(base), do: {:ok, base}

  @spec parse!(String.t(), String.t() | map() | nil) :: map()
  def parse!(input, base \\ nil) do
    case parse(input, base) do
      {:ok, fields} -> fields
      {:error, reason} -> raise Web.TypeError, reason
    end
  end

  @spec special_scheme?(String.t()) :: boolean()
  def special_scheme?(scheme) do
    scheme
    |> to_string()
    |> String.trim_trailing(":")
    |> Ascii.downcase()
    |> special_name?()
  end

  defp special_name?(name), do: name in ["file", "ftp", "http", "https", "ws", "wss"]

  defp do_parse("", base) when base != nil, do: build_relative("", base)
  defp do_parse("", _base), do: {:error, "Invalid URL"}

  defp do_parse(source, base) do
    case split_scheme(source) do
      {:ok, scheme, rest} -> build_absolute(source, scheme, rest, base)
      :error when base != nil -> build_relative(source, base)
      :error -> {:error, "Invalid URL: relative URL without a base"}
    end
  end

  # The scheme is in lower case from here: the parser examines the input
  # with the lower-case scheme. Before, an input such as "HTTP://host" lost
  # its host, because a prefix "http:" was not found in it.
  defp build_absolute(_source, scheme, rest, base) do
    source = scheme <> ":" <> rest
    normalized = normalize_for_scheme(source, scheme)
    authority_present? = authority_present_in_input?(normalized)
    normalized_rest = String.replace_prefix(normalized, scheme <> ":", "")

    build_absolute_for_scheme(rest, scheme, base, normalized, normalized_rest, authority_present?)
  end

  defp build_relative(source, base) do
    base_href = href_from_base(base)

    case split_scheme(base_href) do
      {:ok, "file", _rest} ->
        build_file_relative(source, base_href)

      {:ok, scheme, _rest} ->
        build_relative_for_scheme(source, base_href, scheme)

      :error ->
        {:error, "Invalid base URL"}
    end
  end

  # An input with a special scheme, and a base. When the base has the same
  # scheme, the URL Standard reads the rest of the input as a URL relative
  # to the base: the file state for "file", and the special relative or
  # authority state for each other special scheme. Thus the rest goes to
  # the steps of an input with no scheme, which read it as a reference
  # with no scheme: a second scheme in it is a part of the path. For
  # example, "http:https://evil.example/" with the base
  # "http://good.example/dir/" gives
  # "http://good.example/dir/https://evil.example/".
  defp build_special_relative(rest, scheme, base) do
    base_href = href_from_base(base)

    case split_scheme(base_href) do
      {:ok, ^scheme, _rest} -> build_relative(rest, base_href)
      _other -> build_special_relative_fallback(rest, scheme)
    end
  end

  defp build_non_special_hierarchical(source, scheme) do
    {:ok, _scheme, rest} = split_scheme(source)
    after_slashes = binary_part(rest, 2, byte_size(rest) - 2)

    case after_slashes do
      <<char::utf8, _::binary>> when char in [?/, ??, ?#] ->
        build_empty_authority_fields(after_slashes, scheme)

      "" ->
        build_empty_authority_fields("", scheme)

      _ ->
        source |> URIParser.parse() |> build_fields(scheme, true, source)
    end
  end

  defp build_empty_authority_fields(path_and_tail, scheme) do
    {pathname, search, fragment, search_present?, hash_present?} =
      split_opaque_path(path_and_tail)

    protocol = normalize_protocol(scheme)
    normalized_search = normalize_search_value(search, protocol)
    normalized_fragment = normalize_fragment_value(fragment)

    {:ok,
     %{
       protocol: protocol,
       username: "",
       password: "",
       hostname: "",
       port: "",
       pathname: normalize_path("", protocol, pathname),
       search: normalized_search,
       fragment: normalized_fragment,
       search_params: Web.URLSearchParams.__parse__(normalized_search || ""),
       hash: hash_value(normalized_fragment),
       authority_present?: true,
       search_present?: search_present?,
       hash_present?: hash_present?
     }}
  end

  defp build_fields(%URI{} = uri, scheme, authority_present?, source) do
    context = build_field_context(uri, scheme, authority_present?, source)

    case resolve_field_hostname(context) do
      {:ok, hostname, normalize_default?} ->
        build_standard_uri_fields(context, hostname, normalize_default?)

      :error ->
        {:error, "Invalid URL host"}
    end
  end

  defp build_opaque_fields(source, scheme) do
    {:ok, _scheme, rest} = split_scheme(source)
    {pathname, search, fragment, search_present?, hash_present?} = split_opaque_path(rest)
    protocol = normalize_protocol(scheme)
    normalized_search = normalize_search_value(search, protocol)
    normalized_fragment = normalize_fragment_value(fragment)
    normalized_pathname = normalize_opaque_path(pathname, normalized_search, normalized_fragment)

    {:ok,
     %{
       protocol: protocol,
       username: "",
       password: "",
       hostname: "",
       port: "",
       pathname: normalized_pathname,
       search: normalized_search,
       fragment: normalized_fragment,
       search_params: Web.URLSearchParams.__parse__(normalized_search || ""),
       hash: hash_value(normalized_fragment),
       authority_present?: false,
       search_present?: search_present?,
       hash_present?: hash_present?
     }}
  end

  defp split_scheme(input), do: split_scheme(input, [], true)

  defp split_scheme("", _acc, _at_start), do: :error

  defp split_scheme(":" <> rest, acc, false) when acc != [] do
    {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp split_scheme(<<?/, _rest::binary>>, _acc, _at_start), do: :error
  defp split_scheme(<<??, _rest::binary>>, _acc, _at_start), do: :error
  defp split_scheme(<<?#, _rest::binary>>, _acc, _at_start), do: :error
  defp split_scheme(<<"\\", _rest::binary>>, _acc, _at_start), do: :error

  # A scheme is ASCII, thus the function examines bytes. A byte of a
  # character that is not ASCII is not a scheme character.
  defp split_scheme(<<char, rest::binary>>, acc, at_start) do
    if scheme_char?(char, at_start) do
      split_scheme(rest, [lower(char) | acc], false)
    else
      :error
    end
  end

  defp lower(char) when upper?(char), do: char + 32
  defp lower(char), do: char

  defp scheme_char?(char, true), do: alpha?(char)

  defp scheme_char?(char, false) do
    alpha?(char) or (char >= ?0 and char <= ?9) or char in [?+, ?-, ?.]
  end

  defp normalize_for_scheme(source, scheme) do
    Encoding.normalize_special_path_separators(source, special_scheme?(scheme))
  end

  defp normalize_opaque_path(pathname, search, fragment) do
    normalized = percent_encode_opaque_path(pathname)

    trimmed = String.trim_trailing(normalized, " ")
    spaces = byte_size(normalized) - byte_size(trimmed)

    if spaces > 0 and (search != nil or fragment != nil) do
      trimmed <> String.duplicate(" ", spaces - 1) <> "%20"
    else
      trimmed
    end
  end

  defp valid_special_authority?(""), do: true

  defp valid_special_authority?(authority) do
    host_port = authority |> String.split("@") |> List.last()

    cond do
      String.contains?(host_port, ["[", "]"]) ->
        bracketed_host_port?(host_port)

      length(:binary.matches(host_port, ":")) > 1 ->
        false

      String.contains?(host_port, ":") ->
        [_host, port] = String.split(host_port, ":", parts: 2)
        port_text?(port)

      true ->
        true
    end
  end

  defp split_opaque_path(rest) do
    do_split_opaque_path(rest, :path, [], [], [], false, false)
  end

  defp do_split_opaque_path(
         "",
         _state,
         path_acc,
         query_acc,
         fragment_acc,
         search_present?,
         hash_present?
       ) do
    {
      path_acc |> Enum.reverse() |> IO.iodata_to_binary(),
      if(search_present?, do: query_acc |> Enum.reverse() |> IO.iodata_to_binary(), else: nil),
      if(hash_present?, do: fragment_acc |> Enum.reverse() |> IO.iodata_to_binary(), else: nil),
      search_present?,
      hash_present?
    }
  end

  defp do_split_opaque_path(
         "?" <> rest,
         :path,
         path_acc,
         query_acc,
         fragment_acc,
         _search_present?,
         hash_present?
       ) do
    do_split_opaque_path(rest, :query, path_acc, query_acc, fragment_acc, true, hash_present?)
  end

  defp do_split_opaque_path(
         "#" <> rest,
         state,
         path_acc,
         query_acc,
         fragment_acc,
         search_present?,
         _hash_present?
       )
       when state in [:path, :query] do
    do_split_opaque_path(
      rest,
      :fragment,
      path_acc,
      query_acc,
      fragment_acc,
      search_present?,
      true
    )
  end

  defp do_split_opaque_path(
         <<char::utf8, rest::binary>>,
         :path,
         path_acc,
         query_acc,
         fragment_acc,
         search_present?,
         hash_present?
       ) do
    do_split_opaque_path(
      rest,
      :path,
      [<<char::utf8>> | path_acc],
      query_acc,
      fragment_acc,
      search_present?,
      hash_present?
    )
  end

  defp do_split_opaque_path(
         <<char::utf8, rest::binary>>,
         :query,
         path_acc,
         query_acc,
         fragment_acc,
         search_present?,
         hash_present?
       ) do
    do_split_opaque_path(
      rest,
      :query,
      path_acc,
      [<<char::utf8>> | query_acc],
      fragment_acc,
      search_present?,
      hash_present?
    )
  end

  defp do_split_opaque_path(
         <<char::utf8, rest::binary>>,
         :fragment,
         path_acc,
         query_acc,
         fragment_acc,
         search_present?,
         hash_present?
       ) do
    do_split_opaque_path(
      rest,
      :fragment,
      path_acc,
      query_acc,
      [<<char::utf8>> | fragment_acc],
      search_present?,
      hash_present?
    )
  end

  # `input` starts with a scheme.
  defp authority_present_in_input?(input) do
    {:ok, _scheme, rest} = split_scheme(input)
    String.starts_with?(rest, "//")
  end

  defp search_present_in_input?(input) do
    input
    |> String.split("#", parts: 2)
    |> hd()
    |> String.contains?("?")
  end

  defp hash_present_in_input?(input), do: String.contains?(input, "#")

  defp opaque_base_reference?(base_href) do
    {:ok, _scheme, rest} = split_scheme(base_href)
    not String.starts_with?(rest, "/") and not String.starts_with?(rest, "//")
  end

  defp build_opaque_fragment_reference(source, base_href) do
    with {:ok, base_fields} <- parse(base_href) do
      fragment = source |> String.trim_leading("#") |> normalize_fragment_value()

      {:ok,
       %{
         base_fields
         | fragment: fragment,
           hash: hash_value(fragment),
           hash_present?: true
       }}
    end
  end

  defp extract_port(%URI{} = uri, protocol, normalize_default?) do
    if explicit_port?(uri) do
      extract_explicit_port(uri.port, protocol, normalize_default?)
    else
      {:ok, ""}
    end
  end

  defp extract_explicit_port(port, _protocol, _normalize_default?) when port > 65_535, do: :error

  defp extract_explicit_port(port, protocol, normalize_default?) do
    port = Integer.to_string(port)
    {:ok, if(normalize_default?, do: normalize_default_port(port, protocol), else: port)}
  end

  defp build_relative_with_base_scheme(source, base_href, scheme) do
    normalized_base = normalize_for_scheme(base_href, scheme)
    normalized_source = normalize_for_scheme(source, scheme)
    base_uri = URIParser.parse(normalized_base)

    reference = normalized_source |> literal_dot_segments() |> URIParser.parse_reference()
    merged = URI.merge(base_uri, reference)

    authority_present? =
      authority_present_in_input?(normalized_base) or
        not is_nil(merged.host) or not is_nil(merged.authority)

    merged
    |> build_fields(scheme, authority_present?, URI.to_string(merged))
  end

  # URI.merge removes only the dot segments "." and "..". In the URL
  # Standard, "%2e" is also a dot in a path segment, thus each dot segment
  # of the reference path changes to "." or ".." first. For example,
  # "b/%2e/../c" with the base "http://h/a/" gives "http://h/a/c".
  defp literal_dot_segments(reference) do
    {path, tail} =
      case :binary.match(reference, ["?", "#"]) do
        :nomatch ->
          {reference, ""}

        {at, _length} ->
          {binary_part(reference, 0, at), binary_part(reference, at, byte_size(reference) - at)}
      end

    path
    |> String.split("/")
    |> Enum.map_join("/", &literal_dot_segment/1)
    |> Kernel.<>(tail)
  end

  defp literal_dot_segment(segment) do
    case dot_segment_type(segment) do
      :single -> "."
      :double -> ".."
      :none -> segment
    end
  end

  defp build_file_drive_reference(source, base_host) do
    normalized_source = Encoding.normalize_special_path_separators(source, true)
    path_source = String.trim_leading(normalized_source, "/")
    {pathname, search, fragment, search_present?, hash_present?} = split_opaque_path(path_source)
    normalized_search = normalize_search_value(search, "file:")
    normalized_fragment = normalize_fragment_value(fragment)

    hostname =
      if String.starts_with?(normalized_source, "//") do
        ""
      else
        base_host
      end

    {:ok,
     %{
       protocol: "file:",
       username: "",
       password: "",
       hostname: hostname,
       port: "",
       pathname: normalize_path(hostname, "file:", pathname),
       search: normalized_search,
       fragment: normalized_fragment,
       search_params: Web.URLSearchParams.__parse__(normalized_search || ""),
       hash: hash_value(normalized_fragment),
       authority_present?: true,
       search_present?: search_present?,
       hash_present?: hash_present?
     }}
  end

  defp file_windows_drive_reference?(source) do
    source
    |> Encoding.normalize_special_path_separators(true)
    |> String.trim_leading("/")
    |> starts_with_windows_drive_letter?()
  end

  # A letter, ":" or "|", then the end or one of "/", "\\", "?", "#".
  defp starts_with_windows_drive_letter?(<<letter, mark, rest::binary>>)
       when alpha?(letter) and mark in [?:, ?|] do
    case rest do
      <<>> -> true
      <<char, _rest::binary>> -> char in [?/, ?\\, ??, ?#]
    end
  end

  defp starts_with_windows_drive_letter?(_value), do: false

  # The host of a file base URL. The base is the serialization of a valid
  # URL, thus its host is valid.
  defp base_file_host(base_href) do
    host = authority_host(URIParser.parse(base_href).authority || "", "file:")
    {:ok, hostname} = IP.parse_host(host, "file:")
    hostname
  end

  defp search_from_uri(%URI{} = uri, source, protocol) do
    if search_present_in_input?(source) do
      normalize_search_value(uri.query || "", protocol)
    else
      nil
    end
  end

  defp fragment_from_uri(%URI{} = uri, source) do
    if hash_present_in_input?(source), do: normalize_fragment_value(uri.fragment || ""), else: nil
  end

  defp normalize_search_value(nil, _protocol), do: nil

  defp normalize_search_value(search, protocol) do
    Encoding.encode_query_component(search, special_scheme?(protocol))
  end

  defp normalize_fragment_value(nil), do: nil
  defp normalize_fragment_value(fragment), do: Encoding.encode_fragment_component(fragment)

  defp build_absolute_for_scheme(
         rest,
         "file",
         base,
         normalized,
         normalized_rest,
         authority_present?
       ) do
    base = file_base(base)

    cond do
      file_windows_drive_reference?(rest) and
          (is_nil(base) or String.starts_with?(normalized_rest, "//")) ->
        build_file_drive_reference(rest, "")

      not is_nil(base) and not String.starts_with?(rest, "//") ->
        build_relative(rest, base)

      # With no file base, the file state goes to the path state, with the
      # empty host. Thus "file:..//b" gives the same URL as "file:///..//b".
      not String.starts_with?(normalized_rest, "/") ->
        parse("file:///" <> normalized_rest)

      true ->
        parse_and_build_fields(normalized, "file", authority_present?)
    end
  end

  defp build_absolute_for_scheme(
         rest,
         scheme,
         base,
         normalized,
         normalized_rest,
         authority_present?
       ) do
    if special_scheme?(scheme) do
      build_special_absolute(rest, scheme, base, normalized, normalized_rest, authority_present?)
    else
      build_non_special_absolute(rest, normalized, scheme)
    end
  end

  # The file state of the URL Standard uses the base only when the base is
  # a file URL. With a base of a different scheme, the parse of a file URL
  # is the same as with no base. For example, "file:.//b" with the base
  # "file:///x/y" gives "file:///x//b", and with the base "http://h/x" it
  # gives "file:////b".
  defp file_base(nil), do: nil

  defp file_base(base) do
    case split_scheme(href_from_base(base)) do
      {:ok, "file", _rest} -> base
      _other -> nil
    end
  end

  defp build_special_absolute(rest, scheme, base, normalized, normalized_rest, authority_present?) do
    cond do
      not is_nil(base) and not String.starts_with?(rest, "//") ->
        build_special_relative(rest, scheme, base)

      special_authority_repair_needed?(normalized_rest) ->
        build_repaired_special_source(scheme, normalized_rest)

      true ->
        parse_and_build_fields(normalized, scheme, authority_present?)
    end
  end

  defp build_non_special_absolute(rest, normalized, scheme) do
    cond do
      String.starts_with?(rest, "//") ->
        build_non_special_hierarchical(normalized, scheme)

      String.starts_with?(rest, "/") ->
        parse_and_build_fields(normalized, scheme, false)

      true ->
        build_opaque_fields(normalized, scheme)
    end
  end

  # A reference that starts with two slashes has a host: the file slash
  # state goes to the file host state, and the base gives nothing to it.
  defp build_file_relative(source, base_href) do
    normalized_source = normalize_for_scheme(source, "file")

    cond do
      String.starts_with?(normalized_source, "//") ->
        parse("file:" <> normalized_source)

      file_windows_drive_reference?(source) ->
        build_file_drive_reference(source, base_file_host(base_href))

      drive_path = file_drive_path(normalized_source, URIParser.parse(base_href).path) ->
        build_file_drive_reference(drive_path, base_file_host(base_href))

      true ->
        build_relative_with_base_scheme(source, base_href, "file")
    end
  end

  # The file state and the file slash state of the URL Standard, with a
  # base path that starts with a normalized Windows drive letter, as in
  # "file:///c:/x". A reference that starts with one slash keeps the drive
  # letter: "/b" gives "/c:/b". A path-relative reference starts in the
  # directory of the base: "b" gives "/c:/b", and ".." does not remove the
  # drive letter. The reference does not start with a drive letter here.
  defp file_drive_path(source, base_path) do
    drive = base_drive_letter(base_path)

    cond do
      is_nil(drive) or source == "" or String.starts_with?(source, ["?", "#"]) -> nil
      String.starts_with?(source, "/") -> "/" <> drive <> source
      true -> base_directory(base_path) <> source
    end
  end

  defp base_drive_letter(<<?/, letter, ?:>>) when alpha?(letter), do: <<letter, ?:>>

  defp base_drive_letter(<<?/, letter, ?:, ?/, _rest::binary>>) when alpha?(letter),
    do: <<letter, ?:>>

  defp base_drive_letter(_path), do: nil

  # The shorten step of the URL Standard: the base path with no last
  # segment, but a path of one drive letter stays. "/c:/x/y" gives
  # "/c:/x/", and "/c:" gives "/c:/".
  defp base_directory(base_path) do
    segments = String.split(base_path, "/")
    kept = if length(segments) > 2, do: Enum.drop(segments, -1), else: segments
    Enum.join(kept, "/") <> "/"
  end

  defp build_relative_for_scheme(source, base_href, scheme) do
    normalized_source = normalize_for_scheme(source, scheme)

    case relative_resolution_mode(base_href, normalized_source) do
      :authority ->
        parse(scheme <> ":" <> normalized_source)

      :opaque_fragment ->
        build_opaque_fragment_reference(normalized_source, base_href)

      :opaque_invalid ->
        {:error, "Invalid URL"}

      :merge ->
        build_relative_with_base_scheme(source, base_href, scheme)
    end
  end

  # A reference that starts with "//" has an authority: the relative slash
  # state of the URL Standard goes to the authority state. Thus the
  # reference gives the URL of the scheme and the reference, and a host
  # that is not valid, such as the empty host after "@" in "//@", is a
  # failure. The base gives nothing to it.
  defp relative_resolution_mode(base_href, normalized_source) do
    cond do
      opaque_base_reference?(base_href) -> opaque_relative_mode(normalized_source)
      String.starts_with?(normalized_source, "//") -> :authority
      true -> :merge
    end
  end

  # The no scheme state of the URL Standard: with a base that has an
  # opaque path, only a fragment is valid. Thus the empty input, such as
  # "" with the base "about:blank", is a failure.
  defp opaque_relative_mode("#" <> _rest), do: :opaque_fragment
  defp opaque_relative_mode(_source), do: :opaque_invalid

  defp build_special_relative_fallback(rest, scheme) do
    normalized = normalize_for_scheme(scheme <> ":" <> rest, scheme)
    normalized_rest = String.replace_prefix(normalized, scheme <> ":", "")

    if special_authority_repair_needed?(normalized_rest) do
      build_repaired_special_source(scheme, normalized_rest)
    else
      parse_and_build_fields(normalized, scheme, authority_present_in_input?(normalized))
    end
  end

  # The special authority slashes state and the special authority ignore
  # slashes state of the URL Standard skip each "/" and "\\" after the
  # scheme. An input with no authority after them, such as "http:" or
  # "http:?x", stays: the host parser gives a failure.
  defp special_authority_repair_needed?(normalized_rest) do
    normalized_rest != "" and not String.starts_with?(normalized_rest, "?") and
      not String.starts_with?(normalized_rest, "#")
  end

  defp build_repaired_special_source(scheme, suffix) do
    repaired = scheme <> "://" <> String.trim_leading(suffix, "/")
    parse_and_build_fields(repaired, scheme, true)
  end

  defp parse_and_build_fields(source, scheme, authority_present?) do
    source
    |> URIParser.parse()
    |> build_fields(scheme, authority_present?, source)
  end

  defp build_field_context(%URI{} = uri, scheme, authority_present?, source) do
    protocol = normalize_protocol(uri.scheme || scheme)
    {username, password} = encode_userinfo(uri.userinfo)

    %{
      uri: uri,
      scheme: scheme,
      source: source,
      protocol: protocol,
      search: search_from_uri(uri, source, protocol),
      fragment: fragment_from_uri(uri, source),
      username: username,
      password: password,
      authority: uri.authority || "",
      host: authority_host(uri.authority || "", protocol),
      authority_present?: authority_present?
    }
  end

  # The host of an authority, as the URL Standard reads it. The file host
  # state reads all the authority: a file URL has no credentials and no
  # port, thus "@" and ":" go to the host parser, which gives a failure.
  # For each other scheme, the host state reads the text after the last
  # "@", up to the first ":" that is not in brackets. An IPv6 address keeps
  # its brackets: only a host that starts with "[" is an IPv6 address.
  defp authority_host(authority, "file:"), do: authority
  defp authority_host(authority, _protocol), do: authority_host(authority)

  defp authority_host(authority) do
    host_port = authority |> String.split("@") |> List.last()
    binary_part(host_port, 0, host_end(host_port, false, 0))
  end

  defp host_end(<<?:, _rest::binary>>, false, index), do: index
  defp host_end(<<?[, rest::binary>>, _brackets?, index), do: host_end(rest, true, index + 1)
  defp host_end(<<?], rest::binary>>, _brackets?, index), do: host_end(rest, false, index + 1)

  defp host_end(<<_char, rest::binary>>, brackets?, index),
    do: host_end(rest, brackets?, index + 1)

  defp host_end(<<>>, _brackets?, index), do: index

  defp encode_userinfo(userinfo) do
    userinfo
    |> parse_userinfo()
    |> then(fn {username, password} ->
      {
        Encoding.encode_userinfo_component(username),
        Encoding.encode_userinfo_component(password)
      }
    end)
  end

  defp resolve_field_hostname(%{scheme: scheme} = context) do
    if special_scheme?(scheme) do
      resolve_special_field_hostname(context)
    else
      resolve_non_special_field_hostname(context)
    end
  end

  defp resolve_special_field_hostname(%{source: source} = context) do
    if special_authority_contains_null?(source) do
      :error
    else
      resolve_special_field_hostname_without_null(context)
    end
  end

  defp resolve_special_field_hostname_without_null(%{
         authority: authority,
         host: host,
         protocol: protocol
       }) do
    with true <- valid_special_authority?(authority),
         {:ok, hostname} <- IP.parse_host(host, protocol),
         true <- protocol == "file:" or hostname != "" do
      {:ok, hostname, true}
    else
      _failure -> :error
    end
  end

  defp resolve_non_special_field_hostname(%{authority: authority, host: host, protocol: protocol}) do
    with true <- valid_non_special_authority?(authority),
         {:ok, hostname} <- IP.parse_host(host, protocol) do
      {:ok, hostname, false}
    else
      _failure -> :error
    end
  end

  defp build_standard_uri_fields(
         %{uri: uri, protocol: protocol} = context,
         hostname,
         normalize_default?
       ) do
    case extract_port(uri, protocol, normalize_default?) do
      {:ok, port} ->
        {:ok, standard_uri_fields(context, hostname, port)}

      :error ->
        {:error, "Invalid URL host"}
    end
  end

  defp standard_uri_fields(%{uri: uri} = context, hostname, port) do
    %{
      protocol: context.protocol,
      username: context.username,
      password: context.password,
      hostname: hostname,
      port: port,
      pathname: normalize_path(hostname, context.protocol, uri.path || ""),
      search: context.search,
      fragment: context.fragment,
      search_params: Web.URLSearchParams.__parse__(context.search || ""),
      hash: hash_value(context.fragment),
      authority_present?: context.authority_present?,
      search_present?: not is_nil(context.search),
      hash_present?: not is_nil(context.fragment)
    }
  end

  # The port state of the URL Standard: digits, or no digits. With no
  # digits, the port stays null, as in "foo://h:/".
  defp port_text?(port), do: port == "" or Ascii.digits?(port)

  defp valid_non_special_authority?(authority) do
    host_port = authority |> String.split("@") |> List.last()

    cond do
      host_port == "" ->
        not String.contains?(authority, "@")

      String.contains?(host_port, ["[", "]"]) ->
        bracketed_host_port?(host_port)

      String.contains?(host_port, ":") ->
        [host_part, port] = String.split(host_port, ":", parts: 2)
        host_part != "" and port_text?(port)

      true ->
        true
    end
  end

  defp hash_value(nil), do: ""
  defp hash_value(""), do: ""
  defp hash_value(fragment), do: "#" <> fragment

  defp normalize_protocol(value) do
    protocol =
      value
      |> Kernel.||("")
      |> to_string()
      |> Ascii.downcase()
      |> String.trim_trailing(":")

    if protocol == "", do: "", else: protocol <> ":"
  end

  defp normalize_default_port(port, protocol) do
    if port == IP.default_port(protocol), do: "", else: port
  end

  # The authority ends with ":" and one or more digits.
  defp explicit_port?(%URI{authority: authority}) when is_binary(authority) do
    case :binary.matches(authority, ":") do
      [] ->
        false

      matches ->
        {index, 1} = List.last(matches)
        Ascii.digits?(binary_part(authority, index + 1, byte_size(authority) - index - 1))
    end
  end

  defp explicit_port?(_uri), do: false

  defp normalize_path(_hostname, "file:", path) do
    path
    |> to_string()
    |> String.replace("\\", "/")
    |> remove_dot_segments(true)
    |> Encoding.encode_path_component()
    |> normalize_file_drive_path()
    |> ensure_leading_slash()
  end

  defp normalize_path(hostname, protocol, path) do
    path = path |> to_string() |> remove_dot_segments(false) |> Encoding.encode_path_component()

    cond do
      hostname != "" and path == "" and (protocol == "file:" or special_scheme?(protocol)) -> "/"
      hostname != "" and path == "" -> ""
      path == "" -> ""
      true -> ensure_leading_slash(path)
    end
  end

  defp normalize_file_drive_path(path) do
    case path do
      <<drive::utf8, separator::utf8, rest::binary>>
      when ((drive >= ?A and drive <= ?Z) or (drive >= ?a and drive <= ?z)) and
             separator in [?:, ?|] ->
        if rest == "" or String.starts_with?(rest, ["/", "\\", "?", "#"]) do
          "/" <> <<drive::utf8, ?:>> <> rest
        else
          path
        end

      _ ->
        path
    end
  end

  defp ensure_leading_slash(""), do: "/"

  defp ensure_leading_slash(path) do
    if String.starts_with?(path, "/") do
      path
    else
      "/" <> path
    end
  end

  @doc false
  # Removes the dot segments of a path, as the path state of the URL
  # Standard. For a file URL (`file?` is true), a Windows drive letter
  # "C|" or "C:" as the first segment changes to "C:", and ".." does not
  # remove it.
  #
  # The segments stay in a list with the last segment first: an append and
  # a pop cost constant time. Before, each segment copied the list, and the
  # cost was quadratic in the count of the segments.
  @spec remove_dot_segments(String.t(), boolean()) :: String.t()
  def remove_dot_segments(path, file?) do
    raw_segments = String.split(path, "/", trim: false)

    trailing_directory? = dot_segment_type(List.last(raw_segments)) in [:single, :double]

    reversed =
      Enum.reduce(raw_segments, [], fn segment, acc ->
        case dot_segment_type(segment) do
          :single -> acc
          :double -> pop_path_segment(acc, file?)
          :none -> [path_segment(segment, acc, file?) | acc]
        end
      end)

    reversed = if trailing_directory?, do: ["" | reversed], else: reversed
    reversed |> Enum.reverse() |> Enum.join("/")
  end

  # `segments` has the last segment first.
  defguardp first_segment?(segments) when segments in [[], [""]]
  defguardp drive_letter?(letter) when letter in ?A..?Z or letter in ?a..?z

  defp path_segment(<<letter, ?|>>, segments, true)
       when drive_letter?(letter) and first_segment?(segments),
       do: <<letter, ?:>>

  defp path_segment(segment, _segments, _file?), do: segment

  defp pop_path_segment([], _file?), do: []
  defp pop_path_segment([""], _file?), do: [""]

  defp pop_path_segment([<<letter, ?:>> | rest] = segments, true)
       when drive_letter?(letter) and first_segment?(rest),
       do: segments

  defp pop_path_segment([_last | rest], _file?), do: rest

  defp dot_segment_type(segment), do: Encoding.dot_segment_type(segment)

  defp percent_encode_opaque_path(path) do
    path
    |> to_string()
    |> do_percent_encode_opaque_path([])
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp do_percent_encode_opaque_path("", acc), do: acc

  defp do_percent_encode_opaque_path(<<char::utf8, rest::binary>>, acc)
       when char < 0x20 or char == 0x7F or char > 0x7F do
    encoded =
      <<char::utf8>>
      |> :binary.bin_to_list()
      |> Enum.map_join("", fn byte ->
        "%" <> String.upcase(Integer.to_string(byte, 16) |> String.pad_leading(2, "0"))
      end)

    do_percent_encode_opaque_path(rest, [encoded | acc])
  end

  defp do_percent_encode_opaque_path(<<char::utf8, rest::binary>>, acc) do
    do_percent_encode_opaque_path(rest, [<<char::utf8>> | acc])
  end

  defp parse_userinfo(nil), do: {"", ""}

  defp parse_userinfo(userinfo) do
    case String.split(userinfo, ":", parts: 2) do
      [username, password] -> {username, password}
      [username] -> {username, ""}
    end
  end

  # The base is a `Web.URL`, or the serialization of a valid URL from the
  # steps above.
  defp href_from_base(%{__struct__: Web.URL} = base), do: Web.URL.href(base)
  defp href_from_base(base) when is_binary(base), do: base
  defp href_from_base(_base), do: ""

  defp special_authority_contains_null?(source) do
    case split_scheme(source) do
      {:ok, _scheme, "//" <> rest} ->
        authority = rest |> String.split(["/", "?", "#"], parts: 2) |> hd()
        String.contains?(authority, <<0>>)

      _ ->
        false
    end
  end

  # `[` and one or more characters that are not `]`, then `]`, then an
  # optional ":" with one or more digits. Nothing comes after.
  defp bracketed_host_port?("[" <> rest) do
    case :binary.split(rest, "]") do
      [inside, tail] when inside != "" ->
        case tail do
          "" -> true
          ":" <> port -> port_text?(port)
          _other -> false
        end

      _other ->
        false
    end
  end

  defp bracketed_host_port?(_host_port), do: false
end
