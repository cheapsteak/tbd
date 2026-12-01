// The loader page's controller (spec section 8.1). It reads a pairing link from the address,
// opens the store, and moves between the screens of ui.js: Laptops, pairing, and one laptop's
// connection with its header strip and app frame. Which screen follows what is decided in
// views.js; the work is done by the modules it wires together. The app frame's history entries
// are history.js's: each new frame is attached to the page's history, and its requests go there.
//
// A worktree link arrives as a hand-off fragment (`#open=…`) or through Open a link… in the
// strip's menu. The page holds it in memory (openRequest.js), picks a laptop for it, and sends
// it to each app frame of that laptop after the frame's first route, until the app answers.
// When the app has no such worktree, a sheet offers the other paired laptops
// (docs/specs/2026-11-24-phone-worktree-links-design.md).

import { systemClock, withVisibleTimeout } from './clock.js';
import { LaptopConnection } from './connection.js';
import { PAIRED_GRACE_MS, STORE_TIMEOUT_MS } from './constants.js';
import { AppFrame, readEnv } from './frame.js';
import { PageHistory, windowHistory } from './history.js';
import { unwrapPhoneKeyPair } from './keys.js';
import {
  deviceNameFromUserAgent, handOffURL, hasOpenFragment, linkErrorMessage, normalizeDeviceName, openLinkErrorMessage,
  readPairingLink, readWorktreeLink, takeOpenFragment, takePairingFragment,
} from './links.js';
import { MESSAGES } from './messages.js';
import { OpenRequests } from './openRequest.js';
import { PairingError, startPairing } from './pairing.js';
import { checkPresence } from './presence.js';
import { startScanner } from './qr.js';
import { laptopIDFromKey, openStore } from './store.js';
import {
  h, renderCode, renderConfirm, renderConnecting, renderLaptops, renderLinkSheet, renderLoading, renderMenu, renderMessage,
  renderMissingSheet, renderName, renderNotPaired, renderPairStart, renderPaste, renderStrip,
} from './ui.js';
import {
  bootRoute, connectionScreen, fatalScreen, lastConnectedText, pairingFailureScreen, presenceLine, sortLaptops,
  stripReconnecting,
} from './views.js';

/** @typedef {import('./clock.js').Clock} Clock */
/** @typedef {import('./clock.js').Visibility} Visibility */
/** @typedef {import('./types.js').LaptopRecord} LaptopRecord */
/** @typedef {import('./types.js').DamagedLaptop} DamagedLaptop */
/** @typedef {import('./types.js').WebSocketLike} WebSocketLike */
/** @typedef {import('./store.js').Store} Store */
/** @typedef {import('./connection.js').ConnectionEvent} ConnectionEvent */
/** @typedef {import('./connection.js').ConnectionState} ConnectionState */
/** @typedef {import('./connection.js').FatalReason} FatalReason */
/** @typedef {import('./history.js').FrameHistory} FrameHistory */
/** @typedef {import('./pairing.js').PairingFailure} PairingFailure */
/** @typedef {import('./links.js').PairingLinkData} PairingLinkData */
/** @typedef {import('./links.js').OpenTarget} OpenTarget */
/** @typedef {import('./frame.js').OpenResult} OpenResult */
/** @typedef {import('./presence.js').FetchLike} FetchLike */
/** @typedef {import('./presence.js').PresenceChecks} PresenceChecks */
/** @typedef {import('./ui.js').RowHandle} RowHandle */

/**
 * The strip's open laptop menu. `nodes` stays empty until the laptops are read and the menu
 * is drawn; from then on its nodes stay in the strip until it closes. `recheck` asks the relay
 * for every laptop's presence again (`checkPresence`), and `abort` cancels what is still out.
 * @typedef {{ abort(): void, recheck(): void, nodes: HTMLElement[] }} Menu
 */

/**
 * A link taken out of the page's address: a pairing link, or a worktree link's target.
 * @typedef {{ kind: 'pair', link: string } | { kind: 'open', target: OpenTarget }} AddressLink
 */

/**
 * The sheet over the app frame, if one shows: the link sheet or the missing-worktree sheet. Its
 * nodes, what a dismissal (Cancel, Close, a tap on the scrim, Escape) does, what closing it
 * undoes, and how it asks for presence again on a return to the page.
 * @typedef {{ kind: 'link' | 'missing', nodes: HTMLElement[], dismiss: () => void, leave: () => void,
 *   recheck: () => void }} Sheet
 */

/**
 * Everything the page touches outside its own modules, so a test can hand in fakes.
 * @typedef {object} BootOptions
 * @property {Window} window
 * @property {Document} document
 * @property {Clock} clock
 * @property {IDBFactory} indexedDB
 * @property {SubtleCrypto} subtle
 * @property {FetchLike} fetch
 * @property {(url: string) => WebSocketLike} openSocket
 * @property {(callback: () => void) => unknown} requestAnimationFrame
 */

const RUNNER_URL = new URL('runner.html', import.meta.url).href;
// What a redraw of the Laptops screen puts the focus back on, by position.
const FOCUSABLE = 'button, input, textarea';
const RELAY_HELP = 'Check that this phone is online. If it is, the relay may be down. TBD on the laptop shows the relay status in Settings, under Phone.';

/**
 * Starts the loader. Framed by any page, it does nothing at all: it renders nothing, opens no
 * store and no socket. The page's `<meta>` policy cannot carry `frame-ancestors`, and the
 * host sends no `X-Frame-Options`, so this check is what keeps another site from driving it.
 * @param {BootOptions} options
 * @returns {Promise<void>}
 */
export async function boot(options) {
  const win = options.window;
  if (isFramed(win)) return;
  // The pairing secret, or a worktree link's IDs, leave the address bar, and the history entry,
  // before anything else. A link opened while the page is already open only changes the
  // fragment, so the page does not load again: it is taken out of the address the moment it
  // arrives, whatever the page is doing (still opening the store, or showing that the store is
  // lost), and only then does the page decide whether to act on it.
  const link = takeLinkFromAddress(win);
  /** @type {LoaderPage | null} */
  let page = null;
  win.addEventListener('hashchange', () => {
    const opened = takeLinkFromAddress(win);
    if (opened !== null && page !== null) takeAddressLink(page, opened);
  });
  page = new LoaderPage(options);
  page.showLoading();
  if (link !== null) takeAddressLink(page, link);
  let store;
  try {
    store = await withVisibleTimeout(
      openStore(options.indexedDB), STORE_TIMEOUT_MS, documentVisibility(options.document), options.clock);
  } catch {
    page.showStoreFailure();
    return;
  }
  page.start(store);
}

/**
 * Takes a pairing link (`#p=…`) or a hand-off fragment (`#open=…`) out of the page's address,
 * replacing the history entry, so neither the secret nor the worktree is left in the address
 * bar or the history. A hand-off fragment goes even when its IDs fail the rule.
 *
 * A pairing link's entry is left with no state: the page removes the app frame before it acts
 * on the link. A hand-off fragment's entry keeps its state, because the app frame stays: under
 * a running app, the `popstate` that came with the link has already made the entry this
 * laptop's, with the screen of the entry before it (history.js).
 * @param {Window} win
 * @returns {AddressLink | null} the link, or null when the address holds none to act on
 */
