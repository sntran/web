# `Web.connect/2`: an SMTP login on a TCP socket that starts TLS with
# `STARTTLS`. A line stream from `line_transform_stream.ex` reads the
# replies of the server.
#
# The script needs an SMTP server with `STARTTLS` and `AUTH LOGIN`. The
# environment variables give the server and the account:
#
#   SMTP_HOST=smtp.example.com \
#   SMTP_PORT=587 \
#   SMTP_USERNAME=user@example.com \
#   SMTP_PASSWORD=secret \
#   mix run examples/smtp_client.exs
#
# The default `SMTP_PORT` is 587. TLS verifies the certificate of the
# server with the trust store of the operating system. For a test server
# with a certificate that the system does not trust, set `SMTP_VERIFY=none`:
# it stops the verification for each TLS connection of the node, not only
# for this script.

Code.require_file("line_transform_stream.ex", __DIR__)

defmodule SMTPClient do
  use Web

  def run do
    host = env!("SMTP_HOST")
    port = String.to_integer(System.get_env("SMTP_PORT", "587"))

    # The setting `:tls_options` gives the options of `:ssl` to each new
    # TLS connection, also to `Socket.start_tls/1`. The setting is for the
    # node: it applies to each new TLS connection of each process
    # (`Web.fetch/2`, `Web.WebSocket`, and `Web.connect/2`), not only to
    # this socket. `Web.connect/2` has no option to stop the verification
    # for one connection. `verify: :verify_none` stops the verification of
    # the certificate: use it only for a test, on a node with no other TLS
    # connection.
    if System.get_env("SMTP_VERIFY") == "none" do
      Application.put_env(:web, :tls_options, verify: :verify_none)
    end

    # 1. A TCP socket that can start TLS later.
    socket = Web.connect(%{hostname: host, port: port}, secure_transport: "starttls")
    await(socket.opened)

    {reader, writer} = open(socket)
    expect(reader, "220")
    command(reader, writer, "EHLO localhost", "250")
    command(reader, writer, "STARTTLS", "220")

    # 2. Release the locks. `start_tls/1` gives the TLS socket at once, and
    #    closes the first socket. The promise `opened` fulfils after the TLS
    #    handshake.
    ReadableStreamDefaultReader.release_lock(reader)
    WritableStreamDefaultWriter.release_lock(writer)
    socket = Socket.start_tls(socket)
    await(socket.opened)

    # 3. The same SMTP session, now with TLS.
    {reader, writer} = open(socket)
    command(reader, writer, "EHLO localhost", "250")
    command(reader, writer, "AUTH LOGIN", "334")
    command(reader, writer, Base.encode64(env!("SMTP_USERNAME")), "334")
    command(reader, writer, Base.encode64(env!("SMTP_PASSWORD")), "235", "(password)")
    command(reader, writer, "QUIT", "221")

    await(Socket.close(socket))
  end

  defp env!(name), do: System.get_env(name) || raise("Set the variable #{name}.")

  # A reader of the lines of the server, and a writer of the commands.
  defp open(socket) do
    reader =
      socket.readable
      |> ReadableStream.pipe_through(TextDecoderStream.new())
      |> ReadableStream.pipe_through(LineTransformStream.new("\r\n"))
      |> ReadableStream.get_reader()

    {reader, WritableStream.get_writer(socket.writable)}
  end

  defp command(reader, writer, line, code, shown \\ nil) do
    IO.puts("C: #{shown || line}")
    await(WritableStreamDefaultWriter.write(writer, line <> "\r\n"))
    expect(reader, code)
  end

  # Reads a reply. A line "250-..." has more lines after it, and a line
  # "250 ..." is the last line of the reply.
  defp expect(reader, code) do
    case await(ReadableStreamDefaultReader.read(reader)) do
      %{done: true} ->
        raise "The server closed the connection."

      %{value: line} ->
        IO.puts("S: #{line}")

        cond do
          String.starts_with?(line, code <> "-") -> expect(reader, code)
          String.starts_with?(line, code) -> line
          true -> raise "The server replied #{inspect(line)}, not #{code}."
        end
    end
  end
end

SMTPClient.run()
