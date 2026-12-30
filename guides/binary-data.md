# Binary data

A `Web.ArrayBuffer` holds bytes, and a `Web.Uint8Array` is a view of them.
`Uint8Array` has the base64 and the hex of ECMAScript 2026, and an `ArrayBuffer`
can be resizable, as in ECMAScript 2024. A view of a resizable buffer with no
length tracks the length of the buffer. All the copies of a buffer on the node
see its last resize. `btoa/1` and `atob/1` of the HTML Standard encode and
decode base64 for a string of Latin-1 characters. `Uint8Array.new/3` takes a
buffer, a length, a view, or an enumerable of numbers, as the constructor of
ECMAScript.

```elixir
use Web

bytes = Uint8Array.new([72, 105])
to_string(bytes)
# => "Hi"

bytes = Uint8Array.from_base64("SGVsbG8=")
Uint8Array.to_hex(bytes)
# => "48656c6c6f"
Uint8Array.to_base64(bytes, alphabet: "base64url", omit_padding: true)
# => "SGVsbG8"

buffer = ArrayBuffer.new(4, max_byte_length: 16)
view = Uint8Array.new(buffer)
ArrayBuffer.resize(buffer, 8)
Uint8Array.length(view)
# => 8
```

## The largest length

A length argument makes zero bytes, and the VM allocates them at once:
`ArrayBuffer.new/1` and `new/2` with a length, `resize/2`, and `transfer/2` and
`transfer_to_fixed_length/2` with a new length. A failed allocation stops the
node, thus the library has a largest length. A larger length raises
`Web.RangeError`, as ECMAScript specifies for an allocation that is not
possible, and the buffer does not change. A buffer from a binary, and the
maximum length of a resizable buffer, have no such limit.

| Setting | Default | Effect |
| --- | --- | --- |
| `config :web, max_array_buffer_length: bytes` | 4294967296 (4 GiB) | The largest length that a length argument of `Web.ArrayBuffer` can allocate. An integer from 0 to 2^53 - 1: 2^53 - 1 gives no limit but the limit of ToIndex. |
