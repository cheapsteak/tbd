// Tests events.ts: each event reaches its slice, the route follows the list, pending opens
// open with their toast, a link open is settled with its answer, a new list clears the prompt
// refusals that answers turning back on outdate, and prompt.changed receipts reach the
// transcript through addReceipt.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import type { AppEvent, PhoneRow, PhoneSession, PhoneSessionRef, PromptChangedData, SessionsChangedData } from '../protocol/types.ts';
import {
  applyEvent, applyEventWith, applySessions, emptyRowWait, noSessionsText, withCurrentList, withEmptyRowWaited, withPendingOpen,
} from './events.ts';
import type { EventSlices } from './events.ts';
import { applyPromptChanged, cardKey, refuseAnswer } from './prompts.ts';
import { applySnapshot } from './sessionsData.ts';
import { initialState, SESSIONS_ROUTE } from './store.ts';
import type { AppState, LinkOpen, UIState } from './store.ts';
import { addReceipt, applyTranscriptEvent } from './transcript.ts';
import type { TranscriptState } from './transcript.ts';

const CAN = { available: true };

function session(ref: PhoneSessionRef): PhoneSession {
  return {
    ref, agent: 'claude', tabName: 'claude', status: { chip: 'idle', changedAt: 1 },
    capabilities: { transcript: CAN, send: CAN, answer: CAN, switchProfile: CAN, fork: CAN, model: CAN },
  };
}

function row(id: string, refs: PhoneSessionRef[], name = id): PhoneRow {
  return { id, kind: 'worktree', name, remote: false, statusChangedAt: 1, sessions: refs.map(session) };
}

const R: PhoneSessionRef = { kind: 'local', terminalID: 'T-R' };
const R2: PhoneSessionRef = { kind: 'local', terminalID: 'T-R2' };
const OTHER: PhoneSessionRef = { kind: 'local', terminalID: 'T-other' };
const WT = '8A1E503C-B1A3-59EE-9AFE-5DE564EE906B';

/** A state whose list holds `rows`, with `ui` laid over the initial UI. */
function stateWith(rows: PhoneRow[], ui: Partial<UIState> = {}): AppState {
  const s = initialState();
  const sessions = applySnapshot({
    stream: 's1', seq: 1, replayed: false, omittedRows: 0, more: false, rows,
    layout: [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: rows.map((r) => ({ id: r.id, depth: 0 })) }],
  });
  return { ...s, sessions, ui: { ...s.ui, ...ui } };
}

/**
 * A `sessions.changed`. With `placed`, it carries a layout whose one group places those rows,
 * as the daemon's does whenever it adds or removes a row. A row the layout does not place shows
 * nowhere, so nothing opens it.
 */
function changed(rows: PhoneRow[], removedRowIDs: string[] = [], placed?: string[]): AppEvent {
  const data: SessionsChangedData = { rows, removedRowIDs };
  if (placed !== undefined) data.layout = [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: placed.map((id) => ({ id, depth: 0 })) }];
  return { event: 'sessions.changed', seq: 2, data };
}

test('a session that leaves every row sends the route back to sessions', () => {
  const s0 = stateWith([row('W1', [OTHER]), row('W2', [R])], { route: { screen: 'session', ref: R } });
  const s1 = applyEvent(s0, changed([], ['W2'], ['W1']));
  assert.deepEqual(s1.ui.route, { screen: 'sessions' });
  assert.deepEqual(Object.keys(s1.sessions.rows), ['W1']);
});

test('a route that stands keeps the same object', () => {
  const route = { screen: 'session', ref: R } as const;
  const s0 = stateWith([row('W2', [R])], { route });
  const s1 = applyEvent(s0, changed([row('W2', [R], 'renamed')]));
  assert.equal(s1.ui.route, route);
  assert.equal(s1.ui, s0.ui);
});

