// Tests sheets.ts: loading the profiles, switching a session's account, forking it, and changing
// its model; then New: loading the providers and the account choice's profiles, creating a
// worktree or a remote session, and the New sheet's rules for its account and its form. A fake client records each request and hands back a promise the test settles; the
// store and every action are real, so the route moves through `openSession` and `back`, the list
// changes through `onEvent`, and a fork's new tab opens through `openPending` as in the app.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { AppError, NOT_CONFIRMED_TEXT, SUPERSEDED_TEXT } from '../client/client.ts';
import type {
  Method, ParamsOf, PhoneCapability, PhoneFormField, PhoneProfile, PhoneProvider, PhoneRemoteCreateParams, PhoneRow, PhoneSession,
  PhoneSessionRef, ResultOf, SessionsSubscribeResult,
} from '../protocol/types.ts';
import { refKey } from '../protocol/wire.ts';
import { applySnapshot } from '../state/sessionsData.ts';
import {
  accountChoice, accountDetail, beginCreate, currentProfileID, emptySheets, enumChoices, fieldOn, fieldProblem, fieldText, forkOrder,
  isActing, isUsable, isWholeNumber, kindWords, loadedNewProfiles, NO_EDITS, pickStands, profileDetail, providerDetail,
  remoteCreateParams, remoteParamsReady, restartNote, sheetShows, switchedToast, switchWords, WHOLE_NUMBER_TEXT, withFieldBadInput,
  withFieldOn, withFieldText,
} from '../state/sheets.ts';
import type { LoadedNewProfiles } from '../state/sheets.ts';
import { createStore, initialState } from '../state/store.ts';
import type { AppState, SheetState } from '../state/store.ts';
import { createActions } from './index.ts';
import type { ActionContext, Actions } from './index.ts';

/**
 * The loader's history entries. They answer the back chevron as the loader does when the entry
 * before is not one of the app's: with a route message for the list.
 */
function backToList(actions: () => Actions): ActionContext['entries'] {
  return { push() {}, replace() {}, back() { actions().onRoute(null); } };
}

const CAN: PhoneCapability = { available: true };
const R: PhoneSessionRef = { kind: 'local', terminalID: 'T-R' };
const OTHER: PhoneSessionRef = { kind: 'local', terminalID: 'T-other' };
const REFUSED = 'The laptop refused the switch.';

const PERSONAL: PhoneProfile = { id: 'P-personal', name: 'Personal', kind: 'oauth', isDefault: true };
const WORK: PhoneProfile = { id: 'P-work', name: 'acme-work', kind: 'oauth', isDefault: false };
const BEDROCK: PhoneProfile = { id: 'P-bedrock', name: 'acme-bedrock', kind: 'bedrock', isDefault: false };
const PROFILES = [PERSONAL, WORK, BEDROCK];

function session(ref: PhoneSessionRef, extra: Partial<PhoneSession> = {}): PhoneSession {
  return {
    ref, agent: 'claude', tabName: 'Claude', status: { chip: 'idle', changedAt: 1 }, profileID: WORK.id, profileName: WORK.name, model: 'opus',
    capabilities: { transcript: CAN, send: CAN, answer: CAN, switchProfile: CAN, fork: CAN, model: CAN },
    ...extra,
  };
}

function snapshot(sessions: PhoneSession[] = [session(R)]): SessionsSubscribeResult {
  const rows: PhoneRow[] = [
    { id: 'W1', kind: 'worktree', name: 'Checkout v2', remote: false, statusChangedAt: 1, sessions },
    { id: 'W2', kind: 'worktree', name: 'W2', remote: false, statusChangedAt: 1, sessions: [session(OTHER)] },
  ];
  return {
    stream: 's1', seq: 10, replayed: false, omittedRows: 0, more: false, rows,
    layout: [{ id: 'repo:R1', kind: 'repo', name: 'acme', rows: rows.map((r) => ({ id: r.id, depth: 0 })) }],
  };
}

interface Sent {
  method: Method;
  params: unknown;
  resolve(result: unknown): void;
  reject(error: unknown): void;
}

/** A harness on `R`'s session, with `profiles` loaded unless it is null. */
async function harness(options: { sessions?: PhoneSession[]; profiles?: PhoneProfile[] | null } = {}) {
  const sent: Sent[] = [];
  const client = {
    stream: null as string | null,
    lastSeq: null as number | null,
    request<M extends Method>(method: M, params: ParamsOf<M>): Promise<ResultOf<M>> {
      return new Promise<ResultOf<M>>((resolve, reject) => {
        sent.push({ method, params, resolve: resolve as (result: unknown) => void, reject });
      });
    },
  };
  const store = createStore({ ...initialState(), sessions: applySnapshot(snapshot(options.sessions)) });
  const actions: Actions = createActions({ store, client, link: { openLink: () => {}, sendOpenResult: () => {} }, entries: backToList(() => actions), now: () => 0 });
  const of = (method: Method): Sent[] => sent.filter((s) => s.method === method);
  const last = (method: Method): Sent => {
    const found = of(method).at(-1);
    assert.ok(found, `no ${method} was sent`);
    return found;
  };
  const state = (): AppState => store.get();
  const acting = (): Sent[] => sent.filter((s) => s.method === 'session.switchProfile' || s.method === 'session.fork' || s.method === 'session.setModel');
  const refusal = (ref: PhoneSessionRef = R): string | undefined => {
    const r = store.get().ui.refusal;
    return Object.hasOwn(r, refKey(ref)) ? r[refKey(ref)] : undefined;
  };
  let seq = 20;
  const listed = (rows: PhoneRow[]): void => {
    actions.onEvent({ event: 'sessions.changed', seq: seq++, data: { rows, removedRowIDs: [] } });
  };
  actions.openSession(R);
  const profiles = options.profiles === undefined ? PROFILES : options.profiles;
  if (profiles !== null) {
    const loading = actions.loadProfiles();
    last('profiles.list').resolve({ profiles });
    await loading;
  }
  return { sent, of, last, acting, store, actions, state, refusal, listed };
}

/** Lets the promise handlers run. */
function flush(): Promise<void> {
  return new Promise((resolve) => setImmediate(resolve));
}

// MARK: - Profiles

test('loadProfiles shows loading at once, then the laptop\'s profiles in its order', async () => {
  const h = await harness({ profiles: null });
  const pending = h.actions.loadProfiles();
  assert.deepEqual(h.last('profiles.list').params, {});
  assert.equal(h.state().sheets.profiles.phase, 'loading');
  h.last('profiles.list').resolve({ profiles: PROFILES });
  await pending;
  assert.deepEqual(h.state().sheets.profiles, { phase: 'loaded', profiles: PROFILES });
});

test('a failed load shows its message, and only the newest load lands', async () => {
  const h = await harness({ profiles: null });
  const first = h.actions.loadProfiles();
  const second = h.actions.loadProfiles();
  const [a, b] = h.of('profiles.list');
  b!.reject(new AppError('internal', 'TBD could not read its profiles.'));
  await second;
  assert.deepEqual(h.state().sheets.profiles, { phase: 'failed', message: 'TBD could not read its profiles.' });
  // The older load's late reply changes nothing.
  a!.resolve({ profiles: PROFILES });
  await first;
  assert.deepEqual(h.state().sheets.profiles, { phase: 'failed', message: 'TBD could not read its profiles.' });
});

test('a superseded load settles as idle, shows nothing, and the next load lands', async () => {
  const h = await harness({ profiles: null });
  const pending = h.actions.loadProfiles();
  h.last('profiles.list').reject(new AppError('superseded', SUPERSEDED_TEXT));
  await pending;
  assert.deepEqual(h.state().sheets.profiles, { phase: 'idle' });
  assert.equal(h.state().ui.toast, null);
  const again = h.actions.loadProfiles();
  h.last('profiles.list').resolve({ profiles: PROFILES });
  await again;
  assert.deepEqual(h.state().sheets.profiles, { phase: 'loaded', profiles: PROFILES });
  // A superseded load that a later one replaced changes nothing.
  const older = h.actions.loadProfiles();
  const newer = h.actions.loadProfiles();
  const [first, second] = h.of('profiles.list').slice(-2);
  first!.reject(new AppError('superseded', SUPERSEDED_TEXT));
  await older;
  assert.equal(h.state().sheets.profiles.phase, 'loading');
  second!.resolve({ profiles: [PERSONAL] });
  await newer;
  assert.deepEqual(h.state().sheets.profiles, { phase: 'loaded', profiles: [PERSONAL] });
});

// MARK: - Switch

test('a switch sends session.switchProfile once with the picked profile, and toasts only after the reply', async () => {
  const h = await harness();
  h.actions.openMenu({ name: 'account', askProfileID: PERSONAL.id });
  const pending = h.actions.switchProfile(PERSONAL.id, R);
  // A second call while the first is on its way sends nothing.
  await h.actions.switchProfile(PERSONAL.id, R);
  assert.deepEqual(h.acting().map((s) => [s.method, s.params]), [['session.switchProfile', { session: R, profileID: PERSONAL.id }]]);
  assert.equal(isActing(h.state().sheets, R), true);
  assert.equal(h.state().ui.toast, null);
  assert.notEqual(h.state().ui.menu, null);
  h.last('session.switchProfile').resolve({ session: R, parked: false });
  await pending;
  assert.equal(isActing(h.state().sheets, R), false);
  assert.equal(h.state().ui.toast?.text, 'Restarted under Personal');
  assert.equal(h.state().ui.menu, null);
});

test('a switch to the current profile sends nothing and says why; one to a profile the list did not show sends nothing', async () => {
  const h = await harness();
  await h.actions.switchProfile('P-gone', R);
  assert.deepEqual(h.acting(), []);
  assert.equal(h.refusal(), undefined);
  await h.actions.switchProfile(WORK.id, R);
  assert.deepEqual(h.acting(), []);
  assert.equal(h.refusal(), 'This session already runs under acme-work.');
  assert.equal(isActing(h.state().sheets, R), false);
  const noList = await harness({ profiles: null });
  await noList.actions.switchProfile(PERSONAL.id, R);
  assert.deepEqual(noList.acting(), []);
  assert.equal(noList.refusal(), undefined);
});

