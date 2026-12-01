/**
 * The app's state, and the small external store that holds it. React reads the store through
 * `useSyncExternalStore` (`context.tsx`); everything else reads and writes it through the
 * actions (`actions/`). This module imports nothing from React, so Node tests load it.
 *
 * The state is plain, immutable data. An update builds a new object for each part it changes
 * and keeps every other part as the same object, so a `!==` check tells what changed. A
 * function that changes nothing returns its input itself.
 */

import type { HostEnv } from '../env.ts';
import type { OpenResult } from '../host.ts';
import type { PhoneGroupLayout, PhoneRow, PhoneSessionRef } from '../protocol/types.ts';
import { emptyPrompts } from './prompts.ts';
import type { PromptsState } from './prompts.ts';
import type { RemoteFilterPending } from './remoteFilter.ts';
import { emptySheets } from './sheets.ts';
import type { SheetsState } from './sheets.ts';
import { emptyTranscript } from './transcript.ts';
import type { TranscriptState } from './transcript.ts';

/** The screen the app shows: the sessions list, or one session. */
export type Route = { screen: 'sessions' } | { screen: 'session'; ref: PhoneSessionRef };

/** The sheet over the screen. Every sheet but `new` acts on the open session. */
export type SheetState = { name: 'menu' } | { name: 'switch' } | { name: 'switch-confirm'; profileID: string } | { name: 'fork' }
  | { name: 'model' } | { name: 'new'; repoID: string; repoName: string };

/** The open session header's dropdown: the account menu, which may be asking about one profile, or the model menu. */
export type MenuState = { name: 'account'; askProfileID: string | null } | { name: 'model' };

/**
 * A session to open once the list shows it: one the laptop made for this phone (a fork, a
 * created remote session) but has not listed yet, or one a history entry names before the list
 * has fully arrived. The phone acts only on sessions its list shows, so it opens one only then
 * (`resolvePendingOpen` in `route.ts`).
 * - `{ ref }`: opens that session. It toasts nothing; the action that made it toasts when the
 *   laptop replies.
 * - `{ ref, restore: true }`: a restore. The loader named the session's history entry in a
 *   `route` message (`onRoute` in `actions/shell.ts`) while the list was still on its way, as
 *   at start. It opens as `{ ref }` does, and is dropped once the list is complete without the
 *   session (`applySessions` in `events.ts`). Either way the entry is rewritten to the screen
 *   that shows, and none is added.
 * - `{ worktreeID, toast }`: waits for the worktree row with that ID to list a session, and
 *   opens its first one. `toast` is a template: when it is not null, opening shows it with
 *   every `{name}` replaced by the row's name, so `'Created {name}'` reads "Created fix-login".
 * - `{ worktreeID, terminalID, link: true, requestID }` (`LinkOpen`): a worktree link the user
 *   opened, which the loader passed on in its `open` request `requestID` (`onOpen` in
 *   `actions/shell.ts`). It waits for the worktree's row, and opens the tab `terminalID` names
 *   when the row lists it, and the row's first session otherwise. A row that lists no session
 *   may be a worktree just made, whose first session is still on its way, so it waits on, with
 *   `seenEmpty` set; when a list that arrives later still shows the row with no session, or
 *   `EMPTY_ROW_WAIT_MS` passes with none, as for a worktree with only shell tabs, it opens
 *   nothing and toasts so (`followLink` in `events.ts`). Once the list is
 *   complete without the row, it is dropped as `missing`. Either way the list's answer goes in
 *   `linkAnswer`. It matches IDs whatever the case of their letters, since a link may carry a
 *   UUID in either case.
 *
 * Opening it clears `pendingOpen`. So does a navigation the user makes, `openSession` or a move
 * to another history entry (`onRoute` in `actions/shell.ts`), so a fork or create the user has
 * moved away from never takes them to it. A navigation made while the fork or create is still
 * in flight counts too, though no open waits yet: its action takes a mark (`navMark`) when it
 * sends the request and passes it to `openPending` with the reply, which drops the open when the
 * user has navigated since (`nav`). A link open that leaves `pendingOpen` any way but through
 * `linkAnswer` is answered `cancelled`.
 */
export type PendingOpen = { ref: PhoneSessionRef; restore?: true } | { worktreeID: string; toast: string | null } | LinkOpen;

/**
 * A worktree link the user opened, waiting for the list (`PendingOpen`). `seenEmpty` is set
 * once the laptop's current list has shown its row with no session.
 */
export type LinkOpen = { worktreeID: string; terminalID: string | null; link: true; requestID: number; seenEmpty?: true };

/** How the list settled a link open (`UIState.linkAnswer`). A cancel is the shell's to tell. */
export type LinkAnswer = { requestID: number; result: Exclude<OpenResult, 'cancelled'> };

