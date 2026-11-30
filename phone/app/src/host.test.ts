// Tests host.ts, the bundle's contract with the loader: what the runner hands the bundle
// (`phone/loader/runner.js`), what AppFrame posts to the app and accepts from it
// (`phone/loader/frame.js`), the history requests and route messages the loader's history
// module trades with the app (`phone/loader/history.js`), a link open and its answer, and that
// nothing else crosses the port either way.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { appPortMessage } from '../../loader/frame.js';
import { historyRequest } from '../../loader/history.js';
import { isPlainRecord as loaderIsPlainRecord } from '../../loader/objects.js';
import { decodeLoaderMessage, HostLink, isPlainRecord, readHost } from './host.ts';
import type { HistoryRequest, HostHandlers } from './host.ts';
import type { HostEnv } from './env.ts';
import { MAX_ROUTE_STATE_LENGTH } from './limits.ts';

const ENV: HostEnv = {
  safeArea: { top: 0, right: 0, bottom: 34, left: 0 },
  viewport: { width: 390, height: 844, offsetTop: 0, offsetLeft: 0, scale: 1 },
  layout: { width: 390, height: 844 },
  colorScheme: 'light',
};

const NOOP: HostHandlers = { onApp() {}, onChannel() {}, onEnv() {}, onSendFailed() {}, onRoute() {}, onOpen() {} };

interface FakePort {
  started: boolean;
  posted: unknown[];
  calls: string[];
  postMessage(message: unknown): void;
  start(): void;
  addEventListener(type: string, listener: (event: { data: unknown }) => void): void;
  emit(data: unknown): void;
}

/** A port that records what the link does with it, and delivers `emit`ted data to its listeners. */
function fakePort(): FakePort {
  const listeners: Array<(event: { data: unknown }) => void> = [];
  return {
    started: false,
    posted: [],
    calls: [],
    postMessage(message) { this.calls.push('postMessage'); this.posted.push(message); },
    start() { this.calls.push('start'); this.started = true; },
    addEventListener(type, listener) { this.calls.push(`addEventListener:${type}`); listeners.push(listener); },
    emit(data) { for (const listener of listeners) listener({ data }); },
  };
}

function asPort(port: object): MessagePort {
  return port as unknown as MessagePort;
}

/** Handlers that record each call as `[name, argument]`. */
function recorder(): { calls: Array<[string, unknown]>; handlers: HostHandlers } {
  const calls: Array<[string, unknown]> = [];
  return {
    calls,
    handlers: {
      onApp(body) { calls.push(['app', body]); },
      onChannel(up) { calls.push(['channel', up]); },
      onEnv(env) { calls.push(['env', env]); },
      onSendFailed(reason) { calls.push(['sendFailed', reason]); },
      onRoute(state, move) { calls.push(['route', [state, move]]); },
      onOpen(id, worktree, terminal) { calls.push(['open', [id, worktree, terminal]]); },
    },
  };
}

class Point { x = 1; }

// --- decodeLoaderMessage -----------------------------------------------------------------------

test('decodes the six loader messages', () => {
  assert.deepEqual(decodeLoaderMessage({ t: 'app', body: { kind: 'event' } }), { t: 'app', body: { kind: 'event' } });
  assert.deepEqual(decodeLoaderMessage({ t: 'channel', state: 'up' }), { t: 'channel', up: true });
  assert.deepEqual(decodeLoaderMessage({ t: 'channel', state: 'down' }), { t: 'channel', up: false });
  assert.equal(decodeLoaderMessage({ t: 'env', ...ENV })?.t, 'env');
  assert.deepEqual(decodeLoaderMessage({ t: 'sendFailed', reason: 'tooLarge' }), { t: 'sendFailed', reason: 'tooLarge' });
  assert.deepEqual(decodeLoaderMessage({ t: 'sendFailed', reason: 'offline' }), { t: 'sendFailed', reason: 'offline' });
  assert.deepEqual(decodeLoaderMessage({ t: 'route', state: null, move: 0 }), { t: 'route', state: null, move: 0 });
  assert.deepEqual(decodeLoaderMessage({ t: 'route', state: '{"screen":"session"}', move: 3 }), { t: 'route', state: '{"screen":"session"}', move: 3 });
  assert.deepEqual(decodeLoaderMessage({ t: 'open', id: 1, worktree: 'W', terminal: null }), { t: 'open', id: 1, worktree: 'W', terminal: null });
  assert.deepEqual(decodeLoaderMessage({ t: 'open', id: 2, worktree: 'W', terminal: 'T' }), { t: 'open', id: 2, worktree: 'W', terminal: 'T' });
});