test("leaving the session closes its menu and its sheets, but not New's", () => {
  const route = { screen: 'session', ref: R } as const;
  const s0 = stateWith([row('W2', [R])], { route, menu: { name: 'model' }, sheet: { name: 'switch-confirm', profileID: 'P1' } });
  const s1 = applyEvent(s0, changed([], ['W2'], []));
  assert.equal(s1.ui.menu, null);
  assert.equal(s1.ui.sheet, null);
  const sheet = { name: 'new', repoID: 'R1', repoName: 'acme' } as const;
  const s2 = applyEvent({ ...s0, ui: { ...s0.ui, sheet } }, changed([], ['W2'], []));
  assert.equal(s2.ui.sheet, sheet);
  // While the route stands, the menu and the sheet stay.
  const s3 = applyEvent(s0, changed([row('W2', [R], 'renamed')]));
  assert.deepEqual(s3.ui.menu, { name: 'model' });
  assert.deepEqual(s3.ui.sheet, { name: 'switch-confirm', profileID: 'P1' });
});

test("a session left waiting for its row closes its menu and its sheets, and keeps its route", () => {
  const route = { screen: 'session', ref: R } as const;
  const s0 = stateWith([row('W1', [OTHER]), row('W2', [R])], { route, menu: { name: 'account', askProfileID: null }, sheet: { name: 'fork' } });
  // A partial snapshot that places W2 but leaves its row for later.
  const partial = (rows: PhoneRow[]) => applySnapshot({
    stream: 's2', seq: 1, replayed: false, omittedRows: 0, more: true, rows,
    layout: [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: [{ id: 'W1', depth: 0 }, { id: 'W2', depth: 0 }] }],
  });
  const s1 = applySessions(s0, partial([row('W1', [OTHER])]));
  assert.equal(s1.ui.route, route);
  assert.equal(s1.ui.menu, null);
  assert.equal(s1.ui.sheet, null);
  // So does New, as a route to a session would close it.
  const sheet = { name: 'new', repoID: 'R1', repoName: 'acme' } as const;
  assert.equal(applySessions({ ...s0, ui: { ...s0.ui, menu: null, sheet } }, partial([row('W1', [OTHER])])).ui.sheet, null);
  // The row arrives: the session shows again, and nothing opens again with it.
  const s2 = applyEvent(s1, changed([row('W2', [R])]));
  assert.equal(s2.ui.route, route);
  assert.equal(s2.ui.menu, null);
  assert.equal(s2.ui.sheet, null);
  // A partial snapshot that holds the session's row leaves the menu and the sheet open.
  const s3 = applySessions(s0, partial([row('W2', [R])]));
  assert.equal(s3.ui, s0.ui);
  // And so does a change that keeps the session listed while other rows are still to come.
  const s4 = applyEvent(s3, changed([row('W2', [R], 'renamed')]));
  assert.equal(s4.ui, s0.ui);
  // While it waits with neither open, an update keeps the UI itself.
  assert.equal(applyEvent(s1, changed([row('W1', [OTHER], 'renamed')])).ui, s1.ui);
});

test('New stays open when the route goes back to the list, and closes when it goes to a session', () => {
  const sheet = { name: 'new', repoID: 'R1', repoName: 'acme' } as const;
  // The open session leaves the list while New is up: the list shows, and New stays over it.
  const s0 = stateWith([row('W1', [OTHER]), row('W2', [R])], { route: { screen: 'session', ref: R }, sheet });
  const s1 = applyEvent(s0, changed([], ['W2'], ['W1']));
  assert.equal(s1.ui.route, SESSIONS_ROUTE);
  assert.equal(s1.ui.sheet, sheet);
  // The worktree New created lists its session: it opens, and New closes.
  const s2 = applyEvent({ ...s1, ui: { ...s1.ui, pendingOpen: { worktreeID: WT, toast: 'Created {name}' } } }, changed([row(WT, [R2], 'fix-login')], [], ['W1', WT]));
  assert.deepEqual(s2.ui.route, { screen: 'session', ref: R2 });
  assert.equal(s2.ui.sheet, null);
  // So does a { ref } open, and one the list shows already.
  const s3 = applyEvent(stateWith([row('W1', [OTHER])], { sheet, pendingOpen: { ref: R } }), changed([row('W3', [R])], [], ['W1', 'W3']));
  assert.deepEqual(s3.ui.route, { screen: 'session', ref: R });
  assert.equal(s3.ui.sheet, null);
  const s4 = withPendingOpen(stateWith([row('W1', [R])], { sheet }), { ref: R });
  assert.deepEqual(s4.ui.route, { screen: 'session', ref: R });
  assert.equal(s4.ui.sheet, null);
});

