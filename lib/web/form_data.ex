defmodule Web.FormData do
  @moduledoc """
  A list of entries of a form, as `FormData` of the XMLHttpRequest
  Standard.

  An entry has a name and a value. The name is a string. The value is a
  string or a `Web.File`. A form keeps its entries in their sequence, and
  a name can have more than one entry.

  The form is an `Enumerable` of `[name, value]` lists, as the iterable of
  the Standard. The form is also a `Collectable`: `Enum.into/2` appends
  each `{name, value}` tuple or `[name, value]` list with the steps of
  `append/4`. The time of `append/4` does not grow with the number of
  entries: a loop of n calls, and `Enum.into/2` of n entries, cost time
  that is linear in n.

      iex> form = Enum.into([{"a", "1"}, ["b", "2"]], Web.FormData.new())
      iex> Enum.to_list(form)
      [["a", "1"], ["b", "2"]]

  ## A form as a body

  A form is a body of a `Web.Request` or a `Web.Response`. The body is
  encoded as `multipart/form-data`, as the HTML Standard specifies, and the
  header `content-type` gets the boundary of the form:

      iex> form = Web.FormData.new() |> Web.FormData.append("name", "value")
      iex> response = Web.Response.new(form)
      iex> headers = response.headers
      iex> "multipart/form-data; boundary=" <> boundary = Web.Headers.get(headers, "content-type")
      iex> text = Web.await(Web.Response.text(response))
      iex> String.split(text, "\\r\\n") -- ["--" <> boundary, "--" <> boundary <> "--"]
      [~s(Content-Disposition: form-data; name="name"), "", "value", ""]

  The bytes of a file are read from its stream chunk by chunk. A form with
  all its data in memory has a content length, and `Web.fetch/2` can send it
  again after a redirect.

  ## A form from a body

  `Web.Request.form_data/1` and `Web.Response.form_data/1` read a body of
  the type `multipart/form-data` as a live form. The Fetch Standard reads
  all the body first. The library is different: a process reads the body
  only when a function needs the next entry. Thus a large file does not
  go into memory when you read the entries in their sequence:

    * the value of a file entry is a `Web.File`. When you get the file
      before the end of its part, the file has a stream. You can read the
      stream only one time. Read it before you ask for a later entry. The
      process makes the stream only for a caller that gets the file:
      a file part that no caller gets starts no process;
    * the enumeration of the form discards a file that is not read, when
      it goes to the next entry, and it stops the stream that it made for
      the file, also when the file part is complete. A later read of that
      file rejects with `Web.TypeError`. Thus an enumeration keeps one
      file stream at most;
    * `get/2`, `get_all/2`, and `has/2` read the body until they have the
      answer. They wait for the body, but not for a reader of a file. When
      the answer comes after a file that no reader read, the process keeps
      the rest of the bytes of that file in memory: in the queue of the
      stream of the file, or, when no caller got the file, in the file, as
      a file of the File API. The file keeps its bytes. `get_all/2` needs
      all the body, and so does a name that the form does not have;
    * `append/4`, `set/4`, `delete/2`, and `Enum.into/2` first read the
      rest of the body, and give a form with no process, as the Standard.
      Each file keeps the bytes that no reader took, in memory:
        * a file that has no stream has its bytes in memory, as a file of
          the File API. You can read it more than one time;
        * a file that has a stream keeps its stream. The read puts the
          rest of the bytes of the file in the queue of the stream;
        * a file that a reader read, or that the enumeration discarded,
          has no more bytes. A read of it rejects with `Web.TypeError`.

  The process keeps in memory each entry that it read and that no caller
  asked for yet: the value of each field, and the bytes of each file that
  no caller got. A call reads all the fields up to the next file part. Thus
  a get of the last entry first keeps all the body before that entry. The
  setting `max_body_size` limits all the bytes that the process takes,
  also these entries. A larger body makes `form_data/1`, or the call that
  reads more of the body, fail with `Web.TypeError`. The process then
  stops, and the read cancels the body:

      config :web, max_body_size: 10_485_760

  The default is `:infinity`. With no setting, the process can keep in
  memory up to the size of the body for entries that a caller did not ask
  for yet. See [Files and forms](files-and-forms.md) and
  [Fetch](fetch.md).

  The value of a field is the UTF-8 decode without BOM of its bytes, as
  the Fetch Standard specifies: each sequence of bytes that is not valid
  UTF-8 becomes U+FFFD, and a byte order mark stays as U+FEFF. This does
  not change with the header `Content-Type` of the part or its parameter
  `charset`: the Fetch Standard says that they have no effect. The bytes of
  a file stay as they are, thus `Web.TextDecoder` can decode a file of a
  different encoding.
  The entries do not change with the chunks of the body.

  The form gets a new random boundary, as a form of `new/0`. Only the
  parser uses the boundary of the body. Thus, when a server sends the form
  to a different server, a value that has a line with the boundary of the
  body stays one value.

  The parse of a body that is not valid fails with `Web.TypeError`. These
  limits also make the parse fail:

    * the boundary has 1 to 70 bytes, and its last byte is not a space,
      as RFC 2046 and RFC 7578 specify. The boundary is the value of the
      parameter with no change;
    * the header section of a part has 256 KiB (262144 bytes) at most,
      without the empty line at its end: the limit of the header section
      of an HTTP/1.1 response. The setting `form_data_max_header_size`
      changes it:

          config :web, form_data_max_header_size: 65_536

      The value is a positive number of bytes, or `:infinity`. A
      different value raises `ArgumentError`;
    * each header of a part is UTF-8.

  The name of an entry and the field `name` of a `Web.File` come from the
  sender, and the parser does not examine them: a file name can have "/",
  "..", or a control character. Do not use a file name as a path. The
  parser ignores the parameter `filename*` of RFC 8187: RFC 7578, section
  4.2, says that a form does not use it, and the Fetch Standard does not
  read it. A part with only `filename*` is a field.

  These rules of the parser are different from some other parsers:

    * when a part has the same header more than one time, the last header
      wins;
    * a delimiter in the middle of the body has CR LF or "--" immediately
      after the boundary. RFC 2046 permits spaces and tabs there
      ("transport padding"): the parser reads such a line as data of the
      part. At the start of the body, such a line makes the parse fail;
    * in the name of an entry and of a file, the parser decodes only
      `%0A`, `%0D`, and `%22`, to a line feed, a carriage return, and a
      quotation mark, as the HTML Standard encodes them. Each other "%"
      stays.

  The process of a live form, and the streams of its files, stop when the
  process that called `form_data/1` stops. A body of the type
  `application/x-www-form-urlencoded` gives a form with no process.
  """

  alias __MODULE__.Parser
  alias Web.File
  alias Web.Internal.Iterable

  @typedoc "The name of an entry."
  @type name :: String.t()
  @typedoc "The value of an entry: a string or a file."
  @type value :: String.t() | File.t()
  @typedoc "An entry: a name and a value."
  @type entry :: {name(), value()}
  @typedoc "A form. The fields are private."
  @type t :: %__MODULE__{
          entries: [entry()],
          boundary: String.t(),
          coordinator: pid() | nil
        }

  # The field `entries` has the entries in the reverse sequence: the last
  # entry is the head of the list. Thus `append/4` adds an entry in
  # constant time. A function that needs the sequence reverses the list
  # one time.
  defstruct entries: [], boundary: nil, coordinator: nil

  @doc """
  Makes a form with no entries, as `new FormData()` of the
  XMLHttpRequest Standard. A server runtime has no form element, thus the
  constructor has no arguments.

  The form gets a new random boundary for its `multipart/form-data`
  encoding.
  """
  @spec new() :: t()
  def new, do: %__MODULE__{entries: [], boundary: default_boundary()}

  @doc """
  Appends a value for a field name, as `append(name, value)` and
  `append(name, blobValue, filename)` of the XMLHttpRequest Standard.

  A value that is a `Web.Blob` or a `Web.File` becomes a `Web.File`, as
  the steps "create an entry" of the XMLHttpRequest Standard specify. The
  name of the file is `filename`. When `filename` is `nil`, a file keeps
  its name, and a blob gets the name `"blob"`. A `filename` with a value
  that is not a blob raises `Web.TypeError`, as no overload of the method
  has these arguments.

  A name, a value that is not a blob, and a `filename` become strings, as
  Web IDL converts a value to a `USVString`: `nil` is the JavaScript
  `null`, thus the text `"null"`, and a sequence of bytes that is not
  valid UTF-8 becomes U+FFFD.

  The time of a call does not grow with the number of entries.

  ## Examples

      iex> blob = Web.Blob.new(["bytes"], type: "text/plain")
      iex> form = Web.FormData.new() |> Web.FormData.append("upload", blob, "notes.txt")
      iex> %Web.File{name: name, type: type} = Web.FormData.get(form, "upload")
      iex> {name, type}
      {"notes.txt", "text/plain"}
  """
  @spec append(t(), term(), term(), String.t() | nil) :: t()
  def append(form, name, value, filename \\ nil)

  def append(%__MODULE__{coordinator: pid} = form, name, value, filename) when is_pid(pid) do
    form
    |> drain_live()
    |> append(name, value, filename)
  end

  def append(%__MODULE__{entries: entries} = form, name, value, filename) do
    %{form | entries: [new_entry(name, value, filename) | entries]}
  end

  @doc """
  Sets the value of a name, as `set(name, value)` and `set(name,
  blobValue, filename)` of the XMLHttpRequest Standard. Returns the new
  form.

  The new entry replaces the first entry with the name, at its position,
  and the function removes the other entries with the name. When no entry
  has the name, the function appends the new entry.

  A blob or a file becomes a `Web.File` with the rules of `append/4`.

  ## Examples

      iex> form = Web.FormData.new() |> Web.FormData.append("a", "1") |> Web.FormData.append("b", "2")
      iex> form = form |> Web.FormData.append("a", "3") |> Web.FormData.set("a", "4")
      iex> Enum.to_list(form)
      [["a", "4"], ["b", "2"]]
  """
  @spec set(t(), term(), term(), String.t() | nil) :: t()
  def set(form, name, value, filename \\ nil)

  def set(%__MODULE__{coordinator: pid} = form, name, value, filename) when is_pid(pid) do
    form
    |> drain_live()
    |> set(name, value, filename)
  end

  # The steps of `set` in the Standard: "replace the first such entry with
  # entry and remove the others. Otherwise, append entry". The first entry
  # with the name is the last one in the reverse list.
  def set(%__MODULE__{entries: entries} = form, name, value, filename) do
    normalized_name = usv_string(name)
    entry = {normalized_name, normalize_value(value, filename)}
    not_name? = fn {entry_name, _value} -> entry_name != normalized_name end

    case entries |> :lists.reverse() |> Enum.split_while(not_name?) do
      {_before, []} ->
        %{form | entries: [entry | entries]}

      {before, [_first | rest]} ->
        after_first = rest |> Enum.filter(not_name?) |> :lists.reverse()
        %{form | entries: after_first ++ [entry | :lists.reverse(before)]}
    end
  end

  @doc """
  Removes each entry with the name, as `delete(name)` of the
  XMLHttpRequest Standard. Returns the new form.
  """
  @spec delete(t(), term()) :: t()
  def delete(form, name)

  def delete(%__MODULE__{coordinator: pid} = form, name) when is_pid(pid) do
    form
    |> drain_live()
    |> delete(name)
  end

  def delete(%__MODULE__{entries: entries} = form, name) do
    normalized_name = usv_string(name)

    %{
      form
      | entries:
          Enum.reject(entries, fn {entry_name, _value} -> entry_name == normalized_name end)
    }
  end

  @doc """
  Returns the value of the first entry with the name, as `get(name)` of
  the XMLHttpRequest Standard. Returns `nil` when no entry has the name:
  the Standard returns `null`.

  On a live form, the function can read the body, and wait for it: see
  "A form from a body".
  """
  @spec get(t(), term()) :: value() | nil
  def get(%__MODULE__{coordinator: pid}, name) when is_pid(pid) do
    normalized_name = usv_string(name)
    Parser.get(pid, normalized_name)
  end

  # The first entry with the name is the last one in the reverse list.
  def get(%__MODULE__{entries: entries}, name) do
    normalized_name = usv_string(name)

    Enum.reduce(entries, nil, fn
      {^normalized_name, value}, _found -> value
      _entry, found -> found
    end)
  end

  @doc """
  Returns the values of the entries with the name, in their sequence, as
  `getAll(name)` of the XMLHttpRequest Standard.

  On a live form, the function can read the body, and wait for it: see
  "A form from a body".
  """
  @spec get_all(t(), term()) :: [value()]
  def get_all(%__MODULE__{coordinator: pid}, name) when is_pid(pid) do
    normalized_name = usv_string(name)
    Parser.get_all(pid, normalized_name)
  end

  # A reduce of the reverse list gives the values in their sequence.
  def get_all(%__MODULE__{entries: entries}, name) do
    normalized_name = usv_string(name)

    Enum.reduce(entries, [], fn
      {^normalized_name, value}, values -> [value | values]
      _entry, values -> values
    end)
  end

  @doc """
  Returns `true` if an entry has the name, as `has(name)` of the
  XMLHttpRequest Standard.

  On a live form, the function can read the body, and wait for it: see
  "A form from a body".
  """
  @spec has(t(), term()) :: boolean()
  def has(%__MODULE__{coordinator: pid}, name) when is_pid(pid) do
    normalized_name = usv_string(name)
    Parser.has?(pid, normalized_name)
  end

  def has(%__MODULE__{entries: entries}, name) do
    normalized_name = usv_string(name)
    Enum.any?(entries, fn {entry_name, _value} -> entry_name == normalized_name end)
  end

  @doc """
  Returns the entries in their sequence, as `entries()` of the iterable of
  the XMLHttpRequest Standard: an enumerable of `[name, value]` lists. The
  form itself is the same enumerable.
  """
  @spec entries(t()) :: Enumerable.t()
  def entries(%__MODULE__{} = form) do
    form
  end

  @doc """
  Returns the names of the entries, as `keys()` of the iterable of the
  XMLHttpRequest Standard. A name of more than one entry comes one time for
  each entry.

  ## Examples

      iex> form = Web.FormData.new() |> Web.FormData.append("a", "1") |> Web.FormData.append("a", "2")
      iex> form |> Web.FormData.keys() |> Enum.to_list()
      ["a", "a"]
  """
  @spec keys(t()) :: Enumerable.t()
  def keys(%__MODULE__{} = form), do: Stream.map(form, fn [name, _value] -> name end)

  @doc """
  Returns the values of the entries, as `values()` of the iterable of the
  XMLHttpRequest Standard: each value is a string or a `Web.File`.

  ## Examples

      iex> form = Web.FormData.new() |> Web.FormData.append("a", "1") |> Web.FormData.append("b", "2")
      iex> form |> Web.FormData.values() |> Enum.to_list()
      ["1", "2"]
  """
  @spec values(t()) :: Enumerable.t()
  def values(%__MODULE__{} = form), do: Stream.map(form, fn [_name, value] -> value end)

  @doc """
  Calls `callback` for each entry, as `forEach()` of the iterable of the
  XMLHttpRequest Standard. Returns `:ok`.

  The callback gets the value, the name, and the form, in this sequence,
  as Web IDL specifies. A callback of arity 0, 1, or 2 gets the first
  arguments, as a JavaScript function that ignores the other arguments.
  Each other callback raises `Web.TypeError`.

  ## Examples

      iex> form = Web.FormData.new() |> Web.FormData.append("a", "1")
      iex> Web.FormData.for_each(form, fn value, name, ^form -> send(self(), {name, value}) end)
      :ok
      iex> {:messages, messages} = Process.info(self(), :messages)
      iex> messages
      [{"a", "1"}]
  """
  @spec for_each(t(), function()) :: :ok
  def for_each(%__MODULE__{} = form, callback),
    do: Iterable.for_each(form, form, callback)

  @doc false
  # A form with the entries of a parse, in their sequence: the parser of
  # `application/x-www-form-urlencoded` gives each name and each value as a
  # string.
  @spec __new__([{String.t(), String.t()}]) :: t()
  def __new__(entries) when is_list(entries), do: %{new() | entries: :lists.reverse(entries)}

  @doc false
  # The steps of `append/4` for one entry of `Enum.into/2`. The accumulator
  # has the form and the new entries in the reverse sequence.
  # `__collected__/1` adds the new entries to the form in one step at the
  # end. A live form first reads the rest of its body, as `append/4` does.
  @spec __collect__({t(), [entry()]}, term(), term()) :: {t(), [entry()]}
  def __collect__({form, reversed}, name, value) do
    static = drain_live(form)
    {static, [new_entry(name, value, nil) | reversed]}
  end

  @doc false
  # The end of `Enum.into/2`: the form with the new entries after its
  # entries. The two lists are in the reverse sequence. A live form with
  # no new entries reads the rest of its body, and gives a form with no
  # process.
  @spec __collected__({t(), [entry()]}) :: t()
  def __collected__({form, reversed}) do
    %__MODULE__{entries: entries} = static = drain_live(form)
    %{static | entries: reversed ++ entries}
  end

  @doc false
  # Parses a `multipart/form-data` body into a form that a coordinator
  # process backs: the step of `formData()` of the Fetch Standard for a
  # multipart body. See `Web.Request.form_data/1`.
  #
  # Raises `Web.TypeError` for a boundary that is empty or longer than 70
  # bytes: RFC 2046, section 5.1.1, gives a boundary of 1 to 70
  # characters, and each character is ASCII.
  #
  # Only the parser uses the boundary of the body. The new form gets a new
  # random boundary for its encoding, as `new/0`: the Fetch Standard
  # encodes each form with a new boundary. The sender chose the boundary
  # of the body. With that boundary, a field value with a line that starts
  # with "--" and the boundary becomes a new part when a server sends the
  # form again.
  @spec parse(Web.ReadableStream.t() | binary() | iodata(), String.t(), keyword()) :: t()
  def parse(stream_or_binary, boundary, opts \\ []) do
    normalized_boundary = normalize_boundary(boundary)
    # The parser takes the lock of the stream process in its start.
    source = Web.ReadableStream.__from__(stream_or_binary)

    case Parser.start_link(source, normalized_boundary, opts) do
      {:ok, pid} ->
        :ok = Parser.await_ready(pid)
        %__MODULE__{boundary: default_boundary(), coordinator: pid}

      {:error, %Web.TypeError{} = reason} ->
        raise(reason)

      {:error, {:shutdown, reason}} ->
        exit(reason)

      {:error, reason} ->
        exit(reason)
    end
  end

  @doc false
  # Returns `true` if the form can be encoded more than one time: its
  # entries are in memory, and no file has a stream that can be read only
  # one time. A request with such a body can follow a redirect that sends
  # the body again.
  @spec static?(t()) :: boolean()
  def static?(%__MODULE__{coordinator: nil, entries: entries}) do
    Enum.all?(entries, fn
      {_name, %File{stream: stream}} -> is_nil(stream)
      {_name, _value} -> true
    end)
  end

  def static?(%__MODULE__{}), do: false

  @doc false
  # The value of the header `content-type` for the body of the form.
  @spec content_type(t()) :: String.t()
  def content_type(%__MODULE__{boundary: boundary}) do
    "multipart/form-data; boundary=" <> boundary
  end

  # The entry of `append/4`: the name becomes a string first, then the
  # value, as the steps of the Standard.
  defp new_entry(name, value, filename) do
    normalized_name = usv_string(name)
    {normalized_name, normalize_value(value, filename)}
  end

  # The steps "create an entry" of the XMLHttpRequest Standard. A blob that
  # is not a file becomes a new File object with the same bytes and the name
  # "blob". A file name that the caller gives makes a new File object with
  # the same bytes and that name. The new file keeps the type and the time
  # of the last change.
  defp normalize_value(%File{} = file, nil), do: file

  defp normalize_value(%File{} = file, filename),
    do: %{file | id: make_ref(), name: usv_string(filename)}

  defp normalize_value(%Web.Blob{} = blob, filename),
    do: File.new(blob.parts, usv_string(filename || "blob"), type: blob.type)

  defp normalize_value(value, nil), do: usv_string(value)

  defp normalize_value(value, _filename) do
    raise Web.TypeError,
          "The value of an entry with a file name must be a Blob, not #{inspect(value)}."
  end

  # The conversion of Web IDL to a `USVString`: `nil` is the JavaScript
  # `null`, which becomes the text "null". A sequence of bytes that is not
  # valid UTF-8 becomes U+FFFD, as the parser of a body does (see
  # `utf8_decode_without_bom/1`): thus `append/4` and a parse give the same
  # entries, and the encoding of the form sends valid UTF-8.
  defp usv_string(nil), do: "null"
  defp usv_string(value), do: value |> to_string() |> replace_invalid()

  defp replace_invalid(text),
    do: if(String.valid?(text), do: text, else: String.replace_invalid(text, "\uFFFD"))

  # A live form reads the rest of its body, and its parser stops: the form
  # has its entries in memory, and no process. A change of the form
  # (`append/4`, `set/4`, `delete/2`, and `Enum.into/2`) does this first. A
  # form with no process stays as it is.
  defp drain_live(%__MODULE__{coordinator: pid} = form) when is_pid(pid) do
    entries = Parser.materialize(pid)
    %{form | entries: :lists.reverse(entries), coordinator: nil}
  end

  defp drain_live(%__MODULE__{} = form), do: form

  # The parser keeps the bytes of one delimiter from each chunk, and scans
  # them again with the next chunk. The limit of RFC 2046 thus also limits
  # this work.
  #
  # The boundary is the value of the parameter, with no change, as the
  # Fetch Standard specifies: a space in a quoted value stays. RFC 2046
  # does not permit a space as the last character.
  @max_boundary_size 70

  defp normalize_boundary(boundary) do
    normalized = to_string(boundary)

    cond do
      byte_size(normalized) not in 1..@max_boundary_size ->
        raise Web.TypeError,
              "The boundary of a multipart/form-data body must have 1 to " <>
                "#{@max_boundary_size} bytes, not #{byte_size(normalized)}."

      :binary.last(normalized) == ?\s ->
        raise Web.TypeError,
              "The boundary of a multipart/form-data body must not end with a space."

      true ->
        normalized
    end
  end

  defp default_boundary do
    suffix =
      16
      |> :crypto.strong_rand_bytes()
      |> Base.encode16(case: :lower)

    "----web-" <> suffix
  end

  defmodule Parser do
    @moduledoc false
    @behaviour :gen_statem

    alias Web.AbortSignal
    alias Web.AsyncContext.Snapshot
    alias Web.File
    alias Web.FormData.Encoder
    alias Web.Internal.Bytes
    alias Web.ReadableStream
    alias Web.TypeError

    @header_separator "\r\n\r\n"

    # The parser hibernates when it gets no message for this time: the
    # garbage collection then frees the memory of the reads, also the
    # binaries of the body that the garbage refers to. A hibernation after
    # each call collects all the entries each time: an iteration of many
    # entries then does work that grows as the square of their number.
    @hibernate_after 1_000

    # The limit of the header section of one part: the limit of the header
    # section of an HTTP/1.1 response of the library.
    @default_max_header_size 262_144

    # The setting `form_data_max_header_size`: a positive integer, or
    # `:infinity`. Raises `ArgumentError` for a different value.
    defp max_header_size! do
      case Application.get_env(:web, :form_data_max_header_size, @default_max_header_size) do
        size when (is_integer(size) and size > 0) or size == :infinity ->
          size

        size ->
          raise ArgumentError,
                "The setting :form_data_max_header_size of :web must be a positive " <>
                  "integer or :infinity, got: #{inspect(size)}"
      end
    end

    # The parser reads the setting when it starts, in the calling process.
    def start_link(source, boundary, opts \\ []) do
      opts = Keyword.put_new_lazy(opts, :max_header_size, &max_header_size!/0)
      caller = self()
      owner = Keyword.get(opts, :owner, self())
      reply_ref = make_ref()
      snapshot = Snapshot.new()

      {_owner_pid, owner_ref} =
        spawn_monitor(fn ->
          start_link_owner(caller, owner, reply_ref, source, boundary, opts, snapshot)
        end)

      receive do
        {^reply_ref, result} ->
          Process.demonitor(owner_ref, [:flush])
          result

        {:DOWN, ^owner_ref, :process, _pid, reason} ->
          {:error, normalize_call_exit(reason)}
      end
    end

    def await_ready(pid) do
      pid
      |> call(:await_ready)
      |> then(&unwrap!(:await_ready, &1))
    end

    def get(pid, name) do
      pid
      |> call({:get, name})
      |> then(&unwrap!(:value, &1))
    end

    def get_all(pid, name) do
      pid
      |> call({:get_all, name})
      |> then(&unwrap!(:value, &1))
    end

    def has?(pid, name) do
      pid
      |> call({:has, name})
      |> then(&unwrap!(:value, &1))
    end

    def entries(pid) do
      pid
      |> call(:entries)
      |> then(&unwrap!(:value, &1))
    end

    def materialize(pid) do
      pid
      |> call(:materialize)
      |> then(&unwrap!(:value, &1))
    end

    def cancel(pid, reason) do
      _ = call(pid, {:cancel, reason})
      :ok
    end

    # A parser that stopped cannot give the rest of the file part: the
    # stream gets an error, not an end. A part that is complete has its end
    # in the stream: the parser sets the flag `complete` of the part before
    # the end. Thus a pull that the stream started before the end does not
    # put the stream in the errored state, which would discard its queue,
    # also when the parser stopped after the end, for example after a change
    # of the form.
    def child_pull(pid, part_id, complete, controller) do
      case call(pid, {:pull_file, part_id, controller}) do
        {:error, reason} ->
          if :atomics.get(complete, 1) == 0,
            do: ReadableStream.error(controller.pid, file_error(reason))

        _ ->
          :ok
      end

      :ok
    end

    def child_cancel(pid, part_id, reason) do
      _ = call(pid, {:cancel_file, part_id, reason})
      :ok
    end

    def next_entry(pid, index) do
      pid
      |> call({:next_entry, index})
      |> then(&unwrap!(:next_entry, &1))
    end

    defp start_link_owner(caller, owner, reply_ref, source, boundary, opts, snapshot) do
      Process.flag(:trap_exit, true)
      owner_ref = Process.monitor(owner)
      Snapshot.restore(snapshot)

      init_args = {source, boundary, Keyword.put(opts, :owner, owner), snapshot, self()}

      case :gen_statem.start_link(__MODULE__, init_args, hibernate_after: @hibernate_after) do
        {:ok, pid} = result ->
          send(caller, {reply_ref, result})
          owner_loop(pid, owner, owner_ref)

        {:error, reason} = result ->
          send(caller, {reply_ref, result})
          exit(reason)
      end
    end

    defp owner_loop(pid, owner, owner_ref) do
      receive do
        # The owner of the form stopped, thus the parser stops. The parser
        # traps exits: it does its terminate, which ends its file stream.
        {:DOWN, ^owner_ref, :process, ^owner, _reason} ->
          Process.exit(pid, :shutdown)
          :ok

        {:EXIT, ^pid, _reason} ->
          :ok
      end
    end

    @impl true
    def callback_mode, do: :handle_event_function

    @impl true
    def init({%ReadableStream{} = source, boundary, opts, snapshot, parent}) do
      Process.flag(:message_queue_data, :off_heap)
      # The exit of the parent, the process of the owner, comes as a
      # message: the parser then stops with its terminate.
      Process.flag(:trap_exit, true)
      Snapshot.restore(snapshot)

      struct_snapshot = Keyword.get(opts, :struct_snapshot)

      subscription =
        maybe_bind_ambient_signal(Keyword.get(opts, :signal), snapshot, struct_snapshot)

      case aborted_reason(subscription) do
        nil ->
          data = %{
            parent: parent,
            owner: Keyword.fetch!(opts, :owner),
            source_pid: nil,
            # The reference of the reader lock of the source: the reads
            # name it.
            source_lock: nil,
            source_lock_released?: false,
            signal_subscription: subscription,
            async_context: snapshot,
            boundary: boundary,
            opening_boundary: "--" <> boundary,
            delimiter_prefix: "\r\n--" <> boundary,
            retain_bytes: byte_size("\r\n--" <> boundary) + 1,
            max_header_size: Keyword.fetch!(opts, :max_header_size),
            buffer: "",
            phase: :opening,
            ready?: false,
            # The entries by their index, the number of entries, and the
            # index of the first entry of each name. Thus a parse with many
            # parts does not copy a list for each part.
            entries: %{},
            count: 0,
            first: %{},
            current_field: nil,
            current_file: nil,
            next_part_id: 1,
            materializing?: false,
            # The index of the file that the iteration got, and the process
            # of the stream that the parser made for it, or `nil`.
            iteration_stream: nil
          }

          case lock_source(source) do
            {:ok, {source_pid, lock}} ->
              {:ok, :running, %{data | source_pid: source_pid, source_lock: lock}}

            {:error, :already_locked} ->
              {:stop, TypeError.exception("ReadableStream is already locked")}

            {:error, reason} ->
              {:stop, reason}
          end

        reason ->
          {:stop, {:shutdown, reason}}
      end
    end

    @impl true
    def handle_event({:call, from}, :await_ready, :running, data) do
      serve_query(from, :await_ready, data)
    end

    def handle_event({:call, from}, {:get, name}, :running, data) do
      serve_query(from, {:get, name}, data)
    end

    def handle_event({:call, from}, {:get_all, name}, :running, data) do
      serve_query(from, {:get_all, name}, data)
    end

    def handle_event({:call, from}, {:has, name}, :running, data) do
      serve_query(from, {:has, name}, data)
    end

    def handle_event({:call, from}, :entries, :running, data) do
      serve_query(from, :entries, begin_materialization(data))
    end

    def handle_event({:call, from}, :materialize, :running, data) do
      case ensure_answer(:materialize, begin_materialization(data)) do
        {:reply, entries, done_data} ->
          Enum.each(entries, &hold_file_stream(&1, data.owner))
          {:stop_and_reply, :normal, [{:reply, from, {:ok, entries}}], done_data}

        {:error, reason, next_data} ->
          abort_later(reason, next_data, [{:reply, from, {:error, reason}}])
      end
    end

    def handle_event({:call, from}, {:next_entry, index}, :running, data) do
      data =
        data
        |> maybe_discard_before_index(index)
        |> stop_iteration_stream(index)

      serve_query(from, {:next_entry, index}, data)
    end

    def handle_event({:call, from}, {:cancel, reason}, :running, data) do
      abort_later(reason, data, [{:reply, from, :ok}])
    end

    def handle_event({:call, from}, {:cancel_file, part_id, _reason}, :running, data) do
      data
      |> maybe_mark_file_discard(part_id)
      |> reply_or_stop([{:reply, from, :ok}])
    end

    def handle_event({:call, from}, {:pull_file, part_id, controller}, :running, data) do
      case serve_file_pull(data, part_id, controller) do
        {:ok, next_data} ->
          reply_or_stop(next_data, [{:reply, from, :ok}])

        {:error, reason, next_data} ->
          error_child_stream(controller.pid, reason)
          abort_later(reason, next_data, [{:reply, from, :ok}])
      end
    end

    def handle_event(:internal, {:abort, reason}, :running, data) do
      {:stop, {:shutdown, reason}, data}
    end

    def handle_event(:info, message, :running, data) do
      case abort_reason_from_message(message, data.signal_subscription) do
        {:ok, reason} ->
          abort_later(reason, data)

        :ignore ->
          :keep_state_and_data
      end
    end

    # The parser answers a query in its call: it reads the body until it has
    # the answer. It waits only for the source. See `tla/FormDataParser.tla`.
    defp serve_query(from, request, data) do
      case ensure_answer(request, data) do
        {:reply, reply, next_data} ->
          reply_or_stop(next_data, [{:reply, from, {:ok, reply}}])

        {:error, reason, next_data} ->
          abort_later(reason, next_data, [{:reply, from, {:error, reason}}])
      end
    end

    defp ensure_answer(request, data) do
      case answer(request, data) do
        :need_more ->
          data
          |> advance()
          |> ensure_answer_after_advance(request)

        reply ->
          reply
      end
    end

    defp ensure_answer_after_advance({:ok, next_data}, request),
      do: ensure_answer(request, next_data)

    # The parser stops in a file part that no reader pulls. A query that
    # needs a later entry does not wait for a reader of the file: the process
    # that holds the file can be the caller, which waits for the answer. The
    # parser keeps the rest of the bytes of the part, thus the file keeps
    # its bytes, as in the Standard: see `buffer_file_part/1`.
    defp ensure_answer_after_advance({:blocked, next_data}, request) do
      case answer(request, next_data) do
        :need_more -> ensure_answer(request, buffer_file_part(next_data))
        reply -> reply
      end
    end

    defp ensure_answer_after_advance({:error, reason, next_data}, _request),
      do: {:error, reason, next_data}

    # The answer of a query with the entries that the parse found, or
    # `:need_more`. A caller that gets the file of the part that the parser
    # reads gets the stream of the file: see `take_entry/3`.
    defp answer(request, data) do
      case maybe_reply(request, data) do
        {:entry, index, kind} ->
          {entry, next_data} = take_entry(data, index, kind)
          {:reply, entry_reply(kind, entry), next_data}

        {:reply, reply} ->
          {:reply, reply, data}

        :need_more ->
          :need_more
      end
    end

    defp entry_reply(:next_entry, entry), do: {:found, entry}
    defp entry_reply(:get, {_name, value}), do: value

    defp reply_or_stop(data, reply_actions) do
      {:keep_state, data, reply_actions}
    end

    defp maybe_reply({:next_entry, index}, data) do
      cond do
        index < data.count -> {:entry, index, :next_entry}
        data.phase == :done -> {:reply, :done}
        true -> :need_more
      end
    end

    defp maybe_reply(:await_ready, %{ready?: true}), do: {:reply, :ok}

    defp maybe_reply({:get, name}, data) do
      case data.first do
        %{^name => index} -> {:entry, index, :get}
        _first when data.phase == :done -> {:reply, nil}
        _first -> :need_more
      end
    end

    defp maybe_reply({:has, name}, data) do
      cond do
        Map.has_key?(data.first, name) -> {:reply, true}
        data.phase == :done -> {:reply, false}
        true -> :need_more
      end
    end

    defp maybe_reply({:get_all, name}, %{phase: :done} = data) do
      values = for {^name, value} <- entry_list(data), do: value
      {:reply, values}
    end

    defp maybe_reply(:entries, %{phase: :done} = data), do: {:reply, entry_list(data)}
    defp maybe_reply(:materialize, %{phase: :done} = data), do: {:reply, entry_list(data)}
    defp maybe_reply(_request, _data), do: :need_more

    # The entries in the sequence of the body.
    defp entry_list(%{count: count, entries: entries}) do
      for index <- 0..(count - 1)//1, do: Map.fetch!(entries, index)
    end

    defp add_entry(data, name, value) do
      index = data.count

      %{
        data
        | entries: Map.put(data.entries, index, {name, value}),
          count: index + 1,
          first: Map.put_new(data.first, name, index)
      }
    end

    # A caller gets an entry. The file of the part that the parser reads has
    # no stream while no caller has it: the stream, and its process, start
    # now. A file part that a query goes past, and that no caller got, thus
    # has no process: see `buffer_file_part/1`.
    defp take_entry(
           %{current_file: %{entry_index: index, stream_pid: nil, mode: :await_pull}} = data,
           index,
           kind
         ) do
      %{current_file: current_file, entries: %{^index => {name, _file}}} = data
      {file, next_file} = start_file_stream(current_file, data.async_context)
      entry = {name, file}

      next_data = %{
        data
        | entries: Map.put(data.entries, index, entry),
          current_file: next_file,
          iteration_stream: iteration_stream(kind, index, next_file, data)
      }

      {entry, next_data}
    end

    defp take_entry(data, index, _kind), do: {Map.fetch!(data.entries, index), data}

    defp iteration_stream(:next_entry, index, file, _data), do: {index, file.stream_pid}
    defp iteration_stream(_kind, _index, _file, data), do: data.iteration_stream

    defp advance(%{phase: :done} = data), do: {:ok, data}

    defp advance(%{phase: :opening} = data) do
      case consume_opening_boundary(data) do
        {:ok, next_data} -> advance(next_data)
        {:error, reason, next_data} -> {:error, reason, next_data}
      end
    end

    defp advance(%{phase: :headers} = data) do
      case consume_headers(data) do
        {:ok, %{current_file: %{mode: :await_pull}} = next_data} -> {:blocked, next_data}
        {:ok, next_data} -> advance(next_data)
        {:error, reason, next_data} -> {:error, reason, next_data}
      end
    end

    defp advance(%{phase: :field} = data) do
      case consume_field_body(data) do
        {:ok, next_data} -> advance(next_data)
        {:error, reason, next_data} -> {:error, reason, next_data}
      end
    end

    defp advance(%{phase: :file, current_file: %{mode: :await_pull}} = data), do: {:blocked, data}

    defp advance(%{phase: :file} = data) do
      case read_file_body(data) do
        {:ok, next_data} -> advance(next_data)
        {:error, reason, next_data} -> {:error, reason, next_data}
      end
    end

    defp consume_opening_boundary(data) do
      needed = byte_size(data.opening_boundary) + 2

      case byte_size(data.buffer) < needed do
        true -> read_opening_boundary(data)
        false -> parse_opening_boundary(data)
      end
    end

    # The header section of a part ends at the first empty line. The search
    # starts at `from`: the bytes before it have no end of the section. Thus
    # a body in many small chunks does not make the parser scan the same
    # bytes again for each chunk.
    defp consume_headers(data, from \\ 0) do
      size = byte_size(data.buffer)

      case :binary.match(data.buffer, @header_separator, scope: {from, size - from}) do
        {header_end, _length} when header_end > data.max_header_size ->
          header_size_error(data)

        {header_end, header_len} ->
          headers_binary = binary_part(data.buffer, 0, header_end)
          rest_offset = header_end + header_len
          rest = binary_part(data.buffer, rest_offset, size - rest_offset)

          case parse_part_headers(headers_binary) do
            {:ok, part_info} -> consume_part_headers(data, rest, part_info)
            {:error, reason} -> {:error, reason, data}
          end

        # The end of the section can start in the last 3 bytes. When it
        # starts after the limit, the section is too large: the parser
        # does not wait for it.
        :nomatch when size - 3 > data.max_header_size ->
          header_size_error(data)

        :nomatch ->
          continue_after_read(
            data,
            &consume_headers(&1, max(size - 3, 0)),
            "Malformed multipart body: part headers are incomplete"
          )
      end
    end

    defp header_size_error(data) do
      malformed(
        "Malformed multipart body: the header section of a part is larger than " <>
          "#{data.max_header_size} bytes",
        data
      )
    end

    defp consume_field_body(%{current_field: current_field} = data) do
      case scan_body(data.buffer, data.delimiter_prefix, data.retain_bytes) do
        {:data, emit, rest} ->
          updated_field = %{current_field | chunks: [current_field.chunks | [emit]]}

          continue_after_read(
            %{data | buffer: rest, current_field: updated_field},
            &consume_field_body/1,
            "Malformed multipart body: missing closing boundary"
          )

        {:boundary, emit, rest, transition} ->
          value = utf8_decode_without_bom(IO.iodata_to_binary([current_field.chunks, emit]))

          next_data =
            data
            |> add_entry(current_field.name, value)
            |> Map.put(:current_field, nil)
            |> Map.put(:ready?, true)
            |> transition_after_boundary(rest, transition)

          {:ok, next_data}

        :need_more ->
          continue_after_read(
            data,
            &consume_field_body/1,
            "Malformed multipart body: missing closing boundary"
          )
      end
    end

    defp serve_file_pull(
           %{phase: :file, current_file: %{id: part_id, mode: :await_pull}} = data,
           part_id,
           controller
         ) do
      produce_file_chunk(data, controller)
    end

    defp serve_file_pull(
           %{current_file: %{id: part_id, mode: :discard}} = data,
           part_id,
           controller
         ) do
      close_pull_controller(controller)
      {:ok, data}
    end

    defp serve_file_pull(data, _part_id, controller) do
      close_pull_controller(controller)
      {:ok, data}
    end

    defp produce_file_chunk(data, controller) do
      case scan_body(data.buffer, data.delimiter_prefix, data.retain_bytes) do
        {:data, emit, rest} ->
          ReadableStream.enqueue(controller.pid, Web.Uint8Array.from(emit))
          {:ok, bump_file_size(%{data | buffer: rest}, byte_size(emit))}

        {:boundary, emit, rest, transition} ->
          next_data = bump_file_size(data, byte_size(emit))

          if emit != "" do
            ReadableStream.enqueue(controller.pid, Web.Uint8Array.from(emit))
          end

          end_file_stream(next_data.current_file)
          {:ok, finalize_file_part(next_data, rest, transition)}

        :need_more ->
          continue_after_read(
            data,
            &produce_file_chunk(&1, controller),
            "Malformed multipart body: missing closing boundary"
          )
      end
    end

    # The parser reads the rest of a file part that no reader pulls. The
    # mode of the part tells where the bytes go: `:discard` drops them,
    # `:buffer` puts them in the queue of the file stream, and `:collect`
    # keeps them for a file with its bytes in memory.
    defp read_file_body(data) do
      case scan_body(data.buffer, data.delimiter_prefix, data.retain_bytes) do
        {:data, emit, rest} ->
          continue_after_read(
            take_file_bytes(%{data | buffer: rest}, emit),
            &read_file_body/1,
            "Malformed multipart body: missing closing boundary"
          )

        {:boundary, emit, rest, transition} ->
          next_data = take_file_bytes(data, emit)
          end_file_stream(next_data.current_file)
          {:ok, finalize_file_part(next_data, rest, transition)}

        :need_more ->
          continue_after_read(
            data,
            &read_file_body/1,
            "Malformed multipart body: missing closing boundary"
          )
      end
    end

    defp take_file_bytes(%{current_file: %{mode: :buffer} = current_file} = data, emit) do
      if emit != "" do
        ReadableStream.enqueue(current_file.stream_pid, Web.Uint8Array.from(emit))
      end

      bump_file_size(data, byte_size(emit))
    end

    defp take_file_bytes(%{current_file: %{mode: :collect} = current_file} = data, emit) do
      current_file = %{current_file | chunks: [current_file.chunks | emit]}
      bump_file_size(%{data | current_file: current_file}, byte_size(emit))
    end

    defp take_file_bytes(data, emit), do: bump_file_size(data, byte_size(emit))

    # The end of a file stream that has each byte of its part. The flag
    # `complete` comes first: see `child_pull/4`.
    defp end_file_stream(%{mode: mode} = current_file) when mode in [:await_pull, :buffer] do
      :atomics.put(current_file.complete, 1, 1)
      ReadableStream.close(current_file.stream_pid)
    end

    defp end_file_stream(_current_file), do: :ok

    defp finalize_file_part(%{current_file: current_file} = data, rest, transition) do
      index = current_file.entry_index
      %{^index => {field_name, _old_value}} = data.entries
      updated_entries = Map.put(data.entries, index, {field_name, finished_file(current_file)})

      data
      |> Map.put(:entries, updated_entries)
      |> Map.put(:current_file, nil)
      |> transition_after_boundary(rest, transition)
    end

    # The file of a part that is complete. A file of the mode `:collect` has
    # its bytes in memory, as a file of the File API. Each other file keeps
    # its stream.
    defp finished_file(%{mode: :collect} = current_file) do
      bytes = IO.iodata_to_binary(current_file.chunks)
      %{current_file.file | parts: [bytes], size: current_file.size}
    end

    defp finished_file(current_file), do: %{current_file.file | size: current_file.size}

    defp transition_after_boundary(data, _rest, :final) do
      data
      |> Map.put(:buffer, "")
      |> mark_done()
    end

    defp transition_after_boundary(data, rest, :part) do
      %{data | buffer: rest, phase: :headers}
    end

    defp mark_done(data) do
      data
      |> release_source_lock()
      |> Map.put(:phase, :done)
      |> Map.put(:ready?, true)
      |> Map.put(:materializing?, false)
    end

    defp bump_file_size(%{current_file: current_file} = data, increment) do
      %{data | current_file: %{current_file | size: current_file.size + increment}}
    end

    defp maybe_mark_file_discard(%{current_file: %{id: part_id} = current_file} = data, part_id) do
      %{data | current_file: %{current_file | mode: :discard}}
    end

    defp maybe_mark_file_discard(data, _part_id), do: data

    # The iteration discards a file part that no reader read, when it asks
    # for a later entry. The iteration got the file, thus the file has its
    # stream.
    defp maybe_discard_before_index(
           %{
             phase: :file,
             current_file: %{entry_index: ei, mode: :await_pull, stream_pid: pid} = cf
           } = data,
           index
         )
         when ei < index and is_pid(pid) do
      discard_child_stream(cf.stream_pid, discard_error())
      %{data | current_file: %{cf | mode: :discard}}
    end

    defp maybe_discard_before_index(data, _index), do: data

    # The iteration goes past the file that it got, also when the part of
    # the file is complete. The stream that the parser made for the
    # iteration stops: a file that the iteration gave does not keep a
    # process. Thus the number of the processes of a parse does not grow
    # with the number of the file parts. A reader that did not read all the
    # file gets an error.
    defp stop_iteration_stream(%{iteration_stream: {ei, stream_pid}} = data, index)
         when ei < index do
      discard_child_stream(stream_pid, discard_error())
      %{data | iteration_stream: nil}
    end

    defp stop_iteration_stream(data, _index), do: data

    defp discard_error do
      TypeError.exception("The file part is not complete: a read of its form went past it.")
    end

    # A change of the form reads the rest of the body, and keeps the bytes of
    # each file: see `buffer_file_part/1`. Each later file part gets its
    # bytes in memory: see `build_file_entry/4`.
    defp begin_materialization(%{materializing?: true} = data), do: data

    defp begin_materialization(%{current_file: %{mode: :await_pull}} = data) do
      %{buffer_file_part(data) | materializing?: true}
    end

    defp begin_materialization(data), do: %{data | materializing?: true}

    # A query goes past the file part that the parser reads, and the file
    # keeps the rest of its bytes. A file that a caller got has a stream
    # that a process can hold: the parser puts the bytes in the queue of
    # that stream. A file that no caller got has no stream: the parser
    # keeps the bytes in memory, and the file has them as a file of the File
    # API. Thus such a file part starts no process.
    defp buffer_file_part(%{current_file: %{stream_pid: nil} = current_file} = data),
      do: %{data | current_file: %{current_file | mode: :collect, chunks: []}}

    defp buffer_file_part(%{current_file: current_file} = data),
      do: %{data | current_file: %{current_file | mode: :buffer}}

    # The value of a field is the UTF-8 decode without BOM of its bytes, as
    # the steps of `formData()` of the Fetch Standard specify: each
    # sequence of bytes that is not valid UTF-8 becomes U+FFFD, and a byte
    # order mark stays.
    defp utf8_decode_without_bom(bytes) do
      if String.valid?(bytes), do: bytes, else: String.replace_invalid(bytes, "\uFFFD")
    end

    # Finds the first delimiter in the buffer: "\r\n--" and the boundary,
    # and then "--" (the close delimiter) or "\r\n". The bytes before it are
    # data of the part. A match with other bytes after it is data: the scan
    # goes on after it, in the same buffer, before the parser reads more.
    # Thus the result does not depend on the chunks of the body.
    defp scan_body(buffer, delimiter_prefix, retain_bytes, from \\ 0) do
      size = byte_size(buffer)

      :binary.match(buffer, delimiter_prefix, scope: {from, size - from})
      |> scan_body_match(buffer, delimiter_prefix, retain_bytes)
    end

    defp scan_body_match(:nomatch, buffer, _delimiter_prefix, retain_bytes),
      do: emit_without_boundary(buffer, retain_bytes)

    defp scan_body_match({match_start, prefix_size}, buffer, delimiter_prefix, retain_bytes) do
      after_prefix_start = match_start + prefix_size

      case byte_size(buffer) - after_prefix_start do
        bytes when bytes < 2 and match_start > 0 ->
          emit_before_match(buffer, match_start)

        bytes when bytes < 2 ->
          :need_more

        _bytes ->
          case classify_boundary_match(buffer, match_start, after_prefix_start) do
            :data -> scan_body(buffer, delimiter_prefix, retain_bytes, match_start + 1)
            boundary -> boundary
          end
      end
    end

    # A header section with bytes that are not UTF-8 is not valid: the name
    # of an entry, and the name of a file, must be text. The parse fails
    # with a `TypeError`, as each failure of `formData()` in the Fetch
    # Standard.
    defp parse_part_headers(headers_binary) do
      if String.valid?(headers_binary) do
        parse_valid_part_headers(headers_binary)
      else
        {:error, TypeError.exception("Malformed multipart body: a part header is not UTF-8")}
      end
    end

    defp parse_valid_part_headers(headers_binary) do
      headers =
        headers_binary
        |> String.split("\r\n", trim: true)
        |> Enum.reduce_while(%{}, fn line, acc ->
          case String.split(line, ":", parts: 2) do
            [name, value] ->
              {:cont, Map.put(acc, String.downcase(String.trim(name)), String.trim(value))}

            _ ->
              {:halt,
               {:error, TypeError.exception("Malformed multipart body: invalid header line")}}
          end
        end)

      case headers do
        {:error, %TypeError{} = reason} ->
          {:error, reason}

        # The steps of `formData()` of the Fetch Standard: the type of a
        # file is the value of the header `Content-Type` of the part, or
        # `text/plain` when the part has no such header.
        headers when is_map(headers) ->
          with disposition when is_binary(disposition) <-
                 Map.get(headers, "content-disposition") ||
                   {:error,
                    TypeError.exception("Malformed multipart body: missing content-disposition")},
               {:ok, %{name: name, filename: filename}} <- parse_content_disposition(disposition) do
            {:ok, build_part_info(name, filename, Map.get(headers, "content-type", "text/plain"))}
          else
            {:error, %TypeError{} = reason} -> {:error, reason}
          end
      end
    end

    defp parse_content_disposition(value) do
      [type | _] = String.split(value, ";", parts: 2)

      case String.downcase(String.trim(type)) do
        "form-data" ->
          parse_form_data_disposition(value)

        _other ->
          {:error, TypeError.exception("Malformed multipart body: missing form-data disposition")}
      end
    end

    # The value of a parameter is a token, or text in quotation marks.
    #
    # A browser does not escape a backslash in such text: the HTML Standard
    # escapes only a line feed, a carriage return, and a quotation mark, with
    # a percent sign. Thus a backslash stays as it is, and a file name such
    # as `C:\dir\file.txt` is not changed. Some other clients escape a
    # quotation mark with a backslash. Thus a quotation mark after a
    # backslash is part of the text, unless the parameter ends there.
    #
    # A name with "*" at its end, for example `filename*` of RFC 8187, is a
    # different name: the parser does not decode its value, and the form
    # uses only `name` and `filename`. RFC 7578, section 4.2, says that
    # `filename*` must not be used in multipart/form-data, and the
    # multipart/form-data parser of the Fetch Standard does not read it.
    defp parse_disposition_params(value) do
      ~r/;\s*([!#$%&'*+\-.^_`|~0-9A-Za-z]+)\s*=\s*("(?:[^"]|(?<=\\)"(?!\s*(?:;|\z)))*"|[^;]*)/u
      |> Regex.scan(value, capture: :all_but_first)
      |> Enum.reduce(%{}, fn [name, raw_value], acc ->
        Map.put(acc, String.downcase(name), decode_param(raw_value))
      end)
    end

    defp decode_param(raw_value) do
      value = String.trim(raw_value)

      if String.starts_with?(value, "\"") and String.ends_with?(value, "\"") and
           byte_size(value) >= 2 do
        value
        |> binary_part(1, byte_size(value) - 2)
        |> String.replace("\\\"", "\"")
      else
        value
      end
    end

    # A read of the source. The parser waits for the source, and it takes a
    # cancel of the form, an abort of its signal, and the stop of its owner
    # while it waits: a source that stalls does not keep them. See
    # `tla/FormDataParser.tla`.
    defp read_more(data) do
      source = data.source_pid
      monitor = Process.monitor(source)
      send(source, {:"$gen_call", {self(), monitor}, {:read, data.source_lock}})

      case await_read(data, monitor) do
        {:reply, reply} ->
          Process.demonitor(monitor, [:flush])
          read_reply(reply, data)

        {:stop, reason} ->
          Process.demonitor(monitor, [:flush])
          {:error, reason, data}
      end
    end

    defp await_read(data, monitor) do
      receive do
        {^monitor, reply} ->
          {:reply, reply}

        # A source that stopped gives the reply of `Web.Stream.call/3` for a
        # stream that is gone.
        {:DOWN, ^monitor, :process, _pid, _reason} ->
          {:reply, {:error, :not_locked_by_reader}}

        {:"$gen_call", from, {:cancel, reason}} ->
          :gen_statem.reply(from, :ok)
          {:stop, reason}

        {:EXIT, parent, _reason} when parent == data.parent ->
          {:stop, gone_error()}

        message when elem(message, 0) in [:abort, :DOWN] ->
          case abort_reason_from_message(message, data.signal_subscription) do
            {:ok, reason} -> {:stop, reason}
            :ignore -> await_read(data, monitor)
          end
      end
    end

    defp read_reply(reply, data) do
      case reply do
        {:ok, chunk} ->
          case normalize_chunk(chunk) do
            {:ok, binary} -> {:ok, %{data | buffer: data.buffer <> binary}}
            {:error, reason} -> {:error, reason, data}
          end

        :done ->
          {:done, data}

        {:error, {:errored, reason}} ->
          {:error, reason, data}

        {:error, reason} ->
          {:error, reason, data}
      end
    end

    # The error of a call to a parser that stopped, and of the stop of its
    # owner.
    defp gone_error do
      TypeError.exception(
        "The form data is not available. Its body ended, or its parser stopped."
      )
    end

    defp normalize_chunk(chunk) do
      case Bytes.to_binary(chunk) do
        {:ok, binary} ->
          {:ok, binary}

        :error ->
          {:error,
           TypeError.exception("Multipart stream chunk must be binary, Uint8Array, or iodata")}
      end
    end

    defp malformed(message, data), do: {:error, TypeError.exception(message), data}

    defp continue_after_read(data, continue_fun, eof_message) do
      case read_more(data) do
        {:ok, next_data} -> continue_fun.(next_data)
        {:done, next_data} -> malformed(eof_message, next_data)
        {:error, reason, next_data} -> {:error, reason, next_data}
      end
    end

    # The parser is a process that runs at the same time as a cancel of the
    # file stream. Thus it uses the functions with no check: a chunk or a
    # close for a stream that is closed has no effect.
    defp close_pull_controller(controller) do
      ReadableStream.close(controller.pid)
    end

    # The parser stops after a change of the form. The owner of the form
    # gets each file stream that the parser made: a stream stays while its
    # owner is alive, thus the stream of a file of the new form keeps the
    # bytes in its queue. See "Lifetime" in `Web.Stream`.
    defp hold_file_stream({_name, %File{stream: %ReadableStream{controller_pid: pid}}}, owner),
      do: Web.Stream.__usual_cast__(pid, {:adopt, owner})

    defp hold_file_stream(_entry, _owner), do: :ok

    defp subscribe_signal(signal) do
      case AbortSignal.subscribe(signal) do
        {:ok, subscription} ->
          subscription

        {:error, :aborted} ->
          %{
            type: :token,
            token: make_ref(),
            aborted: true,
            reason: AbortSignal.__end_reason__(signal)
          }
      end
    end

    defp maybe_bind_ambient_signal(explicit, site_snapshot, struct_snapshot) do
      struct_ambient = struct_snapshot && struct_snapshot.ambient_signal

      # Collect all distinct non-nil signals so either can trigger abort.
      signals =
        [explicit, struct_ambient, site_snapshot.ambient_signal]
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      case signals do
        [] -> nil
        [single] -> subscribe_signal(single)
        multiple -> Enum.map(multiple, &subscribe_signal/1)
      end
    end

    defp aborted_reason(nil), do: nil

    defp aborted_reason(subscriptions) when is_list(subscriptions) do
      Enum.find_value(subscriptions, fn
        %{aborted: true, reason: reason} -> reason
        _ -> nil
      end)
    end

    defp aborted_reason(%{aborted: true, reason: reason}), do: reason
    defp aborted_reason(_), do: nil

    defp unsubscribe_signal(nil), do: :ok

    defp unsubscribe_signal(subscriptions) when is_list(subscriptions) do
      Enum.each(subscriptions, &unsubscribe_signal/1)
    end

    defp unsubscribe_signal(subscription), do: AbortSignal.unsubscribe(subscription)

    defp abort_reason_from_message(_message, nil), do: :ignore

    defp abort_reason_from_message(_message, []), do: :ignore

    defp abort_reason_from_message(message, [sub | rest]) do
      case abort_reason_from_message(message, sub) do
        :ignore -> abort_reason_from_message(message, rest)
        result -> result
      end
    end

    defp abort_reason_from_message({:abort, ref, reason}, %{type: :abort_signal, ref: ref}),
      do: {:ok, reason}

    defp abort_reason_from_message(
           {:DOWN, monitor_ref, :process, pid, {:shutdown, {:aborted, reason}}},
           %{type: :abort_signal, monitor_ref: monitor_ref, pid: pid}
         ),
         do: {:ok, reason}

    defp abort_reason_from_message(
           {:DOWN, monitor_ref, :process, pid, reason},
           %{type: :abort_signal, monitor_ref: monitor_ref, pid: pid}
         ),
         do: {:ok, reason}

    defp abort_reason_from_message(
           {:DOWN, monitor_ref, :process, pid, reason},
           %{type: :pid, monitor_ref: monitor_ref, pid: pid}
         ),
         do: {:ok, reason}

    defp abort_reason_from_message({:abort, token, reason}, %{type: :token, token: token}),
      do: {:ok, reason}

    defp abort_reason_from_message({:abort, token}, %{type: :token, token: token}),
      do: {:ok, :aborted}

    defp abort_reason_from_message(_message, _subscription), do: :ignore

    defp release_source_lock(%{source_lock_released?: true} = data), do: data

    # The two functions below have no effect on a source that stopped.
    defp release_source_lock(%{source_pid: source_pid} = data) do
      _ = ReadableStream.release_lock(source_pid, data.source_lock)
      %{data | source_lock_released?: true}
    end

    defp maybe_cancel_source(%{source_lock_released?: true}, _reason), do: :ok
    defp maybe_cancel_source(_data, :normal), do: :ok
    defp maybe_cancel_source(_data, nil), do: :ok

    defp maybe_cancel_source(%{source_pid: source_pid}, reason) do
      _outcome = Web.Promise.wait(ReadableStream.__cancel__(source_pid, reason))
      :ok
    end

    # The parser cannot give the rest of the file part: the file stream gets
    # an error, thus its reader does not take a short file as complete. A
    # cancel would close the stream as at the end of the file.
    defp error_child_stream(nil, _reason), do: :ok

    defp error_child_stream(stream_pid, reason) when is_pid(stream_pid) do
      if Process.alive?(stream_pid) do
        ReadableStream.error(stream_pid, file_error(reason))
      end

      :ok
    end

    # A stop with no reason, or the stop of the owner, gives a TypeError.
    # An abort gives its reason, as the body stream of the Fetch Standard.
    defp file_error(reason) when reason in [nil, :normal, :shutdown] do
      TypeError.exception("The file part is not complete: its form stopped.")
    end

    defp file_error(reason), do: reason

    defp discard_child_stream(stream_pid, reason) when is_pid(stream_pid) do
      error_child_stream(stream_pid, reason)

      if Process.alive?(stream_pid) do
        Process.unlink(stream_pid)
        Process.exit(stream_pid, :shutdown)
      end

      :ok
    end

    @impl true
    def terminate(reason, _state, data) do
      normalized_reason = normalize_stop_reason(reason)

      unsubscribe_signal(data.signal_subscription)
      error_child_stream(data.current_file && data.current_file.stream_pid, normalized_reason)
      maybe_cancel_source(data, normalized_reason)
      _ = release_source_lock(data)

      :ok
    end

    defp abort_later(reason, data, actions \\ []) do
      error_child_stream(data.current_file && data.current_file.stream_pid, reason)
      {:keep_state, data, actions ++ [{:next_event, :internal, {:abort, reason}}]}
    end

    defp call(pid, request) do
      :gen_statem.call(pid, request, :infinity)
    catch
      :exit, reason ->
        {:error, normalize_call_exit(reason)}
    end

    # The lock step of a reader: see `ReadableStream.__lock__/2`. A stream
    # that cannot have a process raises a `TypeError`.
    defp lock_source(source) do
      ReadableStream.__lock__(source, &safe_get_reader/1)
    rescue
      error in TypeError -> {:error, error}
    end

    defp safe_get_reader(pid) do
      with {:ok, lock} <- ReadableStream.__get_reader__(pid), do: {:ok, {pid, lock}}
    catch
      :exit, reason ->
        {:error, normalize_call_exit(reason)}
    end

    defp read_opening_boundary(data) do
      case read_more(data) do
        {:ok, next_data} ->
          consume_opening_boundary(next_data)

        {:done, next_data} ->
          malformed("Malformed multipart body: missing opening boundary", next_data)

        {:error, reason, next_data} ->
          {:error, reason, next_data}
      end
    end

    defp parse_opening_boundary(data) do
      opening_size = byte_size(data.opening_boundary)

      case data.buffer do
        <<opening::binary-size(^opening_size), rest::binary>>
        when opening == data.opening_boundary ->
          parse_opening_boundary_rest(data, rest)

        _other ->
          malformed("Malformed multipart body: missing opening boundary", data)
      end
    end

    defp parse_opening_boundary_rest(data, <<"\r\n", tail::binary>>),
      do: {:ok, %{data | buffer: tail, phase: :headers}}

    defp parse_opening_boundary_rest(data, <<"--", _epilogue::binary>>),
      do: {:ok, mark_done(data)}

    defp parse_opening_boundary_rest(data, _rest),
      do: malformed("Malformed multipart body: invalid opening boundary", data)

    defp consume_part_headers(data, rest, {:field, %{name: name}}) do
      {:ok,
       %{
         data
         | buffer: rest,
           phase: :field,
           current_field: %{name: name, chunks: []}
       }}
    end

    defp consume_part_headers(data, rest, {:file, file_info}) do
      part_id = data.next_part_id
      {file, current_file} = build_file_entry(data, file_info, part_id, data.count)

      {:ok,
       %{
         add_entry(data, file_info.name, file)
         | buffer: rest,
           phase: :file,
           ready?: true,
           current_file: current_file,
           next_part_id: part_id + 1
       }}
    end

    # The steps of the multipart/form-data parser of the Fetch Standard: a
    # part with a file name is a new File object with that name and the
    # type of the part. The name of the field is the name of the entry. The
    # bytes come later, from the body.
    #
    # The file has no stream yet: its stream starts when a caller gets the
    # file (see `take_entry/3`). In a change of the form, the parser keeps
    # the bytes of the file in memory.
    defp build_file_entry(data, %{filename: filename, type: type}, part_id, entry_index) do
      file = %{File.new([], filename, type: type) | size: nil}

      current_file = %{
        id: part_id,
        file: file,
        entry_index: entry_index,
        stream_pid: nil,
        mode: if(data.materializing?, do: :collect, else: :await_pull),
        chunks: [],
        size: 0
      }

      {file, current_file}
    end

    # The stream of the file of the part that the parser reads. Its pulls
    # come to the parser.
    defp start_file_stream(current_file, %Snapshot{} = snapshot) do
      coordinator_pid = self()
      part_id = current_file.id
      complete = :atomics.new(1, [])

      stream =
        Snapshot.run(snapshot, fn ->
          ReadableStream.new(%{
            pull: fn controller -> child_pull(coordinator_pid, part_id, complete, controller) end,
            cancel: fn reason -> child_cancel(coordinator_pid, part_id, reason) end
          })
        end)

      file = %{current_file.file | stream: stream}

      next_file =
        current_file
        |> Map.put(:file, file)
        |> Map.put(:stream_pid, stream.controller_pid)
        |> Map.put(:complete, complete)

      {file, next_file}
    end

    defp emit_without_boundary(buffer, retain_bytes) do
      case byte_size(buffer) > retain_bytes do
        true ->
          emit_size = byte_size(buffer) - retain_bytes
          emit_chunk(buffer, emit_size)

        false ->
          :need_more
      end
    end

    defp emit_before_match(buffer, match_start), do: emit_chunk(buffer, match_start)

    defp classify_boundary_match(buffer, match_start, after_prefix_start) do
      case binary_part(buffer, after_prefix_start, 2) do
        "--" -> emit_boundary(buffer, match_start, after_prefix_start, :final)
        "\r\n" -> emit_boundary(buffer, match_start, after_prefix_start, :part)
        _other -> :data
      end
    end

    defp emit_boundary(buffer, match_start, after_prefix_start, transition) do
      emit = binary_part(buffer, 0, match_start)
      rest_start = after_prefix_start + 2
      rest = binary_part(buffer, rest_start, byte_size(buffer) - rest_start)
      {:boundary, emit, rest, transition}
    end

    defp emit_chunk(buffer, emit_size) do
      emit = binary_part(buffer, 0, emit_size)
      rest = binary_part(buffer, emit_size, byte_size(buffer) - emit_size)
      {:data, emit, rest}
    end

    defp build_part_info(name, nil, _content_type), do: {:field, %{name: name}}

    defp build_part_info(name, filename, content_type) do
      {:file, %{name: name, filename: filename, type: content_type}}
    end

    # A name in quotation marks has escapes for a line feed, a carriage
    # return, and a quotation mark, as the HTML Standard specifies for the
    # encoding of a form. The form ignores the parameter `filename*`: a part
    # with only that parameter is a field.
    defp parse_form_data_disposition(value) do
      params = parse_disposition_params(value)
      name = unescape(Map.get(params, "name"))
      filename = unescape(Map.get(params, "filename"))

      # "Parse multipart/form-data headers" of the Fetch Standard: a part
      # with no name is a failure. An empty name (`name=""`) is a name.
      case name do
        nil ->
          {:error, TypeError.exception("Malformed multipart body: missing disposition name")}

        _name ->
          {:ok, %{name: name, filename: filename}}
      end
    end

    defp unescape(nil), do: nil
    defp unescape(text), do: Encoder.unescape(text)

    defp unwrap!(:await_ready, {:ok, :ok}), do: :ok
    defp unwrap!(:value, {:ok, value}), do: value
    defp unwrap!(:next_entry, {:ok, {:found, entry}}), do: {:ok, entry}
    defp unwrap!(:next_entry, {:ok, :done}), do: :done
    defp unwrap!(_kind, {:error, %TypeError{} = reason}), do: raise(reason)
    defp unwrap!(_kind, {:error, reason}), do: exit(reason)

    # The parser stopped before the call: its form is not available, as a
    # stream that is gone (see `Web.Stream.call/3`). A body that fails is a
    # `TypeError` in the Fetch Standard.
    defp normalize_call_exit({reason, {:gen_statem, :call, _args}})
         when reason in [:noproc, :normal, :shutdown, :killed] do
      gone_error()
    end

    defp normalize_call_exit(reason) do
      if is_tuple(reason) and tuple_size(reason) == 2 and is_tuple(elem(reason, 0)) and
           tuple_size(elem(reason, 0)) == 2 and elem(elem(reason, 0), 0) == :shutdown,
         do: elem(elem(reason, 0), 1),
         else: reason
    end

    defp normalize_stop_reason({:shutdown, reason}), do: reason
    defp normalize_stop_reason(:normal), do: nil
    defp normalize_stop_reason(reason), do: reason
  end
end

defimpl Enumerable, for: Web.FormData do
  alias Web.FormData.Parser

  def count(_), do: {:error, __MODULE__}
  def member?(_, _), do: {:error, __MODULE__}
  def slice(_), do: {:error, __MODULE__}

  # Static mode: iterate the in-memory entries list. The list is in the
  # reverse sequence: the map makes the lists of the entries in their
  # sequence.
  def reduce(%Web.FormData{coordinator: nil, entries: entries}, acc, fun) do
    entries
    |> Enum.reduce([], fn {name, value}, pairs -> [[name, value] | pairs] end)
    |> Enumerable.List.reduce(acc, fun)
  end

  # Live mode: stream entries one-by-one via RPC to the coordinator.
  def reduce(%Web.FormData{coordinator: pid}, {:halt, acc}, _fun) when is_pid(pid) do
    {:halted, acc}
  end

  def reduce(%Web.FormData{coordinator: pid} = form, {:suspend, acc}, fun) when is_pid(pid) do
    {:suspended, acc, &reduce(form, &1, fun)}
  end

  def reduce(%Web.FormData{coordinator: pid}, {:cont, acc}, fun) when is_pid(pid) do
    do_reduce(pid, 0, {:cont, acc}, fun)
  end

  defp do_reduce(_pid, _index, {:halt, acc}, _fun), do: {:halted, acc}

  defp do_reduce(pid, index, {:suspend, acc}, fun),
    do: {:suspended, acc, &do_reduce(pid, index, &1, fun)}

  defp do_reduce(pid, index, {:cont, acc}, fun) do
    case Parser.next_entry(pid, index) do
      {:ok, {name, value}} ->
        do_reduce(pid, index + 1, fun.([name, value], acc), fun)

      :done ->
        {:done, acc}
    end
  end
end

defimpl Collectable, for: Web.FormData do
  # The accumulator has the form and the new entries in the reverse
  # sequence. The form gets the new entries in one step at the end: see
  # `Web.FormData.__collect__/3`.
  def into(%Web.FormData{} = original) do
    collector = fn
      acc, {:cont, {name, value}} ->
        Web.FormData.__collect__(acc, name, value)

      acc, {:cont, [name, value]} ->
        Web.FormData.__collect__(acc, name, value)

      _acc, {:cont, other} ->
        raise ArgumentError,
              "Web.FormData collectable expects {name, value} or [name, value], got: #{inspect(other)}"

      acc, :done ->
        Web.FormData.__collected__(acc)

      _acc, :halt ->
        :ok
    end

    {{original, []}, collector}
  end
end

defimpl Inspect, for: Web.FormData do
  # The struct with its entries in their sequence: the private list is in
  # the reverse sequence.
  def inspect(%Web.FormData{entries: entries} = form, opts),
    do: Inspect.Any.inspect(%{form | entries: :lists.reverse(entries)}, opts)
end
