/**
 * Each event from the laptop, folded into the state by the slice it is about. Everything here
 * is pure: the effects a change of route calls for, opening or closing a transcript, are the
 * shell actions' (`onEvent` in `actions/shell.ts`).
 */

import type { AppEvent } from '../protocol/types.ts';
import { applyPromptChanged, clearStaleRefusals } from './prompts.ts';
import { followLayout, followSessionsChanged } from './remoteFilter.ts';
import { findSession, linkRow, pendingOpenTarget, resolveRoute, restoreRef, sameRoute } from './route.ts';
import { applySessionsChanged, isComplete } from './sessionsData.ts';
import { nextToast } from './store.ts';
import type { AppState, LinkAnswer, LinkOpen, PendingOpen, Route, SessionsData, UIState } from './store.ts';
import { addReceipt, applyTranscriptEvent } from './transcript.ts';

/** The slice functions `applyEvent` calls, as a seam for tests. */
export interface EventSlices {
  applyTranscriptEvent: typeof applyTranscriptEvent;
  applyPromptChanged: typeof applyPromptChanged;
  addReceipt: typeof addReceipt;
}

const SLICES: EventSlices = { applyTranscriptEvent, applyPromptChanged, addReceipt };

/**
 * `state` with `event` folded in:
 * - `sessions.changed` merges into the list (`applySessionsChanged`), and the route follows
 *   the list (`applySessions`); with or without a layout, it ends each filter chip's wait the
 *   laptop took already (`followSessionsChanged`);
 * - `transcript.*` goes to the transcript slice (`applyTranscriptEvent`);
 * - `prompt.changed` goes to the prompt slice (`applyPromptChanged`, with the session the route
 *   shows), and each receipt that gives goes to the transcript (`addReceipt`), in order.
 *
 * It returns `state` itself when no slice changed.
 */
export function applyEvent(state: AppState, event: AppEvent): AppState {
  return applyEventWith(state, event, SLICES);
}

/** `applyEvent`, with the slice functions given. */
export function applyEventWith(state: AppState, event: AppEvent, slices: EventSlices): AppState {
  switch (event.event) {
    case 'sessions.changed': {
      const next = applySessions(state, applySessionsChanged(state.sessions, event.data));
      const ui = followSessionsChanged(next.ui);
      return ui === next.ui ? next : { ...next, ui };
    }
    case 'transcript.append':
    case 'transcript.update':
    case 'transcript.reset': {
      const transcript = slices.applyTranscriptEvent(state.transcript, event);
      return transcript === state.transcript ? state : { ...state, transcript };
    }
    case 'prompt.changed': {
      const { route } = state.ui;
      const { prompts, receipts } = slices.applyPromptChanged(state.prompts, event.data, route.screen === 'session' ? route.ref : null);
      let transcript = state.transcript;
      for (const receipt of receipts) {
        transcript = slices.addReceipt(transcript, event.data.session, receipt.id, receipt.text);
      }
      if (prompts === state.prompts && transcript === state.transcript) return state;
      return { ...state, prompts, transcript };
    }
  }
}

/**
 * `state` with the list `sessions`, and the route kept to it:
 * 1. A session route whose session no row lists goes back to the sessions list, once every
 *    row the layout places has arrived (`resolveRoute`).
 * 2. Then a pending open that the list now shows opens, and is cleared. A `{ worktreeID }`
 *    open with a toast template shows it, `{name}` replaced by the row's name. A restore that a
 *    complete list does not show is cleared too: the history entry that named its session is
 *    stale, and the session must not open later, once the user has moved on. A link open is
 *    cleared once the list settles it, with its answer in `linkAnswer` (`followLink`).
 *
 * A prompt card's refusal goes once its session's `answer` capability turns from unavailable to
 * available (`clearStaleRefusals`). A new layout, a snapshot's or an event's, settles the filter
 * values the phone holds while a chip's tap waits (`followLayout`).
 *
 * A change of screen clears the menu and every sheet, since they act on the session the screen
 * showed. The one exception is `new`, which acts on a repo, not a session: it stays when the
 * route goes back to the sessions list, which it opens from, so a session that leaves the list
 * does not close it. A route to a session closes `new` too, so it never stays over the session
 * a create opened. Opening a session also marks its row (`lastRowID`).
 *
 * A session route that stands while no row lists its session, as while a partial snapshot's
 * rows are on their way, closes the menu and every sheet too, as a route to a session does.
 * The session screen waits for the row then, and they would act on a session the list does not
 * show; a menu left set would open again when the row comes.
 */
