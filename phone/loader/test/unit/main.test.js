// main.js's boot, driven in Node through a fake window, document and IndexedDB: the pairing
// link leaves the address before anything else, links opened later are stripped whatever the
// page is doing, a store that does not answer ends in "Reload this page", never a blank page,
// and time while the page is hidden never counts against it. The strip's menu reads the store
// too, and a read of its that stalls only closes it. A scripted laptop on a fake relay runs the
// handshake: what a connection records in the store, and when, and what the app frame hears
// about its channel. What needs a real browser (the runner inside the frame) is in the e2e
// suite.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { readFileSync } from 'node:fs';

import { base64urlEncode } from '../../channel/pairingLink.js';
import { RESUME_COALESCE_MS, SIGNAL_TIMEOUT_MS, STORE_TIMEOUT_MS } from '../../constants.js';
import { createWrappedPhoneKey } from '../../keys.js';
import { boot } from '../../main.js';
import { MESSAGES } from '../../messages.js';
import { validateLaptopRecord } from '../../store.js';
import { FakeClock } from '../support/fake-clock.js';
import { FakeDocument, FakeWindow } from '../support/fake-dom.js';
import { createFakeRelay } from '../support/fake-relay.js';
import { fakeSocketFactory } from '../support/fake-websocket.js';
import { quiet, until as waitFor } from '../support/helpers.js';
import { createScriptedLaptop } from '../support/scripted-laptop.js';

const vectors = JSON.parse(readFileSync(new URL('../../../test-vectors/pairing-link.json', import.meta.url), 'utf8'));
const NOW = vectors.now * 1000;
/** The loader page's address, with no fragment. */
const PAGE = vectors.loaderURL;
const [V1, V2] = vectors.valid;
const IPHONE_UA = 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.2 Mobile/15E148 Safari/604.1';

const flush = () => new Promise((resolve) => setImmediate(resolve));

/**
 * @param {() => boolean} predicate
 * @param {string} what
 */
async function until(predicate, what) {
  for (let turn = 0; turn < 1000; turn += 1) {
    if (predicate()) return;
    await flush();
  }
  assert.fail(`never saw ${what}`);
}

/** The page's window: its address, its history and whether it is framed. */
class PageWindow extends FakeWindow {
  /** @type {string[]} Each URL `history.replaceState` was given. */
  replaced = [];
  /** @type {Array<{ state: unknown, url: string }>} The tab's history entries, oldest first. */
  entries;
  /** The current entry's index in `entries`. */
  at = 0;

  /**
   * @param {string} href
   * @param {string[]} log shared with the IndexedDB fake, to see what came first
   * @param {boolean} framed
   */
  constructor(href, log, framed) {
    super();
    this.location = { href, reload() {} };
    this.entries = [{ state: null, url: href }];
    const win = this;
    // As in a browser, a write stores a copy of the state, and a write without a URL keeps
    // the address.
    this.history = {
      get state() {
        return win.entries[win.at].state;
      },
      get length() {
        return win.entries.length;
      },
      pushState: (/** @type {unknown} */ state, /** @type {string} */ _title, /** @type {string} */ url) => {
        if (url !== undefined) this.location.href = url;
        this.entries.splice(this.at + 1, Infinity, { state: structuredClone(state), url: this.location.href });
        this.at += 1;
      },
      replaceState: (/** @type {unknown} */ state, /** @type {string} */ _title, /** @type {string} */ url) => {
        log.push('replaceState');
        if (url !== undefined) {
          this.replaced.push(url);
          this.location.href = url;
        }
        this.entries[this.at] = { state: structuredClone(state), url: this.location.href };
      },
      back: () => {
        setImmediate(() => this.traverse(-1));
      },
    };
    this.self = this;
    this.top = framed ? new FakeWindow() : this;
    this.navigator = { userAgent: IPHONE_UA, maxTouchPoints: 5 };
  }

  /**
   * The browser's back (-1) or forward (1) within the page's own entries: the address follows
   * the entry, and the page gets `popstate`.
   * @param {number} delta
   */
  traverse(delta) {
    const to = this.at + delta;
    if (to < 0 || to >= this.entries.length) throw new RangeError('no such entry');
    this.at = to;
    this.location.href = this.entries[to].url;
    this.dispatchEvent(new Event('popstate'));
  }

  innerWidth = 390;
  innerHeight = 844;

  matchMedia() {
    return new EventTarget();
  }

  /** What `readEnv` reads off the safe-area probe: no insets. */
  getComputedStyle() {
    return { paddingTop: '0px', paddingRight: '0px', paddingBottom: '0px', paddingLeft: '0px' };
  }

  /**
   * Opens `href` on the page that is already open, as following a link to it does: only the
   * fragment changes, so the page does not load again. The link adds an entry with no state,
   * and the page gets `popstate`, then `hashchange`.
   * @param {string} href
   */
  follow(href) {
    this.location.href = href;
    this.entries.splice(this.at + 1, Infinity, { state: null, url: href });
    this.at += 1;
    this.dispatchEvent(new Event('popstate'));
    this.dispatchEvent(new Event('hashchange'));
  }
}

/**
 * A transaction that reads `laptops` (the stored rows): every request answers on a later
 * turn, and the transaction completes once none is left. A `put` answers too, and is recorded
 * in `writes` without changing the rows.
 * @param {any[]} laptops
 * @param {any[]} writes
 */
function answeringTransaction(laptops, writes) {
  let pending = 0;
  const tx = {
    /** @type {(() => void) | null} */
    oncomplete: null,
    onerror: null,
    onabort: null,
    abort() {},
    objectStore: () => ({
      getAllKeys: () => answer(laptops.map((row) => row.id)),
      get: (/** @type {string} */ key) => answer(laptops.find((row) => row.id === key)),
      put: (/** @type {unknown} */ value) => {
        writes.push(value);
        return answer(undefined);
      },
    }),
  };
  /** @param {unknown} result */
  const answer = (result) => {
    /** @type {any} */
    const request = { result };
    pending += 1;
    setImmediate(() => {
      request.onsuccess?.();
      pending -= 1;
      if (pending === 0) setImmediate(() => tx.oncomplete?.());
    });
    return request;
  };
  return tx;
}

/**
 * An IndexedDB whose `open` answers only when the test says so. The opened database runs each
 * transaction as `plan` says, in turn: `answer` reads `laptops` (and records each `put` in
 * `writes`), `fail` throws as a closing database does, and `stall` (also once the plan runs
 * out) starts and never finishes, as a stalled store does. `calls` records the store names and
 * mode of each transaction.
 * @param {string[]} log
 * @param {any[]} laptops the stored laptop rows
 */
function fakeIndexedDB(log, laptops) {
  /** @type {any[]} */
  const requests = [];
  /** @type {Array<'answer' | 'stall' | 'fail'>} */
  const plan = [];
  /** @type {Array<{ names: string[], mode: string }>} */
  const calls = [];
  /** @type {any[]} */
  const writes = [];
  const db = {
    /** @type {(() => void) | null} */
    onclose: null,
    onversionchange: null,
    /**
     * @param {string[]} names
     * @param {string} mode
     */
    transaction(names, mode) {
      calls.push({ names, mode });
      const how = plan.shift() ?? 'stall';
      if (how === 'fail') throw new DOMException('the database connection is closing', 'InvalidStateError');
      if (how === 'answer') return answeringTransaction(laptops, writes);
      return { objectStore: () => ({ getAllKeys: () => ({}), get: () => ({}), put: () => ({}) }), abort() {} };
    },
    close() {},
  };
  return {
    requests,
    plan,
    calls,
    writes,
    db,
    transactions: () => calls.length,
    open() {
      log.push('indexedDB.open');
      const request = {};
      requests.push(request);
      return request;
    },
    succeed() {
      requests[0].result = db;
      requests[0].onsuccess();
    },
    fail() {
      requests[0].error = new DOMException('the open failed', 'UnknownError');
      requests[0].onerror();
    },
  };
}

/**
 * A paired laptop's stored row, with a real wrapped key so the page can connect to it.
 * @param {string} laptopName
 */
