// Worktree links, end to end: a hand-off fragment (`#open=…`) on a fresh start and under a
// running app, the not-paired screen, picking a laptop, the missing-worktree sheet, what ends
// a held link and what keeps it, and Open a link… in the strip's menu. The debug app forwards
// each `open` to its laptop as event `debug.open`, and the laptop answers for it with
// `debug.openResult`. WebKit as an iPhone and Chromium as an Android phone.

import {
  appRoundTrip, deviceRoom, expect, openLaptop, openPairScreen, openPasteScreen, openStripMenu, pairLaptops,
  pairViaFragment, pasteLink, stripButton, submitName, test, waitForAppFrame, waitForAppText,
} from './fixtures.js';

/** @typedef {import('@playwright/test').Page} Page */
/** @typedef {import('./fake-laptop.js').FakeLaptopServer} FakeLaptopServer */
/** @typedef {FakeLaptopServer['laptops'][number]} ScriptedLaptop */

/**
 * Every `open` the laptop's apps forwarded, in order, across every app frame it ran.
 * @param {ScriptedLaptop} laptop
 * @returns {Array<{ id: number, worktree: string, terminal: string | null }>}
 */
const opensOf = (laptop) => laptop.appBodies
  .filter((body) => /** @type {any} */ (body)?.event === 'debug.open')
  .map((body) => /** @type {any} */ (body).data);

/**
 * The laptop's app answers the link with this ID.
 * @param {ScriptedLaptop} laptop
 * @param {number} id
 * @param {'opened' | 'missing' | 'cancelled'} result
 */
async function answer(laptop, id, result) {
  const sent = await laptop.sendApp(deviceRoom(laptop), { kind: 'event', event: 'debug.openResult', data: { id, result } });
  expect(sent).toBe(true);
}

/**
 * Opens the loader afresh at `origin/#<fragment>`, as a tap on the link page's button does.
 * @param {Page} page
 * @param {FakeLaptopServer} server
 * @param {string} fragment
 */
async function freshStart(page, server, fragment) {
  await page.goto('about:blank');
  await page.goto(`${server.origin}/#${fragment}`);
}

/**
 * Opens `#<fragment>` on the page that is already open: only the fragment changes, so the page
 * does not load again. The loader takes it out of the address at once.
 * @param {Page} page
 * @param {FakeLaptopServer} server
 * @param {string} fragment
 */
async function followFragment(page, server, fragment) {
  await page.evaluate((f) => {
    location.hash = f;
  }, fragment);
  await expect.poll(() => page.url()).toBe(`${server.origin}/`);
}

let variants = 0;

/**
 * Restarts the laptop's app frame without a page load: the laptop takes a new bundle and
 * restarts its link, and the phone reconnects and replaces the frame in place. Ends with an
 * app round trip, which comes after anything the new frame forwarded on its start.
 * @param {Page} page
 * @param {FakeLaptopServer} server
 * @param {ScriptedLaptop} laptop
 */
async function restartApp(page, server, laptop) {
  variants += 1;
  const variant = `restart-${variants}`;
  laptop.setBundle(server.debugBundle(variant));
  const room = deviceRoom(laptop);
  laptop.leave(room);
  await expect(page.locator('[data-state="reconnect"]')).toBeVisible();
  laptop.join(room);
  await waitForAppText(page, `Variant: ${variant}`);
  await appRoundTrip(page, laptop);
}

/**
 * Adds acme-mini beside acme-mbp and pairs both, acme-mbp first, so the page ends connected
 * to acme-mini; waits until the store records acme-mini as the laptop that connected last.
 * @param {Page} page
 * @param {FakeLaptopServer} server
 */
async function pairTwo(page, server) {
  const mbp = server.laptops[0];
  const mini = await server.addLaptop({ laptopName: 'acme-mini' });
  await pairLaptops(page, server, [mbp, mini]);
  await expect.poll(async () => {
    const at = await lastConnected(page);
    return at['acme-mbp'] !== null && at['acme-mini'] !== null && at['acme-mini'] > at['acme-mbp'];
  }).toBe(true);
  return { mbp, mini };
}

