// The worktree link the page holds for the app. A hand-off fragment or a pasted link starts a
// request; the page sends it to each app frame that starts while it is held, and the app's
// answer, matched by `id`, ends it or marks the laptop as tried.
//
// The request lives in memory only: never in IndexedDB, browser storage or a history entry. A
// new request replaces a held one, and an answer to an earlier one is ignored.

import { isLinkID } from './links.js';

/** @typedef {import('./frame.js').OpenRequest} OpenRequest */
/** @typedef {import('./frame.js').OpenResult} OpenResult */

/**
 * The held request: what goes to the app, and the laptops that answered `missing`.
 * @typedef {{ id: number, worktree: string, terminal: string | null, tried: ReadonlySet<string> }} HeldOpen
 */

/** The page's open request, at most one at a time. */
export class OpenRequests {
  /** The last ID handed out; the first request gets 1. */
  #lastID = 0;
  /** @type {{ id: number, worktree: string, terminal: string | null, tried: Set<string> } | null} */
  #held = null;

  /**
   * Starts a request with the next ID, in place of any held one.
   * @param {string} worktree
   * @param {string | null} terminal
   * @returns {HeldOpen}
   * @throws {RangeError} for an ID that fails `isLinkID`
   */
  begin(worktree, terminal) {
    if (!isLinkID(worktree) || (terminal !== null && !isLinkID(terminal))) {
      throw new RangeError('not a worktree or tab ID');
    }
    this.#lastID += 1;
    this.#held = { id: this.#lastID, worktree, terminal, tried: new Set() };
    return /** @type {HeldOpen} */ (this.held());
  }

  /**
   * The held request, as a copy, or null.
   * @returns {HeldOpen | null}
   */
  held() {
    const held = this.#held;
    return held === null ? null : { ...held, tried: new Set(held.tried) };
  }

  /**
   * The `open` message for an app frame, or null when nothing is held.
   * @returns {OpenRequest | null}
   */
  forFrame() {
    const held = this.#held;
    return held === null ? null : { id: held.id, worktree: held.worktree, terminal: held.terminal };
  }

  /**
   * Takes the app's answer. `opened` and `cancelled` end the request; `missing` keeps it and
   * marks `laptopID` as tried.
   * @param {number} id
   * @param {OpenResult} result
   * @param {string} laptopID the laptop whose app answered
   * @returns {'ignored' | 'done' | 'missing'} `ignored` for an answer to a request that is not
   *   the held one
   */
  answer(id, result, laptopID) {
    const held = this.#held;
    if (held === null || id !== held.id) return 'ignored';
    if (result === 'missing') {
      held.tried.add(laptopID);
      return 'missing';
    }
    this.#held = null;
    return 'done';
  }

  /** Drops the held request: the user closed the sheet, switched laptops or chose to pair. */
  end() {
    this.#held = null;
  }
}
