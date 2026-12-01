// Tests route.ts: finding a session in the list, sending a session route back to the list
// when its session leaves every row of a complete list, and pending opens that wait for the
// list to show them, a link open's included, which matches IDs whatever their case.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import type { PhoneGroupLayout, PhoneRow, PhoneSession, PhoneSessionRef } from '../protocol/types.ts';
import { findSession, linkOpen, linkRow, pendingOpenTarget, resolvePendingOpen, resolveRoute, restoreRef, sameRoute } from './route.ts';
import { applySessionsChanged, applySnapshot } from './sessionsData.ts';
import { SESSIONS_ROUTE } from './store.ts';
import type { LinkOpen, Route, SessionsData } from './store.ts';

const CAN = { available: true };

function session(ref: PhoneSessionRef): PhoneSession {
  return {
    ref, agent: ref.kind === 'remote' ? 'remote' : 'claude', tabName: 'claude', status: { chip: 'idle', changedAt: 1 },
    capabilities: { transcript: CAN, send: CAN, answer: CAN, switchProfile: CAN, fork: CAN, model: CAN },
  };
}

function row(id: string, refs: PhoneSessionRef[], name = id): PhoneRow {
  return { id, kind: 'worktree', name, remote: false, statusChangedAt: 1, sessions: refs.map(session) };
}

function list(rows: PhoneRow[], layout: PhoneGroupLayout[] = [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: rows.map((r) => ({ id: r.id, depth: 0 })) }]): SessionsData {
  return applySnapshot({ stream: 's1', seq: 1, replayed: false, layout, rows, omittedRows: 0, more: false });
}

const R: PhoneSessionRef = { kind: 'local', terminalID: 'T-R' };
const R2: PhoneSessionRef = { kind: 'local', terminalID: 'T-R2' };
const OTHER: PhoneSessionRef = { kind: 'local', terminalID: 'T-other' };
const REMOTE: PhoneSessionRef = { kind: 'remote', provider: 'acme-cloud', sessionID: 'rs-1' };
const WT = '8A1E503C-B1A3-59EE-9AFE-5DE564EE906B';

const without = list([row('W1', [OTHER])]);
const withR = list([row('W1', [OTHER]), row('W2', [R2, R])]);

test('findSession finds the row and the session for a ref', () => {
  const found = findSession(withR, { kind: 'local', terminalID: 'T-R' });
  assert.equal(found?.row.id, 'W2');
  assert.equal(found?.session, withR.rows.W2!.sessions[1]);
  assert.equal(findSession(without, R), null);
});

test('findSession compares every field of a ref', () => {
  const d = list([row('remote:acme-cloud/rs-1', [REMOTE])]);
  assert.equal(findSession(d, { kind: 'remote', provider: 'acme-cloud', sessionID: 'rs-1' })?.row.id, 'remote:acme-cloud/rs-1');
  assert.equal(findSession(d, { kind: 'remote', provider: 'acme-batch', sessionID: 'rs-1' }), null);
  assert.equal(findSession(d, { kind: 'local', terminalID: 'rs-1' }), null);
});

test('a session that leaves every row sends the route back to sessions', () => {
  const route: Route = { screen: 'session', ref: R };
  assert.equal(resolveRoute(route, withR), route);
  const gone = applySessionsChanged(withR, { rows: [row('W2', [R2])], removedRowIDs: [] });
  assert.deepEqual(resolveRoute(route, gone), { screen: 'sessions' });
  // The daemon sends a layout with every removal; this one places W1 alone.
  const rowGone = applySessionsChanged(withR, { rows: [], removedRowIDs: ['W2'], layout: without.layout });
  assert.equal(resolveRoute(route, rowGone), SESSIONS_ROUTE);
});

test('a route that stands is returned as the same object', () => {
  const route: Route = { screen: 'session', ref: R };
  assert.equal(resolveRoute(route, withR), route);
  assert.equal(resolveRoute(SESSIONS_ROUTE, without), SESSIONS_ROUTE);
  // A session that moved to another row still stands.
  const moved = applySessionsChanged(withR, { rows: [row('W1', [OTHER, R]), row('W2', [R2])], removedRowIDs: [] });
  assert.equal(resolveRoute(route, moved), route);
});

