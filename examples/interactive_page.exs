# A page that shows each change at once, with a handler, and a WebSocket or
# server-sent events. The server sends only the places of the page that changed, as
# HTML in a `<template for>`.
#
# The script starts the server on this machine, and stays until you stop it.
# Open the page in two windows, and click in one of them. The page also works
# with no script: turn JavaScript off in the browser. The guide "Interactive
# pages" explains the files in `examples/interactive_page/`.
#
# Usage: mix run examples/interactive_page.exs [port] [socket|events]

for file <- ~w(html place live live_socket live_events products page shop) do
  Code.require_file("interactive_page/#{file}.ex", __DIR__)
end

{port, way} =
  case System.argv() do
    [] -> {4000, "socket"}
    [port] -> {String.to_integer(port), "socket"}
    [port, way] when way in ["socket", "events"] -> {String.to_integer(port), way}
  end

Application.put_env(:shop, :script, "live_#{way}.js")

{:ok, _supervisor} =
  Supervisor.start_link(
    [
      {Shop.Products, ["Green tea", "Black tea", "Coffee"]},
      {Bandit, plug: {Web, Shop}, ip: :loopback, port: port, startup_log: false}
    ],
    strategy: :one_for_one
  )

IO.puts("Open http://localhost:#{port}/products in two windows. Stop with Ctrl+C, two times.")
Process.sleep(:infinity)
