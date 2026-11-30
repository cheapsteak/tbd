// Pairing-link intake, worktree links, relay URLs and the phone's device name.
//
// Links are parsed by plan 1's `parsePairingLink`; this module only adds the clock grace,
// decodes the three keys and maps each error code to a screen.
//
// A worktree link reaches the loader as a hand-off fragment, `#open=<worktree>[&terminal=<tab>]`,
// which the link page builds, or is pasted as the link page's own address,
// `https://…/?worktree=<worktree>[&terminal=<tab>]`. Each ID must pass `isLinkID`: a bad
// worktree refuses the link, and a bad tab is dropped while the worktree is kept.

import { PairingLinkError, base64urlDecode, parsePairingLink } from './channel/pairingLink.js';
import { DEVICE_NAME_MAX, PAIRING_EXPIRY_GRACE_MS } from './constants.js';
import { MESSAGES } from './messages.js';

/** @typedef {import('./channel/pairingLink.js').PairingLink} PairingLink */

/**
 * @typedef {object} PairingLinkData
 * @property {PairingLink} fields The parsed link, as plan 1 returns it.
 * @property {Uint8Array} room 32 bytes.
 * @property {Uint8Array} secret 32 bytes.
 * @property {Uint8Array} laptopKey 32 bytes.
 */

/**
 * A worktree to open, and the tab in it when the link names one.
 * @typedef {{ worktree: string, terminal: string | null }} OpenTarget
 */

const ROOM_TEXT = /^[A-Za-z0-9_-]{43}$/;
// A worktree or tab ID in a link: the link page, the loader and the app all check this rule.
const LINK_ID = /^[A-Za-z0-9_-]{1,128}$/;
const OPEN_FRAGMENT = '#open=';
const ROOM_BYTES = 32;
// The only hosts that may use cleartext, as in plan 1's relay grammar.
const LOOPBACK_HOSTS = new Set(['localhost', '127.0.0.1']);
// Plan 3's laptop refuses a name with a Cc or Cf scalar. Cs (a lone surrogate) is refused
// too: a Swift String cannot hold one, so the laptop's JSON decoder would refuse the name.
const FORBIDDEN_NAME_SCALAR = /[\p{Cc}\p{Cf}\p{Cs}]/u;

/**
 * Splits a pairing link off the page's address, so the secret can leave the address bar.
 * @param {string} href the page's `location.href`
 * @returns {{ link: string | null, cleanURL: string }} `link` is the whole `href` when its
 *   fragment starts with `#p=`, else null; `cleanURL` is `href` without any fragment.
 */
export function takePairingFragment(href) {
  const hashAt = href.indexOf('#');
  if (hashAt === -1) {
    return { link: null, cleanURL: href };
  }
  return { link: href.startsWith('#p=', hashAt) ? href : null, cleanURL: href.slice(0, hashAt) };
}

/**
 * Whether `value` is a worktree or tab ID a link may carry: 1 to 128 of A–Z, a–z, 0–9, `_`
 * and `-`.
 * @param {unknown} value
 * @returns {value is string}
 */
export function isLinkID(value) {
  return typeof value === 'string' && LINK_ID.test(value);
}

/**
 * Splits a hand-off fragment off the page's address, so the worktree's ID leaves the address
 * bar. The fragment goes whenever it starts with `#open=`, even when its IDs fail the rule.
 * @param {string} href the page's `location.href`
 * @returns {{ request: OpenTarget | null, cleanURL: string }} `request` is null unless the
 *   fragment starts with `#open=` and its worktree passes `isLinkID`; `cleanURL` is `href`
 *   without a `#open=` fragment, and `href` itself otherwise.
 */
export function takeOpenFragment(href) {
  if (!hasOpenFragment(href)) {
    return { request: null, cleanURL: href };
  }
  const hashAt = href.indexOf('#');
  return { request: openTargetOf(href.slice(hashAt + 1)), cleanURL: href.slice(0, hashAt) };
}

/**
 * Whether the page's address carries a hand-off fragment: one that starts with `#open=`,
 * whether or not its IDs pass the rule.
 * @param {string} href the page's `location.href`
 * @returns {boolean}
 */
export function hasOpenFragment(href) {
  const hashAt = href.indexOf('#');
  return hashAt !== -1 && href.startsWith(OPEN_FRAGMENT, hashAt);
}

