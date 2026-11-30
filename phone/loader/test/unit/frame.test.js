import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  AppFrame, FRAME_SANDBOX, isRunnerReady, frameInsets, openableURL, appPortMessage,
} from '../../frame.js';
import { RUNNER_START_TIMEOUT_MS } from '../../constants.js';
import { FakeClock } from '../support/fake-clock.js';
import { FakeDocument } from '../support/fake-dom.js';
import { fakeVisibility } from '../support/helpers.js';

test('isRunnerReady', () => {
  const w = {};
  const ok = { source: w, origin: 'null', data: { type: 'ready', nonce: 'n1' } };
  assert.equal(isRunnerReady(ok, { frameWindow: w, nonce: 'n1', loadCount: 0, started: false }), true);
  assert.equal(isRunnerReady(ok, { frameWindow: w, nonce: 'n1', loadCount: 1, started: false }), true);
  assert.equal(isRunnerReady(ok, { frameWindow: w, nonce: 'n1', loadCount: 2, started: false }), false);
  assert.equal(isRunnerReady(ok, { frameWindow: w, nonce: 'n1', loadCount: 1, started: true }), false);
  assert.equal(isRunnerReady({ ...ok, source: {} }, { frameWindow: w, nonce: 'n1', loadCount: 1, started: false }), false);
  assert.equal(isRunnerReady({ ...ok, data: { type: 'ready', nonce: 'n2' } }, { frameWindow: w, nonce: 'n1', loadCount: 1, started: false }), false);
});

test('isRunnerReady refuses a ready from any origin but the opaque one', () => {
  const w = {};
  const state = { frameWindow: w, nonce: 'n1', loadCount: 0, started: false };
  // A frame that loaded without its sandbox posts with a real origin.
  for (const origin of ['https://acme.example', 'https://loader-origin.invalid', '', undefined, null]) {
    assert.equal(isRunnerReady({ source: w, origin, data: { type: 'ready', nonce: 'n1' } }, state), false, String(origin));
  }
});

test('isRunnerReady refuses a missing frame window, a malformed message and an empty nonce', () => {
  const w = {};
  const state = { frameWindow: w, nonce: 'n1', loadCount: 0, started: false };
  // A frame that has no window yet must not match a message with no source.
  assert.equal(isRunnerReady({ source: null, origin: 'null', data: { type: 'ready', nonce: 'n1' } }, { ...state, frameWindow: null }), false);
  for (const data of [null, undefined, 'ready', ['ready', 'n1'], { type: 'bundle', nonce: 'n1' }, { nonce: 'n1' }, { type: 'ready' }]) {
    assert.equal(isRunnerReady({ source: w, origin: 'null', data }, state), false, JSON.stringify(data));
  }
  assert.equal(isRunnerReady({ source: w, origin: 'null', data: { type: 'ready', nonce: '' } }, { ...state, nonce: '' }), false);
});

test('frameInsets pads only where the frame meets an inset', () => {
  const insets = { top: 47, right: 0, bottom: 34, left: 0 }, layout = { width: 390, height: 844 };
  assert.deepEqual(frameInsets(insets, { top: 91, bottom: 844, left: 0, right: 390 }, layout), { top: 0, right: 0, bottom: 34, left: 0 });
  assert.deepEqual(frameInsets(insets, { top: 0, bottom: 800, left: 0, right: 390 }, layout), { top: 47, right: 0, bottom: 0, left: 0 });
});

test('frameInsets cuts the side insets in landscape', () => {
  const insets = { top: 0, right: 47, bottom: 21, left: 47 }, layout = { width: 844, height: 390 };
  assert.deepEqual(frameInsets(insets, { top: 44, bottom: 390, left: 0, right: 844 }, layout), { top: 0, right: 47, bottom: 21, left: 47 });
  assert.deepEqual(frameInsets(insets, { top: 44, bottom: 390, left: 20, right: 800 }, layout), { top: 0, right: 3, bottom: 21, left: 27 });
});

