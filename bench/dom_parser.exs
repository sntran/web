# The speed of `Web.DOMParser` with HTML and XML:
#
#     mix run bench/dom_parser.exs [FILE...]
#
# The documents are a page with links, a table, and a feed, each in a small and a
# large size. Each file of the arguments is one more document. Each parse is in a
# new process, as in a server, and the time is the median of the parses.
defmodule Bench.DOMParser do
  alias Web.DOMParser

  def page(count) do
    rows =
      for i <- 1..count, into: "" do
        ~s(<div class="row r#{i}"><p>text number #{i} <a href="/p/#{i}?a=1&amp;b=2" ) <>
          ~s(class="link">the link</a> and <b>more</b> text</p></div>\n)
      end

    "<!DOCTYPE html><html><head><title>t</title></head><body>#{rows}</body></html>"
  end

  def table(count) do
    rows = for i <- 1..count, into: "", do: "<tr><td>#{i}<td>two<td>3</tr>\n"
    "<!DOCTYPE html><table>#{rows}</table>"
  end

  def feed(count) do
    items =
      for i <- 1..count, into: "" do
        ~s(<item id="#{i}"><title>Title &amp; #{i}</title><link>https://example.com/#{i}</link>) <>
          "<dc:creator>me</dc:creator><description><![CDATA[<p>x</p>]]></description></item>\n"
      end

    ~s(<?xml version="1.0"?><rss xmlns:dc="urn:dc"><channel>#{items}</channel></rss>)
  end

  def type(file),
    do: if(Path.extname(file) in [".html", ".htm"], do: "text/html", else: "text/xml")

  def run({name, text, type}) do
    size = byte_size(text)
    times = for _ <- 1..max(5, min(41, div(40_000_000, size))), do: time(text, type)
    time = times |> Enum.sort() |> Enum.at(div(length(times), 2))

    [name, "#{div(size, 1024)} KB", "#{Float.round(time / 1000, 1)} ms"]
    |> Enum.map_join(&String.pad_leading(&1, 14))
    |> Kernel.<>("   #{Float.round(size / time, 1)} MB/s")
    |> IO.puts()
  end

  defp time(text, type) do
    Task.async(fn ->
      {time, _document} =
        :timer.tc(fn -> DOMParser.parse_from_string(DOMParser.new(), text, type) end)

      time
    end)
    |> Task.await(:infinity)
  end
end

alias Bench.DOMParser, as: Bench

documents = [
  {"page", Bench.page(30), "text/html"},
  {"page", Bench.page(2_000), "text/html"},
  {"page", Bench.page(80_000), "text/html"},
  {"table", Bench.table(4_000), "text/html"},
  {"table", Bench.table(200_000), "text/html"},
  {"feed", Bench.feed(3_000), "text/xml"},
  {"feed", Bench.feed(70_000), "text/xml"}
]

files = for file <- System.argv(), do: {Path.basename(file), File.read!(file), Bench.type(file)}
Enum.each(documents ++ files, &Bench.run/1)
