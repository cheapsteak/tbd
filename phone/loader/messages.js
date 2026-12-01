import { formatCode } from './format.js';

/** User-facing strings. The first five are spec 8.1 copy, verbatim. */
export const MESSAGES = Object.freeze({
  offline: 'Laptop offline',
  updateTBD: 'Update TBD on this laptop',
  reload: 'Reload this page',
  /** @param {string} name */
  removed: (name) => `This phone was removed from ${name}`,
  relay: "Can't reach the relay",
  replaced: 'Connected in another tab',
  /** @param {string} name */
  keyMissing: (name) => `This phone's key for ${name} is missing. Forget it and pair again.`,
  /** @param {string} laptop */
  denied: (laptop) => `${laptop} did not allow this phone`,
  expired: 'The pairing code expired',
  invalidCode: 'This pairing code is no longer valid. Make a new one on the laptop.',
  notLink: 'This is not a TBD pairing link.',
  damagedLink: 'This pairing link is damaged. Make a new one on the laptop.',
  camera: 'Camera unavailable. Paste the link instead.',
  badName: 'Use 1 to 64 letters, with no control characters.',
  /** @param {string} code */
  checkCode: (code) => `Check this code on your laptop: ${formatCode(code)}`,
  // Status and hint text of the laptops list and the header strip, in the mocks' words.
  online: 'Online',
  offlineRow: 'Offline',
  reconnecting: 'Reconnecting…',
  homeScreenHint: "Add this page to your Home Screen. Safari then keeps this phone's keys, even after a week without a visit.",
  // Worktree links, in the words of docs/specs/2026-11-24-phone-worktree-links-design.md.
  notPaired: "This browser isn't paired with TBD.",
  notPairedHelp: 'Paired in Safari? Open this link in Safari. Paired in the Home Screen app? Copy the link, open the app, then use Open a link… in the laptop menu.',
  copyLink: 'Copy link',
  copied: 'Copied',
  pairThisBrowser: 'Pair this browser',
  pickLaptop: 'Pick the laptop that has this worktree',
  /** @param {string} laptop */
  noSuchWorktree: (laptop) => `No such worktree on ${laptop}. It may be archived, or on another laptop.`,
  notHere: 'Not here',
  close: 'Close',
  openALink: 'Open a link…',
  notTBDLink: "That isn't a TBD link.",
});
