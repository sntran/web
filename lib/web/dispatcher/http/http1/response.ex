defmodule Web.Dispatcher.HTTP.HTTP1.Response do
  @moduledoc false

  # The parser of a response of HTTP/1.1 (RFC 9112). The bytes come in
  # pieces of any size, and each split of the same bytes gives the same
  # events and the same error.
  #
  # The events are `{:status, ref, status}`, `{:headers, ref, headers}`
  # (the names in lower case), `{:data, ref, data}`, and `{:done, ref}`,
  # as for HTTP/2. An interim response (a status from 100 to
  # 199) gives its status and its headers, and then the next response
  # comes. A trailer section is parsed, and it gives no event: the Fetch
  # Standard does not use it.
  #
  # The rules:
  #
  #   * A line ends with CRLF. A status line or a field line can end with
  #     a bare LF (RFC 9112, section 2.2). A bare CR or a NUL is an error.
  #   * A field value can have each byte except NUL, CR, and LF (RFC 9110,
  #     section 5.5): the Fetch Standard keeps the other control bytes.
  #     The whitespace at the two ends of a value goes away.
  #   * An obs-fold in a field value becomes one SP (RFC 9112, section
  #     5.2). A field line that starts with whitespace just after the
  #     status line is an error (RFC 9112, section 2.2).
  #   * The length of the body has the steps of RFC 9112, section 6.3, in
  #     their sequence. See `body/6`.
  #   * The status line, each chunk line, the header section, and the
  #     trailer section have a limit of 256 KiB each.

  alias Web.Dispatcher.HTTP.HTTP1
  alias Web.Internal.Ascii

  @max 262_144
  # The largest chunk size has 16 hexadecimal digits: 64 bits.
  @max_hex 16

  defguardp hex?(char) when char in ?0..?9 or char in ?A..?F or char in ?a..?f
  defguardp space?(char) when char == ?\s or char == ?\t

  defguardp tchar?(char)
            when char in ?0..?9 or char in ?A..?Z or char in ?a..?z or
                   char in [?!, ?#, ?$, ?%, ?&, ?', ?*, ?+, ?-, ?., ?^, ?_, ?`, ?|, ?~]

  # `phase` is `:status`, `:headers`, `{:length, bytes}` (the rest of a
  # body of known length), `:chunk_size`, `{:chunk, bytes}` (the rest of
  # a chunk), `:chunk_end` (the CRLF after a chunk), `:trailers`, `:close`
  # (a body that ends when the connection closes), or `:done`.
  #
  # `buffer` has the bytes of a line that did not end, and `scan` is the
  # position in it where the search for the end of the line continues.
  # `tail` has the next bytes of that line as iodata, with no copy: see
  # `parse/2`. `size` is the size of the lines of the current section.
  # After the end of the response, `buffer` has the bytes after it.
  defstruct ref: nil,
            method: "GET",
            phase: :status,
            buffer: "",
            tail: [],
            scan: 0,
            size: 0,
            version: nil,
            status: nil,
            headers: [],
            close?: false

  @type t :: %__MODULE__{}

  @type event ::
          {:status, reference(), non_neg_integer()}
          | {:headers, reference(), [{String.t(), String.t()}]}
          | {:data, reference(), binary()}
          | {:done, reference()}

  @doc "A parser for the response to a request with this method."
  @spec new(reference(), String.t()) :: t()
  def new(ref, method), do: %__MODULE__{ref: ref, method: method}

  @doc """
  Parses the next bytes of the response. Returns the events of the bytes,
  or an error and the events before it. The error `:closed` is a message
  that the connection closes before the final response (RFC 9112, section
  6.1).
  """
  @spec parse(t(), binary()) :: {:ok, t(), [event()]} | {:error, term(), [event()]}
  def parse(%__MODULE__{buffer: ""} = parser, data), do: step(parser, data, [])

  # A line that did not end. When the new bytes cannot end it, they go in
  # `tail` with no copy. Thus the bytes of a long line that comes a few
  # bytes at a time are copied a few times, not one time for each read.
  def parse(%__MODULE__{buffer: buffer, tail: tail} = parser, data) do
    if wait?(parser, data),
      do: {:ok, hold(parser, data), []},
      else: step(%{parser | buffer: "", tail: []}, IO.iodata_to_binary([buffer, tail | data]), [])
  end

  # The new bytes cannot end the line, and `step/3` with all the bytes
  # would give the same result: the new bytes have no CR, LF, or NUL, the
  # line does not end with a CR, the line is in its limit, and the status
  # line has its first 12 bytes. The size of the section is 0 in the
  # phases `:status` and `:chunk_size`.
  defp wait?(%{phase: phase} = parser, data)
       when phase in [:status, :headers, :chunk_size, :trailers] do
    %{buffer: buffer, tail: tail, scan: scan} = parser

    (tail != [] or scan == byte_size(buffer)) and (phase != :status or scan >= 12) and
      parser.size + scan + byte_size(data) <= @max and
      :binary.match(data, HTTP1.pattern()) == :nomatch
  end

  defp wait?(_parser, _data), do: false

  # The new bytes go at the end of `tail`. When `tail` has 1/16 of the size
  # of `buffer`, the two become one binary. Thus the copies of a line have
  # 17 times its size at most, and the list uses less than 3 times the
  # memory of the line, also for reads of one byte.
  defp hold(%{buffer: buffer, tail: tail, scan: scan} = parser, data) do
    scan = scan + byte_size(data)

    if (scan - byte_size(buffer)) * 16 >= byte_size(buffer),
      do: %{parser | buffer: IO.iodata_to_binary([buffer, tail | data]), tail: [], scan: scan},
      else: %{parser | tail: [tail | data], scan: scan}
  end

  @doc """
  The connection closed. A body that ends when the connection closes is
  complete. Each other response is not complete.
  """
  @spec close(t()) :: {:ok, [event()]} | :error
  def close(%__MODULE__{phase: :close, ref: ref}), do: {:ok, [{:done, ref}]}
  def close(%__MODULE__{}), do: :error

  @doc "Tells if the response is complete."
  @spec done?(t()) :: boolean()
  def done?(%__MODULE__{phase: phase}), do: phase == :done

  @doc """
  Tells if the connection can have one more request after the response
  (RFC 9112, section 9.3).
  """
  @spec persistent?(t()) :: boolean()
  def persistent?(%__MODULE__{close?: close?}), do: not close?

  @doc "The bytes after the end of the response."
  @spec rest(t()) :: binary()
  def rest(%__MODULE__{phase: :done, buffer: buffer}), do: buffer

  @doc """
  The size of the part of a body with a `Content-Length` that did not
  come, or `nil` for a different body.
  """
  @spec remaining(t()) :: non_neg_integer() | nil
  def remaining(%__MODULE__{phase: {:length, length}}), do: length
  def remaining(%__MODULE__{}), do: nil

  @doc """
  The tokens of a list of tokens in lower case (RFC 9110, section 5.6.1),
  for the fields `Transfer-Encoding` and `Connection`. Empty elements go
  away. A list with no token, or an element that is not a token, gives an
  error.
  """
  @spec tokens(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def tokens(value), do: value |> :binary.split(",", [:global]) |> tokens([], value)

  defp tokens([element | rest], acc, value) do
    case trim(element) do
      "" ->
        tokens(rest, acc, value)

      element ->
        case Ascii.downcase_token(element) do
          :error -> {:error, {:invalid_token_list, value}}
          token -> tokens(rest, [token | acc], value)
        end
    end
  end

  defp tokens([], [], _value), do: {:error, :empty_token_list}
  defp tokens([], acc, _value), do: {:ok, :lists.reverse(acc)}

  # ---------------------------------------------------------------------------
  # The head
  # ---------------------------------------------------------------------------

  # "HTTP/1.", a digit, SP, and a status code from 100 to 999. The first
  # 12 bytes are examined before the end of the line, thus a peer that is
  # not an HTTP server gives an error at once.
  defp step(%{phase: :status} = parser, data, events) do
    if status_start?(data, 0) do
      case next_line(data, parser.scan, 0) do
        {_end, line, rest, _size} ->
          status(parser, line, rest, events)

        {:more, scan} ->
          {:ok, %{parser | buffer: data, scan: scan}, :lists.reverse(events)}

        :too_long ->
          {:error, {:response_line_too_long, @max}, :lists.reverse(events)}

        :error ->
          {:error, :invalid_status_line, :lists.reverse(events)}
      end
    else
      {:error, :invalid_status_line, :lists.reverse(events)}
    end
  end

  defp step(%{phase: :headers} = parser, data, events) do
    case next_line(data, parser.scan, parser.size) do
      {_end, "", rest, _size} ->
        head(parser, rest, events)

      {_end, line, rest, size} ->
        case field(line, parser.headers) do
          {:ok, headers} -> step(%{parser | headers: headers, size: size, scan: 0}, rest, events)
          :error -> {:error, :invalid_header, :lists.reverse(events)}
        end

      {:more, scan} ->
        {:ok, %{parser | buffer: data, scan: scan}, :lists.reverse(events)}

      :too_long ->
        {:error, {:max_header_list_size_exceeded, @max}, :lists.reverse(events)}

      :error ->
        {:error, :invalid_header, :lists.reverse(events)}
    end
  end

  # ---------------------------------------------------------------------------
  # The body
  # ---------------------------------------------------------------------------

  defp step(%{phase: {:length, length}} = parser, data, events) do
    case data do
      <<body::binary-size(^length), rest::binary>> ->
        done(parser, rest, [{:data, parser.ref, body} | events])

      "" ->
        {:ok, parser, :lists.reverse(events)}

      _short ->
        parser = %{parser | phase: {:length, length - byte_size(data)}}
        {:ok, parser, :lists.reverse(events, [{:data, parser.ref, data}])}
    end
  end

  # A chunk line ends with CRLF: a bare LF is an error (RFC 9112, section
  # 7.1).
  defp step(%{phase: :chunk_size} = parser, data, events) do
    case next_line(data, parser.scan, 0) do
      {:crlf, line, rest, _size} ->
        case chunk_size(line, 0, 0) do
          {:ok, 0} -> step(%{parser | phase: :trailers, scan: 0, size: 0}, rest, events)
          {:ok, size} -> step(%{parser | phase: {:chunk, size}, scan: 0}, rest, events)
          :error -> {:error, :invalid_chunk_size, :lists.reverse(events)}
        end

      {:more, scan} ->
        {:ok, %{parser | buffer: data, scan: scan}, :lists.reverse(events)}

      :too_long ->
        {:error, {:response_line_too_long, @max}, :lists.reverse(events)}

      _error ->
        {:error, :invalid_chunk_size, :lists.reverse(events)}
    end
  end

  # The data of a chunk goes at once, also when the rest of the chunk did
  # not come.
  defp step(%{phase: {:chunk, size}} = parser, data, events) do
    case data do
      <<chunk::binary-size(^size), rest::binary>> ->
        step(%{parser | phase: :chunk_end}, rest, [{:data, parser.ref, chunk} | events])

      "" ->
        {:ok, parser, :lists.reverse(events)}

      _short ->
        parser = %{parser | phase: {:chunk, size - byte_size(data)}}
        {:ok, parser, :lists.reverse(events, [{:data, parser.ref, data}])}
    end
  end

  defp step(%{phase: :chunk_end} = parser, data, events) do
    case data do
      <<"\r\n", rest::binary>> -> step(%{parser | phase: :chunk_size, scan: 0}, rest, events)
      _short when data in ["", "\r"] -> {:ok, %{parser | buffer: data}, :lists.reverse(events)}
      _other -> {:error, :missing_crlf_after_chunk, :lists.reverse(events)}
    end
  end

  # The fields of the trailer section are checked as header fields, and
  # then they go away.
  defp step(%{phase: :trailers} = parser, data, events) do
    case next_line(data, parser.scan, parser.size) do
      {_end, "", rest, _size} ->
        done(parser, rest, events)

      {_end, line, rest, size} ->
        # The section size is not zero after the first field line.
        previous = if parser.size == 0, do: [], else: [{"", ""}]

        case field(line, previous) do
          {:ok, _fields} -> step(%{parser | size: size, scan: 0}, rest, events)
          :error -> {:error, :invalid_trailer_header, :lists.reverse(events)}
        end

      {:more, scan} ->
        {:ok, %{parser | buffer: data, scan: scan}, :lists.reverse(events)}

      :too_long ->
        {:error, {:max_header_list_size_exceeded, @max}, :lists.reverse(events)}

      :error ->
        {:error, :invalid_trailer_header, :lists.reverse(events)}
    end
  end

  defp step(%{phase: :close} = parser, "", events), do: {:ok, parser, :lists.reverse(events)}

  defp step(%{phase: :close} = parser, data, events),
    do: {:ok, parser, :lists.reverse(events, [{:data, parser.ref, data}])}

  defp status(parser, line, rest, events) do
    case status_line(line) do
      {:ok, version, status} ->
        parser = %{parser | phase: :headers, version: version, status: status, scan: 0}
        step(parser, rest, [{:status, parser.ref, status} | events])

      :error ->
        {:error, :invalid_status_line, :lists.reverse(events)}
    end
  end

  defp done(parser, rest, events) do
    {:ok, %{parser | phase: :done, buffer: rest}, :lists.reverse(events, [{:done, parser.ref}])}
  end

  # ---------------------------------------------------------------------------
  # The lines
  # ---------------------------------------------------------------------------

  # The next line of a section, with the limit of the section: `size` is
  # the size of the lines before it. Returns the end of the line (`:crlf`
  # or `:lf`), the line, the bytes after it, and the new size of the
  # section; or `{:more, scan}` when the line did not end, `:error` for a
  # NUL or a bare CR, and `:too_long` at the limit.
  #
  # The limit applies at the position of the bytes, thus each split of the
  # same bytes gives the same result.
  defp next_line(data, scan, size) do
    case line(data, scan) do
      {:more, scan} ->
        if size + byte_size(data) > @max, do: :too_long, else: {:more, scan}

      {:error, position} ->
        if size + position >= @max, do: :too_long, else: :error

      {line_end, line, rest} ->
        size = size + byte_size(data) - byte_size(rest)
        if size > @max, do: :too_long, else: {line_end, line, rest, size}
    end
  end

  defp line(data, scan) do
    size = byte_size(data)

    case :binary.match(data, HTTP1.pattern(), scope: {scan, size - scan}) do
      {position, 1} ->
        case data do
          <<line::binary-size(^position), "\r\n", rest::binary>> -> {:crlf, line, rest}
          <<line::binary-size(^position), "\n", rest::binary>> -> {:lf, line, rest}
          <<_line::binary-size(^position), "\r">> -> {:more, position}
          _nul_or_cr -> {:error, position}
        end

      :nomatch ->
        {:more, size}
    end
  end

  # The bytes at the start of a status line: "HTTP/1.", a digit, SP, and
  # three digits, of which the first is not 0.
  defp status_start?(<<"HTTP/1.", minor, ?\s, a, b, c, _rest::binary>>, 0)
       when minor in ?0..?9 and a in ?1..?9 and b in ?0..?9 and c in ?0..?9,
       do: true

  defp status_start?(<<char, rest::binary>>, index) when index < 12 do
    if status_byte?(index, char), do: status_start?(rest, index + 1), else: false
  end

  defp status_start?(_rest, _index), do: true

  defp status_byte?(index, char) when index < 7, do: char == :binary.at("HTTP/1.", index)
  defp status_byte?(8, char), do: char == ?\s
  defp status_byte?(9, char), do: char in ?1..?9
  defp status_byte?(_index, char), do: char in ?0..?9

  # The reason phrase can be empty, also with no SP before it. It has
  # HTAB, SP, visible ASCII, and obs-text (RFC 9112, section 4).
  defp status_line(<<"HTTP/1.", minor, ?\s, a, b, c, rest::binary>>) do
    if reason?(rest),
      do: {:ok, {1, minor - ?0}, (a - ?0) * 100 + (b - ?0) * 10 + (c - ?0)},
      else: :error
  end

  defp reason?(<<>>), do: true
  defp reason?(<<?\s, phrase::binary>>), do: phrase?(phrase)
  defp reason?(_rest), do: false

  defp phrase?(<<char, rest::binary>>) when char == ?\t or char in 0x20..0x7E or char >= 0x80,
    do: phrase?(rest)

  defp phrase?(<<>>), do: true
  defp phrase?(_rest), do: false

  # A field line: a token, ":", and the value. A line that starts with
  # whitespace is an obs-fold of the previous field: one SP and the line
  # with no whitespace at its ends go after the value, when the line is
  # not empty. The parts stay as iodata until the end of the section (see
  # `fields/2`): a copy of the value for each line costs quadratic time.
  defp field(<<char, _rest::binary>> = line, [{name, value} | fields]) when space?(char) do
    case trim(line) do
      "" -> {:ok, [{name, value} | fields]}
      part when value == "" -> {:ok, [{name, part} | fields]}
      part -> {:ok, [{name, [value, ?\s | part]} | fields]}
    end
  end

  defp field(<<char, _rest::binary>>, []) when space?(char), do: :error

  defp field(line, fields) do
    case name(line, 0, false) do
      {size, upper?} ->
        <<name::binary-size(^size), ?:, value::binary>> = line
        name = if upper?, do: String.downcase(name, :ascii), else: name
        {:ok, [{name, trim(value)} | fields]}

      :error ->
        :error
    end
  end

  # The size of the name before the colon, and if it has an upper-case
  # letter.
  defp name(<<char, rest::binary>>, size, upper?) when char in ?a..?z or char == ?-,
    do: name(rest, size + 1, upper?)

  defp name(<<char, rest::binary>>, size, _upper?) when char in ?A..?Z,
    do: name(rest, size + 1, true)

  defp name(<<char, rest::binary>>, size, upper?) when tchar?(char),
    do: name(rest, size + 1, upper?)

  defp name(<<?:, _rest::binary>>, size, upper?) when size > 0, do: {size, upper?}
  defp name(_rest, _size, _upper?), do: :error

  defp trim(<<char, rest::binary>>) when space?(char), do: trim(rest)
  defp trim(value), do: trim_trailing(value)

  defp trim_leading(<<char, rest::binary>>) when space?(char), do: trim_leading(rest)
  defp trim_leading(value), do: value

  defp trim_trailing(<<>>), do: <<>>

  defp trim_trailing(value) do
    case :binary.last(value) do
      char when space?(char) -> trim_trailing(binary_part(value, 0, byte_size(value) - 1))
      _char -> value
    end
  end

  # The fields in their sequence, with the parts of a folded value as one
  # binary. A name or a value that is a part of a larger binary, for
  # example of a message of the socket, becomes a copy: a header that the
  # caller keeps does not keep the full message in memory. The decoder of
  # HTTP/2 also copies its fields.
  defp fields([{name, value} | rest], acc) when is_list(value),
    do: fields(rest, [{own(name), IO.iodata_to_binary(value)} | acc])

  defp fields([{name, value} | rest], acc), do: fields(rest, [{own(name), own(value)} | acc])
  defp fields([], acc), do: acc

  # The binary, or a copy when it refers to a larger binary.
  defp own(binary) do
    if :binary.referenced_byte_size(binary) > byte_size(binary),
      do: :binary.copy(binary),
      else: binary
  end

  # ---------------------------------------------------------------------------
  # The length of the body (RFC 9112, section 6.3)
  # ---------------------------------------------------------------------------

  defp head(parser, rest, events) do
    headers = fields(parser.headers, [])

    case framing(headers, [], [], []) do
      {:ok, length, codings, connection} ->
        events = [{:headers, parser.ref, headers} | events]
        body(%{parser | headers: [], size: 0}, length, codings, connection, rest, events)

      {:error, reason} ->
        {:error, reason, :lists.reverse(events)}
    end
  end

  # The steps of RFC 9112, section 6.3:
  #
  #   1. A response to HEAD, an interim response, 204, and 304 end at the
  #      end of the head. A 101 response ends the protocol of HTTP/1.1 on
  #      the connection: the connection closes after it.
  #   2. A 2xx response to CONNECT does not apply: the Fetch Standard
  #      forbids the method.
  #   3. A `Transfer-Encoding` with `chunked` as its last coding gives the
  #      chunked framing; another coding reads until the close. A
  #      `Content-Length` with it is an error: it can be request smuggling
  #      or response splitting (RFC 9112, section 11.2).
  #   4. An invalid `Content-Length` is an error.
  #   5. A valid `Content-Length` gives the length.
  #   6. This step is for a request.
  #   7. Each other response reads until the close.
  #
  # An HTTP/1.0 message with `Transfer-Encoding` has a faulty framing: the
  # connection closes after it (RFC 9112, section 6.1). Thus an interim
  # response with it is the last message of the connection.
  defp body(parser, length, codings, connection, rest, events) do
    persistent? =
      "close" not in connection and
        (parser.version >= {1, 1} or ("keep-alive" in connection and codings == []))

    parser = %{parser | close?: not persistent?}

    case parser.status do
      101 -> done(%{parser | close?: true}, rest, events)
      status when status in 100..199 -> interim(parser, codings, rest, events)
      status when status in [204, 304] -> done(parser, rest, events)
      _status when parser.method == "HEAD" -> done(parser, rest, events)
      _status -> framed(parser, length, codings, rest, events)
    end
  end

  defp interim(parser, codings, rest, events) do
    if parser.version < {1, 1} and codings != [],
      do: {:error, :closed, :lists.reverse(events)},
      else: step(%{parser | phase: :status, scan: 0, close?: false}, rest, events)
  end

  defp framed(parser, length, codings, rest, events) do
    cond do
      codings != [] and length != nil ->
        {:error, :transfer_encoding_and_content_length, :lists.reverse(events)}

      List.last(codings) == "chunked" ->
        step(%{parser | phase: :chunk_size, scan: 0}, rest, events)

      codings != [] or length == nil ->
        step(%{parser | phase: :close, close?: true}, rest, events)

      length == 0 ->
        done(parser, rest, events)

      true ->
        step(%{parser | phase: {:length, length}}, rest, events)
    end
  end

  # The codings and the connection options are in the reverse sequence
  # until the end: an append to the end of a list copies the list, thus
  # many field lines would cost quadratic time.
  defp framing([{"content-length", value} | rest], lengths, codings, connection),
    do: framing(rest, [value | lengths], codings, connection)

  defp framing([{"transfer-encoding", value} | rest], lengths, codings, connection) do
    with {:ok, tokens} <- tokens(value),
         do: framing(rest, lengths, :lists.reverse(tokens, codings), connection)
  end

  defp framing([{"connection", value} | rest], lengths, codings, connection) do
    with {:ok, tokens} <- tokens(value),
         do: framing(rest, lengths, codings, :lists.reverse(tokens, connection))
  end

  defp framing([_field | rest], lengths, codings, connection),
    do: framing(rest, lengths, codings, connection)

  defp framing([], lengths, codings, connection) do
    with {:ok, length} <- content_length(lengths),
         do: {:ok, length, :lists.reverse(codings), :lists.reverse(connection)}
  end

  # A `Content-Length` is a list of the same decimal number (RFC 9112,
  # section 6.3, step 5). As in the step "extract a length" of the Fetch
  # Standard, the elements are compared as text: "030, 30" is an error. A
  # number of more than 19 digits is an error: no body is so large, and
  # the conversion of a very long number to an integer costs much time.
  defp content_length([]), do: {:ok, nil}

  defp content_length([value]) do
    if length?(value), do: {:ok, String.to_integer(value)}, else: same_length([value])
  end

  defp content_length(values), do: same_length(:lists.reverse(values))

  defp same_length(values) do
    elements =
      values
      |> Enum.flat_map(&:binary.split(&1, ",", [:global]))
      |> Enum.map(&trim/1)
      |> Enum.uniq()

    case elements do
      [element] ->
        if length?(element),
          do: {:ok, String.to_integer(element)},
          else: {:error, {:invalid_content_length_header, Enum.join(values, ", ")}}

      _different ->
        {:error, {:invalid_content_length_header, Enum.join(values, ", ")}}
    end
  end

  defp length?(value), do: byte_size(value) <= 19 and Ascii.digits?(value)

  # The chunk size has 1 to 16 hexadecimal digits, and the chunk extensions
  # follow it (RFC 9112, section 7.1.1):
  #
  #     chunk-ext = *( BWS ";" BWS name [ BWS "=" BWS value ] )
  #
  # where the name is a token, and the value is a token or a quoted string.
  defp chunk_size(<<char, rest::binary>>, size, digits) when hex?(char) and digits < @max_hex,
    do: chunk_size(rest, size * 16 + hex(char), digits + 1)

  defp chunk_size(rest, size, digits) when digits > 0 do
    if extensions?(rest), do: {:ok, size}, else: :error
  end

  defp chunk_size(_rest, _size, _digits), do: :error

  defp hex(char) when char in ?0..?9, do: char - ?0
  defp hex(char) when char in ?a..?f, do: char - ?a + 10
  defp hex(char), do: char - ?A + 10

  defp extensions?(<<>>), do: true

  defp extensions?(rest) do
    case trim_leading(rest) do
      <<?;, rest::binary>> -> extension?(trim_leading(rest))
      _other -> false
    end
  end

  defp extension?(<<char, _rest::binary>> = rest) when tchar?(char),
    do: after_name?(skip_token(rest))

  defp extension?(_rest), do: false

  defp after_name?(<<>>), do: true

  defp after_name?(rest) do
    case trim_leading(rest) do
      <<?=, rest::binary>> -> value?(trim_leading(rest))
      <<?;, rest::binary>> -> extension?(trim_leading(rest))
      _other -> false
    end
  end

  defp value?(<<?", rest::binary>>), do: quoted?(rest)
  defp value?(<<char, _rest::binary>> = rest) when tchar?(char), do: extensions?(skip_token(rest))
  defp value?(_rest), do: false

  defp quoted?(<<?", rest::binary>>), do: extensions?(rest)

  defp quoted?(<<?\\, char, rest::binary>>)
       when char == ?\t or char in 0x20..0x7E or char >= 0x80,
       do: quoted?(rest)

  defp quoted?(<<char, rest::binary>>)
       when char in [?\t, ?\s, 0x21] or char in 0x23..0x5B or char in 0x5D..0x7E or char >= 0x80,
       do: quoted?(rest)

  defp quoted?(_rest), do: false

  defp skip_token(<<char, rest::binary>>) when tchar?(char), do: skip_token(rest)
  defp skip_token(rest), do: rest
end