test('a pending open becomes the route once its session appears', () => {
  const s0 = stateWith([row('W1', [OTHER])], { pendingOpen: { ref: R }, menu: { name: 'model' } });
  const s1 = applyEvent(s0, changed([row('W1', [OTHER])]));
  assert.deepEqual(s1.ui.pendingOpen, { ref: R });
  assert.equal(s1.ui.route, SESSIONS_ROUTE);
  const s2 = applyEvent(s1, changed([row('W3', [R])], [], ['W1', 'W3']));
  assert.deepEqual(s2.ui.route, { screen: 'session', ref: R });
  assert.equal(s2.ui.pendingOpen, null);
  assert.equal(s2.ui.lastRowID, 'W3');
  assert.equal(s2.ui.menu, null);
  // A { ref } open toasts nothing.
  assert.equal(s2.ui.toast, null);
});

test('a pending worktree open opens its first session and toasts its name', () => {
  const s0 = stateWith([row('W1', [OTHER])], { pendingOpen: { worktreeID: WT, toast: 'Created {name}' } });
  const s1 = applyEvent(s0, changed([row(WT, [], 'fix-login')], [], ['W1', WT]));
  assert.notEqual(s1.ui.pendingOpen, null, 'the row has no session yet');
  assert.equal(s1.ui.toast, null);
  const s2 = applyEvent(s1, changed([row(WT, [R2, R], 'fix-login')]));
  assert.deepEqual(s2.ui.route, { screen: 'session', ref: R2 });
  assert.equal(s2.ui.pendingOpen, null);
  assert.equal(s2.ui.lastRowID, WT);
  assert.deepEqual(s2.ui.toast, { id: 1, text: 'Created fix-login' });
});

test('the toast template takes the name as it is, and follows the toast showing', () => {
  const s0 = stateWith([], { pendingOpen: { worktreeID: WT, toast: '{name}: Created {name}' }, toast: { id: 7, text: 'older' } });
  const s1 = applyEvent(s0, changed([row(WT, [R], "fix-$&-$1-$$-$'")], [], [WT]));
  assert.deepEqual(s1.ui.toast, { id: 8, text: "fix-$&-$1-$$-$': Created fix-$&-$1-$$-$'" });
});

test('a pending worktree open with no toast template shows none', () => {
  const s0 = stateWith([], { pendingOpen: { worktreeID: WT, toast: null } });
  const s1 = applyEvent(s0, changed([row(WT, [R])], [], [WT]));
  assert.deepEqual(s1.ui.route, { screen: 'session', ref: R });
  assert.equal(s1.ui.toast, null);
});

test('a pending open for the session already shown keeps the route and clears the open', () => {
  const route = { screen: 'session', ref: R } as const;
  const s0 = stateWith([row('W2', [R])], { route, pendingOpen: { ref: R } });
  const s1 = applyEvent(s0, changed([row('W2', [R], 'renamed')]));
  assert.equal(s1.ui.route, route);
  assert.equal(s1.ui.pendingOpen, null);
});

test('a snapshot resolves the route and a pending open too', () => {
  const s0 = stateWith([row('W2', [R])], { route: { screen: 'session', ref: R }, pendingOpen: { ref: R2 } });
  const snapshot = (r: PhoneRow) => applySnapshot({
    stream: 's2', seq: 1, replayed: false, omittedRows: 0, more: false, rows: [r],
    layout: [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: [{ id: r.id, depth: 0 }] }],
  });
  const s1 = applySessions(s0, snapshot(row('W1', [OTHER])));
  assert.equal(s1.ui.route, SESSIONS_ROUTE);
  assert.deepEqual(s1.ui.pendingOpen, { ref: R2 });
  const s2 = applySessions(s1, snapshot(row('W4', [R2])));
  assert.deepEqual(s2.ui.route, { screen: 'session', ref: R2 });
  assert.equal(s2.ui.lastRowID, 'W4');
});

test('a pending open the list already shows opens at once, and one it does not waits', () => {
  const s0 = stateWith([row('W2', [R])]);
  const s1 = withPendingOpen(s0, { ref: R });
  assert.deepEqual(s1.ui.route, { screen: 'session', ref: R });
  assert.equal(s1.ui.pendingOpen, null);
  const s2 = withPendingOpen(s0, { ref: R2 });
  assert.equal(s2.ui.route, SESSIONS_ROUTE);
  assert.deepEqual(s2.ui.pendingOpen, { ref: R2 });
});

