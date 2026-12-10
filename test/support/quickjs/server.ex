defmodule Web.Test.QuickJS.Server do
  @moduledoc false

  # The HTTP server of a run of the QuickJS runner, for the tests of
  # Resource Timing: a `fetch` of such a test goes to the library, and the
  # library makes the "resource" entry. See `server/2` in the bridge.
  #
  # The server gives only the files of WPT that the bridge gives it, at
  # their paths from the root of WPT. Each other path gets the status 404:
  # the server does not download a file while a test waits. The server of
  # WPT also runs the Python handlers (`.py`) and has a second origin. This
  # server does not: the `fetch` of the runner refuses these URLs.

  @behaviour Plug

  import Plug.Conn

  @types %{
    ".idl" => "text/plain",
    ".js" => "text/javascript",
    ".json" => "application/json",
    ".png" => "image/png"
  }

  @doc """
  Starts a server on the loopback address, with a port that the system
  gives. `files` maps the path of each file of WPT to its local file.
  Returns the server and its URL.

  The server has one acceptor. An acceptor that starts while the server
  stops writes an error in the log, and the run of a test is short.
  """
  def start(files) do
    {:ok, server} =
      Bandit.start_link(
        plug: {__MODULE__, files},
        ip: :loopback,
        port: 0,
        startup_log: false,
        thousand_island_options: [num_acceptors: 1]
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    {server, "http://127.0.0.1:#{port}/"}
  end

  @doc "Stops the server."
  def stop(server), do: Supervisor.stop(server)

  @impl Plug
  def init(files), do: files

  @impl Plug
  def call(conn, files) do
    case Map.fetch(files, String.trim_leading(conn.request_path, "/")) do
      {:ok, file} ->
        type = Map.get(@types, Path.extname(file), "application/octet-stream")

        conn
        |> put_resp_header("content-type", type)
        |> send_resp(200, File.read!(file))

      :error ->
        send_resp(conn, 404, "")
    end
  end
end
