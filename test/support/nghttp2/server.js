// An HTTP/2 server on nghttp2 (the module `http2` of Node.js), for the
// interoperation tests of the HTTP client of `Web.fetch/2`: see
// `test/web/fetch_nghttp2_test.exs`.
//
// The server listens on two ports of the address 127.0.0.1. Node.js gives
// it two free ports. When the two ports are open, the server writes one
// line to its standard output:
//
//   ports <the port with no TLS> <the port with TLS>
//
//   * The port with no TLS has HTTP/2 with prior knowledge (`h2c`).
//   * The port with TLS selects the protocol with ALPN: `h2` first, then
//     `http/1.1`. A client that sends no ALPN gets HTTP/1.1. The
//     certificate is `test/support/ssl/test_server_cert.pem`: it is for
//     the host name `localhost`.
//
// The server stops when its standard input closes. Thus no server stays
// when the process that started it stops.
//
// With the argument `--connect`, the server sends
// SETTINGS_ENABLE_CONNECT_PROTOCOL with the value 1, and it takes the
// extended CONNECT of RFC 8441: see `tunnels`, and
// `test/web/tunnel_nghttp2_test.exs`.
//
// The server needs Node.js 14 or later. An earlier version can refuse a
// new stream with ENHANCE_YOUR_CALM immediately after a stream ended,
// while the client has no more streams than the server permits: see
// `/barrier`.
"use strict";

const crypto = require("crypto");
const fs = require("fs");
const http = require("http");
const http2 = require("http2");
const path = require("path");
const tls = require("tls");

const { NGHTTP2_NO_ERROR } = http2.constants;

// The largest number of streams that a client can have open at the same
// time on one connection (SETTINGS_MAX_CONCURRENT_STREAMS).
const maxConcurrentStreams = 32;

// The body of `/bytes`: the byte at the position `i` is `i % 251`. The
// number 251 is a prime: the sequence does not align with the size of a
// frame or of a window. Thus a part of the body that is lost, that comes
// two times, or that comes at a different position changes the digest.
// The server writes the body in parts of `partSize` bytes: the part at
// the position `i` starts at the byte `i % 251` of `cycle`.
const partSize = 65536;
const cycle = Buffer.alloc(partSize + 251);
for (let i = 0; i < cycle.length; i++) cycle[i] = i % 251;

// The errors of the protocol that the server found: see `/log`.
let log = [];
// The number of the requests of each parameter `id`.
const counts = new Map();

function count(url) {
  const id = url.searchParams.get("id");
  counts.set(id, (counts.get(id) ?? 0) + 1);
}

// The number of each session. A new connection has a new number.
const sessionNumbers = new WeakMap();
let sessionCount = 0;
// The groups of `/barrier`, by their name.
const barriers = new Map();
// The streams of `/open`, by their name: the end of each one, and the
// streams of `/closed` that wait for it.
const opened = new Map();

function text(stream, body) {
  stream.respond({ ":status": 200, "content-type": "text/plain" });
  stream.end(body);
}

function json(stream, value) {
  stream.respond({ ":status": 200, "content-type": "application/json" });
  stream.end(JSON.stringify(value));
}

function entry(name) {
  if (!opened.has(name)) opened.set(name, { end: undefined, waiting: [] });
  return opened.get(name);
}