test('a restore opens as a { ref } open does, and a complete list without its session drops it', () => {
  const restore = { ref: R, restore: true } as const;
  const s0 = stateWith([row('W1', [OTHER])]);
  // A { ref } open waits for its session whatever the list holds; a restore waits only while the
  // list is incomplete.
  const waiting = applyEvent({ ...s0, ui: { ...s0.ui, pendingOpen: { ref: R } } }, changed([row('W1', [OTHER], 'renamed')]));
  assert.deepEqual(waiting.ui.pendingOpen, { ref: R });
  const dropped = applyEvent({ ...s0, ui: { ...s0.ui, pendingOpen: restore } }, changed([row('W1', [OTHER], 'renamed')]));
  assert.equal(dropped.ui.pendingOpen, null);
  assert.equal(dropped.ui.route, SESSIONS_ROUTE);
  // A row the layout places but that has not arrived may hold it.
  const partial = applyEvent({ ...s0, ui: { ...s0.ui, pendingOpen: restore } }, changed([], [], ['W1', 'W3']));
  assert.deepEqual(partial.ui.pendingOpen, restore);
  const opened = applyEvent(partial, changed([row('W3', [R])]));
  assert.deepEqual(opened.ui.route, { screen: 'session', ref: R });
  assert.equal(opened.ui.lastRowID, 'W3');
  assert.equal(opened.ui.pendingOpen, null);
  assert.equal(opened.ui.toast, null);
});

// A link open: settled by the laptop's list, with its answer in `linkAnswer`.

/** `stateWith`, after the first subscribe has answered, so the list is the laptop's. */
function subscribedWith(rows: PhoneRow[], ui: Partial<UIState> = {}): AppState {
  const s = stateWith(rows, ui);
  return { ...s, conn: { up: true, subscribed: true, error: null, current: true } };
}

function link(worktreeID: string, terminalID: string | null = null, requestID = 1): LinkOpen {
  return { worktreeID, terminalID, link: true, requestID };
}

test('a link open the list shows opens its session, marks its row, and answers opened', () => {
  const s0 = subscribedWith([row('W1', [OTHER]), row(WT, [R2, R], 'fix-login')], { menu: { name: 'model' } });
  const s1 = withPendingOpen(s0, link(WT, 'T-R', 3));
  assert.deepEqual(s1.ui.route, { screen: 'session', ref: R });
  assert.equal(s1.ui.lastRowID, WT);
  assert.equal(s1.ui.pendingOpen, null);
  assert.equal(s1.ui.menu, null);
  assert.deepEqual(s1.ui.linkAnswer, { requestID: 3, result: 'opened' });
  // A link open toasts nothing when it opens.
  assert.equal(s1.ui.toast, null);
  // It opens the first session when its tab is not in the row, whatever the IDs' case.
  const s2 = withPendingOpen(s0, link(WT.toLowerCase(), 't-unknown', 4));
  assert.deepEqual(s2.ui.route, { screen: 'session', ref: R2 });
  assert.deepEqual(s2.ui.linkAnswer, { requestID: 4, result: 'opened' });
});

test('a link to a row that lists no session waits for a later list, and when that still shows none it stays, toasts, and answers opened', () => {
  const s0 = subscribedWith([row('W1', [OTHER]), row(WT, [], 'fix-login')], { toast: { id: 4, text: 'older' } });
  const s1 = withPendingOpen(s0, link(WT, null, 2));
  // The row may be a worktree just made, whose first session is on its way.
  assert.deepEqual(s1.ui.pendingOpen, { ...link(WT, null, 2), seenEmpty: true });
  assert.equal(s1.ui.linkAnswer, null);
  assert.deepEqual(s1.ui.toast, { id: 4, text: 'older' });
  // A later list that still shows the row with no session settles it.
  const s2 = applyEvent(s1, changed([row('W1', [OTHER], 'renamed')]));
  assert.equal(s2.ui.route, SESSIONS_ROUTE);
  assert.equal(s2.ui.pendingOpen, null);
  assert.deepEqual(s2.ui.toast, { id: 5, text: 'fix-login has no sessions to open' });
  assert.deepEqual(s2.ui.linkAnswer, { requestID: 2, result: 'opened' });
  // A session that shows stays, and its menu with it.
  const route = { screen: 'session', ref: OTHER } as const;
  const waiting = withPendingOpen(subscribedWith([row('W1', [OTHER]), row(WT, [], 'fix-login')], { route, menu: { name: 'model' } }), link(WT));
  assert.equal(waiting.ui.toast, null);
  const s3 = applyEvent(waiting, changed([row(WT, [], 'fix-login')]));
  assert.equal(s3.ui.route, route);
  assert.deepEqual(s3.ui.menu, { name: 'model' });
  assert.equal(s3.ui.toast?.text, 'fix-login has no sessions to open');
  assert.equal(noSessionsText("fix-$&-$1"), "fix-$&-$1 has no sessions to open");
});

