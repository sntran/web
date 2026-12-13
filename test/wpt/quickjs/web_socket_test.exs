defmodule Web.WPT.QuickJS.WebSocketTest do
  # The files of `websockets/` of WPT, in QuickJS against `Web.WebSocket`
  # and `Web.WebSocketStream`: the `.any.js` files, `constructor/`,
  # `interfaces/`, and `stream/tentative/` (the interfaces of the pull
  # request whatwg/websockets#48). The library connects to the WebSocket
  # ports of the server of the run: see `Web.Test.QuickJS.Server.WebSocket`.
  #
  # A file with the lines `// META: variant=...` runs one time for each
  # variant that the server can run. This module has the variant `?default`
  # (the port `ws`) and the files with no variant. The variant `?wss` (the
  # port `wss`, with TLS) is in `Web.WPT.QuickJS.WebSocketSecureTest`. The
  # variants `?wpt_flags=h2` (WebSocket over HTTP/2, RFC 8441) and
  # `?wpt_flags=websocket-h3` (WebSocket over HTTP/3, RFC 9220) do not run:
  # the server has no HTTP/2 port and no HTTP/3 port.
  #
  # The `.window.js` files of `websockets/` need a document, a frame, or
  # the cache of the history of a browser: they do not run.
  use ExUnit.Case, async: true

  @moduletag timeout: 300_000
  @moduletag :capture_log

  alias Web.Test.QuickJS.WPT

  @files [
    "websockets/Close-1000-reason.any.js?default",
    "websockets/Close-1000-verify-code.any.js?default",
    "websockets/Close-1000.any.js?default",
    "websockets/Close-1005-verify-code.any.js?default",
    "websockets/Close-1005.any.js?default",
    "websockets/Close-2999-reason.any.js?default",
    "websockets/Close-3000-reason.any.js?default",
    "websockets/Close-3000-verify-code.any.js?default",
    "websockets/Close-4999-reason.any.js?default",
    "websockets/Close-Reason-124Bytes.any.js?default",
    "websockets/Close-delayed.any.js?default",
    "websockets/Close-onlyReason.any.js?default",
    "websockets/Close-readyState-Closed.any.js?default",
    "websockets/Close-readyState-Closing.any.js?default",
    "websockets/Close-reason-unpaired-surrogates.any.js?default",
    "websockets/Close-server-initiated-close.any.js?default",
    "websockets/Close-undefined.any.js?default",
    "websockets/Create-asciiSep-protocol-string.any.js?default",
    "websockets/Create-blocked-port.any.js",
    "websockets/Create-extensions-empty.any.js?default",
    "websockets/Create-http-urls.any.js",
    "websockets/Create-invalid-urls.any.js",
    "websockets/Create-non-absolute-url.any.js",
    "websockets/Create-nonAscii-protocol-string.any.js?default",
    "websockets/Create-on-worker-shutdown.any.js",
    "websockets/Create-protocol-with-space.any.js?default",
    "websockets/Create-protocols-repeated-case-insensitive.any.js?default",
    "websockets/Create-protocols-repeated.any.js?default",
    "websockets/Create-url-with-space.any.js?default",
    "websockets/Create-valid-url-array-protocols.any.js?default",
    "websockets/Create-valid-url-binaryType-blob.any.js?default",
    "websockets/Create-valid-url-protocol-empty.any.js?default",
    "websockets/Create-valid-url-protocol-setCorrectly.any.js?default",
    "websockets/Create-valid-url-protocol-string.any.js?default",
    "websockets/Create-valid-url-protocol.any.js?default",
    "websockets/Create-valid-url.any.js?default",
    "websockets/Send-0byte-data.any.js?default",
    "websockets/Send-65K-data.any.js?default",
    "websockets/Send-before-open.any.js?default",
    "websockets/Send-binary-65K-arraybuffer.any.js?default",
    "websockets/Send-binary-arraybuffer.any.js?default",
    "websockets/Send-binary-arraybufferview-float16.any.js?default",
    "websockets/Send-binary-arraybufferview-float32.any.js?default",
    "websockets/Send-binary-arraybufferview-float64.any.js?default",
    "websockets/Send-binary-arraybufferview-int16-offset.any.js?default",
    "websockets/Send-binary-arraybufferview-int32.any.js?default",
    "websockets/Send-binary-arraybufferview-int8.any.js?default",
    "websockets/Send-binary-arraybufferview-uint16-offset-length.any.js?default",
    "websockets/Send-binary-arraybufferview-uint32-offset.any.js?default",
    "websockets/Send-binary-arraybufferview-uint8-offset-length.any.js?default",
    "websockets/Send-binary-arraybufferview-uint8-offset.any.js?default",
    "websockets/Send-binary-blob.any.js?default",
    "websockets/Send-data.any.js?default",
    "websockets/Send-null.any.js?default",
    "websockets/Send-paired-surrogates.any.js?default",
    "websockets/Send-unicode-data.any.js?default",
    "websockets/Send-unpaired-surrogates.any.js?default",
    "websockets/binaryType-wrong-value.any.js?default",
    "websockets/bufferedAmount-unchanged-by-sync-xhr.any.js?default",
    "websockets/close-invalid.any.js?default",
    "websockets/constructor.any.js?default",
    "websockets/constructor/option-bag.any.js?default",
    "websockets/constructor/target-address-space.any.js?default",
    "websockets/constructor/third-param-ignored.any.js?default",
    "websockets/eventhandlers.any.js?default",
    "websockets/idlharness.any.js",
    "websockets/interfaces/WebSocket/close/close-connecting-async.any.js?default",
    "websockets/mixed-content.https.any.js",
    "websockets/referrer.any.js",
    "websockets/send-many-64K-messages-with-backpressure.any.js?default",
    "websockets/stream/tentative/close.any.js?default",
    "websockets/stream/tentative/read.any.js?default",
    "websockets/stream/tentative/remote-close.any.js?default",
    "websockets/stream/tentative/websocket-error.any.js",
    "websockets/stream/tentative/write.any.js?default"
  ]

  for path <- @files do
    test path do
      WPT.check!(unquote(path))
    end
  end
end