// Each route gets the stream, the header fields of the request, and the
// URL of the request.
const routes = {
  // A small response. The response to HEAD has the same header fields, and
  // no body.
  "/small"(stream, fields) {
    const head = { ":status": 200, "content-type": "text/plain", "content-length": "2" };

    if (fields[":method"] === "HEAD") {
      stream.respond(head, { endStream: true });
    } else {
      stream.respond(head);
      stream.end("ok");
    }
  },

  // The protocol of the connection, as the server sees it: `h2c` or `h2`.
  "/protocol"(stream) {
    text(stream, stream.session.alpnProtocol);
  },

  // The number of the session of the request.
  "/session"(stream) {
    text(stream, String(sessionNumbers.get(stream.session)));
  },

  // A response with no body: the HEADERS frame has the END_STREAM flag.
  "/status"(stream, _fields, url) {
    stream.respond({ ":status": Number(url.searchParams.get("code")) }, { endStream: true });
  },

  // The header fields of the request, with the pseudo-header fields.
  "/fields"(stream, fields) {
    json(stream, fields);
  },

  // A response with `count` header fields.
  "/many-fields"(stream, _fields, url) {
    const head = { ":status": 200 };
    const count = Number(url.searchParams.get("count"));
    for (let i = 0; i < count; i++) head[`x-field-${i}`] = `value-${i}`;
    stream.respond(head);
    stream.end("many fields");
  },

  // A header section of 40,000 bytes. HPACK makes each byte 5 bits or
  // more, thus the header block has 25,000 bytes or more. It is larger
  // than a frame of the client (16,384 bytes): the block needs
  // CONTINUATION frames.
  "/large-head"(stream) {
    const head = { ":status": 200 };

    for (let i = 0; i < 20; i++) {
      head[`x-large-${i}`] = String.fromCharCode(97 + i).repeat(2000);
    }

    stream.respond(head);
    stream.end("large head");
  },

  // Two `set-cookie` fields. The body is the `cookie` field of the
  // request.
  "/cookies"(stream, fields) {
    stream.respond({ ":status": 200, "set-cookie": ["a=1", "b=2"] });
    stream.end(fields.cookie || "");
  },

  // A redirect to the path `to`, with the status `status`.
  "/redirect"(stream, _fields, url) {
    const status = Number(url.searchParams.get("status"));
    stream.resume();
    const head = { ":status": status, location: url.searchParams.get("to") };
    stream.respond(head, { endStream: true });
  },

  // The size and the SHA-256 digest of the request body, and the header
  // field `content-length` of the request: `null` for no field.
  "/digest"(stream, fields) {
    const hash = crypto.createHash("sha256");
    const length = fields["content-length"] ?? null;
    let size = 0;

    stream.on("data", (chunk) => {
      hash.update(chunk);
      size += chunk.length;
    });

    stream.on("end", () => json(stream, { size, sha256: hash.digest("hex"), length }));
  },

  // A body of `size` bytes: see `cycle`. The server writes the next part
  // only when the stream takes it. With `end=reset`, the server does not
  // end the stream: it stops the stream with no error after the last
  // part. Node.js then sends a RST_STREAM frame with NO_ERROR, and no
  // END_STREAM flag.
  "/bytes"(stream, _fields, url) {
    const size = Number(url.searchParams.get("size"));
    const reset = url.searchParams.get("end") === "reset";
    let sent = 0;

    const end = () => {
      if (reset) {
        stream.destroy();
      } else {
        stream.end();
      }
    };

    const write = () => {
      while (sent < size) {
        const start = sent % 251;
        const part = cycle.slice(start, start + Math.min(partSize, size - sent));
        sent += part.length;

        if (sent === size) {
          stream.write(part, end);
        } else if (!stream.write(part)) {
          stream.once("drain", write);
          return;
        }
      }
    };

    stream.respond({ ":status": 200, "content-length": String(size) });
    if (size === 0) end();
    write();
  },

  // A response with a trailer section.
  "/trailers"(stream) {
    stream.respond({ ":status": 200, trailer: "x-check" }, { waitForTrailers: true });
    stream.on("wantTrailers", () => stream.sendTrailers({ "x-check": "abc" }));
    stream.end("with trailers");
  },

  // An interim response (103 Early Hints) before the final response.
  "/hints"(stream) {
    stream.additionalHeaders({ ":status": 103, link: "</style.css>; rel=preload" });
    text(stream, "after the hints");
  },

  // The requests of a group, with `total` requests. A response waits until
  // the group has as many open streams as the server permits on a
  // connection, or each stream that the group did not get yet. Then each
  // of these streams gets its response: the value `index` of its request,
  // and the number of the round.
  //
  // The client opens a new stream immediately after a stream ends. Node.js
  // before the version 14 can have the record of the old stream at that
  // time: it then refuses the new stream with ENHANCE_YOUR_CALM.
  "/barrier"(stream, _fields, url) {
    const name = url.searchParams.get("group");
    if (!barriers.has(name)) barriers.set(name, { waiting: [], answered: 0, round: 0 });
    const group = barriers.get(name);
    const waiter = { stream, index: url.searchParams.get("index") };
    group.waiting.push(waiter);

    // A stream that the client stopped does not count.
    stream.on("close", () => {
      const position = group.waiting.indexOf(waiter);
      if (position >= 0) group.waiting.splice(position, 1);
    });

    const rest = Number(url.searchParams.get("total")) - group.answered;

    if (group.waiting.length === Math.min(maxConcurrentStreams, rest)) {
      group.round += 1;
      group.answered += group.waiting.length;

      for (const { stream, index } of group.waiting.splice(0)) {
        json(stream, { index, round: group.round });
      }
    }
  },

  // The server stops the stream before the response head: a RST_STREAM
  // frame with the error code `code`.
  "/reset"(stream, _fields, url) {
    count(url);
    stream.close(Number(url.searchParams.get("code")));
  },

  // The number of the requests that had the parameter `id`.
  "/count"(stream, _fields, url) {
    text(stream, String(counts.get(url.searchParams.get("id")) ?? 0));
  },

  // The server stops the stream after the response head and a part of
  // the body. Node.js sends RST_STREAM with INTERNAL_ERROR for a stream
  // that stops with an error, and does not end the stream first.
  "/reset-in-body"(stream) {
    stream.respond({ ":status": 200 });
    stream.write("part", () => stream.destroy(new Error("The test stops the stream.")));
  },

  // The number of the session, and then a GOAWAY frame with NO_ERROR:
  // the session takes no new stream.
  "/goaway"(stream) {
    routes["/session"](stream);
    stream.session.goaway();
  },

  // The response head and the first part of a body that does not end.
  // The server records the end of the stream with the name `name`: see
  // `/closed`.
  "/open"(stream, _fields, url) {
    const record = entry(url.searchParams.get("name"));
    const session = stream.session;

    stream.on("close", () => {
      record.end = { code: stream.rstCode, open: !session.closed && !session.destroyed };
      for (const waiter of record.waiting.splice(0)) json(waiter, record.end);
    });

    stream.respond({ ":status": 200 });
    stream.write("first");
  },

  // The end of the stream of `/open` with the name `name`: the error code
  // of its RST_STREAM frame, and if its connection was open at that time.
  // The response waits until that stream is closed.
  "/closed"(stream, _fields, url) {
    const record = entry(url.searchParams.get("name"));

    if (record.end === undefined) {
      record.waiting.push(stream);
    } else {
      json(stream, record.end);
    }
  },

  // The errors of the protocol that the server found since the last
  // request of this route.
  "/log"(stream) {
    json(stream, log);
    log = [];
  },
};