test('a link to a row with no session settles once its wait runs out, and only for the open that waits, on a current list', () => {
  const s0 = subscribedWith([row('W1', [OTHER]), row(WT, [], 'fix-login')]);
  const s1 = withPendingOpen(s0, link(WT, null, 2));
  assert.equal(emptyRowWait(s1), 2);
  // Nothing settles for another open, for the open before its row was seen empty, or on a list no longer current.
  assert.equal(withEmptyRowWaited(s1, 3), s1);
  const unseen = { ...s0, ui: { ...s0.ui, pendingOpen: link(WT, null, 2) } };
  assert.equal(emptyRowWait(unseen), null);
  assert.equal(withEmptyRowWaited(unseen, 2), unseen);
  const dropped = { ...s1, conn: { ...s1.conn, up: false, current: false } };
  assert.equal(emptyRowWait(dropped), null);
  assert.equal(withEmptyRowWaited(dropped, 2), dropped);
  assert.equal(withEmptyRowWaited(s0, 2), s0);
  const s2 = withEmptyRowWaited(s1, 2);
  assert.equal(s2.ui.route, SESSIONS_ROUTE);
  assert.equal(s2.ui.pendingOpen, null);
  assert.deepEqual(s2.ui.toast, { id: 1, text: 'fix-login has no sessions to open' });
  assert.deepEqual(s2.ui.linkAnswer, { requestID: 2, result: 'opened' });
  assert.equal(emptyRowWait(s2), null);
  // A session that came first opens when the wait runs out too.
  const s3 = withEmptyRowWaited({ ...s1, sessions: applySnapshot({
    stream: 's1', seq: 3, replayed: false, omittedRows: 0, more: false, rows: [row(WT, [R], 'fix-login')],
    layout: [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: [{ id: WT, depth: 0 }] }],
  }) }, 2);
  assert.deepEqual(s3.ui.route, { screen: 'session', ref: R });
  assert.deepEqual(s3.ui.linkAnswer, { requestID: 2, result: 'opened' });
});

test('a row a list kept from before a drop shows with no session is not seen empty until the list is current', () => {
  const kept = subscribedWith([row('W1', [OTHER]), row(WT, [], 'fix-login')]);
  const stale = { ...kept, conn: { ...kept.conn, up: false, current: false } };
  const s1 = withPendingOpen(stale, link(WT, null, 5));
  assert.deepEqual(s1.ui.pendingOpen, link(WT, null, 5));
  assert.equal(emptyRowWait(s1), null);
  // An event the replay brings that still shows it empty does not settle it either.
  const s2 = applyEvent(s1, changed([row('W1', [OTHER], 'renamed')]));
  assert.deepEqual(s2.ui.pendingOpen, link(WT, null, 5));
  assert.equal(s2.ui.toast, null);
  const s3 = withCurrentList(s2);
  assert.deepEqual(s3.ui.pendingOpen, { ...link(WT, null, 5), seenEmpty: true });
  assert.equal(emptyRowWait(s3), 5);
});

test('a link to a row whose first session has not come yet opens that session when it comes, with no toast', () => {
  const s0 = subscribedWith([row('W1', [OTHER]), row(WT, [], 'fix-login')]);
  const s1 = withPendingOpen(s0, link(WT, null, 3));
  const s2 = applyEvent(s1, changed([row(WT, [R], 'fix-login')]));
  assert.deepEqual(s2.ui.route, { screen: 'session', ref: R });
  assert.equal(s2.ui.lastRowID, WT);
  assert.equal(s2.ui.pendingOpen, null);
  assert.equal(s2.ui.toast, null);
  assert.deepEqual(s2.ui.linkAnswer, { requestID: 3, result: 'opened' });
});