const WORKTREE = '8A1E503C-B1A3-59EE-9AFE-5DE564EE906B';

test('an open message carries an id that is a non-negative safe integer, and IDs by the link rule', () => {
  const longest = 'x'.repeat(128);
  assert.deepEqual(decodeLoaderMessage({ t: 'open', id: 0, worktree: WORKTREE, terminal: longest }),
    { t: 'open', id: 0, worktree: WORKTREE, terminal: longest });
  assert.deepEqual(decodeLoaderMessage({ t: 'open', id: Number.MAX_SAFE_INTEGER, worktree: 'a_B-9', terminal: WORKTREE.toLowerCase() }),
    { t: 'open', id: Number.MAX_SAFE_INTEGER, worktree: 'a_B-9', terminal: WORKTREE.toLowerCase() });
  for (const id of [-1, 1.5, '1', null, undefined, Number.NaN, Number.POSITIVE_INFINITY, Number.MAX_SAFE_INTEGER + 1, 1n]) {
    assert.equal(decodeLoaderMessage({ t: 'open', id, worktree: WORKTREE, terminal: null }), null, `id = ${String(id)}`);
  }
  const badIDs = ['', `${longest}x`, 'a b', 'a%20b', 'a<b', 'a/b', 'a:b', 'a.b', '\u00E9', '\u212A', 'a\n', 3, true, {}, []];
  for (const worktree of [...badIDs, null, undefined]) {
    assert.equal(decodeLoaderMessage({ t: 'open', id: 1, worktree, terminal: null }), null, `worktree = ${String(worktree)}`);
  }
  for (const terminal of [...badIDs, undefined]) {
    assert.equal(decodeLoaderMessage({ t: 'open', id: 1, worktree: WORKTREE, terminal }), null, `terminal = ${String(terminal)}`);
  }
  // Every field must be there: a missing terminal is not a null one.
  assert.equal(decodeLoaderMessage({ t: 'open', worktree: WORKTREE, terminal: null }), null, 'no id');
  assert.equal(decodeLoaderMessage({ t: 'open', id: 1, terminal: null }), null, 'no worktree');
  assert.equal(decodeLoaderMessage({ t: 'open', id: 1, worktree: WORKTREE }), null, 'no terminal');
  // Rebuilt with only its known fields.
  assert.deepEqual(decodeLoaderMessage({ t: 'open', id: 3, worktree: 'W', terminal: null, state: 'x', move: 1, extra: 1 }),
    { t: 'open', id: 3, worktree: 'W', terminal: null });
});

test('a route message carries a state within the cap, or null, and a move that is a non-negative safe integer', () => {
  const longest = 'x'.repeat(MAX_ROUTE_STATE_LENGTH);
  assert.deepEqual(decodeLoaderMessage({ t: 'route', state: longest, move: Number.MAX_SAFE_INTEGER }),
    { t: 'route', state: longest, move: Number.MAX_SAFE_INTEGER });
  assert.deepEqual(decodeLoaderMessage({ t: 'route', state: '', move: 0 }), { t: 'route', state: '', move: 0 });
  for (const state of [`${longest}x`, 3, undefined, {}, [], true]) {
    assert.equal(decodeLoaderMessage({ t: 'route', state, move: 0 }), null, `state = ${String(state)}`);
  }
  assert.equal(decodeLoaderMessage({ t: 'route', move: 0 }), null, 'no state');
  for (const move of [-1, 1.5, '1', null, undefined, Number.NaN, Number.POSITIVE_INFINITY, Number.MAX_SAFE_INTEGER + 1, 1n]) {
    assert.equal(decodeLoaderMessage({ t: 'route', state: null, move }), null, `move = ${String(move)}`);
  }
  // Rebuilt with only its known fields.
  assert.deepEqual(decodeLoaderMessage({ t: 'route', state: 'a', move: 1, op: 'push', extra: 1 }), { t: 'route', state: 'a', move: 1 });
});

