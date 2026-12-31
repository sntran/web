defmodule Web.Test.LogTable do
  @moduledoc false

  # The handler of `:logger` for the tests, with a table of the test processes
  # that wait for its events.
  #
  # A test does not add a handler of its own. In Erlang/OTP 28, the server of
  # `:logger` can lose a handler that one process adds while a different process
  # removes a handler, as each `capture_log/1` does: `remove_handler/1` reads
  # the list of the handlers when the request comes, and writes it back later.
  # Thus `test/test_helper.exs` adds this handler one time, before the tests
  # start, and a test adds an entry to the table.
  #
  # An entry has a module of the tests with the function `forward/3`. The
  # function gets each event of each process, with the test process and the
  # value of the entry. It runs in the process of the event: it sends a message
  # to the test, or it does nothing.

  @table __MODULE__

  @callback forward(:logger.log_event(), pid(), term()) :: term()

  @doc "Adds the handler and its table. The process of the call keeps the table."
  @spec start() :: :ok
  def start do
    @table = :ets.new(@table, [:named_table, :public, :set])
    :logger.add_handler(__MODULE__, __MODULE__, %{level: :all})
  end

  @doc "Adds an entry for `pid`. Returns its id for `detach/1`."
  @spec attach(module(), pid(), term()) :: reference()
  def attach(module, pid, value \\ nil) do
    id = make_ref()
    true = :ets.insert(@table, {id, module, pid, value})
    id
  end

  @spec detach(reference()) :: :ok
  def detach(id) do
    true = :ets.delete(@table, id)
    :ok
  end

  # The callback of the handler.
  def log(event, _config) do
    for {_id, module, pid, value} <- :ets.tab2list(@table),
        do: module.forward(event, pid, value)

    :ok
  end
end
