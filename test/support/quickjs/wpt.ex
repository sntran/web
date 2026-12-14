defmodule Web.Test.QuickJS.WPT do
  @moduledoc false

  # The expected results of the files of web-platform-tests that QuickJS
  # runs against the library: see `Web.Test.QuickJS.Bridge`.
  #
  # The file `test/wpt/quickjs/expectations/<path of the test>.json` lists
  # each test that does not pass, with the group of its cause. A variant of
  # a file, such as `websockets/Close-1000.any.js?wss`, has its own list:
  # `<path of the test>.<variant>.json`, for example
  # `websockets/Close-1000.any.js.wss.json`. A test that is
  # not in the list must pass. A test in the list that passes is also an
  # error: remove it from the list, as the library now follows the Standard.
  # The exception is a test with a group of `@unstable`: its result can
  # change from run to run, thus it can pass or fail, and it stays in the
  # list.
  #
  # The lists are the same for each toolchain. A group of a limit of
  # `:crypto` that a later version of `:crypto` removes is an expected
  # failure only on a node that does not have the function: on a node that
  # has it, the test must pass. See `crypto_functions/0`.
  #
  # With the environment variable `WPT_UPDATE=1`, a run writes the lists
  # again from its results. It keeps the entries of the tests that pass
  # only because the node has a function of `:crypto`: a node without the
  # function needs them.

  alias Web.Internal.Crypto.MLDSA
  alias Web.Test.QuickJS.Bridge

  @root Path.expand("../../wpt/quickjs/expectations", __DIR__)
  @newer_standard "standard: the current Standard changed this test"
  @microtask "runner: the library does the steps of a later microtask before the call returns"
  @creation_order "runner: the promises settle in the sequence of their creation"
  @new_error "runner: an error of the library is a new object each time"
  @no_images "scope: the library has no canvas and no images of HTML"

  # The groups of the tests whose result can change from run to run, for a
  # cause that the runner cannot remove. Such a test can pass or fail.
  @slow_calls "runner: each call waits until the library is at rest, and the test allows 200 ms for some calls"
  @deferred_race "runner: a deferred call of the layer and the next statement of JavaScript race"
  @slow_marks "runner: each call waits until the library is at rest, and the test allows 20 ms between two calls"
  @fast_send "runner: on a busy machine, the server of the run can send the messages of the test in less than the 2 seconds of the test"
  @slow_reconnect "runner: on a busy machine, a reconnection can take more than the 250 ms over the reconnection time that the test allows"
  @slow_timer_calls "runner: each call takes some milliseconds, thus a short timer can end before the next statement starts the next timer"
  @unstable [
    @slow_calls,
    @deferred_race,
    @slow_marks,
    @fast_send,
    @slow_reconnect,
    @slow_timer_calls
  ]

  @doc """
  Runs the WPT file at `path`, and compares the results with the list.
  Returns the run, for more checks.
  """
  def check!(path) do
    run = path |> Bridge.run!() |> stable_names()

    if System.get_env("WPT_UPDATE") in ["1", "true"] do
      write!(path, run)
    else
      compare!(path, run)
    end

    run
  end

  # The name of a test can have a URL of the server of the run, whose port
  # changes from run to run: the list has `<port>` in its place.
  defp stable_names(run) do
    stable = &Regex.replace(~r/(\.test):\d+/, &1, "\\1:<port>")

    %{
      run
      | order: Enum.map(run.order, stable),
        results: Map.new(run.results, fn {name, result} -> {stable.(name), result} end)
    }
  end

  defp compare!(path, run) do
    expected = read(path)
    failures = Map.reject(expected["failures"], fn {_name, cause} -> has_function?(cause) end)

    problems =
      harness_problem(expected, run) ++
        for name <- run.order,
            {status, message} = run.results[name],
            problem = problem(name, status, message, failures),
            do: problem

    if problems != [] do
      raise ExUnit.AssertionError,
        message:
          "#{length(problems)} results of #{path} differ from #{relative(file(path))}:\n" <>
            Enum.join(Enum.take(problems, 20), "\n") <> "\n" <> log(run)
    end

    :ok
  end

  defp harness_problem(expected, run) do
    if run.status == Map.get(expected, "harness", "OK"),
      do: [],
      else: ["  the harness: #{run.status} #{run.message}"]
  end

  defp problem(name, "PASS", _message, failures) do
    if Map.has_key?(failures, name) and failures[name] not in @unstable,
      do: "  passes now, remove it from the list: #{name}",
      else: nil
  end

  defp problem(name, status, message, failures) do
    if Map.has_key?(failures, name),
      do: nil,
      else: "  #{status}: #{name}: #{message}"
  end

  defp log(%{log: ""}), do: ""
  defp log(%{log: log}), do: "The output of QuickJS:\n" <> String.slice(log, 0, 2_000)

  defp read(path) do
    case File.read(file(path)) do
      {:ok, text} -> JSON.decode!(text)
      {:error, :enoent} -> %{"harness" => "OK", "failures" => %{}}
    end
  end

  # The list has one line for each test, in the sequence of the names: a
  # change of the library shows as a small change of the file.
  defp write!(path, run) do
    # A test with an unstable result is in the list also when it passes.
    failures =
      for name <- run.order,
          {status, message} = run.results[name],
          cause = cause(path, name, message),
          status != "PASS" or cause in @unstable do
        {name, cause}
      end

    # The entries that a node without a function of `:crypto` needs. A
    # failure of the run comes first.
    kept =
      for {name, cause} <- read(path)["failures"],
          has_function?(cause),
          Map.has_key?(run.results, name),
          do: {name, cause}

    failures = failures ++ kept
    target = file(path)

    if failures == [] and run.status == "OK" do
      _ = File.rm(target)
    else
      lines =
        failures
        |> Enum.uniq_by(&elem(&1, 0))
        |> Enum.sort()
        |> Enum.map_join(",\n", fn {name, cause} ->
          "    #{JSON.encode!(name)}: #{JSON.encode!(cause)}"
        end)

      File.mkdir_p!(Path.dirname(target))

      File.write!(target, """
      {
        "harness": #{JSON.encode!(run.status)},
        "failures": {
      #{lines}
        }
      }
      """)
    end

    :ok
  end

  defp file(path), do: Path.join(@root, String.replace(path, "?", ".", global: false) <> ".json")
  defp relative(path), do: Path.relative_to(path, File.cwd!())

  @doc """
  The group of the cause of a failure, from the path of the test, its name,
  and its message. The groups that start with `runner:` are things that the
  runner does not have yet. The groups that start with `library:` are
  differences of the library from the Standard. The group `standard:` is
  for a test of the pinned WPT commit that the current Standard changed.
  The group `scope:` is for a test of an API that the library will not
  have.
  """
  def cause(path, name, message) do
    message = message || ""
    Enum.find_value(causes(), "library: a different result", &match(&1, path, name, message))
  end

  @no_view_type "scope: the library has only Uint8Array views"
  @no_guard "scope: a server runtime has no guard for forbidden headers"
  @no_microtask "runner: the library reacts before the microtasks of JavaScript"
  @empty_form "standard: RFC 7578 and each browser give the close delimiter for an empty form"

  # The rules, in their sequence: the first rule that gives a group wins.
  defp causes do
    [
      # The read of next() makes the stream pull again. In JavaScript the
      # pull runs before read() returns. In the runner, the call of that
      # pull is deferred, and does not hold the answer of the read: the
      # cancel of return() can come first. On a busy machine, the pull
      # sometimes comes first (2 to 3 runs of 40, also before round 5). The
      # same race is in the variant with no await.
      {:test, "streams/readable-streams/async-iterator.any.js",
       ~r/^next\(\) that succeeds; return\(\)( \[no awaiting\])?$/, @deferred_race},
      # The views of the library are `Web.Uint8Array` values. A BYOB read
      # into a view with elements of more than one byte, or into a
      # `DataView`, needs a view type of that kind.
      {:test, "streams/readable-byte-streams/general.any.js", ~r/Uint16Array|Uint32Array/,
       @no_view_type},
      {:test, "streams/readable-byte-streams/read-min.any.js", ~r/Uint16Array|DataView/,
       @no_view_type},
      # These two tests read into a `Uint16Array` and a `BigUint64Array`, but
      # their names do not tell it. With a byte view, the first read fills
      # its view with one byte, and the byobRequest of the pull is null. The
      # second test checks the type of the view of the result.
      {:test, "streams/readable-byte-streams/general.any.js",
       "ReadableStream with byte source: cancel() with partially filled pending pull() request",
       @no_view_type},
      {:test, "streams/readable-byte-streams/patched-global.any.js",
       "Patched then() sees byobRequest after filling all pending pull-into descriptors",
       @no_view_type}
    ] ++
      microtask_causes() ++
      file_api_dom_causes() ++
      timer_causes() ++
      server_causes() ++
      performance_causes() ++
      event_source_causes() ++
      web_socket_causes() ++
      messaging_causes() ++
      web_locks_causes() ++ transfer_causes() ++ crypto_causes() ++ base_causes()
  end

  # The rules of the files of `navigator` and of the Web Locks API.
  defp web_locks_causes do
    [
      # The WinterTC Minimum Common API asks only for `userAgent` of
      # `navigator`. The other members of `NavigatorID` are for a browser.
      {:test,
       "html/webappapis/system-state-and-capabilities/the-navigator-object/navigator.any.js",
       ~r/^(appCodeName|appName|appVersion|platform|product)$/,
       "scope: navigator has only userAgent and locks"},
      # The global object of a file that loads `idlharness.js` is a
      # dedicated worker (see `runner.js`), but its `navigator` is a
      # `Navigator`.
      {:test, "web-locks/idlharness.https.any.js", "WorkerNavigator interface: attribute locks",
       "runner: no WorkerNavigator"},
      # A string of Elixir is UTF-8: a lone surrogate of a name becomes
      # U+FFFD before it comes to the library.
      {:test, "web-locks/resource-names.https.any.js", ~r/0xD800|0xDC00|not valid UTF-16/,
       "runner: no lone surrogate in a string"},
      # These tests open a window (`window.open()`), and the files of
      # `bfcache/` then go back to the page of the test.
      {:path, "web-locks/windows.https.window.js", "scope: a server runtime has no other window"},
      {:path, "web-locks/bfcache/", "scope: a server runtime has no back/forward cache"},
      {:path, "web-locks/storage-buckets.tentative.https.any.js",
       "scope: a server runtime has no storage buckets"}
    ]
  end

  # The groups of the limits of `:crypto` that Crypto 5.11 (Erlang/OTP
  # 29.2) removes, each with its function in
  # `Web.Internal.Crypto.MLDSA.functions/0`. A test of such a group is an
  # expected failure only on a node that does not have the function.
  @no_ml_dsa_seed "library: :crypto does not give the seed of an ML-DSA key that it generates"
  @no_ml_dsa_context "library: :crypto has no context string for ML-DSA"

  defp crypto_functions, do: %{@no_ml_dsa_seed => :seed, @no_ml_dsa_context => :context}

  # True when the node has the function of `:crypto` that removes the
  # limit of the group `cause`.
  defp has_function?(cause) do
    case Map.fetch(crypto_functions(), cause) do
      {:ok, function} -> Map.fetch!(MLDSA.functions(), function)
      :error -> false
    end
  end

  # The rules of the files of the Web Cryptography API.
  defp crypto_causes do
    random = "WebCryptoAPI/getRandomValues.any.js"
    modern = "WebCryptoAPI/modern-algos/"

    # A hybrid KEM of the draft makes its ML-KEM key from a seed.
    hybrid = "library: no hybrid KEM, because :crypto cannot make an ML-KEM key from a seed"

    # The algorithms of "Modern Algorithms in the Web Cryptography API" that
    # `:crypto` (OTP 28 and 29) does not give, with the files of each.
    missing = [
      {"library: no AES-OCB, because :crypto has no OCB mode",
       ~w(encrypt_decrypt/aes_ocb generateKey/failures_AES-OCB generateKey/successes_AES-OCB
          import_export/AES-OCB_importKey serialization/aes-ocb)},
      {hybrid, ~w(generateKey/failures_Hybrid-KEM generateKey/successes_Hybrid-KEM
          import_export/Hybrid-KEM_importKey serialization/hybridkem)},
      {"library: no KMAC, because :crypto has no KMAC",
       ~w(generateKey/failures_kmac generateKey/successes_kmac import_export/KMAC_importKey
          serialization/kmac sign_verify/kmac)},
      {"library: no Argon2, because :crypto has no Argon2",
       ~w(derive_bits_keys/argon2 import_export/Argon2_importKey)},
      {"library: no cSHAKE, TurboSHAKE, and KangarooTwelve, because :crypto has no Keccak permutation",
       ~w(digest/cshake digest/turboshake digest/kangarootwelve)}
    ]

    [
      # The test makes an iframe, and removes it while the algorithm is
      # normalized.
      {:path, "WebCryptoAPI/algorithm-discards-context.https.window.js",
       "runner: the document of a window file has only a title, thus no elements"},
      # A `Float32Array` or a `DataView` comes to the library as a
      # `Web.Uint8Array`, which is of an integer type.
      {:test, random, ~r/^(Float16 arrays|Float arrays|DataView)$/, @no_view_type},
      # For `idlharness.js`, the global object of the runner is a dedicated
      # worker (see `runner.js`), with no interface `WorkerGlobalScope`.
      {:test, "WebCryptoAPI/idlharness.https.any.js",
       "WorkerGlobalScope interface: attribute crypto",
       "runner: the global object has no interface WorkerGlobalScope"},
      # The tests of the hybrid KEMs in the files of all the KEMs.
      {:test, modern <> "encap_decap/encap_decap_bits.https.any.js", ~r/^MLKEM\d+-/, hybrid},
      {:test, modern <> "encap_decap/encap_decap_keys.https.any.js", ~r/^MLKEM\d+-/, hybrid},
      {:test, modern <> "getPublicKey.https.any.js", ~r/MLKEM\d+-/, hybrid},
      {:test, modern <> "supports-modern.https.any.js", ~r/MLKEM\d+-/, hybrid},
      # Crypto 5.10 and earlier sign and verify with no context string: a
      # context that is not empty is a `NotSupportedError`.
      {:test, modern <> "supports-modern.https.any.js", ~r/^supports validates ML-DSA-\d+ /,
       @no_ml_dsa_context},
      # An import of a private key (the formats "raw-seed", "pkcs8", and
      # "jwk" all give the seed), and the vectors of the decapsulation.
      {:text, ["The library cannot make an ML-KEM key from a seed"],
       "library: :crypto cannot make an ML-KEM key from a seed"},
      # The tests export a private key that `generateKey()` gives. Crypto
      # 5.11 gives the seed of an ML-DSA key.
      {:text, ["The library does not know the seed of the ML-KEM key"],
       "library: :crypto does not give the seed of an ML-KEM key that it generates"},
      {:text, ["The library does not know the seed of the ML-DSA key"], @no_ml_dsa_seed}
    ] ++
      for {group, prefixes} <- missing, prefix <- prefixes, do: {:path, modern <> prefix, group}
  end

  # The rules of the files of server-sent events (`EventSource`).
  defp event_source_causes do
    no_origin = "scope: a library has no document, thus no origin and no header Origin"
    no_cookies = "scope: the library has no cookie store"

    [
      # `cors.py` gets the header `Origin` of the request with no default:
      # with no header, the handler fails (status 500), and the event source
      # fails the connection.
      {:path, "eventsource/eventsource-cross-origin-redirect-origin.any.js", no_origin},
      {:test, "eventsource/request-cache-control.any.js", ~r/cors\.py/, no_origin},
      {:test, "eventsource/eventsource-cross-origin.window.js", ~r/ use( recon)?$/, no_origin},
      # A server runtime does no CORS check: the response of another origin
      # with no `Access-Control-Allow-Origin` is open.
      {:test, "eventsource/eventsource-cross-origin.window.js",
       "EventSource: cross-origin No allow-origin should fail",
       "scope: a server runtime does no CORS check"},
      # These handlers use cookies: the first response sets a cookie, and
      # the next request sends it. The runner has no handler for them.
      {:test, "eventsource/eventsource-close.window.js", "EventSource: close(), test events",
       no_cookies},
      {:path, "eventsource/eventsource-reconnect.window.js", no_cookies},
      {:path, "eventsource/request-credentials.window.js", no_cookies},
      # The test starts in the event `load` of the window, and calls
      # `window.stop()`.
      {:path, "eventsource/eventsource-request-cancellation.window.js",
       "runner: no event load, and no window.stop()"},
      # The test measures the time between two events `open`, with the
      # clock, and allows 1000 ms ± 25 %. In 1 full run with cover, on a
      # busy machine (load 4 to 12 on 4 cores), the time was more than
      # 1250 ms. The two files with a reconnection time of 3000 ms allow
      # 750 ms more.
      {:test, "eventsource/format-field-retry-bogus-2.any.js", "format-field-retry-bogus-2",
       @slow_reconnect}
    ]
  end

  # The rules of the files of `websockets/`.
  defp web_socket_causes do
    clean_close =
      "runner: the server ends a connection with a TCP close, not a reset, thus the library sees a clean close"

    [
      # The option bag of the constructor (`{protocols}`) and the option
      # `targetAddressSpace` of Local Network Access are proposals: the
      # constructor of the WebSockets Standard takes a string or a sequence.
      {:path, "websockets/constructor/option-bag.any.js",
       "standard: the test checks an option bag of the constructor that the WebSockets Standard does not have"},
      {:path, "websockets/constructor/target-address-space.any.js",
       "scope: a server runtime has no Local Network Access (targetAddressSpace)"},
      # The page of a `.https.` file is on HTTPS in WPT. A server runtime has
      # no secure context and blocks no mixed content.
      {:path, "websockets/mixed-content.https.any.js",
       "scope: a server runtime has no secure context, thus no check of mixed content"},
      # The close algorithm of the writable side of the pull request
      # whatwg/websockets#48 starts the closing handshake and returns:
      # `close()` of the writer does not wait for the end of the handshake.
      {:test, "websockets/stream/tentative/close.any.js",
       "writer close() promise should not resolve until handshake completes",
       "standard: in whatwg/websockets#48, close() of the writable side does not wait for the closing handshake"},
      # The server sends its close frame, then reads a message of the client
      # in the place of the close frame of the client: this is an error of
      # `pywebsocket3` (`ConnectionTerminatedException`). Python then closes
      # the socket with bytes that it did not read, and the system sends a
      # reset: the close is not clean. The server of the runner reads until
      # the client closes (see `Web.Test.QuickJS.Server.WebSocket`).
      {:test, "websockets/stream/tentative/remote-close.any.js",
       "close with unwritten data should not be considered clean", clean_close},
      {:test, "websockets/stream/tentative/write.any.js",
       ~r/^(a write that was incomplete at close time should reject|garbage collection after close with a pending write promise should not crash)$/,
       clean_close},
      # The server measures the time that 16 messages of 1 MiB take, while
      # the test reads no message for 2 seconds. In 1 full run of the
      # module of 4, on a busy machine, the time was 0.12 seconds. The run
      # of this file alone passed 20 times of 20.
      {:test, "websockets/stream/tentative/backpressure-receive.any.js",
       "backpressure should be applied to received messages", @fast_send},
      # The test writes one message of 8 MiB while the server reads nothing
      # for 2 seconds, and expects that the write takes these 2 seconds. A
      # write of the library is complete when the socket took the bytes,
      # and a socket of the VM takes the 8 MiB at once (in about 10 ms). The
      # test passed only while the bridge sent the bytes as a JSON array of
      # numbers: the conversion took more than 2 seconds.
      {:test, "websockets/stream/tentative/backpressure-send.any.js",
       "backpressure should be applied to sent messages",
       "library: a write is complete when the socket takes the bytes, and a socket of the VM takes the 8 MiB of the message at once"},
      # The library has no SharedArrayBuffer: a shared buffer goes to the
      # library as a buffer that is not shared.
      {:test, "websockets/stream/tentative/write.any.js",
       "writing a view on a shared buffer should be rejected",
       "runner: a buffer goes to the library as its bytes, with no shared flag"}
    ]
  end

  # The rules of the files of `structuredClone()`, `MessageChannel`,
  # `MessagePort`, and `BroadcastChannel`.
  defp messaging_causes do
    no_elements = "runner: the document of a window file has only a title, thus no elements"
    no_stack = "runner: a DOMException of the library has no stack of JavaScript"

    safe = "html/infrastructure/safe-passing-of-structured-data/"
    stack = safe <> "structured-cloning-error-stack"

    [
      # The document of the runner has only a title: see `runner.js`. These
      # tests make an iframe or another element.
      {:path, "webmessaging/Channel_postMessage_transfer_xsite_incoming_messages.window.js",
       no_elements},
      {:path, "webmessaging/postMessage_MessagePorts_xsite.sub.window.js", no_elements},
      {:path, "webmessaging/broadcastchannel/origin.window.js", no_elements},
      {:path, "webmessaging/message-channels/detached-iframe.window.js", no_elements},
      {:test, stack <> "-optional.sub.window.js", ~r/iframe\)$/, no_elements},
      {:test, stack <> ".window.js",
       "structuredClone() preserves .stack on a thrown DOMException", no_elements},
      # A canvas, an image, and a `FileList` of HTML are not in the scope
      # of the library.
      {:test, safe <> "transfer-errors.window.js", ~r/ImageBitmap/, @no_images},
      {:test, safe <> "window-postmessage.window.js", ~r/ImageData|ImageBitmap 1x1/, @no_images},
      {:test, safe <> "window-postmessage.window.js", ~r/FileList/,
       "scope: the library has no FileList"},
      # The layer reads the message, and runs its getters, before the call
      # of the library. The library checks the transfer list before it
      # reads the message, as the HTML Standard specifies: in JavaScript,
      # the getter of the test throws first.
      {:test, safe <> "transfer-errors.window.js",
       ~r/^Cannot transfer the same (ArrayBuffer|MessagePort) twice$/,
       "runner: the layer reads the message before the library checks the transfer list"},
      # A DOMException of JavaScript becomes a `Web.DOMException`, which has
      # a name and a message. The library cannot keep a stack of JavaScript:
      # the clone has a new stack. The Standard makes a stack optional.
      {:test, stack <> ".window.js", "structuredClone() preserves .stack on DOMException",
       no_stack},
      {:test, stack <> "-optional.sub.window.js", "page-created DOMException (structuredClone())",
       no_stack},
      # Each error of QuickJS has its stack as an own property: also the
      # error that the test makes.
      {:test, stack <> ".window.js",
       "structuredClone() preserves .stack via [[Stack]] internal slot, not as own property",
       "runner: an error of QuickJS has the own property stack"},
      # QuickJS has `SharedArrayBuffer`. A page with no COOP and no COEP is
      # not cross-origin isolated, and has no such global.
      {:test, safe <> "shared-array-buffers/no-coop-coep.https.any.js",
       "SharedArrayBuffer constructor does not exist without COOP+COEP",
       "runner: QuickJS has SharedArrayBuffer also with no cross-origin isolation"},
      {:path, safe <> "shared-array-buffers/serialization-via-idb.any.js",
       "scope: the library has no IndexedDB"},
      # The library sends the message to the process of each other channel
      # at once. That process fires the event before the call returns, thus
      # before the next statement closes the channel. In a browser, the
      # task of the event checks the closed flag of the channel later.
      {:test, "webmessaging/broadcastchannel/basics.any.js",
       "messages aren't delivered to a port closed after calling postMessage.",
       "runner: the library does the steps of a later task before the call returns"},
      # The library has no document, thus no origin: the origin of a message
      # of a `BroadcastChannel` is the name of the node.
      {:test, "webmessaging/broadcastchannel/basics.any.js",
       "postMessage results in correct event",
       "scope: a library has no document, thus no origin and no header Origin"},
      # `userActivation` of `MessageEvent` is a tentative feature: it is not
      # in the HTML Standard. A server runtime has no user activation.
      {:path, "webmessaging/message-channels/user-activation.tentative.any.js",
       "scope: a server runtime has no user activation"}
    ]
  end

  # The rules of the transfer of a stream: the copies of the tests of
  # `streams/transferable/` in `test/wpt/quickjs/local/`.
  defp transfer_causes do
    readable = "local/transferable-readable-stream.window.js"
    reason = "local/transferable-reason.window.js"

    [
      # The start of the original stream is complete, and the stream pulled,
      # before `postMessage()` returns. In JavaScript the start is complete
      # in a later microtask, after the read of the transfer: then one pull
      # serves the two. The test expects one pull.
      {:test, readable,
       ~r/^cancel should (be propagated to the original|abort a pending read\(\))$/, @microtask},
      # The cancel of the transferred stream comes to the original stream
      # before the call returns, thus before the next statement closes the
      # original stream or enqueues a chunk: that statement throws. In a
      # browser, the cancel is a message of a port, thus a later task.
      {:test, readable, ~r/^race between cancel\(\) and (close|enqueue)\(\) should be benign$/,
       "runner: the library does the steps of a later task before the call returns"},
      # A reason of `cancel()` goes to the library as a reference to the
      # JavaScript value: the clone of a symbol, of a function, or of an
      # error is the same value, with its own properties.
      {:test, reason,
       ~r/^(reason with a type of '(symbol|function)'|other attributes of a TypeError|a TypeError message should)/,
       "runner: a JavaScript object or symbol is a reference in the library, thus its clone is the same value"}
    ]
  end

  # The rules of the files of the Performance Timeline and of User Timing.
  defp performance_causes do
    observer_task =
      "runner: the library runs the task of an observer before the call that queued it returns"

    nil_detail = "runner: nil is undefined in JavaScript, and an entry with no detail has null"

    [
      # These tests allow 20 ms between a mark and the call of `now()` after
      # it. Each call waits until the processes of the run are at rest: on a
      # busy machine, the two calls took 60 ms. In a browser, the calls take
      # no time.
      {:test, "user-timing/mark.any.js", ~r/^Entry \d+ startTime is approximately correct/,
       @slow_marks},
      # The library runs the task of an observer in the callback process of
      # the global object, after the call that made the entry. The runner
      # answers a call when the library is at rest: the callback ran then,
      # before the next statement of JavaScript, with the entries that came
      # before it. In a browser, the task runs after the script, thus the
      # next statements can take the entries, or disconnect the observer.
      {:test, "performance-timeline/po-disconnect.any.js",
       ~r/^(An observer disconnected after a mark must not have its callback invoked|Entries queued before disconnect\(\) are not delivered after re-observing)$/,
       observer_task},
      {:test, "performance-timeline/po-entries-sort.any.js",
       "getEntries, getEntriesByType, getEntriesByName sort order", observer_task},
      {:test, "performance-timeline/po-takeRecords.any.js",
       "Test PerformanceObserver's takeRecords()", observer_task},
      # The layer calls a JavaScript function with no `this` value. The
      # Standard gives the observer as the `this` value of its callback.
      {:test, "performance-timeline/po-observe.any.js",
       "Check observer callback parameter and this values",
       "runner: the layer calls a callback with no this value"},
      # The layer makes a new array at each read of a `FrozenArray`.
      {:test, "performance-timeline/supportedEntryTypes.any.js",
       "supportedEntryTypes caches result", "runner: a FrozenArray is a new array at each read"},
      # An entry with no detail has the detail `nil`: the bridge gives it to
      # JavaScript as `undefined`. The Standard gives `null`.
      {:test, "user-timing/mark-l3.any.js",
       "mark entries' detail and startTime are customizable.", nil_detail},
      {:test, "user-timing/measure-with-dict.any.js",
       "measure entries' detail and start/end are customizable", nil_detail},
      {:test, "user-timing/structured-serialize-detail.any.js",
       ~r/the detail is not provided, just return a null value/, nil_detail}
    ]
  end

  # The rules of the files whose `fetch` goes to the library and to the
  # server of WPT of the run: see `server/4` in the bridge.
  defp server_causes do
    no_cache = "scope: the library has no HTTP cache"

    [
      # The library has no HTTP cache: each request goes to the server. With
      # no cache, the steps "HTTP-network-or-cache fetch" set the cache mode
      # to "no-store" (step 8.24), thus also "only-if-cached" goes to the
      # network, with no network error.
      {:path, "fetch/api/request/request-cache-", no_cache},
      {:test, "resource-timing/sizes-cache.any.js",
       "PerformanceResourceTiming sizes caching test", no_cache},
      # The second response of these tests comes from the cache: its
      # `deliveryType` is "cache". With no cache, it is "".
      {:test, "resource-timing/delivery-type.tentative.any.js",
       ~r/^PerformanceResourceTiming deliveryType test, (same origin|cross origin, TAO passes)\.$/,
       no_cache},
      # The bridge answers the call of `fetch` when the processes of the run
      # are at rest: the server of the run gave the response, and the
      # promise of `fetch` is fulfilled before the next statement aborts the
      # signal. In a browser, the abort comes first.
      {:test, "fetch/api/abort/general.any.js",
       "Aborting rejects with abort reason when aborted after fetch() called",
       "runner: the fetch is complete when its call returns"},
      # The abort errors the body. The first read disturbs the stream:
      # "consume body" then rejects a second read with `TypeError`, as the
      # body is unusable. The test expects the abort reason two times.
      {:test, "fetch/api/abort/general.any.js", "Call text() twice on aborted response",
       "standard: the Standard rejects a second read of an aborted body with TypeError"},
      # The proxy of `META: pac` gives the response. A library has no
      # origin, thus each response is a "basic" response: a request in the
      # mode "no-cors" to a different origin gets no "opaque" response.
      {:test, "fetch/api/request/request-bad-port.any.js",
       "Request on a port that is not bad should succeed through the proxy.",
       "scope: a library has no document, thus no origin and no header Origin"},
      # `idlharness.js` tests each interface of the IDL of the File API. The
      # library has no `FileReader` and no `FileReaderSync`: the promises of
      # `Blob` replace them. The HTML Standard makes a `FileList` for an
      # `input` element.
      {:test, "FileAPI/idlharness.any.js", ~r/FileReader/,
       "scope: the library has no FileReader"},
      {:test, "FileAPI/idlharness.any.js", ~r/^FileList /, "scope: the library has no FileList"}
    ]
  end

  # The rules of the timers of HTML.
  defp timer_causes do
    [
      # The handler of `setTimeout` is a string of code here: the library
      # runs only a function, thus the file stops with a TypeError, and the
      # test does not end.
      {:test, "html/webappapis/timers/evil-spec-example.any.js",
       "Interaction of setTimeout and WebIDL",
       "scope: the library does not run a string of code"},
      # The test starts timers of 2 ms, 1 ms and 0 ms, and expects them to
      # end in the sequence of their times. Each call of the runner takes
      # about 9 ms: the timer of 2 ms ends before the runner starts the
      # timer of 0 ms. In a browser, the calls take no time.
      {:test, "html/webappapis/timers/zero-settimeout.any.js", ~r/./, @slow_timer_calls}
    ]
  end

  # The rules of the File API, of `FormData`, and of the DOM Standard.
  defp file_api_dom_causes do
    [
      # These tests allow 200 ms between the set of a blob, which gives the
      # file its `lastModified`, and `Date.now()` some calls later. Each call
      # waits until the processes of the run are at rest: on a busy machine,
      # the calls took up to 858 ms. In a browser, the calls take no time.
      {:test, "xhr/formdata/set-blob.any.js", ~r/^(blob|file without lastModified)/, @slow_calls},
      # A library has no document, thus no origin: the origin of a blob URL
      # is opaque, its serialization is "null". The test expects the origin
      # of the page of WPT.
      {:test, "FileAPI/url/url-format.any.js", ~r/origin|parses correctly/,
       "scope: a library has no document, thus a blob URL has an opaque origin"},
      # The URL parser of the Standard resolves the blob URL entry of a
      # `blob:` URL, thus a `Request` keeps the blob also after a revoke.
      # `Web.URL` and `Web.Request` do not keep it: the dispatcher reads the
      # store when the fetch starts.
      {:test, "FileAPI/url/url-with-fetch.any.js", ~r/^Revoke blob URL after creating Request/,
       "library: a Request does not keep the blob of its blob URL"}
    ]
  end

  # The Streams Standard reacts to the end of `start` and of `pull`, and to
  # a chunk of a tee, in a microtask. The library reacts at once, and the
  # bridge answers when the library is at rest. Thus in these tests the
  # library pulls before the next statement of JavaScript, or a cancel of
  # JavaScript comes after a pull that the Standard does later.
  defp microtask_causes do
    for {path, names} <- [
          {"streams/readable-byte-streams/general.any.js",
           [
             "Automatic pull() after start() and read()",
             "Automatic pull() after start() and read(view)",
             "autoAllocateChunkSize",
             "Respond to pull() by enqueue() asynchronously",
             "Respond to multiple pull() by separate enqueue()",
             "getReader(), read(view), then cancel()",
             "read() twice, then enqueue() twice",
             "Multiple read(view), close() and respond()",
             "Multiple read(view), big enqueue()",
             "Multiple read(view) and multiple enqueue()"
           ]},
          {"streams/readable-byte-streams/read-min.any.js",
           [
             "getReader(), read({ min }), then cancel()",
             "cancel() with partially filled pending read({ min }) request"
           ]},
          {"streams/readable-byte-streams/tee.any.js",
           ["respond() and close() while both branches are pulling"]}
        ],
        name <- names do
      prefix =
        if String.ends_with?(path, "tee.any.js"),
          do: "ReadableStream teeing with byte source: ",
          else: "ReadableStream with byte source: "

      {:test, path, prefix <> name, @no_microtask}
    end ++
      [
        {:test, "streams/readable-byte-streams/respond-after-enqueue.any.js",
         "byobRequest.respond() after enqueue() with double read should not crash",
         @no_microtask},
        {:test, "streams/readable-streams/async-iterator.any.js",
         ~r/^next\(\) that succeeds; return\(\)|^return\(\); next\(\) with delayed cancel\(\) \[no awaiting\]/,
         @no_microtask},
        # A getter `then` on `Object.prototype` runs in a reaction of the
        # runner, during the answer of a request.
        {:text, ["came during the request"], "runner: a request in a getter of Object.prototype"}
      ]
  end

  defp base_causes do
    [
      # The Encoding Standard now starts a new decoder after a fatal error
      # ("Set this's do not flush to false"). These tests expect the state
      # of the decoder after the error.
      {:test, "encoding/textdecoder-mistakes.any.js",
       "EUC-JP JIS0212 state after a fatal streaming error", @newer_standard},
      {:test, "encoding/textdecoder-mistakes.any.js", "fatal stream: iso-2022-jp",
       @newer_standard},
      # The library does at once the steps that JavaScript does in a later
      # microtask, for example the start of a stream or the end of a write.
      # The bridge answers a call when the library is at rest: thus a test
      # sees the end of these steps before JavaScript does them.
      {:test, "streams/readable-streams/general.any.js",
       ~r/^ReadableStream: should (call pull when trying to read from a started, empty stream|only call pull once on a non-empty stream read from before start fulfills)$/,
       @microtask},
      {:test, "streams/readable-streams/tee.any.js",
       "ReadableStream teeing: errors in the source should propagate to both branches",
       @microtask},
      {:test, "streams/readable-streams/reentrant-strategies.any.js",
       "tee() inside size() should work", @microtask},
      {:test, "streams/writable-streams/floating-point-total-queue-size.any.js", ~r//,
       @microtask},
      # The bridge sends the settled promises in the sequence in which
      # JavaScript made them, not in the sequence in which they settled.
      {:test, "encoding/streams/backpressure.any.js", ~r//, @creation_order},
      # The size function of a strategy object is a usual JavaScript function
      # of the layer: it has a prototype, and its length is 1.
      {:test, "streams/queuing-strategies.any.js",
       ~r/size should (not have a prototype property|not be a constructor|have the right length)$/,
       "runner: the size function of a strategy is a usual function"},
      # An error that the library makes is a new JavaScript object each time
      # that it goes to JavaScript.
      {:test, "streams/readable-streams/bad-strategies.any.js",
       ~r/^Readable stream: invalid strategy\.size return value/, @new_error},
      {:test, "streams/writable-streams/bad-strategies.any.js",
       "Writable stream: invalid strategy.size return value", @new_error},
      {:text, ["apply() should not be called"], "runner: the layer calls a callback with apply"},
      # The library cannot read a property of a JavaScript object, such as
      # `byteLength`. A binary of Elixir is bytes: a string has a byte length.
      {:test, "streams/writable-streams/byte-length-queuing-strategy.any.js", ~r//,
       "runner: the library cannot read a property of a JavaScript object"},
      {:test, "streams/queuing-strategies.any.js",
       "ByteLengthQueuingStrategy: size behaves as expected with strange arguments",
       "library: a binary has a byte length, and an object is not a map"},
      # `TextEncoderStream` converts a chunk to a string with `String.Chars`
      # of Elixir, not with the conversion of JavaScript.
      {:test, "encoding/streams/encode-bad-chunks.any.js", ~r//,
       "scope: the rules of JavaScript to convert a value to a string"},
      # The Fetch Standard forbids some headers for the code of a web page,
      # such as `Cookie` and `Set-Cookie`, and allows only some headers for
      # a request in the mode "no-cors". A server runtime has no page and no
      # CORS: Node.js and Deno send each header too. The guard "immutable"
      # of a response is in the library.
      {:path, "fetch/api/headers/headers-no-cors.any.js", @no_guard},
      {:test, "fetch/api/headers/headers-forbidden-override.any.js", ~r/is forbidden to use/,
       @no_guard},
      {:test, "fetch/api/headers/header-setcookie.any.js",
       "Set-Cookie is a forbidden response header", @no_guard},
      {:test, "fetch/api/request/request-headers.any.js",
       ~r/^(Adding invalid (no-cors )?request header|Check that (no-cors )?request constructor is filtering)/,
       @no_guard},
      # The rules of the files of `Request`, `Response`, and the body.
      #
      # A binary of Elixir is bytes. A JavaScript string that a stream gives
      # comes to the library as a binary, and a body takes a binary as a
      # chunk of bytes: Elixir code makes streams of binaries. The Fetch
      # Standard requires a `Uint8Array`.
      {:test, "fetch/api/response/response-stream-bad-chunk.any.js",
       ~r/^ReadableStream with non-Uint8Array chunk/,
       "library: a binary chunk of a body is bytes"},
      # Each browser encodes a form with no entries as the close delimiter
      # of RFC 7578, and fails these tests (wpt.fyi). The library does the
      # same: `formData()` of that body gives a form, as in
      # `fetch/api/body/formdata.any.js`.
      {:test, "fetch/api/response/response-consume-empty.any.js",
       "Consume empty FormData response body as text", @empty_form},
      {:test, "fetch/api/request/request-consume-empty.any.js",
       "Consume empty FormData request body as text", @empty_form},
      # A JSON object is a map of Elixir, and a map has no sequence of its
      # keys: the bridge gives the keys of the object in the sequence of the
      # map. The `fetch` of a `data:` URL is in the library: the test now
      # comes to this step.
      {:test, "fetch/api/response/json.any.js", "Ensure the correct JSON parser is used",
       "library: a JSON object is a map, which has no sequence of its keys"},
      # The library gives each branch of the clone its own chunk. A buffer of
      # JavaScript that comes back from the library is a new object: thus
      # the first branch cannot give the same object.
      {:test, "fetch/api/response/response-clone.any.js",
       "Check response clone use structureClone for teed ReadableStreams (Uint8Arraychunk)",
       "runner: a buffer of JavaScript comes back as a new object"},
      {:test, "fetch/api/response/response-clone.any.js",
       ~r/^Check response clone use structureClone for teed ReadableStreams/, @no_view_type},
      # The BEAM has no shared memory: a chunk from a `SharedArrayBuffer` is
      # a usual buffer in the library.
      {:test, "compression/compression-bad-chunks.any.js", ~r/shared|SharedArrayBuffer/,
       "scope: the BEAM has no shared memory"},
      # `Response.json()` serializes a JavaScript value. The library gets a
      # reference to a JavaScript object, and a lone surrogate becomes
      # U+FFFD before it comes to the library.
      {:test, "fetch/api/response/response-static-json.any.js",
       ~r/encodes JSON objects correctly|propagates JSON serializer errors|with input/,
       "runner: a JavaScript value for JSON"},
      # The rules of the TransformStream, the WritableStream, and the pipe.
      # In JavaScript, the start of a stream, the end of a write or a close,
      # and the reaction to a cancel come in a microtask after the call. The
      # bridge answers a call when the library is at rest, thus these steps
      # are complete before the next statement of the test. For example, a
      # writable stream is "errored" where JavaScript has it "erroring" (its
      # start is not complete), and a write that JavaScript queues starts.
      {:test, "streams/transform-streams/cancel.any.js",
       "readable.cancel() and a parallel writable.close() should reject if a transformer.cancel() calls controller.error()",
       @microtask},
      {:test, "streams/transform-streams/errors.any.js",
       ~r/^(abort should set the close reason for the writable when it happens before cancel during start|controller\.error\(\) should (do nothing the second time it is called|close writable immediately after readable\.cancel\(\)))/,
       @microtask},
      {:test, "streams/transform-streams/general.any.js",
       "terminate() should abort writable immediately after readable.cancel()", @microtask},
      {:test, "streams/transform-streams/reentrant-strategies.any.js",
       ~r/^writer\.(write|close|abort)\(\) inside size\(\) should work$/, @microtask},
      {:test, "streams/transform-streams/terminate.any.js",
       ~r/^controller\.error\(\) after controller\.terminate\(\) with(out)? queued chunk/,
       @microtask},
      {:test, "streams/writable-streams/aborting.any.js",
       ~r/^(Aborting a WritableStream (before it starts|prevents further writes after any|puts it in an errored state|causes any outstanding write)|Closing but then immediately aborting|promises returned from other writer methods should be rejected when writer abort\(\) happens during sink start|WritableStream if sink's abort throws, the promise returned by multiple writer\.abort\(\)s is the same|when calling abort\(\) twice on the same stream)/,
       @microtask},
      # The stream of this test has started when `getWriter()` returns: the
      # close of the listener of the signal is in flight, and it completes.
      # In JavaScript, the start is complete in a later microtask: the close
      # waits, and the abort rejects it. `test/web/writable_stream_abort_listener_test.exs`
      # has the two cases.
      {:test, "streams/writable-streams/aborting.any.js",
       "recursive close() call from abort() aborting signal (not started)", @microtask},
      {:test, "streams/writable-streams/close.any.js",
       ~r/^(when close is called on a WritableStream in writable state, ready should return a fulfilled promise|releaseLock\(\) should not change the result of sync close\(\)|close\(\) on an erroring stream should reject)$/,
       @microtask},
      {:test, "streams/writable-streams/general.any.js",
       "ready promise should fire before closed on releaseLock", @microtask},
      {:test, "streams/writable-streams/reentrant-strategy.any.js",
       "writer.write() promises should resolve in the standard order", @microtask},
      {:test, "streams/writable-streams/start.any.js",
       "when start() rejects, writer promises should reject in standard order", @microtask},
      {:test, "streams/piping/general-addition.any.js",
       "enqueue() must not synchronously call write algorithm", @microtask},
      {:test, "streams/piping/multiple-propagation.any.js",
       ~r/^Piping from an errored readable stream to (an erroring|a closing) writable stream$/,
       @microtask},
      # The promises of a write, an abort, and `closed` settle in the same
      # step of the library. The bridge sends them in the sequence of their
      # creation.
      {:test, "streams/writable-streams/aborting.any.js",
       ~r/^(writer\.abort\(\)|controller\.error\(\)), .*while there is an in-flight (write|close), and then finish|^writer\.abort\(\) while there is an in-flight write, and then finish the write with rejection$/,
       @creation_order},
      # The conversion of WebIDL to an async sequence is not in the layer
      # yet: `ReadableStream.from()` needs it.
      {:text, ["async_sequence is not in the layer"], "runner: no async sequence"},
      # A string of Elixir is UTF-8: a lone surrogate of a JavaScript string
      # becomes U+FFFD before it comes to the library. These tests split a
      # character between two chunks.
      {:test, "encoding/streams/encode-utf8.any.js", ~r/surrogate|split/,
       "runner: no lone surrogate in a string"},
      # The runner times out a test only when the library is at rest, and
      # JavaScript has nothing to do: a promise of the library does not
      # settle.
      {:text, ["Test timed out"], "library: a promise does not settle"},
      {:text, ["Invalid high water mark"], "library: the checks of a high water mark"},
      # The library will not have `XMLHttpRequest` and `FileReader`: `fetch`
      # and the promises of `Blob` replace them.
      {:text, ["'XMLHttpRequest' is not defined"], "scope: the library has no XMLHttpRequest"},
      {:text, ["'FileReader' is not defined"], "scope: the library has no FileReader"},
      # A server runtime has no canvas, no images, no notifications, and no
      # IndexedDB of a browser.
      {:text, ["'OffscreenCanvas' is not defined"], @no_images},
      {:text, ["'Image' is not defined"], @no_images},
      {:text, ["'Notification' is not defined"], "scope: a server runtime has no notifications"},
      {:text, ["'indexedDB' is not defined"], "scope: the library has no IndexedDB"},
      {:name, ~r/'(\w+)' is not defined/, "runner: no "},
      {:name, ~r/The library has no ([\w.?]+\/\d)/, "library: no "},
      {:text, ["ArgumentError", "TypeError"], "library: ArgumentError, not TypeError"}
    ]
  end

  defp match({:test, test_path, %Regex{} = regex, group}, path, name, _message),
    do: if(same_file?(path, test_path) and Regex.match?(regex, name), do: group)

  defp match({:test, test_path, test_name, group}, path, name, _message),
    do: if(same_file?(path, test_path) and name == test_name, do: group)

  defp match({:path, prefix, group}, path, _name, _message),
    do: if(String.starts_with?(path, prefix), do: group)

  defp match({:text, texts, group}, _path, _name, message),
    do: if(Enum.all?(texts, &String.contains?(message, &1)), do: group)

  defp match({:name, regex, group}, _path, _name, message) do
    case capture(regex, message) do
      nil -> nil
      name -> group <> name
    end
  end

  # A rule for a file is also for each variant of the file. A rule for a
  # variant, such as `websockets/Close-1000.any.js?wss`, is only for it.
  defp same_file?(path, test_path),
    do: path == test_path or String.starts_with?(path, test_path <> "?")

  defp capture(regex, message) do
    case Regex.run(regex, message) do
      [_match, name] -> name
      nil -> nil
    end
  end
end
