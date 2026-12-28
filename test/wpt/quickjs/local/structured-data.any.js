// The tests of the structured data of the bridge and of the layer: see
// "Structured data" in `Web.Test.QuickJS.Bridge`. The layer gives the parts
// of a JavaScript value, the library makes the clone, and the layer makes
// the new JavaScript value. These tests examine the parts that the files
// of WPT do not examine.

test(() => {
  const text = "a\uD800b\uDC00c";
  const clone = structuredClone({ [text]: text, list: [text], object: new String(text), regExp: new RegExp(text, "g") });
  assert_equals(Object.keys(clone)[0], text);
  assert_equals(clone[text], text);
  assert_equals(clone.list[0], text);
  assert_equals(clone.object.valueOf(), text);
  assert_equals(clone.regExp.source, text);
  assert_equals(clone.regExp.flags, "g");
}, "A lone surrogate stays in a key, in a value, in a String object, and in a RegExp");

test(() => {
  const value = { b: 1, a: 2, 10: 3, 2: 4, "": 5, z: 6 };
  assert_array_equals(Object.keys(structuredClone(value)), Object.keys(value));
  const map = new Map([["z", 1], [1, 2], [{}, 3], ["a", 4]]);
  assert_array_equals([...structuredClone(map).values()], [1, 2, 3, 4]);
  assert_array_equals([...structuredClone(new Set(["z", 1, "a"]))], ["z", 1, "a"]);
}, "The keys of an object and the entries of a Map and of a Set keep their sequence");

test(() => {
  const shared = { name: "shared" };
  const value = { first: shared, second: [shared] };
  value.self = value;
  const clone = structuredClone(value);
  assert_not_equals(clone, value);
  assert_equals(clone.self, clone);
  assert_equals(clone.first, clone.second[0]);
  assert_not_equals(clone.first, shared);
  assert_equals(clone.first.name, "shared");
}, "A cycle and a shared object stay in the clone");

test(() => {
  const clone = structuredClone([1, -0, NaN, 2 ** 53, 2n ** 100n, -(2n ** 70n), 0n]);
  assert_equals(typeof clone[0], "number");
  assert_true(Object.is(clone[1], -0));
  assert_true(Number.isNaN(clone[2]));
  assert_equals(clone[3], 2 ** 53);
  assert_equals(typeof clone[3], "number");
  assert_equals(clone[4], 2n ** 100n);
  assert_equals(clone[5], -(2n ** 70n));
  assert_equals(clone[6], 0n);
}, "A number stays a number, and a BigInt of more than 64 bits stays the same");

test(() => {
  const value = [1, , 3];
  value.extra = "x";
  const clone = structuredClone(value);
  assert_true(Array.isArray(clone));
  assert_equals(clone.length, 3);
  assert_false(1 in clone);
  assert_equals(clone[2], 3);
  assert_equals(clone.extra, "x");
}, "An array keeps its length, its holes, and its other properties");

test(() => {
  const cause = { reason: "cause" };
  const error = new TypeError("message", { cause });
  const renamed = new RangeError("renamed");
  renamed.name = "OtherError";
  const clone = structuredClone({ error, cause, renamed, empty: new Error() });
  assert_equals(Object.getPrototypeOf(clone.error), TypeError.prototype);
  assert_equals(clone.error.message, "message");
  assert_equals(clone.error.cause, clone.cause);
  assert_equals(Object.getPrototypeOf(clone.renamed), Error.prototype);
  assert_equals(clone.renamed.message, "renamed");
  assert_false(Object.prototype.hasOwnProperty.call(clone.empty, "message"));
}, "An error keeps its type, its message, and its cause");

test(() => {
  const buffer = new Uint8Array([1, 2, 3, 4, 5, 6, 7, 8]).buffer;
  const clone = structuredClone([new Uint16Array(buffer, 2, 2), new DataView(buffer, 6), buffer]);
  assert_true(clone[0] instanceof Uint16Array);
  assert_true(clone[1] instanceof DataView);
  assert_not_equals(clone[2], buffer);
  assert_equals(clone[0].buffer, clone[2]);
  assert_equals(clone[1].buffer, clone[2]);
  assert_equals(clone[0].byteOffset, 2);
  assert_equals(clone[0].length, 2);
  assert_equals(clone[1].byteOffset, 6);
  assert_equals(clone[1].byteLength, 2);
  assert_array_equals(new Uint8Array(clone[2]), [1, 2, 3, 4, 5, 6, 7, 8]);
}, "Two views of one buffer have one buffer in the clone");

