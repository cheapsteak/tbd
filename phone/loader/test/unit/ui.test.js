import { test } from 'node:test';
import assert from 'node:assert/strict';

import { MESSAGES } from '../../messages.js';
import {
  renderCode, renderLaptops, renderLoading, renderMenu, renderMissingSheet, renderNotPaired, renderPaste, renderStrip,
} from '../../ui.js';
import { FakeDocument, FakeElement } from '../support/fake-dom.js';

// ui.js builds with the page's global `document`; each test gets a fresh fake one.
const fresh = () => {
  globalThis.document = /** @type {any} */ (new FakeDocument());
};

/**
 * Every element inside `root`, and `root` itself, in document order.
 * @param {any} root
 * @returns {FakeElement[]}
 */
const all = (root) => [root, ...root.descendants()];

/**
 * The elements inside `root` whose class list has `name`.
 * @param {any} root
 * @param {string} name
 */
const byClass = (root, name) => all(root).filter((el) => String(el.className ?? '').split(' ').includes(name));

/**
 * The elements inside `root` with this `data-state`.
 * @param {any} root
 * @param {string} state
 */
const byState = (root, state) => all(root).filter((el) => el.getAttribute('data-state') === state);

const noop = () => {};

test('the code screen reads exactly as MESSAGES.checkCode, with the code in its own element', () => {
  fresh();
  const root = renderCode({ laptopName: 'acme-laptop', phoneName: 'acme-phone', code: '123456', onCancel: noop });
  const [check] = byClass(root, 'check');
  assert.equal(check.textContent, MESSAGES.checkCode('123456'));
  assert.equal(check.textContent, 'Check this code on your laptop: 123 456');
  const [code] = byClass(root, 'code');
  assert.equal(code.textContent, '123 456');
  assert.equal(code.getAttribute('aria-label'), '1 2 3 4 5 6');
});

test('a Laptops row takes a new status line in place, leaving every other node alone', () => {
  fresh();
  const row = (/** @type {string} */ name) => ({
    name,
    line: { dot: null, text: 'Last connected 5 min ago' },
    asking: false,
    onOpen: noop,
    onForget: noop,
    onConfirm: noop,
    onCancel: noop,
  });
  const { root, rows } = renderLaptops({ rows: [row('acme-laptop'), row('acme-studio')], onPair: noop });
  assert.equal(rows.length, 2);
  const before = all(root);
  const [first, second] = /** @type {any[]} */ (all(root).filter((el) => el.tagName === 'small'));
  const buttons = all(root).filter((el) => el.tagName === 'button');

  rows[1].setLine({ dot: 'on', text: 'Online · last connected just now' });
  assert.equal(second.textContent, 'Online · last connected just now');
  assert.equal(byClass(second, 'odot').length, 1, 'the dot is drawn');
  assert.equal(first.textContent, 'Last connected 5 min ago', 'the other row is untouched');
  // The same nodes, minus nothing: only the one <small> gained a dot.
  assert.deepEqual(all(root).filter((el) => el.tagName === 'button'), buttons, 'every button is the same node');
  assert.ok(before.every((el) => all(root).includes(el)), 'no node was replaced');

  rows[1].setLine({ dot: null, text: "Can't reach the relay" });
  assert.equal(second.textContent, "Can't reach the relay");
  assert.equal(byClass(second, 'odot').length, 0, 'the dot goes when the status is not known');
});

test('a row asking to Forget shows no status line, and its handle does nothing', () => {
  fresh();
  const base = { line: { dot: null, text: 'Never connected' }, onOpen: noop, onForget: noop, onConfirm: noop, onCancel: noop };
  const { root, rows } = renderLaptops({
    rows: [{ ...base, name: 'acme-laptop', asking: true }, { ...base, name: 'acme-studio', asking: false }],
    onPair: noop,
  });
  assert.equal(root.getAttribute('data-state'), 'forget-ask');
  const text = root.textContent;
  rows[0].setLine({ dot: 'on', text: 'Online' });
  assert.equal(root.textContent, text);
});

test('a menu item takes a new status line in place', () => {
  fresh();
  const laptop = (/** @type {string} */ name, /** @type {boolean} */ current) => ({
    name, line: { dot: null, text: 'Never connected' }, current, onPick: noop,
  });
  const { nodes, items, rows } = renderMenu({
    laptops: [laptop('acme-laptop', true), laptop('acme-studio', false)], onPair: noop, onOpenLink: noop, onManage: noop,
    onDismiss: noop,
  });
  assert.equal(rows.length, 2);
  assert.equal(items.length, 5, 'two laptops, Pair a laptop, Open a link… and Manage laptops');
  const [drop] = byState(nodes[1], 'lapmenu');
  const itemsBefore = all(drop).filter((el) => el.tagName === 'button');
  rows[0].setLine({ dot: 'on', text: 'Online' });
  assert.equal(all(items[0]).find((el) => el.tagName === 'small')?.textContent, 'Online');
  assert.equal(all(items[1]).find((el) => el.tagName === 'small')?.textContent, 'Never connected');
  assert.deepEqual(all(drop).filter((el) => el.tagName === 'button'), itemsBefore);
});

