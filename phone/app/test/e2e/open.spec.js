// A worktree link the loader passes on, end to end, in WebKit as an iPhone and in Chromium as an
// Android phone. The test host plays the loader: `__host.sendOpen` posts the loader's `open`
// through the real `AppFrame` after the frame's first route message, and each `openResult` the
// app answers lands in `__host.openResults` (host.js). The app matches the link against the
// mock's list, whose IDs are upper-case UUIDs as the Mac writes them
// (docs/specs/2026-11-24-phone-worktree-links-design.md, section 4).

import { readFileSync } from 'node:fs';

import { app, expect, hostCall, openApp, rowNames, test } from './fixtures.js';

/** @typedef {import('@playwright/test').Page} Page */

const MOCK = JSON.parse(readFileSync(new URL('scenarios/mock.json', import.meta.url), 'utf8'));
/** @type {string[]} */
const MOCK_NAMES = MOCK.rows.map((/** @type {any} */ r) => r.name);
const CHECKOUT = MOCK.rows.find((/** @type {any} */ r) => r.name === 'Checkout v2');
/** Checkout v2's Review tab, not its first. */
const REVIEW = CHECKOUT.sessions.find((/** @type {any} */ s) => s.tabName === 'Review').ref.terminalID;
/** A worktree no laptop lists. */
const UNKNOWN = '00000000-0000-4000-8000-0000000000FF';

/**
 * Every answer the app gave a link open so far.
 * @param {Page} page
 * @returns {Promise<Array<{ id: number, result: string }>>}
 */
function openResults(page) {
  return page.evaluate(() => /** @type {any} */ (window).__host.openResults);
}

/**
 * Waits until the app shows the sessions list with every row of the mock.
 * @param {Page} page
 */
async function expectList(page) {
  await expect(app(page).locator('#app')).toHaveAttribute('data-screen', 'sessions');
  await expect.poll(() => rowNames(page)).toEqual([...MOCK_NAMES].sort());
}

test('a link to a known worktree and tab opens that tab, answers opened, and back returns to the list', async ({ page, appHost }) => {
  await openApp(page, appHost);
  await expectList(page);
  // As a pasted link may carry them: in lower case.
  await hostCall(page, 'sendOpen', { id: 1, worktree: CHECKOUT.id.toLowerCase(), terminal: REVIEW.toLowerCase() });
  await expect(app(page).locator('#app')).toHaveAttribute('data-screen', 'session');
  await expect(app(page).locator('.s-head .t1 > span').first()).toHaveText('Checkout v2');
  await expect(app(page).getByRole('tab', { selected: true })).toContainText('Review');
  await expect.poll(() => openResults(page)).toEqual([{ id: 1, result: 'opened' }]);
  // An open from the list adds an entry, as a tap on the row does.
  await page.goBack();
  await expectList(page);
  expect(await openResults(page)).toEqual([{ id: 1, result: 'opened' }]);
});

test('a link to a worktree the laptop does not list answers missing and keeps the list', async ({ page, appHost }) => {
  await openApp(page, appHost);
  await expectList(page);
  await hostCall(page, 'sendOpen', { id: 2, worktree: UNKNOWN, terminal: null });
  await expect.poll(() => openResults(page)).toEqual([{ id: 2, result: 'missing' }]);
  await expectList(page);
});

test('a link that comes before the list waits for it, then opens the worktree', async ({ page, appHost }) => {
  await openApp(page, appHost, { channel: 'down' });
  await hostCall(page, 'sendOpen', { id: 3, worktree: CHECKOUT.id, terminal: null });
  // No list has come, so nothing is settled yet.
  expect(await openResults(page)).toEqual([]);
  await hostCall(page, 'setChannel', true);
  await expect(app(page).locator('#app')).toHaveAttribute('data-screen', 'session');
  await expect(app(page).locator('.s-head .t1 > span').first()).toHaveText('Checkout v2');
  // With no tab named, the row's first session opens.
  await expect(app(page).getByRole('tab', { selected: true })).toContainText(CHECKOUT.sessions[0].tabName);
  await expect.poll(() => openResults(page)).toEqual([{ id: 3, result: 'opened' }]);
});
