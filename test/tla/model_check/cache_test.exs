defmodule Web.TLA.ModelCheck.CacheTest do
  # The model check of the specifications of the caches. See
  # `Web.Test.ModelCheckCase`.
  use Web.Test.ModelCheckCase, async: true

  describe "CacheStore" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("CacheStore"))
    end

    test "an item that goes away with no mark is found" do
      assert_violates(SpecModel.check("CacheStore", bug("no_mark")), "MatchIsAtomic")
    end

    test "a delete of the items before the insert is found" do
      assert_violates(SpecModel.check("CacheStore", bug("delete_first")), "MatchIsAtomic")
    end

    test "an insert for each URL of a batch is found" do
      assert_violates(SpecModel.check("CacheStore", bug("insert_by_url")), "MatchIsAtomic")
    end

    test "a match that does not read the index row again is found" do
      assert_violates(SpecModel.check("CacheStore", bug("no_version_check")), "MatchIsAtomic")
    end

    test "a cache with no name whose items go away before the index rows is found" do
      assert_violates(SpecModel.check("CacheStore", bug("items_first")), "MatchIsAtomic")
    end

    test "a batch that fails and writes its first operation is found" do
      assert_violates(SpecModel.check("CacheStore", bug("no_roll_back")), "TableIsTruth")
    end

    # The error needs three batches: the delete of all the items, and two
    # puts that give the index row its old version.
    test "a version that the store uses again is found" do
      three_batches = [
        {"MaxBatches = 2", "MaxBatches = 3"},
        {"MaxTries = 2", "MaxTries = 1"},
        {~s(Kinds = {"put", "two", "delete", "fails", "drop"}), ~s(Kinds = {"put", "delete"})}
      ]

      assert_violates(
        SpecModel.check("CacheStore", [bug("reset_version") | three_batches]),
        "MatchIsAtomic"
      )
    end
  end

  describe "CacheLifetime" do
    test "the design has all its properties" do
      assert_holds(SpecModel.check("CacheLifetime"))
    end

    test "a delete that starts no timer is found" do
      assert_violates(SpecModel.check("CacheLifetime", bug("no_timer")), "NoLeak")
    end

    test "a write to a cache with no name that starts no timer is found" do
      assert_violates(SpecModel.check("CacheLifetime", bug("write_no_timer")), "NoLeak")
    end

    test "a message of an old timer that removes the items is found" do
      assert_violates(SpecModel.check("CacheLifetime", bug("no_token")), "FullTime")
    end

    test "a size that the store does not count correctly is found" do
      assert_violates(SpecModel.check("CacheLifetime", bug("keep_used")), "UsedIsSum")
    end

    test "a put that fails while a cache with no name has the space is found" do
      assert_violates(SpecModel.check("CacheLifetime", bug("no_evict")), "RefusedOnlyWhenFull")
    end

    test "a put that removes the items of a cache with a name is found" do
      assert_violates(SpecModel.check("CacheLifetime", bug("evict_all")), "FullTime")
    end
  end
end