test('the strip has a Reconnecting… node only while reconnecting', () => {
  fresh();
  const strip = (/** @type {boolean} */ reconnecting) => renderStrip({
    laptopName: 'acme-laptop', reconnecting, expanded: false, onToggle: noop,
  }).nodes;
  const shown = strip(true);
  assert.equal(shown.flatMap((node) => byState(node, 'reconnect')).length, 1);
  assert.ok(shown.some((node) => node.textContent.includes(MESSAGES.reconnecting)));
  assert.equal(strip(false).flatMap((node) => byState(node, 'reconnect')).length, 0);
});

test('the loading screen is a spinner with no text', () => {
  fresh();
  const root = renderLoading();
  assert.equal(root.getAttribute('data-state'), 'loading');
  assert.equal(byClass(root, 'spin').length, 1);
  assert.equal(root.textContent, '');
});

test('the menu has Open a link… right after Pair a laptop, and each action calls its own handler', () => {
  fresh();
  /** @type {string[]} */
  const calls = [];
  const { items } = renderMenu({
    laptops: [{ name: 'acme-laptop', line: { dot: null, text: 'Online' }, current: true, onPick: () => calls.push('pick') }],
    onPair: () => calls.push('pair'),
    onOpenLink: () => calls.push('openLink'),
    onManage: () => calls.push('manage'),
    onDismiss: () => calls.push('dismiss'),
  });
  assert.deepEqual(items.slice(1).map((item) => item.textContent), ['Pair a laptop', 'Open a link…', 'Manage laptops']);
  assert.deepEqual(items.slice(1).map((item) => item.getAttribute('role')), ['menuitem', 'menuitem', 'menuitem']);
  for (const item of items) item.dispatchEvent(new Event('click'));
  assert.deepEqual(calls, ['pick', 'pair', 'openLink', 'manage']);
});

test('the Laptops screen shows a line above its rows only when given one', () => {
  fresh();
  const row = { name: 'acme-laptop', line: { dot: null, text: 'Never connected' }, asking: false, onOpen: noop, onForget: noop, onConfirm: noop, onCancel: noop };
  const withLine = renderLaptops({ rows: [row], onPair: noop, line: MESSAGES.pickLaptop }).root;
  const [line] = byClass(withLine, 'pickline');
  assert.equal(line.textContent, 'Pick the laptop that has this worktree');
  assert.equal(line.getAttribute('role'), 'status');
  assert.equal(withLine.getAttribute('data-state'), 'laptops');
  assert.equal(byClass(renderLaptops({ rows: [row], onPair: noop }).root, 'pickline').length, 0);
  assert.equal(byClass(renderLaptops({ rows: [row], onPair: noop, line: null }).root, 'pickline').length, 0);
});

test('the not-paired screen reads as the spec, with Copy link and Pair this browser', () => {
  fresh();
  /** @type {string[]} */
  const calls = [];
  const { root, copied } = renderNotPaired({ onCopy: () => calls.push('copy'), onPair: () => calls.push('pair') });
  assert.equal(root.getAttribute('data-state'), 'not-paired');
  assert.equal(all(root).find((el) => el.tagName === 'h2')?.textContent, "This browser isn't paired with TBD.");
  assert.equal(all(root).find((el) => el.tagName === 'p')?.textContent,
    'Paired in Safari? Open this link in Safari. Paired in the Home Screen app? Copy the link, open the app, then use Open a link… in the laptop menu.');
  const buttons = all(root).filter((el) => el.tagName === 'button');
  assert.deepEqual(buttons.map((el) => el.textContent), ['Copy link', 'Pair this browser']);
  for (const button of buttons) button.dispatchEvent(new Event('click'));
  assert.deepEqual(calls, ['copy', 'pair']);
  // The fallback field waits, hidden and read-only, until the clipboard refuses.
  const field = /** @type {any} */ (all(root).find((el) => el.tagName === 'input'));
  assert.equal(field.hidden, true);
  assert.equal(field.readOnly, true);
  copied();
  assert.equal(buttons[0].textContent, 'Copied');
});

/**
 * A row of the missing-worktree sheet.
 * @param {string} name
 * @param {{ current?: boolean, tried?: boolean, onPick?: () => void }} [options]
 */