/**
 * Each stored laptop's `lastConnectedAt`, by laptop name.
 * @param {Page} page on the loader's origin
 * @returns {Promise<Record<string, number | null>>}
 */
function lastConnected(page) {
  return page.evaluate(() => new Promise((resolve, reject) => {
    const request = indexedDB.open('tbd-loader');
    request.onerror = () => reject(request.error);
    request.onsuccess = () => {
      const db = request.result;
      const all = db.transaction('laptops', 'readonly').objectStore('laptops').getAll();
      all.onsuccess = () => {
        db.close();
        resolve(Object.fromEntries(all.result.map((record) => [record.laptopName, record.lastConnectedAt])));
      };
      all.onerror = () => reject(all.error);
    };
  }));
}

/**
 * Makes the store read as if no laptop had ever connected.
 * @param {Page} page on the loader's origin
 */
function forgetConnections(page) {
  return page.evaluate(() => new Promise((resolve, reject) => {
    const request = indexedDB.open('tbd-loader');
    request.onerror = () => reject(request.error);
    request.onsuccess = () => {
      const db = request.result;
      const tx = db.transaction('laptops', 'readwrite');
      const laptops = tx.objectStore('laptops');
      const all = laptops.getAll();
      all.onsuccess = () => {
        for (const record of all.result) laptops.put({ ...record, lastConnectedAt: null });
      };
      tx.oncomplete = () => {
        db.close();
        resolve(undefined);
      };
      tx.onabort = () => reject(tx.error);
    };
  }));
}

/**
 * Replaces `navigator.clipboard` in each later top-level document of `page` with one that
 * records what it is given in `window.__copied`, and refuses it when `refuse` is set.
 * @param {Page} page
 * @param {boolean} refuse
 */
function stubClipboard(page, refuse) {
  return page.addInitScript((refuses) => {
    if (window.top !== window) return;
    /** @type {string[]} */
    const copied = [];
    Object.defineProperty(window, '__copied', { value: copied });
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true,
      value: {
        writeText: async (/** @type {string} */ text) => {
          copied.push(text);
          if (refuses) throw new DOMException('Write permission denied.', 'NotAllowedError');
        },
      },
    });
  }, refuse);
}

/** @param {Page} page */
const copiedText = (page) => page.evaluate(() => /** @type {any} */ (window).__copied);

// --- a fresh start ------------------------------------------------------------------------------

test('a fresh start with one laptop sends the link to its app, and keeps it out of the address and history', async ({ page, server }) => {
  const { laptop } = await pairViaFragment(page, server);
  await waitForAppText(page);
  await freshStart(page, server, 'open=W1&terminal=T1');
  await waitForAppFrame(page);
  await expect.poll(() => opensOf(laptop)).toEqual([{ id: 1, worktree: 'W1', terminal: 'T1' }]);
  expect(page.url()).toBe(`${server.origin}/`);
  expect(await page.evaluate(() => JSON.stringify(history.state))).not.toContain('W1');
  await waitForAppText(page);
});

test('two links while the page connects: the app gets only the second', async ({ page, server }) => {
  const { laptop } = await pairViaFragment(page, server);
  await waitForAppText(page);
  const release = server.holdUpgrades();
  await freshStart(page, server, 'open=W1');
  await expect(page.locator('[data-state="connecting"]')).toBeVisible();
  await followFragment(page, server, 'open=W2&terminal=T2');
  release();
  await waitForAppText(page);
  await appRoundTrip(page, laptop);
  expect(opensOf(laptop)).toEqual([{ id: 2, worktree: 'W2', terminal: 'T2' }]);
});