async function storedLaptop(laptopName) {
  const laptopKey = new Uint8Array(randomBytes(32));
  const id = base64urlEncode(laptopKey);
  const keys = await createWrappedPhoneKey(crypto.subtle, id);
  return validateLaptopRecord({
    id,
    relay: V1.link.relay,
    room: base64urlEncode(new Uint8Array(randomBytes(32))),
    laptopKey,
    laptopName,
    phoneName: 'iPhone',
    phoneKey: keys.publicRaw,
    wrapKey: keys.wrapKey,
    wrappedKey: keys.wrappedKey,
    wrapIV: keys.wrapIV,
    pairedAt: NOW,
    lastConnectedAt: null,
  });
}

/**
 * Relay sockets that stay as the test leaves them: each records the codes `close()` was
 * called with, and `open(i)` and `signal(i, name)` play the relay's side.
 */
function relaySockets() {
  /** @type {any[]} */
  const sockets = [];
  return {
    sockets,
    /** @param {string} url */
    openSocket(url) {
      const ws = {
        url,
        binaryType: 'blob',
        readyState: 0,
        /** @type {any} */ onopen: null,
        /** @type {any} */ onmessage: null,
        onclose: null,
        onerror: null,
        /** @type {Array<number | undefined>} */ closes: [],
        send() {},
        /** @param {number} [code] */
        close(code) {
          ws.closes.push(code);
          ws.readyState = 3;
        },
      };
      sockets.push(ws);
      return ws;
    },
    /** @param {number} i */
    open(i) {
      sockets[i].readyState = 1;
      sockets[i].onopen?.({});
    },
    /**
     * @param {number} i
     * @param {string} name
     */
    signal(i, name) {
      sockets[i].onmessage?.({ data: name });
    },
  };
}

/**
 * Boots the loader on a fake page at `href`.
 * @param {{ href?: string, framed?: boolean, laptops?: any[], openSocket?: (url: string) => any,
 *   fetch?: (url: string, init: RequestInit) => Promise<any>, subtle?: SubtleCrypto }} [options]
 */
function bootPage({
  href = PAGE, framed = false, laptops = [], openSocket = () => {
    throw new TypeError('no sockets in these tests');
  }, fetch = async () => {
    throw new TypeError('no network in these tests');
  }, subtle = crypto.subtle,
} = {}) {
  /** @type {string[]} */
  const log = [];
  const win = new PageWindow(href, log, framed);
  const doc = new FakeDocument(win);
  for (const [tag, id] of [['header', 'strip'], ['main', 'screen'], ['div', 'frame-host'], ['div', 'safe-probe']]) {
    const el = doc.createElement(tag);
    el.setAttribute('id', id);
    // What `readEnv` measures the app frame's host by: the whole layout viewport.
    /** @type {any} */ (el).getBoundingClientRect = () => ({ top: 0, right: win.innerWidth, bottom: win.innerHeight, left: 0 });
    doc.body.append(el);
  }
  // ui.js builds with the global document.
  globalThis.document = /** @type {any} */ (doc);
  const clock = new FakeClock(NOW);
  const idb = fakeIndexedDB(log, laptops);
  const booted = boot(/** @type {any} */ ({
    window: win,
    document: doc,
    clock,
    indexedDB: idb,
    subtle,
    fetch,
    openSocket,
    requestAnimationFrame: (/** @type {() => void} */ callback) => setImmediate(callback),
  }));
  const screenEl = /** @type {any} */ (doc.getElementById('screen'));
  const stripEl = /** @type {any} */ (doc.getElementById('strip'));
  return {
    win,
    doc,
    strip: stripEl,
    clock,
    idb,
    log,
    booted,
    /** The `data-state` of what the screen shows, or null when it shows nothing. */
    screen: () => screenEl.children[0]?.getAttribute('data-state') ?? null,
    text: () => screenEl.textContent,
    /** The strip's laptop button, or undefined while the strip is empty. */
    stripButton: () => stripEl.children.find((/** @type {any} */ node) => node.tagName === 'button'),
    /** Whether the strip shows its laptop menu. */
    menuShown: () => [...stripEl.descendants()].some((node) => node.getAttribute('data-state') === 'lapmenu'),
    /** Whether the layer that catches taps outside the menu is in the strip. */
    catcherShown: () => [...stripEl.descendants()].some((node) => node.className === 'lapcatch'),
    /** @param {'visible' | 'hidden'} state */
    setVisibility(state) {
      doc.visibilityState = state;
      doc.dispatchEvent(new Event('visibilitychange'));
    },
  };
}

test('framed, the loader does nothing at all', async () => {
  const page = bootPage({ href: V1.url, framed: true });
  await page.booted;
  assert.deepEqual(page.log, [], 'no replaceState, no store');
  assert.equal(page.win.location.href, V1.url);
  assert.equal(page.win.listenerCount('hashchange'), 0);
  assert.equal(page.screen(), null);
});

test('a pairing link leaves the address before the store opens, and is taken once it has', async () => {
  const page = bootPage({ href: V1.url });
  assert.deepEqual(page.log, ['replaceState', 'indexedDB.open']);
  assert.deepEqual(page.win.replaced, [PAGE]);
  assert.equal(page.screen(), 'loading');
  page.idb.succeed();
  await flush();
  assert.equal(page.screen(), 'name');
  assert.ok(page.text().includes(`Found ${V1.link.name}.`));
});

test('a link opened while the store opens is stripped at once, and the latest one is taken', async () => {
  const page = bootPage();
  assert.deepEqual(page.win.replaced, [], 'no fragment, nothing to strip');
  page.win.follow(V1.url);
  assert.deepEqual(page.win.replaced, [PAGE]);
  page.win.follow(V2.url);
  assert.deepEqual(page.win.replaced, [PAGE, PAGE]);
  assert.equal(page.win.location.href, PAGE);
  assert.equal(page.screen(), 'loading');
  page.idb.succeed();
  await flush();
  assert.equal(page.screen(), 'name');
  assert.ok(page.text().includes(`Found ${V2.link.name}.`), page.text());
});

test('a fragment that is not a pairing link stays', async () => {
  const page = bootPage({ href: `${PAGE}#about` });
  page.win.follow(`${PAGE}#help`);
  assert.deepEqual(page.win.replaced, []);
  assert.equal(page.win.location.href, `${PAGE}#help`);
});

test('a store that does not open in time shows Reload; a later link is still stripped, and dropped', async () => {
  const page = bootPage({ href: V1.url });
  await page.clock.advance(STORE_TIMEOUT_MS - 1);
  assert.equal(page.screen(), 'loading');
  await page.clock.advance(1);
  await flush();
  assert.equal(page.screen(), 'reload');
  assert.ok(page.text().includes(MESSAGES.reload));

  page.win.follow(V2.url);
  assert.deepEqual(page.win.replaced, [PAGE, PAGE]);
  assert.equal(page.win.location.href, PAGE);
  page.idb.succeed();
  await flush();
  assert.equal(page.screen(), 'reload', 'neither link is acted on, and a late store changes nothing');
});

test('a store that fails to open shows Reload, and the link that waited is dropped', async () => {
  const page = bootPage({ href: V1.url });
  page.idb.fail();
  await flush();
  assert.equal(page.screen(), 'reload');
  page.win.follow(V2.url);
  assert.equal(page.win.location.href, PAGE);
  await flush();
  assert.equal(page.screen(), 'reload');
});

test('without a link, a spinner shows while the laptops are read, and a stalled read ends in Reload', async () => {
  const page = bootPage();
  page.idb.succeed();
  await flush();
  assert.equal(page.screen(), 'loading');
  await page.clock.advance(STORE_TIMEOUT_MS - 1);
  assert.equal(page.screen(), 'loading');
  await page.clock.advance(1);
  await flush();
  assert.equal(page.screen(), 'reload');
});

test('time while the page is hidden does not count against the store: a link that waits is kept', async () => {
  const page = bootPage({ href: V1.url });
  await page.clock.advance(STORE_TIMEOUT_MS - 1);
  page.setVisibility('hidden');
  await page.clock.advance(STORE_TIMEOUT_MS * 6);
  assert.equal(page.screen(), 'loading', 'iOS froze the page with the open in flight');

  // Back on the page, a fresh full STORE_TIMEOUT_MS; the store answers within it.
  page.setVisibility('visible');
  await page.clock.advance(STORE_TIMEOUT_MS - 1);
  assert.equal(page.screen(), 'loading');
  page.idb.succeed();
  await flush();
  assert.equal(page.screen(), 'name');
  assert.ok(page.text().includes(`Found ${V1.link.name}.`));
});