test('frameInsets never exceeds the real inset, even for a rectangle read mid-resize', () => {
  const layout = { width: 390, height: 500 };
  const stale = { top: 0, bottom: 659, left: 0, right: 393 };
  assert.deepEqual(frameInsets({ top: 0, right: 0, bottom: 0, left: 0 }, stale, layout), { top: 0, right: 0, bottom: 0, left: 0 });
  assert.deepEqual(frameInsets({ top: 0, right: 0, bottom: 34, left: 0 }, stale, layout), { top: 0, right: 0, bottom: 34, left: 0 });
  assert.deepEqual(frameInsets({ top: 20, right: 0, bottom: 0, left: 0 }, { ...stale, top: -30 }, layout), { top: 20, right: 0, bottom: 0, left: 0 });
});

test('frameInsets is zero where the frame sits further from the edge than the inset', () => {
  const insets = { top: 10, right: 10, bottom: 10, left: 10 }, layout = { width: 400, height: 800 };
  assert.deepEqual(frameInsets(insets, { top: 10, bottom: 790, left: 10, right: 390 }, layout), { top: 0, right: 0, bottom: 0, left: 0 });
  assert.deepEqual(frameInsets(insets, { top: 0, bottom: 800, left: 0, right: 400 }, layout), insets);
});

test('openableURL', () => {
  assert.equal(openableURL('https://acme.example/x'), 'https://acme.example/x');
  assert.equal(openableURL('http://acme.example/'), 'http://acme.example/');
  for (const bad of ['javascript:alert(1)', 'data:text/html,x', 'blob:null/1', 'x', 'https://a.example/' + 'a'.repeat(2049)])
    assert.equal(openableURL(bad), null);
});

test('openableURL normalizes, and refuses credentials, relative URLs and non-strings', () => {
  assert.equal(openableURL('HTTPS://Acme.Example'), 'https://acme.example/');
  assert.equal(openableURL('https://acme.example/a b'), 'https://acme.example/a%20b');
  for (const bad of [
    'https://user@acme.example/', 'https://user:pass@acme.example/', 'https://:pass@acme.example/',
    '/relative', '//acme.example/x', 'ftp://acme.example/', 'file:///etc/hosts', 'about:blank', '',
  ]) {
    assert.equal(openableURL(bad), null, bad);
  }
  for (const bad of [null, undefined, 42, {}, ['https://acme.example/'], new URL('https://acme.example/')]) {
    assert.equal(openableURL(bad), null);
  }
});

test('openableURL allows exactly 2,048 characters, before and after normalizing', () => {
  const prefix = 'https://acme.example/';
  const max = prefix + 'a'.repeat(2048 - prefix.length);
  assert.equal(max.length, 2048);
  assert.equal(openableURL(max), max);
  assert.equal(openableURL(max + 'a'), null);
  // Short enough as typed, too long once the space is percent-encoded.
  const grows = prefix + ' ' + 'a'.repeat(2048 - prefix.length - 1);
  assert.equal(grows.length, 2048);
  assert.equal(openableURL(grows), null);
});

test('appPortMessage', () => {
  assert.deepEqual(appPortMessage({ t: 'app', body: {} }), { t: 'app', body: {} });
  assert.deepEqual(appPortMessage({ t: 'app', body: { method: 'sessions.subscribe' } }), { t: 'app', body: { method: 'sessions.subscribe' } });
  for (const body of [[], null, undefined, 'x', 1, true]) {
    assert.equal(appPortMessage({ t: 'app', body }), null, String(body));
  }
  assert.equal(appPortMessage({ t: 'app' }), null);
  assert.deepEqual(appPortMessage({ t: 'openLink', url: 'https://acme.example/' }), { t: 'openLink', url: 'https://acme.example/' });
  // The url is only checked for type here; openableURL decides what opens.
  assert.deepEqual(appPortMessage({ t: 'openLink', url: 'javascript:x' }), { t: 'openLink', url: 'javascript:x' });
  for (const url of [undefined, null, 1, {}, ['https://acme.example/']]) {
    assert.equal(appPortMessage({ t: 'openLink', url }), null);
  }
  for (const data of [{ t: 'other' }, { t: 'started' }, { t: 'fault', reason: 'hash' }, {}, null, undefined, 'app', ['app', {}]]) {
    assert.equal(appPortMessage(data), null, JSON.stringify(data));
  }
});

