import { test } from 'node:test';
import assert from 'node:assert/strict';

import { OpenRequests } from '../../openRequest.js';

test('nothing is held at first', () => {
  const opens = new OpenRequests();
  assert.equal(opens.held(), null);
  assert.equal(opens.forFrame(), null);
  assert.equal(opens.answer(1, 'opened', 'L1'), 'ignored');
});

test('IDs count up from 1 across requests, and a new request replaces the held one', () => {
  const opens = new OpenRequests();
  const first = opens.begin('W1', 'T1');
  assert.equal(first.id, 1);
  assert.deepEqual(opens.forFrame(), { id: 1, worktree: 'W1', terminal: 'T1' });
  const second = opens.begin('W2', null);
  assert.equal(second.id, 2);
  assert.deepEqual(opens.forFrame(), { id: 2, worktree: 'W2', terminal: null });
  opens.end();
  assert.equal(opens.begin('W3', null).id, 3, 'an ended request does not reset the count');
});

test('an answer with an old ID is ignored, and the held request is unchanged', () => {
  const opens = new OpenRequests();
  opens.begin('W1', null);
  opens.begin('W2', null);
  for (const result of /** @type {const} */ (['opened', 'missing', 'cancelled'])) {
    assert.equal(opens.answer(1, result, 'L1'), 'ignored', result);
  }
  assert.equal(opens.answer(3, 'opened', 'L1'), 'ignored', 'nor one with an ID not yet handed out');
  const held = opens.held();
  assert.equal(held?.id, 2);
  assert.equal(held?.worktree, 'W2');
  assert.deepEqual([...(held?.tried ?? [])], []);
});

test('missing keeps the request and records each laptop that answered it', () => {
  const opens = new OpenRequests();
  opens.begin('W', 'T');
  assert.equal(opens.answer(1, 'missing', 'L1'), 'missing');
  assert.deepEqual(opens.forFrame(), { id: 1, worktree: 'W', terminal: 'T' });
  assert.equal(opens.answer(1, 'missing', 'L2'), 'missing');
  assert.equal(opens.answer(1, 'missing', 'L1'), 'missing');
  assert.deepEqual([...(opens.held()?.tried ?? [])].sort(), ['L1', 'L2']);
  // A later answer from the laptop that has it still ends the request.
  assert.equal(opens.answer(1, 'opened', 'L3'), 'done');
  assert.equal(opens.held(), null);
});

test('opened and cancelled end the request', () => {
  for (const result of /** @type {const} */ (['opened', 'cancelled'])) {
    const opens = new OpenRequests();
    opens.begin('W', null);
    assert.equal(opens.answer(1, result, 'L1'), 'done', result);
    assert.equal(opens.held(), null, result);
    assert.equal(opens.forFrame(), null, result);
    assert.equal(opens.answer(1, result, 'L1'), 'ignored', `${result} twice`);
  }
});

test('end drops the held request', () => {
  const opens = new OpenRequests();
  opens.begin('W', null);
  opens.end();
  assert.equal(opens.held(), null);
  assert.equal(opens.forFrame(), null);
  assert.equal(opens.answer(1, 'missing', 'L1'), 'ignored');
});

test('a new request starts with no tried laptops', () => {
  const opens = new OpenRequests();
  opens.begin('W1', null);
  opens.answer(1, 'missing', 'L1');
  assert.deepEqual([...opens.begin('W2', null).tried], []);
});

test('held returns a copy: changing it changes nothing held', () => {
  const opens = new OpenRequests();
  opens.begin('W', null);
  const held = /** @type {any} */ (opens.held());
  held.worktree = 'X';
  held.tried.add('L9');
  assert.equal(opens.held()?.worktree, 'W');
  assert.deepEqual([...(opens.held()?.tried ?? [])], []);
});

test('an ID that fails the link rule is refused', () => {
  const opens = new OpenRequests();
  assert.throws(() => opens.begin('a<b', null), RangeError);
  assert.throws(() => opens.begin('', null), RangeError);
  assert.throws(() => opens.begin('W', 'bad id'), RangeError);
  assert.equal(opens.held(), null);
  assert.equal(opens.begin('W', null).id, 1, 'a refused request takes no ID');
});