test('a link opened while the app shows goes to the same frame at once, and a second replaces it', async ({ page, server }) => {
  const { laptop } = await pairViaFragment(page, server);
  await waitForAppText(page);
  await page.locator('#frame-host iframe').evaluate((el) => {
    /** @type {any} */ (el).__acmeTag = true;
  });
  await followFragment(page, server, 'open=W2');
  await expect.poll(() => opensOf(laptop)).toEqual([{ id: 1, worktree: 'W2', terminal: null }]);
  await followFragment(page, server, 'open=W3&terminal=T3');
  await expect.poll(() => opensOf(laptop)).toEqual([
    { id: 1, worktree: 'W2', terminal: null },
    { id: 2, worktree: 'W3', terminal: 'T3' },
  ]);
  await expect(page.locator('iframe')).toHaveCount(1);
  expect(await page.locator('#frame-host iframe').evaluate((el) => /** @type {any} */ (el).__acmeTag === true)).toBe(true);

  // An answer to the first link is old: it shows nothing. The second one's shows the sheet.
  await answer(laptop, 1, 'missing');
  await appRoundTrip(page, laptop);
  await expect(page.locator('[data-state="missing"]')).toHaveCount(0);
  await answer(laptop, 2, 'missing');
  await expect(page.locator('[data-state="missing"]')).toBeVisible();
});

// --- no laptop paired ----------------------------------------------------------------------------

test('with no laptop, the not-paired screen copies the link\'s hand-off address', async ({ page, server }) => {
  await stubClipboard(page, false);
  await page.goto(`${server.origin}/#open=W1&terminal=T1`);
  const screen = page.locator('[data-state="not-paired"]');
  await expect(screen.locator('h2')).toHaveText("This browser isn't paired with TBD.");
  await expect(screen.locator('p')).toHaveText(
    'Paired in Safari? Open this link in Safari. Paired in the Home Screen app? Copy the link, open the app, then use Open a link… in the laptop menu.');
  expect(page.url()).toBe(`${server.origin}/`);
  await screen.getByRole('button', { name: 'Copy link' }).click();
  await expect(screen.getByRole('button', { name: 'Copied' })).toBeVisible();
  expect(await copiedText(page)).toEqual([`${server.origin}/#open=W1&terminal=T1`]);
  await expect(screen.locator('input')).toBeHidden();
});

test('where the clipboard refuses, the not-paired screen shows the address selected, to copy by hand', async ({ page, server }) => {
  await stubClipboard(page, true);
  await page.goto(`${server.origin}/#open=W1`);
  const screen = page.locator('[data-state="not-paired"]');
  await screen.getByRole('button', { name: 'Copy link' }).click();
  const field = screen.locator('input');
  const address = `${server.origin}/#open=W1`;
  await expect(field).toBeVisible();
  await expect(field).toHaveValue(address);
  await expect(field).toBeFocused();
  expect(await field.evaluate((el) => /** @type {HTMLInputElement} */ (el).readOnly)).toBe(true);
  expect(await field.evaluate((el) => {
    const input = /** @type {HTMLInputElement} */ (el);
    return [input.selectionStart, input.selectionEnd];
  })).toEqual([0, address.length]);
  await expect(screen.getByRole('button', { name: 'Copy link' })).toBeVisible();
});

test('Pair this browser drops the link: the laptop paired then is sent none', async ({ page, server }) => {
  const laptop = server.laptops[0];
  await page.goto(`${server.origin}/#open=W1`);
  await page.locator('[data-state="not-paired"]').getByRole('button', { name: 'Pair this browser' }).click();
  await openPasteScreen(page);
  await pasteLink(page, server.pairingLink(laptop, { decision: 'allow' }));
  await submitName(page);
  await waitForAppFrame(page);
  await waitForAppText(page);
  await appRoundTrip(page, laptop);
  expect(opensOf(laptop)).toEqual([]);
});

test('a link opened during pairing reaches the first app frame', async ({ page, server }) => {
  const laptop = server.laptops[0];
  await page.goto(server.pairingLink(laptop, { decision: 'allow' }));
  await expect(page.locator('[data-state="name"]')).toBeVisible();
  await followFragment(page, server, 'open=W1');
  await expect(page.locator('[data-state="name"]')).toBeVisible();
  await submitName(page);
  await waitForAppFrame(page);
  await expect.poll(() => opensOf(laptop)).toEqual([{ id: 1, worktree: 'W1', terminal: null }]);
});