test('a row that first shows with no session in an event waits for the next list: marking the list current is not one', () => {
  // A list kept across a drop, without WT: the link waits for the new connection's list.
  const kept = subscribedWith([row('W1', [OTHER])]);
  const stale = { ...kept, conn: { ...kept.conn, current: false } };
  const s1 = withPendingOpen(stale, link(WT, null, 4));
  // The replay's last event brings WT's row, made while the phone was away, before its session.
  const s2 = withCurrentList(applyEvent(s1, changed([row(WT, [], 'fix-login')], [], ['W1', WT])));
  assert.equal(s2.conn.current, true);
  assert.deepEqual(s2.ui.pendingOpen, { ...link(WT, null, 4), seenEmpty: true });
  assert.equal(s2.ui.linkAnswer, null);
  assert.equal(s2.ui.toast, null);
  const s3 = applyEvent(s2, changed([row(WT, [R], 'fix-login')]));
  assert.deepEqual(s3.ui.route, { screen: 'session', ref: R });
  assert.deepEqual(s3.ui.linkAnswer, { requestID: 4, result: 'opened' });
});

test('a link open waits for the first subscribe: the empty list the app starts with settles nothing', () => {
  const s0 = withPendingOpen(initialState(), link(WT, null, 5));
  assert.deepEqual(s0.ui.pendingOpen, link(WT, null, 5));
  assert.equal(s0.ui.linkAnswer, null);
  const snapshot = (rows: PhoneRow[]) => applySnapshot({
    stream: 's1', seq: 1, replayed: false, omittedRows: 0, more: false, rows,
    layout: [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: rows.map((r) => ({ id: r.id, depth: 0 })) }],
  });
  // As `subscribed` in actions/shell.ts does: the subscribe has answered when its list arrives.
  const answered = { ...s0, conn: { up: true, subscribed: true, error: null, current: true } };
  const s1 = applySessions(answered, snapshot([row(WT, [R])]));
  assert.deepEqual(s1.ui.route, { screen: 'session', ref: R });
  assert.deepEqual(s1.ui.linkAnswer, { requestID: 5, result: 'opened' });
  const s2 = applySessions(answered, snapshot([row('W1', [OTHER])]));
  assert.equal(s2.ui.route, SESSIONS_ROUTE);
  assert.equal(s2.ui.pendingOpen, null);
  assert.deepEqual(s2.ui.linkAnswer, { requestID: 5, result: 'missing' });
});

test('a link open waits through a paged list, and opens its row when it arrives on a later page', () => {
  const s0 = subscribedWith([row('W1', [OTHER])]);
  // A snapshot with `more` set: W2 and WT follow as sessions.changed.
  const partial = applySessions(s0, applySnapshot({
    stream: 's2', seq: 1, replayed: false, omittedRows: 0, more: true, rows: [row('W1', [OTHER])],
    layout: [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: [{ id: 'W1', depth: 0 }, { id: 'W2', depth: 0 }, { id: WT, depth: 0 }] }],
  }));
  const s1 = withPendingOpen(partial, link(WT, 'T-R', 6));
  assert.deepEqual(s1.ui.pendingOpen, link(WT, 'T-R', 6));
  assert.equal(s1.ui.linkAnswer, null);
  const s2 = applyEvent(s1, changed([row('W2', [R2])]));
  assert.deepEqual(s2.ui.pendingOpen, link(WT, 'T-R', 6), 'a row is still on its way');
  assert.equal(s2.ui.linkAnswer, null);
  const s3 = applyEvent(s2, changed([row(WT, [OTHER, R])]));
  assert.deepEqual(s3.ui.route, { screen: 'session', ref: R });
  assert.deepEqual(s3.ui.linkAnswer, { requestID: 6, result: 'opened' });
  // The same pages without the row: missing once the last one arrives, and not before.
  const s4 = applyEvent(s2, changed([], [], ['W1', 'W2']));
  assert.equal(s4.ui.pendingOpen, null);
  assert.deepEqual(s4.ui.linkAnswer, { requestID: 6, result: 'missing' });
});