test('appPortMessage takes only a plain object as an app body', () => {
  const bare = Object.create(null);
  bare.a = 1;
  assert.deepEqual(appPortMessage({ t: 'app', body: bare }), { t: 'app', body: bare });
  class Body { a = 1; }
  for (const body of [new Date(0), new Map([['a', 1]]), new Set(), [1], new Body(), Object.create({ a: 1 }), new Uint8Array(1), /x/]) {
    assert.equal(appPortMessage({ t: 'app', body }), null, Object.prototype.toString.call(body));
  }
});

test('appPortMessage keeps only the known fields', () => {
  assert.deepEqual(appPortMessage({ t: 'app', body: { a: 1 }, extra: 'x' }), { t: 'app', body: { a: 1 } });
  assert.deepEqual(appPortMessage({ t: 'openLink', url: 'https://acme.example/', target: '_top' }), { t: 'openLink', url: 'https://acme.example/' });
});

test('appPortMessage rebuilds a history request from its known fields', () => {
  assert.deepEqual(appPortMessage({ t: 'history', op: 'push', state: 'a', move: 0 }),
    { t: 'history', request: { op: 'push', state: 'a', move: 0 } });
  assert.deepEqual(appPortMessage({ t: 'history', op: 'replace', state: null, move: 3 }),
    { t: 'history', request: { op: 'replace', state: null, move: 3 } });
  assert.deepEqual(appPortMessage({ t: 'history', op: 'back', move: 1, state: 'a', url: '/x' }),
    { t: 'history', request: { op: 'back', move: 1 } });
  assert.deepEqual(appPortMessage({ t: 'history', op: 'push', state: 'a', move: 0, url: '/x', title: 'x' }),
    { t: 'history', request: { op: 'push', state: 'a', move: 0 } });
  for (const data of [
    { t: 'history', op: 'go', move: 0 },
    { t: 'history', op: 'push', state: 'a'.repeat(1025), move: 0 },
    { t: 'history', op: 'push', state: 3, move: 0 },
    { t: 'history', op: 'push', move: 0 },
    { t: 'history', op: 'replace', state: null, move: -1 },
    { t: 'history', op: 'back', move: 1.5 },
    { t: 'history', op: 'back' },
    { t: 'route', state: null, move: 0 },
  ]) {
    assert.equal(appPortMessage(data), null, JSON.stringify(data));
  }
});

test('appPortMessage rebuilds an openResult from its known fields', () => {
  assert.deepEqual(appPortMessage({ t: 'openResult', id: 3, result: 'missing', extra: 1 }), { t: 'openResult', id: 3, result: 'missing' });
  for (const result of ['opened', 'missing', 'cancelled']) {
    assert.deepEqual(appPortMessage({ t: 'openResult', id: 0, result }), { t: 'openResult', id: 0, result });
  }
  assert.deepEqual(appPortMessage({ t: 'openResult', id: Number.MAX_SAFE_INTEGER, result: 'opened' }),
    { t: 'openResult', id: Number.MAX_SAFE_INTEGER, result: 'opened' });
  for (const data of [
    { t: 'openResult', id: -1, result: 'opened' },
    { t: 'openResult', id: 1.5, result: 'opened' },
    { t: 'openResult', id: 2 ** 53, result: 'opened' },
    { t: 'openResult', id: NaN, result: 'opened' },
    { t: 'openResult', id: '1', result: 'opened' },
    { t: 'openResult', id: 1n, result: 'opened' },
    { t: 'openResult', result: 'opened' },
    { t: 'openResult', id: 1, result: 'other' },
    { t: 'openResult', id: 1, result: 'Opened' },
    { t: 'openResult', id: 1 },
    { t: 'open', id: 1, worktree: 'W', terminal: null },
  ]) {
    assert.equal(appPortMessage(data), null, String(data.id) + ' ' + String(data.result));
  }
});

