defmodule Web.Internal.StructuredData do
  @moduledoc false

  # The structured clone algorithm of the HTML Standard, for Elixir terms.
  #
  # `serialize/2` makes a record in the process that sends a value, and
  # `deserialize/1` makes the value again in the process that gets it. A
  # message port and a broadcast channel send the record between the two.
  #
  # An Elixir term cannot change, thus a copy of plain data is the same
  # term. Only a value that has an identity gets a new one: a
  # `Web.ArrayBuffer`, a `Web.Uint8Array`, a `Web.Blob`, and a `Web.File`.
  # The record replaces each of these values with a `Node`. The function
  # `deserialize/1` makes one new value for each node. Two references to
  # one value in the input are two references to one new value in the
  # result.
  #
  # The algorithm reads the input one time to find the values that cannot
  # be cloned. It builds a new term only when the input has a value with an
  # identity.
  #
  # A value of the transfer list moves: a buffer is detached, a port gets a
  # new handle, and a stream gets a new stream that locks it (see
  # `Web.Internal.StreamTransfer`). A part of the value that refers to a
  # value of the transfer list is a node with the key `{:transfer, index}`,
  # with the position of the value in the transfer list.

  alias Web.ArrayBuffer
  alias Web.Blob
  alias Web.DOMException
  alias Web.File
  alias Web.Internal.MessagePort, as: PortEngine
  alias Web.Internal.StreamTransfer
  alias Web.MessagePort
  alias Web.ReadableStream
  alias Web.TransformStream
  alias Web.TypeError
  alias Web.Uint8Array
  alias Web.WritableStream

  defmodule Record do
    @moduledoc false

    # `plain` is true when `value` has no `Node`. Then `value` is the result.
    # `ports` has the new handles of the message ports of the transfer list,
    # in the sequence of that list. `transferred` has the value of each
    # position of the transfer list that moved to a new value:
    # `{:port, position}` for the port at `position` of `ports`, or the new
    # stream of a stream.
    @enforce_keys [:value, :plain]
    defstruct [:value, :plain, ports: [], transferred: %{}]

    @type t :: %__MODULE__{
            value: term(),
            plain: boolean(),
            ports: [map()],
            transferred: %{non_neg_integer() => term()}
          }
  end

  defmodule Node do
    @moduledoc false

    # Replaces, in a record, a value that has an identity. Two nodes with
    # the same key become one value.
    @enforce_keys [:type, :key]
    defstruct [:type, :key, :data]
  end

  @type option :: {:transfer, list()} | {:port_holder, pid()}

  @doc """
  Returns a structured clone of `value`.
  """
  @spec clone(term(), [option()]) :: term()
  def clone(value, opts \\ []) do
    value
    |> serialize(opts)
    |> deserialize()
  end

  @doc """
  Makes the record of `value`, and moves each value of the transfer list.

  The option `:port_holder` is the process that keeps a transferred message
  port alive. The default is the process that calls this function.

  The function changes nothing when it raises.
  """
  @spec serialize(term(), [option()]) :: Record.t()
  def serialize(value, opts \\ []) do
    {transfer, holder} = options!(opts)
    transfer_keys = transfer_keys!(transfer)

    special? = scan(value, false, %{transfer: transfer_keys, inside: nil})
    :ok = Enum.each(transfer, &attached!/1)

    {tree, plain?} =
      if special? do
        {tree, _ctx} = build(value, %{memo: %{}, next: 0, transfer: transfer_keys})
        {tree, false}
      else
        {value, true}
      end

    {ports, transferred} = move(transfer, holder)
    %Record{value: tree, plain: plain?, ports: ports, transferred: transferred}
  end

  @doc """
  Makes the value of a record.
  """
  @spec deserialize(Record.t()) :: term()
  def deserialize(%Record{} = record) do
    {value, _ports} = deserialize_with_ports(record)
    value
  end

  @doc """
  Makes the value of a record, and the list of the transferred message
  ports.
  """
  @spec deserialize_with_ports(Record.t()) :: {term(), [MessagePort.t()]}
  def deserialize_with_ports(%Record{} = record) do
    ports = Enum.map(record.ports, &PortEngine.deserialize/1)
    {revive_value(record, ports), ports}
  end

  defp revive_value(%Record{value: value, plain: true}, _ports), do: value

  defp revive_value(%Record{value: tree, transferred: transferred}, ports) do
    memo =
      Map.new(transferred, fn
        {index, {:port, position}} -> {{:transfer, index}, Enum.at(ports, position)}
        {index, stream} -> {{:transfer, index}, stream}
      end)

    {value, _memo} = revive(tree, memo)
    value
  end

  @doc """
  Gives the new streams of the record to `holder`: the holder of the port
  that gets the message. See `Web.Internal.StreamTransfer`.
  """
  @spec hold(Record.t(), pid()) :: :ok
  def hold(%Record{transferred: transferred}, holder) do
    Enum.each(transferred, fn {_index, value} -> StreamTransfer.hold(value, holder) end)
  end

  # ---------------------------------------------------------------------------
  # Options and the transfer list
  # ---------------------------------------------------------------------------

  defp options!(opts) do
    if not Keyword.keyword?(opts) do
      raise TypeError, "The options must be a keyword list, got: #{inspect(opts)}"
    end

    case Keyword.keys(opts) -- [:transfer, :port_holder] do
      [] -> :ok
      unknown -> raise TypeError, "Unknown options: #{inspect(unknown)}"
    end

    transfer = Keyword.get(opts, :transfer, [])
    holder = Keyword.get(opts, :port_holder, self())

    if not is_list(transfer) do
      raise TypeError, "The option :transfer must be a list, got: #{inspect(transfer)}"
    end

    if not is_pid(holder) do
      raise TypeError, "The option :port_holder must be a pid, got: #{inspect(holder)}"
    end

    {transfer, holder}
  end

  # The map from the identity of each value of the transfer list to its
  # position in the list. A transform stream also claims the identities of
  # its two streams: a list with a transform stream and one of its streams
  # cannot transfer the two, as in the Streams Standard.
  defp transfer_keys!(transfer) do
    {keys, _claimed} =
      transfer
      |> Enum.with_index()
      |> Enum.reduce({%{}, %{}}, fn {item, index}, {keys, claimed} ->
        key = transfer_key!(item)

        if is_map_key(keys, key) do
          data_clone_error!("The transfer list has the same value two times.")
        end

        parts = transfer_parts(item)

        if Enum.any?([key | parts], &is_map_key(claimed, &1)) do
          data_clone_error!("The transfer list has a TransformStream and one of its streams.")
        end

        claimed = Map.merge(claimed, Map.from_keys([key | parts], true))
        {Map.put(keys, key, index), claimed}
      end)

    keys
  end

  defp transfer_key!(%ArrayBuffer{} = buffer), do: buffer_key(buffer)
  defp transfer_key!(%MessagePort{} = port), do: port_key(port)
  defp transfer_key!(%ReadableStream{} = stream), do: stream_key(stream)
  defp transfer_key!(%WritableStream{} = stream), do: stream_key(stream)
  defp transfer_key!(%TransformStream{} = stream), do: stream_key(stream)

  defp transfer_key!(other) do
    data_clone_error!("A value of the transfer list cannot be transferred: #{inspect(other)}")
  end

  defp buffer_key(%ArrayBuffer{} = buffer) do
    case ArrayBuffer.identity(buffer) do
      nil -> {ArrayBuffer, buffer}
      id -> {ArrayBuffer, id}
    end
  end

  defp port_key(%MessagePort{address: address, token: token}), do: {MessagePort, address, token}

  # A stream with no process has the reference of its bytes.
  defp stream_key(%ReadableStream{controller_pid: nil, lazy: %{ref: ref}}),
    do: {ReadableStream, ref}

  defp stream_key(%ReadableStream{controller_pid: pid}), do: {ReadableStream, pid}
  defp stream_key(%WritableStream{controller_pid: pid}), do: {WritableStream, pid}

  defp stream_key(%TransformStream{readable: readable, writable: writable}),
    do: {TransformStream, stream_key(readable), stream_key(writable)}

  defp transfer_parts(%TransformStream{readable: readable, writable: writable}),
    do: [stream_key(readable), stream_key(writable)]

  defp transfer_parts(_item), do: []

  defp attached!(%ArrayBuffer{} = buffer) do
    if ArrayBuffer.detached?(buffer) do
      data_clone_error!("A detached ArrayBuffer cannot be transferred.")
    end
  end

  defp attached!(%MessagePort{} = port), do: PortEngine.ensure_transferable(port)

  # The transfer steps of a stream: a stream that is locked cannot transfer.
  defp attached!(%module{} = stream) do
    if StreamTransfer.locked?(stream) do
      data_clone_error!("A #{inspect(module)} that is locked cannot be transferred.")
    end
  end

  # Makes the new streams, detaches the buffers, and gives the ports to
  # their new holder. Returns the fields of the ports, and the map of
  # `Record.transferred`.
  defp move(transfer, holder) do
    indexed = Enum.with_index(transfer)
    streams = move_streams(indexed, holder)

    {ports, transferred} =
      Enum.reduce(indexed, {[], streams}, fn
        {%ArrayBuffer{} = buffer, _index}, acc ->
          ArrayBuffer.detach(buffer)
          acc

        {%MessagePort{} = port, index}, {ports, transferred} ->
          fields = PortEngine.detach_transferable(port, holder)
          {[fields | ports], Map.put(transferred, index, {:port, length(ports)})}

        {_stream, _index}, acc ->
          acc
      end)

    {Enum.reverse(ports), transferred}
  end

  # The streams move first. A stream that a different process locked after
  # the check raises, and the streams before it go back: nothing changes.
  defp move_streams(indexed, holder) do
    Enum.reduce(indexed, %{}, fn
      {%module{} = stream, index}, moved
      when module in [ReadableStream, WritableStream, TransformStream] ->
        case StreamTransfer.transfer(stream, holder) do
          {:ok, new_stream} ->
            Map.put(moved, index, new_stream)

          :error ->
            StreamTransfer.undo(Map.values(moved))
            data_clone_error!("A #{inspect(module)} that is locked cannot be transferred.")
        end

      _other, moved ->
        moved
    end)
  end

  # ---------------------------------------------------------------------------
  # The first read: find the values that cannot be cloned
  # ---------------------------------------------------------------------------

  # Returns true when the value has a part that needs a node.
  defp scan(value, special?, _env)
       when is_atom(value) or is_number(value) or is_bitstring(value),
       do: special?

  defp scan([head | tail], special?, env), do: scan(tail, scan(head, special?, env), env)
  defp scan([], special?, _env), do: special?

  defp scan(value, special?, env) when is_tuple(value) do
    scan(Tuple.to_list(value), special?, env)
  end

  defp scan(%ArrayBuffer{} = buffer, _special?, _env) do
    if ArrayBuffer.detached?(buffer) do
      data_clone_error!("A detached ArrayBuffer cannot be cloned.")
    end

    true
  end

  # The steps throw for a view out of the bounds of its resizable buffer.
  defp scan(%Uint8Array{buffer: buffer} = view, special?, env) do
    if not ArrayBuffer.detached?(buffer) and Uint8Array.__out_of_bounds__(view) do
      data_clone_error!("A Uint8Array out of the bounds of its ArrayBuffer cannot be cloned.")
    end

    scan(buffer, special?, env)
  end

  defp scan(%Blob{parts: parts}, special?, env) do
    _special? = scan(parts, special?, %{env | inside: Blob})
    true
  end

  defp scan(%File{stream: nil, parts: parts}, special?, env) do
    _special? = scan(parts, special?, %{env | inside: File})
    true
  end

  defp scan(%File{}, _special?, _env) do
    data_clone_error!("A file that has a stream cannot be cloned.")
  end

  defp scan(%MessagePort{} = port, _special?, env) do
    if not is_map_key(env.transfer, port_key(port)) do
      data_clone_error!("A MessagePort cannot be cloned. Put it in the transfer list.")
    end

    true
  end

  # A stream is transferable, not serializable: only a stream of the
  # transfer list can be in the value.
  defp scan(%module{} = stream, _special?, env)
       when module in [ReadableStream, WritableStream, TransformStream] do
    if not is_map_key(env.transfer, stream_key(stream)) do
      data_clone_error!("A #{inspect(module)} cannot be cloned. Put it in the transfer list.")
    end

    true
  end

  defp scan(%Regex{}, _special?, _env), do: true

  defp scan(%module{}, _special?, _env) when module in [Record, Node] do
    data_clone_error!("An internal record of the structured clone cannot be cloned.")
  end

  # These structs are not data, also when they have no pid at this time:
  # a promise that is settled, a signal that is aborted, a response with no
  # body. The Standards do not make them serializable.
  @live [
    Web.Request,
    Web.Response,
    Web.Promise,
    Web.AbortSignal,
    Web.AbortController
  ]

  defp scan(%module{}, _special?, _env) when module in @live do
    data_clone_error!("A #{inspect(module)} cannot be cloned.")
  end

  # These structs are platform objects that the Standards do not make
  # serializable, also when they have only data. The steps
  # StructuredSerializeInternal of the HTML Standard throw a DataCloneError
  # for such an object: "Otherwise, if value is a platform object, then
  # throw a DataCloneError".
  @platform_objects [
    Web.Cache,
    Web.Headers,
    Web.FormData,
    Web.Performance,
    Web.Performance.Mark,
    Web.Performance.Measure,
    Web.PerformanceObserverEntryList,
    Web.PerformanceResourceTiming,
    Web.PerformanceServerTiming,
    Web.TextDecoder,
    Web.TextEncoder,
    Web.URL,
    Web.URLPattern,
    Web.URLSearchParams,
    Web.Crypto,
    Web.SubtleCrypto
  ]

  defp scan(%module{}, _special?, _env) when module in @platform_objects do
    data_clone_error!("A #{inspect(module)} cannot be cloned: it is not serializable.")
  end

  defp scan(%module{} = struct, special?, env) do
    struct
    |> Map.from_struct()
    |> Map.values()
    |> scan(special?, %{env | inside: module})
  end

  defp scan(%{} = map, special?, env) do
    :maps.fold(fn key, value, acc -> scan(value, scan(key, acc, env), env) end, special?, map)
  end

  defp scan(value, _special?, env) do
    kind =
      cond do
        is_pid(value) -> "A pid"
        is_function(value) -> "A function"
        is_reference(value) -> "A reference"
        is_port(value) -> "A port"
      end

    place =
      case env.inside do
        nil -> ""
        module -> " It is in a #{inspect(module)} struct."
      end

    data_clone_error!("#{kind} cannot be cloned.#{place}")
  end

  # ---------------------------------------------------------------------------
  # The second read: put a node in the place of each value with an identity
  # ---------------------------------------------------------------------------

  defp build(value, ctx)
       when is_atom(value) or is_number(value) or is_bitstring(value),
       do: {value, ctx}

  defp build([head | tail], ctx) do
    {head, ctx} = build(head, ctx)
    {tail, ctx} = build(tail, ctx)
    {[head | tail], ctx}
  end

  defp build([], ctx), do: {[], ctx}

  defp build(value, ctx) when is_tuple(value) do
    {items, ctx} = build(Tuple.to_list(value), ctx)
    {List.to_tuple(items), ctx}
  end

  # A resizable buffer keeps its maximum length: the type
  # "ResizableArrayBuffer" of the HTML Standard.
  defp build(%ArrayBuffer{} = buffer, ctx) do
    node(ArrayBuffer, ArrayBuffer.identity(buffer), ctx, fn key, ctx ->
      data =
        if ArrayBuffer.resizable?(buffer),
          do: {ArrayBuffer.data(buffer), ArrayBuffer.max_byte_length(buffer)},
          else: buffer.data

      {%Node{type: :array_buffer, key: key, data: data}, ctx}
    end)
  end

  defp build(%Uint8Array{} = view, ctx) do
    node(Uint8Array, Uint8Array.identity(view), ctx, fn key, ctx ->
      {buffer, ctx} = build(view.buffer, ctx)
      data = {buffer, view.byte_offset, view.byte_length}
      {%Node{type: :uint8_array, key: key, data: data}, ctx}
    end)
  end

  defp build(%Blob{} = blob, ctx) do
    node(Blob, Blob.identity(blob), ctx, fn key, ctx ->
      {parts, ctx} = build(blob.parts, ctx)
      {%Node{type: :blob, key: key, data: {parts, blob.type}}, ctx}
    end)
  end

  defp build(%File{} = file, ctx) do
    node(File, File.identity(file), ctx, fn key, ctx ->
      {parts, ctx} = build(file.parts, ctx)

      data = %{
        name: file.name,
        type: file.type,
        size: file.size,
        last_modified: file.last_modified
      }

      {%Node{type: :file, key: key, data: {parts, data}}, ctx}
    end)
  end

  # A value of the transfer list: the record has its new value. See
  # `Record.transferred`.
  defp build(%MessagePort{} = port, ctx) do
    index = Map.fetch!(ctx.transfer, port_key(port))
    {%Node{type: :transferred, key: {:transfer, index}}, ctx}
  end

  defp build(%module{} = stream, ctx)
       when module in [ReadableStream, WritableStream, TransformStream] do
    index = Map.fetch!(ctx.transfer, stream_key(stream))
    {%Node{type: :transferred, key: {:transfer, index}}, ctx}
  end

  # A compiled pattern is not valid on a different node. The record has the
  # source, and the result has a pattern that is compiled again.
  defp build(%Regex{} = regex, ctx) do
    {%Node{type: :regex, key: nil, data: {Regex.source(regex), Regex.opts(regex)}}, ctx}
  end

  defp build(%{} = map, ctx) do
    {pairs, ctx} =
      map
      |> Map.to_list()
      |> Enum.map_reduce(ctx, fn {key, value}, ctx ->
        {key, ctx} = build(key, ctx)
        {value, ctx} = build(value, ctx)
        {{key, value}, ctx}
      end)

    {:maps.from_list(pairs), ctx}
  end

  # Makes one node for one identity. A value with no identity gets a new
  # node each time.
  defp node(_module, nil, ctx, make) do
    make.({:node, ctx.next}, %{ctx | next: ctx.next + 1})
  end

  defp node(module, identity, ctx, make) do
    case ctx.memo do
      %{{^module, ^identity} => node} ->
        {node, ctx}

      _ ->
        {node, ctx} = make.({:node, ctx.next}, %{ctx | next: ctx.next + 1})
        {node, put_in(ctx.memo[{module, identity}], node)}
    end
  end

  # ---------------------------------------------------------------------------
  # The result: make a new value for each node
  # ---------------------------------------------------------------------------

  defp revive(value, memo)
       when is_atom(value) or is_number(value) or is_bitstring(value),
       do: {value, memo}

  defp revive([head | tail], memo) do
    {head, memo} = revive(head, memo)
    {tail, memo} = revive(tail, memo)
    {[head | tail], memo}
  end

  defp revive([], memo), do: {[], memo}

  defp revive(value, memo) when is_tuple(value) do
    {items, memo} = revive(Tuple.to_list(value), memo)
    {List.to_tuple(items), memo}
  end

  defp revive(%Node{type: :regex, data: {source, opts}}, memo) do
    {Regex.compile!(source, opts), memo}
  end

  defp revive(%Node{key: key} = node, memo) do
    case memo do
      %{^key => value} ->
        {value, memo}

      _ ->
        {value, memo} = make(node, memo)
        {value, Map.put(memo, key, value)}
    end
  end

  defp revive(%{} = map, memo) do
    {pairs, memo} =
      map
      |> Map.to_list()
      |> Enum.map_reduce(memo, fn {key, value}, memo ->
        {key, memo} = revive(key, memo)
        {value, memo} = revive(value, memo)
        {{key, value}, memo}
      end)

    {:maps.from_list(pairs), memo}
  end

  defp make(%Node{type: :array_buffer, data: {data, max}}, memo),
    do: {ArrayBuffer.new(data, max_byte_length: max), memo}

  defp make(%Node{type: :array_buffer, data: data}, memo), do: {ArrayBuffer.new(data), memo}

  # A view that tracks the length of its buffer (`:auto`) tracks the length
  # of the new buffer.
  defp make(%Node{type: :uint8_array, data: {buffer, offset, length}}, memo) do
    {buffer, memo} = revive(buffer, memo)
    {Uint8Array.new(buffer, offset, if(length == :auto, do: nil, else: length)), memo}
  end

  defp make(%Node{type: :blob, data: {parts, type}}, memo) do
    {parts, memo} = revive(parts, memo)
    {Blob.new(parts, type: type), memo}
  end

  # The clone has the size of the original file. A file of a parsed form
  # that the parser discarded has no bytes, but it has a size.
  defp make(%Node{type: :file, data: {parts, data}}, memo) do
    {parts, memo} = revive(parts, memo)
    file = File.new(parts, data.name, type: data.type, last_modified: data.last_modified)
    {%{file | size: data.size}, memo}
  end

  @spec data_clone_error!(String.t()) :: no_return()
  defp data_clone_error!(message) do
    raise DOMException, name: "DataCloneError", message: message
  end
end