test("a refused switch shows in the account menu's ask and in the composer, and keeps the menu open; a later one may go out", async () => {
  const h = await harness();
  h.actions.openMenu({ name: 'account', askProfileID: PERSONAL.id });
  const menu = h.state().ui.menu;
  const pending = h.actions.switchProfile(PERSONAL.id, R);
  h.last('session.switchProfile').reject(new AppError('refused', REFUSED));
  await pending;
  assert.equal(h.refusal(), REFUSED);
  assert.equal(h.state().ui.menu, menu);
  assert.equal(h.state().ui.toast, null);
  assert.deepEqual(h.state().sheets.failed, { on: menu, text: REFUSED });
  assert.equal(h.state().sheets.failed?.on, menu);
  const again = h.actions.switchProfile(PERSONAL.id, R);
  // The next gesture clears the words.
  assert.equal(h.state().sheets.failed, null);
  assert.equal(h.of('session.switchProfile').length, 2);
  h.last('session.switchProfile').resolve({ session: R, parked: false });
  await again;
});

test("a fork's error, or a gesture refused at the tap, shows in the account menu's ask it was made in, and only there", async () => {
  // A fork's error shows in the ask while it shows, and not in the composer.
  let h = await harness();
  h.actions.openMenu({ name: 'account', askProfileID: PERSONAL.id });
  let menu = h.state().ui.menu;
  let pending = h.actions.fork(PERSONAL.id, R);
  h.last('session.fork').reject(new AppError('internal', 'TBD could not copy this conversation.'));
  await pending;
  assert.deepEqual(h.state().sheets.failed, { on: menu, text: 'TBD could not copy this conversation.' });
  assert.equal(h.state().sheets.failed?.on, menu);
  assert.equal(h.refusal(), undefined);
  assert.equal(h.state().ui.menu, menu);
  // An ask for the same profile opened since, by Cancel and a pick, is another one: the composer shows it.
  h = await harness();
  h.actions.openMenu({ name: 'account', askProfileID: PERSONAL.id });
  pending = h.actions.fork(PERSONAL.id, R);
  h.actions.openMenu({ name: 'account', askProfileID: null });
  h.actions.openMenu({ name: 'account', askProfileID: PERSONAL.id });
  h.last('session.fork').reject(new AppError('not_confirmed', NOT_CONFIRMED_TEXT));
  await pending;
  assert.equal(h.state().sheets.failed, null);
  assert.equal(h.refusal(), NOT_CONFIRMED_TEXT);
  // Refused at the tap, as when an event changed the session as the user tapped: the ask and the composer show why.
  const noFork = 'The laptop cannot fork this session.';
  h = await harness({ sessions: [session(R, { capabilities: { ...session(R).capabilities, fork: { available: false, reason: noFork } } })] });
  h.actions.openMenu({ name: 'account', askProfileID: PERSONAL.id });
  menu = h.state().ui.menu;
  await h.actions.fork(PERSONAL.id, R);
  assert.deepEqual(h.acting(), []);
  assert.deepEqual(h.state().sheets.failed, { on: menu, text: noFork });
  assert.equal(h.refusal(), noFork);
  // The model menu has no place for words: a refused model change goes to the composer only.
  h = await harness();
  h.actions.openMenu({ name: 'model' });
  pending = h.actions.setModel('sonnet', R);
  h.last('session.setModel').reject(new AppError('refused', 'The laptop refused the model.'));
  await pending;
  assert.equal(h.state().sheets.failed, null);
  assert.equal(h.refusal(), 'The laptop refused the model.');
});

test('a switch refused while a sheet is open shows in that sheet and in the composer', async () => {
  const h = await harness();
  h.actions.openSheet({ name: 'switch-confirm', profileID: PERSONAL.id });
  const sheet = h.state().ui.sheet;
  const pending = h.actions.switchProfile(PERSONAL.id, R);
  h.last('session.switchProfile').reject(new AppError('not_confirmed', NOT_CONFIRMED_TEXT));
  await pending;
  assert.equal(h.state().ui.sheet, sheet);
  assert.deepEqual(h.state().sheets.failed, { on: sheet, text: NOT_CONFIRMED_TEXT });
  assert.equal(h.refusal(), NOT_CONFIRMED_TEXT);
});

test('a switch that succeeds closes the sheet it came from, but not one opened since', async () => {
  const h = await harness();
  h.actions.openSheet({ name: 'switch-confirm', profileID: PERSONAL.id });
  const pending = h.actions.switchProfile(PERSONAL.id, R);
  h.actions.openSheet({ name: 'switch' });
  const since = h.state().ui.sheet;
  h.last('session.switchProfile').resolve({ session: R, parked: false });
  await pending;
  assert.equal(h.state().ui.sheet, since);
  assert.equal(h.state().ui.toast?.text, 'Restarted under Personal');
});

test('a failure or a success reaches only the sheet the tap was made in, never one of the same name and profile opened since', async () => {
  /** Dismisses `sheet`, a switch-confirm for Personal, then opens Menu, Switch account and Personal again. */
  const reopen = (h: Awaited<ReturnType<typeof harness>>, sheet: SheetState): SheetState => {
    h.actions.closeSheet();
    h.actions.openSheet({ name: 'menu' });
    h.actions.openSheet({ name: 'switch' });
    h.actions.openSheet({ name: 'switch-confirm', profileID: PERSONAL.id });
    const again = h.state().ui.sheet!;
    assert.notEqual(again, sheet);
    assert.deepEqual(again, sheet);
    return again;
  };
  // Restart in switch-confirm for Personal, the sheet dismissed, then Menu, Switch account, Personal again.
  let h = await harness();
  h.actions.openSheet({ name: 'switch-confirm', profileID: PERSONAL.id });
  let tapped = h.state().ui.sheet!;
  let pending = h.actions.switchProfile(PERSONAL.id, R);
  let since = reopen(h, tapped);
  h.last('session.switchProfile').reject(new AppError('refused', REFUSED));
  await pending;
  assert.equal(h.state().sheets.failed, null);
  assert.equal(h.refusal(), REFUSED);
  assert.equal(h.state().ui.sheet, since);
  // A fork's error from the sheet goes to the composer, as no sheet that asked shows.
  h = await harness();
  h.actions.openSheet({ name: 'switch-confirm', profileID: PERSONAL.id });
  tapped = h.state().ui.sheet!;
  const fork = h.actions.fork(PERSONAL.id, R);
  reopen(h, tapped);
  h.last('session.fork').reject(new AppError('internal', 'TBD could not copy this conversation.'));
  await fork;
  assert.equal(h.state().sheets.failed, null);
  assert.equal(h.refusal(), 'TBD could not copy this conversation.');
  // A success closes nothing opened since.
  h = await harness();
  h.actions.openSheet({ name: 'switch-confirm', profileID: PERSONAL.id });
  tapped = h.state().ui.sheet!;
  pending = h.actions.switchProfile(PERSONAL.id, R);
  since = reopen(h, tapped);
  h.last('session.switchProfile').resolve({ session: R, parked: false });
  await pending;
  assert.equal(h.state().ui.sheet, since);
  // The sheet the tap was made in still gets them while it shows, whatever else changes meanwhile.
  h = await harness();
  h.actions.openSheet({ name: 'model' });
  tapped = h.state().ui.sheet!;
  const model = h.actions.setModel('sonnet', R);
  h.listed(snapshot().rows);
  h.actions.toast('Something else');
  assert.equal(h.state().ui.sheet, tapped);
  h.last('session.setModel').reject(new AppError('refused', REFUSED));
  await model;
  assert.deepEqual(h.state().sheets.failed, { on: tapped, text: REFUSED });
});

// MARK: - The target

test('nothing goes out for a session other than the one the route shows', async () => {
  const h = await harness();
  await h.actions.switchProfile(PERSONAL.id, OTHER);
  await h.actions.fork(null, OTHER);
  await h.actions.setModel('sonnet', OTHER);
  assert.deepEqual(h.acting(), []);
  // Nor once the route has moved on: the sheet still on screen names the session it showed.
  h.actions.back();
  await h.actions.fork(PERSONAL.id, R);
  await h.actions.setModel('sonnet', R);
  assert.deepEqual(h.acting(), []);
});

test('nothing goes out for a session the list no longer shows, and nothing is said', async () => {
  const h = await harness();
  h.actions.onEvent({ event: 'sessions.changed', seq: 30, data: { rows: [], removedRowIDs: ['W1'] } });
  await h.actions.switchProfile(PERSONAL.id, R);
  await h.actions.fork(null, R);
  await h.actions.fork(PERSONAL.id, R);
  await h.actions.setModel('sonnet', R);
  assert.deepEqual(h.acting(), []);
  assert.equal(h.refusal(), undefined);
  assert.equal(h.state().sheets.failed, null);
});

test('a fork under a profile the loaded list does not hold, or with no list loaded, sends nothing', async () => {
  const h = await harness();
  await h.actions.fork('P-gone', R);
  assert.deepEqual(h.acting(), []);
  const noList = await harness({ profiles: null });
  await noList.actions.fork(PERSONAL.id, R);
  assert.deepEqual(noList.acting(), []);
  assert.equal(noList.refusal(), undefined);
});

