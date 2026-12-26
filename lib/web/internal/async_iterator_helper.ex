defmodule Web.Internal.AsyncIteratorHelper do
  @moduledoc false

  # The process of an async iterator helper of `Web.AsyncIterator`: `map`,
  # `filter`, `take`, `drop`, `flatMap`, and `buffered` of the proposal
  # "async iterator helpers", and `limit` of the proposal for concurrency
  # control. See `tla/AsyncIteratorHelper.tla`, `tla/AsyncFlatMap.tla`, and
  # `tla/AsyncBuffered.tla`.
  #
  # The helper is lazy: it reads its source only for a `next()`. Only
  # `buffered(limit, true)` starts its reads at once.
  #
  # Concurrent calls of `next()`: the proposal lets each call of `next()`
  # start its own step, before the steps of the calls before it settle.
  # Thus the mapper of `map` can run for two values at the same time. The
  # results stay race-free: each call gets the result that it gets when
  # the calls are sequential, up to the first `done: true` or error.
  #
  #   * Each call of `next()` is an entry of `waiting`, in the sequence of
  #     the calls. Each step that reads an iterator is a job, in `jobs`, in
  #     the sequence of its read. The first job gives its result to the
  #     first entry, and so on. The process starts the read of each job,
  #     thus each iterator gets the reads in their sequence.
  #   * `waiting` is a queue with its count. `jobs` is a tree with the
  #     sequence number of each job as its key, with indexes: the reference
  #     of each job, and the jobs of each generation of `flatMap`. Thus each
  #     call and each result costs the same work, also with many calls at
  #     the same time (audit L-34).
  #   * A job gives its result only when each job before it gave its
  #     result. A job that ends the iteration (the end of the source, or an
  #     error) ends the entries after it at once with `done: true`: after
  #     the end, each result is `done: true`.
  #   * A value that `filter` does not select gives no result: its job goes
  #     out of `jobs`, and a new job reads the next value of the source.
  #   * `flatMap` reads its source only when its inner iterator is at its
  #     end, and one time only for each inner iterator: the next inner
  #     iterator comes from the result of the mapper. The calls of `next()`
  #     read the inner iterator at the same time, one read for each call,
  #     up to a window that grows with the values of the inner iterator.
  #     See "flatMap" below.
  #   * `drop` reads the values that it drops in the first job. The other
  #     jobs start after that job.
  #   * `limit` starts a job only with a permit of its governor: see
  #     `Web.Internal.AsyncPermit`.
  #   * `buffered` reads ahead of the calls: see "buffered" below.
  #
  # `return()` comes after the calls of `next()` before it, as
  # AsyncGeneratorReturn of the proposal enqueues it: the process closes
  # the source when those calls have their results. The limit of `take`
  # closes the source in the same way.
  #
  # An error of a callback closes the source (IfAbruptCloseAsyncIterator)
  # when the job of the error is the first job. Thus a close does not
  # change the result of a read that a call before it waits for. The
  # process closes its source one time only. An error of the source does
  # not close it.
  #
  # The process stops when it is done and no job runs. Then each step
  # gives `done: true`: see `Web.Internal.AsyncStep`. It also stops when
  # its owner stops, and then it stops its jobs.
  #
  # ## flatMap
  #
  # The proposal has no text for the concurrent steps of `flatMap`. The
  # process does the steps that its champion gives in issue #22 of the
  # proposal and in the meeting of July 2026: "drain the first callback
  # before pulling from the underlying iterator again", and "we are never
  # doing any concurrency for the underlying iterator. Concurrency only
  # happens on results of the flat map function."
  #
  #   * One job reads the source, calls the mapper, and gets the inner
  #     iterator (GetIteratorFlattenable). The calls that come during that
  #     job wait. Then a call that has no job gets a read of the inner
  #     iterator when the reads of that iterator that run are fewer than
  #     its window: max(1, the values that it gave). Thus a new inner
  #     iterator gets one read, and each value after the first lets two
  #     reads start: the reads of a long inner iterator double in each
  #     round, up to one read for each call.
  #   * No read of an inner iterator starts after its first end or error,
  #     and at that time the reads that run are at most its window. Thus
  #     the reads that give `done: true` are at most max(1, its values),
  #     whatever the count of the calls. With W calls and inner iterators of
  #     one value each, each inner iterator gets two reads, not W (audit
  #     L-34).
  #   * Each inner iterator is a generation, `gen`. A read of an inner
  #     iterator that gives `done: true` tells that the iterator has no
  #     value at that position: the job of that read, and each later job of
  #     the same generation, go out of `jobs`. Their calls get later values.
  #     When the generation is the current one, a new job reads the source.
  #     The end can come before the values of the reads before it settle:
  #     the source read then starts at once, as the champion permits.
  #   * A read of an inner iterator that fails before a read of the same
  #     iterator that can still give `done: true` waits (`:deferred`): that
  #     earlier end can remove it. When the reads before it give values, the
  #     error stays, and the iteration ends after it. No read of that inner
  #     iterator, and no read of the source, starts during the wait.
  #   * `return()` closes the current inner iterator and then the source.
  #
  # Thus each call gets the result of a sequential run, also when an inner
  # iterator gives `done: true` for a read and a value for a later read.
  #
  # ## buffered
  #
  # `buffered(limit, prepopulate)` has no text in the proposals. The process
  # does what the champions said in the meetings of September 2023 and June
  # 2024 (see `Web.AsyncIterator.buffered/3`):
  #
  #   * The process starts its reads at the first `next()`, or at once with
  #     `prepopulate`. Then it keeps its buffer full: it starts a read for
  #     each permit of `limit` (an integer is a count). A read that goes
  #     ahead of the calls is a job with no entry.
  #   * A job keeps its permit until its result goes to a call: a promise
  #     that the iterator gave and that is not settled counts towards the
  #     buffer. Thus `map(fn) |> buffered(5)` in a loop calls `fn` five
  #     times at the same time, not six.
  #   * A call with no job gets a read at once, with no permit: "buffered(N)
  #     allows pulling more than N times".
  #   * After the end of the source, the calls still get the results of the
  #     reads before the end. `return()` drops the results that no call
  #     took.

  alias Web.AsyncContext.Snapshot
  alias Web.Internal.AsyncIteration
  alias Web.Internal.AsyncPermit
  alias Web.Internal.AsyncStep
  alias Web.Promise

  @typedoc false
  @type kind ::
          {:map, function()}
          | {:filter, function()}
          | {:take, non_neg_integer() | :infinity}
          | {:drop, non_neg_integer() | :infinity}
          | {:flat_map, function()}
          | {:limit, AsyncPermit.t()}
          | {:buffered, {AsyncPermit.t(), boolean()}}

  @doc "Starts the helper `kind` of the iterator `source`."
  @spec start(AsyncIteration.t(), kind()) :: Web.AsyncIterator.t()
  def start(source, kind) do
    owner = Promise.owner()
    snapshot = Snapshot.new()
    pid = spawn(fn -> init(source, kind, owner, snapshot) end)
    %Web.AsyncIterator{pid: pid}
  end

  defp init(source, {name, argument}, owner, snapshot) do
    Process.flag(:trap_exit, true)
    Promise.put_owner(owner)
    Snapshot.restore(snapshot)

    {permit, started} =
      case {name, argument} do
        {:limit, permit} -> {permit, true}
        {:buffered, {permit, prepopulate}} -> {permit, prepopulate}
        _other -> {nil, true}
      end

    continue(%{
      kind: name,
      source: source,
      owner: owner,
      owner_monitor: Process.monitor(owner),
      snapshot: snapshot,
      # The callback of `map`, `filter`, and `flatMap`.
      fun: if(name in [:map, :filter, :flat_map], do: argument),
      # The counter of the next value of the source, for the callback.
      counter: 0,
      # The values that `take` gives, and the values that `drop` drops.
      remaining: if(name in [:take, :drop], do: argument),
      # The permits of `limit` and `buffered`.
      permit: permit,
      # FALSE until the first `next()` of `buffered` without `prepopulate`.
      started: started,
      # The inner iterator of `flatMap`: `%{gen: gen, iterator: iterator,
      # failed: failed, values: values}`, or nil when the helper must read
      # the source. `values` is the count of the values that it gave.
      inner: nil,
      # FALSE after `return()`, the limit of `take`, and the end.
      accepting: true,
      # TRUE when a job ended the iteration: the source is at its end, or a
      # step failed.
      completed: false,
      # The calls that wait for a result, and their count.
      waiting: :queue.new(),
      waiting_count: 0,
      # Each job, by its sequence number: `%{ref: ref, pid: pid, status:
      # status, gen: gen, permit: permit}`. `gen` is the generation of the
      # inner iterator that a job of `flatMap` reads, or `:outer` for its
      # read of the source. `permit` is the permit that a job of `buffered`
      # keeps until its result goes to a call.
      jobs: :gb_trees.empty(),
      # The sequence number of the next job.
      next_seq: 0,
      # The sequence number of the job of each reference.
      seqs: %{},
      # The sequence numbers of the jobs of each generation of `flatMap`,
      # and of the jobs of each generation that run.
      gens: %{},
      running_gens: %{},
      # The sequence numbers of the jobs with a deferred error.
      deferred: :gb_sets.empty(),
      # The `return()`, or the call of `take` after its limit, that waits
      # for the calls before it.
      pending_close: nil,
      # The close that runs, and the step that waits for it.
      closing: nil,
      # The job of `drop` that drops the values.
      dropping: nil,
      # Each process of this helper that runs: a job, the close, or the
      # acquisition of a permit, with its reference and its permit.
      running: %{}
    })
  end

  defp loop(state) do
    receive do
      {:"$web_async_iterator", :next, target} ->
        state |> next_call(target) |> continue()

      {:"$web_async_iterator", {:return, _value}, target} ->
        state |> return_call(target) |> continue()

      {:job, pid, ref, result} ->
        state |> job_result(pid, ref, result) |> continue()

      {:closed, ref, completion} when ref == state.closing.ref ->
        state |> closed(completion) |> continue()

      {:permit, ref, outcome} ->
        state |> permit(ref, outcome) |> continue()

      {:EXIT, pid, reason} when is_map_key(state.running, pid) ->
        state |> process_exit(pid, reason) |> continue()

      {:DOWN, monitor, :process, _owner, _reason} when monitor == state.owner_monitor ->
        stop_jobs(state)

      _other ->
        loop(state)
    end
  end

  # The steps after each event: give the results that are ready, start the
  # jobs, do a close that waits, and stop at the end.
  defp continue(state) do
    state =
      state
      |> finalize_deferred()
      |> end_unmatched()
      |> drain()
      |> start_jobs()
      |> pending_close()

    state = AsyncPermit.prune(state, permit_needed?(state))

    if done?(state), do: :ok, else: loop(state)
  end

  # A helper is done after `return()`, after the end of `take`, and after
  # the end of the source when no job keeps a result for a later call.
  defp done?(state) do
    (not state.accepting or (state.completed and job_count(state) == 0)) and
      state.waiting_count == 0 and is_nil(state.pending_close) and is_nil(state.closing) and
      map_size(state.running) == 0
  end

  defp stop_jobs(state) do
    for {pid, _entry} <- state.running, do: Process.exit(pid, :kill)
    :ok
  end

  # ---------------------------------------------------------------------------
  # The calls of the iterator
  # ---------------------------------------------------------------------------

  # AsyncGeneratorNext: a helper that is done gives `done: true` at once.
  defp next_call(%{accepting: false} = state, target) do
    AsyncStep.reply(target, {:fulfilled, AsyncStep.done()})
    state
  end

  # `take`: "If remaining is 0, return ? AsyncIteratorClose(iterated,
  # NormalCompletion(undefined))". The close waits for the calls before it.
  defp next_call(%{kind: :take, remaining: 0} = state, target) do
    %{state | accepting: false, pending_close: target}
  end

  defp next_call(%{kind: :take, remaining: remaining} = state, target)
       when is_integer(remaining) do
    %{add_waiting(state, target) | remaining: remaining - 1}
  end

  defp next_call(state, target), do: %{add_waiting(state, target) | started: true}

  # AsyncGeneratorReturn: the return comes after the calls before it. After
  # the end of the source, `buffered` drops the results that no call took.
  defp return_call(%{accepting: false} = state, target) do
    AsyncStep.reply(target, {:fulfilled, AsyncStep.done()})
    state
  end

  defp return_call(%{completed: true} = state, target) do
    AsyncStep.reply(target, {:fulfilled, AsyncStep.done()})
    %{truncate_jobs(state, state.waiting_count) | accepting: false}
  end

  # The reads that `buffered` did ahead of the calls give no result: no call
  # can take them.
  defp return_call(state, target) do
    %{truncate_jobs(state, state.waiting_count) | accepting: false, pending_close: target}
  end

  # ---------------------------------------------------------------------------
  # The results of the jobs
  # ---------------------------------------------------------------------------

  # The permit of a job of `limit` goes back before its result goes to the
  # call, as `wrapIterator` releases its token before its promise settles.
  defp job_result(state, pid, ref, result) do
    state = AsyncPermit.release_process(state, pid, ref)

    case running_job(state, ref) do
      # A job after the end of the iteration, or a job that a different job
      # of `flatMap` removed.
      nil -> state
      seq -> state |> clear_dropping(ref) |> record(seq, result)
    end
  end

  defp clear_dropping(%{dropping: ref} = state, ref), do: %{state | dropping: nil}
  defp clear_dropping(state, _ref), do: state

  defp record(state, seq, {:value, value}) do
    state |> count_value(seq) |> put_status(seq, {:value, value})
  end

  # `filter` does not select the value: the next job reads the next value.
  defp record(state, seq, :skip), do: state |> take_job(seq) |> elem(1)

  # `flatMap` has the result of its mapper. This process gets the inner
  # iterator (GetIteratorFlattenable): thus it holds the lock of an inner
  # stream while it reads the stream. The job gives no result: the calls
  # with no job read the inner iterator. A value that is not an iterable is
  # an error of the mapper.
  defp record(state, seq, {:mapped, mapped, gen}) do
    case flattenable(mapped) do
      {:ok, iterator} ->
        {_job, state} = take_job(state, seq)
        %{state | inner: %{gen: gen, iterator: iterator, failed: false, values: 0}}

      {:error, error} ->
        end_with_error(state, seq, error, true)
    end
  end

  # `flatMap`: the inner iterator has no value at this position. The job,
  # and each later job of its generation, go out of `jobs`.
  defp record(state, seq, :inner_done) do
    %{gen: gen} = :gb_trees.get(seq, state.jobs)

    state =
      seq
      |> :gb_sets.iterator_from(Map.fetch!(state.gens, gen))
      |> later_seqs([])
      |> Enum.reduce(state, fn later, state -> state |> take_job(later) |> elem(1) end)

    if match?(%{gen: ^gen}, state.inner), do: %{state | inner: nil}, else: state
  end

  # The source is at its end. The entries from this job on are done.
  defp record(state, seq, :done), do: end_iteration(state, seq, [])

  # A step failed. The entries after this job are done, and this job gives
  # the error when it is the first job. A read of an inner iterator of
  # `flatMap` waits for the reads of that iterator before it.
  defp record(state, seq, {:error, reason, close}) do
    if pending_before?(state, seq) do
      state |> put_status(seq, {:deferred, reason}) |> fail_inner(seq)
    else
      end_with_error(state, seq, reason, close)
    end
  end

  # `flatMap`: a value of the open inner iterator makes its window larger.
  # A value of an earlier inner iterator does not.
  defp count_value(%{inner: %{gen: gen} = inner} = state, seq) do
    case :gb_trees.get(seq, state.jobs) do
      %{gen: ^gen} -> %{state | inner: %{inner | values: inner.values + 1}}
      _earlier -> state
    end
  end

  defp count_value(state, _seq), do: state

  defp later_seqs(iterator, seqs) do
    case :gb_sets.next(iterator) do
      {seq, iterator} -> later_seqs(iterator, [seq | seqs])
      :none -> seqs
    end
  end

  defp end_with_error(state, seq, reason, close) do
    state
    |> put_status(seq, {:error, reason, close})
    |> end_iteration(seq + 1, [])
  end

  # The iteration ends at the job `seq`: the jobs from it on give no result,
  # and each entry with no job before it gets `done: true` (see
  # `complete/2`). A job of `buffered` keeps its permit until its read
  # settles. The entries end before the permits go back.
  defp end_iteration(state, seq, dropped) do
    case largest_job(state) do
      {last, _job} when last >= seq ->
        {job, state} = take_job(state, last)
        end_iteration(state, seq, [job | dropped])

      _before ->
        state = complete(state, job_count(state))
        Enum.reduce(dropped, state, &drop_permit(&2, &1))
    end
  end

  # TRUE for a read of an inner iterator of `flatMap` when a read of the
  # same iterator before it runs: that read can still give `done: true`. (A
  # deferred error has such a read before it: else it is not deferred.)
  defp pending_before?(state, seq) do
    case :gb_trees.get(seq, state.jobs) do
      %{gen: gen} when is_integer(gen) ->
        case state.running_gens do
          # An index has no empty set: see `remove_index/3`.
          %{^gen => seqs} -> :gb_sets.smallest(seqs) < seq
          _none -> false
        end

      _other ->
        false
    end
  end

  # No read of an inner iterator with a deferred error starts.
  defp fail_inner(state, seq) do
    %{gen: gen} = :gb_trees.get(seq, state.jobs)

    case state.inner do
      %{gen: ^gen} = inner -> %{state | inner: %{inner | failed: true}}
      _other -> state
    end
  end

  # A deferred error stays when the reads before it of its inner iterator
  # gave values.
  defp finalize_deferred(state) do
    with false <- :gb_sets.is_empty(state.deferred),
         seq = :gb_sets.smallest(state.deferred),
         false <- pending_before?(state, seq) do
      {:deferred, reason} = :gb_trees.get(seq, state.jobs).status
      end_with_error(state, seq, reason, true)
    else
      _none_or_pending -> state
    end
  end

  # The iteration ends at the entry `index`: each entry from it on, and a
  # close that waits, get `done: true`. `buffered` still gives the results
  # of its jobs before the end to later calls.
  defp complete(state, index) do
    state = end_waiting(state, index)

    if state.pending_close,
      do: AsyncStep.reply(state.pending_close, {:fulfilled, AsyncStep.done()})

    %{
      state
      | pending_close: nil,
        accepting: state.accepting and state.kind == :buffered,
        completed: true,
        inner: nil
    }
  end

  # Keeps the first `count` jobs. The others give no result. A job of
  # `buffered` keeps its permit until its read settles.
  defp truncate_jobs(state, count), do: drop_after(state, count, [])

  defp drop_after(state, count, dropped) do
    if job_count(state) > count do
      {last, _job} = largest_job(state)
      {job, state} = take_job(state, last)
      drop_after(state, count, [job | dropped])
    else
      Enum.reduce(dropped, state, &drop_permit(&2, &1))
    end
  end

  defp drop_permit(state, %{permit: nil}), do: state

  defp drop_permit(state, %{status: :running, pid: pid, permit: permit}) do
    put_in(state.running[pid].permit, permit)
  end

  defp drop_permit(state, %{permit: permit}), do: AsyncPermit.release(state, permit)

  # After the end, an entry with no job gets `done: true`. Such an entry
  # comes from a value that `filter` did not select, or a read of `flatMap`
  # that an end removed.
  defp end_unmatched(%{completed: true} = state), do: end_waiting(state, job_count(state))
  defp end_unmatched(state), do: state

  # Keeps the first `count` entries. Each other entry gets `done: true`, in
  # the sequence of the calls.
  defp end_waiting(state, count), do: end_waiting(state, count, [])

  defp end_waiting(%{waiting_count: waiting_count} = state, count, ended)
       when waiting_count > count do
    {{:value, target}, waiting} = :queue.out_r(state.waiting)
    state = %{state | waiting: waiting, waiting_count: waiting_count - 1}
    end_waiting(state, count, [target | ended])
  end

  defp end_waiting(state, _count, ended) do
    Enum.each(ended, &AsyncStep.reply(&1, {:fulfilled, AsyncStep.done()}))
    state
  end

  # Gives the results of the first jobs that have their results. A job of
  # `buffered` gives its permit back with its result.
  defp drain(%{closing: nil, waiting_count: waiting_count} = state) when waiting_count > 0 do
    case smallest_job(state) do
      {seq, %{status: {:value, value}}} ->
        {target, state} = take_waiting(state)
        AsyncStep.reply(target, {:fulfilled, %{value: value, done: false}})
        {job, state} = take_job(state, seq)
        drain(release_held(state, job))

      {seq, %{status: {:error, reason, close}}} ->
        {target, state} = take_waiting(state)
        {job, state} = take_job(state, seq)
        state = release_held(state, job)

        if close do
          start_close(state, {:throw, reason}, {:reject, target, reason})
        else
          AsyncStep.reply(target, {:rejected, reason})
          drain(state)
        end

      _running_or_none ->
        state
    end
  end

  defp drain(state), do: state

  defp release_held(state, %{permit: nil}), do: state
  defp release_held(state, %{permit: permit}), do: AsyncPermit.release(state, permit)

  # ---------------------------------------------------------------------------
  # The close of the source
  # ---------------------------------------------------------------------------

  # A `return()` or the limit of `take`, when the calls before it have their
  # results. The end of the iteration gives `done: true` to a close that
  # waits (see `complete/2`). Thus the source of a close that waits is
  # open, and the process closes its source one time only.
  defp pending_close(%{pending_close: target, waiting_count: 0, closing: nil} = state)
       when not is_nil(target) do
    start_close(%{state | pending_close: nil}, {:normal, nil}, {:return, target})
  end

  defp pending_close(state), do: state

  defp start_close(state, completion, after_close) do
    ref = make_ref()
    coordinator = self()
    iterators = close_sequence(state)

    pid =
      spawn_link(fn ->
        send(coordinator, {:closed, ref, close_all(iterators, completion)})
      end)

    %{
      state
      | closing: %{ref: ref, after: after_close},
        running: Map.put(state.running, pid, %{role: :close, ref: ref, permit: nil})
    }
  end

  # `flatMap` closes its inner iterator and then its source, as the steps
  # for a return completion of its Yield.
  defp close_sequence(%{inner: nil, source: source}), do: [source]
  defp close_sequence(%{inner: %{iterator: inner}, source: source}), do: [inner, source]

  # A close of the inner iterator that fails closes the source with that
  # error (IfAbruptCloseIterator).
  defp close_all([iterator], completion), do: AsyncStep.close(iterator, completion)

  defp close_all([inner, source], completion) do
    AsyncStep.close(source, AsyncStep.close(inner, completion))
  end

  defp closed(%{closing: %{after: after_close}} = state, completion) do
    case {after_close, completion} do
      {{:reject, target, reason}, _completion} ->
        AsyncStep.reply(target, {:rejected, reason})

      {{:return, target}, {:normal, _value}} ->
        AsyncStep.reply(target, {:fulfilled, AsyncStep.done()})

      {{:return, target}, {:throw, reason}} ->
        AsyncStep.reply(target, {:rejected, reason})
    end

    %{state | closing: nil}
  end

  # ---------------------------------------------------------------------------
  # The start of the jobs
  # ---------------------------------------------------------------------------

  defp unstarted(state), do: state.waiting_count - job_count(state)

  defp start_jobs(%{completed: true} = state), do: state

  # `buffered` fills its buffer first: thus a call takes a read that holds a
  # permit when one is free. A call with no read gets one with no permit.
  defp start_jobs(%{kind: :buffered} = state), do: state |> fill() |> forward()

  defp start_jobs(state) do
    if unstarted(state) > 0, do: start_next(state), else: state
  end

  # `drop` drops its values in the first job, before each other job.
  defp start_next(%{kind: :drop, dropping: ref} = state) when not is_nil(ref), do: state

  defp start_next(%{kind: :drop, remaining: remaining} = state) when remaining != 0 do
    %{ref: ref} = job = new_job(state, {:drop, remaining})
    start_jobs(%{add_job(state, job, nil, nil) | remaining: 0, dropping: ref})
  end

  # `flatMap`: one read of the source at a time, and only when no inner
  # iterator is open. A call with no job reads the open inner iterator when
  # its reads that run are fewer than its window.
  defp start_next(%{kind: :flat_map} = state) do
    cond do
      Map.has_key?(state.gens, :outer) -> state
      is_nil(state.inner) -> start_outer(state)
      state.inner.failed -> state
      inner_reads(state) >= max(state.inner.values, 1) -> state
      true -> state |> start_inner_read() |> start_jobs()
    end
  end

  defp start_next(%{kind: :limit} = state) do
    case AsyncPermit.take(state) do
      {:ok, permit, state} -> state |> start_read(permit) |> start_jobs()
      {:wait, state} -> state
    end
  end

  defp start_next(state), do: state |> start_read(nil) |> start_jobs()

  # The reads of the open inner iterator that run.
  defp inner_reads(%{inner: %{gen: gen}, running_gens: running_gens}) do
    case running_gens do
      %{^gen => seqs} -> :gb_sets.size(seqs)
      _none -> 0
    end
  end

  defp fill(%{started: true, accepting: true} = state) do
    case AsyncPermit.take(state) do
      {:ok, permit, state} -> state |> start_read(permit) |> fill()
      {:wait, state} -> state
    end
  end

  defp fill(state), do: state

  defp forward(state) do
    if unstarted(state) > 0, do: state |> start_read(nil) |> forward(), else: state
  end

  # A job that reads the source: this process starts the read, thus the
  # reads of the jobs are in their sequence.
  defp start_read(state, permit) do
    job = new_job(state, :read)
    send(job.pid, {:handle, AsyncIteration.request(state.source, :next, job.pid)})
    %{add_job(state, job, permit, nil) | counter: state.counter + 1}
  end

  # The job of `flatMap` that reads the source and calls the mapper.
  defp start_outer(state) do
    job = new_job(state, {:outer, state.counter})
    send(job.pid, {:handle, AsyncIteration.request(state.source, :next, job.pid)})
    %{add_job(state, job, nil, :outer) | counter: state.counter + 1}
  end

  defp start_inner_read(%{inner: %{gen: gen, iterator: iterator}} = state) do
    job = new_job(state, :read_inner)
    send(job.pid, {:handle, AsyncIteration.request(iterator, :next, job.pid)})
    add_job(state, job, nil, gen)
  end

  # A job of `buffered` keeps its permit in `jobs`, until its result goes to
  # a call. A job of `limit` keeps it in `running`, until its result.
  defp add_job(state, job, permit, gen) do
    {held, released_at_result} =
      if state.kind == :buffered, do: {permit, nil}, else: {nil, permit}

    entry = %{role: :job, ref: job.ref, permit: released_at_result}

    state
    |> put_job(%{ref: job.ref, pid: job.pid, status: :running, gen: gen, permit: held})
    |> Map.put(:running, Map.put(state.running, job.pid, entry))
  end

  defp new_job(state, work) do
    ref = make_ref()
    coordinator = self()

    context = %{
      kind: state.kind,
      fun: state.fun,
      counter: state.counter,
      source: state.source,
      owner: state.owner,
      snapshot: state.snapshot
    }

    pid =
      spawn_link(fn ->
        Promise.put_owner(context.owner)
        Snapshot.restore(context.snapshot)
        send(coordinator, {:job, self(), ref, run(work, context)})
      end)

    %{ref: ref, pid: pid}
  end

  # ---------------------------------------------------------------------------
  # The work of a job
  # ---------------------------------------------------------------------------

  defp run(:read, context), do: context |> handle() |> read_result(context)

  defp run(:read_inner, context) do
    case handle(context) do
      {:fulfilled, %{done: true}} -> :inner_done
      {:fulfilled, %{value: value}} -> {:value, value}
      {:rejected, reason} -> {:error, reason, true}
    end
  end

  # The steps of `flatMap` for one value of the source: the mapper, with
  # AwaitNonPrimitive. An error of the mapper closes the source.
  defp run({:outer, gen}, context) do
    with {:fulfilled, %{done: false, value: value}} <- handle(context),
         {:ok, mapped} <- AsyncStep.call(context.fun, [value, gen]) do
      {:mapped, mapped, gen}
    else
      {:fulfilled, %{done: true}} -> :done
      {:rejected, reason} -> {:error, reason, false}
      {:error, reason} -> {:error, reason, true}
    end
  end

  # The steps of `drop`: "Repeat, while remaining > 0", and then the read of
  # the first value.
  defp run({:drop, remaining}, context) do
    case drop(context.source, remaining) do
      :ok -> context.source |> read(:next) |> read_result(context)
      result -> result
    end
  end

  # The read that this process started for the job.
  defp handle(_context) do
    receive do
      {:handle, handle} -> AsyncStep.await(handle)
    end
  end

  defp read(iterator, step) do
    iterator |> AsyncIteration.request(step, self()) |> AsyncStep.await()
  end

  defp drop(_source, 0), do: :ok

  defp drop(source, remaining) do
    case read(source, :next) do
      {:rejected, reason} -> {:error, reason, false}
      {:fulfilled, %{done: true}} -> :done
      {:fulfilled, _result} -> drop(source, decrement(remaining))
    end
  end

  defp decrement(:infinity), do: :infinity
  defp decrement(remaining), do: remaining - 1

  # An error of the source does not close it. An error of a callback does.
  defp read_result({:rejected, reason}, _context), do: {:error, reason, false}
  defp read_result({:fulfilled, %{done: true}}, _context), do: :done
  defp read_result({:fulfilled, %{value: value}}, context), do: apply_callback(value, context)

  defp apply_callback(value, %{kind: :map, fun: fun, counter: counter}) do
    case AsyncStep.call(fun, [value, counter]) do
      {:ok, mapped} -> {:value, mapped}
      {:error, reason} -> {:error, reason, true}
    end
  end

  defp apply_callback(value, %{kind: :filter, fun: fun, counter: counter}) do
    case AsyncStep.call(fun, [value, counter]) do
      {:ok, selected} -> if AsyncStep.truthy?(selected), do: {:value, value}, else: :skip
      {:error, reason} -> {:error, reason, true}
    end
  end

  defp apply_callback(value, _context), do: {:value, value}

  # GetIteratorFlattenable(mapped, async): a string is not an iterable.
  defp flattenable(mapped) do
    {:ok, Web.AsyncIterator.__from__(mapped, :reject_strings)}
  rescue
    error in Web.TypeError -> {:error, error}
  end

  # ---------------------------------------------------------------------------
  # Permits and the end of a job
  # ---------------------------------------------------------------------------

  # `limit` needs a permit for a call with no job. `buffered` needs a permit
  # for each read ahead, after its start.
  defp permit_needed?(%{kind: :buffered} = state) do
    state.started and state.accepting and not state.completed
  end

  defp permit_needed?(state), do: not state.completed and unstarted(state) > 0

  defp permit(state, ref, outcome) do
    case AsyncPermit.granted(state, ref, outcome, permit_needed?(state)) do
      {:ok, permit, state} ->
        state |> start_read(permit) |> start_jobs()

      # The governor rejected the acquisition. The entry gets the error as
      # the error of a step, and the helper closes its source.
      {:error, reason, state} ->
        seq = state.next_seq
        job = %{ref: make_ref(), pid: nil, status: :running, gen: nil, permit: nil}
        state |> put_job(job) |> record(seq, {:error, reason, true})

      {:ignored, state} ->
        state
    end
  end

  # The end of a process of this helper gives its permit back. A process
  # that stops with no result, for example because a different process
  # killed it, gives the reason of its stop as its result, before its
  # permit goes back: thus no step starts before that result. A result that
  # came before the stop stays.
  defp process_exit(state, pid, reason) do
    {entry, running} = Map.pop!(state.running, pid)
    state = %{state | running: running}
    state = if reason == :normal, do: state, else: failed(state, entry, reason, pid)
    AsyncPermit.release(state, entry.permit)
  end

  defp failed(state, %{role: :job, ref: ref}, reason, pid) do
    job_result(state, pid, ref, {:error, reason, true})
  end

  defp failed(state, %{role: :close, ref: ref}, reason, _pid) do
    if match?(%{ref: ^ref}, state.closing), do: closed(state, {:throw, reason}), else: state
  end

  # An acquisition that stops after its outcome has no effect.
  defp failed(state, %{role: :permit, ref: ref}, reason, _pid) do
    rejected = {:rejected, reason}
    if AsyncPermit.acquiring?(state, ref), do: permit(state, ref, rejected), else: state
  end

  # ---------------------------------------------------------------------------
  # The calls that wait, and the jobs
  # ---------------------------------------------------------------------------

  defp add_waiting(state, target) do
    %{state | waiting: :queue.in(target, state.waiting), waiting_count: state.waiting_count + 1}
  end

  defp take_waiting(state) do
    {{:value, target}, waiting} = :queue.out(state.waiting)
    {target, %{state | waiting: waiting, waiting_count: state.waiting_count - 1}}
  end

  defp job_count(state), do: :gb_trees.size(state.jobs)

  defp smallest_job(state) do
    if :gb_trees.is_empty(state.jobs), do: nil, else: :gb_trees.smallest(state.jobs)
  end

  defp largest_job(state) do
    if :gb_trees.is_empty(state.jobs), do: nil, else: :gb_trees.largest(state.jobs)
  end

  # The sequence number of the job `ref` while it runs, or nil.
  defp running_job(state, ref) do
    with {:ok, seq} <- Map.fetch(state.seqs, ref),
         %{status: :running} <- :gb_trees.get(seq, state.jobs) do
      seq
    else
      _other -> nil
    end
  end

  # Adds a job after the other jobs.
  defp put_job(state, job) do
    seq = state.next_seq

    %{
      state
      | jobs: :gb_trees.insert(seq, job, state.jobs),
        next_seq: seq + 1,
        seqs: Map.put(state.seqs, job.ref, seq),
        gens: add_index(state.gens, job.gen, seq),
        running_gens: add_index(state.running_gens, job.gen, seq)
    }
  end

  # Removes the job `seq`, and returns it.
  defp take_job(state, seq) do
    {job, jobs} = :gb_trees.take(seq, state.jobs)

    state = %{
      state
      | jobs: jobs,
        seqs: Map.delete(state.seqs, job.ref),
        gens: remove_index(state.gens, job.gen, seq),
        deferred: :gb_sets.del_element(seq, state.deferred)
    }

    {job, not_running(state, job, seq)}
  end

  defp put_status(state, seq, status) do
    job = :gb_trees.get(seq, state.jobs)
    state = %{state | jobs: :gb_trees.update(seq, %{job | status: status}, state.jobs)}

    state =
      if match?({:deferred, _reason}, status),
        do: %{state | deferred: :gb_sets.add_element(seq, state.deferred)},
        else: %{state | deferred: :gb_sets.del_element(seq, state.deferred)}

    not_running(state, job, seq)
  end

  defp not_running(state, %{status: :running, gen: gen}, seq),
    do: %{state | running_gens: remove_index(state.running_gens, gen, seq)}

  defp not_running(state, _job, _seq), do: state

  # The indexes of the generations of `flatMap`. A job of a different helper
  # has no generation.
  defp add_index(index, nil, _seq), do: index

  defp add_index(index, gen, seq) do
    Map.update(index, gen, :gb_sets.singleton(seq), &:gb_sets.add_element(seq, &1))
  end

  defp remove_index(index, nil, _seq), do: index

  defp remove_index(index, gen, seq) do
    seqs = :gb_sets.del_element(seq, Map.fetch!(index, gen))
    if :gb_sets.is_empty(seqs), do: Map.delete(index, gen), else: Map.put(index, gen, seqs)
  end
end
