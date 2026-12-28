defmodule Web.Internal.ContentDecoder do
  @moduledoc false

  # Decodes the content codings of a response body, as the step "handle
  # content codings" of the Fetch Standard.
  #
  # The decoder works on one chunk at a time, and it never has the full body
  # in memory. The caller gives each chunk of the body with `push/2`, and
  # takes the output with `pull/1`, one piece at a time: a piece has
  # approximately `@piece_size` bytes. Thus a small compressed chunk that
  # expands to many bytes does not become one large binary, and the caller
  # takes the next piece only when it has space for it: the backpressure.
  #
  # The codings are `gzip`, `x-gzip`, `deflate`, `br`, and `zstd`. Erlang/OTP
  # 28 and later have the module `:zstd`. The decoder of `br` is
  # `Web.Internal.Brotli.Decoder`, in Elixir, or the decoder of the Hex
  # package `brotli`: see "The setting `:brotli`" below. A body with a
  # coding that the decoder does not know is not decoded, as the Fetch
  # Standard specifies.
  #
  # Data that is not valid, and data that ends before the end of its
  # compressed form, raise `Web.Internal.ContentDecoder.Error`. The pieces
  # before the error come first: a pull that finds an error after a part of
  # a piece gives that part, and the next pull raises.
  #
  # ## The limits
  #
  #   * A response with more than `Web.Application.max_content_codings/0`
  #     codings (5 by default, as curl) is a network error: see `new/1`.
  #     Each coding has a decoder, and each decoder takes memory.
  #   * The window of `zstd` is 8 MiB at most, as RFC 9659 (section 3)
  #     specifies for HTTP. A frame with a larger window is not valid. A
  #     `Web.DecompressionStream` is not HTTP: its limit is 128 MiB, the
  #     default of the library of zstd and of its program.
  #   * The sum of the windows of the `br` codings of a response is
  #     `Web.Application.max_brotli_windows/0` at most (32 MiB by default).
  #     The window of one brotli stream is 16 MiB at most (RFC 7932), thus
  #     each stacked coding can add 16 MiB to the memory of the decoder.
  #     See `add_input/3`.
  #   * One pull does a limited quantity of work, whatever the number of
  #     stages: see "The work of a pull". Thus the caller can answer its
  #     other messages, for example an abort, between two pulls.

  import Bitwise

  alias Web.Internal.Brotli.Decoder, as: Brotli

  # The module of the Hex package `brotli` is not a dependency of the
  # library: see `brotli_setting/0`.
  @compile {:no_warn_undefined, :brotli_nif}

  defmodule Error do
    @moduledoc false
    # The reason is `:invalid` for data that is not valid, `:incomplete`
    # for data that ends before the end of its compressed form, and
    # `{:max_brotli_windows, limit}` for brotli windows larger than the
    # setting.
    defexception [:message, :coding, :reason]
  end

  @piece_size 65_536

  # A step of a stage takes this many bytes of input at most: see
  # `next_input/1`.
  @slice 16_384

  # The work of one pull: see "The work of a pull".
  @budget 262_144

  # The steps of the brotli decoder in one step of a stage: see "The work
  # of a pull".
  @steps 16_384

  # The window of zstd in HTTP, RFC 9659: 2^23 bytes (8 MiB), and the limit
  # of the library of zstd: 2^27 bytes (128 MiB).
  @zstd_http_window_log_max 23
  @zstd_window_log_max 27

  @codings ["gzip", "x-gzip", "deflate", "br", "zstd"]

  @zstd_magic 0xFD2FB528
  @skippable_magic 0x184D2A50..0x184D2A5F

  @doc """
  The value of the request header `accept-encoding`. The setting `brotli:
  :not_requested` removes `br`.
  """
  @spec accept_encoding() :: String.t()
  def accept_encoding do
    case brotli_setting() do
      :not_requested -> "gzip, deflate, zstd"
      _decoder -> "gzip, deflate, br, zstd"
    end
  end

  # ---------------------------------------------------------------------------
  # The setting `:brotli`
  #
  # The Fetch Standard and the Compression Standard do not specify how fast
  # the decoder is. The decoder of `br` in Elixir is slower than the C
  # library of brotli. Thus the application selects:
  #
  #   * `:elixir` (the default): the decoder in Elixir. A request accepts
  #     `br`.
  #   * `:native`: the decoder of the C library, in the Hex package `brotli`
  #     (the module `:brotli_nif`). The application adds the package to its
  #     dependencies: the library does not depend on it. A request accepts
  #     `br`.
  #   * `:not_requested`: the decoder in Elixir, and a request does not
  #     accept `br`. A server that sends `br` all the same gets the decoder
  #     in Elixir.
  #
  # The format `"brotli"` of `Web.DecompressionStream` uses the same
  # decoder as `br`.
  # ---------------------------------------------------------------------------

  @brotli_settings [:elixir, :native, :not_requested]

  defp brotli_setting do
    case Application.get_env(:web, :brotli, :elixir) do
      :native ->
        if Code.ensure_loaded?(:brotli_nif) and
             function_exported?(:brotli_nif, :decoder_decompress_stream, 2) do
          :native
        else
          raise ArgumentError,
                "The setting brotli: :native of :web needs the Hex package brotli: " <>
                  "add {:brotli, \"~> 0.3\"} to the dependencies of the application"
        end

      setting when setting in @brotli_settings ->
        setting

      setting ->
        raise ArgumentError,
              "The setting :brotli of :web must be :elixir, :native, or :not_requested, " <>
                "got: #{inspect(setting)}"
    end
  end

  @doc """
  Makes the decoder for the headers of a response. Returns `nil` when the
  body needs no decoding, or has a coding that the decoder does not know.

  Returns `{:error, :too_many_content_codings}` when the headers have more
  codings than the setting `max_content_codings`, also codings that the
  decoder does not know. Each coding has a decoder, and each decoder takes
  memory: curl has the same limit (CVE-2023-23916). The parse stops at the
  first coding after the limit, thus its time is linear in the size of the
  headers.
  """
  @spec new([{String.t(), String.t()}]) :: [map()] | nil | {:error, :too_many_content_codings}
  def new(headers) do
    case codings(headers, Web.Application.max_content_codings()) do
      :too_many -> {:error, :too_many_content_codings}
      [] -> nil
      codings -> if Enum.all?(codings, &(&1 in @codings)), do: stages(codings)
    end
  end

  # The codings of all the fields `Content-Encoding`, in their sequence,
  # with no empty item and no `identity`. Returns `:too_many` at the first
  # coding after `limit`.
  defp codings(headers, limit) do
    result =
      Enum.reduce_while(headers, {[], 0}, fn {name, value}, acc ->
        if content_encoding?(name),
          do: add_codings(value, acc, limit),
          else: {:cont, acc}
      end)

    case result do
      :too_many -> :too_many
      {codings, _count} -> :lists.reverse(codings)
    end
  end

  # One item of the list at a time: `:binary.split/2` stops at the first
  # comma, thus each byte of the value is read one time.
  defp add_codings(value, {codings, count}, limit) do
    {item, rest} =
      case :binary.split(value, ",") do
        [item, rest] -> {item, rest}
        [item] -> {item, nil}
      end

    acc =
      case item |> String.trim() |> String.downcase(:ascii) do
        coding when coding in ["", "identity"] -> {codings, count}
        coding -> {[coding | codings], count + 1}
      end

    cond do
      elem(acc, 1) > limit -> {:halt, :too_many}
      rest == nil -> {:cont, acc}
      true -> add_codings(rest, acc, limit)
    end
  end

  # The HTTP client gives the names in lower case. A name in a different
  # case is converted only when it has the length of `content-encoding`.
  defp content_encoding?("content-encoding"), do: true

  defp content_encoding?(name) when byte_size(name) == 16,
    do: String.downcase(name, :ascii) == "content-encoding"

  defp content_encoding?(_name), do: false

  # The codings are in the sequence in which the server applied them. The
  # decoder removes the last one first.
  defp stages(codings) do
    limit = Web.Application.max_brotli_windows()

    codings
    |> Enum.reverse()
    |> Enum.map(fn
      "br" -> brotli_stage("br", false, limit)
      coding -> stage(coding)
    end)
  end

  @doc """
  Makes the decoder of a format of the Compression Standard, for
  `Web.DecompressionStream`: `"brotli"`, `"gzip"`, `"deflate"` (the zlib
  format only), `"deflate-raw"`, or `"zstd"`. The decoder is strict, as the
  Standard specifies: data after the end of the compressed data, and an
  empty input, raise. Zstandard data is one or more frames (RFC 8878, section
  3): thus a frame after a frame is not data after the end.
  """
  @spec format(String.t()) :: [map()]
  def format("brotli"), do: [brotli_stage("brotli", true, :infinity)]
  def format("gzip"), do: [zlib_stage("gzip", 31, true)]
  def format("deflate"), do: [zlib_stage("deflate", 15, true)]
  def format("deflate-raw"), do: [zlib_stage("deflate-raw", -15, true)]
  def format("zstd"), do: [zstd_stage(@zstd_window_log_max, true)]

  # Each stage has the queue of its input, and `ended?` when its input has
  # no more chunks.
  defp stage(coding) when coding in ["gzip", "x-gzip"], do: zlib_stage(coding, 31)

  # The zlib format, or raw deflate data: see `detect_deflate/1`.
  defp stage("deflate") do
    %{coding: "deflate", kind: :deflate, buffer: <<>>, input: :queue.new(), ended?: false}
  end

  defp stage("zstd"), do: zstd_stage(@zstd_http_window_log_max, false)

  # The context refuses a frame with a window larger than the limit: the
  # stream raises, and the stage gives "not valid". The parameter
  # `windowLogMax` is in the module `:zstd` of Erlang/OTP 28 and 29.
  defp zstd_stage(window_log_max, strict?) do
    {:ok, context} = :zstd.context(:decompress, %{windowLogMax: window_log_max})

    %{
      coding: "zstd",
      kind: :zstd,
      context: context,
      strict?: strict?,
      fed?: false,
      frame: {:magic, <<>>},
      remaining: <<>>,
      input: :queue.new(),
      ended?: false,
      done?: false
    }
  end

  # A strict stage refuses data after the end of the compressed data, and an
  # empty input. An HTTP body has no such rule. The window of the stage
  # comes from its first byte, and `limit` is the largest sum of the windows
  # of the stage and the brotli stages before it: see `add_input/3`.
  defp brotli_stage(coding, strict?, limit) do
    stage = %{
      coding: coding,
      kind: :brotli,
      decoder: nil,
      strict?: strict?,
      fed?: false,
      input: :queue.new(),
      ended?: false,
      done?: false,
      window: nil,
      limit: limit,
      # The work that the next piece counts: see `owe/2`, and
      # `pull_native/1`.
      debt: 0
    }

    case brotli_setting() do
      :native ->
        Map.merge(stage, %{
          kind: :native_brotli,
          decoder: :brotli_nif.decoder_create(),
          rest: <<>>,
          resume?: false,
          output: <<>>,
          finished?: false
        })

      _elixir ->
        %{stage | decoder: Brotli.new()}
    end
  end

  defp zlib_stage(coding, window_bits, strict? \\ false) do
    zlib = :zlib.open()
    :ok = :zlib.inflateInit(zlib, window_bits, if(strict?, do: :error, else: :cut))

    %{
      coding: coding,
      kind: :zlib,
      zlib: zlib,
      strict?: strict?,
      fed?: false,
      continuing?: false,
      input: :queue.new(),
      ended?: false,
      done?: false
    }
  end

  @doc """
  Gives a chunk of the body to the decoder. A chunk that the decoder
  refuses at once gives a decoder whose next pull raises.
  """
  @spec push([map()], binary()) :: [map()]
  def push([%{kind: :failed}] = failed, _data), do: failed

  def push([first | rest] = stages, data) do
    [add_input(first, data, 0) | rest]
  rescue
    error in Error -> [%{kind: :failed, error: error, stages: stages}]
  end

  @doc """
  Closes the zlib handles of a decoder that stops before its end. A handle
  that closed at the end of its data is not closed again.
  """
  @spec close([map()]) :: :ok
  def close([%{kind: :failed, stages: stages}]), do: close(stages)

  def close(stages) do
    for %{kind: :zlib, zlib: zlib} <- stages do
      try do
        :zlib.close(zlib)
      rescue
        ErlangError -> :ok
      end
    end

    :ok
  end

  @doc "The body has no more chunks."
  @spec finish([map()]) :: [map()]
  def finish([%{kind: :failed}] = failed), do: failed
  def finish([first | rest]), do: [%{first | ended?: true} | rest]

  @doc "The units of work of one pull: see `pull/2`."
  @spec budget() :: pos_integer()
  def budget, do: @budget

  @doc """
  Takes the next piece of the output. Returns `{:more, stages}` when the
  decoder needs the next chunk of the body, and `{:done, stages}` after the
  last piece of a body that ended. Returns `{:yield, stages}` when the
  pull did its quantity of work and has no output yet: the caller pulls
  again later. Raises when the data is not valid or not complete.
  """
  @spec pull([map()]) ::
          {:piece, binary(), [map()]} | {:more, [map()]} | {:done, [map()]} | {:yield, [map()]}
  def pull(stages) do
    case pull(stages, @budget) do
      {:piece, piece, stages, _left} -> {:piece, piece, stages}
      other -> other
    end
  end

  @doc """
  The same as `pull/1`, with `budget` units of work. A piece comes with the
  units that the pull did not use: a caller that pulls again in the same
  turn gives them to the next pull. Thus the pulls of one turn do the work
  of one budget, also when each pull gives a small piece. The value is
  zero or negative when the budget is spent.
  """
  @spec pull([map()], integer()) ::
          {:piece, binary(), [map()], integer()}
          | {:more, [map()]}
          | {:done, [map()]}
          | {:yield, [map()]}
  def pull([%{kind: :failed, error: error}], _budget), do: raise(error)

  def pull(stages, budget) do
    case collect(:lists.reverse(stages), [], 0, budget) do
      {:piece, piece, reversed, left} -> {:piece, piece, :lists.reverse(reversed), left}
      {status, reversed} -> {status, :lists.reverse(reversed)}
    end
  end

  # ---------------------------------------------------------------------------
  # The work of a pull
  #
  # Each stage makes output only when the stage after it, or the caller,
  # takes it. A stage can take much input and give no output: for example
  # zlib drops the data after the end of a gzip member, brotli skips a
  # metadata block, and zstd skips a skippable frame. A small body with
  # two codings can thus make the first stage decode many MiB that the
  # second stage drops.
  #
  # Thus a pull has a budget of `@budget` units of work. A step of a stage
  # takes `@slice` bytes of input at most, and costs `@slice` units and the
  # bytes of its output. A step of the brotli decoder in Elixir also has a
  # budget of `@steps` steps of the decoder, and costs the steps that it
  # did: the work of a header of a meta-block does not depend on the size
  # of its input. See "The budget of steps" in
  # `Web.Internal.Brotli.Decoder`. A step of the C decoder of brotli also
  # costs the output of its call, which can be much larger than its piece:
  # see `pull_native/1`. When the budget is spent, the pull
  # returns the output that it has, or `{:yield, stages}`. The work and the
  # memory of one pull thus have a limit, whatever the number of stages and
  # whatever the data. The stages are in the reverse sequence here: the
  # last stage, which gives the output, comes first.
  # ---------------------------------------------------------------------------

  # The output of a stage comes in small parts: zlib gives 16 KiB at most.
  # The pieces have `@piece_size` bytes when the data has them.
  defp collect(stages, acc, size, budget) when size >= @piece_size do
    {:piece, IO.iodata_to_binary(acc), stages, budget}
  end

  defp collect(stages, _acc, 0, budget) when budget <= 0, do: {:yield, stages}

  defp collect(stages, acc, _size, budget) when budget <= 0,
    do: {:piece, IO.iodata_to_binary(acc), stages, budget}

  # The Compression Standard enqueues the output of a chunk before the error
  # for data after the end. Thus an error after a part of a piece gives the
  # part, and the decoder keeps the error for the next pull.
  defp collect(stages, acc, size, budget) do
    case step(stages) do
      {:piece, piece, cost, stages} ->
        collect(stages, [acc | piece], size + byte_size(piece), budget - cost)

      {:work, cost, stages} ->
        collect(stages, acc, size, budget - cost)

      {status, stages} when size == 0 ->
        {status, stages}

      {_status, stages} ->
        {:piece, IO.iodata_to_binary(acc), stages, budget}
    end
  rescue
    error in Error ->
      if size == 0 do
        reraise(error, __STACKTRACE__)
      else
        failed = [%{kind: :failed, error: error, stages: stages}]
        {:piece, IO.iodata_to_binary(acc), failed, budget}
      end
  end

  # A stage takes its input in a queue. `windows` is the sum of the windows
  # of the brotli stages before it.
  #
  # The first byte of a brotli stream gives the size of its window (RFC
  # 7932, section 9.1), and the decoder keeps up to that size of its
  # output. Thus stacked `br` codings can make a small body keep 16 MiB for
  # each coding. A brotli stage checks the sum of the windows when it takes
  # its first byte, before it decodes. The stages before it took their
  # first bytes earlier: they gave the data of this stage.
  defp add_input(stage, <<>>, _windows), do: stage

  defp add_input(%{window: nil} = stage, <<first, _rest::binary>> = data, windows) do
    window = window_size(<<first>>)

    if windows + window > stage.limit do
      raise Error,
        message:
          "The windows of the br codings are larger than the setting " <>
            "max_brotli_windows (#{stage.limit} bytes).",
        coding: stage.coding,
        reason: {:max_brotli_windows, stage.limit}
    end

    add_input(%{stage | window: window}, data, windows)
  end

  defp add_input(stage, data, _windows), do: %{stage | input: :queue.in(data, stage.input)}

  defp windows(stages) do
    Enum.reduce(stages, 0, fn
      %{window: window}, sum -> sum + window
      _stage, sum -> sum
    end)
  end

  # The bits of the first byte, from the low bit up: see RFC 7932, section
  # 9.1. The size is the window bits (WBITS) of the stream. The large window
  # of RFC 9841 (the bits 0010001) is not RFC 7932: the decoder refuses it,
  # and its size is 0 here.
  defp window_size(<<_rest::7, 0::1>>), do: (1 <<< 16) - 16
  defp window_size(<<_rest::4, n::3, 1::1>>) when n > 0, do: (1 <<< (17 + n)) - 16
  defp window_size(<<_rest::1, 0::3, 0::3, 1::1>>), do: (1 <<< 17) - 16
  defp window_size(<<_rest::1, 1::3, 0::3, 1::1>>), do: 0
  defp window_size(<<_rest::1, m::3, 0::3, 1::1>>), do: (1 <<< (8 + m)) - 16

  # One step of the chain: one step of the last stage. A last stage that
  # needs input gets one piece of the stage before it, from one step of
  # that stage, and then the step ends. Thus each stage does one step at
  # most. A step that gives no output for the caller is `{:work, cost,
  # stages}`. A stage that did other work gives its units with the piece.
  defp step([last | before]) do
    case pull_stage(last) do
      {:piece, piece, last} -> {:piece, piece, cost(piece), [last | before]}
      {:piece, piece, work, last} -> {:piece, piece, cost(piece) + work, [last | before]}
      {:drop, last} -> {:more, drop(last, before)}
      {:more, last} when before != [] -> feed(last, step(before))
      {status, last} -> {status, [last | before]}
    end
  end

  # A stage that ended drops the data after its end: the stages before it
  # do not decode that data. They stop, and the stage takes the chunks of
  # the body. Thus a body whose later coding ended does not decode the rest
  # of its earlier codings. The stage gets the end of the body from the
  # first stage.
  defp drop(last, []), do: [last]

  defp drop(last, before) do
    close(before)
    [%{last | ended?: List.last(before).ended?}]
  end

  defp feed(last, {:piece, piece, cost, before}),
    do: {:work, cost, [add_input(last, piece, windows(before)) | before]}

  defp feed(last, {:work, cost, before}), do: {:work, cost, [last | before]}
  defp feed(last, {:more, before}), do: {:more, [last | before]}
  defp feed(last, {:done, before}), do: {:work, @slice, [%{last | ended?: true} | before]}

  defp cost(piece), do: @slice + byte_size(piece)

  # The next input of a stage: `@slice` bytes at most. The rest of a larger
  # chunk stays first in the queue.
  defp next_input(stage) do
    case :queue.out(stage.input) do
      {{:value, data}, input} when byte_size(data) > @slice ->
        rest = binary_part(data, @slice, byte_size(data) - @slice)
        {:ok, binary_part(data, 0, @slice), %{stage | input: :queue.in_r(rest, input)}}

      {{:value, data}, input} ->
        {:ok, data, %{stage | input: input}}

      {:empty, _input} ->
        :empty
    end
  end

  # zlib keeps the input that it did not use: a stage that continues gets
  # more output with no new input.
  defp pull_stage(%{kind: :zlib, continuing?: true} = stage) do
    inflated(stage, safe_inflate(stage, stage.zlib, []))
  end

  defp pull_stage(%{kind: :zlib, done?: true} = stage), do: {:done, stage}

  defp pull_stage(%{kind: :zlib} = stage) do
    case next_input(stage) do
      {:ok, data, stage} ->
        stage = %{stage | fed?: true}
        inflated(stage, safe_inflate(stage, stage.zlib, data))

      :empty when stage.ended? ->
        close_zlib(stage)
        {:done, %{stage | done?: true}}

      :empty ->
        {:more, stage}
    end
  end

  # The first two bytes tell the format of the deflate data.
  defp pull_stage(%{kind: :deflate} = stage) do
    case :queue.out(stage.input) do
      {{:value, data}, input} ->
        buffer = stage.buffer <> data

        case detect_deflate(buffer) do
          :more ->
            pull_stage(%{stage | buffer: buffer, input: input})

          window_bits ->
            zlib = zlib_stage("deflate", window_bits)
            pull_stage(%{zlib | input: :queue.in_r(buffer, input), ended?: stage.ended?})
        end

      {:empty, _input} when stage.ended? and stage.buffer == <<>> ->
        {:done, stage}

      {:empty, _input} when stage.ended? ->
        not_complete!(stage)

      {:empty, _input} ->
        {:more, stage}
    end
  end

  defp pull_stage(%{kind: :brotli, done?: true} = stage), do: {:done, stage}

  defp pull_stage(%{kind: :brotli} = stage), do: brotli_run(stage, true, @steps)

  defp pull_stage(%{kind: :native_brotli} = stage), do: pull_native(stage)

  defp pull_stage(%{kind: :zstd, done?: true} = stage), do: {:done, stage}

  defp pull_stage(%{kind: :zstd, remaining: <<>>} = stage) do
    case next_input(stage) do
      {:ok, data, stage} ->
        decompress(%{stage | frame: track(stage.frame, data), fed?: true}, data)

      # The data must end at the end of a frame. A stage that got no data is
      # an empty body. A strict stage needs data.
      :empty
      when stage.ended? and stage.frame == {:magic, <<>>} and (stage.fed? or not stage.strict?) ->
        {:done, out} = :zstd.finish(stage.context, <<>>)
        {:piece, IO.iodata_to_binary(out), %{stage | done?: true}}

      :empty when stage.ended? ->
        not_complete!(stage)

      :empty ->
        {:more, stage}
    end
  end

  defp pull_stage(%{kind: :zstd} = stage), do: decompress(stage, stage.remaining)

  # The decoder runs until it has a piece, until it needs more input, or
  # until it did `@steps` steps. A step gives it one slice of input at most
  # (`feed?`): after that slice, a decoder with no output ends the step with
  # an empty piece. The second run of a step has the steps that the first
  # run did not use.
  defp brotli_run(stage, feed?, budget) do
    case Brotli.run(stage.decoder, @piece_size, budget) do
      {:output, piece, decoder} -> brotli_piece(stage, decoder, piece)
      {:yield, decoder} -> brotli_piece(stage, decoder, <<>>)
      {:more, decoder} when feed? -> brotli_input(stage, decoder)
      {:more, decoder} -> brotli_piece(stage, decoder, <<>>)
      {:end, decoder} -> brotli_end(owe(stage, decoder))
      {:error, :invalid} -> invalid!(stage)
    end
  end

  # A piece costs the steps of the decoder, also the steps of the steps
  # before that gave no piece.
  defp brotli_piece(stage, decoder, piece) do
    %{debt: debt} = stage = owe(stage, decoder)
    {:piece, piece, debt, %{stage | debt: 0}}
  end

  defp owe(stage, decoder),
    do: %{stage | decoder: decoder, debt: stage.debt + @steps - Brotli.left(decoder)}

  # The brotli decoder takes the next chunk when it needs more input. A
  # stage that got no data is an empty body. A strict stage needs data.
  defp brotli_input(stage, decoder) do
    case next_input(stage) do
      {:ok, data, stage} ->
        decoder = Brotli.append(decoder, data)
        brotli_run(%{stage | decoder: decoder, fed?: true}, false, Brotli.left(decoder))

      :empty when stage.ended? and not stage.fed? and not stage.strict? ->
        {:done, %{stage | decoder: decoder, done?: true}}

      :empty when stage.ended? ->
        not_complete!(stage)

      :empty ->
        {:more, owe(stage, decoder)}
    end
  end

  # Data after the end of a brotli stream is an error for a strict stage. An
  # HTTP body drops it, as the zlib stages do.
  defp brotli_end(stage) do
    cond do
      stage.strict? and (Brotli.rest(stage.decoder) > 0 or not :queue.is_empty(stage.input)) ->
        invalid!(stage)

      stage.ended? ->
        {:done, %{stage | done?: true}}

      true ->
        {:drop, %{stage | input: :queue.new()}}
    end
  end

  # ---------------------------------------------------------------------------
  # The decoder of the Hex package `brotli`
  #
  # The functions of the module `:brotli_nif` (version 0.3) call the C
  # library on a dirty scheduler. `decoder_decompress_stream/2` decodes into
  # the ring buffer of the decoder. It returns `:ok` at the end of the
  # stream, `{:more_output, unused}` when the ring buffer has output, and
  # `{:more_input, unused}` when it needs more input, with the number of
  # bytes of the input that it did not use. `decoder_take_output/1` gives
  # the output of the ring buffer. Thus one call gives the size of the
  # window (16 MiB) at most, and the stage gives it in pieces of
  # `@piece_size` bytes. A call cannot stop before the ring buffer is full:
  # thus the first piece after a call also costs the output of the call,
  # and the pull ends after the piece. The function `brotli_decoder:stream/2`
  # of the package gives all the output of a chunk in one binary, with no
  # limit: the stage does not use it.
  #
  # `:ok` does not tell the bytes after the end of the stream. Thus the
  # stage holds back the last byte of its input, and gives it alone. When
  # the stream ends (`:ok`, or `decoder_is_finished/1` after the output)
  # and the stage has input that it did not give, the data has bytes after
  # the end. The C library frees the decoder when the garbage collector
  # frees its reference: a close has no work.
  # ---------------------------------------------------------------------------

  defp pull_native(%{output: output} = stage) when output != <<>> do
    # `collect/3` copies the piece: the piece does not keep the output.
    size = min(byte_size(output), @piece_size)
    rest = binary_part(output, size, byte_size(output) - size)
    {:piece, binary_part(output, 0, size), stage.debt, %{stage | output: rest, debt: 0}}
  end

  # The end of the stream, as `brotli_end/1`. A pull after the end gives
  # the end again.
  defp pull_native(%{finished?: true} = stage) do
    cond do
      stage.strict? and (stage.rest != <<>> or not :queue.is_empty(stage.input)) ->
        invalid!(stage)

      stage.ended? ->
        {:done, stage}

      true ->
        {:drop, %{stage | rest: <<>>, input: :queue.new()}}
    end
  end

  defp pull_native(%{rest: rest, resume?: resume?} = stage) when rest != <<>> or resume? do
    {part, held} =
      if byte_size(rest) > 1,
        do:
          {binary_part(rest, 0, byte_size(rest) - 1), binary_part(rest, byte_size(rest) - 1, 1)},
        else: {rest, <<>>}

    result = :brotli_nif.decoder_decompress_stream(stage.decoder, part)
    output = take_output(stage.decoder, [])
    stage = %{stage | output: output, resume?: false, debt: stage.debt + byte_size(output)}

    case result do
      :ok ->
        pull_native(%{stage | rest: held, finished?: true})

      # At the end of the stream, the C library first gives the output.
      # Then it gives `:ok` for each input: thus the stage asks it.
      {:more_output, unused} ->
        rest = binary_part(part, byte_size(part) - unused, unused) <> held
        finished? = :brotli_nif.decoder_is_finished(stage.decoder)
        pull_native(%{stage | rest: rest, resume?: not finished?, finished?: finished?})

      {:more_input, _unused} ->
        native_input(%{stage | rest: held})

      :error ->
        invalid!(stage)
    end
  end

  defp pull_native(stage) do
    case next_input(stage) do
      {:ok, data, stage} ->
        pull_native(%{stage | rest: data, fed?: true})

      :empty when stage.ended? and not stage.fed? and not stage.strict? ->
        {:done, stage}

      :empty when stage.ended? ->
        not_complete!(stage)

      :empty ->
        {:more, stage}
    end
  end

  # The C library used all the input of the step and gave no output: the
  # step ends with an empty piece. The held byte, and output, come first.
  defp native_input(%{rest: <<>>, output: <<>>} = stage), do: {:piece, <<>>, stage}
  defp native_input(stage), do: pull_native(stage)

  # The output of a ring buffer that wraps comes in two parts.
  defp take_output(decoder, acc) do
    case :brotli_nif.decoder_take_output(decoder) do
      <<>> -> IO.iodata_to_binary(acc)
      output -> take_output(decoder, [acc | output])
    end
  end

  # `deflate` in HTTP is the zlib format. Some servers send raw deflate
  # data, and browsers accept it. A zlib stream starts with two bytes: the
  # method 8 in the low bits of the first byte, and a check value.
  defp detect_deflate(data) when byte_size(data) < 2, do: :more

  defp detect_deflate(<<cmf, flg, _rest::binary>>) do
    if (cmf &&& 0x0F) == 8 and rem(cmf * 256 + flg, 31) == 0, do: 15, else: -15
  end

  defp inflated(stage, {:continue, out}),
    do: {:piece, IO.iodata_to_binary(out), %{stage | continuing?: true}}

  defp inflated(stage, {:finished, out}),
    do: {:piece, IO.iodata_to_binary(out), %{stage | continuing?: false}}

  defp safe_inflate(stage, zlib, data) do
    case :zlib.safeInflate(zlib, data) do
      {:need_dictionary, _adler, _out} -> invalid!(stage)
      result -> result
    end
  rescue
    ErlangError -> invalid!(stage)
  end

  # `:zstd` gives the input that it did not use when its output is full.
  defp decompress(stage, data) do
    case :zstd.stream(stage.context, data) do
      {:continue, remaining, out} ->
        {:piece, IO.iodata_to_binary(out), %{stage | remaining: remaining}}

      {:continue, out} ->
        {:piece, IO.iodata_to_binary(out), %{stage | remaining: <<>>}}
    end
  rescue
    ErlangError -> invalid!(stage)
  end

  # A stage that got no data is an empty body. A strict stage needs data.
  defp close_zlib(%{fed?: false, strict?: true} = stage), do: not_complete!(stage)
  defp close_zlib(%{fed?: false, zlib: zlib}), do: :zlib.close(zlib)

  defp close_zlib(%{zlib: zlib} = stage) do
    :ok = :zlib.inflateEnd(zlib)
    :zlib.close(zlib)
  rescue
    ErlangError -> not_complete!(stage)
  end

  # ---------------------------------------------------------------------------
  # The frames of zstd
  #
  # The module `:zstd` does not tell where a frame ends. Thus the decoder
  # follows the structure of the frames of RFC 8878: the header, each block,
  # and the checksum. Data that ends in a frame is not complete.
  # ---------------------------------------------------------------------------

  # A field to skip: `size` bytes, then the state `next`.
  defp track({:skip, size, next}, data), do: skip(size, data, next)
  defp track(state, <<>>), do: state

  defp track({:magic, buffer}, data) do
    case take(4, buffer, data) do
      {:more, buffer} ->
        {:magic, buffer}

      {<<@zstd_magic::32-little>>, rest} ->
        track(:descriptor, rest)

      {<<magic::32-little>>, rest} when magic in @skippable_magic ->
        track({:skip_size, <<>>}, rest)

      {_other, _rest} ->
        raise Error, message: "The data is not a zstd frame.", coding: "zstd", reason: :invalid
    end
  end

  # A skippable frame has its size after its magic number.
  defp track({:skip_size, buffer}, data) do
    case take(4, buffer, data) do
      {:more, buffer} -> {:skip_size, buffer}
      {<<size::32-little>>, rest} -> track({:skip, size, {:magic, <<>>}}, rest)
    end
  end

  # The first byte of the frame header tells the size of the other fields.
  defp track(:descriptor, <<descriptor, rest::binary>>) do
    if (descriptor &&& 0x08) != 0 do
      raise Error,
        message: "The zstd frame header is not valid.",
        coding: "zstd",
        reason: :invalid
    end

    single_segment = descriptor >>> 5 &&& 1
    checksum? = (descriptor &&& 0x04) != 0
    window = 1 - single_segment
    dictionary = elem({0, 1, 2, 4}, descriptor &&& 0x03)
    content_size = elem({single_segment, 2, 4, 8}, descriptor >>> 6)

    track({:skip, window + dictionary + content_size, {:block, <<>>, checksum?}}, rest)
  end

  defp track({:block, buffer, checksum?}, data) do
    case take(3, buffer, data) do
      {:more, buffer} ->
        {:block, buffer, checksum?}

      {<<header::24-little>>, rest} ->
        last? = (header &&& 1) == 1

        content_size =
          case header >>> 1 &&& 0x03 do
            # A block of one repeated byte has that byte only.
            1 ->
              1

            3 ->
              raise Error,
                message: "The zstd block type is not valid.",
                coding: "zstd",
                reason: :invalid

            _raw_or_compressed ->
              header >>> 3
          end

        track({:skip, content_size, after_block(last?, checksum?)}, rest)
    end
  end

  defp after_block(false, checksum?), do: {:block, <<>>, checksum?}
  defp after_block(true, true), do: {:skip, 4, {:magic, <<>>}}
  defp after_block(true, false), do: {:magic, <<>>}

  defp skip(size, data, next) when byte_size(data) >= size do
    track(next, binary_part(data, size, byte_size(data) - size))
  end

  defp skip(size, data, next), do: {:skip, size - byte_size(data), next}

  defp take(size, buffer, data) when byte_size(buffer) + byte_size(data) < size do
    {:more, buffer <> data}
  end

  defp take(size, buffer, data) do
    needed = size - byte_size(buffer)
    {buffer <> binary_part(data, 0, needed), binary_part(data, needed, byte_size(data) - needed)}
  end

  @spec invalid!(map()) :: no_return()
  defp invalid!(stage) do
    raise Error,
      message: "The #{stage.coding} data is not valid.",
      coding: stage.coding,
      reason: :invalid
  end

  @spec not_complete!(map()) :: no_return()
  defp not_complete!(stage) do
    raise Error,
      message: "The #{stage.coding} data is not complete.",
      coding: stage.coding,
      reason: :incomplete
  end
end