test('a gesture whose capability is unavailable sends nothing, and the reason goes to the composer', async () => {
  const off: PhoneCapability = { available: false, reason: 'Not available for remote sessions.' };
  const caps = { ...session(R).capabilities, switchProfile: off, fork: off, model: off };
  for (const act of [
    (h: Awaited<ReturnType<typeof harness>>) => h.actions.switchProfile(PERSONAL.id, R),
    (h: Awaited<ReturnType<typeof harness>>) => h.actions.fork(null, R),
    (h: Awaited<ReturnType<typeof harness>>) => h.actions.fork(PERSONAL.id, R),
    (h: Awaited<ReturnType<typeof harness>>) => h.actions.setModel('sonnet', R),
  ]) {
    const h = await harness({ sessions: [session(R, { capabilities: caps })] });
    await act(h);
    assert.deepEqual(h.acting(), []);
    assert.equal(h.refusal(), 'Not available for remote sessions.');
    assert.equal(isActing(h.state().sheets, R), false);
  }
  // No reason given: nothing to say.
  const bare = await harness({ sessions: [session(R, { capabilities: { ...caps, fork: { available: false } } })] });
  await bare.actions.fork(null, R);
  assert.deepEqual(bare.acting(), []);
  assert.equal(bare.refusal(), undefined);
});

test('an unavailable capability says why before any profile is looked up, so with no profiles loaded too', async () => {
  const noFork = 'The laptop cannot fork this session.';
  const remote = 'Not available for remote sessions.';
  const caps = { ...session(R).capabilities, fork: { available: false, reason: noFork }, switchProfile: { available: false, reason: remote } };
  const forkUnderProfile = await harness({ sessions: [session(R, { capabilities: caps })], profiles: null });
  await forkUnderProfile.actions.fork(PERSONAL.id, R);
  assert.deepEqual(forkUnderProfile.acting(), []);
  assert.equal(forkUnderProfile.refusal(), noFork);
  const forkUnderGone = await harness({ sessions: [session(R, { capabilities: caps })] });
  await forkUnderGone.actions.fork('P-gone', R);
  assert.equal(forkUnderGone.refusal(), noFork);
  const switchWithNoList = await harness({ sessions: [session(R, { capabilities: caps })], profiles: null });
  await switchWithNoList.actions.switchProfile(PERSONAL.id, R);
  assert.deepEqual(switchWithNoList.acting(), []);
  assert.equal(switchWithNoList.refusal(), remote);
  // Shown in the sheet the gesture was made on, too.
  const fromSheet = await harness({ sessions: [session(R, { capabilities: caps })], profiles: null });
  fromSheet.actions.openSheet({ name: 'switch-confirm', profileID: PERSONAL.id });
  const sheet = fromSheet.state().ui.sheet as SheetState;
  await fromSheet.actions.fork(PERSONAL.id, R);
  assert.deepEqual(fromSheet.state().sheets.failed, { on: sheet, text: noFork });
  // A session the route does not show still gets nothing, and nothing is said.
  const elsewhere = await harness({ sessions: [session(R, { capabilities: caps })], profiles: null });
  await elsewhere.actions.fork(PERSONAL.id, OTHER);
  assert.equal(elsewhere.refusal(), undefined);
  assert.equal(elsewhere.refusal(OTHER), undefined);
});

test("a parked session forks from switch-confirm as a running one does, and its switch goes out too, toasting a move", async () => {
  const made: PhoneSessionRef = { kind: 'local', terminalID: 'T-new' };
  const h = await harness({ sessions: [session(R, { status: { chip: 'parked', changedAt: 1 } })] });
  h.actions.openSheet({ name: 'switch-confirm', profileID: PERSONAL.id });
  let pending = h.actions.fork(PERSONAL.id, R);
  assert.deepEqual(h.acting().map((r) => [r.method, r.params]), [['session.fork', { session: R, profileID: PERSONAL.id }]]);
  h.last('session.fork').resolve({ session: made });
  await pending;
  assert.equal(h.refusal(), undefined);
  assert.equal(h.state().sheets.failed, null);
  assert.equal(h.state().ui.toast?.text, 'Forked into a new tab, under Personal');
  assert.deepEqual(h.state().ui.pendingOpen, { ref: made });
  // The switch goes out the same way, and its toast says the session moved, since the laptop's
  // reply says it left the session parked.
  h.actions.openSheet({ name: 'switch-confirm', profileID: PERSONAL.id });
  pending = h.actions.switchProfile(PERSONAL.id, R);
  assert.deepEqual(h.of('session.switchProfile').map((r) => r.params), [{ session: R, profileID: PERSONAL.id }]);
  h.last('session.switchProfile').resolve({ session: R, parked: true });
  await pending;
  assert.equal(h.state().ui.toast?.text, 'Moved to Personal');
});

test('one acting request per session at a time, whichever of the three', async () => {
  const h = await harness();
  const pending = h.actions.setModel('sonnet', R);
  await h.actions.switchProfile(PERSONAL.id, R);
  await h.actions.fork(null, R);
  await h.actions.setModel('haiku', R);
  assert.deepEqual(h.acting().map((s) => s.method), ['session.setModel']);
  h.last('session.setModel').reject(new AppError('internal', 'TBD could not send /model.'));
  await pending;
  assert.equal(isActing(h.state().sheets, R), false);
});

// MARK: - Fork

test('fork(null) sends no profileID, and toasts under the session\'s own account', async () => {
  const h = await harness();
  const pending = h.actions.fork(null, R);
  await h.actions.fork(null, R);
  assert.deepEqual(h.acting().map((s) => s.params), [{ session: R }]);
  assert.equal(Object.hasOwn(h.last('session.fork').params as object, 'profileID'), false);
  h.last('session.fork').resolve({ session: { kind: 'local', terminalID: 'T-new' } });
  await pending;
  assert.equal(h.state().ui.toast?.text, 'Forked into a new tab, under acme-work');
});

test('fork(null) on a session with no profile toasts the default profile the row showed, or "Default account" with no list', async () => {
  const bare = session(R, { profileID: undefined, profileName: undefined });
  const h = await harness({ sessions: [bare] });
  let pending = h.actions.fork(null, R);
  h.last('session.fork').resolve({ session: { kind: 'local', terminalID: 'T-new' } });
  await pending;
  assert.equal(h.state().ui.toast?.text, 'Forked into a new tab, under Personal');
  const noList = await harness({ sessions: [bare], profiles: null });
  pending = noList.actions.fork(null, R);
  noList.last('session.fork').resolve({ session: { kind: 'local', terminalID: 'T-new' } });
  await pending;
  assert.equal(noList.state().ui.toast?.text, 'Forked into a new tab, under Default account');
});

test('a fork under a profile sends its ID, and the new tab opens only once the list shows it', async () => {
  const h = await harness();
  const made: PhoneSessionRef = { kind: 'local', terminalID: 'T-new' };
  h.actions.openSheet({ name: 'fork' });
  const pending = h.actions.fork(PERSONAL.id, R);
  assert.deepEqual(h.last('session.fork').params, { session: R, profileID: PERSONAL.id });
  h.last('session.fork').resolve({ session: made });
  await pending;
  assert.equal(h.state().ui.toast?.text, 'Forked into a new tab, under Personal');
  assert.equal(h.state().ui.sheet, null);
  assert.deepEqual(h.state().ui.route, { screen: 'session', ref: R });
  assert.deepEqual(h.state().ui.pendingOpen, { ref: made });
  h.listed([{ id: 'W1', kind: 'worktree', name: 'Checkout v2', remote: false, statusChangedAt: 2, sessions: [session(R), session(made)] }]);
  assert.deepEqual(h.state().ui.route, { screen: 'session', ref: made });
  assert.deepEqual(h.last('transcript.open').params, { session: made, showDetails: false, resume: false });
});

test('a fork the user navigated away from while it was on its way opens nothing', async () => {
  const h = await harness();
  const made: PhoneSessionRef = { kind: 'local', terminalID: 'T-new' };
  const pending = h.actions.fork(PERSONAL.id, R);
  h.actions.back();
  h.listed([{ id: 'W1', kind: 'worktree', name: 'Checkout v2', remote: false, statusChangedAt: 2, sessions: [session(R), session(made)] }]);
  h.last('session.fork').resolve({ session: made });
  await pending;
  assert.deepEqual(h.state().ui.route, { screen: 'sessions' });
  assert.equal(h.state().ui.pendingOpen, null);
});

test("a fork's error shows in the sheet open over the session, else in the composer", async () => {
  const h = await harness();
  h.actions.openSheet({ name: 'fork' });
  const sheet = h.state().ui.sheet as SheetState;
  let pending = h.actions.fork(BEDROCK.id, R);
  h.last('session.fork').reject(new AppError('refused', 'The laptop refused the fork.'));
  await pending;
  assert.deepEqual(h.state().sheets.failed, { on: sheet, text: 'The laptop refused the fork.' });
  assert.equal(h.refusal(), undefined);
  assert.equal(h.state().ui.sheet, sheet);
  // The sheet closed meanwhile: the composer shows it.
  pending = h.actions.fork(BEDROCK.id, R);
  assert.equal(h.state().sheets.failed, null);
  h.actions.closeSheet();
  h.last('session.fork').reject(new AppError('not_confirmed', NOT_CONFIRMED_TEXT));
  await pending;
  assert.equal(h.refusal(), NOT_CONFIRMED_TEXT);
  assert.equal(h.state().sheets.failed, null);
});

test("a fork's error never lands in a sheet the user moved to: it goes to the composer", async () => {
  const forkSheet = async (move: (h: Awaited<ReturnType<typeof harness>>) => void) => {
    const h = await harness();
    h.actions.openSheet({ name: 'fork' });
    const pending = h.actions.fork(PERSONAL.id, R);
    move(h);
    h.last('session.fork').reject(new AppError('not_confirmed', NOT_CONFIRMED_TEXT));
    await pending;
    return h;
  };
  // Back to the session menu, which shows no failure.
  let h = await forkSheet((x) => x.actions.openSheet({ name: 'menu' }));
  assert.equal(h.refusal(), NOT_CONFIRMED_TEXT);
  assert.equal(h.state().sheets.failed, null);
  // On to the Model sheet, which does show failures, but did not ask.
  h = await forkSheet((x) => {
    x.actions.openSheet({ name: 'menu' });
    x.actions.openSheet({ name: 'model' });
  });
  assert.equal(h.refusal(), NOT_CONFIRMED_TEXT);
  assert.equal(h.state().sheets.failed, null);
  // From the account menu, then the session menu sheet opened.
  h = await harness();
  h.actions.openMenu({ name: 'account', askProfileID: PERSONAL.id });
  const pending = h.actions.fork(PERSONAL.id, R);
  h.actions.closeMenu();
  h.actions.openSheet({ name: 'menu' });
  h.last('session.fork').reject(new AppError('internal', 'TBD could not copy this conversation.'));
  await pending;
  assert.equal(h.refusal(), 'TBD could not copy this conversation.');
  assert.equal(h.state().sheets.failed, null);
  assert.equal(isActing(h.state().sheets, R), false);
});

