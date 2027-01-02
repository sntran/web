defmodule Web.TLA.ModelCheck.DOMTest do
  # The model check of the specification of the documents.
  use Web.Test.ModelCheckCase, async: true

  describe "LiveDocument" do
    defp live_document_bug(name), do: SpecModel.check("LiveDocument", bug(name))

    test "the design has all its properties" do
      assert_holds(SpecModel.check("LiveDocument"))
    end

    test "a flag that comes after the change is found" do
      assert_violates(live_document_bug("late_flag"), "NoStaleRead")
    end

    test "a second process that takes the document is found" do
      assert_violates(live_document_bug("no_name"), "OneHome")
    end

    test "a process that takes a document without its changes is found" do
      assert_violates(live_document_bug("no_flag"), "AllChanges")
    end

    test "a change of a document that the process does not have is found" do
      assert_violates(live_document_bug("no_known"), "NoUnknownDocument")
    end

    test "a read of the value after the stop of the process is found" do
      assert_violates(live_document_bug("old_value"), "NoStaleRead")
    end

    test "a new process after the stop of the process is found" do
      assert_violates(live_document_bug("new_process"), "AllChanges")
    end

    test "an error for a document that did not change is found" do
      assert_violates(live_document_bug("no_retry"), "NoFalseError")
    end

    test "a process that stays after its owner is found" do
      assert_violates(live_document_bug("no_monitor"), "NoProcessStays")
    end
  end
end
