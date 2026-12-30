# Files and forms

`Web.Blob`, `Web.File`, and `Web.FormData` are the containers of the File API
and of the XMLHttpRequest Standard. `URL.create_object_url/1` gives a `blob:`
URL that `fetch` can read. For a file of a live form, the function reads the
stream of the file one time, under the setting `max_body_size`: each fetch of
the URL then gives the same bytes.

```elixir
use Web

# The type of a blob comes from the header `content-type`.
html = Response.new("<!doctype html><html>...", headers: [{"content-type", "text/html"}])

await(Response.blob(html)).type
# => "text/html"

# The methods of a blob return promises, as the File API specifies.
blob = Blob.new(["line 1\r\nline 2"], type: "text/plain", endings: "native")
await(Blob.text(blob))
# => "line 1\nline 2" (on each host but Windows)

# A multipart body gives a live form: `Enum` reads its entries from the
# body one at a time, and skips the bytes of a file that it passes.
response = Response.new(FormData.append(FormData.new(), "name", "Ada"))
form = await(Response.form_data(response))
Enum.to_list(form)
# => [["name", "Ada"]]

# A form as the body of a request: `multipart/form-data`.
form =
  FormData.new()
  |> FormData.append("title", "Report")
  |> FormData.append("file", File.new(["bytes"], "report.txt", type: "text/plain"))

await(fetch("https://example.com/upload", method: "POST", body: form))
```

A `FormData` body is encoded as the HTML Standard specifies, and the header
`content-type` gets the boundary. The bytes of a file are read from its stream
chunk by chunk. A form with all its data in memory has a content length, and it
can be sent again after a redirect.

## The parse of a form

The parse of a multipart body starts a file stream, and its process, only when a
caller gets the file before the end of its part: a file part that no caller gets
keeps its bytes in memory, and an enumeration stops the stream of a file when it
goes past it. The parser keeps in memory each entry that it read and that no
caller asked for yet. The setting `:max_body_size` limits these bytes: with no
setting, they can be all the body.

The value of a field is the UTF-8 decode of its bytes, as the Fetch Standard
specifies: the bytes that are not UTF-8 become U+FFFD, and a `charset` of the
part has no effect. The entries do not change with the chunks of the body.

The essence of the MIME type of the header `content-type` selects the parser, as
the Fetch Standard specifies: a type such as `multipart/form-dataX` is not a
form. The boundary is the first parameter `boundary` of the MIME type. A header
value is bytes: a byte above 0x7F is valid in a parameter, as RFC 9110 permits.

A body that is not valid rejects `form_data/1` with `Web.TypeError`. These
limits also reject it: a boundary of more than 70 bytes, or with a space at its
end (RFC 2046), and a header section of a part that is too large. A part header
that is not UTF-8 also rejects it.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, form_data_max_header_size: bytes` | 262144 (256 KiB) | The largest header section of one part of a `multipart/form-data` body, without the empty line at its end: the limit of the header section of an HTTP/1.1 response. A larger section rejects `form_data/1` with `Web.TypeError`, and the parser does not keep its bytes. `:infinity` gives no limit. |

## Many entries

The time of `FormData.append/4`, `URLSearchParams.append/3`, and
`Headers.append/3` does not grow with the number of entries: a loop of n calls,
and `Enum.into/2` of n entries, cost time that is linear in n.
`URLSearchParams.new/1` and `Headers.new/1` also take many pairs in linear time.
`Enum.into/2` appends each pair, thus a name can get more than one value:

```elixir
use Web

headers = Enum.into(%{"X-Id" => 7}, Headers.new([{"accept", "text/html"}]))
Enum.to_list(headers)
# => [{"accept", "text/html"}, {"x-id", "7"}]
```
