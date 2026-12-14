// The tests of the event loop of the run: see "The event loop of the run"
// in `Web.Test.QuickJS.Bridge`. An `EventSource` of a URL that is not
// HTTP(S) fails with no network. The library gives its event `error` to
// the event loop of the run as a task: the event comes after the script
// and its microtasks, as in a browser.

async_test(t => {
  const log = [];
  const source = new EventSource("ftp://example.not/");
  assert_equals(source.readyState, EventSource.CONNECTING);
  source.onerror = t.step_func_done(event => {
    log.push("error");
    assert_array_equals(log, ["script", "microtask", "error"]);
    assert_equals(source.readyState, EventSource.CLOSED);
    assert_true(event.isTrusted);
    assert_equals(event.target, source);
  });
  Promise.resolve().then(() => log.push("microtask"));
  log.push("script");
}, "The event of a fetch that fails at once comes in a task after the script and its microtasks");

async_test(t => {
  const log = [];
  const first = new EventSource("ftp://example.not/first");
  const second = new EventSource("ftp://example.not/second");
  first.onerror = () => {
    log.push("first");
    Promise.resolve().then(() => log.push("microtask"));
  };
  second.onerror = t.step_func_done(() => {
    log.push("second");
    assert_array_equals(log, ["first", "microtask", "second"]);
  });
}, "The microtasks of a task run before the next task");

async_test(t => {
  const log = [];
  const source = new EventSource("ftp://example.not/");
  source.onerror = () => log.push("error");
  t.step_timeout(() => {
    assert_array_equals(log, ["error"]);
    t.done();
  }, 0);
}, "The task of the event comes before a timer that starts after the constructor");

async_test(t => {
  const closed = new EventSource("ftp://example.not/closed");
  closed.onerror = t.unreached_func("The event source fired an event after close().");
  closed.close();
  // The task of this event source comes after the task of the closed one.
  const next = new EventSource("ftp://example.not/next");
  next.onerror = t.step_func_done(() => {
    assert_equals(closed.readyState, EventSource.CLOSED);
  });
}, "A task of an event source that closed fires no event, and the next task runs");
