defmodule Web.Security.FormsTest do
  # The reproductions of the findings of the audit of the parsers of
  # `multipart/form-data` and `application/x-www-form-urlencoded`: one
  # `describe` for each finding.
  #
  # Each test asserts the safe behavior.
  #
  # The tests measure the garbage collections and the processes of the VM,
  # thus they do not run at the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  # ---------------------------------------------------------------------------
  # Measures
  # ---------------------------------------------------------------------------

  # The words that the garbage collector of each process freed while `fun`
  # runs: a measure of the data that the work copies. A cost that grows
  # faster than the input frees more words for each byte of the input.
  defp freed_words(fun) do
    :erlang.garbage_collect()
    {_count, before, _zero} = :erlang.statistics(:garbage_collection)
    result = fun.()
    {_count, later, _zero} = :erlang.statistics(:garbage_collection)
    {result, later - before}
  end

  # The chunks of one byte of `body`, as a stream.
  defp byte_stream(body), do: ReadableStream.from(for <<byte::binary-size(1) <- body>>, do: byte)

  # ---------------------------------------------------------------------------
  # FB-5: the parse of an urlencoded form copies its entries for each pair
  # ---------------------------------------------------------------------------

  describe "FB-5: the parse of application/x-www-form-urlencoded" do
    test "form_data/1 does work that grows linearly with the number of pairs" do
      cost = fn pairs ->
        body = String.duplicate("a=&", pairs)

        response =
          Response.new(body, headers: [{"content-type", "application/x-www-form-urlencoded"}])

        freed_words(fn -> Web.Promise.wait(Response.form_data(response)) end)
      end

      {{:fulfilled, _form}, small} = cost.(5_000)
      {{:fulfilled, _form}, large} = cost.(10_000)

      assert large < 2.5 * small,
             "5,000 pairs free #{small} words, and 10,000 pairs free #{large} words"
    end

    test "URLSearchParams.new/1 does work that grows linearly with the number of pairs" do
      cost = fn pairs ->
        query = String.duplicate("a=b&", pairs)
        freed_words(fn -> URLSearchParams.size(URLSearchParams.new(query)) end)
      end

      {5_000, small} = cost.(5_000)
      {10_000, large} = cost.(10_000)

      assert large < 2.5 * small,
             "5,000 pairs free #{small} words, and 10,000 pairs free #{large} words"
    end

    test "form_data/1 of a body in chunks of one byte does work that grows linearly" do
      cost = fn pairs ->
        body = String.duplicate("a=&", pairs)

        response =
          Response.new(byte_stream(body),
            headers: [{"content-type", "application/x-www-form-urlencoded"}]
          )

        freed_words(fn -> Web.Promise.wait(Response.form_data(response)) end)
      end

      {{:fulfilled, _form}, small} = cost.(2_000)
      {{:fulfilled, _form}, large} = cost.(4_000)

      assert large < 2.5 * small,
             "2,000 pairs free #{small} words, and 4,000 pairs free #{large} words"
    end
  end
end