// The ends of the tunnels of `/tunnel/open`, by their name: see
// `/tunnel/closed`.
const tunnelEnds = new Map();

function tunnelEntry(name) {
  if (!tunnelEnds.has(name)) tunnelEnds.set(name, { end: undefined, waiting: [] });
  return tunnelEnds.get(name);
}

// The routes of the extended CONNECT (RFC 8441). Each one gets the stream
// of the tunnel, the header fields of the request, and the URL. A 200
// response opens the tunnel.
const tunnels = {
  // The server sends back each byte of the client. It ends its side when
  // the client ends its side.
  "/tunnel/echo"(stream, fields) {
    const head = { ":status": 200 };
    const protocol = fields["sec-websocket-protocol"];
    if (protocol) head["sec-websocket-protocol"] = protocol.split(",")[0].trim();
    stream.respond(head);
    stream.pipe(stream);
  },

  // The header fields of the request, with the pseudo-header fields, as
  // the data of the tunnel. Then the server ends its side. The server reads
  // the data of the client, but not with `read=no`: then Node.js resets the
  // stream with NO_ERROR, because it ends the stream before it reads data.
  "/tunnel/fields"(stream, fields, url) {
    stream.respond({ ":status": 200 });
    if (url.searchParams.get("read") !== "no") stream.resume();
    stream.end(JSON.stringify(fields));
  },

  // The size and the SHA-256 digest of the data of the client, as data of
  // the tunnel after the end of the side of the client.
  "/tunnel/digest"(stream) {
    const hash = crypto.createHash("sha256");
    let size = 0;
    stream.respond({ ":status": 200 });

    stream.on("data", (chunk) => {
      hash.update(chunk);
      size += chunk.length;
    });

    stream.on("end", () => stream.end(JSON.stringify({ size, sha256: hash.digest("hex") })));
  },

  // `size` bytes of `cycle`, as the route `/bytes`, with the flow control
  // of the stream. Then the server ends its side. `size` is 1 or more.
  "/tunnel/bytes"(stream, _fields, url) {
    const size = Number(url.searchParams.get("size"));
    let sent = 0;
    stream.respond({ ":status": 200 });
    stream.resume();

    const write = () => {
      while (sent < size) {
        const start = sent % 251;
        const part = cycle.slice(start, start + Math.min(partSize, size - sent));
        sent += part.length;

        if (sent === size) {
          stream.end(part);
        } else if (!stream.write(part)) {
          stream.once("drain", write);
          return;
        }
      }
    };

    write();
  },

  // The server ends its side after the response. It records the size and
  // the SHA-256 digest of the data of the client with the name `name`
  // when the client ends its side: see `/tunnel/closed`.
  "/tunnel/half"(stream, _fields, url) {
    const record = tunnelEntry(url.searchParams.get("name"));
    const hash = crypto.createHash("sha256");
    let size = 0;
    stream.on("data", (chunk) => {
      hash.update(chunk);
      size += chunk.length;
    });

    stream.on("end", () => {
      record.end = { size, sha256: hash.digest("hex") };
      for (const waiter of record.waiting.splice(0)) json(waiter, record.end);
    });

    stream.respond({ ":status": 200 });
    stream.end();
  },

  // A response with the status `status` and a body: no tunnel. The server
  // reads the data of the client, thus the stream stays open until the
  // client closes it.
  "/tunnel/refuse"(stream, _fields, url) {
    stream.respond({ ":status": Number(url.searchParams.get("status")) });
    stream.resume();
    stream.end("no tunnel");
  },

  // A tunnel that stays open. The server records its end with the name
  // `name`: see `/tunnel/closed`.
  "/tunnel/open"(stream, _fields, url) {
    const record = tunnelEntry(url.searchParams.get("name"));
    const session = stream.session;

    stream.on("close", () => {
      record.end = { code: stream.rstCode, open: !session.closed && !session.destroyed };
      for (const waiter of record.waiting.splice(0)) json(waiter, record.end);
    });

    stream.respond({ ":status": 200 });
    stream.write("open");
    stream.resume();
  },

  // The server sends back each byte of the client, as `/tunnel/echo`,
  // and it closes the session for new streams: a GOAWAY frame with
  // NO_ERROR.
  "/tunnel/goaway"(stream) {
    stream.respond({ ":status": 200 });
    stream.pipe(stream);
    stream.session.goaway();
  },

  // The server stops the stream after its response: a RST_STREAM frame
  // with the error code `code`.
  "/tunnel/reset"(stream, _fields, url) {
    stream.respond({ ":status": 200 });
    stream.write("reset", () => stream.close(Number(url.searchParams.get("code"))));
  },
};