test('a switch error while switch-confirm asks about another profile goes to the composer only', async () => {
  const h = await harness();
  h.actions.openSheet({ name: 'switch-confirm', profileID: PERSONAL.id });
  const pending = h.actions.switchProfile(PERSONAL.id, R);
  h.actions.openSheet({ name: 'switch-confirm', profileID: BEDROCK.id });
  h.last('session.switchProfile').reject(new AppError('refused', REFUSED));
  await pending;
  assert.equal(h.refusal(), REFUSED);
  assert.equal(h.state().sheets.failed, null);
  assert.deepEqual(h.state().ui.sheet, { name: 'switch-confirm', profileID: BEDROCK.id });
});

test('a superseded failure shows nothing and clears the mark', async () => {
  const h = await harness();
  const pending = h.actions.fork(null, R);
  h.last('session.fork').reject(new AppError('superseded', SUPERSEDED_TEXT));
  await pending;
  assert.equal(h.refusal(), undefined);
  assert.equal(isActing(h.state().sheets, R), false);
});

test('an error that is no AppError shows the client\'s words', async () => {
  const h = await harness();
  const pending = h.actions.setModel('sonnet', R);
  h.last('session.setModel').reject(new TypeError('boom'));
  await pending;
  assert.equal(h.refusal(), "The request's params are not valid.");
});

// MARK: - Model

test('setModel sends the name trimmed, toasts after the reply, and goes out while the session works', async () => {
  const h = await harness({ sessions: [session(R, { status: { chip: 'working', changedAt: 1 } })] });
  h.actions.openMenu({ name: 'model' });
  const pending = h.actions.setModel('  claude-opus-5-5\n', R);
  assert.deepEqual(h.last('session.setModel').params, { session: R, model: 'claude-opus-5-5' });
  assert.equal(h.state().ui.toast, null);
  h.last('session.setModel').resolve({ outcome: 'sent' });
  await pending;
  assert.equal(h.state().ui.toast?.text, 'Model set to claude-opus-5-5');
  assert.equal(h.state().ui.menu, null);
});

test('a blank model name sends nothing', async () => {
  const h = await harness();
  await h.actions.setModel(' \t ', R);
  assert.deepEqual(h.acting(), []);
});

test('a refused model change goes to the composer', async () => {
  const h = await harness();
  h.actions.openMenu({ name: 'model' });
  const pending = h.actions.setModel('opus-9', R);
  h.last('session.setModel').reject(new AppError('bad_request', 'That is not a model name.'));
  await pending;
  assert.equal(h.refusal(), 'That is not a model name.');
  assert.deepEqual(h.state().ui.menu, { name: 'model' });
});

test('every action resolves while the laptop refuses everything', async () => {
  const h = await harness();
  const pending = [h.actions.loadProfiles(), h.actions.switchProfile(PERSONAL.id, R)];
  for (const s of h.sent) s.reject(new AppError('internal', 'no'));
  await Promise.all(pending);
  await flush();
});

// MARK: - Shared rules

test('the current profile is the session\'s, or the default when it has none', () => {
  assert.equal(currentProfileID(session(R), PROFILES), WORK.id);
  assert.equal(currentProfileID(session(R, { profileID: undefined }), PROFILES), PERSONAL.id);
  assert.equal(currentProfileID(session(R, { profileID: undefined }), [WORK]), null);
});

test('the Fork sheet lists the current profile first', () => {
  assert.deepEqual(forkOrder(PROFILES, WORK.id).map((p) => p.id), [WORK.id, PERSONAL.id, BEDROCK.id]);
  assert.deepEqual(forkOrder(PROFILES, null).map((p) => p.id), [PERSONAL.id, WORK.id, BEDROCK.id]);
});

test('kind words come from PROFILE_KIND_WORDS, and an unknown kind shows as sent', () => {
  assert.equal(profileDetail(PERSONAL), 'Claude subscription · default');
  assert.equal(profileDetail(BEDROCK), 'Amazon Bedrock');
  assert.equal(kindWords('vertex'), 'vertex');
  assert.equal(kindWords('constructor'), 'constructor');
});

test('a sheet shows while the route shows a session the list holds, and New over any screen', () => {
  const base = { ...initialState(), sessions: applySnapshot(snapshot()) };
  const on = (sheet: SheetState | null, route: AppState['ui']['route']): boolean => sheetShows({ ...base, ui: { ...base.ui, sheet, route } });
  const listed = { screen: 'session', ref: R } as const;
  const unlisted = { screen: 'session', ref: { kind: 'local', terminalID: 'T-gone' } } as const;
  const list = { screen: 'sessions' } as const;
  assert.equal(on(null, listed), false);
  for (const sheet of [{ name: 'menu' }, { name: 'fork' }, { name: 'model' }] as const) {
    assert.equal(on(sheet, listed), true, sheet.name);
    assert.equal(on(sheet, unlisted), false, sheet.name);
    assert.equal(on(sheet, list), false, sheet.name);
  }
  const fresh: SheetState = { name: 'new', repoID: 'R1', repoName: 'acme' };
  for (const route of [listed, unlisted, list]) assert.equal(on(fresh, route), true, route.screen);
});

test('the restart note says when a running turn stops, and that a parked session stays parked', () => {
  assert.equal(restartNote(session(R, { status: { chip: 'working', changedAt: 1 } })), 'The conversation stays. The turn that is running now stops.');
  assert.equal(restartNote(session(R)), 'The conversation stays. Claude restarts in this tab.');
  assert.equal(restartNote(session(R, { status: { chip: 'parked', changedAt: 1 } })), 'The conversation stays. It stays parked, and wakes under the new profile.');
});

test("a switch's words restart a session the list shows running and move one it shows parked", () => {
  const running = switchWords(session(R));
  assert.equal(running.sub, 'Restarts this session under another profile, in the same tab. The conversation stays.');
  assert.equal(running.row, 'Restarts in this tab.');
  assert.equal(running.question('Personal'), 'Restart this session under Personal?');
  assert.equal(running.button, 'Restart');
  for (const chip of ['working', 'waitingForYou', 'error'] as const) {
    assert.equal(switchWords(session(R, { status: { chip, changedAt: 1 } })), running, chip);
  }
  const parked = switchWords(session(R, { status: { chip: 'parked', changedAt: 1 } }));
  assert.equal(parked.sub, 'Moves this parked session to another profile. It stays parked.');
  assert.equal(parked.row, 'Stays parked.');
  assert.equal(parked.question('Personal'), 'Move this session to Personal?');
  assert.equal(parked.button, 'Move');
});

test("a switch's toast moves for a reply that says parked and restarts for one that does not", () => {
  assert.equal(switchedToast('Personal', true), 'Moved to Personal');
  assert.equal(switchedToast('Personal', false), 'Restarted under Personal');
});

test("a switch's toast says what the laptop's reply says it did, not what the list showed at the tap", async () => {
  const cases = [
    // The list showed it parked, but it woke before the switch ran, so the laptop restarted it.
    { chip: 'parked', parked: false, toast: 'Restarted under Personal' },
    // The list showed it running, or an open prompt on it, but the laptop's row was parked, so the
    // laptop moved it and left it parked.
    { chip: 'idle', parked: true, toast: 'Moved to Personal' },
    { chip: 'waitingForYou', parked: true, toast: 'Moved to Personal' },
    // And where the two agree.
    { chip: 'parked', parked: true, toast: 'Moved to Personal' },
    { chip: 'working', parked: false, toast: 'Restarted under Personal' },
  ] as const;
  for (const c of cases) {
    const h = await harness({ sessions: [session(R, { status: { chip: c.chip, changedAt: 1 } })] });
    const pending = h.actions.switchProfile(PERSONAL.id, R);
    assert.deepEqual(h.acting().map((r) => [r.method, r.params]), [['session.switchProfile', { session: R, profileID: PERSONAL.id }]]);
    h.last('session.switchProfile').resolve({ session: R, parked: c.parked });
    await pending;
    assert.equal(h.state().ui.toast?.text, c.toast, `the list showed ${c.chip}, the reply said parked: ${c.parked}`);
  }
});


// MARK: - New

const REPO = '00000000-0000-4000-8000-0000000000A1';
const OTHER_REPO = '00000000-0000-4000-8000-0000000000A2';
const MESSAGE = 'Add a dark mode toggle to the settings screen.';

const BRANCH: PhoneFormField = { name: 'branch', type: 'string', label: 'Branch', required: true, prefill: 'main' };
const SIZE: PhoneFormField = { name: 'size', type: 'enum', label: 'Machine size', required: true, values: ['Small', 'Medium', 'Large'], prefill: 'Medium' };
const SETUP: PhoneFormField = { name: 'setup', type: 'bool', label: 'Run the setup script', required: false, prefill: 'true' };
const HOURS: PhoneFormField = { name: 'hours', type: 'int', label: 'Time limit, hours', required: false, prefill: '4' };
const NOTES: PhoneFormField = { name: 'notes', type: 'text', label: 'Notes for the agent', required: false };
const CLOUD: PhoneProvider = { name: 'acme-cloud', available: true, acceptsPrompt: true, fields: [BRANCH, SIZE, SETUP, HOURS, NOTES] };
const SANDBOX: PhoneProvider = { name: 'acme-sandbox', available: true, acceptsPrompt: true, fields: [] };
const SILENT: PhoneProvider = { name: 'acme-silent', available: true, acceptsPrompt: false, fields: [] };
const SIGNED_OUT: PhoneProvider = { name: 'acme-signed-out', available: false, reason: 'Sign in to this provider on your laptop.', acceptsPrompt: true, fields: [] };
const PROVIDERS = [CLOUD, SANDBOX, SILENT, SIGNED_OUT];

