// Set up the database before the API reports ready, and keep trying until it works.
//
// The pause between tries grows (2 s, 4 s, 8 s) and then stays at 10 s, so a database that
// comes back is found within 10 seconds. The API used to exit after 10 failed tries instead.
// Kubernetes then restarts the pod with a growing wait of its own (CrashLoopBackOff, up to
// 5 minutes), so after an outage the API could stay down long after the database was back
// (game day 2026-12-05: one pod returned 90 s after the database).
//
// The HTTP server already runs while this waits: /healthz answers, so Kubernetes does not
// restart the pod, and /readyz says 503 until state.ready is true, so no traffic arrives.
async function initStore(store, state, { log, sleep = (ms) => new Promise((r) => setTimeout(r, ms)), maxPauseMs = 10000 }) {
  for (let attempt = 1, pause = 2000; !state.shuttingDown; attempt++, pause = Math.min(pause * 2, maxPauseMs)) {
    try {
      await store.init();
      state.ready = true;
      log.info('database ready', { attempt });
      return true;
    } catch (err) {
      log.warn('database not ready, retrying', { attempt, retryInSeconds: pause / 1000, error: err.message });
      await sleep(pause);
    }
  }
  return false; // shutting down: stop trying
}

module.exports = { initStore };
