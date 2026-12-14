defmodule Web.QuotaExceededErrorTest do
  use ExUnit.Case, async: true

  alias Web.ArrayBuffer
  alias Web.DOMException
  alias Web.QuotaExceededError
  alias Web.RangeError
  alias Web.TypeError

  doctest Web.QuotaExceededError

  describe "new/2" do
    test "has the fields of a DOMException and of QuotaExceededError" do
      error = QuotaExceededError.new("Too large.", quota: 10.5, requested: 11)

      assert %QuotaExceededError{
               name: "QuotaExceededError",
               message: "Too large.",
               code: 22,
               quota: 10.5,
               requested: 11
             } = error

      assert Exception.message(error) == "Too large."
      assert error.code == DOMException.quota_exceeded_err()
    end

    test "the message and the options are optional" do
      assert %QuotaExceededError{message: "", quota: nil, requested: nil} =
               QuotaExceededError.new()

      assert %QuotaExceededError{message: "m", quota: nil, requested: nil} =
               QuotaExceededError.new("m")
    end

    test "takes the options as a keyword list or a map" do
      assert %{quota: 1, requested: nil} = QuotaExceededError.new("", quota: 1)
      assert %{quota: nil, requested: 2} = QuotaExceededError.new("", %{requested: 2})
      assert %{quota: 0, requested: 0} = QuotaExceededError.new("", %{quota: 0, requested: 0})
      assert %{quota: nil, requested: nil} = QuotaExceededError.new("", quota: nil)
    end

    test "a requested amount equal to or more than the quota is correct" do
      assert %{quota: 5, requested: 5} = QuotaExceededError.new("", quota: 5, requested: 5)
      assert %{quota: 5, requested: 5.5} = QuotaExceededError.new("", quota: 5, requested: 5.5)
      assert %{quota: 0, requested: 0.5} = QuotaExceededError.new("", quota: 0, requested: 0.5)
    end

    test "raises RangeError for a negative value, and for a request less than the quota" do
      for options <- [
            [quota: -1],
            [quota: -0.5],
            [requested: -1],
            [quota: -1, requested: 5],
            [quota: 5, requested: -1],
            [quota: 10, requested: 9.5],
            %{quota: 1.0e10, requested: 0}
          ] do
        assert_raise RangeError, fn -> QuotaExceededError.new("", options) end
      end
    end

    test "raises TypeError for a value that is not a number, and for options of a wrong type" do
      for options <- [[quota: "10"], [requested: true], [quota: :infinity], "quota", 42] do
        assert_raise TypeError, fn -> QuotaExceededError.new("", options) end
      end
    end
  end

  describe "raise" do
    test "takes the message and the options" do
      error =
        assert_raise QuotaExceededError, "Too large.", fn ->
          raise QuotaExceededError, message: "Too large.", quota: 1, requested: 2
        end

      assert {error.quota, error.requested} == {1, 2}
      assert %QuotaExceededError{message: ""} = QuotaExceededError.exception([])
    end

    test "checks the options as new/2 does" do
      assert_raise RangeError, fn -> raise QuotaExceededError, quota: 2, requested: 1 end
    end
  end

  describe "the structured clone" do
    test "keeps the fields" do
      error = QuotaExceededError.new("Too large.", quota: 10, requested: 12.5)
      clone = Web.structured_clone(error)

      assert %QuotaExceededError{
               name: "QuotaExceededError",
               message: "Too large.",
               code: 22,
               quota: 10,
               requested: 12.5
             } = clone

      assert clone == error
    end

    test "keeps the fields beside a buffer" do
      error = QuotaExceededError.new("", quota: 1, requested: 2)
      buffer = ArrayBuffer.new(4)

      assert [%QuotaExceededError{quota: 1, requested: 2}, %ArrayBuffer{} = copy] =
               Web.structured_clone([error, buffer])

      assert ArrayBuffer.identity(copy) != ArrayBuffer.identity(buffer)
    end

    test "keeps the nil fields" do
      error = QuotaExceededError.new("none")
      assert %QuotaExceededError{quota: nil, requested: nil} = Web.structured_clone(error)
    end
  end
end
