defmodule Web.Internal.ResourceTimingBuffer do
  @moduledoc false

  # The resource timing buffer of a global object, and the steps of the
  # Resource Timing Standard that the process of a request does at the end
  # of a body: with no message that it waits for, and with no process for
  # the global object. The specifications are `tla/ResourceTimingBuffer.tla`
  # (the steps of the processes on the table) and `tla/ResourceTiming.tla`
  # (the steps of the Standard).
  #
  # ## The table
  #
  # The buffer of a global object (a process) is a public `ordered_set`
  # table that the global object owns: it makes the table at its first
  # fetch, at its first `setResourceTimingBufferSize(maxSize)`, or when its
  # timeline server starts. The table goes away with the global object, and
  # with it the entries. Thus a fetch starts no process, and sends no
  # message to make the table.
  #
  #   * The row `{:state, generation, free, base, limit, pending, dropped,
  #     attached, server}`. `limit` is the resource timing buffer size
  #     limit, `pending` is the flag "resource timing buffer full event
  #     pending", and `dropped` is the dropped entries count of the type
  #     "resource". The generation goes up at each `clearResourceTimings()`.
  #     `attached` is 1 when the global object has a timeline server, and
  #     `server` is that server, else 0 and `nil`.
  #   * `free` is the count of the places that a process of a request can
  #     take: 0 while the flag is up, else the size limit minus the size,
  #     but not less than 0. A process that finds no place makes it -1.
  #     `base` is the size when `free` is 0: thus the resource timing
  #     buffer current size is `base - max(free, 0)`.
  #   * One row for each entry: `{key, generation, state, data}`. The key
  #     comes from `:erlang.unique_integer([:monotonic])`: the rows are in
  #     the sequence of the writes. The data is the record of the entry:
  #     `Web.Internal.ResourceTiming.entry/1` makes the entry when a process
  #     reads it. The buffer is the rows of the current generation: a row of
  #     an earlier generation is not in it, and the next clear removes it.
  #
  # ## The writes
  #
  # The process of a request takes a place with one `update_counter`: it
  # subtracts 1 from `free`, with -1 as the lowest value, and reads the
  # generation and `attached` in the same step. A result of 0 or more is a
  # place. Thus two processes of the same global object cannot both take
  # the last place, and the flag, the size, the limit, and the server of
  # the step are the values of one moment. The process (`add/2`):
  #
  #   1. When it gets a place, it writes the row of the entry with the
  #      generation of the place. A clear between the two steps makes the
  #      row a row of an earlier generation: the clear came after the entry.
  #      The process then gives the end of the body to the reader: a read
  #      after the end sees the entry.
  #   2. Else, when the global object has no server, it has no observer
  #      and no listener: the entry goes away, and the dropped entries count
  #      goes up. The steps of the Standard do the same with no listener (see
  #      `Web.Internal.PerformanceTimeline`).
  #   3. Else the process sends the entry to the server, which does the
  #      steps "add a PerformanceResourceTiming entry" when the entry comes:
  #      the buffer, or the secondary buffer, the flag, and the task.
  #
  # The other changes of the row of the state (a clear, a new size limit,
  # the flag, and the copy of the secondary buffer) are a compare and swap:
  # a `select_replace` whose pattern is the full old row. A place that a
  # process takes between the read and the write makes the write fail, and
  # the process reads again. Each change computes `free` and `base` again
  # from the size, the limit, and the flag.
  #
  # ## The observers
  #
  # The server does the observer part of "queue a PerformanceEntry": the
  # observers that are registered when an entry comes to the server get
  # it. An entry whose place came before the start of the server came when
  # the global object had no observer: no observer gets it from the queue.
  # The state of a row tells this:
  #
  #   * `:sent`: the place came after the start of the server. The process
  #     of the request writes the row, then sends the entry to the server.
  #     When the server gets it, the state is `:taken`.
  #   * `:taken`: the server has the entry, or the place came before the
  #     start of the server.
  #
  # A buffered observer gets the `:taken` rows of the buffer. It does not
  # get a `:sent` row: the entry comes to it from the queue.

  alias Web.Internal.ResourceTiming

  @table_key {__MODULE__, :table}

  # The recommended minimum of the resource timing buffer size limit.
  @limit 250

  # The positions in the row of the state.
  @generation 2
  @free 3
  @dropped 7
  @attached 8
  @server 9

  @type t :: :ets.table()

  @doc """
  The buffer of the global object of the calling process, or `nil`. With
  `create` true, the process makes it when it has none, with the default
  size limit: the process owns the table.
  """
  @spec own(boolean()) :: t() | nil
  def own(create) do
    case Process.get(@table_key) do
      nil when create ->
        table = :ets.new(__MODULE__, [:ordered_set, :public])
        true = :ets.insert(table, {:state, 0, @limit, @limit, @limit, false, 0, 0, nil})
        _previous = Process.put(@table_key, table)
        table

      table ->
        table
    end
  end

  # ---------------------------------------------------------------------------
  # The process of a request
  # ---------------------------------------------------------------------------

  @doc """
  The steps "mark resource timing" for an entry, in the process of the
  request, with no wait: see the rules at the top. A global object that
  stopped has no table, and gets no entry.
  """
  @spec add(t(), ResourceTiming.entry_data()) :: :ok
  def add(table, data) do
    case reserve(table) do
      {:ok, generation, attached} -> write(table, generation, attached, data)
      {:full, attached} -> miss(table, attached, data)
    end
  rescue
    ArgumentError -> :ok
  end

  @doc false
  # The first step of `add/2`: a place in the buffer and its generation, or
  # `:full` when the flag is up or the buffer has no space. Both give
  # `attached`.
  @spec reserve(t()) :: {:ok, non_neg_integer(), 0 | 1} | {:full, 0 | 1}
  def reserve(table) do
    case :ets.update_counter(table, :state, [
           {@generation, 0},
           {@attached, 0},
           {@free, -1, -1, -1}
         ]) do
      [generation, attached, free] when free >= 0 -> {:ok, generation, attached}
      [_generation, attached, _free] -> {:full, attached}
    end
  end

  @doc false
  # The second step of `add/2` with a place: the row of the entry, and the
  # message to the server when the place came after its start.
  @spec write(t(), non_neg_integer(), 0 | 1, ResourceTiming.entry_data()) :: :ok
  def write(table, generation, 0, data) do
    true = :ets.insert(table, {:erlang.unique_integer([:monotonic]), generation, :taken, data})
    :ok
  end

  def write(table, generation, 1, data) do
    key = :erlang.unique_integer([:monotonic])
    true = :ets.insert(table, {key, generation, :sent, data})
    GenServer.cast(server(table), {:queue_resource, key, data})
  end

  @doc false
  # The second step of `add/2` with no place: the drop, or the server.
  # The drop needs no compare and swap: the count only goes up.
  @spec miss(t(), 0 | 1, ResourceTiming.entry_data()) :: :ok
  def miss(table, 0, _data), do: drop(table)
  def miss(table, 1, data), do: GenServer.cast(server(table), {:resource, data})

  defp server(table), do: :ets.lookup_element(table, :state, @server)

  # ---------------------------------------------------------------------------
  # The global object
  # ---------------------------------------------------------------------------

  @doc """
  The records of the entries of the buffer, in the sequence of their
  writes. The function reads the rows, then the generation: a clear that
  comes between removes the rows of the read.
  """
  @spec entries(t() | nil) :: [ResourceTiming.entry_data()]
  def entries(nil), do: []

  def entries(table) do
    rows = :ets.select(table, [{{:_, :"$1", :_, :"$2"}, [], [{{:"$1", :"$2"}}]}])
    generation = :ets.lookup_element(table, :state, @generation)
    for {^generation, data} <- rows, do: data
  rescue
    ArgumentError -> []
  end

  @doc """
  The steps of `clearResourceTimings()`: the buffer has no entry, and its
  current size is 0. The secondary buffer stays. The rows of the earlier
  generations go away.
  """
  @spec clear(t() | nil) :: :ok
  def clear(nil), do: :ok

  def clear(table) do
    {:state, generation, _free, _base, _limit, _pending, _dropped, _attached, _server} =
      change(table, fn {generation, _size, limit, pending} ->
        {generation + 1, 0, limit, pending}
      end)

    spec = [{{:_, :"$1", :_, :_}, [{:"=<", :"$1", generation}], [true]}]
    _count = :ets.select_delete(table, spec)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  The steps of `setResourceTimingBufferSize(maxSize)`: the new size limit.
  No entry goes away.
  """
  @spec set_limit(t(), non_neg_integer()) :: :ok
  def set_limit(table, max_size) do
    _row =
      change(table, fn {generation, size, _limit, pending} ->
        {generation, size, max_size, pending}
      end)

    :ok
  rescue
    ArgumentError -> :ok
  end

  # ---------------------------------------------------------------------------
  # The timeline server of the global object
  # ---------------------------------------------------------------------------

  @doc """
  The server of the global object starts: from now on, the process of a
  request sends each entry to it.
  """
  @spec attach(t(), pid()) :: :ok
  def attach(table, server) do
    true = :ets.update_element(table, :state, [{@server, server}, {@attached, 1}])
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "The server got the entry of the row."
  @spec received(t(), integer()) :: :ok
  def received(table, key) do
    _found = :ets.update_element(table, key, {3, :taken})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  The records of the buffer for a buffered `observe(options)` of
  "resource", in the server, in their sequence: the entries that the
  server has. An entry that is on its way to the server is not in the
  list.
  """
  @spec observe(t()) :: [ResourceTiming.entry_data()]
  def observe(table) do
    rows = :ets.select(table, [{{:_, :"$1", :taken, :"$2"}, [], [{{:"$1", :"$2"}}]}])
    generation = :ets.lookup_element(table, :state, @generation)
    for {^generation, data} <- rows, do: data
  rescue
    ArgumentError -> []
  end

  @doc """
  The first step of "add a PerformanceResourceTiming entry", in the
  server: when the flag is down and the buffer has space, the entry goes
  to the buffer. Returns `false` when the entry does not go.
  """
  @spec add_server(t(), ResourceTiming.entry_data()) :: boolean()
  def add_server(table, data) do
    case reserve(table) do
      {:ok, generation, _attached} -> insert(table, generation, [data]) == 1
      {:full, _attached} -> false
    end
  rescue
    ArgumentError -> true
  end

  @doc """
  The steps "copy secondary buffer": the first records of the list go to
  the buffer while it can take them. Returns the count of records that
  went.
  """
  @spec copy(t(), [ResourceTiming.entry_data()]) :: non_neg_integer()
  def copy(table, records) do
    {:state, generation, _free, _base, limit, _pending, _dropped, _attached, _server} =
      row =
      change(table, fn {generation, size, limit, pending} ->
        {generation, size + places(records, size, limit), limit, pending}
      end)

    insert(table, generation, Enum.take(records, places(records, size(row), limit)))
  rescue
    ArgumentError -> 0
  end

  # The count of the records that go to a buffer of the size and the limit.
  defp places(records, size, limit), do: min(length(records), max(limit - size, 0))

  @doc "The steps \"can add resource timing entry\"."
  @spec can_add?(t()) :: boolean()
  def can_add?(table) do
    {:state, _generation, _free, _base, limit, _pending, _dropped, _attached, _server} =
      row = state(table)

    size(row) < limit
  rescue
    ArgumentError -> false
  end

  @doc "The flag \"resource timing buffer full event pending\". Only the server sets it."
  @spec set_pending(t(), boolean()) :: :ok
  def set_pending(table, pending) do
    _row =
      change(table, fn {generation, size, limit, _pending} ->
        {generation, size, limit, pending}
      end)

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "An entry that does not go to the buffer adds one to the dropped entries count."
  @spec drop(t()) :: :ok
  def drop(table) do
    _count = :ets.update_counter(table, :state, {@dropped, 1})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "The dropped entries count of the type \"resource\"."
  @spec dropped(t()) :: non_neg_integer()
  def dropped(table) do
    :ets.lookup_element(table, :state, @dropped)
  rescue
    ArgumentError -> 0
  end

  # ---------------------------------------------------------------------------
  # The rows
  # ---------------------------------------------------------------------------

  defp state(table) do
    [row] = :ets.lookup(table, :state)
    row
  end

  # The resource timing buffer current size.
  defp size({:state, _generation, free, base, _limit, _pending, _dropped, _attached, _server}),
    do: base - max(free, 0)

  # A compare and swap of the row of the state: `fun` gets the generation,
  # the size, the size limit, and the flag, and gives their new values.
  # `free` and `base` come from the new values. Returns the old row.
  defp change(table, fun) do
    {:state, generation, _free, _base, limit, pending, dropped, attached, server} =
      row = state(table)

    {generation, size, limit, pending} = fun.({generation, size(row), limit, pending})
    free = if pending, do: 0, else: max(limit - size, 0)
    next = {:state, generation, free, size + free, limit, pending, dropped, attached, server}

    case :ets.select_replace(table, [{row, [], [{:const, next}]}]) do
      1 ->
        row

      # Another process changed the row between the read and the write: a
      # test cannot make it at a known time.
      # coveralls-ignore-start
      0 ->
        change(table, fun)
        # coveralls-ignore-stop
    end
  end

  # The rows of the server: it has the entries.
  defp insert(table, generation, records) do
    rows =
      for data <- records,
          do: {:erlang.unique_integer([:monotonic]), generation, :taken, data}

    true = :ets.insert(table, rows)
    length(rows)
  end
end