/**
 * Reads a pasted worktree link: an `https:` URL whose query has `worktree`, as the link page's
 * address does, or whose fragment is a hand-off fragment.
 * @param {string} text
 * @returns {OpenTarget | null} null for anything else, or for a worktree that fails `isLinkID`
 */
export function readWorktreeLink(text) {
  let url;
  try {
    url = new URL(text.trim());
  } catch {
    return null;
  }
  if (url.protocol !== 'https:') return null;
  if (url.searchParams.has('worktree')) {
    return checkedTarget(url.searchParams.get('worktree'), url.searchParams.get('terminal'));
  }
  return url.hash.startsWith(OPEN_FRAGMENT) ? openTargetOf(url.hash.slice(1)) : null;
}

/**
 * The hand-off address of `target` on the phone site at `base`, as the link page builds it:
 * `<base>#open=<worktree>[&terminal=<tab>]`, keeping `base`'s path and query.
 * @param {string} base
 * @param {OpenTarget} target
 * @returns {string}
 */
export function handOffURL(base, { worktree, terminal }) {
  const params = new URLSearchParams({ open: worktree });
  if (terminal !== null) params.set('terminal', terminal);
  return new URL(`#${params}`, base).href;
}

/**
 * A hand-off fragment's target. The fragment, without its `#`, reads as URLSearchParams, and
 * keys other than `open` and `terminal` are ignored.
 * @param {string} fragment starts with `open=`
 * @returns {OpenTarget | null}
 */
function openTargetOf(fragment) {
  const params = new URLSearchParams(fragment);
  return checkedTarget(params.get('open'), params.get('terminal'));
}

/**
 * @param {string | null} worktree
 * @param {string | null} terminal
 * @returns {OpenTarget | null} null for a worktree that fails the rule; a tab that fails it is
 *   dropped
 */
function checkedTarget(worktree, terminal) {
  if (!isLinkID(worktree)) return null;
  return { worktree, terminal: isLinkID(terminal) ? terminal : null };
}

/**
 * Parses a scanned, pasted or opened pairing link. A phone clock up to
 * PAIRING_EXPIRY_GRACE_MS ahead of the laptop's still accepts a fresh link.
 * @param {string} text
 * @param {number} nowMs
 * @returns {PairingLinkData}
 * @throws {PairingLinkError} unchanged from `parsePairingLink`
 * @throws {TypeError} when `nowMs` is not a finite number, which would skip the expiry check
 */
export function readPairingLink(text, nowMs) {
  if (!Number.isFinite(nowMs)) {
    throw new TypeError('readPairingLink needs a finite nowMs');
  }
  const fields = parsePairingLink(text, { now: nowMs - PAIRING_EXPIRY_GRACE_MS });
  return {
    fields,
    room: decodeKey(fields.room, 'room'),
    secret: decodeKey(fields.secret, 'secret'),
    laptopKey: decodeKey(fields.key, 'key'),
  };
}

/**
 * The parser has already checked each key, so this never throws for a parsed link.
 * @param {string} text
 * @param {string} field
 * @returns {Uint8Array}
 */
function decodeKey(text, field) {
  const bytes = base64urlDecode(text);
  if (bytes === null) {
    throw new PairingLinkError('badField', field);
  }
  return bytes;
}

/**
 * The screen for a link that failed to read.
 * @param {unknown} error
 * @returns {string}
 */
export function linkErrorMessage(error) {
  if (!(error instanceof PairingLinkError)) {
    return MESSAGES.notLink;
  }
  switch (error.code) {
    case 'badBase64':
    case 'badJSON':
    case 'badField':
      return MESSAGES.damagedLink;
    case 'unsupportedVersion':
      // A newer laptop than this loader; a reload fetches the current loader.
      return MESSAGES.reload;
    case 'expired':
      return MESSAGES.expired;
    default:
      return MESSAGES.notLink;
  }
}

/**
 * The message for text that Open a link… cannot read. Text that is a pairing link but fails
 * (expired, damaged, from a newer laptop) gets that link's own message; anything else is not a
 * TBD link.
 * @param {unknown} error what `readPairingLink` threw for the text
 * @returns {string}
 */
export function openLinkErrorMessage(error) {
  if (error instanceof PairingLinkError && error.code !== 'missingFragment') return linkErrorMessage(error);
  return MESSAGES.notTBDLink;
}

/**
 * Whether `value` is a room ID: 43 base64url characters that plan 1's strict decoder turns
 * into 32 bytes.
 * @param {unknown} value
 * @returns {value is string}
 */
