# `Web.URL`, `Web.URLSearchParams`, and `Web.URLPattern`: a small router
# that matches requests with URL patterns.
#
# The script needs no network: it makes the requests, and does not send
# them.
#
# Usage: mix run examples/url_routing.exs

use Web

alias Web.URLPattern

# 1. The routes. A pattern is a string with a base URL, a full URL string,
#    or a map of the components of a URL. `:name` is a named group,
#    `:name(regexp)` is a group with a regular expression, and `*` matches
#    all the characters. A component that a map does not give is `*`: the
#    route `:health` matches each host, and its hostname group "0" is the
#    host.
api = "https://api.example.com"

routes = [
  {"GET", URLPattern.new("/books/:id(\\d+)", api), :show_book},
  {"GET", URLPattern.new("/books", api), :list_books},
  {"POST", URLPattern.new("/books", api), :create_book},
  {"GET", URLPattern.new("/files/*", api), :download},
  {"GET", URLPattern.new("https://:tenant.example.com/"), :tenant_home},
  {"GET", URLPattern.new(%{pathname: "/health"}), :health}
]

# 2. The router. `URLPattern.exec/2` takes a `Web.Request`, and matches its
#    URL. It gives `nil` when the URL does not match.
route = fn request ->
  Enum.find_value(routes, {:not_found, %{}}, fn {method, pattern, name} ->
    with true <- request.method == method,
         %{} = result <- URLPattern.exec(pattern, request) do
      {name, Map.merge(result.hostname.groups, result.pathname.groups)}
    else
      _no_match -> nil
    end
  end)
end

requests = [
  Request.new("https://api.example.com/books/42"),
  Request.new("https://api.example.com/books/latest"),
  Request.new("https://api.example.com/books?page=2&sort=title"),
  Request.new("https://api.example.com/books", method: "POST", body: "{}"),
  Request.new("https://api.example.com/files/2024/report.pdf"),
  Request.new("https://acme.example.com/"),
  Request.new("http://localhost:4000/health")
]

for request <- requests do
  {name, groups} = route.(request)
  IO.puts("#{request.method} #{Request.url(request)} -> #{name} #{inspect(groups)}")
end

# 3. The parts of a URL. A setter returns a new URL.
url = URL.new("https://api.example.com/books?page=2&sort=title")
params = URL.search_params(url)
IO.puts("page=#{URLSearchParams.get(params, "page")} sort=#{URLSearchParams.get(params, "sort")}")

params = URLSearchParams.set(params, "page", "3")
next_page = URL.search(url, URLSearchParams.to_string(params))
IO.puts("next page: #{URL.href(next_page)}")

# A relative URL needs a base URL. `can_parse/2` tells if a URL is valid.
IO.puts("relative: #{URL.href(URL.new("../authors/7", "https://api.example.com/books/42"))}")
IO.puts("valid URL? #{URL.can_parse("https://exa mple.com")}")