test('a store that never answers still shows Reload after STORE_TIMEOUT_MS of visible time', async () => {
  const page = bootPage();
  page.setVisibility('hidden');
  await page.clock.advance(STORE_TIMEOUT_MS * 2);
  page.setVisibility('visible');
  await page.clock.advance(STORE_TIMEOUT_MS - 1);
  assert.equal(page.screen(), 'loading');
  await page.clock.advance(1);
  await flush();
  assert.equal(page.screen(), 'reload');
});

/**
 * Boots on a store holding one laptop, which the page connects to, and has the relay say the
 * laptop is away, so the page sits on the offline screen with the strip naming the laptop and
 * no timer of the connection's pending.
 * @param {{ fetch?: (url: string, init: RequestInit) => Promise<any> }} [options] the presence fetch
 */
async function bootOnOfflineLaptop({ fetch } = {}) {
  const relay = relaySockets();
  const page = bootPage({ laptops: [await storedLaptop('acme-mbp')], openSocket: (url) => relay.openSocket(url), fetch });
  page.idb.plan.push('answer');
  page.idb.succeed();
  await until(() => relay.sockets.length === 1, 'the laptop\'s socket');
  relay.open(0);
  relay.signal(0, 'peer-absent');
  await until(() => page.screen() === 'offline', 'the offline screen');
  assert.ok(page.stripButton()?.textContent.includes('acme-mbp'));
  return { page, relay };
}

test('a menu read that stalls only closes the menu: the connection and the page go on', async () => {
  const { page, relay } = await bootOnOfflineLaptop();
  const reads = page.idb.transactions();
  page.stripButton().dispatchEvent(new Event('click'));
  assert.equal(page.idb.transactions(), reads + 1, 'the menu reads the laptops');
  await page.clock.advance(STORE_TIMEOUT_MS - 1);
  assert.equal(page.menuShown(), false);
  await page.clock.advance(1);
  await flush();
  assert.equal(page.screen(), 'offline', 'not Reload this page');
  assert.deepEqual(relay.sockets[0].closes, [], 'the connection was not stopped');
  assert.equal(page.stripButton()?.getAttribute('aria-expanded'), 'false');

  // The menu closed, so the next tap opens it afresh, and a read that answers shows it.
  page.idb.plan.push('answer');
  page.stripButton().dispatchEvent(new Event('click'));
  assert.equal(page.idb.transactions(), reads + 2);
  await until(() => page.menuShown(), 'the menu');
  assert.equal(page.stripButton()?.getAttribute('aria-expanded'), 'true');
  assert.equal(page.screen(), 'offline');
  assert.deepEqual(relay.sockets[0].closes, []);
});

test('a menu read that fails only closes the menu, and a store that closes still shows Reload', async () => {
  const { page, relay } = await bootOnOfflineLaptop();
  page.idb.plan.push('fail');
  page.stripButton().dispatchEvent(new Event('click'));
  await flush();
  assert.equal(page.menuShown(), false);
  assert.equal(page.screen(), 'offline');
  assert.deepEqual(relay.sockets[0].closes, []);

  // A store the browser closes is lost for good: that is Reload, through the store's onClosed.
  page.stripButton().dispatchEvent(new Event('click'));
  /** @type {any} */ (page.idb.db).onclose();
  assert.equal(page.screen(), 'reload');
  assert.deepEqual(relay.sockets[0].closes, [1000], 'the connection stops with the page');
});

test('a full screen that arrives while the menu is open closes the menu and its tap catcher', async () => {
  const { page, relay } = await bootOnOfflineLaptop();
  page.idb.plan.push('answer');
  page.stripButton().dispatchEvent(new Event('click'));
  await until(() => page.menuShown(), 'the menu');
  assert.equal(page.catcherShown(), true);

  // Another tab takes the room: the connection ends and its screen replaces the offline one.
  relay.sockets[0].onclose?.({ code: 4000 });
  await until(() => page.screen() === 'replaced', 'the replaced screen');
  assert.equal(page.menuShown(), false);
  assert.equal(page.catcherShown(), false, 'nothing is left to swallow the first tap on the new screen');
  assert.equal(page.stripButton()?.getAttribute('aria-expanded'), 'false');

  // The strip still names the laptop, and its menu opens afresh.
  page.idb.plan.push('answer');
  page.stripButton().dispatchEvent(new Event('click'));
  await until(() => page.menuShown(), 'the menu again');
  assert.equal(page.screen(), 'replaced');
});

test('a connection state that changes the screen under an open menu closes it too', async () => {
  const { page, relay } = await bootOnOfflineLaptop();
  page.idb.plan.push('answer');
  page.stripButton().dispatchEvent(new Event('click'));
  await until(() => page.menuShown(), 'the menu');

  // The laptop comes back: the handshake starts, and the connecting screen replaces offline.
  relay.signal(0, 'peer-joined');
  await until(() => page.screen() === 'connecting', 'the connecting screen');
  assert.equal(page.menuShown(), false);
  assert.equal(page.catcherShown(), false);
});

test('a key that does not unwrap shows the missing-key screen and opens no socket', async () => {
  const record = await storedLaptop('acme-mbp');
  record.wrappedKey[0] ^= 1;
  const relay = relaySockets();
  const page = bootPage({ laptops: [record], openSocket: (url) => relay.openSocket(url) });
  page.idb.plan.push('answer');
  page.idb.succeed();
  await until(() => page.screen() === 'key-missing', 'the missing-key screen');
  assert.ok(page.text().includes(MESSAGES.keyMissing('acme-mbp')));
  assert.equal(relay.sockets.length, 0);
});

test('a laptop whose stored relay links.js refuses is a damaged row: kept, never connected to, and Forget asks first', async () => {
  const record = await storedLaptop('acme-mbp');
  const relay = relaySockets();
  const net = presenceFetch();
  const page = bootPage({
    laptops: [{ ...record, relay: 'http://acme.example' }], openSocket: (url) => relay.openSocket(url), fetch: net.fetch,
  });
  page.idb.plan.push('answer');
  page.idb.succeed();
  await until(() => page.screen() === 'laptops', 'the Laptops screen');
  assert.ok(page.text().includes(MESSAGES.keyMissing('acme-mbp')));
  assert.equal(relay.sockets.length, 0, 'no socket');
  assert.equal(net.calls.length, 0, 'no presence asked for it');
  const forget = [...page.doc.body.descendants()].find((node) => node.getAttribute('aria-label') === 'Forget acme-mbp');
  forget?.dispatchEvent(new Event('click'));
  assert.equal(page.screen(), 'forget-ask');
  assert.deepEqual(page.idb.calls.map(({ mode }) => mode), ['readonly'], 'nothing is deleted without the confirmation');
});

test('a connection that cannot be built shows Reload this page, not the missing-key screen', async () => {
  // The key unwraps, but only once the test lets it, so the failure below lands on the build.
  /** @type {() => void} */
  let release = () => {};
  const unwrapped = new Promise((resolve) => {
    release = () => resolve(undefined);
  });
  const subtle = new Proxy(crypto.subtle, {
    get(target, name) {
      if (name === 'importKey') {
        return async (/** @type {any[]} */ ...args) => {
          await unwrapped;
          return /** @type {any} */ (target).importKey(...args);
        };
      }
      const value = Reflect.get(target, name);
      return typeof value === 'function' ? value.bind(target) : value;
    },
  });
  const relay = relaySockets();
  const page = bootPage({ laptops: [await storedLaptop('acme-mbp')], openSocket: (url) => relay.openSocket(url), subtle });
  page.idb.plan.push('answer');
  page.idb.succeed();
  await until(() => page.screen() === 'connecting', 'the connecting screen');
  // Building the connection fails, whatever the cause: here the relay URL cannot be built.
  const RealURL = globalThis.URL;
  globalThis.URL = /** @type {any} */ (class extends RealURL {
    constructor() {
      throw new TypeError('no URL for this test');
    }
  });
  try {
    release();
    await until(() => page.screen() !== 'connecting', 'the screen after the build');
  } finally {
    globalThis.URL = RealURL;
  }
  assert.equal(page.screen(), 'reload');
  assert.ok(page.text().includes(MESSAGES.reload));
  assert.ok(!page.text().includes(MESSAGES.keyMissing('acme-mbp')));
  assert.equal(relay.sockets.length, 0);
  assert.deepEqual(page.idb.calls.map(({ mode }) => mode), ['readonly'], 'nothing is deleted');
});

