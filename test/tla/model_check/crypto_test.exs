defmodule Web.TLA.ModelCheck.CryptoTest do
  # The model check of the specification of `Web.Crypto`. See
  # `Web.Test.ModelCheckCase`.
  use Web.Test.ModelCheckCase, async: true

  describe "UUIDTime" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("UUIDTime"))
    end

    test "the time of the clock with no look at the last time is found" do
      assert_violates(SpecModel.check("UUIDTime", bug("clock_only")), "Unique")
    end

    # With no check for equal times, the clock that moves back is found.
    test "a clock that moves back is found" do
      assert_violates(
        SpecModel.check("UUIDTime", [bug("clock_only"), {"    Unique\n", ""}]),
        "InSequence"
      )
    end

    test "two calls in one step of the clock are found" do
      assert_violates(SpecModel.check("UUIDTime", bug("same_step")), "Unique")
    end

    test "a write with no compare is found" do
      assert_violates(SpecModel.check("UUIDTime", bug("put")), "Unique")
    end

    test "a call that tries again with its old look is found" do
      assert_violates(SpecModel.check("UUIDTime", bug("old_look")), "EachCallEnds")
    end
  end
end
