// Resilience tests from the game day of 2026-12-05.
// When the database went down, the API crashed and Kubernetes put it in CrashLoopBackOff;
// after the database came back, one pod still waited 90 s for its next restart.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { EventEmitter } = require('node:events');
const { PostgresStore, MemoryStore } = require('../src/store');
const { initStore } = require('../src/startup');
const { createApp } = require('../src/app');

const quiet = { info() {}, warn() {} };

test('a broken idle database connection is logged, not fatal', () => {
  // Stands in for pg's Pool. Like any EventEmitter, it throws on an 'error' event
  // that nobody listens to: that is what crashed the API.
  class FakePool extends EventEmitter {}
  const store = new PostgresStore('postgres://unused', { Pool: FakePool, log: quiet });
  assert.doesNotThrow(() =>
    store.pool.emit('error', new Error('terminating connection due to administrator command')));
});

test('keeps trying the database instead of giving up', async () => {
  let calls = 0;
  const store = { init: async () => { if (++calls < 15) throw new Error('connect ECONNREFUSED'); } };
  const state = { ready: false, shuttingDown: false };
  const pauses = [];

  const ok = await initStore(store, state, { log: quiet, sleep: async (ms) => { pauses.push(ms); } });

  assert.equal(ok, true);
  assert.equal(state.ready, true);
  assert.equal(calls, 15);                                  // the old code exited after 10 tries
  assert.deepEqual(pauses.slice(0, 4), [2000, 4000, 8000, 10000]);
  assert.ok(pauses.every((ms) => ms <= 10000), 'a database that comes back is found within 10 s');
});

test('stops trying when the API is shutting down', async () => {
  const store = { init: async () => { throw new Error('connect ECONNREFUSED'); } };
  const state = { ready: false, shuttingDown: false };

  const ok = await initStore(store, state, { log: quiet, sleep: async () => { state.shuttingDown = true; } });

  assert.equal(ok, false);
  assert.equal(state.ready, false);
});

test('while the database is not set up, /healthz answers and /readyz says 503', async () => {
  const store = new MemoryStore();
  let failures = 2;
  store.init = async () => { if (failures-- > 0) throw new Error('connect ECONNREFUSED'); };
  const { server, state } = createApp({ store, config: { version: 'test', webDir: '' } });
  await new Promise((r) => server.listen(0, r));
  const base = `http://127.0.0.1:${server.address().port}`;
  try {
    assert.equal((await fetch(base + '/healthz')).status, 200);   // alive: Kubernetes keeps the pod
    assert.equal((await fetch(base + '/readyz')).status, 503);    // not ready: no traffic yet
    await initStore(store, state, { log: quiet, sleep: async () => {} });
    assert.equal((await fetch(base + '/readyz')).status, 200);
  } finally {
    await new Promise((r) => server.close(r));
  }
});