test('the connection\'s signal timeout counts only time while the page is visible', async () => {
  const relay = relaySockets();
  const page = bootPage({ laptops: [await storedLaptop('acme-mbp')], openSocket: (url) => relay.openSocket(url) });
  page.idb.plan.push('answer');
  page.idb.succeed();
  await until(() => relay.sockets.length === 1, 'the laptop\'s socket');
  relay.open(0);
  page.setVisibility('hidden');
  await page.clock.advance(SIGNAL_TIMEOUT_MS * 3);
  await flush();
  assert.deepEqual(relay.sockets[0].closes, [], 'no signal yet, but the page was hidden');
  assert.equal(relay.sockets.length, 1);
  assert.equal(page.screen(), 'connecting');
});

test('the pairing\'s signal timeout counts only time while the page is visible', async () => {
  const relay = relaySockets();
  const page = bootPage({ href: V1.url, openSocket: (url) => relay.openSocket(url) });
  page.idb.succeed();
  await flush();
  assert.equal(page.screen(), 'name');
  const form = page.doc.created.find((element) => element.tagName === 'form');
  form?.dispatchEvent(new Event('submit'));
  await waitFor(() => relay.sockets.length === 1, 'the pairing socket');
  relay.open(0);
  page.setVisibility('hidden');
  await page.clock.advance(SIGNAL_TIMEOUT_MS * 3);
  await flush();
  assert.deepEqual(relay.sockets[0].closes, [], 'no signal yet, but the page was hidden');
  assert.equal(page.screen(), 'pairing');
});

// --- presence, and a return to the page ---------------------------------------------------

/** A presence fetch whose answers the test gives, call by call. */
function presenceFetch() {
  /**
   * @type {Array<{ url: string, signal: AbortSignal | null | undefined, resolve: (value: unknown) => void,
   *   reject: (error: unknown) => void }>}
   */
  const calls = [];
  return {
    calls,
    /**
     * @param {string} url
     * @param {RequestInit} init
     */
    fetch: (url, init) => new Promise((resolve, reject) => {
      calls.push({ url, signal: init.signal, resolve, reject });
    }),
    /**
     * The calls from `from` on, by the room each asked about.
     * @param {number} from
     */
    roomsFrom: (from) => calls.slice(from).map((call) => call.url.split('/').at(-2)),
    /**
     * @param {number} i
     * @param {boolean} laptop
     */
    answer: (i, laptop) => calls[i].resolve({ status: 200, json: async () => ({ laptop }) }),
    /** @param {number} i */
    fail: (i) => calls[i].reject(new TypeError('Load failed')),
  };
}

test('a return to the page asks again for the presence the Laptops screen shows, and updates its rows in place', async () => {
  const net = presenceFetch();
  const page = bootPage({ laptops: [await storedLaptop('acme-mbp'), await storedLaptop('acme-mini')], fetch: net.fetch });
  page.idb.plan.push('answer');
  page.idb.succeed();
  await until(() => page.screen() === 'laptops' && net.calls.length === 2, 'the Laptops screen asking for presence');
  const drawn = /** @type {any} */ (page.doc.getElementById('screen')).children[0];

  // The phone locks with both requests out, and on its return both have failed.
  page.setVisibility('hidden');
  net.fail(0);
  net.fail(1);
  await until(() => page.text().split(MESSAGES.relay).length === 3, 'both rows reading Can\'t reach the relay');
  page.setVisibility('visible');
  assert.equal(net.calls.length, 4, 'one new request per laptop');
  net.answer(2, true);
  net.answer(3, false);
  await until(() => !page.text().includes(MESSAGES.relay), 'both rows updated');
  assert.ok(page.text().includes(MESSAGES.online));
  assert.ok(page.text().includes(MESSAGES.offlineRow));
  assert.equal(/** @type {any} */ (page.doc.getElementById('screen')).children[0], drawn, 'the rows changed in place');
});

test('a return to the page asks again for the presence the strip menu shows, and the menu stays open', async () => {
  const net = presenceFetch();
  const { page } = await bootOnOfflineLaptop({ fetch: net.fetch });
  page.idb.plan.push('answer');
  page.stripButton().dispatchEvent(new Event('click'));
  await until(() => page.menuShown() && net.calls.length === 1, 'the menu asking for presence');

  page.setVisibility('hidden');
  net.fail(0);
  await until(() => page.strip.textContent.includes(MESSAGES.relay), 'the menu reading Can\'t reach the relay');
  page.setVisibility('visible');
  assert.equal(net.calls.length, 2, 'a new request');
  net.answer(1, true);
  await until(() => !page.strip.textContent.includes(MESSAGES.relay), 'the menu updated');
  assert.ok(page.strip.textContent.includes(MESSAGES.online));
  assert.equal(page.menuShown(), true);
});

test('a return to the page asks again for every row, online and offline included, and the rows update in place', async () => {
  const net = presenceFetch();
  const laptops = [
    await storedLaptop('acme-mbp'), await storedLaptop('acme-mini'), await storedLaptop('acme-studio'), await storedLaptop('acme-air'),
  ];
  const page = bootPage({ laptops, fetch: net.fetch });
  page.idb.plan.push('answer');
  page.idb.succeed();
  await until(() => page.screen() === 'laptops' && net.calls.length === 4, 'the Laptops screen asking for presence');
  const drawn = /** @type {any} */ (page.doc.getElementById('screen')).children[0];
  /** @param {string} room */
  const callFor = (room) => net.calls.findIndex((call) => call.url.split('/').at(-2) === room);
  const [online, offline, relay, out] = laptops.map((laptop) => laptop.room);
  net.answer(callFor(online), true);
  net.answer(callFor(offline), false);
  net.fail(callFor(relay));
  await until(
    () => page.text().includes(MESSAGES.online) && page.text().includes(MESSAGES.offlineRow) && page.text().includes(MESSAGES.relay),
    'three rows answered',
  );
  const stillOut = net.calls[callFor(out)];

  // The phone locks for a long while. On its return, shown from the back-forward cache
  // (visibilitychange and pageshow, back to back), each row is asked again, once.
  page.setVisibility('hidden');
  await page.clock.advance(30 * 60_000);
  page.setVisibility('visible');
  page.win.dispatchEvent(Object.assign(new Event('pageshow'), { persisted: true }));
  assert.deepEqual(net.roomsFrom(4).sort(), [online, offline, relay, out].sort(), 'one new request per row');
  assert.equal(stillOut.signal?.aborted, true, 'the request still out is cancelled');
  assert.ok(page.text().includes(MESSAGES.online) && page.text().includes(MESSAGES.offlineRow), 'each row keeps its answer meanwhile');

  // The laptop that read online went to sleep; the one that read offline is back.
  /** @param {string} room */
  const newCallFor = (room) => 4 + net.roomsFrom(4).indexOf(room);
  net.answer(newCallFor(online), false);
  net.answer(newCallFor(offline), true);
  net.answer(newCallFor(relay), true);
  net.answer(newCallFor(out), true);
  await until(() => !page.text().includes(MESSAGES.relay) && page.text().split(MESSAGES.online).length === 4, 'every row updated');
  assert.equal(page.text().split(MESSAGES.offlineRow).length, 2, 'one row reads offline: the one that read online');
  assert.equal(/** @type {any} */ (page.doc.getElementById('screen')).children[0], drawn, 'the rows changed in place');
  stillOut.resolve({ status: 200, json: async () => ({ laptop: false }) });
  await flush();
  assert.equal(page.text().split(MESSAGES.offlineRow).length, 2, 'the cancelled request\'s late answer is dropped');
});

