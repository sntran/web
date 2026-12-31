// The way to the server with server-sent events, and a `POST` for each event of the
// page: see `live_events.ex`.

import { receive, show, start } from "./live.js";

let source, connected = false, delay = 0, sending = Promise.resolve();

start({
  connected: () => connected,

  // Each `POST` waits for the one before it: the server gets them in their sequence.
  send(body) {
    const { href } = location;
    sending = sending.then(() => post(href, body)).catch(reportError);
  },

  // Each URL has its own stream. Its first event is the answer for the URL.
  show(url, version) {
    source?.close();
    const from = new URL(url);
    from.searchParams.set("version", version);
    source = new EventSource(from);
    source.onopen = () => (delay = 0, connected = true);
    source.onmessage = ({ data }) => receive({ ...JSON.parse(data), url: url.pathname + url.search });
    source.onerror = failed;
  },
});

async function post(url, body) {
  const headers = { accept: "application/json" };
  const response = await fetch(url, { method: "POST", body, headers });
  receive(await response.json());
}

// The browser connects again by itself, but not after an answer with an error.
function failed() {
  connected = false;
  if (source.readyState !== EventSource.CLOSED) return;
  setTimeout(show, (delay = Math.min(delay * 2 + 250, 10_000)));
}

show();
