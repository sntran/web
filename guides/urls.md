# URLs and URL patterns

`Web.URL` parses a URL as the URL Standard specifies, with IDNA for the host.
`Web.URLSearchParams` keeps the sequence of its pairs. `Web.URLPattern` matches
URLs, as the URL Pattern Standard specifies. `encode_uri_component/1`,
`decode_uri_component/1`, `encode_uri/1`, and `decode_uri/1` are the URI
functions of ECMAScript.

```elixir
use Web

"/files/" <> encode_uri_component("a/b c.txt")
# => "/files/a%2Fb%20c.txt"
decode_uri_component("caf%C3%A9")
# => "café"
```

```elixir
use Web

url = URL.new("https://user:pass@example.com:8080/p/a/t/h?query=string#hash")
{URL.port(url), URL.pathname(url), URL.search(url)}
# => {"8080", "/p/a/t/h", "?query=string"}

URL.hostname(URL.new("https://münchen.example/"))
# => "xn--mnchen-3ya.example"

pattern = URLPattern.new(%{pathname: "/users/:id"})

URLPattern.exec(pattern, "https://example.com/users/42").pathname.groups
# => %{"id" => "42"}
```

A setter of `Web.URL` converts its value as Web IDL converts a value to a
`USVString`: the bytes that are not UTF-8 become U+FFFD. `URL.new/2` and
`URLPattern.new/2` raise `Web.TypeError` for a string that is not valid UTF-8,
and a match of `Web.URLPattern` with such a string gives no match.

## The regular expressions of a pattern

The message of an error of a pattern tells the component, the group, the
character, and the reason. The regular expressions of a pattern have the syntax
of ECMAScript with the flag `v`, where a `/` in a class needs a `\`:

```elixir
URLPattern.new(%{pathname: "/books/:id([^/]+)"})
# ** (Web.TypeError) The regular expression "[^/]+" of the group "id" in the
#    pathname pattern "/books/:id([^/]+)" is not valid at character 3: a "/"
#    in a class needs a "\" before it.

URLPattern.new(%{pathname: "/books/:id([^\\/]+)"})
```

## The time of a match

A match of `Web.URLPattern` costs time that is linear in the length of the
input: the regular expressions match with a Pike VM, not with backtracking. A
regular expression with a backreference, a lookaround, a string in a class
(`[\q{ab}]`), or a quantifier with a large count needs backtracking: its match
has a limit of steps, and raises `Web.RangeError` at the limit. A match never
gives a wrong result.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, url_pattern_match_limit: steps` | 1000000 | The largest count of steps of a match of `Web.URLPattern`: steps of backtracking (approximately 20 ms), or, for a pattern that needs no backtracking, the states of the pattern at each character. A match that needs more steps raises `Web.RangeError`. Use a smaller limit when the patterns come from persons that you do not trust. |
