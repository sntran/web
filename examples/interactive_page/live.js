// The browser side of `live.ex`. It sends the forms of the page through a
// WebSocket, and puts the HTML that comes back in the places of the page.

const main = document.querySelector("main");
let socket, delay = 0;

function connect() {
  const url = new URL(location.href);
  url.searchParams.set("version", main.dataset.version);
  socket = new WebSocket(url);
  socket.onopen = () => (delay = 0);
  socket.onmessage = ({ data }) => patch(data);
  socket.onclose = () => setTimeout(connect, (delay = Math.min(delay * 2 + 250, 10_000)));
}

const connected = () => socket.readyState === WebSocket.OPEN;
const fields = (form, button) => new URLSearchParams(new FormData(form, button));

// With no connection, the browser sends the form as usual.
document.addEventListener("submit", (event) => {
  if (!connected()) return;
  event.preventDefault();
  socket.send(fields(event.target, event.submitter));
});

// A form with the method GET is a search: each key changes it. Its state is in
// the URL, thus a new connection and a reload keep it.
document.addEventListener("input", ({ target: { form } }) => {
  if (form?.method !== "get") return;
  history.replaceState(null, "", "?" + fields(form));
  if (connected()) socket.send(fields(form));
});

function patch(html) {
  if ("streamAppendHTMLUnsafe" in main) {
    // The HTML parser puts the content of each `<template for>` in its place.
    const writer = main.streamAppendHTMLUnsafe().getWriter();
    writer.write(html);
    writer.close().then(removeTemplates);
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
