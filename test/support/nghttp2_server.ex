defmodule Web.Test.Nghttp2Server do
  @moduledoc false

  # The server of Node.js of the tests with the tag `:nghttp2`: see
  # `test/support/nghttp2/server.js`. The standard error of the server is
  # the standard error of the tests: a message of Node.js shows in the
  # output of the run.
  #
  # A keeper process owns the port of the server, not the process that
  # starts it. ExUnit stops the process of `setup_all` before it runs the
  # callbacks of `on_exit/1`, and the stop of the owner closes the port.
  # Thus the server stays until `stop/1`. The stop sends the line "stop"
  # to the server, and waits for the exit status of the process of
  # Node.js: after the exit, the operating system closed all the sockets
  # of the server. The stop does not connect to a port of the server: after
  # the exit, a different program can use the same port.
  #
  # When the process of the tests stops, the standard input of the server
  # closes, and the server stops.

  @server Path.expand("nghttp2/server.js", __DIR__)

  @type t :: %{plain: :inet.port_number(), secure: :inet.port_number(), keeper: pid()}

  @doc "Starts a server with the arguments. Returns its two ports."
  @spec start([String.t()]) :: t()
  def start(arguments \\ []) do
    node = System.find_executable("node") || raise "The program `node` is not on this machine."
    caller = self()
    ref = make_ref()
    keeper = spawn(fn -> keep(node, arguments, caller, ref) end)
    monitor = Process.monitor(keeper)

    receive do
      {^ref, {:ok, plain, secure}} ->
        Process.demonitor(monitor, [:flush])
        %{plain: plain, secure: secure, keeper: keeper}

      {^ref, {:error, message}} ->
        raise message

      {:DOWN, ^monitor, :process, ^keeper, reason} ->
        raise "The keeper of the server of Node.js stopped: #{inspect(reason)}."
    end
  end

  @doc "Stops the server, and waits for the exit of its process."
  @spec stop(t()) :: :ok
  def stop(%{keeper: keeper}) do
    monitor = Process.monitor(keeper)
    send(keeper, :stop)

    receive do
      {:DOWN, ^monitor, :process, ^keeper, _reason} -> :ok
    after
      10_000 -> raise "The server of Node.js did not stop."
    end
  end

  defp keep(node, arguments, caller, ref) do
    port =
      Port.open({:spawn_executable, node}, [
        :binary,
        :exit_status,
        {:line, 1_024},
        args: [@server | arguments]
      ])

    # The server writes one line when its two ports are open.
    receive do
      {^port, {:data, {:eol, "ports " <> ports}}} ->
        [plain, secure] = ports |> String.split() |> Enum.map(&String.to_integer/1)
        send(caller, {ref, {:ok, plain, secure}})
        serve(port)

      {^port, {:exit_status, status}} ->
        send(caller, {ref, {:error, "The server of Node.js stopped with the status #{status}."}})
    after
      30_000 -> send(caller, {ref, {:error, "The server of Node.js did not write its ports."}})
    end
  end

  # The keeper stops when the process of Node.js stops.
  defp serve(port) do
    receive do
      {^port, {:exit_status, _status}} ->
        :ok

      {^port, {:data, _line}} ->
        serve(port)

      :stop ->
        true = Port.command(port, "stop\n")
        serve(port)
    end
  end
end
