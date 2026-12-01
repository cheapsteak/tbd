// The deep-link page, docs/open/index.html, which GitHub Pages serves from main:/docs. On a
// phone it never tries tbd:// and offers "Open on this phone", a link to the phone site with
// the request in the fragment. On a desktop it keeps opening tbd://.
//
// Each test serves the file at its real address with page.route, so the page runs on its own
// origin as it does live, and fulfils every other address (the phone sites) with a blank
// page. The page's `[tbd-open]` console lines and the DOM say what it did. This spec needs no
// fake laptop, so it uses Playwright's own `test`.
//
// Spec: docs/specs/2026-11-24-phone-worktree-links-design.md, sections 1, 2 and 10.

import { fileURLToPath } from 'node:url';

import { expect, test } from '@playwright/test';

/** @typedef {import('@playwright/test').Page} Page */

const PAGE_FILE = fileURLToPath(new URL('../../../../docs/open/index.html', import.meta.url));
const PAGE = 'https://cheapsteak.github.io/tbd/open/';
const DEFAULT_SITE = 'https://tbd-phone.github.io/';
const SITE_KEY = 'tbd-open.phoneSite';
const W = 'A1B2C3D4-E5F6-4A7B-8C9D-0E1F2A3B4C5D';
const T = 'F0E1D2C3-B4A5-4968-8776-655443322110';
const MAC_SAFARI = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 '
  + '(KHTML, like Gecko) Version/18.0 Safari/605.1.15';
// What Chrome on an Android tablet sends when it asks for desktop sites: no Android in it.
const LINUX_CHROME = 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 '
  + '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
const AT_REDIRECT = '[test] at redirect: ';

test.beforeEach(async ({ page }) => {
  await page.route(() => true, async (route) => {
    const url = new URL(route.request().url());
    if (url.origin + url.pathname === PAGE) {
      await route.fulfill({ path: PAGE_FILE, contentType: 'text/html; charset=utf-8' });
    } else {
      await route.fulfill({ contentType: 'text/html; charset=utf-8', body: '<!doctype html><title>blank</title>' });
    }
  });
});

/**
 * Records the page's console lines from now on.
 * @param {Page} page
 */
function recordConsole(page) {
  /** @type {string[]} */
  const lines = [];
  page.on('console', (message) => { lines.push(message.text()); });
  return lines;
}

/**
 * Opens the link page for a worktree, with a tab when one is given.
 * @param {Page} page
 * @param {string} worktree
 * @param {string} [terminal]
 */
async function openLink(page, worktree, terminal) {
  const query = new URLSearchParams({ worktree });
  if (terminal !== undefined) query.set('terminal', terminal);
  await page.goto(`${PAGE}?${query}`);
}

/**
 * Makes the page report what it shows at the moment it fires the tbd:// redirect, in a console
 * line of its own. That navigation can replace the document in a browser with no handler for
 * it, so a desktop-path test reads this line, never the DOM after the redirect.
 * @param {Page} page
 */
async function reportAtRedirect(page) {
  await page.addInitScript((prefix) => {
    const log = console.log.bind(console);
    console.log = (...args) => {
      if (String(args[0]).includes('auto-redirect')) {
        const shown = (/** @type {string} */ id) => {
          const element = /** @type {HTMLElement} */ (document.getElementById(id));
          return !element.hidden && !element.closest('[hidden]');
        };
        log(`${prefix}${JSON.stringify({
          openInTBD: shown('link'),
          href: document.getElementById('link')?.getAttribute('href'),
          macHint: shown('mac-hint'),
          phone: shown('phone'),
        })}`);
      }
      log(...args);
    };
  }, AT_REDIRECT);
}

/**
 * Waits for the line reportAtRedirect asks for and returns what it recorded.
 * @param {string[]} lines
 */
async function shownAtRedirect(lines) {
  await expect.poll(() => lines.find((line) => line.startsWith(AT_REDIRECT))).toBeTruthy();
  return JSON.parse(
    /** @type {string} */ (lines.find((line) => line.startsWith(AT_REDIRECT))).slice(AT_REDIRECT.length));
}

/** @param {Page} page */
const phoneButton = (page) => page.getByRole('link', { name: 'Open on this phone' });

/** @param {Page} page */
const savedSite = (page) => page.evaluate((key) => localStorage.getItem(key), SITE_KEY);

