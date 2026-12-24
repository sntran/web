defmodule Web.FetchHeaderNamesTest do
  # The names of the header fields of a request on HTTP/1.1: the Fetch
  # Standard keeps the case of the header list, and gives a case to each
  # name that it adds.
  use ExUnit.Case, async: true
  use Web

  alias Web.Internal.WebSocket.Handshake
  alias Web.Test.RequestServer

  defp answer("/to"),
    do: "HTTP/1.1 307 Found\r\nlocation: /end\r\ncontent-length: 0\r\n\r\n"

  defp answer(_target), do: "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n"

  setup do
    %{url: "http://127.0.0.1:#{RequestServer.start(&answer/1)}"}
  end

  # The names of the header fields that the server got, in their sequence.
  defp names(input, options \\ []), do: input |> names_and_fields(options) |> elem(0)

  defp names_and_fields(input, options) do
    assert await(fetch(input, options)).status == 200
    assert_receive {:request, _number, %{names: names, fields: fields}}, 5_000
    {names, fields}
  end

  # The names that are `name` with no look at the case.
  defp names_of(names, name), do: Enum.filter(names, &(String.downcase(&1) == name))

  test "have the case of the caller", %{url: url} do
    names = names(url, headers: [{"THIS-is-A-test", 1}, {"x-lower", 2}, {"X-UPPER", 3}])
    assert "THIS-is-A-test" in names and "x-lower" in names and "X-UPPER" in names
  end

  # "Append": "If list contains name, then set name to the first such
  # header's name." The browsers and `request-headers-case.any.js` of WPT
  # send one field for the values of a name.
  test "are one field for more than one value, with the first name", %{url: url} do
    for {first, second} <- [{"THIS-is-A-test", "THIS-IS-A-TEST"}, {"x-a", "X-A"}, {"X-A", "x-a"}] do
      {names, fields} = names_and_fields(url, headers: [{first, 1}, {"b", 2}, {second, 3}])
      assert names_of(names, String.downcase(first)) == [first]
      assert List.keyfind(fields, String.downcase(first), 0) == {String.downcase(first), "1, 3"}
    end

    cookies = [{"Cookie", "a=1"}, {"cookie", "b=2; c=3"}]
    {names, fields} = names_and_fields(url, headers: cookies)
    assert names_of(names, "cookie") == ["Cookie"]
    assert {"cookie", "a=1; b=2; c=3"} in fields
  end

  test "of the library have the case of the Standard", %{url: url} do
    assert Enum.sort(names(url, referrer: url, cache: "no-store", priority: "high")) ==
             ~w(Accept Accept-Encoding Cache-Control Host Pragma Priority Referer User-Agent)

    assert Enum.sort(names(url, method: "POST", body: "text")) ==
             ~w(Accept Accept-Encoding Content-Length Content-Type Host User-Agent)

    assert "Content-Length" in names(url, method: "POST")
    body = ReadableStream.from([Uint8Array.new(1)])
    assert "Transfer-Encoding" in names(url, method: "POST", body: body, duplex: "half")

    assert Enum.sort(
             names(url, cache: "no-cache", priority: "low", headers: %{"Range" => "bytes=0-"})
           ) ==
             ~w(Accept Accept-Encoding Cache-Control Host Priority Range User-Agent)
  end

  test "that the caller gives in place of the library stay", %{url: url} do
    headers = [
      {"accept", "a/b"},
      {"USER-AGENT", "x"},
      {"hOST", "a.example"},
      {"Connection", "close"}
    ]

    names = names(url, headers: headers)
    assert Enum.sort(names) == ["Accept-Encoding", "Connection", "USER-AGENT", "accept", "hOST"]

    names = names(url, method: "POST", body: "abc", headers: [{"content-LENGTH", "3"}])
    assert length(names_of(names, "content-length")) == 1

    body = ReadableStream.from([Uint8Array.new(3)])
    options = [method: "POST", body: body, duplex: "half", headers: [{"content-LENGTH", "3"}]]
    assert names_of(names(url, options), "content-length") == ["content-LENGTH"]
  end

  # `HeadersInit` has no `Headers`: Web IDL reads it as an iterable. The
  # constructor of `Request` copies the header list of an input request.
  test "of a Headers are in lower case, and the names of a request stay", %{url: url} do
    headers = [{"X-A", "1"}]
    assert "x-a" in names(url, headers: Headers.new(headers))

    request = Request.new(url, headers: headers)
    assert "X-A" in names(request)
    assert "X-A" in names(Request.new(request))
    assert "X-A" in names(request, cache: "no-store")
    {copy, _request} = Request.clone(request)
    assert "X-A" in names(copy)
    assert "x-a" in names(request, headers: request.headers)

    request = %{request | headers: Headers.append(request.headers, "X-b", "2")}
    assert Enum.filter(names(request), &(&1 =~ ~r/^x-/i)) == ["X-A", "X-b"]
  end

  test "stay after a redirect", %{url: url} do
    options = [method: "POST", body: "text", headers: [{"X-One", 1}, {"x-two", 2}, {"X-one", 3}]]
    first = names(url <> "/to", options)
    assert_receive {:request, _number, %{names: ^first, target: "/end", body: "text"}}, 5_000
    assert names_of(first, "x-one") == ["X-One"]
    assert "Content-Type" in first
  end

  test "of the handshake of a WebSocket have the case of the Standard" do
    url = URL.new("ws://a.example/")
    credentials = fn -> "Basic YTpi" end
    {:ok, bytes} = Handshake.request(url, ["a"], Handshake.key(), credentials)
    [_line | lines] = bytes |> IO.iodata_to_binary() |> String.split("\r\n", trim: true)

    assert lines |> Enum.map(&hd(String.split(&1, ":"))) |> Enum.sort() ==
             ~w(Authorization Cache-Control Connection Host Pragma Sec-WebSocket-Extensions
                Sec-WebSocket-Key Sec-WebSocket-Protocol Sec-WebSocket-Version Upgrade User-Agent)
  end

  test "of an EventSource have the case of the Standard" do
    answer = fn _target ->
      "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n" <>
        "content-length: 24\r\n\r\nretry: 1\nid: 7\ndata: a\n\n"
    end

    source = EventSource.new("http://127.0.0.1:#{RequestServer.start(answer)}/")
    assert_receive {:request, 1, %{names: first}}, 5_000
    assert_receive {:request, 2, %{names: second}}, 5_000
    EventSource.close(source)
    assert "Accept" in first and "Cache-Control" in first
    assert "Last-Event-ID" in second
  end
end