// --- several laptops ------------------------------------------------------------------------------

test('several laptops: a fresh start goes to the one that connected last', async ({ page, server }) => {
  const { mbp, mini } = await pairTwo(page, server);
  await freshStart(page, server, 'open=W1');
  await waitForAppFrame(page);
  await expect(stripButton(page).locator('b')).toHaveText('acme-mini');
  await expect.poll(() => opensOf(mini)).toEqual([{ id: 1, worktree: 'W1', terminal: null }]);
  expect(opensOf(mbp)).toEqual([]);
});

test('several laptops none of which has connected: the Laptops screen asks to pick, and the pick gets the link', async ({ page, server }) => {
  const { mini } = await pairTwo(page, server);
  // A page of the loader's origin that is not the loader, so nothing writes the store meanwhile.
  await page.goto(`${server.origin}/__test/blank.html`);
  await forgetConnections(page);
  await freshStart(page, server, 'open=W1');
  const list = page.locator('[data-state="laptops"]');
  await expect(list.locator('.pickline')).toHaveText('Pick the laptop that has this worktree');
  await openLaptop(page, 'acme-mini');
  await expect.poll(() => opensOf(mini)).toEqual([{ id: 1, worktree: 'W1', terminal: null }]);
});

test('missing shows the other laptops; a switch sends the link again, a laptop tried reads Not here, and Close ends the link', async ({ page, server }) => {
  const { mbp, mini } = await pairTwo(page, server);
  await followFragment(page, server, 'open=W1&terminal=T1');
  await expect.poll(() => opensOf(mini)).toEqual([{ id: 1, worktree: 'W1', terminal: 'T1' }]);

  await answer(mini, 1, 'missing');
  const sheet = page.locator('[data-state="missing"]');
  await expect(sheet.locator('.sh-title')).toHaveText('No such worktree on acme-mini. It may be archived, or on another laptop.');
  await expect(sheet.locator('.ldi')).toHaveCount(1);
  await expect(sheet.locator('.ldi')).toContainText('acme-mbp');
  await sheet.locator('.ldi').click();
  await waitForAppText(page);
  await expect(stripButton(page).locator('b')).toHaveText('acme-mbp');
  await expect.poll(() => opensOf(mbp)).toEqual([{ id: 1, worktree: 'W1', terminal: 'T1' }]);

  await answer(mbp, 1, 'missing');
  await expect(sheet.locator('.sh-title')).toHaveText('No such worktree on acme-mbp. It may be archived, or on another laptop.');
  await expect(sheet.locator('.ldi small')).toHaveText(['Not here']);
  await sheet.getByRole('button', { name: 'Close' }).click();
  await expect(sheet).toHaveCount(0);

  // Ended: a new app frame is sent nothing.
  await restartApp(page, server, mbp);
  expect(opensOf(mbp)).toHaveLength(1);
});

test('pairing a new laptop through Pair a laptop ends a link held for another: the new laptop is sent none', async ({ page, server }) => {
  const { laptop: mbp } = await pairViaFragment(page, server);
  await waitForAppText(page);
  await followFragment(page, server, 'open=W1');
  await expect.poll(() => opensOf(mbp)).toHaveLength(1);
  const mini = await server.addLaptop({ laptopName: 'acme-mini' });
  await openPairScreen(page);
  await openPasteScreen(page);
  await pasteLink(page, server.pairingLink(mini, { decision: 'allow' }));
  await submitName(page);
  await waitForAppFrame(page);
  await waitForAppText(page);
  await expect(stripButton(page).locator('b')).toHaveText('acme-mini');
  await appRoundTrip(page, mini);
  expect(opensOf(mini)).toEqual([]);
});