test('the sandbox is exactly allow-scripts', () => assert.equal(FRAME_SANDBOX, 'allow-scripts'));

// --- AppFrame, in a fake DOM with a real MessageChannel, a fake clock and a fake page ----

const RUNNER_URL = 'https://acme.example/runner.html';
const TEXT = 'globalThis.answer = 42;';
const SHA256 = 'a'.repeat(64);

/**
 * Opens an AppFrame in a fresh fake DOM, destroyed when the test ends. `reply` decides what
 * sendApp returns, or throws, for each body; `page` is the page's visibility. Without
 * `withHistory`, the frame is given no onHistory, and without `withOpenResult` no onOpenResult.
 */
function openFrame(t, { reply = () => 'sent', page = fakeVisibility(), withHistory = true, withOpenResult = true } = {}) {
  const doc = new FakeDocument();
  const host = doc.createElement('div');
  const clock = new FakeClock();
  const faults = [];
  const sent = [];
  const links = [];
  const histories = [];
  const answers = [];
  const frame = new AppFrame({
    host,
    runnerURL: RUNNER_URL,
    text: TEXT,
    sha256: SHA256,
    sendApp: (body) => {
      sent.push(body);
      return reply(body);
    },
    onOpenLink: (url) => links.push(url),
    onFault: (reason) => faults.push(reason),
    ...(withHistory ? { onHistory: (request) => histories.push(request) } : {}),
    ...(withOpenResult ? { onOpenResult: (answer) => answers.push(answer) } : {}),
    visibility: page,
    clock,
  });
  t.after(() => frame.destroy());
  const iframe = doc.created.find((element) => element.tagName === 'iframe');
  const nonce = iframe.src.slice(`${RUNNER_URL}#n=`.length);
  const frameWindow = iframe.frameWindow;
  /** The runner's `ready`, from the frame's window and the opaque origin unless overridden. */
  const ready = (fields = {}) => doc.defaultView.message({
    data: { type: 'ready', nonce }, source: frameWindow, origin: 'null', ...fields,
  });
  return { win: doc.defaultView, host, iframe, frameWindow, clock, page, frame, faults, sent, links, histories, answers, nonce, ready };
}

/**
 * Readies the frame and returns the runner's end of the channel, collecting what it gets.
 * The port is closed when the test ends, so a frame that leaves its end open cannot keep
 * the process alive.
 */
function connect(t, f) {
  f.ready();
  const port = f.frameWindow.posts[0].transfer[0];
  t.after(() => port.close());
  const received = [];
  port.addEventListener('message', (event) => received.push(event.data));
  port.start();
  return { port, received };
}

/** Waits for something a port message will make true. Fails after about two seconds. */
async function until(condition, what) {
  for (let i = 0; i < 1000; i++) {
    if (condition()) return;
    await new Promise((resolve) => setTimeout(resolve, 2));
  }
  assert.fail(`timed out waiting for ${what}`);
}

/** Lets queued port messages arrive, for checks that nothing happened. */
async function settle() {
  for (let i = 0; i < 10; i++) await new Promise((resolve) => setTimeout(resolve, 2));
}

test('AppFrame sandboxes the iframe and listens before it sets src, then appends it', (t) => {
  const f = openFrame(t);
  const expected = { sandbox: 'allow-scripts', title: 'TBD app', src: `${RUNNER_URL}#n=${f.nonce}`, loadListeners: 1, windowMessageListeners: 1 };
  assert.deepEqual(f.iframe.atSrc, { ...expected, appended: false });
  assert.deepEqual(f.iframe.atAppend, { ...expected, appended: true });
  assert.match(f.nonce, /^[A-Za-z0-9_-]{22}$/);
  assert.deepEqual(f.host.children, [f.iframe]);
  assert.equal(f.clock.pending, 1);
  assert.equal(f.page.listeners(), 1);
  assert.notEqual(openFrame(t).nonce, f.nonce);
});

