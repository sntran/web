defmodule Web.Internal.UUIDTime do
  @moduledoc false

  # The time of the UUIDs of version 7 (RFC 9562, section 5.7).
  #
  # The first 48 bits of the UUID are the time in milliseconds. Many calls
  # can have the same millisecond. Thus the UUID has the method 3 of section
  # 6.2 of the RFC: the 12 bits after the version are the fraction of the
  # millisecond, in steps of 1/4096 ms (244 ns). The other 62 bits are
  # random.
  #
  # The time is one integer of 60 bits: `milliseconds * 4096 + fraction`. An
  # atomic cell of the node has the last time that a call took. A call takes
  # the time of the system, or the last time plus one step when the system
  # does not give a larger one. Thus each time is larger than all the times
  # before it, in all the processes of the node:
  #
  #   * two calls in one step, also of two processes, get two times;
  #   * more than 4096 calls in one millisecond go into the next one. The RFC
  #     permits a time that is ahead of the clock. It stays ahead only while
  #     the calls come faster than one for each 244 ns;
  #   * a clock that moves back does not change the sequence.
  #
  # The cell needs no process. A term of `:persistent_term` has its
  # reference: the first call makes it, also before the start of the
  # application. See `tla/UUIDTime.tla`.

  @key __MODULE__

  @doc """
  Takes the time of a new UUID: the milliseconds since the Unix epoch, and
  the fraction of the millisecond from 0 to 4095.
  """
  @spec take() :: {milliseconds :: non_neg_integer(), fraction :: 0..4095}
  def take do
    now = System.system_time(:nanosecond)
    time = take(cell(), div(now, 1_000_000) * 4096 + div(rem(now, 1_000_000) * 4096, 1_000_000))
    {div(time, 4096), rem(time, 4096)}
  end

  @doc false
  # Takes the time `now`, or the next free time after the last one.
  @spec take(:atomics.atomics_ref(), non_neg_integer()) :: non_neg_integer()
  def take(cell, now), do: take(cell, now, :atomics.get(cell, 1))

  defp take(cell, now, last) do
    case __swap__(cell, now, last) do
      {:ok, time} -> time
      {:again, last} -> take(cell, now, last)
    end
  end

  @doc false
  # One step of a call that found the time `last` in the cell. A call of a
  # different process can take a time after that look. The compare-exchange
  # then changes nothing, and gives the time of that call: this call tries
  # again with it.
  def __swap__(cell, now, last) do
    time = max(now, last + 1)

    case :atomics.compare_exchange(cell, 1, last, time) do
      :ok -> {:ok, time}
      last -> {:again, last}
    end
  end

  defp cell do
    case :persistent_term.get(@key, nil) do
      nil ->
        :ok = __put_cell__()
        :persistent_term.get(@key)

      cell ->
        cell
    end
  end

  @doc false
  # Two first calls can come at the same time: the cell of one of them stays.
  def __put_cell__ do
    :persistent_term.put_new(@key, :atomics.new(1, signed: false))
  rescue
    ArgumentError -> :ok
  end
end
