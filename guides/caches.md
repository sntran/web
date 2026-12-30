# Caches

`Web.CacheStorage` and `Web.Cache` are `caches` and `Cache` of the Service
Workers Standard: named lists of requests and their responses that your code
fills and reads.

```elixir
use Web

cache = await(CacheStorage.open("pages v1"))
await(Cache.put(cache, "https://example.com/", Response.new("hello")))

response = await(Cache.match(cache, "https://example.com/"))
await(Response.text(response))
# => "hello"

# `add/2` does the fetch itself, and refuses a response that is not `ok`.
await(Cache.add(cache, "https://www.iana.org/"))
await(CacheStorage.delete("pages v1"))
# => true
```

A cache is not [the HTTP cache](http-cache.md) of `Web.fetch/2`: the items do not
expire, `Cache-Control` has no effect, and `Web.fetch/2` does not use a cache. The
header `Vary` of a response has its effect. A new version of the application opens
a cache with a new name, and deletes the old one.

All the processes of the node share the caches, which are in memory. A match of
a URL reads a table and sends no message: many processes can read at the same
time. Each write is atomic. A response for one user, for example a response with
`Cache-Control: private`, must not go in a cache that the requests of other
users read.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, cache_quota: bytes` | 67108864 (64 MiB) | The largest size of all the caches of the node: the requests, the headers, and the bodies. A larger `put/3`, `add/2`, or `add_all/2` rejects with `Web.QuotaExceededError`, and changes nothing. The read of a body stops when it is larger. The size of an item is its size in the external term format: many items with small bodies need approximately two times that memory. `:infinity` gives no limit. |