test('AppFrame posts nothing for a ready from another window, with another nonce or from a real origin', (t) => {
  const f = openFrame(t);
  f.ready({ source: {} });
  f.ready({ source: null });
  f.ready({ data: { type: 'ready', nonce: f.nonce.slice(1) } });
  f.ready({ origin: 'https://acme.example' });
  assert.equal(f.frameWindow.posts.length, 0);
  f.ready();
  assert.equal(f.frameWindow.posts.length, 1);
});

test('AppFrame posts the bundle and port2 once, for the first valid ready', async (t) => {
  const f = openFrame(t);
  f.ready();
  f.ready();
  assert.equal(f.frameWindow.posts.length, 1);
  const [{ data, targetOrigin, transfer }] = f.frameWindow.posts;
  // `history: 1`: this page keeps the app's history entries, and the runner tells the app so.
  assert.deepEqual(data, { type: 'bundle', nonce: f.nonce, text: TEXT, sha256: SHA256, history: 1 });
  assert.equal(targetOrigin, '*');
  assert.equal(transfer.length, 1);
  assert.ok(transfer[0] instanceof MessagePort);
  t.after(() => transfer[0].close());

  // The transferred port is the other end of the frame's channel.
  const received = [];
  transfer[0].addEventListener('message', (event) => received.push(event.data));
  transfer[0].start();
  f.frame.deliver({ hello: 1 });
  await until(() => received.length === 1, 'the delivered body');
  assert.deepEqual(received, [{ t: 'app', body: { hello: 1 } }]);
});

test('AppFrame faults navigated once on a second load, and removes the frame', (t) => {
  const f = openFrame(t);
  f.iframe.load();
  assert.deepEqual(f.faults, []);
  assert.deepEqual(f.host.children, [f.iframe]);
  f.iframe.load();
  assert.deepEqual(f.faults, ['navigated']);
  assert.deepEqual(f.host.children, []);
  assert.equal(f.clock.pending, 0);
  f.iframe.load();
  assert.deepEqual(f.faults, ['navigated']);
});

test('AppFrame clears the start timeout on started, and ignores a fault after it', async (t) => {
  const f = openFrame(t);
  const { port } = connect(t, f);
  port.postMessage({ t: 'started' });
  await until(() => f.clock.pending === 0, 'the start timer to clear');
  assert.equal(f.page.listeners(), 0, 'nor does it watch the page any more');
  await f.clock.advance(RUNNER_START_TIMEOUT_MS * 2);
  // The runner sends one of started or fault. A fault after started is the app's.
  port.postMessage({ t: 'fault', reason: 'script' });
  port.postMessage({ t: 'app', body: { after: true } });
  await until(() => f.sent.length === 1, 'the app message');
  assert.deepEqual(f.faults, []);
  assert.deepEqual(f.host.children, [f.iframe]);
});

test('AppFrame faults timeout when the runner does not start in time', async (t) => {
  const f = openFrame(t);
  connect(t, f);
  await f.clock.advance(RUNNER_START_TIMEOUT_MS - 1);
  assert.deepEqual(f.faults, []);
  await f.clock.advance(1);
  assert.deepEqual(f.faults, ['timeout']);
  assert.deepEqual(f.host.children, []);
  assert.equal(f.win.listenerCount('message'), 0);
  assert.equal(f.page.listeners(), 0);
});

test('AppFrame does not count time while the page is hidden toward the start timeout', async (t) => {
  const f = openFrame(t);
  const { port } = connect(t, f);
  await f.clock.advance(RUNNER_START_TIMEOUT_MS - 1);
  // The phone locks while a large bundle starts, and stays locked a long while.
  f.page.hide();
  assert.equal(f.clock.pending, 0, 'hidden, the timer stops');
  await f.clock.advance(RUNNER_START_TIMEOUT_MS * 10);
  assert.deepEqual(f.faults, []);

  // Back on the page, a fresh full window: the runner starts within it, and the app stays.
  f.page.show();
  await f.clock.advance(RUNNER_START_TIMEOUT_MS - 1);
  assert.deepEqual(f.faults, []);
  port.postMessage({ t: 'started' });
  await until(() => f.clock.pending === 0, 'the start timer to clear');
  await f.clock.advance(RUNNER_START_TIMEOUT_MS * 2);
  assert.deepEqual(f.faults, []);
  assert.deepEqual(f.host.children, [f.iframe]);
  assert.equal(f.page.listeners(), 0);
});