test("ignores the runner's own messages and malformed ones", () => {
  for (const m of [{ t: 'started' }, { t: 'fault', reason: 'hash' }, { t: 'channel', state: 'maybe' },
    { t: 'app', body: [] }, { t: 'sendFailed' }, { t: 'env', safeArea: {} }, null, 'app'])
    assert.equal(decodeLoaderMessage(m), null);
});

test('an env message is rebuilt with only its known fields', () => {
  const decoded = decodeLoaderMessage({
    t: 'env',
    safeArea: { ...ENV.safeArea, extra: 1 },
    viewport: { ...ENV.viewport, extra: 1 },
    layout: { ...ENV.layout, extra: 1 },
    colorScheme: 'light',
    extra: 1,
  });
  assert.deepEqual(decoded, { t: 'env', env: ENV });
});

test('an env message with any field missing, not a finite number, or of the wrong kind is ignored', () => {
  const groups = { safeArea: ENV.safeArea, viewport: ENV.viewport, layout: ENV.layout } as const;
  let cases = 0;
  for (const [group, fields] of Object.entries(groups)) {
    for (const field of Object.keys(fields)) {
      for (const bad of [undefined, Number.NaN, Number.POSITIVE_INFINITY, Number.NEGATIVE_INFINITY, '1', null, true, 1n]) {
        const copy: Record<string, unknown> = { ...fields };
        if (bad === undefined) delete copy[field]; else copy[field] = bad;
        assert.equal(decodeLoaderMessage({ t: 'env', ...ENV, [group]: copy }), null, `${group}.${field} = ${String(bad)}`);
        cases++;
      }
    }
  }
  assert.equal(cases, 11 * 8, 'every field of the three rectangles is tried');
  for (const group of Object.keys(groups)) {
    for (const bad of [undefined, null, [], 'x', new Point(), Object.create({ top: 0, right: 0, bottom: 0, left: 0 })]) {
      assert.equal(decodeLoaderMessage({ t: 'env', ...ENV, [group]: bad }), null, `${group} = ${String(bad)}`);
    }
  }
  for (const scheme of [undefined, 'Dark', 'auto', '', null, 1]) {
    assert.equal(decodeLoaderMessage({ t: 'env', ...ENV, colorScheme: scheme }), null, `colorScheme = ${String(scheme)}`);
  }
  assert.equal(decodeLoaderMessage({ t: 'env', ...ENV, colorScheme: 'dark' })?.t, 'env');
});

test('an env reaches the app as fresh objects, not the ones the message carried', () => {
  const message = { t: 'env', ...ENV };
  const decoded = decodeLoaderMessage(message);
  if (decoded?.t !== 'env') throw new Error('the env message did not decode');
  assert.notEqual(decoded.env.safeArea, message.safeArea);
  assert.notEqual(decoded.env.viewport, message.viewport);
  assert.notEqual(decoded.env.layout, message.layout);
});

test('an app body must be a plain record', () => {
  for (const body of [[], null, undefined, 'x', 1, new Date(0), new Map(), new Point(), Object.create({ kind: 'event' })]) {
    assert.equal(decodeLoaderMessage({ t: 'app', body }), null, String(body));
  }
  const bare = Object.assign(Object.create(null) as Record<string, unknown>, { kind: 'event' });
  assert.deepEqual(decodeLoaderMessage({ t: 'app', body: bare }), { t: 'app', body: bare });
});

