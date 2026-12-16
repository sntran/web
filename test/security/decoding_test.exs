defmodule Web.Security.DecodingTest do
  # The reproductions of the audit of the brotli decoder (FB-9).
  #
  # Each test asserts the safe behavior. A malicious server is a `:gen_tcp`
  # listener of the test.
  #
  # The tests measure the memory and the reductions of the VM, thus they do
  # not run at the same time as other tests.
  use ExUnit.Case, async: false
  use Web

  import Bitwise
  import ExUnit.CaptureLog

  alias Web.TestBrotliWriter, as: B

  # ---------------------------------------------------------------------------
  # FB-9: the brotli decoder raises KeyError
  # ---------------------------------------------------------------------------

  describe "FB-9: the brotli decoder" do
    # A meta-block with one block type for each category, and 2^24 + 7
    # commands. Each command copies a word of the dictionary that the
    # transform "omit the first 4 bytes" makes empty. Thus the meta-block
    # gives no byte, and its block count of commands gets to zero.
    @tag timeout: 60_000
    test "a stream of 2^24 empty commands errors the stream with TypeError" do
      {code, {extra, bits}} = B.distance((34 <<< 10) + 1)
      {literal, _literals} = B.simple([0], 256)
      {command, _commands} = B.simple([130], 704)
      {distance, _distances} = B.simple([code], 64)

      fields = [
        B.window(16),
        B.header(false, 1 <<< 24),
        B.one_of_each(literal, command, distance)
      ]

      # The 3 commands after the 78 bits of the header end at a byte
      # boundary. Then each 7 bytes have 4 commands.
      head = B.bytes([fields, List.duplicate({extra, bits}, 3)])
      input = head <> :binary.copy(B.bytes(List.duplicate({extra, bits}, 4)), 4_194_305)

      stream = DecompressionStream.new("brotli")
      writer = WritableStream.get_writer(stream.writable)
      write = WritableStreamDefaultWriter.write(writer, input)
      reader = ReadableStream.get_reader(stream.readable)

      # The write rejects with the error of the stream: the wait handles
      # that rejection.
      {outcome, _log} =
        with_log(fn ->
          outcome = Web.Promise.wait(ReadableStreamDefaultReader.read(reader))
          _write = Web.Promise.wait(write)
          outcome
        end)

      assert match?({:rejected, %Web.TypeError{}}, outcome),
             "The read gives #{inspect(outcome, limit: 5, printable_limit: 80)}"
    end
  end
end