test('AppFrame ignores a start timer that falls due while the page is hidden, before word of it', async (t) => {
  const f = openFrame(t);
  connect(t, f);
  // Frozen: the timer runs on the page's return, before its visibilitychange is dispatched.
  f.page.freeze();
  await f.clock.advance(RUNNER_START_TIMEOUT_MS);
  assert.deepEqual(f.faults, []);
  assert.deepEqual(f.host.children, [f.iframe]);

  // The return gives a full window, and a runner that never starts still faults at its end.
  f.page.show();
  await f.clock.advance(RUNNER_START_TIMEOUT_MS - 1);
  assert.deepEqual(f.faults, []);
  await f.clock.advance(1);
  assert.deepEqual(f.faults, ['timeout']);
  assert.deepEqual(f.host.children, []);
});

test('AppFrame opened on a hidden page starts counting only once the page is visible', async (t) => {
  const f = openFrame(t, { page: fakeVisibility(false) });
  connect(t, f);
  assert.equal(f.clock.pending, 0);
  await f.clock.advance(RUNNER_START_TIMEOUT_MS * 3);
  assert.deepEqual(f.faults, []);
  f.page.show();
  await f.clock.advance(RUNNER_START_TIMEOUT_MS);
  assert.deepEqual(f.faults, ['timeout']);
});

test('AppFrame ends on a runner fault before started, with the runner reason only', async (t) => {
  const f = openFrame(t);
  const { port } = connect(t, f);
  port.postMessage({ t: 'fault', reason: 'navigated' });
  port.postMessage({ t: 'fault', reason: 'hash' });
  await until(() => f.faults.length > 0, 'the fault');
  assert.deepEqual(f.faults, ['hash']);
  assert.deepEqual(f.host.children, []);
  assert.equal(f.clock.pending, 0);
});

test('AppFrame sends app bodies, and answers anything but sent with sendFailed', async (t) => {
  const f = openFrame(t, { reply: (body) => body.result });
  const { port, received } = connect(t, f);
  port.postMessage({ t: 'started' });
  port.postMessage({ t: 'app', body: { result: 'sent' } });
  for (const body of [[1], new Date(0), new Map(), 'x', null]) port.postMessage({ t: 'app', body });
  port.postMessage({ t: 'app', body: { result: 'tooLarge' } });
  port.postMessage({ t: 'app', body: { result: 'offline' } });
  await until(() => received.length === 2, 'two sendFailed replies');
  assert.deepEqual(f.sent, [{ result: 'sent' }, { result: 'tooLarge' }, { result: 'offline' }]);
  assert.deepEqual(received, [
    { t: 'sendFailed', reason: 'tooLarge' },
    { t: 'sendFailed', reason: 'offline' },
  ]);
});

test('AppFrame answers a body sendApp cannot encode with sendFailed tooLarge', async (t) => {
  const f = openFrame(t, {
    reply: (body) => {
      JSON.stringify(body);
      return 'sent';
    },
  });
  const { port, received } = connect(t, f);
  const cyclic = { a: 1 };
  cyclic.self = cyclic;
  port.postMessage({ t: 'app', body: cyclic });
  port.postMessage({ t: 'app', body: { big: 10n } });
  port.postMessage({ t: 'app', body: { ok: true } });
  await until(() => f.sent.length === 3, 'all three bodies');
  await until(() => received.length === 2, 'two sendFailed replies');
  assert.deepEqual(received, [
    { t: 'sendFailed', reason: 'tooLarge' },
    { t: 'sendFailed', reason: 'tooLarge' },
  ]);
  assert.deepEqual(f.faults, []);
});

