defmodule Web.TLA.ModelCheck.IteratorTest do
  # The model check of the specifications of the iterators and their helpers. See
  # `Web.Test.ModelCheckCase`.
  use Web.Test.ModelCheckCase, async: true

  describe "AsyncIteratorHelper" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("AsyncIteratorHelper"))
    end

    test "the design of map, with a job for each call, has all its properties" do
      assert_holds(SpecModel.check("AsyncIteratorHelper", {"Capacity = 2", "Capacity = 3"}))
    end

    test "a value that comes before the results of the calls before it is found" do
      assert_violates(SpecModel.check("AsyncIteratorHelper", bug("unordered")), "InOrder")
    end

    test "a return that closes the source during the reads of the calls before it is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorHelper", bug("return_not_queued")),
        "CloseSafe"
      )
    end

    test "an error of the mapper that closes the source before its entry is the first is found" do
      assert_violates(SpecModel.check("AsyncIteratorHelper", bug("close_at_error")), "CloseSafe")
    end

    test "an error that does not end the calls after it is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorHelper", bug("error_keeps_later")),
        "CloseSafe"
      )
    end

    # The defect that a test found: a killed job gave its permit back before
    # its failure, and a new read started after the failure.
    test "a killed job that gives its permit back before its failure is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorHelper", bug("release_before_failure")),
        "NoReadAfterEnd"
      )
    end

    test "a helper that stops while its jobs run is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorHelper", bug("stop_with_jobs")),
        "StopsWithJobs"
      )
    end

    test "an end of the source that does not end the calls after it is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorHelper", bug("end_keeps_later")),
        "AllAnswered"
      )
    end
  end

  describe "AsyncFlatMap" do
    # The code has First = 1: two reads of one inner iterator run at the same
    # time only after two values of that iterator, thus with four calls. A
    # model with First = 2 has two such reads with two calls: the bugs of an
    # end and an error of such reads use it. The bugs that need a third call
    # of next() during a deferred error use three calls and one inner
    # iterator: a model with three calls and two inner iterators takes
    # minutes.
    @two_reads {"First = 1", "First = 2"}
    @three_calls [
      {~s(Calls = {"c1", "c2"}), ~s(Calls = {"c1", "c2", "c3"})},
      {"Inners = 2", "Inners = 1"},
      {"MaxJobs = 7", "MaxJobs = 6"}
    ]
    @four_calls [
      {~s(Calls = {"c1", "c2"}), ~s(Calls = {"c1", "c2", "c3", "c4"})},
      {"Inners = 2", "Inners = 1"},
      {"MaxJobs = 7", "MaxJobs = 6"}
    ]

    test "the design has all its properties" do
      assert_holds(SpecModel.check("AsyncFlatMap"))
    end

    test "the design with two reads of a new inner iterator has all its properties" do
      assert_holds(SpecModel.check("AsyncFlatMap", @two_reads))
      assert_holds(SpecModel.check("AsyncFlatMap", [@two_reads | @three_calls]))
    end

    # The behavior before the concurrent reads: one read at a time.
    test "a helper that reads its inner iterator one call at a time is found" do
      assert_violates(SpecModel.check("AsyncFlatMap", bug("one_at_a_time")), "Eager")
    end

    # The behavior before the window (audit L-34): W calls give each inner
    # iterator W reads.
    test "a helper that gives each call with no job a read at once is found" do
      assert_violates(SpecModel.check("AsyncFlatMap", bug("no_slow_start")), "FewEnds")
    end

    test "a window that does not grow with the values is found" do
      result = SpecModel.check("AsyncFlatMap", [bug("no_growth") | @four_calls])
      assert_violates(result, "Eager")
    end

    test "an end that keeps the later reads of its inner iterator is found" do
      result = SpecModel.check("AsyncFlatMap", [bug("no_discard"), @two_reads])
      assert_violates(result, "RaceFree")
    end

    test "an error that ends the calls before an earlier read can give the end is found" do
      result = SpecModel.check("AsyncFlatMap", [bug("error_at_once"), @two_reads])
      assert_violates(result, "RaceFree")
    end

    test "a read of the source after an error of the inner iterator is found" do
      result =
        SpecModel.check("AsyncFlatMap", [bug("read_on_error"), @two_reads | @three_calls])

      assert_violates(result, "SourceLazy")
    end

    test "a read of an inner iterator after its deferred error is found" do
      result =
        SpecModel.check("AsyncFlatMap", [bug("pull_after_error"), @two_reads | @three_calls])

      assert_violates(result, "NoReadAfterError")
    end

    test "a return that closes only the source is found" do
      assert_violates(SpecModel.check("AsyncFlatMap", bug("close_source_only")), "CloseRight")
    end
  end

  describe "AsyncBuffered" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("AsyncBuffered"))
    end

    test "the design with prepopulate has all its properties" do
      assert_holds(
        SpecModel.check("AsyncBuffered", {"Prepopulate = FALSE", "Prepopulate = TRUE"})
      )
    end

    test "the design with a limit of 0 has all its properties" do
      assert_holds(SpecModel.check("AsyncBuffered", {"Capacity = 2", "Capacity = 0"}))
    end

    test "a promise of a call that does not count towards the buffer is found" do
      assert_violates(SpecModel.check("AsyncBuffered", bug("vended_not_counted")), "Buffer")
    end

    test "a buffer that does not fill again is found" do
      assert_violates(SpecModel.check("AsyncBuffered", bug("no_refill")), "Full")
    end

    test "a call that waits for a permit is found" do
      result =
        SpecModel.check("AsyncBuffered", [bug("no_forward"), {"Capacity = 2", "Capacity = 1"}])

      assert_violates(result, "Forward")
    end

    test "a read before the first next is found" do
      assert_violates(SpecModel.check("AsyncBuffered", bug("eager")), "Lazy")
    end

    test "a dropped read that gives its permit back before it settles is found" do
      assert_violates(
        SpecModel.check("AsyncBuffered", bug("release_dropped_at_once")),
        "HeldWhileRunning"
      )
    end

    # The defect that the model check found: an error of a read ahead after
    # return() stayed in the buffer with its permit, and the process stopped.
    test "a return that keeps the reads ahead is found" do
      assert_violates(SpecModel.check("AsyncBuffered", bug("return_keeps_buffer")), "ReleasesAll")
    end

    test "an end that drops the values before it is found" do
      assert_violates(SpecModel.check("AsyncBuffered", bug("end_drops_buffer")), "RaceFree")
    end
  end

  describe "SyncIterator" do
    @two_users [{"Users = {11}", "Users = {11, 12}"}, {"Acyclic = FALSE", "Acyclic = TRUE"}]

    test "the design has all its properties" do
      assert_holds(SpecModel.check("SyncIterator"))
    end

    test "the design with two users and no cycle has all its properties" do
      assert_holds(SpecModel.check("SyncIterator", @two_users))
    end

    test "a call that waits for an iterator of its own chain is found" do
      assert_violates(SpecModel.check("SyncIterator", bug("no_chain")), "AllAnswered")
    end

    test "a step that does not give its chain to its calls is found" do
      assert_violates(SpecModel.check("SyncIterator", bug("no_propagation")), "AllAnswered")
    end

    test "a TypeError for a call of an iterator that runs for a different user is found" do
      result = SpecModel.check("SyncIterator", [bug("error_on_busy") | @two_users])
      assert_violates(result, "NoFalseError")
    end
  end

  describe "AsyncIteratorConsumer" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("AsyncIteratorConsumer"))
    end

    test "the design with one permit has all its properties" do
      assert_holds(SpecModel.check("AsyncIteratorConsumer", {"Capacity = 2", "Capacity = 1"}))
    end

    test "a result that does not wait for the decisions before it is found" do
      assert_violates(SpecModel.check("AsyncIteratorConsumer", bug("unordered")), "FirstFound")
    end

    test "a promise that settles before the close is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorConsumer", bug("settle_before_close")),
        "SettleAfterClose"
      )
    end

    test "a read after the decision is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorConsumer", bug("read_after_decision")),
        "NoReadAfterDecision"
      )
    end

    test "a process that stops its work while its jobs run is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorConsumer", bug("stop_with_jobs")),
        "StopsWithJobs"
      )
    end

    # The defect that the conformance test found: a read after the end of
    # the source, while a decision before the end waited.
    test "a read after the end of the source is found" do
      assert_violates(
        SpecModel.check("AsyncIteratorConsumer", bug("read_after_end")),
        "NoReadAfterEnd"
      )
    end

    test "an end of the source with no decision is found" do
      assert_violates(SpecModel.check("AsyncIteratorConsumer", bug("no_end_decision")), "Settles")
    end

    # The defect that a test found: with one permit, a killed job gave its
    # permit back before its failure, and a new read started before the
    # decision on it.
    test "a killed job that gives its permit back before its failure is found" do
      result =
        SpecModel.check("AsyncIteratorConsumer", [
          bug("release_before_failure"),
          {"Capacity = 2", "Capacity = 1"}
        ])

      assert_violates(result, "SequentialReads")
    end
  end
end
