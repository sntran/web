# `Web.BroadcastChannel` between two nodes: a node revokes a token, and
# the channels with the same name on the other nodes get the message.
#
# The script starts Erlang distribution and a second node with `:peer`. It
# needs `epmd`: the script starts `epmd -daemon` when `epmd` is on the
# PATH.
#
# A channel trusts each connected node. Erlang distribution gives each
# node full access to the other nodes, and a channel does not check a
# message from a node: a process of a connected node can send a message
# that revokes a token, or one that does not, with each `origin`. Thus,
# the revocation is only as safe as each node of the cluster, and its
# cookie. Connect only the nodes that you trust.
#
# Usage: mix run examples/cluster_auth_sync.exs

use Web

# `defmodule` gives the bytecode of the module. The script loads it on the
# peer node below.
{:module, receiver, bytecode, _result} =
  defmodule AuthSync.Receiver do
    # Runs on the peer node. A channel "auth-sync" gives each message to
    # `parent`. The listener runs in the `AsyncContext` of the sender. The
    # channel stays while this process runs: it is the holder.
    def run(parent, request_id) do
      BroadcastChannel.new("auth-sync")
      |> BroadcastChannel.onmessage(fn event ->
        send(parent, {:received, event, AsyncContext.Variable.get(request_id)})
      end)

      send(parent, :ready)
      Process.sleep(:infinity)
    end
  end

# 1. Start distribution, and a peer node with the code of this project.
unless Node.alive?() do
  if epmd = System.find_executable("epmd"), do: System.cmd(epmd, ["-daemon"])
  {:ok, _pid} = Node.start(:"auth_sync_#{System.unique_integer([:positive])}", :shortnames)
end

{:ok, peer, peer_node} =
  :peer.start_link(%{
    name: :"auth_peer_#{System.unique_integer([:positive])}",
    args: [~c"-setcookie", Atom.to_charlist(Node.get_cookie())]
  })

:ok = :erpc.call(peer_node, :code, :add_paths, [:code.get_path()])
{:ok, _apps} = :erpc.call(peer_node, Application, :ensure_all_started, [:web])

# The module of the receiver is only in the memory of this node. Load it
# on the peer node too.
{:module, ^receiver} =
  :erpc.call(peer_node, :code, :load_binary, [receiver, ~c"nofile", bytecode])

parent = self()
request_id = AsyncContext.Variable.new(name: "request_id")

# 2. Start the receiver on the peer node.
Node.spawn(peer_node, receiver, :run, [parent, request_id])
receive do: (:ready -> :ok)

# 3. This node sends a message. The message is a structured clone: the
#    peer node gets a copy of the map and of the buffer.
channel = BroadcastChannel.new("auth-sync")
buffer = ArrayBuffer.new("token-A")

AsyncContext.Variable.run(request_id, "req-42", fn ->
  BroadcastChannel.post_message(channel, %{revoked: "token-A", key: buffer})
end)

# `ArrayBuffer.transfer/2` moves the bytes to a new buffer, and detaches
# this buffer. The copy of the peer node keeps its bytes.
_moved = ArrayBuffer.transfer(buffer)

receive do
  {:received, event, received_request_id} ->
    IO.puts("origin of the message:  #{event.origin}")
    IO.puts("revoked token:          #{event.data.revoked}")
    IO.puts("bytes of the copy:      #{ArrayBuffer.byte_length(event.data.key)}")
    IO.puts("local buffer detached?: #{ArrayBuffer.detached?(buffer)}")
    IO.puts("request_id on the peer: #{received_request_id}")
after
  5_000 -> IO.puts("no message came from the peer node")
end

# Close the channel of this node. The stop of the peer node stops the
# receiver and its channel.
BroadcastChannel.close(channel)
:peer.stop(peer)