test('a layout placement whose row has not arrived is passed over', () => {
  const layout: PhoneGroupLayout[] = [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: [{ id: 'W1', depth: 0 }, { id: 'W9', depth: 0 }] }];
  const d = list([row('W1', [OTHER])], layout);
  assert.equal(findSession(d, R), null);
  assert.equal(findSession(d, OTHER)?.row.id, 'W1');
  assert.equal(resolvePendingOpen({ worktreeID: 'W9', toast: null }, d), null);
});

test('a row the layout does not place lists no session', () => {
  // The daemon drops trailing groups from a layout too large for a frame, but still sends
  // their rows (`PhoneSnapshotBuilder.build`). Such a row shows nowhere in the list.
  const placedW1: PhoneGroupLayout[] = [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: [{ id: 'W1', depth: 0 }] }];
  const d = list([row('W1', [OTHER]), row('W2', [R2, R]), row(WT, [R2])], placedW1);
  assert.equal(findSession(d, R), null);
  assert.equal(findSession(d, R2), null);
  // A placed row is found as before, in whichever group places it.
  assert.equal(findSession(d, OTHER)?.row, d.rows.W1);
  const twoGroups: PhoneGroupLayout[] = [...placedW1, { id: 'scratch', kind: 'scratch', name: 'Scratch', rows: [{ id: 'W2', depth: 1 }] }];
  const both = list([row('W1', [OTHER]), row('W2', [R2, R])], twoGroups);
  assert.equal(findSession(both, R)?.session, both.rows.W2!.sessions[1]);
});

test('a route on a session in a row the layout does not place goes back to the list once it is complete', () => {
  const route: Route = { screen: 'session', ref: R };
  const placedW1: PhoneGroupLayout[] = [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: [{ id: 'W1', depth: 0 }] }];
  assert.equal(resolveRoute(route, list([row('W1', [OTHER]), row('W2', [R])], placedW1)), SESSIONS_ROUTE);
  // While a placed row has not arrived, the route stands, as for any partial list.
  const waiting: PhoneGroupLayout[] = [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: [{ id: 'W1', depth: 0 }, { id: 'W9', depth: 0 }] }];
  assert.equal(resolveRoute(route, list([row('W1', [OTHER]), row('W2', [R])], waiting)), route);
});

test('a pending open never opens a session in a row the layout does not place', () => {
  const placedW1: PhoneGroupLayout[] = [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: [{ id: 'W1', depth: 0 }] }];
  const d = list([row('W1', [OTHER]), row(WT, [R2, R])], placedW1);
  assert.equal(resolvePendingOpen({ ref: R }, d), null);
  assert.equal(resolvePendingOpen({ worktreeID: WT, toast: null }, d), null);
  // Once the layout places the row, both open.
  const placed = applySessionsChanged(d, {
    rows: [], removedRowIDs: [], layout: [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: [{ id: 'W1', depth: 0 }, { id: WT, depth: 0 }] }],
  });
  assert.deepEqual(resolvePendingOpen({ ref: R }, placed), { screen: 'session', ref: R });
  assert.deepEqual(resolvePendingOpen({ worktreeID: WT, toast: null }, placed), { screen: 'session', ref: R2 });
});

test('a session route stands while a row the layout places has not arrived', () => {
  const layout: PhoneGroupLayout[] = [{
    id: 'repo:R1', kind: 'repo', name: 'acme', rows: [{ id: 'W1', depth: 0 }, { id: 'W2', depth: 0 }, { id: 'W3', depth: 0 }],
  }];
  const route: Route = { screen: 'session', ref: R };
  // A snapshot with `more` set: W2 and W3 follow as sessions.changed.
  const partial = applySnapshot({ stream: 's1', seq: 1, replayed: false, layout, rows: [row('W1', [OTHER])], omittedRows: 0, more: true });
  assert.equal(resolveRoute(route, partial), route);
  // A row that arrives without the session, with another still to come, keeps the route.
  const half = applySessionsChanged(partial, { rows: [row('W3', [R2])], removedRowIDs: [] });
  assert.equal(resolveRoute(route, half), route);
  // The missing row arrives holding the session: the route stands.
  const found = applySessionsChanged(half, { rows: [row('W2', [R])], removedRowIDs: [] });
  assert.equal(resolveRoute(route, found), route);
  // The list completes without the session: back to the list.
  const complete = applySessionsChanged(half, { rows: [row('W2', [])], removedRowIDs: [] });
  assert.equal(resolveRoute(route, complete), SESSIONS_ROUTE);
});

