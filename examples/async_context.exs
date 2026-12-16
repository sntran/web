# `Web.AsyncContext`: the value of a variable and the logger metadata go
# with the work into the processes of promises and streams.
#
# The script needs no network.
#
# Usage: mix run examples/async_context.exs

use Web

alias Web.TransformStreamDefaultController

require Logger

user = AsyncContext.Variable.new(name: "user")

# Gives the process, the value of the variable, and the logger metadata
# `request_id` of the process that calls the function.
context = fn ->
  "#{inspect(self())} user=#{inspect(AsyncContext.Variable.get(user))} " <>
    "request_id=#{inspect(Logger.metadata()[:request_id])}"
end

# `later` is a function that runs in the context of the block of `run/4`.
later =
  AsyncContext.Variable.run(user, "ada", fn ->
    Logger.metadata(request_id: "req-42")
    IO.puts("caller:    #{context.()}")

    # 1. The callback of `then/3` runs in the process of the promise. It
    #    gets the context of the caller of `then/3`.
    promise = Promise.then(Promise.resolve(:ok), fn :ok -> context.() end)
    IO.puts("promise:   #{await(promise)}")

    # 2. The functions of an underlying source run in a process of the
    #    stream. They get the context of the process that made the stream.
    stream =
      ReadableStream.new(%{
        pull: fn controller ->
          ReadableStreamDefaultController.enqueue(controller, context.())
          ReadableStreamDefaultController.close(controller)
        end
      })

    IO.puts("stream:    #{Enum.join(stream)}")

    # 3. The same for the transform of a transform stream.
    transform =
      TransformStream.new(%{
        transform: fn chunk, controller ->
          TransformStreamDefaultController.enqueue(controller, "#{chunk} #{context.()}")
        end
      })

    readable = ["chunk"] |> ReadableStream.from() |> ReadableStream.pipe_through(transform)
    IO.puts("transform: #{Enum.join(readable)}")

    # 4. `Snapshot.wrap/1` keeps the context now, for a function that runs
    #    later.
    AsyncContext.Snapshot.wrap(context)
  end)

# After `run/4`, the variable has no value. The logger metadata stays in
# the process until a different call changes it.
Logger.reset_metadata()
IO.puts("after run: #{context.()}")

# The wrapped function runs in a new process, with the context that
# `Snapshot.wrap/1` kept.
IO.puts("snapshot:  #{Task.await(Task.async(later))}")
