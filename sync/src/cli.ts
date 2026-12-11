// Punto de entrada.  Uso:
//   node sync.cjs run      --config C:\ForjaDataBridge\config.json   (lo llama Task Scheduler)
//   node sync.cjs test     --config ...   prueba Postgres + Firebase + cada consulta, sin sincronizar
//   node sync.cjs dry-run  --config ...   lee la primera página de cada job y muestra qué escribiría
//   node sync.cjs reset    --config ... --job ventas   borra el estado local del job (resincroniza todo)
import { hostname } from 'node:os';
import { rmSync } from 'node:fs';
import { join } from 'node:path';
import { ConfigError, loadConfig, type Config } from './config.js';
import { Firestore } from './firestore.js';
import { Logger } from './log.js';
import { connect, incrementalPage, snapshotPage } from './postgres.js';
import { acquireLock } from './state.js';
import { JobRunner, type JobResult } from './sync.js';

const VERSION = '0.1.0';

function args(argv: string[]) {
  const [cmd = 'help', ...rest] = argv;
  const opts: Record<string, string> = {};
  for (let i = 0; i < rest.length; i++) {
    if (rest[i].startsWith('--')) opts[rest[i].slice(2)] = rest[i + 1]?.startsWith('--') ? 'true' : (rest[++i] ?? 'true');
  }
  return { cmd, opts };
}

function newFirestore(cfg: Config) {
  return new Firestore({
    projectId: cfg.firebase.projectId,
    databaseId: cfg.firebase.databaseId,
    serviceAccountPath: cfg.firebase.serviceAccountPath,
  });
}

async function writeStatus(fs: Firestore, cfg: Config, results: JobResult[], startedAt: Date) {
  const ok = results.every((r) => r.ok);
  const now = new Date();
  await fs.commit([
    {
      kind: 'set',
      path: `${cfg.firebase.statusCollection}/${cfg.agentId}`,
      data: {
        agentId: cfg.agentId,
        host: hostname(),
        version: VERSION,
        ok,
        lastRunAt: startedAt,
        durationMs: now.getTime() - startedAt.getTime(),
        ...(ok ? { lastSuccessAt: now } : {}),
        jobs: Object.fromEntries(results.map(({ job, ...r }) => [job, r])),
      },
    },
  ]);
}

async function cmdRun(cfg: Config, log: Logger, dryRun: boolean): Promise<number> {
  const release = acquireLock(cfg.stateDir);
  if (!release) {
    log.warn('Ya hay una sincronización en curso; esta ejecución se omite.');
    return 0;
  }
  const startedAt = new Date();
  try {
    const fs = newFirestore(cfg);
    const db = await connect(cfg);
    const results: JobResult[] = [];
    try {
      const runner = new JobRunner(cfg, db, fs, log);
      for (const job of cfg.jobs) {
        const r = await runner.run(job, { dryRun });
        results.push(r);
        const { job: _j, ...summary } = r;
        if (r.ok) log.info(`[${job.name}] ok`, summary);
        else log.error(`[${job.name}] falló`, summary);
      }
    } finally {
      await db.end().catch(() => {});
    }
    if (!dryRun) {
      try {
        await writeStatus(fs, cfg, results, startedAt);
      } catch (e: any) {
        log.error(`No se pudo escribir el estado en Firestore: ${e.message}`);
        return 1;
      }
    }
    return results.every((r) => r.ok) ? 0 : 1;
  } finally {
    release();
  }
}

async function cmdTest(cfg: Config, log: Logger): Promise<number> {
  let failures = 0;
  const step = async (name: string, fn: () => Promise<string | void>) => {
    try {
      const detail = await fn();
      log.info(`OK    ${name}${detail ? ' — ' + detail : ''}`);
    } catch (e: any) {
      failures++;
      log.error(`ERROR ${name} — ${e.message}`);
    }
  };

  let db: Awaited<ReturnType<typeof connect>> | null = null;
  await step(`PostgreSQL ${cfg.postgres.host}:${cfg.postgres.port}/${cfg.postgres.database} (usuario ${cfg.postgres.user})`, async () => {
    if (!process.env.PGPASSWORD) log.warn('PGPASSWORD no está definida (normal si el servidor usa trust/SSPI)');
    db = await connect(cfg);
    const { rows } = await db.query('SELECT version() AS v, current_setting($1) AS tz', ['TimeZone']);
    return `${String(rows[0].v).split(',')[0]} · TimeZone=${rows[0].tz}`;
  });

  for (const job of cfg.jobs) {
    await step(`consulta del job "${job.name}"`, async () => {
      if (!db) throw new Error('sin conexión a PostgreSQL');
      const q = job.mode === 'incremental' ? incrementalPage(job, null, 1) : snapshotPage(job, null, 1);
      const { rows, fields } = await db.query(q.text, q.values);
      return `${fields.length - (job.mode === 'incremental' ? 2 : 1)} columnas, ${rows.length ? 'devuelve filas' : 'sin filas'}`;
    });
  }
  if (db) await (db as any).end().catch(() => {});

  await step(`Firestore proyecto ${cfg.firebase.projectId}`, async () => {
    const fs = newFirestore(cfg);
    const path = `${cfg.firebase.statusCollection}/${cfg.agentId}-test`;
    await fs.commit([{ kind: 'set', path, data: { test: true, host: hostname(), at: new Date() } }]);
    const back = await fs.get(path);
    if (!back) throw new Error('se escribió pero no se pudo leer');
    await fs.commit([{ kind: 'delete', path }]);
    return 'escritura y lectura OK';
  });

  log.info(failures ? `${failures} prueba(s) fallaron` : 'Todo OK');
  return failures ? 1 : 0;
}

async function main(): Promise<number> {
  const { cmd, opts } = args(process.argv.slice(2));
  if (!['run', 'test', 'dry-run', 'reset'].includes(cmd)) {
    console.log(`forja-data-bridge sync ${VERSION}\nUso: sync.cjs <run|test|dry-run|reset> --config <ruta config.json> [--job nombre]`);
    return cmd === 'help' || cmd === '--help' ? 0 : 2;
  }
  const configPath = opts.config ?? join(process.cwd(), 'config.json');
  let cfg: Config;
  try {
    cfg = loadConfig(configPath);
  } catch (e: any) {
    console.error(e instanceof ConfigError ? `Config inválida: ${e.message}` : e);
    return 2;
  }
  // Para "timestamp without time zone": pg lo interpreta en la zona del proceso.
  if (cfg.timezone) process.env.TZ = cfg.timezone;

  const log = new Logger(cmd === 'run' ? cfg.logDir : null);
  if (cmd === 'run') log.cleanup(cfg.logRetentionDays);

  try {
    if (cmd === 'test') return await cmdTest(cfg, log);
    if (cmd === 'reset') {
      const jobs = opts.job ? [opts.job] : [];
      if (!jobs.length) throw new Error('Indicá --job <nombre>');
      for (const j of jobs) rmSync(join(cfg.stateDir, `${j}.json`), { force: true });
      log.info(`Estado de ${jobs.join(', ')} borrado: la próxima corrida resincroniza desde initialCursor`);
      return 0;
    }
    log.info(`Inicio ${cmd} (v${VERSION}, agente ${cfg.agentId})`);
    const code = await cmdRun(cfg, log, cmd === 'dry-run');
    log.info(`Fin ${cmd} (código ${code})`);
    return code;
  } catch (e: any) {
    log.error(`Error general: ${e?.message ?? e}`);
    return 1;
  }
}

main().then(
  (code) => process.exit(code),
  (e) => {
    console.error(e);
    process.exit(1);
  },
);