test('AppFrame opens only links that pass openableURL', async (t) => {
  const f = openFrame(t);
  const { port } = connect(t, f);
  port.postMessage({ t: 'openLink', url: 'javascript:alert(1)' });
  port.postMessage({ t: 'openLink', url: 'https://user:pass@acme.example/' });
  port.postMessage({ t: 'openLink', url: 42 });
  port.postMessage({ t: 'openLink', url: 'HTTPS://Acme.Example/docs' });
  await until(() => f.links.length > 0, 'a link');
  assert.deepEqual(f.links, ['https://acme.example/docs']);
});

test('AppFrame passes a well-formed history request to onHistory, and drops a malformed one', async (t) => {
  const f = openFrame(t);
  const { port } = connect(t, f);
  port.postMessage({ t: 'history', op: 'push', state: 'a', move: 0, url: '/x' });
  port.postMessage({ t: 'history', op: 'push', state: 'a'.repeat(1025), move: 0 });
  port.postMessage({ t: 'history', op: 'replace', state: null, move: -1 });
  port.postMessage({ t: 'history', op: 'forward', move: 0 });
  port.postMessage({ t: 'history', op: 'back', move: 2 });
  port.postMessage({ t: 'app', body: { last: true } });
  await until(() => f.sent.length === 1, 'the last app body');
  assert.deepEqual(f.histories, [
    { op: 'push', state: 'a', move: 0 },
    { op: 'back', move: 2 },
  ]);
  assert.deepEqual(f.faults, []);
});

test('AppFrame without onHistory ignores a history request', async (t) => {
  const f = openFrame(t, { withHistory: false });
  const { port } = connect(t, f);
  port.postMessage({ t: 'history', op: 'push', state: 'a', move: 0 });
  port.postMessage({ t: 'app', body: { last: true } });
  await until(() => f.sent.length === 1, 'the last app body');
  assert.deepEqual(f.faults, []);
  assert.deepEqual(f.host.children, [f.iframe]);
});

test('AppFrame sendRoute posts the route to the app', async (t) => {
  const f = openFrame(t);
  const { received } = connect(t, f);
  f.frame.sendRoute(null, 0);
  f.frame.sendRoute('acme', 3);
  await until(() => received.length === 2, 'two routes');
  assert.deepEqual(received, [
    { t: 'route', state: null, move: 0 },
    { t: 'route', state: 'acme', move: 3 },
  ]);
});

test('AppFrame sendOpen posts the open request to the app, with only its fields', async (t) => {
  const f = openFrame(t);
  const { received } = connect(t, f);
  f.frame.sendOpen({ id: 1, worktree: 'W1', terminal: 'T1' });
  f.frame.sendOpen(/** @type {any} */ ({ id: 2, worktree: 'W2', terminal: null, extra: 'dropped' }));
  await until(() => received.length === 2, 'two opens');
  assert.deepEqual(received, [
    { t: 'open', id: 1, worktree: 'W1', terminal: 'T1' },
    { t: 'open', id: 2, worktree: 'W2', terminal: null },
  ]);
});

test('AppFrame sendOpen before the app listens waits on the port, after the route sent before it', async (t) => {
  const f = openFrame(t);
  f.frame.sendRoute(null, 0);
  f.frame.sendOpen({ id: 1, worktree: 'W', terminal: null });
  const { received } = connect(t, f);
  await until(() => received.length === 2, 'the route and the open');
  assert.deepEqual(received, [
    { t: 'route', state: null, move: 0 },
    { t: 'open', id: 1, worktree: 'W', terminal: null },
  ]);
});

test('AppFrame passes a well-formed openResult to onOpenResult, and drops a malformed one', async (t) => {
  const f = openFrame(t);
  const { port } = connect(t, f);
  port.postMessage({ t: 'openResult', id: 1, result: 'missing', laptop: 'other' });
  port.postMessage({ t: 'openResult', id: -1, result: 'opened' });
  port.postMessage({ t: 'openResult', id: 2, result: 'gone' });
  port.postMessage({ t: 'openResult', id: 3, result: 'cancelled' });
  port.postMessage({ t: 'app', body: { last: true } });
  await until(() => f.sent.length === 1, 'the last app body');
  assert.deepEqual(f.answers, [{ id: 1, result: 'missing' }, { id: 3, result: 'cancelled' }]);
  assert.deepEqual(f.faults, []);
});

