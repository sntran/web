defmodule Web.TLA.ModelCheck.PerformanceTest do
  # The model check of the specifications of the performance timeline. See
  # `Web.Test.ModelCheckCase`.
  use Web.Test.ModelCheckCase, async: true

  describe "Performance" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("Performance"))
    end

    test "a measure that makes a mark impossible to find is found" do
      assert_violates(SpecModel.check("Performance", bug("measure_hides_mark")), "MarkIsFound")
    end

    test "a measure that uses the first mark with a name is found" do
      assert_violates(
        SpecModel.check("Performance", bug("measure_uses_first_mark")),
        "MeasureUsesLastMark"
      )
    end

    test "a clear of the marks that removes measures is found" do
      assert_violates(
        SpecModel.check("Performance", bug("clear_marks_removes_measures")),
        "ClearKeepsTheOtherType"
      )
    end
  end

  describe "PerformanceObserver" do
    # One call of observe: the check of each Bug value stays fast.
    defp observer_bug(name), do: [bug(name), {"MaxObserves = 2", "MaxObserves = 1"}]

    test "the design has all its properties" do
      assert_holds(SpecModel.check("PerformanceObserver"))
    end

    test "a mark of the callback in the timeline of the callback process is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("callback_own_timeline")),
        "OneTimeline"
      )
    end

    test "a write that only the server does, which a read of the same process does not see, is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("write_by_cast")),
        "ReadYourWrites"
      )
    end

    test "a write of the callback that the copy of the global object does not see is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("no_counter")),
        "CopyIsCurrent"
      )
    end

    # A buffered observe of the callback, while an entry of the global
    # object is on its way to the server: two calls of observe.
    test "a buffered observe that copies an entry before its queue step is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", bug("buffered_not_queued")),
        "OneDeliveryPath"
      )
    end

    test "a server that adds an entry of a type that the observer does not observe is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("no_filter")),
        "OnlyObservedEntries"
      )
    end

    test "a take_records that does not empty the buffer is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("take_keeps_buffer")),
        "EachCopyOnce"
      )
    end

    test "a callback with no entries is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("empty_callback")),
        "CallbackHasEntries"
      )
    end

    test "a task with no entries that clears the flag of the dropped entries count is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("empty_task_clears_count")),
        "CountAfterObserve"
      )
    end

    test "a server that sends a task while the callback process has one is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("push_task")),
        "OneTask"
      )
    end

    test "a flag that does not keep a task for the end of the running task is found" do
      assert_violates(SpecModel.check("PerformanceObserver", observer_bug("no_flag")), "Drains")
    end

    test "a task that takes the entries when the server sends it is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("take_at_queue")),
        "TakeRecordsTakesAll"
      )
    end

    test "a disconnect that does not empty the buffer is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("disconnect_keeps_buffer")),
        "NothingAfterDisconnect"
      )
    end

    test "a task that sets the flag down at its end is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("flag_at_end")),
        "Drains"
      )
    end

    test "a task that does not set the flag down is found" do
      assert_violates(SpecModel.check("PerformanceObserver", observer_bug("flag_stays")), "Rests")
    end

    test "a server that does not stop with its global object is found" do
      assert_violates(
        SpecModel.check("PerformanceObserver", observer_bug("no_monitor")),
        "StopsWithGlobal"
      )
    end
  end

  describe "ResourceTiming" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("ResourceTiming"))
    end

    test "an entry that goes to the buffer while the event is pending is found" do
      assert_violates(
        SpecModel.check("ResourceTiming", bug("no_pending_check")),
        "SecondaryFirst"
      )
    end

    test "an observer that does not get the entries of the secondary buffer is found" do
      assert_violates(
        SpecModel.check("ResourceTiming", bug("observe_only_buffered")),
        "ObserverGetsEach"
      )
    end

    test "a buffer full task for each entry of the secondary buffer is found" do
      assert_violates(SpecModel.check("ResourceTiming", bug("fire_each_entry")), "OneFullTask")
    end

    test "a dropped entry that is not in the dropped entries count is found" do
      assert_violates(SpecModel.check("ResourceTiming", bug("no_count")), "CountCoversDrops")
    end

    test "an event while the buffer has space is found" do
      assert_violates(
        SpecModel.check("ResourceTiming", bug("event_with_space")),
        "EventOnlyWhenFull"
      )
    end

    test "a task that ends with the secondary buffer and the flag, as the text says, is found" do
      assert_violates(SpecModel.check("ResourceTiming", bug("keep_secondary")), "Settles")
    end

    test "a task that ends after one round is found" do
      assert_violates(SpecModel.check("ResourceTiming", bug("no_loop")), "SecondaryHasFlag")
    end
  end

  describe "ResourceTimingBuffer" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("ResourceTimingBuffer"))
    end

    test "a place that the process does not take in the step that reads it is found" do
      assert_violates(
        SpecModel.check("ResourceTimingBuffer", bug("no_reserve")),
        "NoOverCommit"
      )
    end

    test "a row with the generation of its write, not of its place, is found" do
      assert_violates(SpecModel.check("ResourceTimingBuffer", bug("no_gen")), "SizeMatches")
    end

    test "an end of the body before the row is found" do
      assert_violates(
        SpecModel.check("ResourceTimingBuffer", bug("end_before_write")),
        "ReadAfterEnd"
      )
    end

    test "rows that stay after the stop of the global object are found" do
      assert_violates(
        SpecModel.check("ResourceTimingBuffer", bug("rows_stay")),
        "NoRowsAfterStop"
      )
    end

    test "a read of the server after the place is found" do
      assert_violates(SpecModel.check("ResourceTimingBuffer", bug("late_server")), "QueuedOnce")
    end

    test "a drop of an entry of a global object with a server is found" do
      assert_violates(
        SpecModel.check("ResourceTimingBuffer", bug("drop_with_server")),
        "QueuedEach"
      )
    end

    test "a buffered observe that gets the entries on their way to the server is found" do
      assert_violates(SpecModel.check("ResourceTimingBuffer", bug("observe_sent")), "GotOnce")
    end
  end
end
