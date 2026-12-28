defmodule Web.Test.QuickJS.Server.Response do
  @moduledoc false

  # A response of the server of WPT, with the writer of `wptserve`
  # (`Response` and `ResponseWriter` in `tools/wptserve/wptserve/response.py`):
  #
  #   * the status line has the message of the handler, or the usual message
  #     of the code;
  #   * the headers keep their names and their sequence, and a name can
  #     have more than one value;
  #   * the writer adds `Server`, `Date`, and, for a body of bytes,
  #     `Content-Length`. With no `Content-Length`, the body ends when the
  #     server closes the connection;
  #   * a handler can write the status and the headers, then the body in
  #     parts, or bytes with no change (`write_raw/2`). A write to a
  #     connection that the client closed returns `false`.
  #
  # The content is bytes, `{:file, bytes}` (a file: no `Content-Length`), or
  # a list of parts: bytes, a function that gives bytes, or `{:sleep, ms}`
  # (the pipe `trickle`).

  defstruct [
    :socket,
    :method,
    status: {200, nil},
    headers: [],
    content: [],
    seen: MapSet.new(),
    status_written: false,
    headers_complete: false,
    content_written: false,
    close: false,
    add_required_headers: true,
    send_body_for_head_request: false
  ]

  @messages %{
    100 => "Continue",
    101 => "Switching Protocols",
    200 => "OK",
    201 => "Created",
    202 => "Accepted",
    203 => "Non-Authoritative Information",
    204 => "No Content",
    205 => "Reset Content",
    206 => "Partial Content",
    300 => "Multiple Choices",
    301 => "Moved Permanently",
    302 => "Found",
    303 => "See Other",
    304 => "Not Modified",
    305 => "Use Proxy",
    307 => "Temporary Redirect",
    400 => "Bad Request",
    401 => "Unauthorized",
    402 => "Payment Required",
    403 => "Forbidden",
    404 => "Not Found",
    405 => "Method Not Allowed",
    406 => "Not Acceptable",
    407 => "Proxy Authentication Required",
    408 => "Request Timeout",
    409 => "Conflict",
    410 => "Gone",
    411 => "Length Required",
    412 => "Precondition Failed",
    413 => "Request Entity Too Large",
    414 => "Request-URI Too Long",
    415 => "Unsupported Media Type",
    416 => "Requested Range Not Satisfiable",
    417 => "Expectation Failed",
    500 => "Internal Server Error",
    501 => "Not Implemented",
    502 => "Bad Gateway",
    503 => "Service Unavailable",
    504 => "Gateway Timeout",
    505 => "HTTP Version Not Supported"
  }

  @doc "A new response for the request of the connection `socket`."
  def new(socket, method), do: %__MODULE__{socket: socket, method: method}

  @doc "Sets the status code, and the message of the status line (or `nil`)."
  def status(%__MODULE__{} = response, code, message \\ nil),
    do: %{response | status: {code, message}}

  @doc "Sets the header `name` to one value, as `response.headers.set`."
  def set_header(%__MODULE__{headers: headers} = response, name, value) do
    key = String.downcase(name)
    entry = {key, name, [bytes(value)]}

    headers =
      if List.keymember?(headers, key, 0),
        do: List.keyreplace(headers, key, 0, entry),
        else: headers ++ [entry]

    %{response | headers: headers}
  end

  @doc "Adds a value to the header `name`, as `response.headers.append`."
  def append_header(%__MODULE__{headers: headers} = response, name, value) do
    key = String.downcase(name)

    case List.keyfind(headers, key, 0) do
      {^key, first_name, values} ->
        entry = {key, first_name, values ++ [bytes(value)]}
        %{response | headers: List.keyreplace(headers, key, 0, entry)}

      nil ->
        set_header(response, name, value)
    end
  end

  @doc "Adds each pair of `pairs` with `append_header/3`, as `response.headers.update`."
  def update_headers(%__MODULE__{} = response, pairs),
    do: Enum.reduce(pairs, response, fn {name, value}, acc -> append_header(acc, name, value) end)

  @doc "The values of the header `name`."
  def get_header(%__MODULE__{headers: headers}, name) do
    case List.keyfind(headers, String.downcase(name), 0) do
      {_key, _name, values} -> values
      nil -> []
    end
  end

  @doc "True when the response has the header `name`."
  def header?(%__MODULE__{} = response, name), do: get_header(response, name) != []

  defp bytes(value) when is_integer(value), do: Integer.to_string(value)
  defp bytes(value) when is_binary(value), do: value

  @doc """
  The error response of `wptserve` (`set_error`): a JSON object with the
  code and the message.
  """
  def set_error(%__MODULE__{} = response, code, message \\ "") do
    data = JSON.encode!(%{"error" => %{"code" => code, "message" => message}})

    %{
      response
      | status: {code, nil},
        headers: [
          {"content-type", "Content-Type", ["application/json"]},
          {"content-length", "Content-Length", [Integer.to_string(byte_size(data))]}
        ],
        content: data
    }
  end

  @doc "Writes the whole response: the status line, the headers, and the body."
  def write(%__MODULE__{} = response) do
    response = write_status_headers(response)

    if response.method != "HEAD" or response.send_body_for_head_request do
      Enum.reduce(parts(response.content), response, fn
        {:sleep, ms}, acc ->
          Process.sleep(ms)
          acc

        part, acc ->
          acc |> write_content(part) |> elem(1)
      end)
    else
      response
    end
  end

  defp parts(content) when is_binary(content), do: [content]
  defp parts({:file, bytes}), do: [bytes]

  defp parts(content) when is_list(content) do
    Enum.flat_map(content, fn
      function when is_function(function, 0) -> [function]
      part -> [part]
    end)
  end

  @doc "Writes the status line and the headers."
  def write_status_headers(%__MODULE__{status: {code, message}} = response) do
    response = write_status(response, code, message)

    response =
      Enum.reduce(response.headers, response, fn {_key, name, values}, acc ->
        Enum.reduce(values, acc, &(write_header(&2, name, &1) |> elem(1)))
      end)

    end_headers(response)
  end

  defp write_status(response, code, message) do
    message = message || Map.get(@messages, code, "")

    {_ok, response} =
      send_bytes(response, ["HTTP/1.1 ", Integer.to_string(code), " ", message, "\r\n"])

    %{response | status_written: true}
  end

  @doc "Writes one header. Writes the status line first when it is not written."
  def write_header(%__MODULE__{} = response, name, value) do
    response =
      if response.status_written, do: response, else: write_status(response, 200, nil)

    response = %{response | seen: MapSet.put(response.seen, String.downcase(name))}
    send_bytes(response, [name, ": ", bytes(value), "\r\n"])
  end

  defp end_headers(response) do
    response =
      if response.add_required_headers, do: write_default_headers(response), else: response

    {_ok, response} = send_bytes(response, "\r\n")

    close = response.close or not MapSet.member?(response.seen, "content-length")
    %{response | headers_complete: true, close: close}
  end

  defp write_default_headers(response) do
    response =
      Enum.reduce([{"Server", "wptserve"}, {"Date", date()}], response, fn {name, value}, acc ->
        if MapSet.member?(acc.seen, String.downcase(name)),
          do: acc,
          else: acc |> write_header(name, value) |> elem(1)
      end)

    if is_binary(response.content) and not MapSet.member?(response.seen, "content-length"),
      do: response |> write_header("Content-Length", byte_size(response.content)) |> elem(1),
      else: response
  end

  defp date, do: Calendar.strftime(DateTime.utc_now(), "%a, %d %b %Y %H:%M:%S GMT")

  @doc """
  Writes a part of the body, as `writer.write_content`. Writes the status
  line and the headers first when they are not written: then the part is
  the whole content, and has a `Content-Length`. Returns `{ok?, response}`.
  """
  def write_content(%__MODULE__{} = response, data) do
    data = if is_function(data, 0), do: data.(), else: data

    response =
      if response.status_written, do: response, else: write_status(response, 200, nil)

    response =
      if response.headers_complete,
        do: response,
        else: end_headers(%{response | content: data})

    write_raw(response, data)
  end

  @doc "Writes bytes with no change. Returns `{ok?, response}`."
  def write_raw(%__MODULE__{} = response, data), do: send_bytes(response, data)

  defp send_bytes(response, data) do
    response = %{response | content_written: true}

    case :gen_tcp.send(response.socket, data) do
      :ok -> {true, response}
      {:error, _reason} -> {false, response}
    end
  end
end