test('AppFrame without onOpenResult ignores an openResult', async (t) => {
  const f = openFrame(t, { withOpenResult: false });
  const { port } = connect(t, f);
  port.postMessage({ t: 'openResult', id: 1, result: 'opened' });
  port.postMessage({ t: 'app', body: { last: true } });
  await until(() => f.sent.length === 1, 'the last app body');
  assert.deepEqual(f.faults, []);
  assert.deepEqual(f.host.children, [f.iframe]);
});

test('AppFrame passes deliver, setChannel and sendEnv to the app', async (t) => {
  const f = openFrame(t);
  const { received } = connect(t, f);
  const env = {
    t: 'env',
    safeArea: { top: 0, right: 0, bottom: 34, left: 0 },
    viewport: { width: 390, height: 600, offsetTop: 0, offsetLeft: 0, scale: 1 },
    layout: { width: 390, height: 844 },
    colorScheme: 'dark',
  };
  f.frame.deliver({ m: 1 });
  f.frame.setChannel(true);
  f.frame.setChannel(false);
  f.frame.sendEnv({ ...env, extra: 'dropped' });
  await until(() => received.length === 4, 'four messages');
  assert.deepEqual(received, [
    { t: 'app', body: { m: 1 } },
    { t: 'channel', state: 'up' },
    { t: 'channel', state: 'down' },
    env,
  ]);
});

test('AppFrame posts the channel state only when it changes', async (t) => {
  const f = openFrame(t);
  const { received } = connect(t, f);
  // reconnecting, connecting, handshaking, loading, ready, then reconnecting and ready again
  for (const up of [false, false, false, false, true, true, false, true]) f.frame.setChannel(up);
  f.frame.deliver({ last: true });
  await until(() => received.length === 5, 'the channel changes and the last body');
  await settle();
  assert.deepEqual(received, [
    { t: 'channel', state: 'down' },
    { t: 'channel', state: 'up' },
    { t: 'channel', state: 'down' },
    { t: 'channel', state: 'up' },
    { t: 'app', body: { last: true } },
  ]);
});

test('AppFrame destroy removes the frame, its listeners and its timer, and nothing fires afterwards', async (t) => {
  const f = openFrame(t);
  const { port, received } = connect(t, f);
  let closed = false;
  port.addEventListener('close', () => { closed = true; });

  f.frame.destroy();
  assert.deepEqual(f.host.children, []);
  assert.equal(f.win.listenerCount('message'), 0);
  assert.equal(f.iframe.listenerCount('load'), 0);
  assert.equal(f.clock.pending, 0);
  assert.equal(f.page.listeners(), 0);
  await until(() => closed, 'the channel to close');

  f.iframe.load();
  f.iframe.load();
  port.postMessage({ t: 'app', body: { late: true } });
  port.postMessage({ t: 'fault', reason: 'hash' });
  f.page.hide();
  f.page.show();
  await f.clock.advance(RUNNER_START_TIMEOUT_MS * 2);
  port.postMessage({ t: 'history', op: 'push', state: 'late', move: 0 });
  port.postMessage({ t: 'openResult', id: 1, result: 'opened' });
  f.frame.deliver({ late: true });
  f.frame.setChannel(true);
  f.frame.sendRoute('late', 0);
  f.frame.sendOpen({ id: 1, worktree: 'W', terminal: null });
  await settle();
  assert.deepEqual(f.faults, []);
  assert.deepEqual(f.sent, []);
  assert.deepEqual(f.histories, []);
  assert.deepEqual(f.answers, []);
  assert.deepEqual(received, []);
  assert.doesNotThrow(() => f.frame.destroy());
});

test('AppFrame destroyed before ready posts nothing to the frame', (t) => {
  const f = openFrame(t);
  f.frame.destroy();
  f.ready();
  assert.equal(f.frameWindow.posts.length, 0);
  assert.equal(f.win.listenerCount('message'), 0);
});
