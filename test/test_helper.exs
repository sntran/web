# The tests with the tag `:cluster` start a second node. They do not run on a
# machine that cannot start Erlang distribution.
exclude =
  if Web.TestCluster.start_distribution() do
    []
  else
    IO.puts("Erlang distribution is not available: the tests with the tag :cluster do not run.")
    [:cluster]
  end

# The tests with the tag `:nghttp2` use a server of Node.js: see
# `test/support/nghttp2/server.js`. They do not run on a machine that has no
# program `node`, or that has a version before Node.js 14.
node? =
  with node when is_binary(node) <- System.find_executable("node"),
       {version, 0} <- System.cmd(node, ["--version"]),
       [_version, major] <- Regex.run(~r/\Av(\d+)\./, version) do
    String.to_integer(major) >= 14
  else
    _no_node -> false
  end

exclude =
  if node? do
    exclude
  else
    IO.puts("Node.js 14 or later is not available: the tests with the tag :nghttp2 do not run.")
    [:nghttp2 | exclude]
  end

# The tests with the tag `:socket_backend` connect with the option
# `inet_backend: :socket` of `:gen_tcp`. Some builds of Erlang/OTP have no
# working `socket` module: for example BEAM.com with Erlang/OTP 29.1, where
# `:socket.open/3` refuses the protocol TCP.
socket_backend? =
  try do
    case :socket.open(:inet, :stream, :tcp) do
      {:ok, socket} -> :socket.close(socket) == :ok
      {:error, _reason} -> false
    end
  rescue
    # A build with no `socket` NIF raises `notsup`.
    _error -> false
  end

exclude =
  if socket_backend? do
    exclude
  else
    IO.puts(
      "The socket back end of :gen_tcp is not available: the tests with the tag :socket_backend do not run."
    )

    [:socket_backend | exclude]
  end

# `:crypto` has ML-KEM and ML-DSA only with OpenSSL 3.5 or later. The tests
# with the tag `:ml_kem` or `:ml_dsa` need the algorithm. The tests with the
# tag `:no_ml_kem` or `:no_ml_dsa` check the library on a node where
# `:crypto` does not have it. Thus each node runs one of the two kinds.
crypto = :crypto.supports()

ml_tags = [
  {:ml_kem, :no_ml_kem, "ML-KEM", Keyword.get(crypto, :kems, []),
   [:mlkem512, :mlkem768, :mlkem1024]},
  {:ml_dsa, :no_ml_dsa, "ML-DSA", Keyword.get(crypto, :public_keys, []),
   [:mldsa44, :mldsa65, :mldsa87]}
]

exclude =
  Enum.reduce(ml_tags, exclude, fn {tag, opposite, name, supported, types}, exclude ->
    if Enum.all?(types, &(&1 in supported)) do
      [opposite | exclude]
    else
      IO.puts("#{name} is not available: the tests with the tag #{inspect(tag)} do not run.")

      [tag | exclude]
    end
  end)

# Crypto 5.11 (Erlang/OTP 29.2) adds two functions of ML-DSA: the key pair
# of a seed, and the context string. The library probes for each one when
# it starts, and the tags come from that probe:
# `Web.Internal.Crypto.MLDSA.functions/0`. The tests with the tag
# `:ml_dsa_seed` or `:ml_dsa_context` need the function. The tests with
# the tag `:no_ml_dsa_seed` or `:no_ml_dsa_context` check the limits of a
# node that does not have it. `test/web/internal/crypto_functions_test.exs`
# compares the probe with the version of `:crypto`.
functions = Web.Internal.Crypto.MLDSA.functions()

function_tags = [
  {:ml_dsa_seed, :no_ml_dsa_seed, "The key pair of an ML-DSA seed", functions.seed},
  {:ml_dsa_context, :no_ml_dsa_context, "The context string of ML-DSA", functions.context}
]

exclude =
  Enum.reduce(function_tags, exclude, fn {tag, opposite, name, available?}, exclude ->
    if available? do
      [opposite | exclude]
    else
      IO.puts("#{name} is not available: the tests with the tag #{inspect(tag)} do not run.")

      [tag | exclude]
    end
  end)

# The tests in `test/wpt/` are ports of web-platform-tests. A test with the
# tag `:wpt_failure` shows a known difference of this library from the
# Standard: a comment above it tells the difference. These tests do not run
# in the gate. Run them with `mix test --only wpt_failure`. Remove the tag
# when the library follows the Standard.
exclude = [:wpt_failure | exclude]

# In `mix test`, the VM loads a module through the code server at its first
# use. Many tests start at the same time, thus a first use can wait for a
# long time, for example the first raise of an exception. The tests then
# fail because of the time limit of a message, not because of a fault. Load
# the modules of the library and of Elixir before the tests start, as a
# release does.
# A module that cannot load, for example one for a different version of
# Erlang/OTP, does not stop the tests.
for app <- [:web, :elixir, :logger, :ex_unit] do
  _result = :code.ensure_modules_loaded(Application.spec(app, :modules))
end

# The default setting `:proxy` reads the proxy of the environment variables
# of the machine. The tests do not use it: a test that needs a proxy sets
# one. Thus the result of a test does not depend on the machine.
Application.put_env(:web, :proxy, nil)

# The tests of `Web.EventSource` send `retry: 0`, thus the event source
# connects again with no wait. The default minimum wait of 500 ms would
# make them slow. A test of the minimum sets the setting itself.
Application.put_env(:web, :event_source_min_reconnection_time, 0)

# The handler of `:logger` that sends the reports of errors to the tests:
# see `Web.Test.ReportForwarder`.
:ok = Web.Test.ReportForwarder.start()

# A machine that is busy can be slow, thus a message has more time to
# arrive than the default 100 ms: a test that uses much memory can stop a
# scheduler for some seconds, and the messages of the other tests then come
# late. A test that passes does not wait.
ExUnit.start(exclude: exclude, assert_receive_timeout: 5_000)
