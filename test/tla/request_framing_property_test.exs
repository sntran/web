defmodule Web.TLA.RequestFramingPropertyTest do
  # Checks `tla/RequestFraming.tla` on the real requests of `Web.fetch/2`:
  # a body from a stream, with the chunked framing or a `Content-Length` of
  # the caller, on a pool of one connection of HTTP/1.1.
  #
  # Each run sends random requests. A request without a body (a probe) comes
  # after each one: the server tells the connection of the probe, thus the
  # test knows if the request before it gave its connection back to the
  # pool. The specification does the same steps, and the outcome of each
  # request and the use of its connection must be an outcome that the
  # specification permits. The server must never read a part of a body as a
  # request.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Web, only: [await: 1, fetch: 2]

  alias Web.Dispatcher.HTTP.Pool
  alias Web.Test.RequestServer
  alias Web.Test.SpecModel

  @moduletag capture_log: true

  # The constants of `tla/RequestFraming.cfg`, and the requests of a run:
  # one probe at the start, and a request and a probe for each request.
  @max_length 2
  @piece 2
  @model {"Requests = 3", "Requests = 7"}

  defp request do
    gen all(
          framed <- member_of(["length", "chunked"]),
          declared <- if(framed == "length", do: integer(0..@max_length), else: constant(0)),
          pieces <- list_of(integer(1..@piece), max_length: 3),
          Enum.sum(pieces) <= @max_length + 1,
          close? <- boolean()
        ) do
      %{framed: framed, declared: declared, pieces: pieces, close?: close?}
    end
  end

  property "each request ends as the specification permits, and the pool stays in sync" do
    check all(requests <- list_of(request(), min_length: 1, max_length: 3), max_runs: 40) do
      # The pool has no idle time: the probes tell if a request gave its
      # connection back, and a slow run must not see a new connection.
      port = RequestServer.start()
      {:ok, pool} = Pool.start_link({:http, "127.0.0.1", port}, 1, :infinity)
      base = "http://127.0.0.1:#{port}"

      model = SpecModel.start("RequestFraming", @model)
      {model, connection} = probe(model, base, port, 0)

      requests
      |> Enum.with_index(1)
      |> Enum.reduce({model, connection}, fn {request, index}, {model, connection} ->
        outcome = send_request(base, request, index)
        {next, next_connection} = probe_after(base, port, index)
        reused? = next_connection == connection

        model =
          model
          |> SpecModel.step!("Start", [
            request.framed,
            request.declared,
            Enum.sum(request.pieces),
            request.close?
          ])
          |> follow(request, {outcome, reused?})

        {probe_model(model, next), next_connection}
      end)

      GenServer.stop(pool)
      check_server_requests(requests, port)
    end
  end

  # A request with a body from a stream. The outcome is `:done` for a
  # response with its full body, and `:failed` for a network error of the
  # count of the body. A request that does not end (the server waits for
  # more bytes of the body) gets the abort of its signal: the outcome is
  # then not an outcome of the specification.
  defp send_request(base, request, index) do
    fields =
      if request.framed == "length", do: [{"content-length", "#{request.declared}"}], else: []

    fields = if request.close?, do: [{"connection", "close"} | fields], else: fields
    pieces = Enum.map(request.pieces, &String.duplicate("a", &1))

    promise =
      fetch(base <> "/r#{index}",
        method: "POST",
        headers: fields,
        body: Web.ReadableStream.from(Stream.map(pieces, & &1)),
        duplex: "half",
        signal: Web.AbortSignal.timeout(10_000)
      )

    with {:fulfilled, response} <- Web.Promise.wait(promise),
         {:fulfilled, "/r" <> _rest} <- Web.Promise.wait(Web.Response.text(response)) do
      :done
    else
      {:rejected, %Web.TypeError{cause: :content_length_mismatch}} -> :failed
      other -> {:no_end, other}
    end
  end

  # A request with no body. The server tells the number of its connection.
  # A run that fails stops before its last check: the messages of its
  # server stay. Thus each match has the port of the server of the run.
  defp probe_after(base, port, index) do
    promise = fetch(base <> "/p#{index}", signal: Web.AbortSignal.timeout(10_000))
    assert await(Web.Response.text(await(promise))) == "/p#{index}"
    target = "/p#{index}"
    assert_receive {:request, connection, %{target: ^target, port: ^port}}, 5_000
    {index, connection}
  end

  defp probe(model, base, port, index) do
    {^index, connection} = probe_after(base, port, index)
    {probe_model(model, index), connection}
  end

  # A probe has no body, and gives its connection back to the pool.
  defp probe_model(model, _index) do
    model
    |> SpecModel.step!("Start", ["length", 0, 0, false])
    |> follow(%{pieces: []}, {:done, true})
  end

  # The specification goes from the start of a request to its end, along a
  # path that gives the outcome of the real request. The server can answer
  # before the end of the stream, thus a request has more than one path.
  defp follow(_model, request, {{:no_end, result}, _reused?}),
    do: flunk("the request #{inspect(request)} did not end: #{inspect(result)}")

  defp follow(model, request, {outcome, reused?}) do
    ends = ends(model, request.pieces)

    match =
      Enum.find(ends, fn model ->
        SpecModel.get(model, "phase") == Atom.to_string(outcome) and
          SpecModel.get(model, "conn") == "pooled" == reused?
      end)

    assert match,
           "the specification does not permit #{inspect({outcome, reused?})} for " <>
             "#{inspect(request)}: it permits " <>
             inspect(Enum.map(ends, &{SpecModel.get(&1, "phase"), SpecModel.get(&1, "conn")}))

    match
  end

  defp ends(model, pieces) do
    phase = SpecModel.get(model, "phase")

    answered =
      if SpecModel.enabled?(model, "Respond"), do: [SpecModel.step!(model, "Respond")], else: []

    cond do
      phase in ["done", "failed"] ->
        [model]

      phase == "sending" and pieces != [] ->
        answered ++ ends(SpecModel.step!(model, "Give", [hd(pieces)]), tl(pieces))

      phase == "sending" ->
        answered ++ ends(SpecModel.step!(model, "End"), [])

      true ->
        answered
    end
  end

  # The server read each request with its own framing: the method and the
  # target of a request of the test, and, for a `Content-Length`, a body of
  # that length. A part of a body is never a request. The requests of the
  # server of an earlier run are not checked again.
  defp check_server_requests(requests, port) do
    receive do
      {:request, _connection, %{port: ^port, line: line} = server_request} ->
        case String.split(line, " ") do
          ["GET", "/p" <> _index, "HTTP/1.1"] ->
            :ok

          ["POST", "/r" <> index, "HTTP/1.1"] ->
            request = Enum.at(requests, String.to_integer(index) - 1)
            check_body(request, server_request)
        end

        check_server_requests(requests, port)

      {:request, _connection, _earlier_run} ->
        check_server_requests(requests, port)

      {:accepted, _connection} ->
        check_server_requests(requests, port)

      {:closed, _connection} ->
        check_server_requests(requests, port)
    after
      0 -> :ok
    end
  end

  defp check_body(%{framed: "length", declared: declared}, server_request) do
    assert for({"content-length", value} <- server_request.fields, do: value) == ["#{declared}"]
    refute List.keymember?(server_request.fields, "transfer-encoding", 0)
    assert server_request.body == String.duplicate("a", declared)
  end

  defp check_body(%{framed: "chunked", pieces: pieces}, server_request) do
    refute List.keymember?(server_request.fields, "content-length", 0)
    assert server_request.body == String.duplicate("a", Enum.sum(pieces))
  end
end