/**
 * Types an address into the Use another phone site fold-out and saves it.
 * @param {Page} page
 * @param {string} address
 */
async function saveSite(page, address) {
  const field = page.getByLabel('Phone site address');
  if (!(await field.isVisible())) await page.getByText('Use another phone site').click();
  await field.fill(address);
  await page.getByRole('button', { name: 'Save' }).click();
}

test.describe('on a phone', () => {
  test.skip(({ isMobile }) => !isMobile, 'the phone path');

  test('offers the phone site and never tries tbd://', async ({ page }) => {
    const lines = recordConsole(page);
    await openLink(page, W);

    await expect(phoneButton(page)).toBeVisible();
    await expect(phoneButton(page)).toHaveAttribute('href', `${DEFAULT_SITE}#open=${W}`);
    await expect(page.locator('#status')).toHaveText(`Worktree ${W}`);
    await expect(page.getByRole('button', { name: 'Copy link' })).toBeVisible();
    await expect(page.getByText('Paired in the Home Screen app, or in another app\'s browser? Copy the link, '
      + 'open TBD where you paired, then use Open a link… in the laptop menu.')).toBeVisible();
    await expect(page.getByText('Use another phone site')).toBeVisible();
    await expect(page.locator('#link')).toBeHidden();
    await expect(page.locator('#mac-hint')).toBeHidden();
    // With no saved site, the button names no host and there is nothing to reset.
    await expect(page.locator('#phone-host')).toBeHidden();
    await expect(page.getByRole('button', { name: 'Use the default' })).toBeHidden();

    await expect.poll(() => lines.some((line) => line.includes('[tbd-open] phone: offering the phone site')))
      .toBe(true);
    // The desktop path fires its redirect 50 ms after the script starts; wait well past that.
    await page.waitForTimeout(500);
    expect(lines.filter((line) => line.includes('auto-redirect') || line.includes('tbd://'))).toEqual([]);
    expect(page.url()).toBe(`${PAGE}?worktree=${W}`);
  });

  test('a tap goes to the phone site, in the same tab, with the request in the fragment', async ({ page }) => {
    await openLink(page, W, T);
    await phoneButton(page).click();
    await expect(page).toHaveURL(`${DEFAULT_SITE}#open=${W}&terminal=${T}`);
  });

  test('the hand-off address carries a good tab and drops a bad one', async ({ page }) => {
    await openLink(page, W, T);
    await expect(phoneButton(page)).toHaveAttribute('href', `${DEFAULT_SITE}#open=${W}&terminal=${T}`);

    const lines = recordConsole(page);
    await openLink(page, W, 'bad id');
    await expect(phoneButton(page)).toHaveAttribute('href', `${DEFAULT_SITE}#open=${W}`);
    await expect.poll(() => lines.some((line) => line.includes('terminal param invalid'))).toBe(true);
  });

  test('a typed phone site is saved and used, and Use the default clears it', async ({ page }) => {
    await openLink(page, W, T);
    await saveSite(page, 'https://acme-loader.github.io/x/');

    await expect(phoneButton(page)).toHaveAttribute('href', `https://acme-loader.github.io/x/#open=${W}&terminal=${T}`);
    await expect(page.locator('#phone-host')).toHaveText('acme-loader.github.io');
    await expect(page.getByRole('alert')).toBeHidden();
    expect(await savedSite(page)).toBe('https://acme-loader.github.io/x/');

    // The next link uses it too.
    await openLink(page, W);
    await expect(phoneButton(page)).toHaveAttribute('href', `https://acme-loader.github.io/x/#open=${W}`);
    await expect(page.locator('#phone-host')).toHaveText('acme-loader.github.io');

    await page.getByRole('button', { name: 'Use the default' }).click();
    await expect(phoneButton(page)).toHaveAttribute('href', `${DEFAULT_SITE}#open=${W}`);
    await expect(page.locator('#phone-host')).toBeHidden();
    await expect(page.getByRole('button', { name: 'Use the default' })).toBeHidden();
    expect(await savedSite(page)).toBeNull();

    await phoneButton(page).click();
    await expect(page).toHaveURL(`${DEFAULT_SITE}#open=${W}`);
  });

  test('a site that is not a plain https address is refused, with the reason', async ({ page }) => {
    await openLink(page, W);
    for (const address of [
      'http://evil.example/',
      'https://a.example/?q=1',
      'https://a.example/?',
      'https://a.example/#x',
      'https://user:pw@a.example/',
      'javascript:alert(1)',
      'not an address',
    ]) {
      await saveSite(page, address);
      await expect(page.getByRole('alert'), address).toBeVisible();
      await expect(page.getByRole('alert'), address).not.toBeEmpty();
      await expect(phoneButton(page), address).toHaveAttribute('href', `${DEFAULT_SITE}#open=${W}`);
      expect(await savedSite(page), address).toBeNull();
    }

    // A good address after a refused one clears the reason.
    await saveSite(page, 'https://acme-loader.github.io/');
    await expect(page.getByRole('alert')).toBeHidden();
    await expect(phoneButton(page)).toHaveAttribute('href', `https://acme-loader.github.io/#open=${W}`);
  });

  test('a saved value that fails the check falls back to the default', async ({ page }) => {
    await openLink(page, W);
    for (const junk of ['javascript:alert(1)', 'http://evil.example/', 'https://a.example/?q=1', 'junk']) {
      await page.evaluate(([key, value]) => localStorage.setItem(key, value), [SITE_KEY, junk]);
      await page.reload();
      await expect(phoneButton(page), junk).toHaveAttribute('href', `${DEFAULT_SITE}#open=${W}`);
      await expect(page.locator('#phone-host'), junk).toBeHidden();
      await expect(page.getByRole('button', { name: 'Use the default' }), junk).toBeHidden();
    }
  });

  test('storage that throws leaves the default site working and hides the fold-out', async ({ page }) => {
    await page.addInitScript(() => {
      const refuse = () => { throw new DOMException('storage is off', 'SecurityError'); };
      Storage.prototype.getItem = refuse;
      Storage.prototype.setItem = refuse;
      Storage.prototype.removeItem = refuse;
    });
    const lines = recordConsole(page);
    await openLink(page, W, T);

    await expect(phoneButton(page)).toHaveAttribute('href', `${DEFAULT_SITE}#open=${W}&terminal=${T}`);
    await expect(page.getByText('Use another phone site')).toBeHidden();
    await expect.poll(() => lines.some((line) => line.includes('[tbd-open] phone: storage unavailable'))).toBe(true);

    await phoneButton(page).click();
    await expect(page).toHaveURL(`${DEFAULT_SITE}#open=${W}&terminal=${T}`);
  });

  test('storage that reads but will not save keeps the fold-out open and says why', async ({ page }) => {
    await page.addInitScript(() => {
      Storage.prototype.setItem = () => { throw new DOMException('storage is full', 'QuotaExceededError'); };
    });
    const lines = recordConsole(page);
    await openLink(page, W);
    await saveSite(page, 'https://acme-loader.github.io/');

    await expect(page.getByRole('alert')).toHaveText('This browser won\'t keep a phone site.');
    await expect(page.getByLabel('Phone site address')).toBeVisible();
    await expect(phoneButton(page)).toHaveAttribute('href', `${DEFAULT_SITE}#open=${W}`);
    await expect(page.locator('#phone-host')).toBeHidden();
    expect(await savedSite(page)).toBeNull();
    await expect.poll(() => lines.some((line) => line.includes('[tbd-open] phone: could not save the phone site'))).toBe(true);
  });

  test('Copy link copies this page\'s address', async ({ page }) => {
    await page.addInitScript(() => {
      Object.defineProperty(navigator, 'clipboard', {
        configurable: true,
        value: {
          /** @param {string} text */
          writeText(text) {
            /** @type {any} */ (window).copiedText = text;
            return Promise.resolve();
          },
        },
      });
    });
    await openLink(page, W, T);
    await page.getByRole('button', { name: 'Copy link' }).click();

    await expect(page.locator('#copy-note')).toHaveText('Link copied.');
    expect(await page.evaluate(() => /** @type {any} */ (window).copiedText)).toBe(page.url());
    await expect(page.locator('#copy-field')).toBeHidden();
  });

  test('where the clipboard refuses, Copy link shows the address selected in a field', async ({ page }) => {
    await page.addInitScript(() => {
      Object.defineProperty(navigator, 'clipboard', {
        configurable: true,
        value: { writeText: () => Promise.reject(new DOMException('no', 'NotAllowedError')) },
      });
    });
    await openLink(page, W);
    await page.getByRole('button', { name: 'Copy link' }).click();

    const field = page.locator('#copy-field');
    await expect(field).toBeVisible();
    await expect(field).toHaveValue(page.url());
    await expect(field).toHaveAttribute('readonly', '');
    await expect(field).toBeFocused();
    const selection = await field.evaluate((element) => {
      const input = /** @type {HTMLInputElement} */ (element);
      return { start: input.selectionStart, end: input.selectionEnd };
    });
    expect(selection).toEqual({ start: 0, end: page.url().length });
  });

  // iOS Safari ignores a focus() that a tap did not start, so the field is shown and selected
  // during the tap, not once the clipboard answers. A clipboard that never answers shows it.
  test('Copy link shows the address selected during the tap, before the clipboard answers', async ({ page }) => {
    await page.addInitScript(() => {
      Object.defineProperty(navigator, 'clipboard', {
        configurable: true,
        value: { writeText: () => new Promise(() => {}) },
      });
    });
    await openLink(page, W);
    await page.getByRole('button', { name: 'Copy link' }).click();

    const field = page.locator('#copy-field');
    await expect(field).toBeVisible();
    await expect(field).toHaveValue(page.url());
    await expect(field).toBeFocused();
    const selection = await field.evaluate((element) => {
      const input = /** @type {HTMLInputElement} */ (element);
      return { start: input.selectionStart, end: input.selectionEnd };
    });
    expect(selection).toEqual({ start: 0, end: page.url().length });
    await expect(page.locator('#copy-note')).toHaveText('');
  });
});