// The record of the tunnel of `/tunnel/open` or `/tunnel/half` with the
// name `name`. The response waits until that record exists.
routes["/tunnel/closed"] = (stream, _fields, url) => {
  const record = tunnelEntry(url.searchParams.get("name"));

  if (record.end === undefined) {
    record.waiting.push(stream);
  } else {
    json(stream, record.end);
  }
};

// The routes where the server or the client stops the stream on purpose.
const stops = [
  "/reset",
  "/reset-in-body",
  "/open",
  "/tunnel/open",
  "/tunnel/refuse",
  "/tunnel/reset",
];

const settings = { maxConcurrentStreams };
if (process.argv.includes("--connect")) settings.enableConnectProtocol = true;
const h2 = http2.createServer({ settings });

h2.on("stream", (stream, fields) => {
  const url = new URL(fields[":path"], "http://localhost");
  const connect = fields[":method"] === "CONNECT";
  const route = connect ? tunnels[url.pathname] : routes[url.pathname];

  // A stream error that has no listener stops Node.js.
  stream.on("error", (error) => {
    if (!stops.includes(url.pathname)) log.push(`stream ${url.pathname}: ${error.code}`);
  });

  if (route) {
    route(stream, fields, url);
  } else {
    stream.respond({ ":status": 404, "content-type": "text/plain" });
    stream.end("not found");
  }
});

h2.on("session", (session) => {
  sessionCount += 1;
  sessionNumbers.set(session, sessionCount);

  // A frame that nghttp2 cannot send, and a GOAWAY frame of the client
  // with an error code.
  session.on("frameError", (type, code, id) => {
    log.push(`frameError: type ${type}, code ${code}, stream ${id}`);
  });

  session.on("goaway", (code) => {
    if (code !== NGHTTP2_NO_ERROR) log.push(`goaway of the client: code ${code}`);
  });
});

// An error of a session, for example a frame of the client that nghttp2
// refuses. A connection that the client closes at once is not an error of
// the protocol.
h2.on("sessionError", (error) => {
  if (error.code !== "ECONNRESET" && error.code !== "EPIPE") log.push(`session: ${error.code}`);
});

const http1 = http.createServer((request, response) => {
  response.writeHead(200, { "content-type": "text/plain" });
  response.end(`http/${request.httpVersion}`);
});

const directory = path.join(__dirname, "..", "ssl");

const secure = tls.createServer({
  key: fs.readFileSync(path.join(directory, "test_server_key.pem")),
  cert: fs.readFileSync(path.join(directory, "test_server_cert.pem")),
  ALPNProtocols: ["h2", "http/1.1"],
});

// A connection with TLS goes to the server of the protocol that ALPN
// selected.
secure.on("secureConnection", (socket) => {
  const server = socket.alpnProtocol === "h2" ? h2 : http1;
  server.emit("connection", socket);
});

// A handshake that fails is not an error of HTTP/2.
secure.on("tlsClientError", () => {});

process.stdin.on("end", () => process.exit(0));
process.stdin.resume();

h2.listen(0, "127.0.0.1", () => {
  secure.listen(0, "127.0.0.1", () => {
    process.stdout.write(`ports ${h2.address().port} ${secure.address().port}\n`);
  });
});
