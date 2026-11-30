import { loadConfig } from './config.js';
import { CallSweeper } from './domain/call-sweeper.js';
import { createDb } from './lib/db.js';
import { configureLogMirror, createLogger } from './lib/logger.js';
import { LogStore } from './lib/log-store.js';
import { createRedis } from './lib/redis.js';
import { createContext } from './http/context.js';
import { buildServer } from './http/server.js';
import { startTracing } from './lib/tracing.js';

async function main() {
  const config = loadConfig();
  const db = createDb(config.DATABASE_URL);
  const redis = createRedis(config.REDIS_URL);

  // The log store and its Pino mirror are wired before any other component so
  // startup itself is visible in the dashboard.
  const logs = new LogStore(redis, {
    retentionSeconds: config.LOG_RETENTION_SECONDS,
    maxEntries: config.LOG_MAX_ENTRIES,
    enabled: config.LOG_BUFFER_ENABLED,
  });
  logs.start();
  configureLogMirror(logs, 'rest');

  const logger = createLogger(config, 'rest');
  const tracing = await startTracing(config, 'rest');

  const ctx = createContext(config, db, redis, logs);
  await ctx.notifications.initialize();

  logger.info(
    {
      livekit_enabled: ctx.livekit.enabled,
      livekit_url: config.LIVEKIT_URL,
      livekit_public_url: config.LIVEKIT_PUBLIC_URL,
    },
    'LiveKit calling status',
  );
  if (
    config.NODE_ENV === 'production' &&
    ctx.livekit.enabled &&
    /(?:^|\/\/)(?:10\.0\.2\.2|localhost|127\.0\.0\.1)(?::|\/|$)/i.test(config.LIVEKIT_PUBLIC_URL)
  ) {
    logger.warn(
      { livekit_public_url: config.LIVEKIT_PUBLIC_URL },
      'LIVEKIT_PUBLIC_URL points to a loopback/emulator address in production; physical devices will not be able to connect',
    );
  }

  const callSweeper = new CallSweeper(ctx.callSignaling, createLogger(config, 'call-sweeper'));
  callSweeper.start();

  const app = buildServer(ctx, logger);

  await app.listen({ host: config.REST_HOST, port: config.REST_PORT });

  const shutdown = async (signal: string) => {
    logger.info({ signal }, 'shutting down');
    callSweeper.stop();
    // Fail readiness first so the load balancer drains traffic during a rolling
    // deploy; Fastify then finishes in-flight requests before we close pools.
    await app.close();
    await logs.stop();
    await ctx.broker.close();
    await ctx.scylla?.close();
    await tracing?.shutdown();
    await db.end();
    redis.disconnect();
    process.exit(0);
  };

  process.on('SIGINT', () => void shutdown('SIGINT'));
  process.on('SIGTERM', () => void shutdown('SIGTERM'));
}

main().catch((error) => {
  console.error('REST server failed to start', error);
  process.exit(1);
});