/** A plain copy of `r`, so a record on a null prototype compares with an object literal. */
function plain<V>(r: Readonly<Record<string, V>>): Record<string, V> {
  return { ...r };
}

/** `params` with plain records, for `deepEqual`. */
function plainParams(params: unknown): unknown {
  const p = params as PhoneRemoteCreateParams;
  return { ...p, strings: plain(p.strings), bools: plain(p.bools) };
}

/** A harness on the sessions list with the New sheet open for `repoID`, and `providers` loaded for it unless null. */
async function newHarness(options: { repoID?: string; providers?: PhoneProvider[] | null } = {}) {
  const h = await harness();
  h.actions.back();
  const repoID = options.repoID ?? REPO;
  h.actions.openSheet({ name: 'new', repoID, repoName: 'acme-web' });
  const providers = options.providers === undefined ? PROVIDERS : options.providers;
  if (providers !== null) {
    const loading = h.actions.loadProviders(repoID);
    h.last('remote.providers').resolve({ providers });
    await loading;
  }
  const creates = (): Sent[] => h.sent.filter((x) => x.method === 'worktree.create' || x.method === 'remote.create');
  /** The laptop lists a new worktree row `id` in repo `REPO`, with one session. */
  const listRow = (id: string, name: string, ref: PhoneSessionRef): void => {
    const rows: PhoneRow[] = [{ id, kind: 'worktree', name, remote: false, statusChangedAt: 3, sessions: [session(ref)] }];
    const layout = snapshot().layout.map((g) => ({ ...g, rows: [...g.rows, { id, depth: 0 }] }));
    h.actions.onEvent({ event: 'sessions.changed', seq: 50, data: { layout, rows, removedRowIDs: [] } });
  };
  /** Opens the New sheet for `repo` as its "+" does, and shows it as the New sheet does (`newSheetShown`). */
  const showNew = (repo: string): SheetState => {
    h.actions.openSheet({ name: 'new', repoID: repo, repoName: repo === REPO ? 'acme-web' : 'acme-api' });
    const shown = h.state().ui.sheet!;
    h.actions.newSheetShown(shown);
    return shown;
  };
  return { ...h, creates, listRow, showNew, sheet: (): SheetState | null => h.state().ui.sheet };
}

test('loadProviders asks for the repo, shows loading at once, then the providers for that repo; only the newest lands', async () => {
  const h = await newHarness({ providers: null });
  const first = h.actions.loadProviders(REPO);
  assert.deepEqual(h.last('remote.providers').params, { repoID: REPO });
  assert.deepEqual(h.state().sheets.providers, { phase: 'loading', id: 1, repoID: REPO });
  const second = h.actions.loadProviders(REPO);
  const [a, b] = h.of('remote.providers');
  b!.reject(new AppError('internal', 'TBD could not read the remote providers.'));
  await second;
  assert.deepEqual(h.state().sheets.providers, { phase: 'failed', repoID: REPO, message: 'TBD could not read the remote providers.' });
  a!.resolve({ providers: PROVIDERS });
  await first;
  assert.equal(h.state().sheets.providers.phase, 'failed');
  const third = h.actions.loadProviders(REPO);
  h.last('remote.providers').resolve({ providers: PROVIDERS });
  await third;
  assert.deepEqual(h.state().sheets.providers, { phase: 'loaded', repoID: REPO, providers: PROVIDERS });
});

test('a superseded providers load settles as idle, shows nothing, and the next load lands', async () => {
  const h = await newHarness({ providers: null });
  const pending = h.actions.loadProviders(REPO);
  h.last('remote.providers').reject(new AppError('superseded', SUPERSEDED_TEXT));
  await pending;
  assert.deepEqual(h.state().sheets.providers, { phase: 'idle' });
  assert.equal(h.state().sheets.failed, null);
  const again = h.actions.loadProviders(REPO);
  h.last('remote.providers').resolve({ providers: PROVIDERS });
  await again;
  assert.deepEqual(h.state().sheets.providers, { phase: 'loaded', repoID: REPO, providers: PROVIDERS });
  // A superseded load that a later one replaced changes nothing.
  const older = h.actions.loadProviders(REPO);
  const newer = h.actions.loadProviders(REPO);
  const [first, second] = h.of('remote.providers').slice(-2);
  first!.reject(new AppError('superseded', SUPERSEDED_TEXT));
  await older;
  assert.equal(h.state().sheets.providers.phase, 'loading');
  second!.resolve({ providers: [SANDBOX] });
  await newer;
  assert.deepEqual(h.state().sheets.providers, { phase: 'loaded', repoID: REPO, providers: [SANDBOX] });
});

test('createWorktree sends the repo of the New sheet, as the daemon wrote it, and the message as typed', async () => {
  const h = await newHarness();
  const pending = h.actions.createWorktree(REPO, `  ${MESSAGE}\n`);
  assert.deepEqual(h.last('worktree.create').params, { repoID: REPO, message: `  ${MESSAGE}\n` });
  assert.deepEqual(h.state().sheets.creating, { repoID: REPO, mode: 'local', mark: h.state().ui.nav });
  h.last('worktree.create').resolve({ worktreeID: 'W-new' });
  await pending;
  assert.equal(h.state().sheets.creating, null);
});

test('createWorktree sends the picked profile as profileID, and with no pick carries no profileID at all', async () => {
  const h = await newHarness();
  let pending = h.actions.createWorktree(REPO, MESSAGE, BEDROCK.id);
  assert.deepEqual(h.last('worktree.create').params, { repoID: REPO, message: MESSAGE, profileID: BEDROCK.id });
  h.last('worktree.create').reject(new AppError('refused', "Model profile 'acme-bedrock' is not logged in."));
  await pending;
  pending = h.actions.createWorktree(REPO, MESSAGE);
  const params = h.last('worktree.create').params as object;
  assert.deepEqual(params, { repoID: REPO, message: MESSAGE });
  assert.equal('profileID' in params, false);
  h.last('worktree.create').resolve({ worktreeID: 'W-new' });
  await pending;
});

test("a create refused for its profile shows the laptop's words in the sheet, which stays open", async () => {
  const h = await newHarness();
  const sheet = h.sheet();
  const words = "Model profile 'acme-work' is not logged in. Run tbd profile login acme-work, then try again.";
  const pending = h.actions.createWorktree(REPO, MESSAGE, WORK.id);
  h.last('worktree.create').reject(new AppError('refused', words));
  await pending;
  assert.deepEqual(h.state().sheets.failed, { on: sheet, text: words });
  assert.equal(h.sheet(), sheet);
});

// MARK: - New: the account

const UNUSABLE_WORK: PhoneProfile = { ...WORK, usable: false, unusableReason: 'Not logged in' };

/** The New sheet's profiles as loaded for `REPO`, with `repoProfileID`. */
function loadedFor(profiles: PhoneProfile[], repoProfileID: string | null): LoadedNewProfiles {
  return { phase: 'loaded', repoID: REPO, profiles, repoProfileID };
}

test('loadNewSheetProfiles asks with the repo, then holds the profiles and the repo\'s profile for that repo only', async () => {
  const h = await newHarness();
  const pending = h.actions.loadNewSheetProfiles(REPO);
  assert.deepEqual(h.last('profiles.list').params, { repoID: REPO });
  assert.deepEqual(h.state().sheets.newProfiles, { phase: 'loading', id: 1, repoID: REPO });
  h.last('profiles.list').resolve({ profiles: [PERSONAL, UNUSABLE_WORK, BEDROCK], repoProfileID: BEDROCK.id });
  await pending;
  assert.deepEqual(loadedNewProfiles(h.state().sheets, REPO), loadedFor([PERSONAL, UNUSABLE_WORK, BEDROCK], BEDROCK.id));
  assert.equal(loadedNewProfiles(h.state().sheets, OTHER_REPO), null);
  // A reply that names no profile for the repo reads as null.
  const again = h.actions.loadNewSheetProfiles(REPO);
  h.last('profiles.list').resolve({ profiles: PROFILES });
  await again;
  assert.deepEqual(loadedNewProfiles(h.state().sheets, REPO), loadedFor(PROFILES, null));
});

test("the New sheet's profiles and the account menu's are two loads, and neither replaces the other", async () => {
  const h = await newHarness();
  const before = h.state().sheets.profiles;
  assert.deepEqual(before, { phase: 'loaded', profiles: PROFILES });
  const forNew = h.actions.loadNewSheetProfiles(REPO);
  const forMenu = h.actions.loadProfiles();
  const [newLoad, menuLoad] = h.of('profiles.list').slice(-2);
  assert.deepEqual(newLoad!.params, { repoID: REPO });
  assert.deepEqual(menuLoad!.params, {});
  // The menu's load lands first, then the sheet's: each in its own place.
  menuLoad!.resolve({ profiles: [PERSONAL, WORK] });
  await forMenu;
  assert.equal(h.state().sheets.newProfiles.phase, 'loading');
  newLoad!.resolve({ profiles: [PERSONAL, UNUSABLE_WORK], repoProfileID: PERSONAL.id });
  await forNew;
  assert.deepEqual(h.state().sheets.profiles, { phase: 'loaded', profiles: [PERSONAL, WORK] });
  assert.deepEqual(h.state().sheets.newProfiles, loadedFor([PERSONAL, UNUSABLE_WORK], PERSONAL.id));
});