export function applySessions(state: AppState, sessions: SessionsData): AppState {
  const ui = sessions.layout === state.sessions.layout ? state.ui : followLayout(state.ui, sessions.layout);
  const followed = followList(ui, sessions, state.conn.current, true);
  return { ...state, sessions, ui: followed, prompts: clearStaleRefusals(state.prompts, state.sessions, sessions) };
}

/**
 * `state` waiting to open `p`, which opens at once when the list shows it already: a reply
 * can come after the `sessions.changed` that lists what it made.
 */
export function withPendingOpen(state: AppState, p: PendingOpen): AppState {
  return { ...state, ui: followList({ ...state.ui, pendingOpen: p }, state.sessions, state.conn.current, false) };
}

/**
 * `state` with its list marked as the laptop's current one (`conn.current`), and a link open
 * that waited settled against it, as the list's own arrival would settle it: the last event a
 * replay sends may be about a transcript, and leave the list as it was. The list does not
 * arrive again, though, so a row it shows with no session only starts the wait for its first
 * session (`followLink`).
 */
export function withCurrentList(state: AppState): AppState {
  if (state.conn.current) return state;
  const conn = { ...state.conn, current: true };
  const pending = state.ui.pendingOpen;
  const ui = pending !== null && 'link' in pending ? followLink(state.ui, pending, state.sessions, true, false) : state.ui;
  return { ...state, conn, ui };
}

/**
 * How long a link open waits for the first session of a row the laptop's current list shows
 * with none (`LinkOpen.seenEmpty`), when no later list comes to settle it: on an idle laptop, a
 * worktree with only shell tabs sends nothing more. The wait is short because a link nearly
 * always names a worktree that exists already. One just made whose first session takes longer
 * than this settles as a worktree with none, and the user stays where they are.
 */
export const EMPTY_ROW_WAIT_MS = 3000;

/**
 * `state` once `EMPTY_ROW_WAIT_MS` has passed since the laptop's current list first showed the
 * row of link open `requestID` with no session: the open settles as a later list would settle it
 * (`followLink`). It is `state` itself when that open no longer waits on such a row: it opened,
 * was answered, was cancelled or replaced, or the list is no longer current, as after a drop.
 */
export function withEmptyRowWaited(state: AppState, requestID: number): AppState {
  const p = state.ui.pendingOpen;
  if (p === null || !('link' in p) || p.requestID !== requestID || p.seenEmpty !== true || !state.conn.current) return state;
  const ui = followLink(state.ui, p, state.sessions, true, true);
  return ui === state.ui ? state : { ...state, ui };
}

/**
 * The request ID of the link open that waits on its row's first session (`EMPTY_ROW_WAIT_MS`):
 * one whose row the laptop's current list shows with no session. Null when none does.
 */
export function emptyRowWait(state: AppState): number | null {
  const p = state.ui.pendingOpen;
  return p !== null && 'link' in p && p.seenEmpty === true && state.conn.current ? p.requestID : null;
}

/** The toast for a link to a worktree whose row lists no session, such as one with only shell tabs. */
export function noSessionsText(name: string): string {
  return `${name} has no sessions to open`;
}

/**
 * `ui` with its route kept to `d`, and its pending open opened or dropped when `d` settles it.
 * `current` says `d` is the laptop's list as of this connection (`conn.current`), not the empty
 * one the app starts with, nor one kept from before a drop. `arrived` says `d` has just come
 * from the laptop, in a snapshot or an event, rather than being the list already held, looked
 * at again for a new pending open.
 */
