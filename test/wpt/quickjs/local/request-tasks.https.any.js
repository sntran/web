// The tests of the task of a response: see `Web.Internal.EventLoop`. The steps of a
// response come in a task after the task that started the request. Thus an abort in
// the same task always comes first, also when the server is faster than the script.

// The library and the server can do their work in this time.
function work(ms) {
  const end = Date.now() + ms;
  while (Date.now() < end);
}

const url = "/fetch/api/resources/top.txt";
const starts = {
  "fetch()": (cache, request) => fetch(request),
  "add()": (cache, request) => cache.add(request),
  "addAll()": (cache, request) => cache.addAll([request]),
};

for (const [name, start] of Object.entries(starts)) {
  promise_test(async t => {
    const cache = await caches.open(name);
    const controller = new AbortController();
    const promise = start(cache, new Request(url, { signal: controller.signal }));
    work(200);
    controller.abort();
    await promise_rejects_dom(t, "AbortError", promise);
    assert_equals((await cache.keys()).length, 0);
  }, `An abort in the task of ${name} comes before the response`);

  promise_test(async () => {
    const cache = await caches.open(name);
    await start(cache, new Request(url));
    await Promise.all([start(cache, new Request(url)), start(cache, new Request(url))]);
  }, `The response of ${name} comes after its task`);
}