function takeLinkFromAddress(win) {
  const href = win.location.href;
  const pairing = takePairingFragment(href);
  if (pairing.link !== null) {
    win.history.replaceState(null, '', pairing.cleanURL);
    return { kind: 'pair', link: pairing.link };
  }
  const { request, cleanURL } = takeOpenFragment(href);
  if (cleanURL === href) return null;
  win.history.replaceState(win.history.state, '', cleanURL);
  return request === null ? null : { kind: 'open', target: request };
}

/**
 * Hands a link from the address to the page.
 * @param {LoaderPage} page
 * @param {AddressLink} link
 */
function takeAddressLink(page, link) {
  if (link.kind === 'pair') page.openLink(link.link);
  else page.openWorktree(link.target);
}

/**
 * The document's visibility, for the store timeouts, the app frame's start timeout, presence
 * requests, and the signal and handshake timeouts of a connection or a pairing: only time while
 * the page is visible counts, because iOS freezes a hidden page with its store requests, a
 * bundle starting, or a relay's answer in flight.
 * @param {Document} doc
 * @returns {Visibility}
 */
function documentVisibility(doc) {
  return {
    isVisible: () => doc.visibilityState !== 'hidden',
    onChange: (listener) => {
      doc.addEventListener('visibilitychange', listener);
      return () => doc.removeEventListener('visibilitychange', listener);
    },
  };
}

/**
 * @param {Window} win
 * @returns {boolean}
 */
function isFramed(win) {
  try {
    return win.top !== win.self;
  } catch {
    return true;
  }
}

/**
 * @param {Document} doc
 * @param {string} id
 * @returns {HTMLElement}
 */
function element(doc, id) {
  const el = doc.getElementById(id);
  if (el === null) throw new TypeError(`index.html has no #${id}`);
  return el;
}

class LoaderPage {
  #win;
  #doc;
  #clock;
  #subtle;
  #fetch;
  #openSocket;
  #raf;
  #strip;
  #screen;
  #frameHost;
  #probe;
  #visibility;
  /** The tab's history entries for app frames. */
  #history;

  /** @type {Store | null} */
  #store = null;
  /** Set once the store is lost: only "Reload this page" shows from then on. */
  #dead = false;
  /** @type {string | null} A pairing link opened before the store was open, taken once it is. */
  #queuedLink = null;
  /** Bumped by every move to another screen, so work that finishes late can tell it is stale. */
  #epoch = 0;
  /** @type {(() => void) | null} Undoes what the current screen started (scanner, presence). */
  #leaveScreen = null;
  /** @type {(() => void) | null} While the Laptops screen shows: asks for every row's presence again. */
  #recheckLaptops = null;

  /** @type {LaptopRecord | null} The laptop the strip names. */
  #current = null;
  /** @type {LaptopConnection | null} */
  #connection = null;
  /** @type {ConnectionState | null} */
  #state = null;
  /** @type {string | null} The full screen showing for the current laptop, if any. */
  #shown = null;
  /**
   * @type {((laptopName: string) => void) | null} Renames the laptop on the connecting screen;
   *   set only while that screen shows, and cleared by whatever replaces it.
   */
  #renameConnecting = null;
  /** @type {AppFrame | null} */
  #frame = null;
  /** @type {FrameHistory | null} The current frame's hold on `#history`. */
  #frameHistory = null;
  /** @type {string | null} */
  #frameSha = null;
  #envQueued = false;
  /**
   * The env last posted to the current frame, serialized; null before the first post.
   * @type {string | null}
   */
  #lastEnvKey = null;

  /** @type {Menu | null} */
  #menu = null;
  /** @type {HTMLElement[]} The strip's own nodes (its button, and "Reconnecting…"), not the menu's. */
  #stripHead = [];
  /** @type {HTMLButtonElement | null} */
  #stripButton = null;
  /** @type {Sheet | null} */
  #sheet = null;

  /** The worktree link held for the app frames, in memory only. */
  #opens = new OpenRequests();
  /**
   * @type {string | null} The laptop the held worktree link is for, or null while no laptop has
   *   been chosen for it (or none is held).
   */
  #openLaptop = null;
  /** Bumped by each missing-worktree sheet asked for, so a store read that ends late is dropped. */
  #missingAsk = 0;
  /**
   * @type {number | null} The ID of the held worktree link whose missing-worktree sheet waits for
   *   the link sheet to close, or null.
   */
  #missingAfterLink = null;

  /** @type {import('./pairing.js').PairingRun | null} */
  #pairing = null;
  /**
   * Set from the name screen until the paired laptop's connection starts or the pairing ends
   * another way (`#leave` clears it): a worktree link that arrives meanwhile waits for that laptop.
   */
  #pairingUnderway = false;

