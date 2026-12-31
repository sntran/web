# Interactive pages

A page can show each change at once, with no reload: a click of the user, and a
change of a different user. This guide does it with a [handler](handlers.md), and
with these parts of the HTML Standard and of the WebSockets Standard:

* a usual `<form>` sends each event;
* a WebSocket carries the events and the answers;
* a `<template for>` has the new HTML of one place of the page.

The library has no function for this. The example has four small files that you
can copy, and that you can change.

```shell
mix run examples/interactive_page.exs
```

Open the page in two windows, and click in one of them.

| File in [`examples/interactive_page/`](https://github.com/sntran/web/tree/main/examples/interactive_page) | What it has |
| --- | --- |
| `place.ex` | The places of a page. Copy it. |
| `html.ex` | An engine for EEx that escapes each value. Copy it. |
| `live.ex` | The loop of a page on the server. Copy it. |
| `live.js` | The script of the page. Copy it. |
| `shop.ex` | The handler of the example. |
| `page.ex` | The HTML of the example. |
| `products.ex` | The data of the example. |

## The places of a page

Give a name to each place that can change:

```elixir
<td><%= place "stock-#{@product.id}", @product.stock %></td>
```

This gives two markers, which the user does not see:

```html
<td><?start name="stock-3">5<?end></td>
```

To change the place, the server sends a template with the same name. The browser
replaces all that is between the markers. The other parts of the page do not
change: an input keeps its text, and a button keeps the focus.

```html
<template for="stock-3"><?start name="stock-3">6<?end></template>
```

The browser removes the old markers too. Thus the new content has its own
markers, for the next change. The functions of `place.ex` write them:

| In the page | For a change | The effect |
| --- | --- | --- |
| `place(name, value)` | `patch(name, value)` | Replaces the place. |
| `list(name, items)` | `append(name, item)` | Adds an item after the last one. |
| `list(name, items)` | `patch_list(name, items)` | Replaces all the items. |
| `place(name, value)` | `remove(name)` | Removes the place. |

A place can have other places in it: a row of a table is a place, and its stock is
a place in the row. Make a place as small as the change. In a list of 100 products,
a click then sends 65 bytes, and not the list.

## The events

Each event is a usual form. A button has the name of the action and its value:

```html
<form method="post">
  <button name="more" value="3">+</button>
</form>
```

The message of the socket is `more=3`, the same text as the body of a `POST`. One
function gets each event and the state of the page. It gives the new state, and the
HTML of the places that changed. `[]` changes nothing:

```elixir
# A form of the page.
defp change(%{"q" => q}, state), do: search(%{state | q: q})
defp change(%{"more" => id}, state), do: answer(Products.add_stock(id(id), 1), state)

# A change of the products, of each user.
defp change({_version, {:stock, product}}, state),
  do: {state, patch("stock-#{product.id}", product.stock)}
```

The click does not send the new stock to its page. It changes the products, and the
products tell each open page, also the page of the click. Thus all the pages show
the same.

## The loop of a page

The page and its socket have the same URL:

```elixir
{"GET", "/products"} ->
  if socket?(request),
    do: Live.open(request, event, "products", state, &change/2),
    else: page(state)
```

`Live.open/5` accepts the socket, and runs a loop for each open page. The events of
the loop come from two sources: the messages of the page, and the messages of the
`BroadcastChannel` with the name `"products"`. The loop is an `Enum.reduce/3`, and
the state of the page is its accumulator:

```elixir
Enum.reduce(events(messages, channel), state, fn event, state ->
  {state, html} = change.(event, state)
  if html != [], do: write(socket, html)
  state
end)
```

## The script of the page

`live.js` does three things:

* it opens the socket, and opens it again after the connection is lost;
* it sends a form through the socket. A form with the method `GET` is a search: the
  script sends it for each key, and puts its fields in the URL of the page;
* it puts the HTML that comes back in the page.

For the last step, the method `streamAppendHTMLUnsafe` gives the HTML to the parser
of the browser, which knows `<template for>`. `innerHTML` cannot do this: it parses
the HTML apart from the page, where the markers are not.

| Browser | What it uses |
| --- | --- |
| New versions of Chrome and Edge | The parser of the browser. |
| Firefox, Safari, and older versions of Chrome and Edge | The function `replace` of `live.js`, with the same steps. |

The example works in Chromium 158, Firefox 162, and WebKitGTK 2.52.

## With no script

The page works with no script, and also before the socket is open: the browser then
sends the form as a usual `POST`. The handler calls the same function `change/2`,
and redirects to the page. A form with an error gives the full page with the status
422.

## A lost connection

The state of a page must not be only in the loop: the loop stops with the
connection. In the example, the search is in the URL, and the products are in their
own process. Thus a page that connects again continues, also after a new start of
the server.

A page can miss a change while it has no connection. Thus the products have a
version, and the page tells the version that it has. When the server has a newer
one, it sends the list again. When it has the same one, it sends nothing.

## Security

* **Escape each value.** The browser does not clean the HTML of
  `streamAppendHTMLUnsafe`. The engine in `html.ex` escapes a value for text and for
  an attribute with quotes. Do not put a value in a `<script>` or a `<style>`. Before
  you put a URL in `href`, examine its scheme: `javascript:` starts a script.
* **Examine each event.** A user can send each message, also one that no button of
  the page has. Examine the rights of the user for each event, and not only for the
  page. The socket gets the cookies of the page in its request.
* **A fault closes the socket.** In the example, `more=text` raises an error in the
  loop: the library reports it, the socket closes, and the page connects again.
* **A different site cannot use the session.** The constructor of the socket
  examines the header field `Origin`: see
  [The origin of the page](websockets.md#the-origin-of-the-page). For a `POST`, the
  example examines `Sec-Fetch-Site`.

## What the example does not have

The example does not compare the old HTML with the new HTML: your function says what
changed. An input in a place that changes loses its text. Put the inputs outside
such places.

The application selects its template engine. `phoenix_html` also has an engine that
escapes: with it, `html.ex` is not necessary. It also selects the server: the
example uses Bandit.