test('the two events of one return to the page ask once; a later return asks again for a request still out', async () => {
  const net = presenceFetch();
  const page = bootPage({ laptops: [await storedLaptop('acme-mbp'), await storedLaptop('acme-mini')], fetch: net.fetch });
  page.idb.plan.push('answer');
  page.idb.succeed();
  await until(() => page.screen() === 'laptops' && net.calls.length === 2, 'the Laptops screen asking for presence');
  page.setVisibility('hidden');
  net.fail(0);
  net.fail(1);
  await until(() => page.text().split(MESSAGES.relay).length === 3, 'both rows reading Can\'t reach the relay');

  // Shown from the back-forward cache: visibilitychange and pageshow, back to back.
  page.setVisibility('visible');
  page.win.dispatchEvent(Object.assign(new Event('pageshow'), { persisted: true }));
  assert.equal(net.calls.length, 4, 'one new request per row, not two');
  await page.clock.advance(RESUME_COALESCE_MS - 1);
  page.win.dispatchEvent(Object.assign(new Event('pageshow'), { persisted: true }));
  assert.equal(net.calls.length, 4, 'still one within RESUME_COALESCE_MS');
  assert.equal(net.calls[2].signal?.aborted, false);

  // A later return, with those requests still out: asked again, the old ones cancelled.
  await page.clock.advance(1);
  page.setVisibility('hidden');
  page.setVisibility('visible');
  assert.equal(net.calls.length, 6);
  assert.equal(net.calls[2].signal?.aborted, true);
  assert.equal(net.calls[3].signal?.aborted, true);
});

test('a return to the page asks again for a strip menu row that answered, once for the two events of one return', async () => {
  const net = presenceFetch();
  const { page } = await bootOnOfflineLaptop({ fetch: net.fetch });
  page.idb.plan.push('answer');
  page.stripButton().dispatchEvent(new Event('click'));
  await until(() => page.menuShown() && net.calls.length === 1, 'the menu asking for presence');
  net.answer(0, true);
  await until(() => page.strip.textContent.includes(MESSAGES.online), 'the menu reading online');
  page.setVisibility('hidden');
  await page.clock.advance(RESUME_COALESCE_MS);
  page.setVisibility('visible');
  page.win.dispatchEvent(Object.assign(new Event('pageshow'), { persisted: true }));
  assert.equal(net.calls.length, 2, 'one new request');
  assert.ok(page.strip.textContent.includes(MESSAGES.online), 'the row keeps its answer meanwhile');
  net.answer(1, false);
  await until(() => page.strip.textContent.includes(MESSAGES.offlineRow), 'the menu reading offline');
  assert.equal(page.menuShown(), true);
});

test('a return to the page asks for no presence once the menu has closed', async () => {
  const net = presenceFetch();
  const { page } = await bootOnOfflineLaptop({ fetch: net.fetch });
  page.idb.plan.push('answer');
  page.stripButton().dispatchEvent(new Event('click'));
  await until(() => page.menuShown() && net.calls.length === 1, 'the menu asking for presence');
  page.doc.dispatchEvent(Object.assign(new Event('keydown'), { key: 'Escape' }));
  assert.equal(page.menuShown(), false);
  page.setVisibility('hidden');
  page.setVisibility('visible');
  assert.equal(net.calls.length, 1);
});

// --- a connection, against a scripted laptop -----------------------------------------------

/**
 * Boots on a store holding one laptop, stored as `storedName`, that a scripted laptop on a fake
 * relay already waits for in its room. The page connects to it at once. After the store's
 * first read, each transaction runs as `plan` says.
 * @param {{ plan?: Array<'answer' | 'stall' | 'fail'>, prepare?: (laptop: any) => void, href?: string }} [options]
 *   `prepare` runs with the scripted laptop before the page boots; `href` is the page's address
 */
async function bootOnScriptedLaptop({ plan = [], prepare = () => {}, href = PAGE } = {}) {
  const relay = createFakeRelay();
  const laptop = await createScriptedLaptop({ relay });
  const id = base64urlEncode(laptop.publicKey);
  const keys = await createWrappedPhoneKey(crypto.subtle, id);
  const room = base64urlEncode(new Uint8Array(randomBytes(32)));
  const record = validateLaptopRecord({
    id,
    relay: laptop.relayOrigin,
    room,
    laptopKey: laptop.publicKey,
    laptopName: 'old-name',
    phoneName: 'iPhone',
    phoneKey: keys.publicRaw,
    wrapKey: keys.wrapKey,
    wrappedKey: keys.wrappedKey,
    wrapIV: keys.wrapIV,
    pairedAt: NOW - 86_400_000,
    lastConnectedAt: NOW - 3_600_000,
  });
  laptop.devices.set(room, { phoneKey: keys.publicRaw, deviceName: 'iPhone' });
  laptop.join(room);
  prepare(laptop);
  const page = bootPage({ href, laptops: [record], openSocket: fakeSocketFactory(relay, { origin: laptop.relayOrigin }) });
  page.idb.plan.push('answer', ...plan);
  page.idb.succeed();
  /** The store names and mode of each transaction, as `names/mode`. */
  const calls = () => page.idb.calls.map(({ names, mode }) => `${names.join('+')}/${mode}`);
  return { page, laptop, room, record, calls };
}

test('a session that ends incompatible after message 2 records nothing, though the strip shows the handshake\'s name', async () => {
  const { page, laptop, calls } = await bootOnScriptedLaptop({ prepare: (l) => l.setIncompatible('laptop') });
  await waitFor(() => page.screen() === 'update', 'the Update TBD screen');
  assert.ok(laptop.counts.ikHandshakes >= 1, 'message 2 was read');
  assert.ok(page.stripButton()?.textContent.includes('acme-mbp'), 'the strip names the laptop as its handshake did');
  await quiet();
  assert.deepEqual(calls(), ['laptops/readonly'], 'no write: lastConnectedAt and the stored name stay as they were');
  assert.deepEqual(page.idb.writes, []);
});

test('the connecting screen takes the name the handshake reports, as the strip does', async () => {
  // The laptop was renamed since the last visit: stored as old-name, it is acme-mbp now. The
  // cache read stalls, so the page stays on the connecting screen after message 2.
  const { page } = await bootOnScriptedLaptop({ plan: ['stall'] });
  await waitFor(() => page.stripButton()?.textContent.includes('acme-mbp') ?? false, 'the strip naming the laptop from the handshake');
  assert.equal(page.screen(), 'connecting');
  assert.equal(page.text(), 'Connecting to acme-mbp…');
});

/**
 * Boots on the scripted laptop and waits until the app frame runs its bundle and the page has
 * recorded the connection. The store answers the cache read (a miss), stalls the cache write
 * and answers the record of the visit. Returns the runner's end of the frame's channel, and
 * the `channel`, `env`, `route` and `open` messages it receives, with the order of the
 * `route` and `open` ones.
 * @param {import('node:test').TestContext} t
 * @param {{ href?: string }} [options] the page's address at boot
 */
async function readyWithFrame(t, { href = PAGE } = {}) {
  const env = await bootOnScriptedLaptop({ plan: ['answer', 'stall', 'answer'], href });
  const { page } = env;
  await waitFor(() => page.idb.writes.length === 1, 'the visit recorded');
  const iframe = page.doc.created.find((element) => element.tagName === 'iframe');
  assert.ok(iframe !== undefined, 'the app frame');
  // The runner's `ready`, as the sandboxed frame posts it: the page answers with the bundle
  // and the frame's end of the channel, which kept every message posted before it.
  const frameWindow = /** @type {any} */ (iframe).frameWindow;
  page.win.message({
    data: { type: 'ready', nonce: iframe.src.slice(iframe.src.indexOf('#n=') + 3) }, source: frameWindow, origin: 'null',
  });
  const port = /** @type {MessagePort} */ (frameWindow.posts[0].transfer[0]);
  t.after(() => port.close());
  /** @type {string[]} */
  const channel = [];
  /** @type {any[]} */
  const envs = [];
  /** @type {any[]} */
  const routes = [];
  /** @type {any[]} */
  const opens = [];
  /** @type {string[]} */
  const order = [];
  port.addEventListener('message', (event) => {
    if (event.data?.t === 'channel') channel.push(event.data.state);
    if (event.data?.t === 'env') envs.push(event.data);
    if (event.data?.t === 'route') routes.push(event.data);
    if (event.data?.t === 'open') opens.push(event.data);
    if (event.data?.t === 'route' || event.data?.t === 'open') order.push(event.data.t);
  });
  port.start();
  return { ...env, port, channel, envs, routes, opens, order };
}

