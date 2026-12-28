defmodule Web.WPT.QuickJS.MessagingTest do
  # Runs the files of web-platform-tests for `structuredClone()`,
  # `MessageChannel`, `MessagePort`, and `MessageEvent` of the HTML
  # Standard, with no change, in QuickJS against the library. See
  # `Web.Test.QuickJS.Bridge`, and `Web.Test.QuickJS.WPT` for the lists of
  # expected results.
  #
  # A value goes to the library as structured data, and the library makes
  # the clone: see "Structured data" in the bridge. The event `message` of a
  # port, and of the window of a `.window.js` file, is a task of JavaScript:
  # see "Tasks" in the bridge.
  #
  # The list has each `.any.js` and `.window.js` file of `webmessaging/`,
  # of `html/infrastructure/safe-passing-of-structured-data/`, and of
  # `html/webappapis/structured-clone/`. The files of `BroadcastChannel`
  # are in `Web.WPT.QuickJS.BroadcastChannelTest`. Not in the list: the
  # `.htm` and `.html` files, which need a document and frames.
  use ExUnit.Case, async: true

  # A file of WPT can have thousands of tests, and WPT gives some files a
  # long time limit (`META: timeout=long`).
  @moduletag timeout: 300_000

  alias Web.Test.QuickJS.WPT

  @files [
    "html/infrastructure/safe-passing-of-structured-data/messagechannel.any.js",
    "html/infrastructure/safe-passing-of-structured-data/shared-array-buffers/serialization-via-idb.any.js",
    "html/infrastructure/safe-passing-of-structured-data/shared-array-buffers/serialization-via-notifications-api.any.js",
    "html/infrastructure/safe-passing-of-structured-data/structured-cloning-error-stack-optional.sub.window.js",
    "html/infrastructure/safe-passing-of-structured-data/structured-cloning-error-stack.window.js",
    "html/infrastructure/safe-passing-of-structured-data/transfer-errors.window.js",
    "html/infrastructure/safe-passing-of-structured-data/window-postmessage.window.js",
    "html/webappapis/structured-clone/structured-clone.any.js",
    "webmessaging/Channel_postMessage_Blob.any.js",
    "webmessaging/Channel_postMessage_DataCloneErr.any.js",
    "webmessaging/Channel_postMessage_clone_port.any.js",
    "webmessaging/Channel_postMessage_clone_port_error.any.js",
    "webmessaging/Channel_postMessage_event_properties.any.js",
    "webmessaging/Channel_postMessage_ports_readonly_array.any.js",
    "webmessaging/Channel_postMessage_target_source.any.js",
    "webmessaging/Channel_postMessage_transfer_target_port.any.js",
    "webmessaging/Channel_postMessage_transfer_xsite_incoming_messages.window.js",
    "webmessaging/Channel_postMessage_with_transfer_entangled.any.js",
    "webmessaging/Channel_postMessage_with_transfer_incoming_messages.any.js",
    "webmessaging/Channel_postMessage_with_transfer_outgoing_messages.any.js",
    "webmessaging/MessageEvent-trusted.window.js",
    "webmessaging/MessageEvent.any.js",
    "webmessaging/MessagePort_initial_disabled.any.js",
    "webmessaging/MessagePort_onmessage_start.any.js",
    "webmessaging/message-channels/basics.any.js",
    "webmessaging/message-channels/close.any.js",
    "webmessaging/message-channels/detached-iframe.window.js",
    "webmessaging/message-channels/dictionary-transferrable.any.js",
    "webmessaging/message-channels/historical.any.js",
    "webmessaging/message-channels/implied-start.any.js",
    "webmessaging/message-channels/no-start.any.js",
    "webmessaging/message-channels/transfer-from-closed-port.any.js",
    "webmessaging/message-channels/user-activation.tentative.any.js",
    "webmessaging/message-channels/worker-post-after-close.any.js",
    "webmessaging/message-channels/worker.any.js",
    "webmessaging/postMessage_MessagePorts_xsite.sub.window.js"
  ]

  for path <- @files do
    test path do
      WPT.check!(unquote(path))
    end
  end
end