test('a link open the complete list does not show answers missing and leaves the screen as it is', () => {
  const route = { screen: 'session', ref: OTHER } as const;
  const s0 = subscribedWith([row('W1', [OTHER])], { route, menu: { name: 'model' } });
  const s1 = withPendingOpen(s0, link(WT, null, 7));
  assert.equal(s1.ui.route, route);
  assert.deepEqual(s1.ui.menu, { name: 'model' });
  assert.equal(s1.ui.pendingOpen, null);
  assert.equal(s1.ui.toast, null);
  assert.deepEqual(s1.ui.linkAnswer, { requestID: 7, result: 'missing' });
  // Each answer is a new object, so the same answer twice is told twice.
  const s2 = withPendingOpen(s1, link(WT, null, 8));
  assert.deepEqual(s2.ui.linkAnswer, { requestID: 8, result: 'missing' });
  assert.notEqual(s2.ui.linkAnswer, s1.ui.linkAnswer);
});

test('a list kept from before a drop settles no missing until it is marked current', () => {
  // Subscribed, then the channel dropped: the list stays, and is no longer current.
  const kept = subscribedWith([row('W1', [OTHER])]);
  const stale = { ...kept, conn: { ...kept.conn, up: false, current: false } };
  const s1 = withPendingOpen(stale, link(WT, null, 10));
  assert.deepEqual(s1.ui.pendingOpen, link(WT, null, 10));
  assert.equal(s1.ui.linkAnswer, null);
  // An event that leaves the list complete without the row settles nothing while it is stale.
  const s2 = applyEvent(s1, changed([row('W1', [OTHER], 'renamed')]));
  assert.deepEqual(s2.ui.pendingOpen, link(WT, null, 10));
  // Once current, the same list answers missing.
  const s3 = withCurrentList(s2);
  assert.equal(s3.conn.current, true);
  assert.equal(s3.ui.pendingOpen, null);
  assert.deepEqual(s3.ui.linkAnswer, { requestID: 10, result: 'missing' });
  // A list already current is left as it is, and so is the UI with no link open.
  assert.equal(withCurrentList(s3), s3);
  const s4 = withCurrentList(stale);
  assert.equal(s4.ui, stale.ui);
  assert.equal(s4.conn.current, true);
});

test('a link open for the session that shows keeps the route and answers opened', () => {
  const route = { screen: 'session', ref: R } as const;
  const s0 = subscribedWith([row(WT, [R2, R])], { route, menu: { name: 'model' } });
  const s1 = withPendingOpen(s0, link(WT, 'T-R', 9));
  assert.equal(s1.ui.route, route);
  assert.deepEqual(s1.ui.menu, { name: 'model' });
  assert.equal(s1.ui.pendingOpen, null);
  assert.deepEqual(s1.ui.linkAnswer, { requestID: 9, result: 'opened' });
});

test("a new list clears a prompt card's refusal once its session's answers turn back on", () => {
  const off = { available: false, reason: 'Answering prompts is turned off on the laptop.' };
  const withAnswer = (answer: typeof off | typeof CAN): PhoneRow => {
    const r = row('W1', [R]);
    return { ...r, sessions: r.sessions.map((x) => ({ ...x, capabilities: { ...x.capabilities, answer } })) };
  };
  const s0 = stateWith([withAnswer(off)], { route: { screen: 'session', ref: R } });
  const opened = applyPromptChanged(s0.prompts, { session: R, prompts: [{ id: 'p1', kind: 'permission', toolName: 'Bash', targetTruncated: false, allowAlways: false }] }, null).prompts;
  const refused = { ...s0, prompts: refuseAnswer(opened, R, 'p1', 'Answering prompts is turned off.') };
  const refusal = (s: AppState) => s.prompts.cards[cardKey(R, 'p1')]!.refusal;
  // A list that leaves answering off keeps the refusal.
  assert.equal(refusal(applyEvent(refused, changed([withAnswer(off)]))), 'Answering prompts is turned off.');
  // `sessions.changed`, and a snapshot, each clear it once answering is back on.
  assert.equal(refusal(applyEvent(refused, changed([withAnswer(CAN)]))), null);
  const snapshot = applySnapshot({
    stream: 's2', seq: 1, replayed: false, omittedRows: 0, more: false, rows: [withAnswer(CAN)],
    layout: [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: [{ id: 'W1', depth: 0 }] }],
  });
  assert.equal(refusal(applySessions(refused, snapshot)), null);
});