test('the other messages are rebuilt with only their known fields', () => {
  assert.deepEqual(decodeLoaderMessage({ t: 'channel', state: 'up', up: false, extra: 1 }), { t: 'channel', up: true });
  assert.deepEqual(decodeLoaderMessage({ t: 'sendFailed', reason: 'offline', requestID: 'r1' }), { t: 'sendFailed', reason: 'offline' });
  const decoded = decodeLoaderMessage({ t: 'app', body: { kind: 'event' }, extra: 1 });
  assert.deepEqual(decoded, { t: 'app', body: { kind: 'event' } });
});

test('a message that is not a plain record is ignored, whatever it carries', () => {
  assert.equal(decodeLoaderMessage(Object.assign([], { t: 'channel', state: 'up' })), null);
  assert.equal(decodeLoaderMessage(Object.create({ t: 'channel', state: 'up' })), null);
  assert.equal(decodeLoaderMessage(Object.assign(new Point(), { t: 'channel', state: 'up' })), null);
  for (const m of [undefined, 1, true, 'channel', { t: 'openLink', url: 'https://acme.example/' }, { t: 'app' }, {}])
    assert.equal(decodeLoaderMessage(m), null, JSON.stringify(m) ?? String(m));
});

// --- HostLink ----------------------------------------------------------------------------------

test('starts the port and posts in the shapes the loader accepts', () => {
  const port = fakePort(); const link = new HostLink(asPort(port), NOOP);
  link.postApp({ a: 1 }); link.openLink('https://acme.example/x');
  assert.equal(port.started, true);
  assert.deepEqual(port.posted, [{ t: 'app', body: { a: 1 } }, { t: 'openLink', url: 'https://acme.example/x' }]);
});

test('the constructor listens and then starts the port, before it returns, and posts nothing', () => {
  const port = fakePort();
  new HostLink(asPort(port), NOOP);
  assert.deepEqual(port.calls, ['addEventListener:message', 'start']);
  assert.deepEqual(port.posted, []);
});

test("what the link posts is what the loader's appPortMessage accepts, unchanged", () => {
  const port = fakePort(); const link = new HostLink(asPort(port), NOOP);
  link.postApp({ kind: 'request', requestID: 'r1', method: 'sessions.subscribe', params: {} });
  link.openLink('https://acme.example/docs?q=1#top');
  assert.equal(port.posted.length, 2);
  for (const message of port.posted) assert.deepEqual(appPortMessage(message), message);
});

test('each decoded message reaches its handler, and nothing else does', () => {
  const port = fakePort(); const { calls, handlers } = recorder();
  new HostLink(asPort(port), handlers);
  port.emit({ t: 'started' });
  port.emit({ t: 'fault', reason: 'script' });
  port.emit({ t: 'channel', state: 'maybe' });
  port.emit({ t: 'app', body: [] });
  port.emit(null);
  port.emit({ t: 'app', body: { kind: 'event' } });
  port.emit({ t: 'channel', state: 'up' });
  port.emit({ t: 'env', ...ENV, extra: 1 });
  port.emit({ t: 'sendFailed', reason: 'tooLarge' });
  port.emit({ t: 'channel', state: 'down' });
  port.emit({ t: 'route', state: 'x'.repeat(MAX_ROUTE_STATE_LENGTH + 1), move: 1 });
  port.emit({ t: 'route', state: null, move: -1 });
  port.emit({ t: 'route', state: 'a', move: 2, extra: 1 });
  port.emit({ t: 'history', op: 'push', state: null, move: 0 });
  port.emit({ t: 'open', id: 4, worktree: 'a b', terminal: null });
  port.emit({ t: 'open', id: 5, worktree: 'W', terminal: 'T', extra: 1 });
  port.emit({ t: 'openResult', id: 5, result: 'opened' });
  assert.deepEqual(calls, [
    ['app', { kind: 'event' }],
    ['channel', true],
    ['env', ENV],
    ['sendFailed', 'tooLarge'],
    ['channel', false],
    ['route', ['a', 2]],
    ['open', [5, 'W', 'T']],
  ]);
  assert.deepEqual(port.posted, [], 'the link never answers the loader by itself');
});