const missingRow = (name, { current = false, tried = false, onPick = noop } = {}) => ({
  name, line: { dot: /** @type {const} */ ('on'), text: 'Online' }, current, tried, onPick,
});

test('the missing sheet lists only the other laptops, and a tried one reads Not here', () => {
  fresh();
  /** @type {string[]} */
  const picked = [];
  const { nodes, first, rows } = renderMissingSheet({
    laptopName: 'acme-mbp',
    laptops: [
      missingRow('acme-mbp', { current: true, tried: true, onPick: () => picked.push('acme-mbp') }),
      missingRow('acme-mini', { tried: true, onPick: () => picked.push('acme-mini') }),
      missingRow('acme-studio', { onPick: () => picked.push('acme-studio') }),
    ],
    onClose: () => picked.push('close'),
  });
  const [scrim, sheet] = nodes;
  assert.equal(sheet.getAttribute('data-state'), 'missing');
  assert.equal(sheet.getAttribute('role'), 'dialog');
  assert.equal(byClass(sheet, 'sh-title')[0].textContent, 'No such worktree on acme-mbp. It may be archived, or on another laptop.');
  const laptops = byClass(sheet, 'ldi');
  assert.deepEqual(laptops.map((el) => all(el).find((e) => e.tagName === 'small')?.textContent), ['Not here', 'Online']);
  assert.ok(laptops[0].textContent.startsWith('acme-mini'));
  assert.ok(laptops[1].textContent.startsWith('acme-studio'));
  assert.equal(first, laptops[0], 'the first laptop takes the focus');

  // Only an untried row's status line can change; the others' handles do nothing.
  assert.equal(rows.length, 3);
  rows[0].setLine({ dot: 'off', text: 'Offline' });
  rows[1].setLine({ dot: 'off', text: 'Offline' });
  rows[2].setLine({ dot: 'off', text: 'Offline' });
  assert.deepEqual(laptops.map((el) => all(el).find((e) => e.tagName === 'small')?.textContent), ['Not here', 'Offline']);

  for (const laptop of laptops) laptop.dispatchEvent(new Event('click'));
  all(sheet).filter((el) => el.tagName === 'button' && el.textContent === 'Close')[0].dispatchEvent(new Event('click'));
  scrim.dispatchEvent(new Event('click'));
  assert.deepEqual(picked, ['acme-mini', 'acme-studio', 'close', 'close']);
});

test('with no other laptop the missing sheet shows only its line and Close', () => {
  fresh();
  const { nodes, first } = renderMissingSheet({
    laptopName: 'acme-mbp', laptops: [missingRow('acme-mbp', { current: true })], onClose: noop,
  });
  const sheet = nodes[1];
  assert.equal(byClass(sheet, 'ldi').length, 0);
  assert.equal(byClass(sheet, 'group').length, 0);
  const buttons = all(sheet).filter((el) => el.tagName === 'button');
  assert.deepEqual(buttons.map((el) => el.textContent), ['Close']);
  assert.equal(first, buttons[0]);
  assert.equal(renderMissingSheet({ laptopName: 'acme-mbp', laptops: [], onClose: noop }).nodes[1].textContent,
    'No such worktree on acme-mbp. It may be archived, or on another laptop.Close');
});

test('laptop names reach the missing sheet as text, never as markup', () => {
  fresh();
  const { nodes } = renderMissingSheet({
    laptopName: '<b>x</b>', laptops: [missingRow('<img src=x onerror=alert(1)>')], onClose: noop,
  });
  const sheet = nodes[1];
  assert.equal(byClass(sheet, 'sh-title')[0].textContent, 'No such worktree on <b>x</b>. It may be archived, or on another laptop.');
  assert.ok(byClass(sheet, 'ldi')[0].textContent.startsWith('<img src=x onerror=alert(1)>'));
  assert.equal(all(sheet).filter((el) => el.tagName === 'b' || el.tagName === 'img').length, 0);
});

test('the paste screen of Open a link… has its own state and words, and the pairing one is unchanged', () => {
  fresh();
  const open = renderPaste({ error: null, value: '', onBack: noop, onSubmit: noop, mode: 'open' }).root;
  assert.equal(open.getAttribute('data-state'), 'open-link');
  assert.equal(all(open).find((el) => el.tagName === 'b')?.textContent, 'Open a link');
  const pair = renderPaste({ error: null, value: '', onBack: noop, onSubmit: noop }).root;
  assert.equal(pair.getAttribute('data-state'), 'paste');
  assert.equal(all(pair).find((el) => el.tagName === 'b')?.textContent, 'Paste link');
});