/** Slices that record their calls and return a new transcript slice, so a change shows. */
function recording(receipts: ReadonlyArray<{ id: string; text: string }>) {
  const calls: unknown[][] = [];
  const slices: EventSlices = {
    applyTranscriptEvent: (s, e) => { calls.push(['applyTranscriptEvent', e.event]); return { ...s }; },
    applyPromptChanged: (s, d) => { calls.push(['applyPromptChanged', d]); return { prompts: { ...s }, receipts }; },
    addReceipt: (s, ref, id, text) => {
      calls.push(['addReceipt', ref, id, text]);
      return { ...s, receipts: [...((s as TranscriptState & { receipts?: string[] }).receipts ?? []), text] } as TranscriptState;
    },
  };
  return { calls, slices };
}

const PROMPT_DATA: PromptChangedData = { session: R, prompts: [], resolved: [{ promptID: 'p1', answeredBy: 'laptop' }] };

test('prompt.changed receipts reach the transcript through addReceipt', () => {
  const { calls, slices } = recording([{ id: 'p1', text: 'Answered on the laptop' }]);
  const s0 = initialState();
  const s1 = applyEventWith(s0, { event: 'prompt.changed', seq: 3, data: PROMPT_DATA }, slices);
  assert.deepEqual(calls, [['applyPromptChanged', PROMPT_DATA], ['addReceipt', R, 'p1', 'Answered on the laptop']]);
  assert.notEqual(s1.prompts, s0.prompts);
  assert.deepEqual((s1.transcript as TranscriptState & { receipts?: string[] }).receipts, ['Answered on the laptop']);
});

test('several receipts reach addReceipt in order', () => {
  const { calls, slices } = recording([{ id: 'p1', text: 'one' }, { id: 'p2', text: 'two' }]);
  const s1 = applyEventWith(initialState(), { event: 'prompt.changed', seq: 3, data: PROMPT_DATA }, slices);
  assert.deepEqual(calls.slice(1), [['addReceipt', R, 'p1', 'one'], ['addReceipt', R, 'p2', 'two']]);
  assert.deepEqual((s1.transcript as TranscriptState & { receipts?: string[] }).receipts, ['one', 'two']);
});

test('transcript events reach the transcript slice', () => {
  const page = { items: [], reachedStart: true, omittedItems: 0 };
  const events: AppEvent[] = [
    { event: 'transcript.append', seq: 4, data: { session: R, items: [] } },
    { event: 'transcript.update', seq: 5, data: { session: R, items: [] } },
    { event: 'transcript.reset', seq: 6, data: { session: R, reason: 'rollover', page } },
  ];
  for (const e of events) {
    const { calls, slices } = recording([]);
    const s0 = initialState();
    const s1 = applyEventWith(s0, e, slices);
    assert.deepEqual(calls, [['applyTranscriptEvent', e.event]]);
    assert.notEqual(s1.transcript, s0.transcript);
    assert.equal(s1.sessions, s0.sessions);
    assert.equal(s1.ui, s0.ui);
  }
});

test('an event no slice changes returns the state itself', () => {
  // Slices that change nothing, so the test holds whatever parts 6c and 6d make of the real ones.
  const unchanged: EventSlices = {
    applyTranscriptEvent: (s) => s,
    applyPromptChanged: (s) => ({ prompts: s, receipts: [] }),
    addReceipt: (s) => s,
  };
  const s0 = initialState();
  assert.equal(applyEventWith(s0, { event: 'transcript.append', seq: 4, data: { session: R, items: [] } }, unchanged), s0);
  assert.equal(applyEventWith(s0, { event: 'prompt.changed', seq: 5, data: PROMPT_DATA }, unchanged), s0);
});

test('applyEvent uses the real slices', () => {
  // The real slices are the modules' own functions, whatever parts 6c and 6d make of them.
  const s0 = initialState();
  const e: AppEvent = { event: 'prompt.changed', seq: 5, data: PROMPT_DATA };
  const real = applyEventWith(s0, e, { applyTranscriptEvent, applyPromptChanged, addReceipt });
  assert.deepEqual(applyEvent(s0, e), real);
});