  /** @param {BootOptions} options */
  constructor(options) {
    this.#win = options.window;
    this.#doc = options.document;
    this.#clock = options.clock;
    this.#subtle = options.subtle;
    this.#fetch = options.fetch;
    this.#openSocket = options.openSocket;
    this.#raf = options.requestAnimationFrame;
    this.#strip = element(this.#doc, 'strip');
    this.#screen = element(this.#doc, 'screen');
    this.#frameHost = element(this.#doc, 'frame-host');
    this.#probe = element(this.#doc, 'safe-probe');
    this.#visibility = documentVisibility(this.#doc);
    // Made with the page, so it counts every browser move, including those while no frame runs.
    // A worktree link followed under a running app moves the browser to an entry whose address
    // still holds the link's fragment: its `popstate` comes before the `hashchange` that takes
    // the fragment out.
    this.#history = new PageHistory({
      port: windowHistory(this.#win),
      isLinkEntry: () => hasOpenFragment(this.#win.location.href),
    });

    this.#doc.addEventListener('visibilitychange', () => {
      if (this.#doc.visibilityState === 'visible') this.#resume();
    });
    // `persisted`: shown from the back-forward cache. A first load fires `pageshow` too, with
    // nothing to resume.
    this.#win.addEventListener('pageshow', (event) => {
      if (event.persisted) this.#resume();
    });
    this.#doc.addEventListener('keydown', (event) => this.#onKeyDown(event));
    const queueEnv = () => this.#queueEnv();
    this.#win.visualViewport?.addEventListener('resize', queueEnv);
    this.#win.visualViewport?.addEventListener('scroll', queueEnv);
    this.#win.addEventListener('resize', queueEnv);
    this.#win.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', queueEnv);
  }

  /** The spinner, while the store opens. */
  showLoading() {
    this.#mount(renderLoading());
  }

  /**
   * A pairing link, already taken out of the page's address. Until the store is open it
   * waits (a later link replaces it); once the store is lost it is dropped.
   * @param {string} link
   */
  openLink(link) {
    if (this.#dead) return;
    if (this.#store === null) {
      this.#queuedLink = link;
      return;
    }
    this.#takeLink(link, 'scan');
  }

  /**
   * A worktree link, already taken out of the page's address. It replaces any link held. When
   * a laptop shows, the link is for that laptop, and goes to its app at once if the app runs.
   * When none shows, the page routes again as a fresh start with a link does (`#route`): from
   * the Laptops screen, the pair screen or the not-paired screen, say. Two cases only hold it:
   * before the store is open, since the start routes then, and while a pairing is underway (the
   * name and code screens), so the user is never taken out of it, and the laptop paired gets
   * the link. Once the store is lost it is dropped.
   * @param {OpenTarget} target
   */
  openWorktree(target) {
    if (this.#dead) return;
    const laptop = this.#current;
    this.#beginOpen(target, laptop);
    if (laptop === null && this.#store !== null && !this.#pairingUnderway) this.#route();
  }

  /**
   * Runs the page on its open store: a pairing link that came first, or else the route.
   * @param {Store} store
   */
  start(store) {
    if (this.#dead) return;
    this.#store = store;
    store.onClosed = () => this.showStoreFailure();
    const link = this.#queuedLink;
    this.#queuedLink = null;
    if (link !== null) {
      this.#takeLink(link, 'scan');
      return;
    }
    this.#route();
  }

  /**
   * Where the page goes without a pairing link: by how many laptops there are, and whether a
   * worktree link is held.
   */
  async #route() {
    const list = await this.#loadLaptops();
    if (list === null) return;
    const route = bootRoute(list, { opening: this.#opens.held() !== null });
    switch (route.kind) {
      case 'connect':
        this.#connect(route.record);
        return;
      case 'pair':
        this.#showPair(null);
        return;
      case 'notPaired':
        this.#showNotPaired();
        return;
      default:
        this.#showLaptops(list, route.line === 'pick' ? MESSAGES.pickLaptop : null);
    }
  }

  // --- screens ----------------------------------------------------------------------------

  /**
   * Leaves whatever is showing: stops the connection, the frame, a pairing, the scanner and
   * any presence checks, and clears the strip.
   * @returns {number} the new epoch
   */
  #leave() {
    this.#stopConnection();
    this.#cancelPairing();
    this.#pairingUnderway = false;
    this.#current = null;
    this.#renderStrip();
    return this.#epoch;
  }

  /**
   * Shows `node` as the screen, in place of the app frame. Every screen is shown through here,
   * and a screen replaces the app: any frame is destroyed, an open strip menu closes (with the
   * layer that catches taps outside it, which would otherwise swallow the first tap on the new
   * screen), and the strip is drawn again, so nothing in the strip (such as "Reconnecting…")
   * outlives the frame it spoke for.
   * @param {HTMLElement} node
   * @param {(() => void) | null} [onLeave]
   */
  #mount(node, onLeave = null) {
    if (this.#dead) return;
    this.#renameConnecting = null;
    this.#leaveScreen?.();
    this.#leaveScreen = onLeave;
    this.#closeMenu(false);
    this.#destroyFrame();
    this.#screen.replaceChildren(node);
    this.#screen.hidden = false;
    this.#frameHost.hidden = true;
    this.#renderStrip();
  }

  /**
   * "Reload this page" for a store that cannot be opened, was lost, or stopped answering.
   * Nothing else shows after it, and a pairing link that was waiting is dropped.
   */
  showStoreFailure() {
    if (this.#dead) return;
    this.#queuedLink = null;
    this.#leave();
    this.#mount(this.#reloadScreen(null));
    this.#dead = true;
    this.#closeSheet();
  }

  /**
   * A store request, bounded by STORE_TIMEOUT_MS of time while the page is visible.
   * @template T
   * @param {(store: Store) => Promise<T>} request
   * @returns {Promise<T>}
   */
  #ask(request) {
    return withVisibleTimeout(request(/** @type {Store} */ (this.#store)), STORE_TIMEOUT_MS, this.#visibility, this.#clock);
  }

  /**
   * Every laptop, in the order the screens list them.
   * @returns {Promise<{ laptops: LaptopRecord[], damaged: DamagedLaptop[] }>}
   * @throws for a read that fails or takes longer than `#ask` allows
   */
  async #readLaptops() {
    const list = await this.#ask((store) => store.listLaptops());
    return { laptops: sortLaptops(list.laptops), damaged: list.damaged };
  }

  /**
   * Every laptop, for a screen that has nothing else to show, or null after showing the store
   * failure: a read that fails or does not answer in time ends in "Reload this page".
   * @returns {Promise<{ laptops: LaptopRecord[], damaged: DamagedLaptop[] } | null>}
   */
  async #list() {
    try {
      return await this.#readLaptops();
    } catch {
      this.showStoreFailure();
      return null;
    }
  }

  /**
   * Leaves whatever is showing for the spinner, and lists the laptops afresh.
   * @returns {Promise<{ laptops: LaptopRecord[], damaged: DamagedLaptop[] } | null>} null when
   *   the read failed (the store failure shows) or the page moved on meanwhile
   */
  async #loadLaptops() {
    const epoch = this.#leave();
    this.#mount(renderLoading());
    const list = await this.#list();
    return epoch === this.#epoch ? list : null;
  }

  // --- Laptops ----------------------------------------------------------------------------

  /** Opens the Laptops screen, listing the laptops afresh. */
  async #goLaptops() {
    const list = await this.#loadLaptops();
    if (list !== null) this.#showLaptops(list);
  }

  /**
   * @param {{ laptops: LaptopRecord[], damaged: DamagedLaptop[] }} list
   * @param {string | null} [line] heads the screen, such as why to pick a laptop
   */
  #showLaptops(list, line = null) {
    const epoch = this.#leave();
    if (this.#dead) return;
    /** @type {Map<string, RowHandle>} Each laptop's row as now drawn, by laptop ID. */
    let rowsByID = new Map();
    /** @type {IDBValidKey | null} The key of the row asking to Forget, if any. */
    let asking = null;
    /** @param {IDBValidKey | null} key */
    const ask = (key) => {
      asking = key;
      rerender();
    };
    /** @param {IDBValidKey} key the row's laptop, damaged or not */
    const forgetActions = (key) => ({
      asking: asking === key,
      onForget: () => ask(key),
      onConfirm: () => this.#forget(key, 'laptops'),
      onCancel: () => ask(null),
    });
    const build = () => {
      const now = this.#clock.now();
      const rows = [
        ...list.laptops.map((record) => ({
          name: record.laptopName,
          line: presenceLine(presence.status(record.id), record.lastConnectedAt, now, 'list'),
          onOpen: () => this.#choose(record),
          ...forgetActions(record.id),
        })),
        ...list.damaged.map((damaged) => {
          const name = damaged.laptopName ?? 'this laptop';
          return { name, line: { dot: null, text: MESSAGES.keyMissing(name) }, onOpen: null, ...forgetActions(damaged.key) };
        }),
      ];
      const drawn = renderLaptops({ rows, onPair: () => this.#goPair(null), line });
      rowsByID = new Map(list.laptops.map((record, i) => [record.id, drawn.rows[i]]));
      return drawn.root;
    };
    // Asking to Forget, and Cancel, redraw the screen: the user's own tap, not one in progress.
    const rerender = () => {
      if (epoch !== this.#epoch) return;
      const focus = this.#focusIndex(this.#screen);
      this.#screen.replaceChildren(build());
      this.#restoreFocus(this.#screen, focus);
    };
    // Each answer changes only its row's status line, in place, so a tap in progress and the
    // scroll position survive it. A return to the page asks again for every row (`#resume`),
    // so an answer from before the phone locked, or one cut short while it was locked, does
    // not stay.
    const presence = this.#watchPresence(list.laptops, {
      style: 'list',
      isCurrent: () => epoch === this.#epoch,
      rowFor: (id) => rowsByID.get(id),
    });
    this.#mount(build(), () => {
      this.#recheckLaptops = null;
      presence.abort();
    });
    this.#recheckLaptops = () => presence.recheck();
  }

  /**
   * Forgets a laptop's record, its keys and its cached bundles, after the user confirmed.
   * @param {IDBValidKey} key
   * @param {'laptops' | 'route'} then where to go next: the Laptops screen, or the pair screen
   *   when no laptop is left and the Laptops screen otherwise
   */
  async #forget(key, then) {
    const epoch = this.#leave();
    this.#mount(renderLoading());
    try {
      await this.#ask((store) => store.forgetLaptop(key));
    } catch {
      this.showStoreFailure();
      return;
    }
    if (epoch !== this.#epoch) return;
    const list = await this.#list();
    if (list === null || epoch !== this.#epoch) return;
    if (then === 'route' && list.laptops.length === 0 && list.damaged.length === 0) {
      this.#showPair(null);
    } else {
      this.#showLaptops(list);
    }
  }

  // --- pairing ----------------------------------------------------------------------------

  /** @param {string | null} error */
  #goPair(error) {
    this.#leave();
    this.#showPair(error);
  }

  /**
   * The pair screen, with the camera running. A camera that fails sends the user to the paste
   * screen with its field focused.
   * @param {string | null} error an inline message for the last scanned or opened link
   */
  #showPair(error) {
    const epoch = this.#leave();
    if (this.#dead) return;
    const { root, video } = renderPairStart({
      error,
      onCancel: () => this.#goLaptops(),
      onPaste: () => this.#showPaste(null, '', false),
    });
    this.#mount(root);
    const scanner = startScanner({
      video,
      clock: this.#clock,
      onText: (text) => {
        if (epoch === this.#epoch) this.#takeLink(text, 'scan');
      },
      onError: () => {
        if (epoch === this.#epoch) this.#showPaste(MESSAGES.camera, '', true);
      },
    });
    this.#leaveScreen = () => scanner.stop();
  }

  /**
   * @param {string | null} error
   * @param {string} value
   * @param {boolean} focus
   */
  #showPaste(error, value, focus) {
    this.#leave();
    const { root, field } = renderPaste({
      error,
      value,
      onBack: () => this.#showPair(null),
      onSubmit: (text) => this.#takeLink(text, 'paste'),
    });
    this.#mount(root);
    if (focus) field.focus();
  }

  /**
   * A scanned, pasted or opened link. A good one opens the name screen; a bad one shows why,
   * on the screen it came from.
   * @param {string} text
   * @param {'scan' | 'paste'} from
   */
  #takeLink(text, from) {
    let link;
    try {
      link = readPairingLink(text.trim(), this.#clock.now());
    } catch (error) {
      if (from === 'paste') this.#showPaste(linkErrorMessage(error), text, false);
      else this.#showPair(linkErrorMessage(error));
      return;
    }
    this.#nameNew(link);
  }

  /**
   * The name screen for a pairing link that read, with this phone's default name.
   * @param {PairingLinkData} link
   */
  #nameNew(link) {
    const nav = this.#win.navigator;
    this.#showName(link, deviceNameFromUserAgent(nav.userAgent, nav.maxTouchPoints), null);
  }

  /**
   * @param {PairingLinkData} link
   * @param {string} value
   * @param {string | null} error
   */
  #showName(link, value, error) {
    this.#leave();
    this.#pairingUnderway = true;
    const { root, field } = renderName({
      laptopName: link.fields.name,
      value,
      error,
      onBack: () => this.#showPair(null),
      onSubmit: (input) => {
        let name;
        try {
          name = normalizeDeviceName(input);
        } catch {
          this.#showName(link, input, MESSAGES.badName);
          return;
        }
        // Inside the tap, so Safari may grant it: persisted storage keeps the keys.
        try {
          this.#win.navigator.storage?.persist?.()?.catch(() => {});
        } catch {
          // Asking is best effort.
        }
        this.#pair(link, name);
      },
    });
    this.#mount(root);
    if (error !== null) field.focus();
  }

  /**
   * Pairs with the laptop, stores it, and connects to it.
   * @param {PairingLinkData} link
   * @param {string} phoneName
   */
  async #pair(link, phoneName) {
    const epoch = this.#leave();
    this.#pairingUnderway = true;
    const laptopName = link.fields.name;
    const onCancel = () => this.#goLaptops();
    this.#mount(renderCode({ laptopName, phoneName, code: null, onCancel }));
    const run = startPairing({
      link,
      deviceName: phoneName,
      openSocket: this.#openSocket,
      subtle: this.#subtle,
      visibility: this.#visibility,
      clock: this.#clock,
      onCode: (code) => {
        if (this.#pairing === run) this.#mount(renderCode({ laptopName, phoneName, code, onCancel }));
      },
    });
    this.#pairing = run;
    let result;
    try {
      result = await run.result;
    } catch (error) {
      if (this.#pairing !== run || epoch !== this.#epoch) return;
      this.#pairing = null;
      this.#pairingUnderway = false;
      const reason = error instanceof PairingError ? error.reason : 'invalid';
      this.#showPairFailure(reason, link, phoneName);
      return;
    }
    if (this.#pairing !== run || epoch !== this.#epoch) return;
    this.#pairing = null;
    /** @type {LaptopRecord} */
    const record = {
      id: laptopIDFromKey(link.laptopKey),
      relay: link.fields.relay,
      // The laptop's new room from `paired`, never the QR code's pairing room.
      room: result.room,
      laptopKey: link.laptopKey,
      laptopName: result.laptopName,
      phoneName,
      phoneKey: result.publicRaw,
      wrapKey: result.wrapKey,
      wrappedKey: result.wrappedKey,
      wrapIV: result.wrapIV,
      pairedAt: this.#clock.now(),
      lastConnectedAt: null,
    };
    try {
      await this.#ask((store) => store.putLaptop(record));
    } catch {
      this.showStoreFailure();
      return;
    }
    if (epoch !== this.#epoch) return;
    // A worktree link held for another laptop ends here, as a switch to another laptop does:
    // through Pair a laptop or a pairing link in Open a link…, the user moved to a new one. A
    // link no laptop has been chosen for, such as one that came during the pairing, goes to it.
    if (this.#openLaptop !== null && this.#openLaptop !== record.id) this.#endOpen();
    // The laptop's device link joins the new room just after `paired`, so a `peer-absent`
    // right away reads as connecting for a while, not offline.
    this.#connect(record, { pair: result.pair, absentGraceMs: PAIRED_GRACE_MS });
  }

  #cancelPairing() {
    const run = this.#pairing;
    this.#pairing = null;
    run?.cancel();
  }

  /**
   * @param {PairingFailure} reason
   * @param {PairingLinkData} link
   * @param {string} phoneName
   */
  #showPairFailure(reason, link, phoneName) {
    const screen = pairingFailureScreen(reason);
    if (screen === null) return;
    const laptop = link.fields.name;
    const bar = { title: 'Pair a laptop', left: 'Close', onLeft: () => this.#goLaptops() };
    const pairAgain = () => this.#goPair(null);
    const back = { label: 'Back to laptops', onClick: () => this.#goLaptops() };
    const retry = { label: 'Try again', kind: /** @type {const} */ ('pri'), onClick: () => this.#pair(link, phoneName) };
    switch (screen) {
      case 'denied':
        this.#mount(renderMessage({
          state: screen, tone: 'err', icon: 'x', nav: bar, title: MESSAGES.denied(laptop),
          body: 'Someone chose Deny on the laptop. If that was a mistake, pair again.',
          actions: [{ label: 'Pair again', kind: 'pri', onClick: pairAgain }, back],
        }));
        return;
      case 'expired':
        this.#mount(renderMessage({
          state: screen, tone: 'rate', icon: 'glass', nav: bar, title: MESSAGES.expired,
          body: 'A code works for 5 minutes. On the laptop, choose Pair a Phone… again to get a new one.',
          actions: [{ label: 'Scan a new code', kind: 'pri', onClick: pairAgain }],
        }));
        return;
      case 'pair-offline':
        this.#mount(renderMessage({
          state: screen, tone: 'idle', icon: 'moon', nav: bar, title: MESSAGES.offline,
          body: `${laptop} may be asleep or closed, or Phone control may be off in TBD.`,
          actions: [retry, back],
        }));
        return;
      case 'pair-relay':
        this.#mount(renderMessage({
          state: screen, tone: 'err', icon: 'wifi-off', nav: bar, title: MESSAGES.relay, body: RELAY_HELP,
          actions: [retry, back],
        }));
        return;
      default:
        this.#mount(renderMessage({
          state: screen, tone: 'err', icon: 'warn', nav: bar, title: MESSAGES.invalidCode,
          actions: [{ label: 'Scan a new code', kind: 'pri', onClick: pairAgain }],
        }));
    }
  }

  // --- one laptop -------------------------------------------------------------------------

  /**
   * Connects to a laptop: rebuilds its key, then starts its connection.
   * @param {LaptopRecord} record
   * @param {{ pair?: CryptoKeyPair, absentGraceMs?: number }} [options] `pair` straight from
   *   pairing, which saves unwrapping the key just stored
   */
  async #connect(record, { pair, absentGraceMs = 0 } = {}) {
    const epoch = this.#leave();
    this.#current = record;
    // A worktree link held goes to the laptop the page connects to.
    if (this.#opens.held() !== null) this.#openLaptop = record.id;
    this.#renderStrip();
    this.#showConnScreen('connecting');
    let keyPair = pair;
    if (keyPair === undefined) {
      try {
        keyPair = await unwrapPhoneKeyPair(this.#subtle, record.wrapKey, record);
      } catch {
        // unwrapPhoneKeyPair reports every failure as a KeyMissingError.
        if (epoch === this.#epoch) this.#showConnScreen('key-missing');
        return;
      }
      if (epoch !== this.#epoch) return;
    }
    const store = /** @type {Store} */ (this.#store);
    /** @type {LaptopConnection} */
    let connection;
    try {
      connection = new LaptopConnection({
        record,
        keyPair,
        cache: {
          get: (laptopID, sha) => store.getBundle(laptopID, sha),
          put: (bundle) => store.putBundle(bundle),
          markUsed: (laptopID, sha, at) => store.markBundleUsed(laptopID, sha, at),
        },
        openSocket: this.#openSocket,
        onEvent: (event) => this.#onConnectionEvent(connection, event),
        absentGraceMs,
        visibility: this.#visibility,
        // A reconnect under a running app finds its bundle here, and goes on without reading
        // or downloading it again; `ready` brings the app's channel back up.
        runningBundle: () => (this.#connection === connection && this.#frame !== null ? this.#frameSha : null),
        clock: this.#clock,
      });
    } catch {
      // Not a missing key: that is only a key that does not unwrap, above. A stored record's
      // relay and room are checked as it is read (`validateLaptopRecord`), so this is
      // unexpected, and a reload is the way out, never Forget.
      this.#showConnScreen('reload');
      return;
    }
    this.#connection = connection;
    connection.start();
  }

  /** Stops the connection and removes the app frame. The strip stays. */
  #stopConnection() {
    this.#epoch += 1;
    const connection = this.#connection;
    this.#connection = null;
    this.#state = null;
    this.#shown = null;
    connection?.stop();
    this.#destroyFrame();
    this.#closeMenu(false);
    this.#leaveScreen?.();
    this.#leaveScreen = null;
  }

  #destroyFrame() {
    this.#frameHistory?.detach();
    this.#frameHistory = null;
    this.#frame?.destroy();
    this.#frame = null;
    this.#frameSha = null;
    this.#closeSheet();
  }

  /**
   * @param {LaptopConnection} connection
   * @param {ConnectionEvent} event
   */
  #onConnectionEvent(connection, event) {
    if (connection !== this.#connection) return;
    switch (event.kind) {
      case 'state':
        this.#onState(event.state);
        return;
      case 'connected':
        this.#onConnected(event.laptopName);
        return;
      case 'bundle':
        this.#onBundle(connection, event.sha256, event.text);
        return;
      case 'app':
        // Passed on as it came: a body can carry its own `__proto__` key, so it is never copied.
        this.#frame?.deliver(event.body);
        return;
      case 'fatal':
        this.#endConnection(fatalScreen(event.reason), event.reason);
    }
  }

  /** @param {ConnectionState} state */
  #onState(state) {
    this.#state = state;
    if (state === 'ready') this.#recordConnection();
    if (state === 'replaced') {
      // Another tab of this page took the room. The connection has ended, so the frame goes.
      this.#endConnection('replaced');
      return;
    }
    if (this.#frame !== null) {
      this.#frame.setChannel(state === 'ready');
      this.#renderStrip();
      return;
    }
    const screen = connectionScreen(state);
    if (screen !== null) this.#showConnScreen(screen);
  }

  /**
   * The handshake named the laptop: the strip, and the connecting screen if it shows, take the
   * name at once. (The connecting screen is not drawn again for each state that keeps it, so
   * it is renamed in place.) Nothing is stored yet, since the session may still end
   * `incompatible` or in a protocol error.
   * @param {string} laptopName
   */
  #onConnected(laptopName) {
    const current = this.#current;
    if (current === null) return;
    this.#current = { ...current, laptopName };
    this.#renderStrip();
    this.#renameConnecting?.(laptopName);
  }

  /**
   * The connection reached `ready`: it records the visit, and the name the handshake reported,
   * in the laptop's record. Only a session that got this far counts as connected.
   */
  #recordConnection() {
    const current = this.#current;
    if (current === null) return;
    const lastConnectedAt = this.#clock.now();
    this.#current = { ...current, lastConnectedAt };
    const { laptopName } = current;
    // Recording the visit is not worth failing a working connection over.
    /** @type {Store} */ (this.#store).touchLaptop(current.id, { lastConnectedAt, laptopName }).catch(() => {});
  }

  /**
   * @param {LaptopConnection} connection
   * @param {string} sha256
   * @param {string} text
   */
  #onBundle(connection, sha256, text) {
    // Defence in depth: `runningBundle` normally stops the bundle the frame runs from coming again.
    if (this.#frame !== null && this.#frameSha === sha256) return;
    this.#destroyFrame();
    this.#leaveScreen?.();
    this.#leaveScreen = null;
    this.#shown = null;
    this.#renameConnecting = null;
    this.#screen.replaceChildren();
    this.#screen.hidden = true;
    this.#frameHost.hidden = false;
    this.#lastEnvKey = null;
    // Events come only from the current connection, so `#current` is its laptop.
    const laptopID = /** @type {LaptopRecord} */ (this.#current).id;
    const frame = new AppFrame({
      host: this.#frameHost,
      runnerURL: RUNNER_URL,
      text,
      sha256,
      sendApp: (body) => connection.sendApp(/** @type {Record<string, unknown>} */ (body)),
      onOpenLink: (url) => this.#showLinkSheet(url),
      onHistory: (request) => this.#frameHistory?.apply(request),
      onOpenResult: (answer) => this.#onOpenResult(laptopID, answer),
      onFault: () => this.#endConnection('reload'),
      visibility: this.#visibility,
      clock: this.#clock,
    });
    this.#frame = frame;
    // The frame opens on the screen of the entry the browser is on, and then gets any worktree
    // link held: a reload, a new bundle and a retry each send it again. Both wait on the port
    // until the app listens.
    this.#frameHistory = this.#history.attach(laptopID, (state, move) => frame.sendRoute(state, move));
    this.#frameSha = sha256;
    this.#sendOpen();
    this.#renderStrip();
    this.#sendEnv();
  }

  /**
   * Ends the current laptop's connection, if it has not ended itself, removes the app frame
   * and shows `screen`.
   * @param {'replaced' | 'update' | 'reload' | 'removed'} screen
   * @param {FatalReason} [reason]
   */
  #endConnection(screen, reason) {
    const connection = this.#connection;
    this.#connection = null;
    connection?.stop();
    this.#destroyFrame();
    this.#showConnScreen(screen, reason);
  }

  /** Tries the current laptop again from the start. */
  #retry() {
    const current = this.#current;
    if (current !== null) this.#connect(current);
  }

  /**
   * One of the current laptop's full screens, under the header strip.
   * @param {'connecting' | 'offline' | 'relay' | 'replaced' | 'update' | 'reload' | 'removed' | 'key-missing'} screen
   * @param {FatalReason} [reason]
   */
  #showConnScreen(screen, reason) {
    const current = this.#current;
    if (current === null || this.#dead) return;
    if (screen === this.#shown && screen === 'connecting') return;
    this.#shown = screen;
    const name = current.laptopName;
    const switchLaptop = { label: 'Switch laptop', onClick: () => this.#goLaptops() };
    const tryAgain = { label: 'Try again', kind: /** @type {const} */ ('pri'), onClick: () => this.#retry() };
    switch (screen) {
      case 'connecting': {
        const { root, setName } = renderConnecting({ laptopName: name });
        this.#mount(root);
        this.#renameConnecting = setName;
        return;
      }
      case 'offline': {
        const last = lastConnectedText(current.lastConnectedAt, this.#clock.now());
        this.#mount(renderMessage({
          state: screen, tone: 'idle', icon: 'moon', title: MESSAGES.offline,
          body: last === null
            ? `${name} may be asleep or closed, or Phone control may be off in TBD.`
            : `${name} last connected ${last}. It may be asleep or closed, or Phone control may be off in TBD.`,
          actions: [tryAgain, switchLaptop],
        }));
        return;
      }
      case 'relay':
        this.#mount(renderMessage({
          state: screen, tone: 'err', icon: 'wifi-off', title: MESSAGES.relay, body: RELAY_HELP,
          actions: [tryAgain, switchLaptop],
        }));
        return;
      case 'replaced':
        this.#mount(renderMessage({
          state: screen, tone: 'idle', icon: 'swap', title: MESSAGES.replaced,
          actions: [{ label: 'Reconnect', kind: 'pri', onClick: () => this.#retry() }, switchLaptop],
        }));
        return;
      case 'update':
        this.#mount(renderMessage({
          state: screen, tone: 'rate', icon: 'download', title: MESSAGES.updateTBD,
          body: ['This page is newer than TBD on ', name, '. On the laptop, run ', h('code', null, 'tbd update'), ', then try again.'],
          actions: [tryAgain, switchLaptop],
        }));
        return;
      case 'reload':
        this.#mount(this.#reloadScreen(reason === 'incompatibleLoader' ? name : null));
        return;
      case 'removed':
      case 'key-missing':
        this.#showForgetScreen(screen, current, false);
    }
  }

  /**
   * "This phone was removed from …" or the missing-key screen, each with Forget behind a
   * confirmation.
   * @param {'removed' | 'key-missing'} screen
   * @param {LaptopRecord} current
   * @param {boolean} asking
   */
  #showForgetScreen(screen, current, asking) {
    const name = current.laptopName;
    const ask = asking
      ? renderConfirm({
        name,
        onForget: () => this.#forget(current.id, 'route'),
        onCancel: () => this.#showForgetScreen(screen, current, false),
      })
      : null;
    const actions = [
      { label: `Forget ${name}`, kind: /** @type {const} */ ('danger'), onClick: () => this.#showForgetScreen(screen, current, true) },
      { label: 'Back to laptops', onClick: () => this.#goLaptops() },
    ];
    this.#mount(screen === 'removed'
      ? renderMessage({
        state: screen, tone: 'err', icon: 'x', title: MESSAGES.removed(name),
        body: 'Someone chose Revoke for this phone in TBD Settings on the laptop. Forget the laptop here. To use it again, pair again.',
        actions, ask,
      })
      : renderMessage({ state: screen, tone: 'err', icon: 'warn', title: MESSAGES.keyMissing(name), actions, ask }));
  }

  /**
   * @param {string | null} newerLaptop the laptop whose TBD is newer than this page, if that
   *   is the reason
   */
  #reloadScreen(newerLaptop) {
    return renderMessage({
      state: 'reload', tone: 'work', icon: 'refresh', title: MESSAGES.reload,
      body: newerLaptop === null ? null : `TBD on ${newerLaptop} is newer than this page. Reload to get the new page.`,
      actions: [{ label: 'Reload', kind: 'pri', onClick: () => this.#win.location.reload() }],
    });
  }

  // --- the header strip and its menu ------------------------------------------------------

  /**
   * Draws the strip's own nodes: the laptop's name and "Reconnecting…" while the frame waits
   * for its channel. An open menu after them keeps its nodes, so a tap on it, its focus and
   * its scroll position survive a redraw.
   */
  #renderStrip() {
    const current = this.#current;
    if (current === null) {
      this.#strip.hidden = true;
      this.#strip.replaceChildren();
      this.#stripHead = [];
      this.#stripButton = null;
      return;
    }
    const { nodes, button } = renderStrip({
      laptopName: current.laptopName,
      reconnecting: stripReconnecting(this.#frame !== null, this.#state),
      expanded: this.#menu !== null && this.#menu.nodes.length > 0,
      onToggle: () => (this.#menu === null ? this.#openMenu() : this.#closeMenu(true)),
    });
    const refocus = this.#stripButton !== null && this.#doc.activeElement === this.#stripButton;
    for (const node of this.#stripHead) node.remove();
    this.#strip.prepend(...nodes);
    this.#stripHead = nodes;
    this.#stripButton = button;
    this.#strip.hidden = false;
    if (refocus) button.focus();
  }

  async #openMenu() {
    const current = this.#current;
    if (current === null || this.#menu !== null) return;
    /** @type {Menu} */
    const menu = { abort: () => {}, recheck: () => {}, nodes: [] };
    this.#menu = menu;
    let list;
    try {
      list = await this.#readLaptops();
    } catch {
      // The menu is a convenience over a working app, so a read that fails or stalls only
      // closes it. A store that is really lost has already said so through `onClosed`.
      if (this.#menu === menu) this.#closeMenu(false);
      return;
    }
    if (this.#menu !== menu) return;
    // The current laptop, as this page knows it now, in place of its stored row.
    const laptops = list.laptops.map((record) => (record.id === current.id && this.#current !== null ? this.#current : record));
    const now = this.#clock.now();
    const { nodes, items, rows } = renderMenu({
      laptops: laptops.map((record) => ({
        name: record.laptopName,
        line: presenceLine(undefined, record.lastConnectedAt, now, 'menu'),
        current: record.id === current.id,
        onPick: () => this.#pick(record),
      })),
      onPair: () => this.#goPair(null),
      onOpenLink: () => {
        const laptop = this.#current;
        if (laptop !== null) this.#showOpenPaste(laptop, null, '');
      },
      onManage: () => this.#goLaptops(),
      onDismiss: () => this.#closeMenu(true),
    });
    menu.nodes = nodes;
    this.#strip.append(...nodes);
    this.#renderStrip();
    // Each answer changes only its item's status line, in place, so a tap on the menu is
    // never lost to a redraw. A return to the page asks again, as the Laptops screen does.
    const rowsByID = new Map(laptops.map((record, i) => [record.id, rows[i]]));
    const presence = this.#watchPresence(laptops, {
      style: 'menu',
      isCurrent: () => this.#menu === menu,
      rowFor: (id) => rowsByID.get(id),
    });
    menu.recheck = () => presence.recheck();
    menu.abort = () => presence.abort();
    items[0]?.focus();
  }

  /**
   * Asks the relay for each laptop's presence, from its endpoint and never a socket, so a
   * status check never knocks another tab off its room. Each answer goes to its row's status
   * line, in `style`, while `isCurrent()` holds: the Laptops screen or the menu that asked
   * still shows.
   * @param {ReadonlyArray<LaptopRecord>} laptops
   * @param {{ style: 'list' | 'menu', isCurrent: () => boolean, rowFor: (id: string) => RowHandle | undefined }} options
   * @returns {PresenceChecks}
   */
  #watchPresence(laptops, { style, isCurrent, rowFor }) {
    return checkPresence(laptops, {
      fetch: this.#fetch,
      visibility: this.#visibility,
      clock: this.#clock,
      onResult: (id, status) => {
        if (!isCurrent()) return;
        const record = laptops.find((laptop) => laptop.id === id);
        if (record === undefined) return;
        rowFor(id)?.setLine(presenceLine(status, record.lastConnectedAt, this.#clock.now(), style));
      },
    });
  }

  /** @param {boolean} refocus whether to put the focus back on the strip's button */
  #closeMenu(refocus) {
    const menu = this.#menu;
    if (menu === null) return;
    this.#menu = null;
    menu.abort();
    for (const node of menu.nodes) node.remove();
    this.#renderStrip();
    if (refocus) this.#stripButton?.focus();
  }

  /** @param {LaptopRecord} record */
  #pick(record) {
    if (record.id === this.#current?.id) {
      this.#closeMenu(true);
      return;
    }
    this.#choose(record);
  }

  /**
   * The user picked a laptop, on the Laptops screen or in the strip's menu. A move to another
   * laptop than the one a held worktree link is for is a switch, and ends the link; a link that
   * no laptop has been chosen for yet goes to the laptop picked.
   * @param {LaptopRecord} record
   */
  #choose(record) {
    if (this.#openLaptop !== null && this.#openLaptop !== record.id) this.#endOpen();
    this.#connect(record);
  }

  // --- worktree links ---------------------------------------------------------------------

  /**
   * Holds a worktree link for `laptop`, in place of any link held, and sends it to the app if
   * the app runs. A missing-worktree sheet about the link it replaces closes.
   * @param {OpenTarget} target
   * @param {LaptopRecord | null} laptop the laptop the link is for, or null while none is chosen
   */
  #beginOpen(target, laptop) {
    this.#opens.begin(target.worktree, target.terminal);
    this.#openLaptop = laptop?.id ?? null;
    if (this.#sheet?.kind === 'missing') this.#closeSheet();
    this.#sendOpen();
  }

  /**
   * Sends the held worktree link to the app frame, if one runs. A frame's first route has gone
   * out by the time the frame is set, so the link always follows it.
   */
  #sendOpen() {
    const open = this.#opens.forFrame();
    if (open !== null && this.#frame !== null) this.#frame.sendOpen(open);
  }

  /** Drops the held worktree link. */
  #endOpen() {
    this.#opens.end();
    this.#openLaptop = null;
  }

  /**
   * The app's answer to a worktree link. An answer to a link that is not the one held is
   * dropped. `opened` and `cancelled` end the link; `missing` shows the other laptops.
   * @param {string} laptopID the laptop whose app answered
   * @param {{ id: number, result: OpenResult }} answer
   */
  #onOpenResult(laptopID, { id, result }) {
    const outcome = this.#opens.answer(id, result, laptopID);
    if (outcome === 'done') this.#openLaptop = null;
    else if (outcome === 'missing') this.#showMissingSheet();
  }

  /**
   * The sheet for a worktree the current laptop does not have, drawn by the page because it
   * owns the list of laptops: every other paired laptop, read afresh, with its status as the
   * strip's menu shows it, and "Not here" on one that already answered so. A tap on a laptop
   * switches to it and keeps the link; Close, the scrim and Escape end the link. A store read
   * that fails still shows the sheet, with no laptops.
   *
   * It closes an open strip menu. While the link sheet asks about a URL the user tapped in the
   * app, it waits, and shows once that sheet closes, if the link is still held then.
   */
  async #showMissingSheet() {
    const frame = this.#frame;
    const current = this.#current;
    const held = this.#opens.held();
    if (frame === null || current === null || held === null) return;
    this.#missingAsk += 1;
    const ask = this.#missingAsk;
    /** @type {LaptopRecord[]} */
    let laptops;
    try {
      laptops = (await this.#readLaptops()).laptops;
    } catch {
      // A store that is really lost has already said so through `onClosed`.
      laptops = [];
    }
    const now = this.#opens.held();
    if (ask !== this.#missingAsk || this.#frame !== frame || now === null || now.id !== held.id) return;
    if (this.#sheet?.kind === 'link') {
      this.#missingAfterLink = now.id;
      return;
    }
    this.#closeMenu(false);
    const shown = this.#current ?? current;
    const at = this.#clock.now();
    const { nodes, first, rows } = renderMissingSheet({
      laptopName: shown.laptopName,
      laptops: laptops.map((record) => ({
        name: record.laptopName,
        line: presenceLine(undefined, record.lastConnectedAt, at, 'menu'),
        current: record.id === shown.id,
        tried: now.tried.has(record.id),
        onPick: () => this.#connect(record),
      })),
      onClose: () => this.#closeMissingSheet(),
    });
    const rowsByID = new Map(laptops.map((record, i) => [record.id, rows[i]]));
    /** @type {Sheet | null} */
    let sheet = null;
    const presence = this.#watchPresence(
      laptops.filter((record) => record.id !== shown.id && !now.tried.has(record.id)),
      { style: 'menu', isCurrent: () => sheet !== null && this.#sheet === sheet, rowFor: (id) => rowsByID.get(id) },
    );
    sheet = this.#openSheet('missing', nodes, {
      dismiss: () => this.#closeMissingSheet(),
      leave: () => presence.abort(),
      recheck: () => presence.recheck(),
    });
    first.focus({ preventScroll: true });
  }

  /** The user closed the missing-worktree sheet: the link ends. */
  #closeMissingSheet() {
    this.#endOpen();
    this.#closeSheet();
  }

  /**
   * The screen for a worktree link in a browser with no paired laptop. Copy link copies the
   * link's hand-off address on this site, for the browser where the user paired; Pair this
   * browser drops the link and pairs.
   */
  #showNotPaired() {
    this.#leave();
    if (this.#dead) return;
    const screen = renderNotPaired({
      onCopy: () => this.#copyHandOff(screen),
      onPair: () => {
        this.#endOpen();
        this.#goPair(null);
      },
    });
    this.#mount(screen.root);
  }

  /**
   * Copies the held link's hand-off address on this site. Where the clipboard refuses, the
   * screen shows the address in a read-only field, selected, to copy by hand. `writeText` is
   * called inside the tap, as Safari requires.
   * @param {{ copied: () => void, showAddress: (url: string) => void }} screen
   */
  async #copyHandOff(screen) {
    const target = this.#opens.forFrame();
    if (target === null) return;
    const url = handOffURL(this.#win.location.href, target);
    try {
      await this.#win.navigator.clipboard.writeText(url);
    } catch {
      screen.showAddress(url);
      return;
    }
    screen.copied();
  }

  /**
   * The paste screen of Open a link…. A worktree link becomes the held link, for `laptop`, the
   * laptop that showed, and the page connects to it again; a pairing link goes on to pairing.
   * Back returns to `laptop`.
   * @param {LaptopRecord} laptop
   * @param {string | null} error
   * @param {string} value
   */
  #showOpenPaste(laptop, error, value) {
    this.#leave();
    const { root, field } = renderPaste({
      mode: 'open',
      error,
      value,
      onBack: () => this.#connect(laptop),
      onSubmit: (text) => this.#takeOpenPaste(text, laptop),
    });
    this.#mount(root);
    if (error === null) field.focus();
  }

  /**
   * @param {string} text
   * @param {LaptopRecord} laptop
   */
  #takeOpenPaste(text, laptop) {
    const target = readWorktreeLink(text);
    if (target !== null) {
      this.#beginOpen(target, laptop);
      this.#connect(laptop);
      return;
    }
    let link;
    try {
      link = readPairingLink(text.trim(), this.#clock.now());
    } catch (error) {
      this.#showOpenPaste(laptop, openLinkErrorMessage(error), text);
      return;
    }
    this.#nameNew(link);
  }

  // --- the app frame's environment and links ----------------------------------------------

  #queueEnv() {
    if (this.#frame === null || this.#envQueued) return;
    this.#envQueued = true;
    this.#raf(() => {
      this.#envQueued = false;
      this.#sendEnv();
      // The frame's rectangle can lag a resize by a frame, so read once more. This read
      // never queues another, and it posts nothing when the env has not changed.
      this.#raf(() => this.#sendEnv());
    });
  }

  #sendEnv() {
    if (this.#frame === null) return;
    const env = readEnv(this.#win, this.#probe, this.#frameHost);
    const key = JSON.stringify(env);
    if (key === this.#lastEnvKey) return;
    this.#lastEnvKey = key;
    this.#frame.sendEnv(env);
  }

  /** @param {string} url */
  #showLinkSheet(url) {
    const { nodes, open } = renderLinkSheet({
      url,
      onOpen: () => {
        // Inside the tap's click handler, so the browser allows the new tab.
        this.#win.open(url, '_blank', 'noopener,noreferrer');
        this.#closeSheet();
      },
      onCancel: () => this.#closeSheet(),
    });
    this.#openSheet('link', nodes, { dismiss: () => this.#closeSheet(), leave: () => this.#afterLinkSheet() });
    // Without scrolling: a URL near the length cap runs past the sheet's height, and scrolling
    // Open into view would carry the title, the scheme and the host off the top. The sheet
    // stays at its top, so the URL reads from its start, and Open is a scroll away.
    open.focus({ preventScroll: true });
  }

  /**
   * The link sheet closed, however it closed: a missing-worktree sheet that waited for it shows
   * now, while its worktree link is still the one held and the app still runs.
   */
  #afterLinkSheet() {
    const id = this.#missingAfterLink;
    this.#missingAfterLink = null;
    if (id !== null && this.#opens.held()?.id === id) this.#showMissingSheet();
  }

  /**
   * Shows a sheet over the app frame, in place of any other.
   * @param {Sheet['kind']} kind
   * @param {HTMLElement[]} nodes
   * @param {{ dismiss: () => void, leave?: () => void, recheck?: () => void }} handlers
   * @returns {Sheet}
   */
  #openSheet(kind, nodes, { dismiss, leave = () => {}, recheck = () => {} }) {
    this.#closeSheet();
    /** @type {Sheet} */
    const sheet = { kind, nodes, dismiss, leave, recheck };
    this.#sheet = sheet;
    this.#doc.body.append(...nodes);
    return sheet;
  }

  /** Removes the sheet that shows, if any. A held worktree link stays. */
  #closeSheet() {
    const sheet = this.#sheet;
    if (sheet === null) return;
    this.#sheet = null;
    for (const node of sheet.nodes) node.remove();
    sheet.leave();
  }

  // --- lifecycle --------------------------------------------------------------------------

  /**
   * The page is visible again, or came back from the back-forward cache. Presence showing on
   * the Laptops screen or in the strip's menu is asked for again, row by row: after a long
   * lock a laptop that read online may be asleep, and a request the phone locked on may have
   * failed. Each row keeps its last answer until the new one arrives, and a request just asked
   * is left running, so the two events of one return ask once.
   */
  #resume() {
    this.#connection?.resume();
    this.#pairing?.probe();
    this.#recheckLaptops?.();
    this.#menu?.recheck();
    this.#sheet?.recheck();
  }

  /** @param {KeyboardEvent} event */
  #onKeyDown(event) {
    if (event.key !== 'Escape') return;
    if (this.#sheet !== null) {
      this.#sheet.dismiss();
    } else if (this.#menu !== null) {
      this.#closeMenu(true);
    }
  }

  /**
   * Which focusable element inside `root` has the focus, by position, so a re-render can put
   * it back.
   * @param {HTMLElement} root
   * @returns {number}
   */
  #focusIndex(root) {
    const active = this.#doc.activeElement;
    if (active === null || !root.contains(active)) return -1;
    return [...root.querySelectorAll(FOCUSABLE)].indexOf(active);
  }

  /**
   * @param {HTMLElement} root
   * @param {number} index from `#focusIndex`
   */
  #restoreFocus(root, index) {
    if (index < 0) return;
    const target = root.querySelectorAll(FOCUSABLE)[index];
    if (target instanceof HTMLElement) target.focus();
  }
}

if (typeof window !== 'undefined' && typeof document !== 'undefined') {
  boot({
    window,
    document,
    clock: systemClock,
    indexedDB: window.indexedDB,
    subtle: window.crypto.subtle,
    fetch: (url, init) => window.fetch(url, init),
    // A browser WebSocket is a WebSocketLike; its `send` only types its argument more narrowly.
    openSocket: (url) => /** @type {WebSocketLike} */ (/** @type {unknown} */ (new WebSocket(url))),
    requestAnimationFrame: (callback) => window.requestAnimationFrame(callback),
  });
}
