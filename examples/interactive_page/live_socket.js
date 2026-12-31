// The way to the server with a WebSocket: see `live_socket.ex`.

import { receive, show, start } from "./live.js";

let socket, delay = 0;

function connect() {
  socket = new WebSocket(location.pathname);
  socket.onopen = () => (delay = 0, show());
  socket.onmessage = ({ data }) => receive(JSON.parse(data));
  socket.onclose = () => setTimeout(connect, (delay = Math.min(delay * 2 + 250, 10_000)));
}

connect();
start({
  connected: () => socket.readyState === WebSocket.OPEN,
  send: (body) => socket.send(body),
  show: ({ pathname, search }, version) => socket.send(`${pathname}${search}#${version}`),
});
