# Iterators

`Web.Iterator` has the iterators that give a value at once. `Web.AsyncIterator`
has the iterators that give a promise for each value.

## Iterator helpers

`Web.Iterator` has the iterator helpers of ECMAScript 2025: `from/1`, `next/1`,
`return/1`, and the methods `map`, `filter`, `take`, `drop`, `flat_map`,
`reduce`, `to_array`, `for_each`, `some`, `every`, and `find`. `to_async/1`
gives a `Web.AsyncIterator`, as `toAsync()` of the proposal "async iterator
helpers". An iterator keeps its state in a process that belongs to the process
that made it: each `next/1` gives the next value.

```elixir
use Web

iterator = Iterator.from(["a", "b", "c", "d"])
Iterator.next(iterator)
# => %{value: "a", done: false}

iterator
|> Iterator.map(fn letter, index -> {index, letter} end)
|> Iterator.filter(fn {index, _letter} -> index > 1 end)
|> Iterator.to_array()
# => [{2, "d"}] (the first next/1 took "a")

Stream.iterate(1, &(&1 + 1))
|> Iterator.from()
|> Iterator.drop(2)
|> Iterator.take(3)
|> Enum.to_list()
# => [3, 4, 5]

[[1, 2], [3]] |> Iterator.from() |> Iterator.flat_map(& &1) |> Iterator.reduce(&+/2)
# => 6

Iterator.from(1..5) |> Iterator.reduce(fn acc, value -> acc + value end, 100)
# => 115

Iterator.from(1..5) |> Iterator.for_each(&IO.puts/1)
# => :ok (after it prints 1 to 5)

numbers = fn -> Iterator.from(1..5) end
{Iterator.some(numbers.(), &(&1 > 4)), Iterator.every(numbers.(), &(&1 > 4)),
 Iterator.find(numbers.(), &(&1 > 2))}
# => {true, false, 3}

# return/1 closes the iterator: an enumerable runs its code for the end.
counter = Stream.resource(fn -> 1 end, &{[&1], &1 + 1}, fn _n -> IO.puts("closed") end)
counter = Iterator.from(counter)
Iterator.next(counter)
# => %{value: 1, done: false}
Iterator.return(counter)
# => %{value: nil, done: true} (after it prints "closed")

# toAsync(): the async helpers take a sync iterator.
Iterator.from([1, 2]) |> Iterator.to_async() |> AsyncIterator.to_array() |> await()
# => [1, 2]
```

An error of a callback raises in the caller of `next/1`, after the helper closes
its source. As in ECMAScript 2025, a callback that is not a function or a limit
that is not valid closes the iterator, and then raises. A `Web.Iterator` is an
`Enumerable`: a halt of the enumeration closes the iterator.

## Async iterator helpers

`Web.AsyncIterator` has the helpers of the TC39 proposal "async iterator
helpers": `from/1`, and the methods `map`, `filter`, `take`, `drop`, `flat_map`,
`reduce`, `to_array`, `for_each`, `some`, `every`, and `find`. The methods take
each async iterator of the library: a `Web.AsyncIterator`, the iterator of
`ReadableStream.values/2`, and the iterator of `Governor.wrap_iterator/2`.
`from/1` also takes an enumerable.

```elixir
use Web

urls = ["https://example.com", "https://example.net", "https://example.org"]

# Two fetches at the same time. The list has the sequence of the URLs.
urls
|> AsyncIterator.from()
|> AsyncIterator.map(fn url -> Promise.then(fetch(url), & &1.status) end)
|> AsyncIterator.to_array(2)
|> await()
# => [200, 200, 200]

# A stream is a source, and an async iterator is an enumerable.
ReadableStream.from(["a", "b", "c"])
|> ReadableStream.values()
|> AsyncIterator.filter(&(&1 != "b"))
|> Enum.to_list()
# => ["a", "c"]
```

A method that gives an iterator is lazy: it reads its source only at the first
`next/1`. A method that gives a value returns a promise. A callback gets the
value and its counter. An error of a callback rejects, and closes the source
with `return/1`.

Concurrent calls of `next/1` on a helper run at the same time, and get their
results in their sequence. `flat_map` reads its inner iterator one time for each
call, at the same time, up to a window of max(1, the values that the inner
iterator gave), and reads its source again only after the end of the inner
iterator, as the champion of the proposal specifies.

The concurrency argument of the TC39 proposal "concurrency control" (a governor,
or an integer for a `CountingGovernor` of that capacity) lets `to_array`,
`for_each`, `some`, `every`, `find`, and `reduce` read many values at the same
time, with the same result.

`limit/2` gives an iterator that reads its source only with a token of a
governor. `return/1` comes after the calls of `next/1` before it.

## Read ahead

`buffered(iterator, limit, prepopulate \\ false)` reads ahead for you: a loop
that takes one value at a time then gets the concurrency of the helpers before
it. `limit` is a governor or an integer. The iterator starts its reads at the
first `next/1` (or at once with `prepopulate`), and keeps `limit` reads ahead. A
promise of `next/1` that is not settled counts towards the buffer, thus the loop
below runs the mapper for 5 values at the same time, not 6.

```elixir
use Web

1..100
|> AsyncIterator.from()
|> AsyncIterator.map(fn id -> fetch("https://example.com/items/#{id}") end)
|> AsyncIterator.buffered(5)
|> Enum.each(fn response -> IO.puts(response.status) end)

# Two calls of next at the same time read the inner list at the same time.
iterator = AsyncIterator.flat_map(AsyncIterator.from([1, 2]), &[&1, &1 * 10])
[first, second] = [AsyncIterator.next(iterator), AsyncIterator.next(iterator)]
{await(first), await(second)}
# => {%{value: 1, done: false}, %{value: 10, done: false}}
```
