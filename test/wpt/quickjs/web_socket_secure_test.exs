defmodule Web.WPT.QuickJS.WebSocketSecureTest do
  # The variant `?wss` of the files of `websockets/` of WPT: the library
  # connects to the port `wss` of the server of the run, with TLS. See
  # `Web.WPT.QuickJS.WebSocketTest` for the other variants.
  #
  # The certificate of the port has an authority of the tests, which the
  # library does not trust by default. Thus the setting `:tls_options` of
  # the library has the options of `Web.Test.QuickJS.Server.Certificate`
  # for the time of this module. The setting is global: the module is not
  # async, thus no other test runs at the same time.
  #
  # A stream of the library stops when the linger time goes by after its
  # end. A test of `stream/tentative/` reads the error of a stream after the
  # close of the connection: on a busy machine, more than the default
  # linger time of 5 s can go by before that read. Thus this module also
  # sets the linger time to the time limit of a run, as
  # `Web.WPT.QuickJS.WebSocketStreamTest`.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  @moduletag timeout: 300_000
  @moduletag :capture_log

  alias Web.Test.QuickJS.Bridge
  alias Web.Test.QuickJS.Server.Certificate
  alias Web.Test.QuickJS.WPT

  @files [
    "websockets/Close-1000-reason.any.js?wss",
    "websockets/Close-1000-verify-code.any.js?wss",
    "websockets/Close-1000.any.js?wss",
    "websockets/Close-1005-verify-code.any.js?wss",
    "websockets/Close-1005.any.js?wss",
    "websockets/Close-2999-reason.any.js?wss",
    "websockets/Close-3000-reason.any.js?wss",
    "websockets/Close-3000-verify-code.any.js?wss",
    "websockets/Close-4999-reason.any.js?wss",
    "websockets/Close-Reason-124Bytes.any.js?wss",
    "websockets/Close-delayed.any.js?wss",
    "websockets/Close-onlyReason.any.js?wss",
    "websockets/Close-readyState-Closed.any.js?wss",
    "websockets/Close-readyState-Closing.any.js?wss",
    "websockets/Close-reason-unpaired-surrogates.any.js?wss",
    "websockets/Close-server-initiated-close.any.js?wss",
    "websockets/Close-undefined.any.js?wss",
    "websockets/Create-asciiSep-protocol-string.any.js?wss",
    "websockets/Create-extensions-empty.any.js?wss",
    "websockets/Create-nonAscii-protocol-string.any.js?wss",
    "websockets/Create-protocol-with-space.any.js?wss",
    "websockets/Create-protocols-repeated-case-insensitive.any.js?wss",
    "websockets/Create-protocols-repeated.any.js?wss",
    "websockets/Create-url-with-space.any.js?wss",
    "websockets/Create-valid-url-array-protocols.any.js?wss",
    "websockets/Create-valid-url-binaryType-blob.any.js?wss",
    "websockets/Create-valid-url-protocol-empty.any.js?wss",
    "websockets/Create-valid-url-protocol-setCorrectly.any.js?wss",
    "websockets/Create-valid-url-protocol-string.any.js?wss",
    "websockets/Create-valid-url-protocol.any.js?wss",
    "websockets/Create-valid-url.any.js?wss",
    "websockets/Send-0byte-data.any.js?wss",
    "websockets/Send-65K-data.any.js?wss",
    "websockets/Send-before-open.any.js?wss",
    "websockets/Send-binary-65K-arraybuffer.any.js?wss",
    "websockets/Send-binary-arraybuffer.any.js?wss",
    "websockets/Send-binary-arraybufferview-float16.any.js?wss",
    "websockets/Send-binary-arraybufferview-float32.any.js?wss",
    "websockets/Send-binary-arraybufferview-float64.any.js?wss",
    "websockets/Send-binary-arraybufferview-int16-offset.any.js?wss",
    "websockets/Send-binary-arraybufferview-int32.any.js?wss",
    "websockets/Send-binary-arraybufferview-int8.any.js?wss",
    "websockets/Send-binary-arraybufferview-uint16-offset-length.any.js?wss",
    "websockets/Send-binary-arraybufferview-uint32-offset.any.js?wss",
    "websockets/Send-binary-arraybufferview-uint8-offset-length.any.js?wss",
    "websockets/Send-binary-arraybufferview-uint8-offset.any.js?wss",
    "websockets/Send-binary-blob.any.js?wss",
    "websockets/Send-data.any.js?wss",
    "websockets/Send-null.any.js?wss",
    "websockets/Send-paired-surrogates.any.js?wss",
    "websockets/Send-unicode-data.any.js?wss",
    "websockets/Send-unpaired-surrogates.any.js?wss",
    "websockets/basic-auth.any.js?wss",
    "websockets/binaryType-wrong-value.any.js?wss",
    "websockets/bufferedAmount-unchanged-by-sync-xhr.any.js?wss",
    "websockets/close-invalid.any.js?wss",
    "websockets/constructor.any.js?wss",
    "websockets/constructor/option-bag.any.js?wss",
    "websockets/constructor/target-address-space.any.js?wss",
    "websockets/constructor/third-param-ignored.any.js?wss",
    "websockets/eventhandlers.any.js?wss",
    "websockets/interfaces/WebSocket/close/close-connecting-async.any.js?wss",
    "websockets/send-many-64K-messages-with-backpressure.any.js?wss",
    "websockets/stream/tentative/abort.any.js?wss",
    "websockets/stream/tentative/backpressure-receive.any.js?wss",
    "websockets/stream/tentative/backpressure-send.any.js?wss",
    "websockets/stream/tentative/close.any.js?wss",
    "websockets/stream/tentative/constructor.any.js?wss",
    "websockets/stream/tentative/read.any.js?wss",
    "websockets/stream/tentative/remote-close.any.js?wss",
    "websockets/stream/tentative/write.any.js?wss"
  ]

  setup_all do
    previous = Application.fetch_env(:web, :tls_options)
    previous_linger = Application.fetch_env(:web, :linger)
    Application.put_env(:web, :tls_options, Certificate.tls_options())
    Application.put_env(:web, :linger, 300_000)

    on_exit(fn ->
      restore(:tls_options, previous)
      restore(:linger, previous_linger)
    end)
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:web, key, value)
  defp restore(key, :error), do: Application.delete_env(:web, key)

  for path <- @files do
    test path do
      WPT.check!(unquote(path))
    end
  end

  # The variant goes to the page, and the page connects to the port `wss`
  # with TLS: with no trust in the authority of the tests, the library
  # refuses the certificate of the port, and the file does not pass. A page
  # with no variant connects to the port `ws`, and the file passes.
  test "the variant ?wss connects to the port wss with TLS" do
    Application.put_env(:web, :tls_options, [])

    try do
      {%{results: results}, log} =
        with_log(fn -> Bridge.run!("websockets/Create-valid-url.any.js?wss") end)

      assert [{status, _message}] = Map.values(results)
      assert status in ["FAIL", "TIMEOUT"]
      assert log =~ "Unknown CA"
    after
      Application.put_env(:web, :tls_options, Certificate.tls_options())
    end
  end
end