test('only a session that reaches ready records the visit, with the handshake\'s name, after its bundle', async (t) => {
  const { page, record, calls } = await readyWithFrame(t);
  assert.deepEqual(calls(), [
    'laptops/readonly', // the laptops, at boot
    'bundles+bundleMeta/readonly', // the cache read, a miss
    'laptops+bundles+bundleMeta/readwrite', // the bundle cached
    'laptops/readwrite', // the visit, once ready
  ]);
  const [written] = page.idb.writes;
  assert.equal(written.id, record.id);
  assert.equal(written.laptopName, 'acme-mbp');
  assert.equal(written.lastConnectedAt, page.clock.now());
  assert.equal(page.stripButton()?.textContent.includes('acme-mbp'), true);
});

test('a rename after the app frame replaced the connecting screen does nothing to that screen', async (t) => {
  const { page, laptop, room } = await readyWithFrame(t);
  /** The connecting screens drawn so far. */
  const connecting = () => page.doc.created.filter((element) => element.getAttribute('data-state') === 'connecting');
  const [drawn] = connecting();
  assert.equal(connecting().length, 1);
  assert.equal(drawn.textContent, 'Connecting to acme-mbp…');

  // The laptop is renamed and comes back: the strip takes the new name from the handshake.
  laptop.setLaptopName('acme-studio');
  laptop.leave(room);
  await waitFor(() => page.strip.textContent.includes('Reconnecting'), 'the strip reading Reconnecting…');
  laptop.join(room);
  await waitFor(() => page.stripButton()?.textContent.includes('acme-studio') ?? false, 'the strip naming acme-studio');
  assert.equal(drawn.textContent, 'Connecting to acme-mbp…', 'the connecting screen that went keeps its text');
  assert.equal(connecting().length, 1, 'no connecting screen was drawn again');
});

test('a resize re-reads the environment once more and posts only what changed', async (t) => {
  const { page, envs } = await readyWithFrame(t);
  await waitFor(() => envs.length === 1, 'the first env');
  await quiet();
  // A resize whose first read shows a change, and a follow-up read that shows none: one post.
  page.win.innerHeight = 500;
  page.win.dispatchEvent(new Event('resize'));
  await waitFor(() => envs.length === 2, 'the env after the resize');
  await quiet();
  assert.equal(envs.length, 2, 'the follow-up read posted nothing new');
  assert.equal(envs[1].layout.height, 500);
  // A resize that changes nothing posts nothing.
  page.win.dispatchEvent(new Event('resize'));
  await quiet();
  assert.equal(envs.length, 2);
});

test('the app frame hears its channel go down once and come up once across a reconnect', async (t) => {
  const { page, laptop, room, channel } = await readyWithFrame(t);
  await waitFor(() => channel.length === 1, 'the first channel message');
  assert.deepEqual(channel, ['up']);

  // The laptop leaves (offline), then comes back: handshaking, then ready on the bundle the
  // frame already runs. Two states with the channel down, one message for them.
  laptop.leave(room);
  await waitFor(() => page.strip.textContent.includes('Reconnecting'), 'the strip reading Reconnecting…');
  laptop.join(room);
  await waitFor(() => channel.length > 1 && channel.at(-1) === 'up', 'the channel back up');
  await quiet();
  assert.deepEqual(channel, ['up', 'down', 'up']);
  assert.equal(page.idb.calls.filter((c) => c.mode === 'readwrite' && c.names.join() === 'laptops').length, 2, 'each ready records a visit');
});

// --- the app's history entries ---------------------------------------------------------------

/**
 * The loader's fields of the current entry, with its random page-load ID checked and set
 * aside.
 * @param {PageWindow} win
 */
function currentEntry(win) {
  const fields = /** @type {any} */ (win.history.state)?.tbdPhone;
  assert.ok(fields !== undefined, 'the entry is the loader\'s');
  assert.match(fields.doc, /^[A-Za-z0-9_-]{22}$/);
  const { doc: _doc, ...rest } = fields;
  return rest;
}

test('a frame that starts makes the current entry the laptop\'s list and sends the app its route', async (t) => {
  const { page, record, routes } = await readyWithFrame(t);
  await waitFor(() => routes.length === 1, 'the first route');
  assert.deepEqual(routes, [{ t: 'route', state: null, move: 0 }]);
  assert.deepEqual(currentEntry(page.win), { v: 1, laptop: record.id, step: 0, app: null });
  assert.equal(page.win.entries.length, 1, 'the start adds no entry');
  assert.equal(page.win.location.href, PAGE, 'nor changes the address');
});

test('the app\'s push, then the browser\'s back and forward, reach the app as routes', async (t) => {
  const { page, record, port, routes } = await readyWithFrame(t);
  port.postMessage({ t: 'history', op: 'push', state: 'acme-api', move: 0 });
  await waitFor(() => page.win.entries.length === 2, 'the pushed entry');
  assert.deepEqual(currentEntry(page.win), { v: 1, laptop: record.id, step: 1, app: 'acme-api' });
  assert.equal(page.win.location.href, PAGE);

  page.win.traverse(-1);
  await waitFor(() => routes.length === 2, 'the route after back');
  page.win.traverse(1);
  await waitFor(() => routes.length === 3, 'the route after forward');
  assert.deepEqual(routes, [
    { t: 'route', state: null, move: 0 },
    { t: 'route', state: null, move: 1 },
    { t: 'route', state: 'acme-api', move: 2 },
  ]);

  // The chevron: the loader goes back itself, and the route follows.
  port.postMessage({ t: 'history', op: 'back', move: 2 });
  await waitFor(() => routes.length === 4, 'the route after the chevron');
  assert.deepEqual(routes[3], { t: 'route', state: null, move: 4 });
  assert.equal(page.win.at, 0);
});

test('once the frame is gone, the browser\'s moves write nothing', async (t) => {
  const { page, port, routes } = await readyWithFrame(t);
  await waitFor(() => routes.length === 1, 'the first route');
  // The runner reports a bundle that would not start: the frame goes, and Reload shows.
  port.postMessage({ t: 'fault', reason: 'script' });
  await waitFor(() => page.screen() === 'reload', 'Reload this page');
  page.win.history.pushState(null, '');
  page.win.traverse(-1);
  page.win.traverse(1);
  await quiet();
  assert.deepEqual(page.win.entries.map((e) => e.state === null), [false, true], 'the entry with no state stays so');
  assert.deepEqual(routes, [{ t: 'route', state: null, move: 0 }]);
});

test('a pairing link opened under a running app leaves no state in its entry, and later moves write nothing', async (t) => {
  const { page, routes } = await readyWithFrame(t);
  await waitFor(() => routes.length === 1, 'the first route');
  page.win.follow(V2.url);
  await waitFor(() => page.screen() === 'name', 'the name screen');
  assert.equal(page.doc.getElementById('frame-host')?.children.length, 0, 'the frame is gone');
  assert.equal(page.win.location.href, PAGE, 'the link left the address');
  assert.deepEqual(page.win.entries.map((e) => e.url), [PAGE, PAGE]);
  assert.equal(page.win.history.state, null, 'and its entry holds no state');
  page.win.traverse(-1);
  page.win.traverse(1);
  await quiet();
  assert.equal(page.win.history.state, null);
  assert.equal(page.screen(), 'name');
});

// --- worktree links ----------------------------------------------------------------------------

/**
 * The element in the page's body with this `data-state`, if any: a screen, or a sheet.
 * @param {ReturnType<typeof bootPage>} page
 * @param {string} state
 * @returns {any}
 */
const shown = (page, state) => [...page.doc.body.descendants()].find((el) => el.getAttribute('data-state') === state);

/**
 * The button inside `root` whose text is `label`.
 * @param {any} root
 * @param {string} label
 * @returns {any}
 */
const button = (root, label) => [...root.descendants()].find((el) => el.tagName === 'button' && el.textContent === label);

