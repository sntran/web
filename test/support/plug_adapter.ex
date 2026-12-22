defmodule Web.Test.PlugAdapter do
  @moduledoc false

  # A Plug adapter for the tests of the plug `Web`. It runs the adapter of
  # `Plug.Test`, and tells the test process each write. A script gives the
  # result of the next calls, for example a failure of a read when the
  # client goes away:
  #
  #     conn = PlugAdapter.conn(Plug.Test.conn(:post, "/", "body"), reads: [{:error, :closed}])
  #
  # The options:
  #
  #   * `:reads` - the results of the next calls of `read_req_body/2`, one
  #     for each call. After the script, the calls read the body of the
  #     conn of `Plug.Test`;
  #   * `:chunks` - the results of the next calls of `chunk/2`;
  #   * `:sends` - the results of the next calls of `send_resp/4` and
  #     `send_chunked/3`;
  #   * `:http_protocol` - the HTTP version of the conn.
  #
  # Each result is one of these:
  #
  #   * `:ok` - the adapter of `Plug.Test` does the call;
  #   * `{:more, data}` or `{:ok, data}` - the result of a read;
  #   * `{:error, reason}` - the call fails with that result;
  #   * `{:raise, exception}` - the call raises the exception;
  #   * `:pause` - the adapter sends `{Web.Test.PlugAdapter, :paused, pid}`
  #     to the test process, and waits for `{Web.Test.PlugAdapter, :go}`.
  #     Then it does the next step of the script for the same call:
  #     `[:pause, {:error, :closed}]` waits, and then fails.
  #
  # The adapter sends `{Web.Test.PlugAdapter, :chunk, data}` to the test
  # process for each chunk that it writes, and
  # `{Web.Test.PlugAdapter, :head, status}` for each head.

  @behaviour Plug.Conn.Adapter

  alias Plug.Adapters.Test.Conn, as: TestConn

  @doc """
  Puts this adapter in the conn of `Plug.Test`, with the script of
  `options`. The test process is the process that calls this function.
  """
  @spec conn(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def conn(%Plug.Conn{adapter: {TestConn, payload}} = conn, options \\ []) do
    payload = %{
      inner: payload,
      test: self(),
      reads: Keyword.get(options, :reads, []),
      chunks: Keyword.get(options, :chunks, []),
      sends: Keyword.get(options, :sends, []),
      http_protocol: Keyword.get(options, :http_protocol, payload.http_protocol)
    }

    %{conn | adapter: {__MODULE__, payload}}
  end

  @doc """
  Lets a call that waits continue.
  """
  @spec go(pid()) :: :ok
  def go(pid) do
    send(pid, {__MODULE__, :go})
    :ok
  end

  @impl true
  def send_resp(payload, status, headers, body) do
    step(payload, :sends, fn payload ->
      send(payload.test, {__MODULE__, :head, status})
      {:ok, sent, inner} = TestConn.send_resp(payload.inner, status, headers, body)
      {:ok, sent, %{payload | inner: inner}}
    end)
  end

  @impl true
  def send_file(payload, status, headers, path, offset, length) do
    {:ok, sent, inner} = TestConn.send_file(payload.inner, status, headers, path, offset, length)
    {:ok, sent, %{payload | inner: inner}}
  end

  @impl true
  def send_chunked(payload, status, headers) do
    step(payload, :sends, fn payload ->
      send(payload.test, {__MODULE__, :head, status})
      {:ok, sent, inner} = TestConn.send_chunked(payload.inner, status, headers)
      {:ok, sent, %{payload | inner: inner}}
    end)
  end

  @impl true
  def chunk(payload, body) do
    step(payload, :chunks, fn payload ->
      send(payload.test, {__MODULE__, :chunk, IO.iodata_to_binary(body)})
      {:ok, sent, inner} = TestConn.chunk(payload.inner, body)
      {:ok, sent, %{payload | inner: inner}}
    end)
  end

  @impl true
  def read_req_body(payload, options) do
    step(payload, :reads, fn payload ->
      {tag, data, inner} = TestConn.read_req_body(payload.inner, options)
      {tag, data, %{payload | inner: inner}}
    end)
  end

  @impl true
  def inform(payload, status, headers), do: TestConn.inform(payload.inner, status, headers)

  @impl true
  def upgrade(payload, protocol, options) do
    with {:ok, inner} <- TestConn.upgrade(payload.inner, protocol, options),
         do: {:ok, %{payload | inner: inner}}
  end

  @impl true
  def push(payload, path, headers), do: TestConn.push(payload.inner, path, headers)

  @impl true
  def get_peer_data(payload), do: TestConn.get_peer_data(payload.inner)

  @impl true
  def get_sock_data(payload), do: TestConn.get_sock_data(payload.inner)

  @impl true
  def get_ssl_data(payload), do: TestConn.get_ssl_data(payload.inner)

  @impl true
  def get_http_protocol(payload), do: payload.http_protocol

  # The next result of the script `key`, or the call of the adapter of
  # `Plug.Test`.
  defp step(payload, key, call) do
    case Map.fetch!(payload, key) do
      [] -> call.(payload)
      [:pause | rest] -> pause(%{payload | key => rest}, key, call)
      [result | rest] -> result(result, %{payload | key => rest}, call)
    end
  end

  defp pause(payload, key, call) do
    send(payload.test, {__MODULE__, :paused, self()})

    receive do
      {__MODULE__, :go} -> step(payload, key, call)
    end
  end

  defp result(:ok, payload, call), do: call.(payload)
  defp result({:more, data}, payload, _call), do: {:more, data, payload}
  defp result({:ok, data}, payload, _call), do: {:ok, data, payload}
  defp result({:error, reason}, _payload, _call), do: {:error, reason}
  defp result({:raise, exception}, _payload, _call), do: raise(exception)
end
