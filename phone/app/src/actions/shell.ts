/**
 * The shell's actions: the channel and the subscription, navigation, sheets, menus, toasts,
 * the sessions list's folding and filter chips, and links. `main.tsx` wires the client to four
 * of them, `onEvent`, `onSkipped`, `onChannelUp` and `onChannelDown`, the loader's route
 * messages to a fifth, `onRoute`, and its open messages, each a worktree link the user opened,
 * to a sixth, `onOpen`.
 *
 * Navigation keeps the history entries the loader holds for the app (`ctx.entries`) in step
 * with the route, so the phone's back button steps back through the worktrees the user moved
 * between:
 * - a move to another worktree adds an entry: from the list to a session, from a session to one
 *   in another row, or a pending open that lands in another row;
 * - a move within one worktree rewrites the current entry, so a tap on another tab, or a fork
 *   that opens beside its session, adds none;
 * - so does a move an event makes, such as the shown session leaving the list;
 * - the back chevron (`back`) asks the loader to go back, and the route message that answers
 *   sets the screen, as one does for the browser's own back and forward (`onRoute`).
 *
 * The loader holds each worktree link it passed on until the app answers it, so every link open
 * (`LinkOpen`) is answered exactly once, whichever way it ends (`answerLinks`).
 */

import { AppError } from '../client/client.ts';
import type { AppEvent, PhoneSessionRef, SessionsSubscribeParams, SessionsSubscribeResult } from '../protocol/types.ts';
import {
  applyEvent, applySessions, EMPTY_ROW_WAIT_MS, emptyRowWait, withCurrentList, withEmptyRowWaited, withPendingOpen,
} from '../state/events.ts';
import { shownFilterOn, TAKEN_WAIT_MS, tapExpired, tapFailed, tapTaken, withTap } from '../state/remoteFilter.ts';
import { findSession, linkOpen, restoreRef, sameRoute } from '../state/route.ts';
import { decodeRoute } from '../state/routeState.ts';
import { applySnapshot, isComplete } from '../state/sessionsData.ts';
import { emptyRecord, nextToast, SESSIONS_ROUTE } from '../state/store.ts';
import type { AppState, LinkOpen, MenuState, PendingOpen, Route, SessionsData, SheetState, UIState } from '../state/store.ts';
import type { ActionContext, Actions } from './index.ts';
import { errorText } from './sheets.ts';

