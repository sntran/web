defmodule Web.WPT.QuickJS.WebSocketStreamTest do
  # The files of `websockets/stream/tentative/` of WPT with the variant
  # `?default`: `Web.WebSocketStream` and `Web.WebSocketError` (the pull
  # request whatwg/websockets#48), in QuickJS. See
  # `Web.WPT.QuickJS.WebSocketTest` for the other files of `websockets/`,
  # and `Web.WPT.QuickJS.WebSocketSecureTest` for the variant `?wss`.
  #
  # A stream of the library stops when the linger time of the application
  # goes by after its end, because the BEAM does not collect a process. A
  # page of JavaScript keeps each object that it refers to. A test of these
  # files reads the error of a stream after the close of the connection:
  # on a busy machine, more than the default linger time of 5 s can go by
  # before that read. Thus this module sets the linger time to the time
  # limit of a run, as `Web.WPT.QuickJS.FetchTest`. The setting applies to
  # the application, thus the module cannot run at the same time as other
  # tests.
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000
  @moduletag :capture_log

  alias Web.Test.QuickJS.WPT

  @files [
    "websockets/stream/tentative/close.any.js?default",
    "websockets/stream/tentative/read.any.js?default",
    "websockets/stream/tentative/remote-close.any.js?default",
    "websockets/stream/tentative/websocket-error.any.js",
    "websockets/stream/tentative/write.any.js?default"
  ]

  setup_all do
    previous = Application.fetch_env(:web, :linger)
    Application.put_env(:web, :linger, 300_000)

    on_exit(fn ->
      case previous do
        {:ok, linger} -> Application.put_env(:web, :linger, linger)
        :error -> Application.delete_env(:web, :linger)
      end
    end)
  end

  for path <- @files do
    test path do
      WPT.check!(unquote(path))
    end
  end
end