export function isRoomID(value) {
  return typeof value === 'string' && ROOM_TEXT.test(value) && base64urlDecode(value)?.length === ROOM_BYTES;
}

/**
 * The WebSocket URL of a room (relay API v1).
 * @param {string} relay the relay origin from a pairing link
 * @param {string} room
 * @param {'phone' | 'laptop'} [role]
 * @returns {string}
 * @throws {RangeError} for a relay `relayOrigin` refuses, a bad room or an unknown role
 */
export function relaySocketURL(relay, room, role = 'phone') {
  if (role !== 'phone' && role !== 'laptop') {
    throw new RangeError('unknown relay role');
  }
  const { secure, host } = relayOrigin(relay);
  return new URL(`v1/rooms/${checkedRoom(room)}?role=${role}`, `${secure ? 'wss' : 'ws'}://${host}/`).href;
}

/**
 * The presence URL of a room (relay API v1): `GET` answers `{"laptop":true|false}`.
 * @param {string} relay the relay origin from a pairing link
 * @param {string} room
 * @returns {string}
 * @throws {RangeError} for a relay `relayOrigin` refuses or a bad room
 */
export function relayPresenceURL(relay, room) {
  const { secure, host } = relayOrigin(relay);
  return new URL(`v1/rooms/${checkedRoom(room)}/presence`, `${secure ? 'https' : 'http'}://${host}/`).href;
}

/**
 * @param {string} room
 * @returns {string}
 */
function checkedRoom(room) {
  if (!isRoomID(room)) {
    throw new RangeError('bad room ID');
  }
  return room;
}

/**
 * Checks a stored relay origin. Every relay `parsePairingLink` accepts passes, and the
 * parser's safety rules hold for a damaged record too: `https:`, or `http:` only for the hosts
 * `localhost` and `127.0.0.1`, and nothing but the origin – no user name, password, path (a
 * lone `/` is allowed), query or fragment. The checks run on the parsed URL, the same object
 * the callers build from, and they take only `secure` and `host`, so nothing else of the
 * stored text reaches a socket.
 * @param {string} relay
 * @returns {{ secure: boolean, host: string }} `host` includes any non-default port
 */
function relayOrigin(relay) {
  let url;
  try {
    url = new URL(relay);
  } catch {
    throw new RangeError('relay is not a URL');
  }
  if (url.username !== '' || url.password !== '' || url.pathname !== '/' || url.search !== '' || url.hash !== '') {
    throw new RangeError('relay must be an origin only');
  }
  if (url.protocol === 'https:') {
    return { secure: true, host: url.host };
  }
  if (url.protocol === 'http:' && LOOPBACK_HOSTS.has(url.hostname)) {
    return { secure: false, host: url.host };
  }
  throw new RangeError('relay must use https unless it is localhost or 127.0.0.1');
}

/**
 * A default name for this phone, for the user to edit.
 * @param {string} ua `navigator.userAgent`
 * @param {number} maxTouchPoints `navigator.maxTouchPoints`
 * @returns {string}
 */
export function deviceNameFromUserAgent(ua, maxTouchPoints) {
  if (/\biPhone\b/.test(ua)) return 'iPhone';
  if (/\biPad\b/.test(ua)) return 'iPad';
  // iPadOS Safari asks for desktop sites with a Mac user agent; only touch tells them apart.
  if (/\bMacintosh\b/.test(ua) && maxTouchPoints > 1) return 'iPad';
  if (/\bAndroid\b/.test(ua)) return /\bMobile\b/.test(ua) ? 'Android phone' : 'Android tablet';
  return 'Phone';
}

/**
 * The name the phone sends in pairing message 1. It is at least as strict as the laptop's
 * check (trimmed, 1 to 64 grapheme clusters, no Cc or Cf scalar), so a name it accepts is
 * never silently refused: trimmed, 1 to DEVICE_NAME_MAX code points (never fewer than the
 * grapheme clusters), with no Cc, Cf or lone-surrogate scalar.
 * @param {string} input
 * @returns {string} the trimmed name
 * @throws {RangeError}
 */
export function normalizeDeviceName(input) {
  const name = input.trim();
  const codePoints = [...name].length;
  if (codePoints < 1 || codePoints > DEVICE_NAME_MAX || FORBIDDEN_NAME_SCALAR.test(name)) {
    throw new RangeError('device name must be 1 to 64 characters with no control characters');
  }
  return name;
}