test('a hand-off fragment leaves the address before the store opens, and with no laptops the not-paired screen shows', async () => {
  const page = bootPage({ href: `${PAGE}#open=W1&terminal=T1` });
  assert.deepEqual(page.log, ['replaceState', 'indexedDB.open']);
  assert.deepEqual(page.win.replaced, [PAGE]);
  assert.equal(page.win.location.href, PAGE);
  assert.equal(page.screen(), 'loading');
  page.idb.plan.push('answer');
  page.idb.succeed();
  await until(() => page.screen() === 'not-paired', 'the not-paired screen');
  assert.ok(page.text().startsWith("This browser isn't paired with TBD."), page.text());
  assert.deepEqual(page.win.entries, [{ state: null, url: PAGE }], 'no entry holds the link');
});

test('a hand-off fragment with a bad worktree still leaves the address, and the page routes as without one', async () => {
  const page = bootPage({ href: `${PAGE}#open=a%3Cb` });
  assert.deepEqual(page.win.replaced, [PAGE]);
  page.idb.plan.push('answer');
  page.idb.succeed();
  await until(() => page.screen() !== 'loading', 'a screen');
  assert.notEqual(page.screen(), 'not-paired');
});

/**
 * Boots with a link and no laptops, and taps Copy link on the not-paired screen. The clipboard
 * takes the text, or refuses it.
 * @param {boolean} refuse
 */
async function copyFromNotPaired(refuse) {
  const page = bootPage({ href: `${PAGE}#open=W1&terminal=T1` });
  /** @type {string[]} */
  const copied = [];
  /** @type {any} */ (page.win.navigator).clipboard = {
    writeText: async (/** @type {string} */ text) => {
      copied.push(text);
      if (refuse) throw new DOMException('not allowed', 'NotAllowedError');
    },
  };
  page.idb.plan.push('answer');
  page.idb.succeed();
  await until(() => page.screen() === 'not-paired', 'the not-paired screen');
  const screen = shown(page, 'not-paired');
  const copy = button(screen, 'Copy link');
  copy.dispatchEvent(new Event('click'));
  const field = [...screen.descendants()].find((el) => el.tagName === 'input');
  return { page, copied, copy, field };
}

const HAND_OFF = `${PAGE}#open=W1&terminal=T1`;

test('Copy link copies the link\'s hand-off address on this site, inside the tap', async () => {
  const { page, copied, copy, field } = await copyFromNotPaired(false);
  assert.deepEqual(copied, [HAND_OFF]);
  await until(() => copy.textContent === 'Copied', 'Copied');
  assert.equal(field.hidden, true);
  assert.equal(page.win.location.href, PAGE, 'copying puts nothing in the address');
});

test('a clipboard that refuses shows the hand-off address in a read-only field, selected', async () => {
  const { page, copied, copy, field } = await copyFromNotPaired(true);
  assert.deepEqual(copied, [HAND_OFF]);
  await until(() => field.hidden === false, 'the field with the address');
  assert.equal(field.value, HAND_OFF);
  assert.equal(field.readOnly, true);
  assert.equal(field.selectedAll, true);
  assert.equal(page.doc.activeElement, field);
  assert.equal(copy.textContent, 'Copy link');
});

test('Pair this browser leaves the not-paired screen for pairing', async () => {
  const page = bootPage({ href: `${PAGE}#open=W1` });
  page.idb.plan.push('answer');
  page.idb.succeed();
  await until(() => page.screen() === 'not-paired', 'the not-paired screen');
  button(shown(page, 'not-paired'), 'Pair this browser').dispatchEvent(new Event('click'));
  // The camera fails in this fake page, so the pair screen may hand over to the paste screen.
  await until(() => page.screen() === 'scan' || page.screen() === 'paste', 'the pair screen');
});

/**
 * Boots at `href` with two laptops that never connected, and returns the Laptops screen's text.
 * @param {string} href
 */
async function laptopsScreenText(href) {
  const page = bootPage({ href, laptops: [await storedLaptop('acme-mbp'), await storedLaptop('acme-mini')] });
  page.idb.plan.push('answer');
  page.idb.succeed();
  await until(() => page.screen() === 'laptops', 'the Laptops screen');
  return page.text();
}

test('with a link and several laptops none of which has connected, the Laptops screen asks to pick', async () => {
  assert.ok((await laptopsScreenText(`${PAGE}#open=W1`)).includes('Pick the laptop that has this worktree'));
});

test('without a link, the Laptops screen asks nothing', async () => {
  assert.ok(!(await laptopsScreenText(PAGE)).includes('Pick the laptop'));
});

test('with a link and several laptops, the page connects to the one that connected last', async () => {
  const mbp = { ...(await storedLaptop('acme-mbp')), lastConnectedAt: NOW - 86_400_000 };
  const mini = { ...(await storedLaptop('acme-mini')), lastConnectedAt: NOW - 60_000 };
  const studio = await storedLaptop('acme-studio');
  const relay = relaySockets();
  const page = bootPage({ href: `${PAGE}#open=W1`, laptops: [mbp, studio, mini], openSocket: (url) => relay.openSocket(url) });
  page.idb.plan.push('answer');
  page.idb.succeed();
  await until(() => relay.sockets.length === 1, 'a socket');
  assert.ok(relay.sockets[0].url.includes(mini.room), relay.sockets[0].url);
  assert.ok(page.stripButton()?.textContent.includes('acme-mini'));
});

test('a frame that starts with a link held gets it right after its first route, and no entry holds the link', async (t) => {
  const { page, record, opens, order } = await readyWithFrame(t, { href: `${PAGE}#open=W1&terminal=T1` });
  await waitFor(() => opens.length === 1, 'the open');
  assert.deepEqual(opens, [{ t: 'open', id: 1, worktree: 'W1', terminal: 'T1' }]);
  assert.deepEqual(order, ['route', 'open']);
  assert.equal(page.win.location.href, PAGE);
  // Every entry is the clean address with the loader's own fields and nothing else, so the link
  // rides in none. Field by field, not by searching the text for the IDs: the laptop's ID and the
  // page-load ID are random base64url, and either can hold `W1` or `T1` by chance.
  assert.equal(page.win.entries.length, 1, 'the start adds no entry');
  for (const entry of page.win.entries) {
    assert.equal(entry.url, PAGE, 'no entry holds the link in its address');
    assert.deepEqual(Object.keys(entry.state), ['tbdPhone'], 'no entry holds the link in its state');
    const { doc, ...fields } = entry.state.tbdPhone;
    assert.match(doc, /^[A-Za-z0-9_-]{22}$/);
    assert.deepEqual(fields, { v: 1, laptop: record.id, step: 0, app: null }, 'no entry holds the link in its state');
  }
});

test('a hand-off fragment under a running app goes to it at once, after the route of its entry, which stays the laptop\'s', async (t) => {
  const { page, record, routes, opens, order } = await readyWithFrame(t);
  await waitFor(() => routes.length === 1, 'the first route');
  page.win.follow(`${PAGE}#open=W2`);
  await waitFor(() => opens.length === 1, 'the open');
  assert.deepEqual(opens, [{ t: 'open', id: 1, worktree: 'W2', terminal: null }]);
  assert.deepEqual(order, ['route', 'route', 'open'], 'the popstate\'s route, then the link');
  assert.equal(page.win.location.href, PAGE, 'the link left the address');
  assert.deepEqual(page.win.entries.map((e) => e.url), [PAGE, PAGE]);
  assert.deepEqual(currentEntry(page.win), { v: 1, laptop: record.id, step: 1, app: null }, 'the entry keeps its state');
  assert.equal(page.doc.getElementById('frame-host')?.children.length, 1, 'the frame stays');

  // A second link replaces the first: the next ID goes out.
  page.win.follow(`${PAGE}#open=W3&terminal=T3`);
  await waitFor(() => opens.length === 2, 'the second open');
  assert.deepEqual(opens[1], { t: 'open', id: 2, worktree: 'W3', terminal: 'T3' });
});

