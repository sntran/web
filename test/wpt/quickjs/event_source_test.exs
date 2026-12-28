defmodule Web.WPT.QuickJS.EventSourceTest do
  # Runs the files of web-platform-tests for server-sent events
  # (`EventSource`), with no change, in QuickJS against the library. See
  # `Web.Test.QuickJS.Bridge`, and `Web.Test.QuickJS.WPT` for the lists of
  # expected results.
  #
  # The library fetches the event streams from the server of WPT of the
  # run: see `server/4` in the bridge, and the handlers of
  # `eventsource/resources/` in `Web.Test.QuickJS.Handlers`. The server
  # holds the request of a new `EventSource` until the task of JavaScript
  # that made it ends: see `Web.Test.QuickJS.Server.hold/1`.
  #
  # The list has each `.any.js` and `.window.js` file. Not in the list:
  # the `.htm` files, which need a document and frames.
  use ExUnit.Case, async: true

  # Some tests wait for a reconnection: 3 seconds by default.
  @moduletag timeout: 300_000
  # A listener of JavaScript that throws is an error that the library logs.
  @moduletag :capture_log

  alias Web.Test.QuickJS.WPT

  @files [
    "eventsource/event-data.any.js",
    "eventsource/eventsource-close.window.js",
    "eventsource/eventsource-constructor-document-domain.window.js",
    "eventsource/eventsource-constructor-empty-url.any.js",
    "eventsource/eventsource-constructor-non-same-origin.window.js",
    "eventsource/eventsource-constructor-stringify.window.js",
    "eventsource/eventsource-constructor-url-bogus.any.js",
    "eventsource/eventsource-cross-origin-redirect-origin.any.js",
    "eventsource/eventsource-cross-origin.window.js",
    "eventsource/eventsource-eventtarget.any.js",
    "eventsource/eventsource-onmessage-trusted.any.js",
    "eventsource/eventsource-onmessage.any.js",
    "eventsource/eventsource-onopen.any.js",
    "eventsource/eventsource-prototype.any.js",
    "eventsource/eventsource-reconnect.window.js",
    "eventsource/eventsource-request-cancellation.window.js",
    "eventsource/eventsource-url.any.js",
    "eventsource/format-bom-2.any.js",
    "eventsource/format-bom-split.any.js",
    "eventsource/format-bom-utf-16.any.js",
    "eventsource/format-bom.any.js",
    "eventsource/format-comments.any.js",
    "eventsource/format-data-before-final-empty-line.any.js",
    "eventsource/format-field-data.any.js",
    "eventsource/format-field-event-empty.any.js",
    "eventsource/format-field-event.any.js",
    "eventsource/format-field-id-2.any.js",
    "eventsource/format-field-id-3.window.js",
    "eventsource/format-field-id-null.window.js",
    "eventsource/format-field-id-redirect.any.js",
    "eventsource/format-field-id.any.js",
    "eventsource/format-field-parsing.any.js",
    "eventsource/format-field-retry-bogus-2.any.js",
    "eventsource/format-field-retry-bogus.any.js",
    "eventsource/format-field-retry-empty.any.js",
    "eventsource/format-field-retry.any.js",
    "eventsource/format-field-unknown.any.js",
    "eventsource/format-leading-space.any.js",
    "eventsource/format-mime-bogus.any.js",
    "eventsource/format-mime-trailing-semicolon.any.js",
    "eventsource/format-mime-valid-bogus.any.js",
    "eventsource/format-newlines.any.js",
    "eventsource/format-null-character.any.js",
    "eventsource/format-utf-8.any.js",
    "eventsource/request-accept.any.js",
    "eventsource/request-cache-control.any.js",
    "eventsource/request-credentials.window.js",
    "eventsource/request-redirect.window.js",
    "eventsource/request-status-error.window.js"
  ]

  for path <- @files do
    test path do
      WPT.check!(unquote(path))
    end
  end
end
