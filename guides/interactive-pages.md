# Interactive pages

A page can show each change at once, with no reload: a click of the user, and a
change of a different user. This guide does it with a [handler](handlers.md), and
with these parts of the HTML Standard and of the WebSockets Standard:

* a usual `<form>`, `<a>`, or `<button command>` makes each event;
* a WebSocket carries the events and the answers;
* a `<template for>` has the new HTML of one place of the page;
* the event `navigate` of the Navigation API gives each link its URL, its entry in
  the history, and the button Back, with no reload.

You write a template, and a function that gives the new state for an event. The
server makes the page again, compares it with the last one, and sends only the
places that are different.

The library has no function for this. The example has four small files that you
can copy, and that you can change.

```shell
mix run examples/interactive_page.exs
```

Open the page in two windows, and click in one of them.

| File in [`examples/interactive_page/`](https://github.com/sntran/web/tree/main/examples/interactive_page) | What it has |
| --- | --- |
| `place.ex` | The places of a page, and their comparison. Copy it. |
| `html.ex` | An engine for EEx that escapes each value. Copy it. |
| `live.ex` | The loop of a page on the server. Copy it. |
| `live.js` | The script of the page. Copy it. |
| `shop.ex` | The handler of the example, with its state and its events. |
| `page.ex` | The templates of the example. |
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
change: an input keeps its text, a button keeps the focus, and a dialog stays open.

```html
<template for="stock-3"><?start name="stock-3">6<?end></template>
```

You do not write this template: the comparison makes it. Three functions of
`place.ex` go in a template of the page:

| Function | What it is for |
| --- | --- |
| `place(name, value)` | A value, or a part of the page, that can change. |
| `list(name, items)` | Items that come and go. Each item is a place. |
| `initial(value)` | A value that the user changes in the browser, such as the `value` of an input. The comparison ignores it. |

The names of a page must be different from each other.

## The comparison

The engine in `html.ex` gives the parts of the page, and not one text. Thus the
comparison knows each place, and the smallest place around a difference changes:

| The difference | What the server sends |
| --- | --- |
| A value in a place | This place. |
| A text that is in no smaller place | The place around it. |
| A new item of a list | The item, with the marker of the end of the list or with the next item. |
| An item that is gone | An empty template: the item goes away. |
| A new sequence of the items, or no item that stays | The full list. |

Thus make a place as small as the change. In the example, a row is a place, and its
stock is a place in the row. In a list of 100 products, the page has 53 KB, and a
click sends a message of 118 bytes.

The comparison needs the page two times: the server makes the full page for each
event, and keeps the last one. For 100 products, this needs approximately 1 ms for
each event and each open page, and 0.3 MB of memory for each open page. For 1000
products, it needs 7 ms. Thus show a part of a long list, with a link to the next
part.

## The events

An event is a usual form. A button has the name of the action and its value:

```html
<form method="post">
  <button name="more" value="3">+</button>
</form>
```

The message of the socket is `more=3`, the same text as the body of a `POST`. One
function gets each event and the state of the page, and gives the new state:

```elixir
# A change of the products, of each user: the page reads them again.
defp change(:products, state), do: state

# A form or a command of the page.
defp change(%{"more" => id}, state), do: answer(Products.add_stock(id(id), 1), state)
```

The click does not change its page directly. It changes the products, and the
products tell each open page. Thus all the pages show the same.

### Commands

The attributes `command` and `commandfor` give a button an action with no form. The
commands of the HTML Standard need no script and no server:

```html
<button type="button" command="show-modal" commandfor="delete-3">Delete</button>
<dialog id="delete-3">
  Delete Coffee?
  <button type="button" command="close" commandfor="delete-3">Keep</button>
  <button name="delete" value="3">Delete</button>
</dialog>
```

The dialog is in the row. It stays open while the stock of the row changes, and it
goes away with the row. In a form, a button with a command needs `type="button"`.

A name that starts with `--` is your own command. `live.js` sends it to the server
as the same event as the button of a form. Thus the function `change/2` does not
change:

```html
<button command="--more" commandfor="stock" value="3">+</button>
```

| Use | For |
| --- | --- |
| A form | A change of the data. It also works with no script. |
| A command of the Standard | A dialog, or a popover. |
| Your own command | An action in a place where no form is. It needs the script. |

## The URL of a page

The state of a page is in its URL. One function reads it for the first request, for
a link, for a search, and for the button Back:

```elixir
@pages URLPattern.new(%{pathname: "/products{/:id}?"})

defp state(url) do
  %{pathname: %{groups: groups}} = URLPattern.exec(@pages, url)
  q = URLSearchParams.get(URL.search_params(url), "q") || ""
  %{id: groups["id"], q: q, error: ""}
end
```

A link is a usual `<a href="/products/3">`. The browser sends the event `navigate`
before it loads a page, and `live.js` calls `event.intercept()` when the URL agrees
with the pattern of the page. It then sends the URL through the socket, and the
server sends the difference between the two pages. The browser does the other work:
the URL, the history, the focus, and the scroll position.

A form with the method `GET` is a search. `live.js` sends it for each key, and the
URL changes with no new entry in the history.

## The loop of a page

The page and its socket have the same URL:

```elixir
if socket?(request),
  do: Live.open(request, event, live()),
  else: html(state(url), 200)
```

`Live.open/3` accepts the socket, and runs a loop for each open page. The events of
the loop come from two sources: the messages of the page, and the messages of a
`BroadcastChannel`. The loop is an `Enum.reduce/3`, and its accumulator is the state
of the page and its last HTML:

```elixir
state = options.change.(event, shown.state)
page = options.page.(state)
html = Place.changes(shown.page, page)
```

## The script of the page

`live.js` sends the events and the URLs, and puts the HTML that comes back in the
page. For this step, the method `streamAppendHTMLUnsafe` gives the HTML to the
parser of the browser, which knows `<template for>`. `innerHTML` cannot do this: it
parses the HTML apart from the page, where the markers are not.

| Part | Browsers that have it | In a different browser |
| --- | --- | --- |
| `<template for>` | New versions of Chrome and Edge | The function `replace` of `live.js` does the same steps. |
| Navigation API | Chrome and Edge 105, Firefox 147, Safari 26.2 | A link and a search load the page. |
| `command` | Chrome and Edge 135, Firefox 144, Safari 26.2 | The button does nothing. |

The example works in Chromium 158, Firefox 162, and WebKitGTK 2.52.

## With no script

The page works with no script, and also before the socket is open: the browser then
sends the form as a usual `POST`. The handler calls the same function `change/2`,
and redirects to the page. A form with an error gives the full page with the status
422. Only the commands with `--` need the script. With no socket, `live.js` sends
them as a `POST`, and loads the page again.

## A lost connection

The state of a page must not be only in the loop: the loop stops with the
connection. In the example, the product and the search are in the URL, and the
products are in their own process. Thus a page that connects again continues, also
after a new start of the server.

A page can miss a change while it has no connection. Thus each message has the
version of the page: a hash of its text. A page that connects again sends its URL
and its version. When the version is the same, the server sends nothing. When it is
different, the server sends the places again, and the inputs keep their text.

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

An input in a place that changes loses its text. Put the inputs outside such places,
or in a small place that does not change.

The loop makes the page again for each message of the channel. When many changes
come each second, send them to the channel together.

The application selects its template engine: `html.ex` is short because it has only
what the example uses. It also selects the server: the example uses Bandit.