test('postHistory posts the request with its known fields and t: history, and nothing else', () => {
  const port = fakePort(); const link = new HostLink(asPort(port), NOOP);
  const requests: HistoryRequest[] = [
    { op: 'push', state: '{"screen":"session"}', move: 0 },
    { op: 'replace', state: null, move: 4 },
    { op: 'back', move: 7 },
  ];
  for (const request of requests) link.postHistory(request);
  // A request built elsewhere may carry more than its type names; none of it goes out.
  link.postHistory({ op: 'back', move: 8, state: 'x', url: 'https://acme.example/' } as HistoryRequest);
  link.postHistory({ op: 'push', state: null, move: 9, url: 'https://acme.example/' } as HistoryRequest);
  assert.deepEqual(port.posted, [
    { t: 'history', op: 'push', state: '{"screen":"session"}', move: 0 },
    { t: 'history', op: 'replace', state: null, move: 4 },
    { t: 'history', op: 'back', move: 7 },
    { t: 'history', op: 'back', move: 8 },
    { t: 'history', op: 'push', state: null, move: 9 },
  ]);
});

test("what postHistory posts is a history request the loader's history module accepts, unchanged", () => {
  const port = fakePort(); const link = new HostLink(asPort(port), NOOP);
  const requests: HistoryRequest[] = [
    { op: 'push', state: 'x'.repeat(MAX_ROUTE_STATE_LENGTH), move: 0 },
    { op: 'replace', state: null, move: Number.MAX_SAFE_INTEGER },
    { op: 'back', move: 2 },
  ];
  for (const request of requests) link.postHistory(request);
  assert.deepEqual(port.posted.map(historyRequest), requests);
});

test('sendOpenResult posts the answer with t: openResult, and nothing else', () => {
  const port = fakePort(); const link = new HostLink(asPort(port), NOOP);
  link.sendOpenResult(1, 'opened');
  link.sendOpenResult(2, 'missing');
  link.sendOpenResult(Number.MAX_SAFE_INTEGER, 'cancelled');
  assert.deepEqual(port.posted, [
    { t: 'openResult', id: 1, result: 'opened' },
    { t: 'openResult', id: 2, result: 'missing' },
    { t: 'openResult', id: Number.MAX_SAFE_INTEGER, result: 'cancelled' },
  ]);
});

test("what sendOpenResult posts is what the loader's appPortMessage accepts, unchanged", () => {
  const port = fakePort(); const link = new HostLink(asPort(port), NOOP);
  link.sendOpenResult(0, 'opened');
  link.sendOpenResult(7, 'missing');
  link.sendOpenResult(Number.MAX_SAFE_INTEGER, 'cancelled');
  assert.equal(port.posted.length, 3);
  for (const message of port.posted) assert.deepEqual(appPortMessage(message), message);
});

// Node starts a port as soon as a `message` listener is added, so this test passes even if
// HostLink never calls `port.start()`. The fake-port call-order test above is the one that
// catches a missing start; this one checks real delivery and structured clone.
test('messages the loader posted before the bundle ran reach the app once the link starts the port', { timeout: 5_000 }, async () => {
  const { port1: loader, port2: app } = new MessageChannel();
  try {
    loader.postMessage({ t: 'started' });
    loader.postMessage({ t: 'channel', state: 'up' });
    loader.postMessage({ t: 'env', ...ENV });
    loader.postMessage({ t: 'app', body: { kind: 'event', seq: 1 } });
    const received: unknown[] = [];
    const loaderGotReply = new Promise<void>((resolve) => {
      loader.addEventListener('message', (event: MessageEvent) => { received.push(event.data); resolve(); });
      loader.start();
    });
    const { calls, handlers } = recorder();
    // A port delivers in order, so once the app body (posted last) arrives, the rest has too.
    const appGotBody = new Promise<void>((resolve) => {
      const onApp = handlers.onApp;
      handlers.onApp = (body) => { onApp(body); resolve(); };
    });
    const link = new HostLink(app, handlers);
    link.postApp({ kind: 'request', requestID: 'r1', method: 'sessions.subscribe', params: {} });
    await Promise.all([loaderGotReply, appGotBody]);
    assert.deepEqual(calls, [['channel', true], ['env', ENV], ['app', { kind: 'event', seq: 1 }]]);
    assert.deepEqual(received, [{ t: 'app', body: { kind: 'request', requestID: 'r1', method: 'sessions.subscribe', params: {} } }]);
  } finally {
    loader.close();
    app.close();
  }
});