test('a manual switch ends the link', async ({ page, server }) => {
  const { mbp, mini } = await pairTwo(page, server);
  await followFragment(page, server, 'open=W1');
  await expect.poll(() => opensOf(mini)).toHaveLength(1);
  let menu = await openStripMenu(page);
  await menu.getByRole('menuitemradio', { name: /acme-mbp/ }).click();
  await waitForAppText(page);
  await expect(stripButton(page).locator('b')).toHaveText('acme-mbp');
  await appRoundTrip(page, mbp);
  expect(opensOf(mbp)).toEqual([]);

  menu = await openStripMenu(page);
  await menu.getByRole('menuitemradio', { name: /acme-mini/ }).click();
  await waitForAppText(page);
  await appRoundTrip(page, mini);
  expect(opensOf(mini)).toHaveLength(1);
});

// --- what keeps a link and what ends it ---------------------------------------------------------

test('a new app frame is sent a held link again, and none once the app answers opened', async ({ page, server }) => {
  const { laptop } = await pairViaFragment(page, server);
  await waitForAppText(page);
  await followFragment(page, server, 'open=W1');
  await expect.poll(() => opensOf(laptop)).toHaveLength(1);
  await restartApp(page, server, laptop);
  expect(opensOf(laptop)).toEqual([{ id: 1, worktree: 'W1', terminal: null }, { id: 1, worktree: 'W1', terminal: null }]);

  await answer(laptop, 1, 'opened');
  await appRoundTrip(page, laptop);
  await restartApp(page, server, laptop);
  expect(opensOf(laptop)).toHaveLength(2);
});

test('a history replace from the app keeps the link', async ({ page, server }) => {
  const { laptop } = await pairViaFragment(page, server);
  await waitForAppText(page);
  await followFragment(page, server, 'open=W1');
  await expect.poll(() => opensOf(laptop)).toHaveLength(1);
  expect(await laptop.sendApp(deviceRoom(laptop), { kind: 'event', event: 'debug.replace', data: {} })).toBe(true);
  await appRoundTrip(page, laptop);
  await answer(laptop, 1, 'missing');
  const sheet = page.locator('[data-state="missing"]');
  await expect(sheet.locator('.sh-title')).toHaveText('No such worktree on acme-mbp. It may be archived, or on another laptop.');
  await expect(sheet.getByRole('button', { name: 'Close' })).toBeFocused();
});

// --- Open a link… ------------------------------------------------------------------------------

test('Open a link… takes a worktree link, a pairing link, or says it is not a TBD link', async ({ page, server }) => {
  const { laptop } = await pairViaFragment(page, server);
  await waitForAppText(page);
  const screen = page.locator('[data-state="open-link"]');
  const openLinkScreen = async () => {
    const menu = await openStripMenu(page);
    await menu.getByRole('menuitem', { name: 'Open a link…' }).click();
    await expect(screen).toBeVisible();
    await expect(screen.locator('#paste-link')).toBeFocused();
  };

  await openLinkScreen();
  await screen.locator('#paste-link').fill('hello');
  await screen.getByRole('button', { name: 'Continue' }).click();
  await expect(screen.locator('.refusal')).toHaveText("That isn't a TBD link.");
  await expect(screen.locator('#paste-link')).toHaveValue('hello');

  await screen.locator('#paste-link').fill('https://acme.example/tbd/open/?worktree=W7&terminal=T7');
  await screen.getByRole('button', { name: 'Continue' }).click();
  await waitForAppText(page);
  await expect(stripButton(page).locator('b')).toHaveText('acme-mbp');
  await expect.poll(() => opensOf(laptop)).toEqual([{ id: 1, worktree: 'W7', terminal: 'T7' }]);

  const mini = await server.addLaptop({ laptopName: 'acme-mini' });
  await openLinkScreen();
  await screen.locator('#paste-link').fill(server.pairingLink(mini, { decision: 'allow' }));
  await screen.getByRole('button', { name: 'Continue' }).click();
  await expect(page.locator('[data-state="name"]')).toContainText('Found acme-mini.');

  // The link held for acme-mbp ends with the pairing: acme-mini is sent none.
  await submitName(page);
  await waitForAppFrame(page);
  await waitForAppText(page);
  await expect(stripButton(page).locator('b')).toHaveText('acme-mini');
  await appRoundTrip(page, mini);
  expect(opensOf(mini)).toEqual([]);
});