export function shellActions(ctx: ActionContext, self: () => Actions) {
  const { store } = ctx;
  /** The number of the last tap on a filter chip, so a reply settles only its own tap (`state/remoteFilter.ts`). */
  let filterTaps = 0;
  /**
   * Per repo ID, a promise that settles once the repo's last `repo.setRemoteFilter` has, success
   * or failure: the tail of its chain of sends (`toggleRemoteFilter`). A repo has an entry only
   * from a send until the reply to its last send has been handled.
   */
  const filterChains = new Map<string, Promise<void>>();
  /**
   * The request ID of every link open the loader has sent (`onOpen`), so one it sends again is
   * dropped and never answered twice.
   */
  const linkIDs = new Set<number>();
  /** Runs `run` once `ms` milliseconds have passed (`ActionContext.after`). */
  const runAfter = ctx.after ?? ((ms: number, run: () => void): void => {
    setTimeout(run, ms);
  });

  function setUI(fn: (ui: UIState) => UIState): void {
    store.update((s) => {
      const ui = fn(s.ui);
      return ui === s.ui ? s : { ...s, ui };
    });
  }

  function setConn(conn: Partial<AppState['conn']>): void {
    store.update((s) => ({ ...s, conn: { ...s.conn, ...conn } }));
  }

  /**
   * Updates the state with `fn`, then follows a move of the route that it made rather than a
   * tap did: a pending open that became the route, or an open session that left every row. It
   * opens or closes the transcript, and keeps the history entry in step (`record`). A restore
   * (`PendingOpen`) adds no entry, because the entry it came from names its session already: one
   * that lands rewrites that entry, and one the complete list dropped, or another open replaced,
   * rewrites it to the list, which shows. Then it answers each link open that ended
   * (`answerLinks`).
   */
  function updateAndFollowRoute(fn: (s: AppState) => AppState): void {
    const before = store.get();
    store.update(fn);
    const after = store.get();
    followRoute(before, after);
    answerLinks(before, after);
    waitOnEmptyRow(before, after);
  }

  /**
   * Bumped by each wait for a linked row's first session (`waitOnEmptyRow`) and by each channel
   * drop, so a wait that ran out after a newer one began, or after a drop, does nothing.
   */
  let emptyRowWaits = 0;

  /**
   * Starts the wait for the first session of a row that a link open names (`EMPTY_ROW_WAIT_MS`),
   * when the update from `before` to `after` began one: the laptop's current list shows the row
   * with no session, and did not before, for this open. When it runs out, the open settles as a
   * worktree with none (`withEmptyRowWaited`), unless it has ended, or the wait is stale.
   */
  function waitOnEmptyRow(before: AppState, after: AppState): void {
    const requestID = emptyRowWait(after);
    if (requestID === null || emptyRowWait(before) === requestID) return;
    emptyRowWaits += 1;
    const wait = emptyRowWaits;
    runAfter(EMPTY_ROW_WAIT_MS, () => {
      if (wait === emptyRowWaits) updateAndFollowRoute((s) => withEmptyRowWaited(s, requestID));
    });
  }

  /** `updateAndFollowRoute`'s transcript and history entry, for the move from `before` to `after`. */
  function followRoute(before: AppState, after: AppState): void {
    const route = after.ui.route;
    const restore = restoreRef(before.ui.pendingOpen);
    // A restore that waits stays the same object: one that opened, was dropped or was replaced ended.
    const restoreEnded = restore !== null && after.ui.pendingOpen !== before.ui.pendingOpen;
    if (sameRoute(before.ui.route, route)) {
      if (restoreEnded) ctx.entries.replace(route);
      return;
    }
    if (route.screen === 'session') self().openTranscript(route.ref);
    else self().closeTranscript();
    if (restoreEnded && sameRoute(route, { screen: 'session', ref: restore })) ctx.entries.replace(route);
    else record(before, after);
  }

  /**
   * Tells the loader how each link open (`LinkOpen`) that ended between `before` and `after`
   * ended: as the list settled it (`UIState.linkAnswer`), `opened` or `missing`, or `cancelled`
   * when it left `pendingOpen` any other way, as a navigation the user made or a newer open that
   * took its place leaves it. A link open that the update both made and settled is answered too.
   */
  function answerLinks(before: AppState, after: AppState): void {
    const answer = after.ui.linkAnswer === before.ui.linkAnswer ? null : after.ui.linkAnswer;
    const waited = linkOpen(before.ui.pendingOpen);
    if (waited !== null) {
      const stillWaits = linkOpen(after.ui.pendingOpen)?.requestID === waited.requestID;
      if (!stillWaits && answer?.requestID !== waited.requestID) ctx.link.sendOpenResult(waited.requestID, 'cancelled');
    }
    if (answer !== null) ctx.link.sendOpenResult(answer.requestID, answer.result);
  }

  /**
   * Asks the loader's history to match a move from the screen `before` showed to the one `after`
   * shows: a new entry for a move to a session in another worktree, from the list or from
   * another row; the current entry rewritten for anything else. Which row holds each session
   * comes from `after`'s list when it holds the session (`sameWorktree`).
   */
  function record(before: AppState, after: AppState): void {
    const route = after.ui.route;
    if (route.screen === 'session' && !sameWorktree(before, after)) ctx.entries.push(route);
    else ctx.entries.replace(route);
  }

  /**
   * How many subscribes are unanswered, superseded ones included until the client fails them.
   * Kept here and not in the store, since nothing renders it: `retrySubscribe` reads it.
   */
  let subscribesInFlight = 0;

  /**
   * The `seq` a replay's missed events run up to, while some have still to arrive, or null. The
   * list is the laptop's current one (`conn.current`) once the event with it has come: folded
   * in, or skipped as one this build cannot read.
   */
  let catchUpSeq: number | null = null;

  /** Whether the event numbered `seq` ends a replay's catch-up (`catchUpSeq`); it clears it when it does. */
  function catchesUp(seq: number): boolean {
    if (catchUpSeq === null || seq < catchUpSeq) return false;
    catchUpSeq = null;
    return true;
  }

  /**
   * Sends `sessions.subscribe`: with the stream and the last `seq` the client saw, so the
   * laptop can replay what the phone missed, or with `{}` when the client has not both.
   */
  function subscribe(): void {
    const { stream, lastSeq } = ctx.client;
    const params: SessionsSubscribeParams = stream !== null && lastSeq !== null ? { stream, sinceSeq: lastSeq } : {};
    subscribesInFlight++;
    ctx.client.request('sessions.subscribe', params).then(
      (result) => {
        subscribesInFlight--;
        subscribed(result);
      },
      (error: unknown) => {
        subscribesInFlight--;
        subscribeFailed(error);
      },
    );
  }

  /**
   * A subscribe reply. A snapshot replaces the list, and the route follows it; a replay leaves
   * the list as it is, because the events it replays follow and update it. The list is the
   * laptop's current one (`conn.current`) with a snapshot, and with a replay once the events it
   * replays have arrived: at once when it missed none, or with the event whose `seq` is the
   * reply's (`onEvent`). No event of this connection can come before its reply, so the client's
   * last `seq` is still the one the subscribe sent.
   */
  function subscribed(result: SessionsSubscribeResult): void {
    const lastSeq = ctx.client.lastSeq;
    const missed = result.replayed && (lastSeq === null || lastSeq < result.seq);
    catchUpSeq = missed ? result.seq : null;
    updateAndFollowRoute((s) => {
      const next = { ...s, conn: { ...s.conn, subscribed: true, error: null } };
      if (!result.replayed) return applySessions({ ...next, conn: { ...next.conn, current: true } }, applySnapshot(result));
      return missed ? next : withCurrentList(next);
    });
  }

  /**
   * A refused subscribe. It shows the laptop's message with "Try again", even after a
   * reconnect, since without a subscription the list is stale. A subscribe that a channel up
   * superseded is silent: `onChannelUp` sent its replacement.
   */
  function subscribeFailed(error: unknown): void {
    if (error instanceof AppError && error.code === 'superseded') return;
    const message = error instanceof Error ? error.message : String(error);
    setConn({ subscribed: false, error: message });
  }

  return {
    /**
     * One event from the client, folded into the state; a change of route it makes opens or
     * closes the transcript. The last event a replay owes makes the list current (`subscribed`).
     */
    onEvent(event: AppEvent): void {
      const caughtUp = catchesUp(event.seq);
      updateAndFollowRoute((s) => {
        const next = applyEvent(s, event);
        return caughtUp ? withCurrentList(next) : next;
      });
    },

    /**
     * An event the client took but cannot read (`onSkipped` in `client/client.ts`), such as one
     * whose name this build does not know. Nothing of it reaches the state, but when it is the
     * last event a replay owes, its coming makes the list current, as any other event's does.
     */
    onSkipped(seq: number): void {
      if (catchesUp(seq)) updateAndFollowRoute(withCurrentList);
    },

    /**
     * The channel came up. The client calls this inside its `onUp`, so the requests made here
     * go out first: `sessions.subscribe`, then the transcript's resume, which does not wait
     * for the subscribe reply. It clears a refused subscribe's error, so the loading screen
     * shows while the new subscribe is in flight, in place of the old message and "Try again".
     * The list it keeps is no longer current (`conn.current`) until the new subscribe answers.
     */
    onChannelUp(): void {
      catchUpSeq = null;
      setConn({ up: true, error: null, current: false });
      subscribe();
      self().resumeTranscriptOnUp();
    },

    /** The channel went down. The list stays on screen, and is no longer current (`conn.current`). */
    onChannelDown(): void {
      catchUpSeq = null;
      emptyRowWaits += 1;
      setConn({ up: false, current: false });
    },

    /**
     * "Try again" after a refused subscribe. It does nothing unless an error shows and no
     * subscribe is in flight, so a second tap sends nothing more and never a second subscribe
     * beside one a channel up sent. Nor does it while the channel is down: a subscribe sent then
     * could not go out before the next channel up, which sends its own. So the message stays,
     * under the loader's "Reconnecting…", until `onChannelUp` clears it.
     */
    retrySubscribe(): void {
      const { conn } = store.get();
      if (!conn.up || conn.error === null || subscribesInFlight > 0) return;
      setConn({ error: null });
      subscribe();
    },

    /**
     * Shows `ref`'s session and opens its transcript, clearing the menu, the sheet and any
     * pending open: the user chose where to go, so a fork or create still on its way no longer
     * takes them anywhere, and a link open still waiting is answered `cancelled`. A ref no row
     * lists does nothing: the laptop acts only on sessions its list shows. Nor does the session
     * the route shows already: a tap on it goes nowhere, so it keeps the transcript as it is,
     * leaves a pending open waiting, and is not a navigation (`navMark`).
     */
    openSession(ref: PhoneSessionRef): void {
      const s = store.get();
      if (sameRoute(s.ui.route, { screen: 'session', ref })) return;
      const found = findSession(s.sessions, ref);
      if (found === null) return;
      setUI((ui) => ({
        ...ui, route: { screen: 'session', ref }, lastRowID: found.row.id, menu: null, sheet: null, pendingOpen: null,
        nav: ui.nav + 1,
      }));
      self().openTranscript(ref);
      record(s, store.get());
      answerLinks(s, store.get());
    },

    /**
     * The back chevron. It asks the loader's history to go back and changes nothing itself: the
     * route message that answers sets the screen (`onRoute`), going back one entry, or to the
     * list when the entry before is not one of the app's. So the chevron and the browser's back
     * agree, and the browser's forward returns to the session the chevron left. On the sessions
     * list it does nothing.
     */
    back(): void {
      if (store.get().ui.route.screen === 'sessions') return;
      ctx.entries.back();
    },

    /**
     * The browser is on the history entry whose route string is `state` (null for the sessions
     * list): the frame started on it, the user went back or forward, or the loader answered the
     * chevron. It shows that screen as a tap would: it closes the menu and the sheet, clears any
     * pending open, and counts as the user's navigation (`navMark`), so a fork or create still in
     * flight never takes the user away afterwards. It asks for no entry for the move itself.
     * - A session a row lists shows, and its transcript opens.
     * - A session that the complete list does not hold, or a string that names no route, shows
     *   the list, and the entry is rewritten to match.
     * - A session the list may still bring, because it has not fully arrived, as at start, waits
     *   as a restore (`PendingOpen`) while the list shows.
     *
     * When the screen it names shows already, the screen stays, and the rest is as for any route
     * message: the menu and the sheet close, any pending open is cleared, and it counts as a
     * navigation. A link open it clears is answered `cancelled` (`answerLinks`).
     */
    onRoute(state: string | null): void {
      const s = store.get();
      const decoded = state === null ? SESSIONS_ROUTE : decodeRoute(state);
      let target: Route = decoded ?? SESSIONS_ROUTE;
      let rewrite = decoded === null;
      let rowID: string | null = null;
      let restore: PendingOpen | null = null;
      if (target.screen === 'session') {
        const found = findSession(s.sessions, target.ref);
        if (found !== null) {
          rowID = found.row.id;
        } else if (listComplete(s)) {
          target = SESSIONS_ROUTE;
          rewrite = true;
        } else {
          restore = { ref: target.ref, restore: true };
        }
      }
      if (sameRoute(s.ui.route, target)) {
        setUI((ui) => ({ ...ui, menu: null, sheet: null, pendingOpen: null, nav: ui.nav + 1 }));
      } else {
        const shown = restore === null ? target : SESSIONS_ROUTE;
        setUI((ui) => ({
          ...ui, route: shown, lastRowID: rowID ?? ui.lastRowID, menu: null, sheet: null, pendingOpen: restore, nav: ui.nav + 1,
        }));
        if (!sameRoute(s.ui.route, shown)) {
          if (shown.screen === 'session') self().openTranscript(shown.ref);
          else self().closeTranscript();
        }
      }
      if (rewrite) ctx.entries.replace(SESSIONS_ROUTE);
      answerLinks(s, store.get());
    },

    /**
     * The loader's open message: the user opened a link to worktree `worktree`, and to its tab
     * `terminal` when that is not null, which the loader sent as request `id`. It waits as a link
     * open (`LinkOpen`) until the list settles it, and settles at once when the list can already,
     * as `openPending` does. It takes the place of any open still waiting, and a link open it
     * replaces is answered `cancelled` (`answerLinks`). A link is the user's own move, as a tap
     * is, so it counts as a navigation (`navMark`): a fork or create still in flight never takes
     * the user away from it. An `id` the app has had already is dropped, so no request is
     * answered twice.
     */
    onOpen(id: number, worktree: string, terminal: string | null): void {
      if (linkIDs.has(id)) return;
      linkIDs.add(id);
      const open: LinkOpen = { worktreeID: worktree, terminalID: terminal, link: true, requestID: id };
      updateAndFollowRoute((s) => withPendingOpen({ ...s, ui: { ...s.ui, nav: s.ui.nav + 1 } }, open));
    },

    /**
     * The count of the user's navigations so far (`UIState.nav`). A fork or create takes it when
     * it sends its request, and passes it to `openPending` with the reply.
     */
    navMark(): number {
      return store.get().ui.nav;
    },

    /**
     * Waits to open `p` until the list shows it, and opens it at once when it does already
     * (`PendingOpen` in `state/store.ts`). It replaces any open still waiting. With `since`, a
     * mark from `navMark`, it does nothing when the user has navigated since that mark: they
     * chose where to go while the request that made `p` was in flight.
     */
    openPending(p: PendingOpen, since?: number): void {
      if (since !== undefined && since !== store.get().ui.nav) return;
      updateAndFollowRoute((s) => withPendingOpen(s, p));
    },

    /** Opens `sheet` over the screen, closing any menu. */
    openSheet(sheet: SheetState): void {
      setUI((ui) => ({ ...ui, sheet, menu: null }));
    },

    closeSheet(): void {
      setUI((ui) => (ui.sheet === null ? ui : { ...ui, sheet: null }));
    },

    /** Opens the header's `menu`, closing any sheet. */
    openMenu(menu: MenuState): void {
      setUI((ui) => ({ ...ui, menu, sheet: null }));
    },

    closeMenu(): void {
      setUI((ui) => (ui.menu === null ? ui : { ...ui, menu: null }));
    },

    /** Shows `text` as a new toast, even when it is the text showing. */
    toast(text: string): void {
      setUI((ui) => ({ ...ui, toast: nextToast(ui, text) }));
    },

    /** Takes toast `id` down. A newer toast stays. The Toast calls it when its time is up. */
    clearToast(id: number): void {
      setUI((ui) => (ui.toast?.id === id ? { ...ui, toast: null } : ui));
    },

    /** Sets "Show details", and has the open transcript follow it when it changed. */
    setShowDetails(on: boolean): void {
      if (store.get().ui.showDetails === on) return;
      setUI((ui) => ({ ...ui, showDetails: on }));
      self().onShowDetailsChanged();
    },

    /**
     * Marks row `rowID` as the one opened last, which the sessions list shows selected, or
     * marks none for null. `openSession` and a pending open that opens mark the row themselves.
     */
    setLastRow(rowID: string | null): void {
      setUI((ui) => (ui.lastRowID === rowID ? ui : { ...ui, lastRowID: rowID }));
    },

    /** Collapses group `groupID`, or expands it when it is collapsed. */
    toggleRepo(groupID: string): void {
      setUI((ui) => {
        const collapsed = emptyRecord<true>();
        for (const id of Object.keys(ui.collapsed)) if (id !== groupID) collapsed[id] = true;
        if (!Object.hasOwn(ui.collapsed, groupID)) collapsed[groupID] = true;
        return { ...ui, collapsed };
      });
    },

    /**
     * A tap on repo `repoID`'s filter chip. The chip flips at once: the phone holds the flipped
     * value for the repo (`withTap`) and sends it in `repo.setRemoteFilter`. The laptop's list
     * settles it (`state/remoteFilter.ts`); a failure flips it back and toasts the laptop's reason,
     * unless a newer tap on the chip followed. Once the laptop took the request, the value waits
     * `TAKEN_WAIT_MS` at most for the laptop's next `sessions.changed`, which may never come
     * (`tapExpired`). A repo the list does not show sends nothing. It resolves once the reply has
     * settled.
     *
     * A repo's requests go one at a time. The client posts them in the order they were made, even
     * across a drop, but the laptop runs each request on its own, so two in flight together can be
     * written in either order, and on, then off, could end on. So a tap's request goes at once
     * when none of the repo's is unanswered, and otherwise once the one before it has settled,
     * whether it succeeded or failed (`filterChains`). It carries the value of its own tap, so the
     * last tap's value is the last one written. Another repo's taps never wait on this one's. A tap
     * whose request waits is `queued`: until its own reply, a layout that agrees with it may be
     * from before the earlier write, so it settles nothing.
     *
     * One the client could not confirm after a drop fails as `not_confirmed`, and the chip flips
     * back; the laptop's next layout shows what it holds.
     */
    async toggleRemoteFilter(repoID: string): Promise<void> {
      const seq = ++filterTaps;
      const before = filterChains.get(repoID);
      const sent: { hidden: boolean | null } = { hidden: null };
      store.update((s) => {
        const shown = shownFilterOn(s.ui, s.sessions, repoID);
        if (shown === null) return s;
        sent.hidden = !shown;
        return { ...s, ui: withTap(s.ui, repoID, !shown, seq, before !== undefined) };
      });
      const hidden = sent.hidden;
      if (hidden === null) return;
      const post = () => ctx.client.request('repo.setRemoteFilter', { repoID, hidden });
      const reply = before === undefined ? post() : before.then(post);
      const settled = reply.then(() => {}, () => {});
      filterChains.set(repoID, settled);
      try {
        await reply;
        store.update((s) => {
          const ui = tapTaken(s.ui, s.sessions, repoID, seq);
          return ui === s.ui ? s : { ...s, ui };
        });
        runAfter(TAKEN_WAIT_MS, () => setUI((ui) => tapExpired(ui, repoID, seq)));
      } catch (error) {
        const text = errorText(error);
        setUI((ui) => tapFailed(ui, repoID, seq, text));
      } finally {
        // No later tap queued behind this one: the repo's chain is idle.
        if (filterChains.get(repoID) === settled) filterChains.delete(repoID);
      }
    },

    /** Asks the loader to open `url`, behind its own sheet. */
    openLink(url: string): void {
      ctx.link.openLink(url);
    },
  };
}

/**
 * Whether the list has fully arrived: a subscribe has answered, and every row the layout places
 * is here. A session it does not hold then is gone, not on its way.
 */
function listComplete(s: AppState): boolean {
  return s.conn.subscribed && isComplete(s.sessions);
}

/**
 * Whether `before` and `after` both show a session, and one row holds both: the same worktree,
 * or the same remote session's row. Both sessions are looked up in `after`'s list, the newer one,
 * and the session `before` showed in `before`'s own list when `after`'s does not hold it. So a
 * partial list that lacked the row `before` showed, whose row came back in `after`'s list, does
 * not count as a move to another row.
 */
function sameWorktree(before: AppState, after: AppState): boolean {
  const row = shownRowID(before.ui.route, after.sessions, before.sessions);
  return row !== null && row === shownRowID(after.ui.route, after.sessions);
}

/**
 * The ID of the row that lists the session `route` shows, in the first of `lists` that holds
 * it, or null on the sessions list or when none of them does.
 */
function shownRowID(route: Route, ...lists: SessionsData[]): string | null {
  if (route.screen === 'sessions') return null;
  for (const d of lists) {
    const found = findSession(d, route.ref);
    if (found !== null) return found.row.id;
  }
  return null;
}