test('a pending open becomes the route once its session appears', () => {
  assert.equal(resolvePendingOpen({ ref: R }, without), null);
  assert.deepEqual(resolvePendingOpen({ ref: R }, withR), { screen: 'session', ref: R });
});

test('a pending worktree open waits for the row with that ID and opens its first session', () => {
  const p = { worktreeID: WT, toast: 'Created {name}' };
  assert.equal(resolvePendingOpen(p, without), null);
  // The row can arrive before its first session. The daemon sends a layout with every row it adds.
  const layout: PhoneGroupLayout[] = [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: [{ id: 'W1', depth: 0 }, { id: WT, depth: 0 }] }];
  const empty = applySessionsChanged(without, { rows: [row(WT, [])], removedRowIDs: [], layout });
  assert.equal(resolvePendingOpen(p, empty), null);
  const ready = applySessionsChanged(empty, { rows: [row(WT, [R2, R])], removedRowIDs: [] });
  assert.deepEqual(resolvePendingOpen(p, ready), { screen: 'session', ref: R2 });
  // A session in another row is not the worktree's.
  assert.equal(resolvePendingOpen({ worktreeID: 'W1', toast: null }, list([row('W2', [R])])), null);
});

test('pendingOpenTarget gives the route resolvePendingOpen gives, with the row that lists it', () => {
  assert.equal(pendingOpenTarget({ ref: R }, without), null);
  const byRef = pendingOpenTarget({ ref: R }, withR);
  assert.deepEqual(byRef?.route, { screen: 'session', ref: R });
  assert.equal(byRef?.row, withR.rows.W2);
  const d = list([row(WT, [R2, R], 'fix-login')]);
  const byWorktree = pendingOpenTarget({ worktreeID: WT, toast: null }, d);
  assert.deepEqual(byWorktree?.route, resolvePendingOpen({ worktreeID: WT, toast: null }, d));
  assert.equal(byWorktree?.row, d.rows[WT]);
  assert.equal(pendingOpenTarget({ worktreeID: WT, toast: null }, list([row(WT, [])])), null);
});

test('a pending worktree open never reads an inherited member as a row', () => {
  for (const worktreeID of ['constructor', '__proto__', 'toString']) {
    assert.equal(resolvePendingOpen({ worktreeID, toast: null }, withR), null, worktreeID);
  }
});

test('sameRoute compares screens and sessions', () => {
  assert.equal(sameRoute(SESSIONS_ROUTE, { screen: 'sessions' }), true);
  assert.equal(sameRoute({ screen: 'session', ref: R }, { screen: 'session', ref: { kind: 'local', terminalID: 'T-R' } }), true);
  assert.equal(sameRoute({ screen: 'session', ref: R }, { screen: 'session', ref: R2 }), false);
  assert.equal(sameRoute({ screen: 'session', ref: R }, SESSIONS_ROUTE), false);
  assert.equal(sameRoute(SESSIONS_ROUTE, { screen: 'session', ref: R }), false);
});

test('restoreRef names the session a restore waits for, and nothing for any other open', () => {
  assert.deepEqual(restoreRef({ ref: R, restore: true }), R);
  assert.equal(restoreRef({ ref: R }), null);
  assert.equal(restoreRef({ worktreeID: 'W1', toast: null }), null);
  assert.equal(restoreRef(null), null);
});

// A link open: the worktree a link names, and its tab when the link names one.

/** A link open for `worktreeID`, and for tab `terminalID` when it is not null. */
function link(worktreeID: string, terminalID: string | null = null, requestID = 1): LinkOpen {
  return { worktreeID, terminalID, link: true, requestID };
}

test("a link open opens the tab it names when the worktree's row lists it", () => {
  const d = list([row('W1', [OTHER]), row(WT, [R2, R])]);
  const target = pendingOpenTarget(link(WT, 'T-R'), d);
  assert.deepEqual(target?.route, { screen: 'session', ref: R });
  assert.equal(target?.row, d.rows[WT]);
  assert.deepEqual(resolvePendingOpen(link(WT, 'T-R2'), d), { screen: 'session', ref: R2 });
});