promise_test(async () => {
  const blob = new Blob(["text"]);
  const clone = structuredClone([blob, blob]);
  assert_equals(clone[0], clone[1]);
  assert_not_equals(clone[0], blob);
  assert_equals(await clone[0].text(), "text");
}, "A Blob that comes two times is one Blob in the clone");

test(() => {
  const buffer = new Uint8Array([1, 2, 3]).buffer;
  const view = new Uint8Array(buffer, 1);
  const clone = structuredClone({ view, buffer }, { transfer: [buffer] });
  assert_true(buffer.detached);
  assert_equals(view.length, 0);
  assert_array_equals(clone.view, [2, 3]);
  assert_equals(clone.view.buffer, clone.buffer);
}, "A transferred buffer is detached in JavaScript, and its view is in the clone");

test(() => {
  const buffer = new ArrayBuffer(4);
  assert_throws_dom("DataCloneError", () => structuredClone(buffer, { transfer: [buffer, buffer] }));
  assert_false(buffer.detached);
  assert_throws_dom("DataCloneError", () => structuredClone({ get a() { return Symbol(); } }, { transfer: [buffer] }));
  assert_false(buffer.detached);
}, "A clone that fails does not detach the buffers of the transfer list");

test(() => {
  const buffer = new ArrayBuffer(4);
  const view = new Uint8Array(buffer);
  structuredClone(buffer, { transfer: [buffer] });
  assert_throws_dom("DataCloneError", () => structuredClone(buffer));
  assert_throws_dom("DataCloneError", () => structuredClone(view));
  assert_throws_dom("DataCloneError", () => structuredClone(null, { transfer: [buffer] }));
}, "A detached buffer and its view cannot be cloned or transferred");

test(() => {
  const buffer = new ArrayBuffer(8, { maxByteLength: 16 });
  const view = new Uint8Array(buffer, 4, 4);
  const dataView = new DataView(buffer, 4, 4);
  buffer.resize(2);
  assert_throws_dom("DataCloneError", () => structuredClone(view));
  assert_throws_dom("DataCloneError", () => structuredClone(dataView));
}, "A view out of the bounds of its buffer cannot be cloned");

test(() => {
  const values = [Symbol("a"), () => {}, Object(Symbol("b")), new WeakMap(), new WeakSet(), new WeakRef({}), globalThis, { list: [1, Symbol("c")] }];
  for (const value of values) {
    assert_throws_dom("DataCloneError", () => structuredClone(value), String(typeof value));
  }
}, "A symbol, a function, and a weak collection cannot be cloned");

test(() => {
  let ran = false;
  assert_throws_dom("DataCloneError", () => structuredClone({ a: Symbol(), get b() { ran = true; return 1; } }));
  assert_false(ran);
}, "The steps stop at a value that cannot be cloned: a later getter does not run");

test(() => {
  const error = new Error("getter");
  assert_throws_exactly(error, () => structuredClone({ get a() { throw error; } }));
}, "The exception of a getter goes to the caller");

test(() => {
  for (const value of [new Headers(), new TextEncoder(), new URL("https://example.com/"), new URLSearchParams("a=1")]) {
    assert_throws_dom("DataCloneError", () => structuredClone({ value }), value.constructor.name);
  }
}, "A platform object that is not serializable cannot be cloned");

test(() => {
  const exception = new DOMException("message", "SyntaxError");
  const clone = structuredClone({ first: exception, second: [exception] });
  assert_true(clone.first instanceof DOMException);
  assert_not_equals(clone.first, exception);
  assert_equals(clone.first, clone.second[0]);
  assert_equals(clone.first.name, "SyntaxError");
  assert_equals(clone.first.message, "message");
  assert_equals(clone.first.code, 12);
}, "A DOMException that comes two times is one DOMException in the clone");
