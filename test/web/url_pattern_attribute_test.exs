defmodule Web.URLPatternAttributeTest do
  # A pattern in a module attribute. The compiled regular expressions of
  # `:re` have a reference on Erlang/OTP 28 and later, and the code of a
  # module cannot keep a reference: the code of the attribute makes the
  # pattern again (`Web.URLPattern.__escape__/1`). A test stops the cache
  # of the patterns, thus the tests do not run at the same time as other
  # tests.
  use ExUnit.Case, async: false

  alias Web.URLPattern

  defmodule Routes do
    @moduledoc false

    alias Web.URLPattern

    # A class of a property of Unicode: the Pike VM asks `:re` for it.
    @book URLPattern.new("/books/:id(\\d+)/:title(\\p{L}+)", "https://example.com")

    # A lookahead: only `:re` can match it.
    @files URLPattern.new(%{pathname: "/files/:name((?!tmp)[a-z]+).:ext"}, %{ignore_case: true})

    def book, do: @book
    def files, do: @files
  end

  @components [:protocol, :username, :password, :hostname, :port, :pathname, :search, :hash]

  defp components(pattern), do: Map.take(pattern, [:ignore_case | @components])

  test "a pattern in a module attribute matches as the pattern of new/2" do
    pattern = URLPattern.new("/books/:id(\\d+)/:title(\\p{L}+)", "https://example.com")
    assert components(Routes.book()) == components(pattern)

    url = "https://example.com/books/7/Emile"
    assert URLPattern.exec(Routes.book(), url) == URLPattern.exec(pattern, url)

    assert URLPattern.exec(Routes.book(), url).pathname.groups == %{
             "id" => "7",
             "title" => "Emile"
           }

    refute URLPattern.test(Routes.book(), "https://example.com/books/x/a")
  end

  test "a pattern in a module attribute keeps the option ignore_case and its lookahead" do
    assert Routes.files().ignore_case

    assert URLPattern.exec(Routes.files(), %{pathname: "/FILES/Report.PDF"}).pathname.groups ==
             %{"name" => "Report", "ext" => "PDF"}

    refute URLPattern.test(Routes.files(), %{pathname: "/files/tmp.txt"})
  end

  # The pattern stays in `:persistent_term`: each call gives the same term,
  # with no copy.
  test "each call of the function gives the same pattern" do
    assert :erts_debug.same(Routes.book(), Routes.book())
  end

  # A module attribute is made at the compile time of its module, when the
  # application can be stopped.
  test "a pattern compiles with no cache" do
    :ok = Supervisor.terminate_child(Web.Supervisor, URLPattern.Cache)
    on_exit(fn -> Supervisor.restart_child(Web.Supervisor, URLPattern.Cache) end)

    pattern = URLPattern.new(%{pathname: "/no-cache/:id"})
    assert URLPattern.exec(pattern, %{pathname: "/no-cache/1"}).pathname.groups == %{"id" => "1"}

    {loaded, _binding} = Code.eval_quoted(Macro.escape(pattern))
    assert components(loaded) == components(pattern)
  end
end