test("a link open with no tab, or a tab the row does not list, opens the row's first session", () => {
  const d = list([row('W1', [OTHER]), row(WT, [R2, R])]);
  assert.deepEqual(resolvePendingOpen(link(WT), d), { screen: 'session', ref: R2 });
  assert.deepEqual(resolvePendingOpen(link(WT, 'T-unknown'), d), { screen: 'session', ref: R2 });
  // A tab of another worktree is not this one's.
  assert.deepEqual(resolvePendingOpen(link(WT, 'T-other'), d), { screen: 'session', ref: R2 });
  // Only a local session has a tab ID: a remote session's ID never matches one.
  const mixed = list([{ ...row(WT, [R2]), sessions: [row(WT, [R2]).sessions[0]!, row(WT, [REMOTE]).sessions[0]!] }]);
  assert.deepEqual(resolvePendingOpen(link(WT, 'rs-1'), mixed), { screen: 'session', ref: R2 });
});

test('a link open matches the worktree and the tab whatever the case of their letters', () => {
  const upperTab: PhoneSessionRef = { kind: 'local', terminalID: '5D0C9B3E-6F1A-4C2B-9E8D-7A6B5C4D3E2F' };
  const d = list([row('W1', [OTHER]), row(WT, [R2, upperTab])]);
  // A link as the Mac writes it, and one pasted in lower case.
  assert.deepEqual(resolvePendingOpen(link(WT, upperTab.terminalID), d), { screen: 'session', ref: upperTab });
  const lower = resolvePendingOpen(link(WT.toLowerCase(), upperTab.terminalID.toLowerCase()), d);
  assert.deepEqual(lower, { screen: 'session', ref: upperTab }, 'the route carries the ref as the laptop listed it');
  assert.deepEqual(resolvePendingOpen(link(WT.toLowerCase()), d), { screen: 'session', ref: R2 });
  assert.equal(linkRow(d, WT.toLowerCase()), d.rows[WT]);
  // The other way round: a row listed in lower case.
  const lowerTab: PhoneSessionRef = { kind: 'local', terminalID: upperTab.terminalID.toLowerCase() };
  const lowerRows = list([row(WT.toLowerCase(), [R2, lowerTab])]);
  const target = pendingOpenTarget(link(WT, upperTab.terminalID), lowerRows);
  assert.deepEqual(target?.route, { screen: 'session', ref: lowerTab });
  assert.equal(target?.row, lowerRows.rows[WT.toLowerCase()]);
  // Only letters fold: an ID that differs in anything else is another worktree.
  assert.equal(linkRow(d, WT.replace('-', '_')), null);
  assert.equal(linkRow(d, `${WT}0`), null);
});

test("a link open waits for the worktree's row to be placed and to arrive, and finds no session in a row with none", () => {
  const layout: PhoneGroupLayout[] = [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: [{ id: 'W1', depth: 0 }, { id: WT, depth: 0 }] }];
  // Placed, not yet arrived.
  const partial = list([row('W1', [OTHER])], layout);
  assert.equal(linkRow(partial, WT), null);
  assert.equal(pendingOpenTarget(link(WT), partial), null);
  // Arrived, not placed.
  const unplaced = list([row('W1', [OTHER]), row(WT, [R])], [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: [{ id: 'W1', depth: 0 }] }]);
  assert.equal(linkRow(unplaced, WT), null);
  assert.equal(pendingOpenTarget(link(WT), unplaced), null);
  // A row with only shell tabs lists no session: the row is found, and there is nothing to open.
  const shellOnly = list([row('W1', [OTHER]), row(WT, [])], layout);
  assert.equal(linkRow(shellOnly, WT), shellOnly.rows[WT]);
  assert.equal(pendingOpenTarget(link(WT), shellOnly), null);
});

test("a link open never names a remote session's row or an inherited member", () => {
  const remote: PhoneRow = { ...row('remote:acme-cloud/rs-1', [REMOTE]), kind: 'remoteSession', remote: true };
  const d = list([row('W1', [OTHER]), remote]);
  assert.equal(linkRow(d, 'remote:acme-cloud/rs-1'), null);
  for (const worktreeID of ['constructor', '__proto__', 'toString', 'CONSTRUCTOR']) {
    assert.equal(linkRow(withR, worktreeID), null, worktreeID);
    assert.equal(resolvePendingOpen(link(worktreeID), withR), null, worktreeID);
  }
});

test('linkOpen names a link open, and nothing for any other open', () => {
  const open = link(WT, 'T-R', 4);
  assert.equal(linkOpen(open), open);
  assert.equal(linkOpen({ worktreeID: WT, toast: null }), null);
  assert.equal(linkOpen({ ref: R }), null);
  assert.equal(linkOpen({ ref: R, restore: true }), null);
  assert.equal(linkOpen(null), null);
  assert.equal(restoreRef(open), null);
});
