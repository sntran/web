# `Web.MessageChannel`: a worker gets a port, and its secrets stay behind
# that port. A process that has the other port can ask the worker, and
# only the worker reads the secrets.
#
# The script needs no network.
#
# Usage: mix run examples/secure_worker.exs

use Web

defmodule SecureWorker do
  # Starts a worker. The worker gets the port of its requests as a message
  # on `inbox`, and then answers each request on that port.
  def start(inbox) do
    spawn_link(fn ->
      worker = self()
      MessagePort.onmessage(inbox, fn event -> send(worker, {:port, event.data}) end)

      receive do
        {:port, port} ->
          # The listener runs in a process of the port. It gives each
          # request to the worker, thus the secrets stay in the worker.
          MessagePort.onmessage(port, fn event -> send(worker, {:request, event.data}) end)
          serve(port, %{"db_password" => "s3cr3t", "signing_key" => "key-v1"})
      end
    end)
  end

  defp serve(port, secrets) do
    receive do
      {:request, key} ->
        reply =
          case Map.fetch(secrets, key) do
            {:ok, value} -> {:ok, value}
            :error -> {:error, "no secret #{key}"}
          end

        MessagePort.post_message(port, reply)
        serve(port, secrets)
    end
  end
end

parent = self()

# 1. Two channels: one to start the worker, and one for the requests.
%{port1: to_worker, port2: inbox} = MessageChannel.new()
%{port1: client, port2: service} = MessageChannel.new()

SecureWorker.start(inbox)
MessagePort.onmessage(client, fn event -> send(parent, {:reply, event.data}) end)

# 2. A transfer moves the port `service` in a message to `inbox`, where the
#    worker reads it. The handle of this process becomes detached.
MessagePort.post_message(to_worker, service, [service])

next_reply = fn ->
  receive do
    {:reply, reply} -> reply
  after
    200 -> :no_message
  end
end

# 3. The client port asks the worker.
MessagePort.post_message(client, "db_password")
IO.puts("client asks db_password: #{inspect(next_reply.())}")
MessagePort.post_message(client, "api_token")
IO.puts("client asks api_token:   #{inspect(next_reply.())}")

# 4. Before the transfer, a message on `service` went to the client. Now
#    the handle is detached: a message on it has no effect and gives no
#    error, as in a browser. Thus this process cannot send an answer to the
#    client in the place of the worker.
MessagePort.post_message(service, {:ok, "false answer"})
IO.puts("detached handle sends:   #{inspect(next_reply.())}")

MessagePort.close(client)
MessagePort.close(to_worker)