test("a New sheet profiles load: only the newest lands, a failure shows no words, and a superseded one settles as idle", async () => {
  const h = await newHarness();
  const first = h.actions.loadNewSheetProfiles(REPO);
  const second = h.actions.loadNewSheetProfiles(REPO);
  const [a, b] = h.of('profiles.list').slice(-2);
  b!.reject(new AppError('internal', 'TBD could not read its profiles.'));
  await second;
  assert.deepEqual(h.state().sheets.newProfiles, { phase: 'failed', repoID: REPO });
  assert.equal(h.state().sheets.failed, null);
  a!.resolve({ profiles: PROFILES, repoProfileID: PERSONAL.id });
  await first;
  assert.deepEqual(h.state().sheets.newProfiles, { phase: 'failed', repoID: REPO });
  const third = h.actions.loadNewSheetProfiles(REPO);
  h.last('profiles.list').reject(new AppError('superseded', SUPERSEDED_TEXT));
  await third;
  assert.deepEqual(h.state().sheets.newProfiles, { phase: 'idle' });
  assert.equal(h.state().ui.toast, null);
});

test('a profile is usable unless the laptop marks it not, and one listed with no repo carries no mark', () => {
  assert.equal(isUsable(PERSONAL), true);
  assert.equal(isUsable({ ...PERSONAL, usable: true }), true);
  assert.equal(isUsable(UNUSABLE_WORK), false);
  assert.equal(isUsable({ ...WORK, usable: false }), false);
});

test("the Account row names the repo's profile until a pick, and Default while it knows none", () => {
  const loaded = loadedFor(PROFILES, WORK.id);
  // Before the list loads, and after a failed load: Default.
  assert.equal(accountChoice(null, null), null);
  // Loaded: the repo's profile, as the laptop names it.
  assert.equal(accountChoice(loaded, null), WORK);
  // The laptop named none, or one the list does not hold: Default.
  assert.equal(accountChoice(loadedFor(PROFILES, null), null), null);
  assert.equal(accountChoice(loadedFor([PERSONAL, BEDROCK], WORK.id), null), null);
  // A pick of the repo's own profile stands as a pick.
  assert.equal(accountChoice(loaded, WORK), WORK);
  // A pick wins, as the list now has it.
  const renamed = { ...BEDROCK, name: 'acme-bedrock-2' };
  assert.equal(accountChoice(loadedFor([PERSONAL, WORK, renamed], WORK.id), BEDROCK), renamed);
  // While no list is loaded, as a reload leaves it, the pick shows as it was picked.
  assert.equal(accountChoice(null, BEDROCK), BEDROCK);
});

test("a pick that a reloaded list no longer offers, or offers unusable, goes back to the repo's profile", () => {
  assert.equal(pickStands(PROFILES, BEDROCK.id), true);
  assert.equal(pickStands([PERSONAL, WORK], BEDROCK.id), false);
  assert.equal(pickStands([PERSONAL, UNUSABLE_WORK], WORK.id), false);
  assert.equal(accountChoice(loadedFor([PERSONAL, WORK], PERSONAL.id), BEDROCK), PERSONAL);
  assert.equal(accountChoice(loadedFor([PERSONAL, UNUSABLE_WORK], PERSONAL.id), WORK), PERSONAL);
  assert.equal(accountChoice(loadedFor([UNUSABLE_WORK], null), WORK), null);
});

test("a profile's line in the Account list: the laptop's reason for one that cannot start a session, else its kind as the Switch account sheet words it", () => {
  assert.equal(accountDetail(PERSONAL), 'Claude subscription · default');
  assert.equal(accountDetail(BEDROCK), 'Amazon Bedrock');
  assert.equal(accountDetail(UNUSABLE_WORK), 'Not logged in');
  // Unusable with no reason, or a blank one: the kind, never an empty line.
  assert.equal(accountDetail({ ...WORK, usable: false }), 'Claude subscription');
  assert.equal(accountDetail({ ...WORK, usable: false, unusableReason: '' }), 'Claude subscription');
});

test('a create begins only while none is on its way', () => {
  const idle = emptySheets();
  const one = beginCreate(idle, { repoID: REPO, mode: 'local' }, 3);
  assert.deepEqual(one.creating, { repoID: REPO, mode: 'local', mark: 3 });
  assert.equal(beginCreate(one, { repoID: OTHER_REPO, mode: 'remote' }, 4), one);
});

test('back-to-back creates post one, whichever kind, until the first settles', async () => {
  const h = await newHarness();
  const params = remoteCreateParams(REPO, SANDBOX, MESSAGE, NO_EDITS);
  const pending = [h.actions.createWorktree(REPO, MESSAGE), h.actions.createWorktree(REPO, MESSAGE), h.actions.createRemote(params)];
  assert.equal(h.creates().length, 1);
  h.last('worktree.create').reject(new AppError('refused', 'The worktree could not be created. Check the laptop.'));
  await Promise.all(pending);
  // Settled: the next gesture may go out.
  const again = h.actions.createRemote(params);
  assert.equal(h.creates().length, 2);
  h.last('remote.create').resolve({ session: { kind: 'remote', provider: 'acme-sandbox', sessionID: 'rs-1' } });
  await again;
});

test('a create goes out only from the New sheet of its repo, and never with a blank message', async () => {
  const h = await newHarness();
  await h.actions.createWorktree(OTHER_REPO, MESSAGE);
  await h.actions.createWorktree(REPO, '');
  await h.actions.createWorktree(REPO, ' \n​ ');
  await h.actions.createRemote(remoteCreateParams(OTHER_REPO, SANDBOX, MESSAGE, NO_EDITS));
  h.actions.closeSheet();
  await h.actions.createWorktree(REPO, MESSAGE);
  assert.deepEqual(h.creates(), []);
  assert.equal(h.state().sheets.creating, null);
});

test('a local reply closes the sheet, and the new session opens once its row appears, toasting its name', async () => {
  const h = await newHarness();
  const made: PhoneSessionRef = { kind: 'local', terminalID: 'T-made' };
  const pending = h.actions.createWorktree(REPO, MESSAGE);
  h.last('worktree.create').resolve({ worktreeID: 'W-new', session: made });
  await pending;
  assert.equal(h.sheet(), null);
  assert.deepEqual(h.state().ui.route, { screen: 'sessions' });
  assert.deepEqual(h.state().ui.pendingOpen, { worktreeID: 'W-new', toast: 'Created {name}' });
  assert.equal(h.state().ui.toast, null);
  h.listRow('W-new', 'new-worktree-1', made);
  assert.deepEqual(h.state().ui.route, { screen: 'session', ref: made });
  assert.equal(h.state().ui.toast?.text, 'Created new-worktree-1');
});

test('a create the user navigated away from while it was on its way opens nothing; a closed sheet does not stop it', async () => {
  let h = await newHarness();
  const made: PhoneSessionRef = { kind: 'local', terminalID: 'T-made' };
  let pending = h.actions.createWorktree(REPO, MESSAGE);
  h.actions.closeSheet();
  h.actions.openSession(OTHER);
  h.listRow('W-new', 'new-worktree-1', made);
  h.last('worktree.create').resolve({ worktreeID: 'W-new', session: made });
  await pending;
  assert.deepEqual(h.state().ui.route, { screen: 'session', ref: OTHER });
  assert.equal(h.state().ui.pendingOpen, null);
  // Closing the sheet is no navigation: the reply still opens the session.
  h = await newHarness();
  pending = h.actions.createWorktree(REPO, MESSAGE);
  h.actions.closeSheet();
  h.listRow('W-new', 'new-worktree-1', made);
  h.last('worktree.create').resolve({ worktreeID: 'W-new', session: made });
  await pending;
  assert.deepEqual(h.state().ui.route, { screen: 'session', ref: made });
  assert.equal(h.state().ui.toast?.text, 'Created new-worktree-1');
});

test("a create's error shows in its New sheet, which stays open; superseded shows nothing", async () => {
  const h = await newHarness();
  const sheet = h.sheet();
  let pending = h.actions.createWorktree(REPO, MESSAGE);
  h.last('worktree.create').reject(new AppError('not_confirmed', NOT_CONFIRMED_TEXT));
  await pending;
  assert.deepEqual(h.state().sheets.failed, { on: sheet, text: NOT_CONFIRMED_TEXT });
  assert.equal(h.sheet(), sheet);
  assert.equal(h.state().ui.toast, null);
  assert.equal(h.state().sheets.creating, null);
  // The next create takes the words down; a superseded one shows none.
  pending = h.actions.createWorktree(REPO, MESSAGE);
  assert.equal(h.state().sheets.failed, null);
  h.last('worktree.create').reject(new AppError('superseded', SUPERSEDED_TEXT));
  await pending;
  assert.equal(h.state().sheets.failed, null);
  assert.deepEqual(plain(h.state().sheets.lostCreates), {});
  assert.equal(h.sheet(), sheet);
});

test('the error of a create whose sheet closed toasts nothing, and shows in the next New sheet of its repo only', async () => {
  const h = await newHarness();
  const pending = h.actions.createWorktree(REPO, MESSAGE);
  h.actions.closeSheet();
  h.last('worktree.create').reject(new AppError('refused', 'The worktree could not be created. Check the laptop.'));
  await pending;
  assert.equal(h.state().ui.toast, null);
  assert.deepEqual(plain(h.state().sheets.lostCreates), { [REPO]: 'The worktree could not be created. Check the laptop.' });
  // Another repo's sheet does not take them.
  h.showNew(OTHER_REPO);
  assert.equal(h.state().sheets.failed, null);
  h.actions.closeSheet();
  // Nor does a sheet that no longer shows.
  h.actions.openSheet({ name: 'new', repoID: REPO, repoName: 'acme-web' });
  const gone = h.sheet()!;
  h.actions.closeSheet();
  h.actions.newSheetShown(gone);
  assert.equal(h.state().sheets.failed, null);
  // The repo's next sheet does, once.
  const sheet = h.showNew(REPO);
  assert.deepEqual(h.state().sheets.failed, { on: sheet, text: 'The worktree could not be created. Check the laptop.' });
  assert.deepEqual(plain(h.state().sheets.lostCreates), {});
});