function followList(ui: UIState, d: SessionsData, current: boolean, arrived: boolean): UIState {
  // `resolveRoute` keeps the route or goes back to the list, so it leaves no row to mark.
  const next = closeWhileUnlisted(moveTo(ui, resolveRoute(ui.route, d), null), d);
  const pending = next.pendingOpen;
  if (pending === null) return next;
  // A list that arrives settles a row seen empty before it.
  if ('link' in pending) return followLink(next, pending, d, current, arrived);
  const target = pendingOpenTarget(pending, d);
  if (target === null) return restoreRef(pending) !== null && isComplete(d) ? { ...next, pendingOpen: null } : next;
  const done: UIState = { ...moveTo(next, target.route, target.row.id), pendingOpen: null };
  if ('ref' in pending || pending.toast === null) return done;
  const name = target.row.name;
  // A function, so a `$` in the name is not read as a replacement pattern.
  return { ...done, toast: nextToast(done, pending.toast.replaceAll('{name}', () => name)) };
}

/**
 * `ui` with link open `p` settled when `d` settles it (`LinkOpen`), or `ui` itself while it
 * waits. Each way it is settled clears it and gives `linkAnswer` a new answer:
 * - the row lists a session: it opens, as a `{ worktreeID }` open does, and answers `opened`;
 * - the row lists none, as for a worktree with only shell tabs: the screen stays, a toast says
 *   so, and it answers `opened`, since the link found its worktree. A worktree just made can
 *   list its row before its first session, though, so the first current list that shows the row
 *   with none only notes it (`seenEmpty`), and the open waits on for that session, which opens
 *   when it comes. It settles (`settleEmpty`) when a later list arrives that still shows the row
 *   with none, or when `EMPTY_ROW_WAIT_MS` has passed with no such list (`withEmptyRowWaited`);
 * - the list is complete without the row: the screen stays, and it answers `missing`.
 *
 * Only the laptop's current list counts for the last two (`current`), so the open waits until a
 * subscribe has answered since the latest channel up and a replay's events have arrived, and
 * while a row the layout places has not arrived, as after a snapshot with `more` set.
 */
function followLink(ui: UIState, p: LinkOpen, d: SessionsData, current: boolean, settleEmpty: boolean): UIState {
  const target = pendingOpenTarget(p, d);
  if (target !== null) {
    return { ...moveTo(ui, target.route, target.row.id), pendingOpen: null, linkAnswer: answer(p, 'opened') };
  }
  const row = linkRow(d, p.worktreeID);
  if (row !== null) {
    if (!current) return ui;
    if (p.seenEmpty !== true) return { ...ui, pendingOpen: { ...p, seenEmpty: true } };
    if (!settleEmpty) return ui;
    return { ...ui, pendingOpen: null, linkAnswer: answer(p, 'opened'), toast: nextToast(ui, noSessionsText(row.name)) };
  }
  if (current && isComplete(d)) return { ...ui, pendingOpen: null, linkAnswer: answer(p, 'missing') };
  return ui;
}

function answer(p: LinkOpen, result: LinkAnswer['result']): LinkAnswer {
  return { requestID: p.requestID, result };
}

/**
 * `ui` showing `route`, with `rowID` marked as the row opened last when it is not null, or `ui`
 * itself when it shows that screen already. It keeps only a `new` sheet, and only on the way to
 * the sessions list (`applySessions`).
 */
function moveTo(ui: UIState, route: Route, rowID: string | null): UIState {
  if (sameRoute(ui.route, route)) return ui;
  return {
    ...ui,
    route,
    menu: null,
    sheet: route.screen === 'sessions' && ui.sheet?.name === 'new' ? ui.sheet : null,
    lastRowID: rowID ?? ui.lastRowID,
  };
}

/**
 * `ui` with no menu and no sheet when its route shows a session that no row of `d` lists, or
 * `ui` itself when it shows the list, finds its session, or has neither open.
 */
function closeWhileUnlisted(ui: UIState, d: SessionsData): UIState {
  if (ui.route.screen !== 'session' || (ui.menu === null && ui.sheet === null)) return ui;
  if (findSession(d, ui.route.ref) !== null) return ui;
  return { ...ui, menu: null, sheet: null };
}
