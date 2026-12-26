defmodule Web.BroadcastChannel.Adapter.PG do
  @moduledoc false

  # The default adapter of `Web.BroadcastChannel`. It uses the module `:pg`
  # of Erlang/OTP.
  #
  # The groups are in a scope of `:pg` that only this library uses. The
  # scope connects to the same scope on each node of the cluster, thus a
  # message goes to the channels of all the connected nodes. No node and no
  # process is necessary for the other nodes to continue.
  #
  # ## The process of the scope
  #
  # Each process of the node can send a message to the scope: it has a
  # registered name. The scope of Erlang/OTP raises an error for a message,
  # a call, or a cast that it does not know, and for a `:DOWN` message of a
  # monitor that it did not make. Thus one such message stopped the scope:
  # the new scope had no member, and each channel of the node got no more
  # messages. After 4 such messages, `Web.Supervisor` stopped.
  #
  # This module is the callback module of the process of the scope: it
  # gives each callback to the module of Erlang/OTP (`:pg` with
  # `:data_publisher` from Erlang/OTP 29, `:pg` before). Such an error comes
  # before any change of the scope: the process then keeps its state, and
  # ignores the message.
  #
  # This module has no `terminate/2`. The `terminate/2` of Erlang/OTP only
  # deletes the ETS table of the scope, and the table goes away when its
  # process stops.

  @behaviour Web.BroadcastChannel.Adapter

  @scope Web.BroadcastChannel

  @doc false
  # The supervisor of the application starts the scope.
  def child_spec(_argument) do
    %{
      id: __MODULE__,
      start: {:gen_server, :start_link, [{:local, @scope}, __MODULE__, @scope, []]}
    }
  end

  @impl true
  def join(name, pid) when is_binary(name) and is_pid(pid) do
    :pg.join(@scope, name, pid)
  end

  @impl true
  def leave(name, pid) when is_binary(name) and is_pid(pid) do
    _result = :pg.leave(@scope, name, pid)
    :ok
  end

  @impl true
  def broadcast(name, sender, message) when is_binary(name) and is_pid(sender) do
    for member <- :pg.get_members(@scope, name), member != sender do
      send(member, message)
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # The process of the scope
  # ---------------------------------------------------------------------------

  @doc false
  def init(scope) do
    {module, argument} = implementation(scope)
    {:ok, state} = module.init(argument)
    {:ok, {module, state}}
  end

  @doc false
  def handle_call(request, from, {module, state} = scope) do
    case run(fn -> module.handle_call(request, from, state) end) do
      {:reply, reply, next} -> {:reply, reply, {module, next}}
      :ignore -> {:noreply, scope}
    end
  end

  @doc false
  def handle_cast(request, {module, state} = scope) do
    case run(fn -> module.handle_cast(request, state) end) do
      {:noreply, next} -> {:noreply, {module, next}}
      :ignore -> {:noreply, scope}
    end
  end

  @doc false
  def handle_info(message, {module, state} = scope) do
    case run(fn -> module.handle_info(message, state) end) do
      {:noreply, next} -> {:noreply, {module, next}}
      :ignore -> {:noreply, scope}
    end
  end

  # Erlang/OTP 29 runs the scope of `:pg` with the behaviour
  # `:data_publisher`, as `:data_publisher.start_link(scope, :pg)` does.
  # Erlang/OTP 28 has no `:data_publisher`: its `:pg` is the callback
  # module.
  defp implementation(scope) do
    Enum.find([{:data_publisher, {scope, :pg, %{}}}, {:pg, [scope]}], fn {module, _argument} ->
      Code.ensure_loaded?(module)
    end)
  end

  # A message that the module of Erlang/OTP does not know: see "The process
  # of the scope".
  defp run(callback) do
    callback.()
  catch
    :error, _reason -> :ignore
  end
end