test('the errors of creates in two repos that no sheet showed are each kept for their own repo', async () => {
  const h = await newHarness();
  let pending = h.actions.createWorktree(REPO, MESSAGE);
  h.actions.closeSheet();
  h.last('worktree.create').reject(new AppError('refused', 'A failed.'));
  await pending;
  h.showNew(OTHER_REPO);
  pending = h.actions.createWorktree(OTHER_REPO, MESSAGE);
  h.actions.closeSheet();
  h.last('worktree.create').reject(new AppError('refused', 'B failed.'));
  await pending;
  assert.deepEqual(plain(h.state().sheets.lostCreates), { [REPO]: 'A failed.', [OTHER_REPO]: 'B failed.' });
  const a = h.showNew(REPO);
  assert.deepEqual(h.state().sheets.failed, { on: a, text: 'A failed.' });
  h.actions.closeSheet();
  const b = h.showNew(OTHER_REPO);
  assert.deepEqual(h.state().sheets.failed, { on: b, text: 'B failed.' });
  assert.deepEqual(plain(h.state().sheets.lostCreates), {});
});

test('a New sheet open for the repo when the create fails shows the error, even one opened again meanwhile', async () => {
  const h = await newHarness();
  const pending = h.actions.createWorktree(REPO, MESSAGE);
  h.actions.closeSheet();
  h.actions.openSheet({ name: 'new', repoID: REPO, repoName: 'acme-web' });
  const again = h.sheet();
  h.last('worktree.create').reject(new AppError('refused', 'The worktree could not be created. Check the laptop.'));
  await pending;
  assert.deepEqual(h.state().sheets.failed, { on: again, text: 'The worktree could not be created. Check the laptop.' });
  assert.deepEqual(plain(h.state().sheets.lostCreates), {});
});

test("a New sheet shown for another repo while a create is on its way: the create opens nothing, and the sheet stays", async () => {
  const h = await newHarness();
  const made: PhoneSessionRef = { kind: 'local', terminalID: 'T-made' };
  const pending = h.actions.createWorktree(REPO, MESSAGE);
  h.actions.closeSheet();
  const other = h.showNew(OTHER_REPO);
  assert.equal(h.state().sheets.creating?.mark, null);
  h.last('worktree.create').resolve({ worktreeID: 'W-new' });
  await pending;
  assert.equal(h.sheet(), other);
  assert.equal(h.state().ui.pendingOpen, null);
  h.listRow('W-new', 'new-worktree-1', made);
  assert.deepEqual(h.state().ui.route, { screen: 'sessions' });
  assert.equal(h.sheet(), other);
  assert.equal(h.state().ui.toast, null);
});

test('a New sheet shown for another repo drops the open of a created session still waiting for the list', async () => {
  const h = await newHarness();
  const made: PhoneSessionRef = { kind: 'local', terminalID: 'T-made' };
  const pending = h.actions.createWorktree(REPO, MESSAGE);
  h.last('worktree.create').resolve({ worktreeID: 'W-new' });
  await pending;
  assert.deepEqual(h.state().ui.pendingOpen, { worktreeID: 'W-new', toast: 'Created {name}' });
  const other = h.showNew(OTHER_REPO);
  assert.equal(h.state().ui.pendingOpen, null);
  h.listRow('W-new', 'new-worktree-1', made);
  assert.deepEqual(h.state().ui.route, { screen: 'sessions' });
  assert.equal(h.sheet(), other);
  assert.equal(h.state().ui.toast, null);
});

test("a New sheet shown again for the create's own repo takes the create back while it is on its way, and is a new form once it settled", async () => {
  const made: PhoneSessionRef = { kind: 'local', terminalID: 'T-made' };
  // Before the reply, and after a sheet for another repo meanwhile: the sheet of its repo takes it back.
  let h = await newHarness();
  let pending = h.actions.createWorktree(REPO, MESSAGE);
  h.actions.closeSheet();
  h.showNew(OTHER_REPO);
  h.actions.closeSheet();
  h.showNew(REPO);
  assert.equal(h.state().sheets.creating?.mark, h.state().ui.nav);
  h.last('worktree.create').resolve({ worktreeID: 'W-new' });
  await pending;
  h.listRow('W-new', 'new-worktree-1', made);
  assert.deepEqual(h.state().ui.route, { screen: 'session', ref: made });
  assert.equal(h.state().ui.toast?.text, 'Created new-worktree-1');
  // After the reply, while the session waits for the list: the user is starting a second create
  // there, so the first one's arrival opens nothing and leaves that sheet and its form.
  h = await newHarness();
  pending = h.actions.createWorktree(REPO, MESSAGE);
  h.last('worktree.create').resolve({ worktreeID: 'W-new' });
  await pending;
  assert.deepEqual(h.state().ui.pendingOpen, { worktreeID: 'W-new', toast: 'Created {name}' });
  const again = h.showNew(REPO);
  assert.equal(h.state().ui.pendingOpen, null);
  assert.equal(h.state().sheets.awaitingOpen, null);
  h.listRow('W-new', 'new-worktree-1', made);
  assert.deepEqual(h.state().ui.route, { screen: 'sessions' });
  assert.equal(h.sheet(), again);
  assert.equal(h.state().ui.toast, null);
});

test('createRemote sends the params, toasts the provider after the reply, and opens the session once listed', async () => {
  const h = await newHarness();
  const made: PhoneSessionRef = { kind: 'remote', provider: 'acme-cloud', sessionID: 'rs-1' };
  const params = remoteCreateParams(REPO, CLOUD, MESSAGE, NO_EDITS);
  const pending = h.actions.createRemote(params);
  assert.deepEqual(h.state().sheets.creating, { repoID: REPO, mode: 'remote', mark: h.state().ui.nav });
  assert.deepEqual(plainParams(h.last('remote.create').params), {
    provider: 'acme-cloud', repoID: REPO, message: MESSAGE, strings: { branch: 'main', size: 'Medium', hours: '4', notes: '' },
    bools: { setup: true },
  });
  assert.equal(h.state().ui.toast, null);
  h.last('remote.create').resolve({ session: made });
  await pending;
  assert.equal(h.state().ui.toast?.text, 'Remote session started on acme-cloud');
  assert.equal(h.sheet(), null);
  assert.deepEqual(h.state().ui.pendingOpen, { ref: made });
});

test('a remote create opens nothing once the user navigated away, or toasts nothing once they moved on to another repo', async () => {
  const made: PhoneSessionRef = { kind: 'remote', provider: 'acme-sandbox', sessionID: 'rs-1' };
  const remoteRow = (h: Awaited<ReturnType<typeof newHarness>>): void => {
    const rows: PhoneRow[] = [{ id: 'RS-1', kind: 'remote', name: 'rs-1', remote: true, statusChangedAt: 3, sessions: [session(made)] }];
    const layout = snapshot().layout.map((g) => ({ ...g, rows: [...g.rows, { id: 'RS-1', depth: 0 }] }));
    h.actions.onEvent({ event: 'sessions.changed', seq: 50, data: { layout, rows, removedRowIDs: [] } });
  };
  let h = await newHarness();
  let pending = h.actions.createRemote(remoteCreateParams(REPO, SANDBOX, MESSAGE, NO_EDITS));
  h.actions.closeSheet();
  h.actions.openSession(OTHER);
  h.last('remote.create').resolve({ session: made });
  await pending;
  remoteRow(h);
  assert.deepEqual(h.state().ui.route, { screen: 'session', ref: OTHER });
  assert.equal(h.state().ui.pendingOpen, null);
  h = await newHarness();
  pending = h.actions.createRemote(remoteCreateParams(REPO, SANDBOX, MESSAGE, NO_EDITS));
  h.actions.closeSheet();
  const other = h.showNew(OTHER_REPO);
  h.last('remote.create').resolve({ session: made });
  await pending;
  remoteRow(h);
  assert.deepEqual(h.state().ui.route, { screen: 'sessions' });
  assert.equal(h.sheet(), other);
  assert.equal(h.state().ui.toast, null);
});

test('createRemote sends nothing for a provider the loaded list does not offer, or a form Create would not send', async () => {
  const h = await newHarness({ providers: [CLOUD, SIGNED_OUT] });
  await h.actions.createRemote(remoteCreateParams(REPO, SANDBOX, MESSAGE, NO_EDITS));
  await h.actions.createRemote(remoteCreateParams(REPO, { ...SIGNED_OUT, available: true }, MESSAGE, NO_EDITS));
  await h.actions.createRemote(remoteCreateParams(REPO, CLOUD, '  ', NO_EDITS));
  await h.actions.createRemote(remoteCreateParams(REPO, CLOUD, MESSAGE, withFieldText(NO_EDITS, 'branch', ' ')));
  await h.actions.createRemote({ ...remoteCreateParams(REPO, CLOUD, MESSAGE, NO_EDITS), strings: { branch: 'main', size: 'Huge' } });
  await h.actions.createRemote(remoteCreateParams(REPO, CLOUD, MESSAGE, withFieldText(NO_EDITS, 'hours', '4.5')));
  assert.deepEqual(h.creates(), []);
  // No list loaded for the repo: nothing.
  const bare = await newHarness({ providers: null });
  await bare.actions.createRemote(remoteCreateParams(REPO, SANDBOX, MESSAGE, NO_EDITS));
  assert.deepEqual(bare.creates(), []);
});

test("a remote refusal shows the laptop's words in the sheet as they come", async () => {
  const h = await newHarness();
  const sheet = h.sheet();
  const pending = h.actions.createRemote(remoteCreateParams(REPO, SANDBOX, MESSAGE, NO_EDITS));
  h.last('remote.create').reject(new AppError('refused', 'The remote provider refused this. Check the laptop.'));
  await pending;
  assert.deepEqual(h.state().sheets.failed, { on: sheet, text: 'The remote provider refused this. Check the laptop.' });
  assert.equal(h.state().ui.toast, null);
});

