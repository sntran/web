defmodule Web.Test.QuickJS.Handlers do
  @moduledoc false

  # The Python handlers of WPT that the runner uses, in Elixir. Each clause
  # of `handle/3` does the work of the `main` function of one file, with the
  # same steps, and names the file. The server calls a handler with the
  # request and a new response, as `wptserve` does:
  #
  #   * a handler that writes the response itself returns the response;
  #   * a handler that returns a value (`return headers, content` in Python)
  #     returns `{response, value}`: the value is `nil`, the content,
  #     `{headers, content}`, or `{status, headers, content}`. The status is
  #     a code or `{code, message}`.
  #
  # `:not_found` tells the server that the runner has no handler for the
  # file. The values of the query and of the headers are bytes, as in
  # `wptserve`.

  alias Web.Test.QuickJS.Server
  alias Web.Test.QuickJS.Server.Request
  alias Web.Test.QuickJS.Server.Response
  alias Web.Test.QuickJS.Server.Substitution

  @doc "Runs the handler of the file `path` (from the root of WPT)."
  def handle("service-workers/cache-storage/resources/" <> name, request, response),
    do: cache_storage(name, request, response)

  def handle("xhr/resources/" <> name, request, response), do: xhr(name, request, response)

  def handle("fetch/connection-pool/resources/" <> name, request, response),
    do: connection_pool(name, request, response)

  def handle("fetch/http-cache/resources/http-cache.py", request, response),
    do: http_cache(request, response)

  def handle("fetch/stale-while-revalidate/resources/stale-script.py", request, response),
    do: stale_script(request, response)

  def handle(path, %Request{} = request, %Response{} = response) do
    case path do
      "fetch/api/resources/" <> name -> fetch(name, request, response)
      "fetch/api/request/resources/cache.py" -> cache(request, response)
      "resource-timing/resources/" <> name -> resource_timing(name, request, response)
      "eventsource/resources/" <> name -> event_source(name, request, response)
      "common/redirect.py" -> common_redirect(request, response)
      "websockets/resources/accept-handshake.py" -> accept_handshake(request, response)
      _other -> :not_found
    end
  end

  defp xhr("content-in-chunks.py", request, response), do: content_in_chunks(request, response)
  defp xhr("echo-headers.py", request, response), do: echo_headers(request, response)
  defp xhr("parse-headers.py", request, response), do: parse_headers(request, response)
  defp xhr(_name, _request, _response), do: :not_found

  # ---------------------------------------------------------------------------
  # service-workers/cache-storage/resources/
  # ---------------------------------------------------------------------------

  # fetch-status.py: a response with the status of the query and no body.
  defp cache_storage("fetch-status.py", request, response) do
    {response, {request |> Request.first("status") |> String.to_integer(), [], ""}}
  end

  # vary.py: the header `Vary` of the query. A cookie replaces it: the library
  # keeps no cookies, thus the handler does not have these steps.
  defp cache_storage("vary.py", request, response) do
    case Request.first(request, "vary", "") do
      "" -> {response, "vary response"}
      vary -> {Response.set_header(response, "vary", vary), "vary response"}
    end
  end

  defp cache_storage(_name, _request, _response), do: :not_found

  # ---------------------------------------------------------------------------
  # fetch/api/resources/
  # ---------------------------------------------------------------------------

  # infinite-slow-response.py: a body with no end. The handler writes a byte
  # each 10 ms until a write fails (the client closed the connection) or
  # the stash has a value for `abortKey`. The value of `stateKey` in the
  # stash is "open", then "closed".
  defp fetch("infinite-slow-response.py", request, response) do
    state_key = Request.first(request, "stateKey", "")
    abort_key = Request.first(request, "abortKey", "")
    dir = Request.dir(request)

    if state_key != "", do: stash_write(request, state_key, "open", dir)

    response =
      response
      |> Response.set_header("Content-type", "text/plain")
      |> Response.write_status_headers()

    {_ok, response} = Response.write_raw(response, String.duplicate(".", 2048))
    response = slow_loop(request, response, abort_key, dir)

    if state_key != "", do: stash_write(request, state_key, "closed", dir)
    response
  end

  # stash-put.py
  defp fetch("stash-put.py", request, response) do
    cond do
      request.method == "OPTIONS" ->
        response =
          response
          |> Response.set_header("Access-Control-Allow-Origin", "*")
          |> Response.set_header("Access-Control-Allow-Methods", "*")
          |> Response.set_header("Access-Control-Allow-Headers", "*")

        {response, "done"}

      not Request.has?(request, "disallow_cross_origin") ->
        response = Response.set_header(response, "Access-Control-Allow-Origin", "*")
        stash_put(request, response)

      true ->
        no_cors!(request)
        stash_put(request, response)
    end
  end

  # stash-take.py: a JSON handler.
  defp fetch("stash-take.py", request, response) do
    key = Request.first(request, "key")
    response = Response.set_header(response, "Access-Control-Allow-Origin", "*")
    json_response(response, Server.stash_take(request, key, Request.dir(request)))
  end

  # trickle.py: `count` lines, with a delay of `ms` before the headers and
  # after each line.
  defp fetch("trickle.py", request, response) do
    delay = request |> Request.first("ms", "500") |> number() |> round()
    count = request |> Request.first("count", "50") |> String.to_integer()

    Process.sleep(delay)

    response =
      if Request.has?(request, "notype"),
        do: response,
        else: Response.set_header(response, "Content-type", "text/plain")

    response = Response.write_status_headers(response)
    Process.sleep(delay)

    Enum.reduce(1..count//1, response, fn _index, acc ->
      {_ok, acc} = Response.write_content(acc, "TEST_TRICKLE\n")
      Process.sleep(delay)
      acc
    end)
  end

  # inspect-headers.py: the values of the headers of the query `headers` in
  # the headers `x-request-<name>`.
  defp fetch("inspect-headers.py", request, response) do
    checked =
      if Request.has?(request, "headers"),
        do: request |> Request.first("headers") |> String.split("|"),
        else: []

    headers =
      for name <- checked,
          Request.header?(request, name),
          do: {"x-request-" <> name, Request.header(request, name, "")}

    headers =
      if Request.has?(request, "cors") do
        origin =
          if Request.header?(request, "Origin"),
            do: Request.header(request, "Origin", ""),
            else: "*"

        allow_headers =
          if Request.has?(request, "allow_headers"),
            do: Request.first(request, "allow_headers"),
            else:
              request.headers
              |> Enum.map(&String.downcase(elem(&1, 0)))
              |> Enum.uniq()
              |> Enum.join(", ")

        headers ++
          [
            {"Access-Control-Allow-Origin", origin},
            {"Access-Control-Allow-Credentials", "true"},
            {"Access-Control-Allow-Methods", "GET, POST, HEAD"},
            {"Access-Control-Expose-Headers",
             Enum.map_join(checked, ", ", &("x-request-" <> &1))},
            {"Access-Control-Allow-Headers", allow_headers}
          ]
      else
        headers
      end

    {response, {headers ++ [{"content-type", "text/plain"}], ""}}
  end

  # echo-content.py: the body of the request.
  defp fetch("echo-content.py", request, response) do
    headers = [
      {"X-Request-Method", request.method},
      {"X-Request-Content-Length", Request.header(request, "Content-Length", "NO")},
      {"X-Request-Content-Type", Request.header(request, "Content-Type", "NO")},
      {"Content-Type", "text/plain"}
    ]

    {response, {headers, request.body}}
  end

  # echo-header-bytes.py: the bytes of each header of the query `headers`,
  # in hexadecimal.
  defp fetch("echo-header-bytes.py", request, response) do
    body =
      request
      |> Request.first("headers")
      |> String.split("|")
      |> Enum.map_join("\n", fn name ->
        name <> ": " <> Base.encode16(Request.header(request, name, ""), case: :lower)
      end)

    {response, {[{"content-type", "text/plain"}], body}}
  end

  # status.py: a response with the status `code` and the message `text`.
  defp fetch("status.py", request, response) do
    code = request |> Request.first("code", "200") |> String.to_integer()
    text = Request.first(request, "text", "OMG")
    content = Request.first(request, "content", "")
    type = Request.first(request, "type", "")
    headers = [{"Content-Type", type}, {"X-Request-Method", request.method}]
    {response, {{code, text}, headers, content}}
  end

  # redirect.py: a redirect to `location`, with the count of the redirects
  # in the stash for `token`.
  defp fetch("redirect.py", request, response), do: redirect(request, response)

  # redirect-empty-location.py: a redirect with the status of the query and
  # an empty `Location`.
  defp fetch("redirect-empty-location.py", request, response) do
    status = request |> Request.first("status", "302") |> String.to_integer()
    {response, {status, [{"Location", ""}], ""}}
  end

  # method.py: the method and the entity headers of the request, and its
  # body.
  defp fetch("method.py", request, response) do
    cors =
      if Request.has?(request, "cors"),
        do: [
          {"Access-Control-Allow-Origin", "*"},
          {"Access-Control-Allow-Credentials", "true"},
          {"Access-Control-Allow-Methods", "GET, POST, PUT, FOO"},
          {"Access-Control-Allow-Headers", "x-test, x-foo"},
          {"Access-Control-Expose-Headers", "x-request-method"}
        ],
        else: []

    headers =
      for name <- ~w(type length encoding language location),
          do: {"x-request-content-" <> name, Request.header(request, "content-" <> name, "NO")}

    {response, {cors ++ [{"x-request-method", request.method} | headers], request.body}}
  end

  # clean-stash.py: "1" when the stash had a value for `token`, or "0".
  defp fetch("clean-stash.py", request, response) do
    value = Server.stash_take(request, Request.first(request, "token"))
    {response, if(value == nil, do: "0", else: "1")}
  end

  # cache.py: a text with an `ETag`, or the status 304 for a request with
  # this tag in `If-None-Match`.
  defp fetch("cache.py", request, response) do
    etag = ~S("123abc")

    if Request.header(request, "If-None-Match") == etag do
      response = Response.set_header(response, "X-HTTP-STATUS", 304)
      {Response.status(response, 304, "Not Modified"), ""}
    else
      response =
        response
        |> Response.status(200, "OK")
        |> Response.set_header("ETag", etag)
        |> Response.set_header("Content-Type", "text/plain")

      {response, "lorem ipsum dolor sit amet"}
    end
  end

  # bad-chunk-encoding.py: `count` correct chunks, then bytes that are not a
  # chunk, with a delay of `ms` between them.
  defp fetch("bad-chunk-encoding.py", request, response) do
    delay = request |> Request.first("ms", "1000") |> number() |> round()
    count = request |> Request.first("count", "50") |> String.to_integer()

    Process.sleep(delay)

    response =
      response
      |> Response.set_header("Transfer-Encoding", "chunked")
      |> Response.write_status_headers()

    Process.sleep(delay)

    response =
      Enum.reduce(1..count//1, response, fn _index, acc ->
        {_ok, acc} = Response.write_content(acc, "a\r\nTEST_CHUNK\r\n")
        Process.sleep(delay)
        acc
      end)

    response |> Response.write_content("garbage") |> elem(1)
  end

  defp fetch(_name, _request, _response), do: :not_found

  defp slow_loop(request, response, abort_key, dir) do
    case Response.write_raw(response, ".") do
      {false, response} ->
        response

      {true, response} ->
        if abort_key != "" and Server.stash_take(request, abort_key, dir) do
          response
        else
          Process.sleep(10)
          slow_loop(request, response, abort_key, dir)
        end
    end
  end

  # `stash_write` of infinite-slow-response.py: a put that replaces the
  # value.
  defp stash_write(request, key, value, dir) do
    Server.stash_take(request, key, dir)
    Server.stash_put(request, key, value, dir)
  end

  defp stash_put(request, response) do
    key = Request.first(request, "key")
    value = request |> Request.first("value") |> latin1()
    :ok = Server.stash_put(request, key, value, Request.dir(request))
    {response, "done"}
  end

  # `should_be_treated_as_same_origin_request` of stash-put.py. Its test
  # `'frame_origin ' in request.GET` (a text key with a space) is false for
  # each request, thus the assertion fails when `mode` is not "no-cors". The
  # function never gives false.
  defp no_cors!(request) do
    if Request.first(request, "mode") != "no-cors", do: raise(ArgumentError, "AssertionError")
  end

  defp redirect(request, response) do
    data = %{count: 0, preflight: "0"}

    headers = [
      {"Content-Type", "text/plain"},
      {"Cache-Control", "no-cache"},
      {"Pragma", "no-cache"}
    ]

    headers =
      if Request.header?(request, "Origin"),
        do:
          headers ++
            [
              {"Access-Control-Allow-Origin", Request.header(request, "Origin", "")},
              {"Access-Control-Allow-Credentials", "true"}
            ],
        else: headers ++ [{"Access-Control-Allow-Origin", "*"}]

    token = if Request.has?(request, "token"), do: Request.first(request, "token")
    data = (token && Server.stash_take(request, token)) || data

    if request.method == "OPTIONS" do
      headers =
        if Request.has?(request, "allow_headers"),
          do:
            headers ++ [{"Access-Control-Allow-Headers", Request.first(request, "allow_headers")}],
          else: headers

      data = %{data | preflight: "1"}

      if Request.has?(request, "redirect_preflight"),
        do: redirect_steps(request, response, headers, data, token),
        else: preflight_answer(request, response, headers, data, token)
    else
      redirect_steps(request, response, headers, data, token)
    end
  end

  defp preflight_answer(request, response, headers, data, token) do
    if token, do: Server.stash_put(request, token, data)
    {response, {200, headers, ""}}
  end

  defp redirect_steps(request, response, headers, data, token) do
    status = redirect_status(request)
    data = %{data | count: data.count + 1}

    headers =
      headers ++
        if(Request.has?(request, "location"),
          do: [{"Location", location(request, data.count)}],
          else: []
        ) ++
        if(Request.has?(request, "redirect_referrerpolicy"),
          do: [{"Referrer-Policy", Request.first(request, "redirect_referrerpolicy")}],
          else: []
        )

    if Request.has?(request, "delay"),
      do: request |> Request.first("delay") |> number() |> round() |> Process.sleep()

    if token, do: Server.stash_put(request, token, data)

    if token && over_max_count?(request, data.count),
      do: {response, Integer.to_string(data.count - 1)},
      else: {response, {status, headers, ""}}
  end

  defp redirect_status(request) do
    cond do
      Request.has?(request, "redirect_status") ->
        request |> Request.first("redirect_status") |> String.to_integer()

      form = post_value(request, "redirect_status") ->
        String.to_integer(form)

      true ->
        302
    end
  end

  defp over_max_count?(request, count) do
    Request.has?(request, "max_count") and
      count > String.to_integer(Request.first(request, "max_count"))
  end

  # The location of redirect.py: with no `simple`, the location of an HTTP
  # URL gets the parameters of the query (one value for each name, as a
  # dictionary of Python keeps them) and the count.
  defp location(request, count) do
    url = request |> Request.first("location") |> latin1()

    if Request.has?(request, "simple") or URI.parse(url).scheme not in [nil, "http", "https"] do
      utf8_to_latin1!(url)
    else
      separator = if String.contains?(url, "?"), do: "&", else: "?"

      parameters =
        request
        |> Request.query()
        |> Enum.uniq_by(fn {name, _value} -> name end)
        |> Enum.map_join("&", &query_pair/1)

      utf8_to_latin1!(url <> separator <> parameters <> "&count=#{count}")
    end
  end

  defp query_pair({name, value}), do: quote_plus(latin1(name)) <> "=" <> quote_plus(latin1(value))

  # `urlencode` of Python: UTF-8, with `+` for a space.
  defp quote_plus(text) do
    text
    |> URI.encode(&(URI.char_unreserved?(&1) or &1 == ?\s))
    |> String.replace(" ", "+")
  end

  # The value of a field of a form in the body (`request.POST`).
  defp post_value(request, name) do
    type = Request.header(request, "Content-Type", "")

    if String.starts_with?(type, "application/x-www-form-urlencoded") do
      case List.keyfind(Substitution.parse_query(request.body), name, 0) do
        {_name, value} -> value
        nil -> nil
      end
    end
  end

  # ---------------------------------------------------------------------------
  # fetch/api/request/resources/cache.py
  # ---------------------------------------------------------------------------

  # The server of request-cache.js: each request adds the validation headers
  # that it has to the state of its token. With `querystate`, the response
  # is the state, in JSON.
  defp cache(request, response) do
    token = Request.first(request, "token", nil)

    if Request.has?(request, "querystate") do
      response = Response.set_header(response, "Content-Type", "text/plain")
      {response, json(Server.stash_take(request, token))}
    else
      cache_steps(request, response, token)
    end
  end

  defp cache_steps(request, response, token) do
    # An empty tag or date is not a header, but the check of a validator
    # uses it, as in Python.
    tag = quoted_tag(Request.first(request, "tag", nil))
    date = Request.first(request, "date", nil)

    state =
      if Request.has?(request, "ignore"),
        do: [],
        else:
          present_headers(request, [
            "If-None-Match",
            "If-Modified-Since",
            "Pragma",
            "Cache-Control"
          ])

    server_state = Server.stash_take(request, token) || []
    Server.stash_put(request, token, server_state ++ [{:object, state}])

    response =
      cond do
        tag not in [nil, ""] -> Response.set_header(response, "ETag", tag)
        date not in [nil, ""] -> Response.set_header(response, "Last-Modified", date)
        true -> response
      end

    response =
      [{"expires", "Expires"}, {"vary", "Vary"}, {"cache_control", "Cache-Control"}]
      |> Enum.reduce(response, fn {parameter, name}, acc ->
        set_present(acc, name, present(request, parameter))
      end)
      |> Response.set_header("Access-Control-Allow-Origin", "*")

    cache_answer(request, response, tag, date)
  end

  defp cache_answer(request, response, tag, date) do
    inm = Request.header(request, "If-None-Match")
    ims = Request.header(request, "If-Modified-Since")

    cond do
      redirect = present(request, "redirect") ->
        response =
          response
          |> Response.set_header("Location", redirect)
          |> Response.status(302, "Redirect")

        {response, ""}

      (inm != nil and inm == tag) or (ims != nil and ims == date) ->
        {Response.status(response, 304, "Not Modified"), ""}

      true ->
        response =
          response
          |> Response.status(200, "OK")
          |> Response.set_header("Content-Type", "text/plain")

        {response, Request.first(request, "content", nil)}
    end
  end

  defp quoted_tag(tag) when tag in [nil, ""], do: tag
  defp quoted_tag(tag), do: ~s("#{tag}")

  # The value of a parameter of the query, or `nil` for a parameter that
  # the query does not have or that is empty.
  defp present(request, name) do
    case Request.first(request, name, nil) do
      value when value in [nil, ""] -> nil
      value -> value
    end
  end

  # The headers of the request that have a value, as Latin-1 text.
  defp present_headers(request, names) do
    for name <- names,
        value = Request.header(request, name),
        value not in [nil, ""],
        do: {name, latin1(value)}
  end

  defp set_present(response, _name, nil), do: response
  defp set_present(response, name, value), do: Response.set_header(response, name, value)

  # ---------------------------------------------------------------------------
  # fetch/http-cache/resources/http-cache.py
  # ---------------------------------------------------------------------------

  # The page gives the list of the responses in the header `Test-Requests` of
  # each request. The stash keeps the requests that the server got: a request
  # that the cache answers is not there. The page has the origin of the server,
  # thus the library sends no preflight, and the handler has no steps for it.
  defp http_cache(request, response) do
    uuid = Request.first(request, "uuid")
    response = Response.set_header(response, "Access-Control-Allow-Credentials", "true")

    case Request.first(request, "dispatch") do
      "test" ->
        http_cache_test(request, response, uuid)

      "state" ->
        state = for {state, _noted} <- Server.stash_take(request, uuid) || [], do: state
        {Response.set_header(response, "Content-Type", "text/plain"), json(state)}
    end
  end

  defp http_cache_test(request, response, uuid) do
    server_state = Server.stash_take(request, uuid) || []

    config =
      request
      |> Request.header("Test-Requests")
      |> Base.decode64!()
      |> JSON.decode!()
      |> Enum.at(length(server_state))

    fields =
      for [name, value | _checked] <- Map.get(config, "response_headers", []), do: {name, value}

    fields = Enum.map(fields, &magic_field(&1, request.url, DateTime.utc_now()))

    noted =
      for {name, value} <- fields,
          key = String.downcase(name),
          key in ["content-type", "access-control-allow-origin", "last-modified", "etag"],
          into: %{},
          do: {key, value}

    headers = for {name, value} <- request.headers, do: {String.downcase(name), latin1(value)}

    state =
      {:object, [{"request_method", request.method}, {"request_headers", {:object, headers}}]}

    server_state = server_state ++ [{state, noted}]
    Server.stash_put(request, uuid, server_state)

    response =
      [{"Access-Control-Allow-Origin", "*"}, {"Content-Type", "text/plain"} | fields]
      |> Enum.reduce(response, fn {name, value}, acc -> Response.set_header(acc, name, value) end)
      |> Response.set_header("Server-Request-Count", Integer.to_string(length(server_state)))

    {code, message} = http_cache_status(config, request, hd(server_state))
    content = if code in [204, 304], do: "", else: Map.get(config, "response_body", uuid)
    {Response.status(response, code, message), content}
  end

  # A number is a date: the count of seconds from now. A location is a target of
  # the handler.
  defp magic_field({name, value}, url, now) do
    case {String.downcase(name), value} do
      {key, ""} when key in ["location", "content-location"] ->
        {name, url}

      {key, target} when key in ["location", "content-location"] ->
        {name, "#{url}&target=#{target}"}

      {key, seconds} when key in ["date", "expires", "last-modified"] and is_integer(seconds) ->
        date = DateTime.add(now, seconds, :second)
        {name, Calendar.strftime(date, "%a, %d %b %Y %H:%M:%S GMT")}

      _other ->
        {name, value}
    end
  end

  # The test expects a validation: a request with no correct validator gets the
  # status 999.
  defp http_cache_status(config, request, {_state, noted}) do
    validated? = String.ends_with?(Map.get(config, "expected_type", ""), "validated")

    same? = fn name, field ->
      noted[field] not in [nil, ""] and Request.header(request, name) == noted[field]
    end

    cond do
      not validated? ->
        [code, message] = Map.get(config, "response_status", [200, "OK"])
        {code, message}

      same?.("If-Modified-Since", "last-modified") or same?.("If-None-Match", "etag") ->
        {304, "Not Modified"}

      true ->
        {999, "304 Not Generated"}
    end
  end

  # ---------------------------------------------------------------------------
  # fetch/stale-while-revalidate/resources/stale-script.py
  # ---------------------------------------------------------------------------

  # The stash has the count of the requests. A request with `query` reads it.
  defp stale_script(request, response) do
    token = Request.first(request, "token")
    count = Server.stash_take(request, token) || 0

    if Request.has?(request, "query") do
      if count < 2, do: Server.stash_put(request, token, count)
      {response, {200, [{"Count", Integer.to_string(count)}], ""}}
    else
      Server.stash_put(request, token, count + 1)
      id = Base.encode32(:crypto.strong_rand_bytes(10), case: :lower)

      headers = [
        {"Content-Type", "text/javascript"},
        {"Cache-Control", "private, max-age=0, stale-while-revalidate=60"},
        {"Unique-Id", id}
      ]

      {response, {200, headers, "report('#{id}')"}}
    end
  end

  # ---------------------------------------------------------------------------
  # xhr/resources/
  # ---------------------------------------------------------------------------

  # echo-headers.py: the header lines of the request as the server got them,
  # as `str(request.raw_headers)` of Python. The connection then closes.
  defp echo_headers(request, response) do
    lines = Enum.map(request.headers, fn {name, value} -> [name, ": ", value, "\n"] end)
    content = IO.iodata_to_binary([lines, "\n"])

    response =
      response
      |> Response.set_header("Content-Type", "text/plain")
      |> Response.set_header("Content-Length", byte_size(content))
      |> Response.set_header("Connection", "close")
      |> Response.write_status_headers()

    {_ok, response} = Response.write_raw(response, content)
    %{response | close: true}
  end

  # parse-headers.py: the header `My-Custom-Header` with the bytes of the
  # query.
  defp parse_headers(request, response) do
    case Request.first(request, "my-custom-header", nil) do
      nil -> {response, ""}
      value -> {Response.set_header(response, "My-Custom-Header", value), ""}
    end
  end

  # ---------------------------------------------------------------------------
  # fetch/connection-pool/resources/
  # ---------------------------------------------------------------------------

  # network-partition-key.py: the server keeps the partition of each
  # connection, and counts the requests and the connections of `uuid`. The
  # handler has only the dispatch "check_partition", and it is not for two
  # requests at the same time.
  defp connection_pool("network-partition-key.py", request, response) do
    "check_partition" = Request.first(request, "dispatch")
    uuid = Request.first(request, "uuid")
    partition = Request.first(request, "partition_id")
    {:ok, connection} = :inet.peername(response.socket)

    state =
      Server.stash_take(request, uuid) || %{failed: false, requests: 0, connections: %{}}

    known = Map.get(state.connections, connection, partition)

    state = %{
      failed: state.failed or known != partition,
      requests: state.requests + 1,
      connections: Map.put(state.connections, connection, partition)
    }

    :ok = Server.stash_put(request, uuid, state)

    body =
      cond do
        state.failed ->
          "Multiple partition IDs used on a socket"

        Request.first(request, "addcounter", "") != "" ->
          "ok. Request was sent #{state.requests} times. " <>
            "#{map_size(state.connections)} connections were created."

        true ->
          "ok"
      end

    response =
      response
      |> Response.set_header("Cache-Control", "no-store")
      |> set_present("Access-Control-Allow-Origin", Request.header(request, "Origin"))
      |> Response.status(request |> Request.first("status", "200") |> String.to_integer(), "OK")
      |> Response.set_header("Content-Type", "text/plain")

    {response, body}
  end

  defp connection_pool(_name, _request, _response), do: :not_found

  # ---------------------------------------------------------------------------
  # resource-timing/resources/
  # ---------------------------------------------------------------------------

  # TAOResponse.py: the header `Timing-Allow-Origin` that the query `tao`
  # names.
  defp resource_timing("TAOResponse.py", request, response) do
    origin = Request.header(request, "origin")

    response =
      response
      |> set_present("Access-Control-Allow-Origin", origin)
      |> timing_allow_origin(Request.first(request, "tao"), origin)
      |> Response.status(200)

    if present(request, "img") do
      {:ok, bytes} = request.server.read.("resource-timing/resources/blue.png")
      %{Response.set_header(response, "Content-Type", "image/png") | content: bytes}
    else
      %{Response.set_header(response, "Content-Type", "text/plain") | content: "TEST"}
    end
  end

  # preflight.py: the answer to a CORS preflight, and a response with no
  # content.
  defp resource_timing("preflight.py", request, response) do
    response =
      response
      |> Response.set_header("Access-Control-Allow-Origin", "*")
      |> Response.set_header("Access-Control-Max-Age", "0")
      |> Response.set_header("Timing-Allow-Origin", "*")

    if request.method == "OPTIONS",
      do: Response.set_header(response, "Access-Control-Allow-Headers", "X-Require-Preflight"),
      else: response
  end

  # redirect-cors.py: a redirect to `location`, and the answer to a CORS
  # preflight.
  defp resource_timing("redirect-cors.py", request, response) do
    response =
      response
      |> set_from_query(request, "allow_origin", "Access-Control-Allow-Origin")
      |> set_from_query(request, "timing_allow_origin", "Timing-Allow-Origin")

    if request.method == "OPTIONS" do
      response |> Response.status(204) |> preflight_headers(request)
    else
      response
      |> Response.status(302)
      |> Response.set_header("Location", Request.first(request, "location"))
    end
  end

  # cacheable-and-validated.py: a response that a cache can keep, and the
  # status 304 for a request with the header `Cache-Control`.
  defp resource_timing("cacheable-and-validated.py", request, response) do
    content = Request.first(request, "content")

    response =
      response
      |> set_present("Timing-Allow-Origin", present(request, "timing_allow_origin"))
      |> set_present("Access-Control-Allow-Origin", Request.header(request, "origin"))
      |> Response.set_header("Cache-Control", "max-age=60")
      |> Response.set_header("ETag", "assdfsdfe")

    cond do
      request.method == "OPTIONS" ->
        response |> Response.status(204) |> preflight_headers(request)

      Request.header?(request, "Cache-Control") ->
        Response.status(response, 304, "NotModified")

      true ->
        response = response |> Response.status(200, "OK") |> Response.write_status_headers()
        response |> Response.write_raw(content) |> elem(1)
    end
  end

  defp resource_timing(_name, _request, _response), do: :not_found

  # The header `Timing-Allow-Origin` of TAOResponse.py for the value of
  # the query `tao`: the first value replaces the header, and each other
  # value is appended.
  defp timing_allow_origin(response, tao, origin) do
    case tao_values(tao, origin) do
      [] ->
        response

      [value | more] ->
        response = Response.set_header(response, "Timing-Allow-Origin", value)
        Enum.reduce(more, response, &Response.append_header(&2, "Timing-Allow-Origin", &1))
    end
  end

  @tao_values %{
    "wildcard" => ["*"],
    "null" => ["null"],
    "Null" => ["Null"],
    "multi_wildcard" => ["*", "*"],
    "match_wildcard" => ["fake", "*"]
  }

  defp tao_values(tao, _origin) when is_map_key(@tao_values, tao),
    do: Map.fetch!(@tao_values, tao)

  defp tao_values("origin", origin), do: [origin!(origin)]
  defp tao_values("origin_port" <> _rest = tao, origin), do: [origin_port(origin!(origin), tao)]
  defp tao_values("space", origin), do: [origin!(origin) <> " *"]
  defp tao_values("multi", origin), do: [origin!(origin), "*"]
  defp tao_values("match_origin", origin), do: [origin!(origin), "fake"]
  defp tao_values("uppercase", origin), do: [String.upcase(origin!(origin))]
  defp tao_values(_tao, _origin), do: []

  defp set_from_query(response, request, parameter, name) do
    if Request.has?(request, parameter),
      do: Response.set_header(response, name, Request.first(request, parameter)),
      else: response
  end

  defp preflight_headers(response, request) do
    response =
      case Request.header(request, "Access-Control-Request-Method") do
        value when value in [nil, ""] -> response
        method -> Response.set_header(response, "Access-Control-Allow-Methods", method)
      end

    case Request.header(request, "Access-Control-Request-Headers") do
      value when value in [nil, ""] -> response
      headers -> Response.set_header(response, "Access-Control-Allow-Headers", headers)
    end
  end

  # The handler uses `origin` with no test that the request has it: in
  # Python, the name is not defined, and the handler fails.
  defp origin!(nil), do: raise(ArgumentError, "NameError: name 'origin' is not defined")
  defp origin!(origin), do: origin

  defp origin_port(origin, tao) do
    [scheme, host | _rest] = String.split(origin, ":")
    [_before, port | _rest] = String.split(tao, "origin_port_")
    scheme <> ":" <> host <> ":" <> port
  end

  # ---------------------------------------------------------------------------
  # eventsource/resources/
  #
  # Not here: `status-reconnect.py`, `reconnect-fail.py`, and
  # `cors-cookie.py` use cookies. The files that use them read `document`
  # first, and the runner has no document.
  # ---------------------------------------------------------------------------

  # message.py: the message of the query, with `mime` as its type.
  defp event_source("message.py", request, response) do
    mime = Request.first(request, "mime", "text/event-stream")
    message = Request.first(request, "message", "data: data")
    newline = if Request.first(request, "newline", nil) == "none", do: "", else: "\n\n"
    sleep = request |> Request.first("sleep", "0") |> String.to_integer()

    if sleep != 0, do: Process.sleep(sleep)
    {response, {[{"Content-Type", mime}], message <> newline <> "\n"}}
  end

  # message2.py: the same lines each 2 seconds, until the client closes the
  # connection. The handler waits for the close, or for 2 seconds.
  defp event_source("message2.py", _request, response) do
    response
    |> Response.set_header("Content-Type", "text/event-stream")
    |> Response.set_header("Cache-Control", "no-cache")
    |> Response.write_status_headers()
    |> message2_loop()
  end

  # last-event-id.py: the value of `Last-Event-ID` as data, or an event with
  # the ID of the query `idvalue`.
  defp event_source("last-event-id.py", request, response) do
    response = Response.set_header(response, "Content-Type", "text/event-stream")

    case Request.header(request, "Last-Event-ID", "") do
      "" ->
        id = Request.first(request, "idvalue", "…")
        {response, "id: " <> id <> "\nretry: 200\ndata: hello\n\n"}

      last_event_id ->
        {response, "data: " <> last_event_id <> "\n\n"}
    end
  end

  # last-event-id2.py: the events of the type of the query.
  defp event_source("last-event-id2.py", request, response) do
    response = Response.set_header(response, "Content-Type", "text/event-stream")

    test_type =
      case Integer.parse(Request.first(request, "type", "1")) do
        {value, ""} -> value
        _other -> 1
      end

    content =
      case test_type do
        1 -> "id: 1\ndata: 1\n\ndata: 2\n\nid: 2\ndata:3\n\ndata:4\n\n"
        2 -> "id: 1\ndata: 1\n\nid:\ndata:2\n\ndata:3\n\n"
        3 -> "id: 1\ndata: 1\n\nid\ndata:2\n\ndata:3\n\n"
        _other -> "data: invalid_test\n\n"
      end

    {response, content}
  end

  # status-error.py: the status of the query, with no body for 204 and 205.
  defp event_source("status-error.py", request, response) do
    code = Request.first(request, "status", "404")
    body = if code in ["204", "205"], do: "", else: "data: data\n\n"

    {response,
     {{String.to_integer(code), "HAHAHAHA"}, [{"Content-Type", "text/event-stream"}], body}}
  end

  # cors.py: the headers of CORS, then the handler of the query `run`. The
  # default of the query `origin` is `request.headers[b"origin"]`: Python
  # gets it first, thus a request with no `Origin` is an error.
  defp event_source("cors.py", request, response) do
    origin_header = Request.header(request, "origin") || raise KeyError, key: "origin"
    origin = Request.first(request, "origin", origin_header)

    response =
      response
      |> Response.set_header("Access-Control-Allow-Origin", origin)
      |> Response.set_header(
        "Access-Control-Allow-Credentials",
        Request.first(request, "credentials", "true")
      )

    case Request.first(request, "run") do
      "cache-control" ->
        {:ok, bytes} = request.server.read.("eventsource/resources/cache-control.event_stream")
        content = Substitution.template(bytes, Server.context(request), "html")
        {Response.set_header(response, "Content-Type", "text/event-stream"), content}

      "redirect" ->
        common_redirect(request, response)

      "message" ->
        event_source("message.py", request, response)

      "status-reconnect" ->
        raise ArgumentError, "The runner has no handler for status-reconnect.py."

      _other ->
        {response, nil}
    end
  end

  defp event_source(_name, _request, _response), do: :not_found

  @message2 "data:msg\ndata: msg\n\n:\nfalsefield:msg\n\nfalsefield:msg\nData:data\n\ndata\n\ndata:end\n\n"

  defp message2_loop(response) do
    with {true, response} <- Response.write_raw(response, @message2),
         {:error, :timeout} <- :gen_tcp.recv(response.socket, 0, 2000) do
      message2_loop(response)
    else
      _closed -> response
    end
  end

  # common/redirect.py: the status of the query (302 by default), and the
  # header `Location`. With the query `enable-cors`, the headers of CORS for
  # a request with `Origin`.
  defp common_redirect(request, response) do
    status =
      case Integer.parse(Request.first(request, "status", "")) do
        {code, ""} -> code
        _other -> 302
      end

    response =
      response
      |> Response.status(status)
      |> Response.set_header("Location", Request.first(request, "location"))

    origin = Request.header(request, "Origin")

    if Request.has?(request, "enable-cors") and origin not in [nil, ""] do
      response
      |> Response.set_header("Content-Type", "text/plain")
      |> Response.set_header("Access-Control-Allow-Origin", origin)
      |> Response.set_header("Access-Control-Allow-Credentials", "true")
    else
      response
    end
  end

  # xhr/resources/content-in-chunks.py: each `chunk` of the query (in hex) as
  # one chunk of a chunked body, with `ms` milliseconds (100 by default)
  # before each chunk.
  defp content_in_chunks(request, response) do
    delay = request |> Request.first("ms", "100") |> number() |> round()

    chunks =
      for {"chunk", hex} <- Request.query(request), do: Base.decode16!(hex, case: :mixed)

    response =
      response
      |> Response.set_header("Content-Type", Request.first(request, "type", "text/plain"))
      |> Response.set_header("Transfer-Encoding", "chunked")
      |> Response.write_status_headers()

    response =
      Enum.reduce(chunks, response, fn chunk, acc ->
        Process.sleep(delay)
        size = Integer.to_string(byte_size(chunk), 16) |> String.downcase()
        acc |> Response.write_raw([size, "\r\n", chunk, "\r\n"]) |> elem(1)
      end)

    response |> Response.write_raw("0\r\n\r\n") |> elem(1)
  end

  # websockets/resources/accept-handshake.py: the response 101 of the opening
  # handshake, written raw. The connection stays open. A request with no
  # `Sec-WebSocket-Key` gets the error 500: `compute_accept/1` raises for
  # `nil`, as `compute_accept(None)` raises in Python.
  defp accept_handshake(request, response) do
    key = Request.header(request, "sec-websocket-key")

    output = [
      "HTTP/1.1 101 Switching Protocols\r\n",
      "Upgrade: websocket\r\n",
      "Connection: Upgrade\r\n",
      "Sec-WebSocket-Accept: ",
      Server.WebSocket.compute_accept(key),
      "\r\n\r\n"
    ]

    response |> Response.write_raw(output) |> elem(1)
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # The response of a JSON handler (`json_handler` of `wptserve`).
  defp json_response(response, value) do
    data = json(value)

    response =
      response
      |> Response.set_header("Content-Type", "application/json")
      |> Response.set_header("Content-Length", byte_size(data))

    {response, data}
  end

  @doc """
  The JSON text of a value, as `json.dumps` of Python makes it: `", "` and
  `": "` separate the items, and each character that is not ASCII is a
  `\\u` escape. `{:object, pairs}` is an object with its keys in sequence.
  A text is UTF-8.
  """
  def json(nil), do: "null"
  def json(true), do: "true"
  def json(false), do: "false"
  def json(value) when is_integer(value), do: Integer.to_string(value)
  def json(value) when is_binary(value), do: ~s(") <> escape(value) <> ~s(")
  def json(values) when is_list(values), do: "[" <> Enum.map_join(values, ", ", &json/1) <> "]"

  def json({:object, pairs}),
    do:
      "{" <>
        Enum.map_join(pairs, ", ", fn {key, value} -> json(key) <> ": " <> json(value) end) <> "}"

  @escapes %{
    ?" => ~S(\"),
    ?\\ => ~S(\\),
    ?\n => ~S(\n),
    ?\r => ~S(\r),
    ?\t => ~S(\t),
    ?\b => ~S(\b),
    ?\f => ~S(\f)
  }

  defp escape(text), do: for(<<char::utf8 <- text>>, into: "", do: escape_char(char))

  defp escape_char(char) when is_map_key(@escapes, char), do: Map.fetch!(@escapes, char)
  defp escape_char(char) when char < 0x20 or char > 0x7E, do: unicode_escape(char)
  defp escape_char(char), do: <<char>>

  defp unicode_escape(char) when char > 0xFFFF do
    offset = char - 0x10000

    unicode_escape(0xD800 + Bitwise.bsr(offset, 10)) <>
      unicode_escape(0xDC00 + Bitwise.band(offset, 0x3FF))
  end

  defp unicode_escape(char),
    do:
      "\\u" <> (char |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(4, "0"))

  # `isomorphic_decode` of `wptserve`: each byte is one character. The
  # result is UTF-8.
  defp latin1(bytes), do: :unicode.characters_to_binary(bytes, :latin1, :utf8)

  # `isomorphic_encode`: each character is one byte.
  defp utf8_to_latin1!(text) do
    case :unicode.characters_to_binary(text, :utf8, :latin1) do
      bytes when is_binary(bytes) -> bytes
      _error -> raise ArgumentError, "the text #{inspect(text)} is not ISO-8859-1"
    end
  end

  # `float()` of Python for the bytes of a parameter.
  defp number(text) do
    case Float.parse(String.trim(text)) do
      {value, ""} -> value
      _other -> raise ArgumentError, "could not convert #{inspect(text)} to float"
    end
  end
end