test('a hand-off fragment under an app showing a session keeps it there: the link\'s entry takes that screen, one step on', async (t) => {
  const { page, record, port, routes, opens, order } = await readyWithFrame(t);
  await waitFor(() => routes.length === 1, 'the first route');
  port.postMessage({ t: 'history', op: 'push', state: 'acme-api', move: 0 });
  await waitFor(() => page.win.entries.length === 2, 'the pushed entry');
  page.win.follow(`${PAGE}#open=W2`);
  await waitFor(() => opens.length === 1, 'the open');
  // The route the link's popstate sends names the session that showed, not the list, so a link
  // the laptop has no worktree for leaves the user where they were.
  assert.deepEqual(routes, [{ t: 'route', state: null, move: 0 }, { t: 'route', state: 'acme-api', move: 1 }]);
  assert.deepEqual(order, ['route', 'route', 'open']);
  assert.deepEqual(page.win.entries.map((e) => e.url), [PAGE, PAGE, PAGE]);
  assert.deepEqual(currentEntry(page.win), { v: 1, laptop: record.id, step: 2, app: 'acme-api' });
});

test('a link that arrives on the pair screen of a browser with no laptop shows the not-paired screen', async () => {
  const page = bootPage();
  // The start's read, and the one the link routes with.
  page.idb.plan.push('answer', 'answer');
  page.idb.succeed();
  await until(() => page.screen() === 'scan' || page.screen() === 'paste', 'the pair screen');
  page.win.follow(`${PAGE}#open=W1`);
  await until(() => page.screen() === 'not-paired', 'the not-paired screen');
  assert.equal(page.win.location.href, PAGE);
});

test('a link that arrives on the Laptops screen routes as a fresh start: with no laptop connected yet, it asks to pick', async () => {
  const page = bootPage({ laptops: [await storedLaptop('acme-mbp'), await storedLaptop('acme-mini')] });
  page.idb.plan.push('answer', 'answer');
  page.idb.succeed();
  await until(() => page.screen() === 'laptops', 'the Laptops screen');
  assert.ok(!page.text().includes('Pick the laptop'));
  page.win.follow(`${PAGE}#open=W1`);
  await until(() => page.text().includes('Pick the laptop that has this worktree'), 'the line asking to pick');
  assert.equal(page.screen(), 'laptops');
});

test('a link that arrives during a pairing waits: the name screen stays, and the page reads nothing', async () => {
  const page = bootPage({ href: V1.url });
  page.idb.succeed();
  await until(() => page.screen() === 'name', 'the name screen');
  const reads = page.idb.transactions();
  page.win.follow(`${PAGE}#open=W1`);
  await quiet();
  assert.equal(page.screen(), 'name');
  assert.equal(page.idb.transactions(), reads);
});

test('missing shows the sheet over the app; an answer to another ID shows none, and Close ends the link', async (t) => {
  const { page, port, opens } = await readyWithFrame(t, { href: `${PAGE}#open=W1` });
  await waitFor(() => opens.length === 1, 'the open');
  // The sheet reads the laptops afresh.
  page.idb.plan.push('answer');
  port.postMessage({ t: 'openResult', id: 2, result: 'missing' });
  await quiet();
  assert.equal(shown(page, 'missing'), undefined, 'an answer to another link shows nothing');
  port.postMessage({ t: 'openResult', id: 1, result: 'missing' });
  await waitFor(() => shown(page, 'missing') !== undefined, 'the missing sheet');
  const sheet = shown(page, 'missing');
  // The only laptop is the one that answered, so the sheet has no rows.
  assert.equal(sheet.textContent, 'No such worktree on acme-mbp. It may be archived, or on another laptop.Close');
  assert.equal(page.doc.activeElement, button(sheet, 'Close'));
  assert.equal(page.doc.getElementById('frame-host')?.children.length, 1, 'the app stays under the sheet');

  button(sheet, 'Close').dispatchEvent(new Event('click'));
  assert.equal(shown(page, 'missing'), undefined);
  // The link has ended: a late answer to it shows nothing. A link sheet after it shows that
  // the answer was taken.
  page.idb.plan.push('answer');
  port.postMessage({ t: 'openResult', id: 1, result: 'missing' });
  port.postMessage({ t: 'openLink', url: 'https://acme.example/' });
  await waitFor(() => shown(page, 'link') !== undefined, 'the link sheet');
  await quiet();
  assert.equal(shown(page, 'missing'), undefined);
});

test('Escape on the missing sheet ends the link, as Close does', async (t) => {
  const { page, port, opens } = await readyWithFrame(t, { href: `${PAGE}#open=W1` });
  await waitFor(() => opens.length === 1, 'the open');
  page.idb.plan.push('answer');
  port.postMessage({ t: 'openResult', id: 1, result: 'missing' });
  await waitFor(() => shown(page, 'missing') !== undefined, 'the missing sheet');
  page.doc.dispatchEvent(Object.assign(new Event('keydown'), { key: 'Escape' }));
  assert.equal(shown(page, 'missing'), undefined);
  page.idb.plan.push('answer');
  port.postMessage({ t: 'openResult', id: 1, result: 'missing' });
  port.postMessage({ t: 'openLink', url: 'https://acme.example/' });
  await waitFor(() => shown(page, 'link') !== undefined, 'the link sheet');
  await quiet();
  assert.equal(shown(page, 'missing'), undefined);
});

test('the missing sheet closes the strip menu that is open, with its tap catcher', async (t) => {
  const { page, port, opens } = await readyWithFrame(t, { href: `${PAGE}#open=W1` });
  await waitFor(() => opens.length === 1, 'the open');
  page.idb.plan.push('answer');
  page.stripButton().dispatchEvent(new Event('click'));
  await waitFor(() => page.menuShown(), 'the strip menu');
  page.idb.plan.push('answer');
  port.postMessage({ t: 'openResult', id: 1, result: 'missing' });
  await waitFor(() => shown(page, 'missing') !== undefined, 'the missing sheet');
  assert.equal(page.menuShown(), false);
  assert.equal(page.catcherShown(), false);
  assert.equal(page.stripButton()?.getAttribute('aria-expanded'), 'false');
});

test('a missing answer while the link sheet asks about a URL waits for that sheet to close, then shows', async (t) => {
  const { page, port, opens } = await readyWithFrame(t, { href: `${PAGE}#open=W1` });
  await waitFor(() => opens.length === 1, 'the open');
  port.postMessage({ t: 'openLink', url: 'https://acme.example/' });
  await waitFor(() => shown(page, 'link') !== undefined, 'the link sheet');
  page.idb.plan.push('answer');
  port.postMessage({ t: 'openResult', id: 1, result: 'missing' });
  await quiet();
  assert.notEqual(shown(page, 'link'), undefined, 'the link sheet stays');
  assert.equal(shown(page, 'missing'), undefined);
  page.idb.plan.push('answer');
  button(shown(page, 'link'), 'Cancel').dispatchEvent(new Event('click'));
  await waitFor(() => shown(page, 'missing') !== undefined, 'the missing sheet');
  assert.equal(shown(page, 'link'), undefined);
});

test('a history replace from the app keeps the link: a later missing still shows the sheet', async (t) => {
  const { page, port, opens } = await readyWithFrame(t, { href: `${PAGE}#open=W1` });
  await waitFor(() => opens.length === 1, 'the open');
  // An event moved the app's screen, as the app does on its own.
  port.postMessage({ t: 'history', op: 'replace', state: null, move: 0 });
  page.idb.plan.push('answer');
  port.postMessage({ t: 'openResult', id: 1, result: 'missing' });
  await waitFor(() => shown(page, 'missing') !== undefined, 'the missing sheet');
});

/**
 * Checks that the app's `result` for the held link ends it: a `missing` for the same link
 * afterwards shows no sheet.
 * @param {import('node:test').TestContext} t
 * @param {'opened' | 'cancelled'} result
 */
async function answerEndsTheLink(t, result) {
  const { page, port, opens } = await readyWithFrame(t, { href: `${PAGE}#open=W1` });
  await waitFor(() => opens.length === 1, 'the open');
  port.postMessage({ t: 'openResult', id: 1, result });
  page.idb.plan.push('answer');
  port.postMessage({ t: 'openResult', id: 1, result: 'missing' });
  port.postMessage({ t: 'openLink', url: 'https://acme.example/' });
  await waitFor(() => shown(page, 'link') !== undefined, 'the link sheet');
  await quiet();
  assert.equal(shown(page, 'missing'), undefined);
}

test('opened ends the link', (t) => answerEndsTheLink(t, 'opened'));

test('cancelled ends the link', (t) => answerEndsTheLink(t, 'cancelled'));