test('remote.create params: every field that is not a switch in strings, trimmed, blank ones as ""; bools for every switch', () => {
  let edits = withFieldText(NO_EDITS, 'branch', '  release/1.2 \n');
  edits = withFieldText(edits, 'size', 'Large');
  edits = withFieldOn(edits, 'setup', false);
  edits = withFieldText(edits, 'hours', '');
  edits = withFieldText(edits, 'notes', '  Use the staging data.  ');
  const params = remoteCreateParams(REPO, CLOUD, ` ${MESSAGE}`, edits);
  assert.deepEqual(plainParams(params), {
    provider: 'acme-cloud', repoID: REPO, message: ` ${MESSAGE}`,
    strings: { branch: 'release/1.2', size: 'Large', hours: '', notes: 'Use the staging data.' }, bools: { setup: false },
  });
  assert.equal(remoteParamsReady(params, CLOUD), true);
  // A required field left blank holds Create.
  assert.equal(remoteParamsReady(remoteCreateParams(REPO, CLOUD, MESSAGE, withFieldText(NO_EDITS, 'branch', ' \t')), CLOUD), false);
  // A blank message holds it, unless the provider takes none, which gets "".
  assert.equal(remoteParamsReady(remoteCreateParams(REPO, SANDBOX, '​', NO_EDITS), SANDBOX), false);
  const silent = remoteCreateParams(REPO, SILENT, MESSAGE, NO_EDITS);
  assert.equal(silent.message, '');
  assert.equal(remoteParamsReady(silent, SILENT), true);
  assert.equal(remoteParamsReady({ ...silent, message: MESSAGE }, SILENT), false);
  // An unavailable provider never.
  assert.equal(remoteParamsReady(remoteCreateParams(REPO, SIGNED_OUT, MESSAGE, NO_EDITS), SIGNED_OUT), false);
  // A field named __proto__ is a field.
  const odd: PhoneProvider = { ...SANDBOX, fields: [{ name: '__proto__', type: 'string', required: true, prefill: 'x' }] };
  const oddParams = remoteCreateParams(REPO, odd, MESSAGE, NO_EDITS);
  assert.deepEqual(Object.keys(oddParams.strings), ['__proto__']);
  assert.equal(remoteParamsReady(oddParams, odd), true);
});

test("an enum choice goes exactly as the provider listed it, untrimmed, so Create sends it as the laptop compares it", () => {
  const padded: PhoneFormField = { name: 'size', type: 'enum', label: 'Machine size', required: true, values: [' Small', 'Large '], prefill: 'Large ' };
  const provider: PhoneProvider = { ...SANDBOX, fields: [padded, BRANCH] };
  // The prefill, picked by nobody.
  const prefilled = remoteCreateParams(REPO, provider, MESSAGE, NO_EDITS);
  assert.deepEqual(plain(prefilled.strings), { size: 'Large ', branch: 'main' });
  assert.equal(remoteParamsReady(prefilled, provider), true);
  // A choice the user picked, beside a text field, which is still trimmed.
  const picked = remoteCreateParams(REPO, provider, MESSAGE, withFieldText(withFieldText(NO_EDITS, 'size', ' Small'), 'branch', ' dev '));
  assert.deepEqual(plain(picked.strings), { size: ' Small', branch: 'dev' });
  assert.equal(remoteParamsReady(picked, provider), true);
  // A value that is only trimmed like one of them is no choice the field offers.
  assert.equal(remoteParamsReady({ ...picked, strings: { size: 'Small', branch: 'dev' } }, provider), false);
});

test('a cleared prefilled field goes as "", so the laptop does not fill its prefill back in', () => {
  const cmd: PhoneFormField = { name: 'cmd', type: 'string', required: false, prefill: 'make dev' };
  const provider: PhoneProvider = { ...SANDBOX, fields: [HOURS, cmd, { ...SIZE, required: false }] };
  let edits = withFieldText(NO_EDITS, 'hours', '');
  edits = withFieldText(edits, 'cmd', '   ');
  edits = withFieldText(edits, 'size', '');
  const params = remoteCreateParams(REPO, provider, MESSAGE, edits);
  assert.deepEqual(plain(params.strings), { hours: '', cmd: '', size: '' });
  assert.equal(remoteParamsReady(params, provider), true);
});

test('a field of a type the app does not know goes in strings, trimmed, as a text field does', () => {
  const due: PhoneFormField = { name: 'due', type: 'date', label: 'Due', required: true, prefill: '2026-12-01' };
  const provider: PhoneProvider = { ...SANDBOX, fields: [due] };
  assert.equal(fieldText(due, NO_EDITS), '2026-12-01');
  const params = remoteCreateParams(REPO, provider, MESSAGE, withFieldText(NO_EDITS, 'due', ' 2027-01-15 '));
  assert.deepEqual(plain(params.strings), { due: '2027-01-15' });
  assert.equal(remoteParamsReady(params, provider), true);
  assert.equal(remoteParamsReady(remoteCreateParams(REPO, provider, MESSAGE, withFieldText(NO_EDITS, 'due', ' ')), provider), false);
});

test('a number field takes a whole number, as the laptop reads one, or nothing: Create waits on any other text, and the field says why', () => {
  // Swift's `Int(_:)`: a plus sign or a minus sign or none, then ASCII digits, in 64 bits.
  for (const whole of ['4', '0', '-2', '007', '+4', '+0', '-0', '9223372036854775807', '+9223372036854775807', '-9223372036854775808']) {
    assert.equal(isWholeNumber(whole), true, whole);
  }
  for (const not of ['', '4.5', '4.0', '1e3', ' 4', '4 ', '+', '-', '++4', '+-4', '-+4', '4+', '\u0664', 'abc', '9223372036854775808', '+9223372036854775808']) {
    assert.equal(isWholeNumber(not), false, not);
  }
  const ready = (edits: typeof NO_EDITS): boolean => remoteParamsReady(remoteCreateParams(REPO, CLOUD, MESSAGE, edits), CLOUD);
  assert.equal(ready(withFieldText(NO_EDITS, 'hours', '-2')), true);
  assert.equal(ready(withFieldText(NO_EDITS, 'hours', '')), true);
  assert.equal(ready(withFieldText(NO_EDITS, 'hours', '4.5')), false);
  assert.equal(ready(withFieldText(NO_EDITS, 'hours', '1e3')), false);
  assert.equal(fieldProblem(HOURS, NO_EDITS), null);
  assert.equal(fieldProblem(HOURS, withFieldText(NO_EDITS, 'hours', '')), null);
  assert.equal(fieldProblem(HOURS, withFieldText(NO_EDITS, 'hours', '4.5')), WHOLE_NUMBER_TEXT);
  // Text the browser cannot read as a number gives "" with badInput; the field says why until it reads again.
  const bad = withFieldBadInput(withFieldText(NO_EDITS, 'hours', ''), 'hours', true);
  assert.equal(fieldProblem(HOURS, bad), WHOLE_NUMBER_TEXT);
  assert.equal(fieldProblem(HOURS, withFieldBadInput(bad, 'hours', false)), null);
  assert.equal(fieldProblem(BRANCH, withFieldBadInput(NO_EDITS, 'branch', true)), null);
  // A prefill that is not a whole number shows blank, and goes blank, as the number input shows it.
  const odd: PhoneFormField = { ...HOURS, prefill: 'four' };
  assert.equal(fieldText(odd, NO_EDITS), '');
  assert.deepEqual(plain(remoteCreateParams(REPO, { ...SANDBOX, fields: [odd] }, MESSAGE, NO_EDITS).strings), { hours: '' });
  // One the laptop reads as a whole number shows as one, trimmed and with no plus sign, which a
  // number input would not show, and goes so.
  for (const [prefill, shown] of [['+6', '6'], [' 6 ', '6'], ['\t+06\n', '06'], ['-6', '-6']]) {
    const field: PhoneFormField = { ...HOURS, prefill };
    assert.equal(fieldText(field, NO_EDITS), shown, prefill);
    const provider = { ...SANDBOX, fields: [field] };
    const params = remoteCreateParams(REPO, provider, MESSAGE, NO_EDITS);
    assert.deepEqual(plain(params.strings), { hours: shown }, prefill);
    assert.equal(remoteParamsReady(params, provider), true, prefill);
  }
});

test('a field shows its prefill: an enum only one of its values, a switch on for "true"', () => {
  assert.equal(fieldText(BRANCH, NO_EDITS), 'main');
  assert.equal(fieldText(NOTES, NO_EDITS), '');
  assert.equal(fieldText({ ...SIZE, prefill: 'Huge' }, NO_EDITS), '');
  assert.equal(fieldText(BRANCH, withFieldText(NO_EDITS, 'branch', '')), '');
  assert.equal(fieldOn(SETUP, NO_EDITS), true);
  assert.equal(fieldOn({ ...SETUP, prefill: undefined }, NO_EDITS), false);
  assert.equal(fieldOn(SETUP, withFieldOn(NO_EDITS, 'setup', false)), false);
  // A required enum with a prefill among its values offers no blank; otherwise the blank comes first.
  assert.deepEqual(enumChoices(SIZE), ['Small', 'Medium', 'Large']);
  assert.deepEqual(enumChoices({ ...SIZE, required: false }), ['', 'Small', 'Medium', 'Large']);
  assert.deepEqual(enumChoices({ ...SIZE, prefill: undefined }), ['', 'Small', 'Medium', 'Large']);
});

test("a provider's line: how many fields it adds, nothing else, or the laptop's reason", () => {
  assert.equal(providerDetail(CLOUD), '5 more fields');
  assert.equal(providerDetail({ ...SANDBOX, fields: [BRANCH] }), '1 more field');
  assert.equal(providerDetail(SANDBOX), 'Needs nothing else');
  assert.equal(providerDetail(SIGNED_OUT), 'Sign in to this provider on your laptop.');
  assert.equal(providerDetail({ ...SIGNED_OUT, reason: undefined }), null);
});