test.describe('on a desktop', () => {
  test.skip(({ isMobile }) => isMobile, 'the desktop path');

  test('still tries tbd:// and offers Open in TBD', async ({ page }) => {
    await reportAtRedirect(page);
    const lines = recordConsole(page);
    await openLink(page, W, T);

    expect(await shownAtRedirect(lines)).toEqual({
      openInTBD: true,
      href: `tbd://open?worktree=${W}&terminal=${T}`,
      macHint: true,
      phone: false,
    });
    expect(lines.some((line) => line.includes('[tbd-open] auto-redirect'))).toBe(true);
    expect(lines.filter((line) => line.includes('[tbd-open] phone:'))).toEqual([]);
  });

  // A tablet asking for desktop sites names a desktop system; only touch tells it apart.
  for (const { tablet, userAgent, desktop } of [
    { tablet: 'an iPad', userAgent: MAC_SAFARI, desktop: 'a Mac' },
    { tablet: 'an Android tablet', userAgent: LINUX_CHROME, desktop: 'a Linux desktop' },
  ]) {
    test.describe(`${tablet} asking for desktop sites`, () => {
      test.use({ userAgent });

      test('with touch, gets the phone path', async ({ page }) => {
        await page.addInitScript(() => {
          Object.defineProperty(navigator, 'maxTouchPoints', { configurable: true, get: () => 5 });
        });
        const lines = recordConsole(page);
        await openLink(page, W);

        await expect(phoneButton(page)).toHaveAttribute('href', `${DEFAULT_SITE}#open=${W}`);
        await expect(page.locator('#link')).toBeHidden();
        await page.waitForTimeout(500);
        expect(lines.filter((line) => line.includes('auto-redirect'))).toEqual([]);
      });

      test(`without touch, ${desktop} keeps the desktop path`, async ({ page }) => {
        await reportAtRedirect(page);
        const lines = recordConsole(page);
        await openLink(page, W);

        expect(await shownAtRedirect(lines)).toEqual({
          openInTBD: true,
          href: `tbd://open?worktree=${W}`,
          macHint: true,
          phone: false,
        });
      });
    });
  }
});

test.describe('a bad worktree', () => {
  for (const worktree of ['', 'bad id', 'x'.repeat(129)]) {
    test(`${JSON.stringify(worktree.length > 20 ? `${worktree.slice(0, 8)}…` : worktree)} shows the error and offers nothing`, async ({ page }) => {
      const lines = recordConsole(page);
      await page.goto(worktree ? `${PAGE}?${new URLSearchParams({ worktree })}` : PAGE);

      await expect(page.locator('#status')).toHaveText('Missing or invalid ?worktree= parameter.');
      await expect(page.locator('#phone')).toHaveAttribute('hidden', '');
      await expect(page.locator('#manual')).toHaveAttribute('hidden', '');
      await page.waitForTimeout(500);
      expect(lines.filter((line) => line.includes('auto-redirect') || line.includes('[tbd-open] phone:'))).toEqual([]);
    });
  }
});
