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

  describe "HTTPCache" do
    # The counts of the fetches, the writes, the changes, and the refreshes. With
    # no refresh, the property of the claims has no meaning, and it makes the
    # check slow.
    defp http_cache(bug, fetches, writes, changes, refreshes \\ 0) do
      claims = {"PROPERTIES\n    ClaimEnds\n", ""}

      SpecModel.check("HTTPCache", [
        bug(bug),
        {"MaxFetches = 2", "MaxFetches = #{fetches}"},
        {"MaxWrites = 1", "MaxWrites = #{writes}"},
        {"MaxChanges = 1", "MaxChanges = #{changes}"},
        {"MaxRefresh = 1", "MaxRefresh = #{refreshes}"}
        | if(refreshes == 0, do: [claims, {"Refreshers = {1, 2}", "Refreshers = {}"}], else: [])
      ])
    end

    test "the design has all its properties" do
      assert_holds(http_cache("none", 2, 1, 1))
    end

    test "the design has all its properties with three fetches" do
      assert_holds(http_cache("none", 3, 0, 1))
      assert_holds(http_cache("none", 3, 1, 0))
    end

    test "the design has all its properties with refreshers" do
      assert_holds(http_cache("none", 1, 0, 0, 2))
      assert_holds(http_cache("none", 1, 1, 1, 1))
    end

    test "a store of an answer from before a write is found" do
      assert_violates(http_cache("no_barrier", 2, 1, 0), "NoOldItem")
    end

    test "an answer whose time is the time of its receipt is found" do
      assert_violates(http_cache("late_start", 2, 1, 0), "NoOldItem")
    end

    test "an answer \"not modified\" that makes an item again is found" do
      assert_violates(http_cache("update_missing", 2, 1, 0), "NoOldItem")
    end

    test "a store that does not compare the dates is found" do
      assert_violates(http_cache("no_date", 3, 0, 1), "Monotonic")
    end

    test "an item that goes away with no time in the store is found" do
      assert_violates(http_cache("quiet_evict", 3, 0, 1), "Monotonic")
    end

    test "a refresh with no claim is found" do
      assert_violates(http_cache("no_claim", 1, 0, 0, 2), "OneRefresh")
    end

    test "a store that does not monitor the refresher is found" do
      assert_violates(http_cache("no_monitor", 1, 0, 0, 2), "ClaimEnds")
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
