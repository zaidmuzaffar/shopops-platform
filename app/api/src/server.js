// Entry point: start HTTP, connect to storage, and shut down gracefully.
const config = require('./config');
const log = require('./logger');
const { createStore } = require('./store');
const { createApp } = require('./app');
const { initStore } = require('./startup');

async function main() {
  const store = createStore(config.databaseUrl);
  const { server, state } = createApp({ store, config });

  // Graceful shutdown: Kubernetes sends SIGTERM before stopping a pod.
  // Stop taking new traffic, finish current requests, close the DB, then exit.
  // Set up first, so a pod that is still waiting for the database also stops cleanly.
  const shutdown = (signal) => {
    if (state.shuttingDown) return;
    state.shuttingDown = true;
    log.info('shutting down', { signal });
    server.close(async () => { await store.close(); log.info('bye'); process.exit(0); });
    setTimeout(() => process.exit(1), 10000).unref();
  };
  process.on('SIGTERM', () => shutdown('SIGTERM'));
  process.on('SIGINT', () => shutdown('SIGINT'));

  // Answer at once: /healthz says the process is alive, /readyz stays 503 until the
  // database is set up (state.ready), so no traffic arrives before that.
  server.listen(config.port, () => {
    log.info('api started', { port: config.port, store: config.databaseUrl ? 'postgres' : 'memory', version: config.version });
  });

  // In Docker and Kubernetes the database may start after the API, or be down for a while.
  await initStore(store, state, { log });
}

main();
