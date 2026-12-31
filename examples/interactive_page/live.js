// The browser side of `live.ex`. It sends the forms, the commands, and the URLs of
// the page through a WebSocket, and puts the HTML that comes back in the places of
// the page.

const main = document.querySelector("main");
const pages = window.navigation && new URLPattern({ pathname: main.dataset.pages });
const waiting = [];
let { version } = main.dataset, url = new URL(location);
let socket, delay = 0, work = Promise.resolve();

const connected = () => socket.readyState === WebSocket.OPEN;
const show = () => socket.send(`${url.pathname}${url.search}#${version}`);

function connect() {
  socket = new WebSocket(url.pathname);
  socket.onopen = () => (delay = 0, show());
  socket.onmessage = ({ data }) => (work = work.then(() => receive(JSON.parse(data))));
  socket.onclose = () => setTimeout(connect, (delay = Math.min(delay * 2 + 250, 10_000)));
}

async function receive(message) {
  await patch(message.html);
  version = message.version;
  document.title = main.querySelector("h1")?.textContent ?? document.title;
  if (message.url === url.pathname + url.search) waiting.splice(0).forEach((done) => done());
}

// The fields of a form, with the button of the click. With no connection, the
// browser sends the form as usual.
document.addEventListener("submit", (event) => {
  if (event.target.method !== "post" || !connected()) return;
  event.preventDefault();
  socket.send(new URLSearchParams(new FormData(event.target, event.submitter)));
});

// `<button command="--more" commandfor="stock" value="3">` sends the same message as
// the button of a form `<button name="more" value="3">`. This event does not bubble.
document.addEventListener("command", ({ command, source }) => {
  if (!command.startsWith("--")) return;
  const body = new URLSearchParams({ [command.slice(2)]: source.value });
  if (connected()) socket.send(body);
  else fetch(location, { method: "POST", body }).then(() => location.reload());
}, true);

// This event comes for each link and search of the page, and for the buttons Back
// and Forward. With no connection, or in a browser that does not have the event, the
// browser loads the page as usual.
window.navigation?.addEventListener("navigate", (event) => {
  if (!connected() || !event.canIntercept || !pages.test(event.destination.url)) return;
  if (event.navigationType === "reload" || event.hashChange) return;
  if (event.formData || event.downloadRequest !== null) return;

  // After the handler, the browser sets the focus and the scroll position, as for
  // a new page. A key in a search keeps them.
  const after = event.info === "key" ? "manual" : "after-transition";
  event.intercept({ focusReset: after, scroll: after, handler: () => visit(event) });
});

async function visit({ destination, signal }) {
  url = new URL(destination.url);
  show();
  await new Promise((done) => waiting.push(done));
  if (signal.aborted) return;
  for (const field of main.querySelectorAll("form:not([method=post]) input"))
    field.value = url.searchParams.get(field.name) ?? "";
}

// A form with the method GET is a search: each key changes it, and the URL.
document.addEventListener("input", ({ target: { form } }) => {
  if (form?.method !== "get" || !connected()) return;
  const search = new URLSearchParams(new FormData(form));
  window.navigation?.navigate(`?${search}`, { history: "replace", info: "key" });
});

function patch(html) {
  if ("streamAppendHTMLUnsafe" in main) {
    // The HTML parser puts the content of each `<template for>` in its place.
    const writer = main.streamAppendHTMLUnsafe().getWriter();
    writer.write(html);
    return writer.close().then(removeTemplates);
  } else {
    const templates = document.createElement("template");
    templates.innerHTML = html;
    for (const template of templates.content.children) replace(template);
  }
}

// A template whose place is not in this page stays at the end of `main`.
function removeTemplates() {
  for (const template of main.querySelectorAll(":scope > template[for]")) template.remove();
}

// The other functions are for a browser that does not have `<template for>`. They
// do the same steps as the HTML parser.
function replace(template) {
  const name = `name="${template.getAttribute("for")}"`;
  const nodes = document.createTreeWalker(main, NodeFilter.SHOW_COMMENT | NodeFilter.SHOW_PROCESSING_INSTRUCTION);
  while (nodes.nextNode()) {
    const first = nodes.currentNode;
    if (!marker(first).includes(name)) continue;

    const range = new Range();
    range.setStartBefore(first);
    range.setEndAfter(end(first));
    range.deleteContents();
    range.insertNode(template.content);
    return;
  }
}

// The text of a marker, such as `?end`. Such a browser reads it as a comment.
function marker(node) {
  if (node.nodeType === Node.PROCESSING_INSTRUCTION_NODE) return `?${node.target} ${node.data}`;
  return node.nodeType === Node.COMMENT_NODE ? node.data : "";
}

// The last node of a place. A place can have other places in it.
function end(first) {
  if (marker(first).startsWith("?marker")) return first;
  let level = 0;
  for (let node = first; node; node = node.nextSibling) {
    if (marker(node).startsWith("?start")) level++;
    if (marker(node).startsWith("?end") && --level === 0) return node;
  }
  return first.parentNode.lastChild;
}

connect();