export interface UIState {
  route: Route;
  sheet: SheetState | null;
  menu: MenuState | null;
  showDetails: boolean;
  /** Collapsed groups, by group ID. A group is expanded when its ID is absent. */
  collapsed: Readonly<Record<string, true>>;
  /** The row of the session opened last, which the list marks. */
  lastRowID: string | null;
  /** The toast showing. Each new toast has a new `id`, so the same text twice shows twice. */
  toast: { id: number; text: string } | null;
  pendingOpen: PendingOpen | null;
  /**
   * How the list settled the last link open it settled (`LinkOpen`), or null before the first.
   * Each answer is a new object, so the shell sends the loader one whenever this changes
   * (`actions/shell.ts`).
   */
  linkAnswer: LinkAnswer | null;
  /**
   * How many navigations the user has made: each `openSession` that changed the route, each
   * move to a history entry (`onRoute`), the back chevron's included, even onto the screen that
   * shows, and each worktree link the user opened (`onOpen`). A route change an event or a
   * pending open makes does not count. `navMark` reads it.
   */
  nav: number;
  /** Why the laptop refused the last action on a session, shown with it, by `refKey` of the session. */
  refusal: Readonly<Record<string, string>>;
  /** Unsent composer text, by `refKey` of the session. */
  drafts: Readonly<Record<string, string>>;
  /**
   * The phone's own value of a repo's filter for registry-provider sessions, by repo ID, while a
   * tap on its chip waits for the laptop's list to settle it (`state/remoteFilter.ts`).
   */
  remoteFilterPending: Readonly<Record<string, RemoteFilterPending>>;
}

/**
 * The sessions list as the laptop sent it. `layout` is the laptop sidebar's groups, each with
 * its rows' IDs in order; `rows` holds each row by its ID, on a null prototype, so a row ID
 * such as `constructor` reads no inherited member.
 *
 * A placement in `layout` can name a row that `rows` does not hold: a snapshot with `more` set
 * sends its remaining rows as later events. Everything that reads the list skips such a
 * placement until its row arrives, and until then an open session stays open even when no row
 * holds it yet (`resolveRoute` in `route.ts`).
 */
export interface SessionsData {
  layout: readonly PhoneGroupLayout[];
  rows: Readonly<Record<string, PhoneRow>>;
}

export interface AppState {
  /**
   * The channel to the laptop. `subscribed` turns true at the first `sessions.subscribe` reply
   * and stays true across drops, so the list stays on screen while the loader reconnects.
   * `error` is a refused subscribe's message, shown with "Try again" while `subscribed` is false.
   * It clears when the next subscribe goes out, from a channel up or from "Try again".
   *
   * `current` says the list is the laptop's as of this connection: since the latest channel up,
   * a subscribe has answered with a snapshot, or with a replay whose missed events have all
   * arrived. It turns false at each channel up and down. A list kept from before a drop may lack
   * what the laptop made while the phone was away, so a link open is answered `missing` only
   * while `current` holds (`followLink` in `events.ts`).
   */
  conn: { up: boolean; subscribed: boolean; error: string | null; current: boolean };
  /** The loader's view of the screen, null until its first `env` message. */
  env: HostEnv | null;
  sessions: SessionsData;
  ui: UIState;
  transcript: TranscriptState;
  prompts: PromptsState;
  /** What the menus and sheets load or wait on: profiles, providers, a create in progress (`state/sheets.ts`). */
  sheets: SheetsState;
}

export interface Store {
  get(): AppState;
  /**
   * Replaces the state with `fn`'s result, and notifies every listener when the result is a
   * new object. `fn` returns the state itself to change nothing.
   */
  update(fn: (s: AppState) => AppState): void;
  /** Adds a listener, and returns the function that removes it. */
  subscribe(l: () => void): () => void;
}

/** The sessions route. It is shared, since a route is never changed in place. */
export const SESSIONS_ROUTE: Route = Object.freeze({ screen: 'sessions' });

/** A record with no prototype, so a key such as `constructor` reads nothing inherited. */
export function emptyRecord<V>(): Record<string, V> {
  return Object.create(null) as Record<string, V>;
}

export function initialState(): AppState {
  return {
    conn: { up: false, subscribed: false, error: null, current: false },
    env: null,
    sessions: { layout: [], rows: emptyRecord() },
    ui: {
      route: SESSIONS_ROUTE,
      sheet: null,
      menu: null,
      showDetails: false,
      collapsed: emptyRecord(),
      lastRowID: null,
      toast: null,
      pendingOpen: null,
      linkAnswer: null,
      nav: 0,
      refusal: emptyRecord(),
      drafts: emptyRecord(),
      remoteFilterPending: emptyRecord(),
    },
    transcript: emptyTranscript(),
    prompts: emptyPrompts(),
    sheets: emptySheets(),
  };
}

/**
 * The toast after `ui`'s: `text`, with an ID one past the one showing. The ID starts over at
 * 1 once no toast shows, which is enough for the Toast to tell one toast from the next.
 */
export function nextToast(ui: UIState, text: string): { id: number; text: string } {
  return { id: (ui.toast?.id ?? 0) + 1, text };
}

export function createStore(initial: AppState = initialState()): Store {
  let state = initial;
  const listeners = new Set<() => void>();
  return {
    get: () => state,
    update(fn) {
      const next = fn(state);
      if (next === state) return;
      state = next;
      // A copy, so a listener that subscribes or unsubscribes does not change this round.
      for (const listener of [...listeners]) listener();
    },
    subscribe(l) {
      listeners.add(l);
      return () => {
        listeners.delete(l);
      };
    },
  };
}