// --- readHost ----------------------------------------------------------------------------------

test('readHost refuses a missing host and another protocol', () => {
  assert.throws(() => readHost({}), /protocol 1/);
  assert.throws(() => readHost({ tbdHost: { port: {}, protocol: 2 } }), /protocol 1/);
});

test('readHost refuses a protocol 1 host that keeps no history for the app, as an older loader hands', () => {
  const port = fakePort();
  const message = { message: 'TBD phone app: tbdHost has no history 1, so the loader is older than this app' };
  for (const history of [undefined, null, 0, 2, '1', true, {}]) {
    const tbdHost = history === undefined ? { port, protocol: 1 } : { port, protocol: 1, history };
    assert.throws(() => readHost({ tbdHost }), message, `history = ${String(history)}`);
  }
  assert.equal(readHost({ tbdHost: { port, protocol: 1, history: 1 } }).history, 1);
});

test('readHost refuses every host but a protocol 1 one with a port, with the one message', () => {
  const port = fakePort();
  const message = { message: 'TBD phone app: no tbdHost with protocol 1' };
  for (const tbdHost of [undefined, null, 1, 'host', {}, { protocol: 1 }, { port, protocol: '1' }, { port, protocol: 2 },
    { port: null, protocol: 1 }, { port: {}, protocol: 1 }, { port: 'port', protocol: 1 },
    { port: { ...port, start: undefined }, protocol: 1 },
    { port: { ...port, postMessage: undefined }, protocol: 1 },
    { port: { ...port, addEventListener: undefined }, protocol: 1 },
    { port: null, protocol: 1, history: 1 }, { port, protocol: 2, history: 1 }]) {
    assert.throws(() => readHost({ tbdHost }), message, JSON.stringify(tbdHost) ?? String(tbdHost));
  }
  assert.throws(() => readHost(globalThis), message, 'Node has no tbdHost');
});

test("readHost takes the runner's frozen, non-writable host", () => {
  const port = fakePort();
  const g = {};
  Object.defineProperty(g, 'tbdHost', {
    value: Object.freeze({ port, protocol: 1, history: 1 }), writable: false, configurable: false, enumerable: false,
  });
  const host = readHost(g);
  assert.equal(host.port, port);
  assert.equal(host.protocol, 1);
  assert.equal(host.history, 1);
  assert.deepEqual(Object.keys(host).sort(), ['history', 'port', 'protocol']);
});

test('readHost takes a real MessagePort', () => {
  const { port1, port2 } = new MessageChannel();
  try {
    assert.equal(readHost({ tbdHost: { port: port2, protocol: 1, history: 1 } }).port, port2);
  } finally {
    port1.close();
  }
});

test("isPlainRecord gives the loader's answer", () => {
  class Point { x = 1; }
  const other = vm.runInNewContext('({ literal: {}, bare: Object.create(null), list: [] })') as Record<string, unknown>;
  const values: Array<[string, unknown, boolean]> = [
    ['an object literal', { a: 1 }, true],
    ['an empty object literal', {}, true],
    ['a null-prototype object', Object.create(null), true],
    ['an array', [1, 2], false],
    ['a Date', new Date(0), false],
    ['a Map', new Map(), false],
    ['a class instance', new Point(), false],
    ['an object whose prototype is an object literal', Object.create({}), false],
    ['null', null, false],
    ['undefined', undefined, false],
    ['a number', 1, false],
    ['a string', 's', false],
    ['a boolean', true, false],
    ['a function', () => {}, false],
    ["another realm's object literal", other.literal, false],
    ["another realm's null-prototype object", other.bare, true],
    ["another realm's array", other.list, false],
  ];
  for (const [name, value, want] of values) {
    assert.equal(isPlainRecord(value), want, name);
    assert.equal(isPlainRecord(value), loaderIsPlainRecord(value), name);
  }
});
