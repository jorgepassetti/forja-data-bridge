// Conexión de solo lectura a PostgreSQL y armado de las consultas paginadas.
import pg from 'pg';
import type { Config, JobConfig } from './config.js';

export const quoteIdent = (name: string) => `"${name.replace(/"/g, '""')}"`;

/** Columnas internas que agrega el agente; se quitan antes de escribir en Firestore. */
export const CURSOR_COL = '__fdb_cursor';
export const ID_COL = '__fdb_id';

export interface PageQuery {
  text: string;
  values: unknown[];
}

/**
 * Modo incremental: paginación por (cursor, id) para no perder filas que
 * comparten el mismo valor de cursor en el borde de una página.
 * Los valores viajan como texto generado por el propio PostgreSQL (::text),
 * así no hay corrimientos de zona horaria con timestamp sin tz.
 */
export function incrementalPage(job: JobConfig, after: { value: string; id: string } | null, limit: number): PageQuery {
  const c = `q.${quoteIdent(job.cursorColumn!)}`;
  const id = `q.${quoteIdent(job.idColumn)}`;
  const values: unknown[] = [];
  let where = `${c} IS NOT NULL`;
  if (after) {
    values.push(after.value, after.id);
    where += ` AND ${c} >= $1 AND (${c} > $1 OR ${id} > $2)`;
  } else if (job.initialCursor) {
    values.push(job.initialCursor);
    where += ` AND ${c} >= $1`;
  }
  values.push(limit);
  return {
    text:
      `SELECT q.*, ${c}::text AS ${CURSOR_COL}, ${id}::text AS ${ID_COL} ` +
      `FROM (${job.query}) q WHERE ${where} ORDER BY ${c}, ${id} LIMIT $${values.length}`,
    values,
  };
}

/** Modo snapshot: recorre toda la consulta paginando por id. */
export function snapshotPage(job: JobConfig, afterId: string | null, limit: number): PageQuery {
  const id = `q.${quoteIdent(job.idColumn)}`;
  const values: unknown[] = [];
  let where = `${id} IS NOT NULL`;
  if (afterId !== null) {
    values.push(afterId);
    where += ` AND ${id} > $1`;
  }
  values.push(limit);
  return {
    text: `SELECT q.*, ${id}::text AS ${ID_COL} FROM (${job.query}) q WHERE ${where} ORDER BY ${id} LIMIT $${values.length}`,
    values,
  };
}

let parsersSet = false;
function setTypeParsers(numericAs: 'number' | 'string') {
  if (parsersSet) return;
  parsersSet = true;
  if (numericAs === 'number') {
    // numeric/decimal -> número JS (suficiente para importes; ver docs/architecture.md)
    pg.types.setTypeParser(1700, (v) => parseFloat(v));
    // bigint -> número si entra seguro, si no texto
    pg.types.setTypeParser(20, (v) => {
      const n = Number(v);
      return Number.isSafeInteger(n) ? n : v;
    });
  }
}

export async function connect(cfg: Config): Promise<pg.Client> {
  setTypeParsers(cfg.numericAs);
  if (!cfg.postgres) throw new Error('Falta la sección "postgres" en config.json');
  const client = new pg.Client({
    host: cfg.postgres.host,
    port: cfg.postgres.port,
    database: cfg.postgres.database,
    user: cfg.postgres.user,
    password: process.env.PGPASSWORD, // la inyecta run-sync.ps1; nunca va en config.json
    ssl: cfg.postgres!.ssl as any,
    application_name: 'forja-data-bridge',
    connectionTimeoutMillis: 15000,
  });
  await client.connect();
  // Sesión de solo lectura: aunque el usuario tuviera permisos de escritura,
  // cualquier INSERT/UPDATE/DELETE falla.
  await client.query('SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY');
  await client.query(`SET statement_timeout = ${Math.max(1000, Math.floor(cfg.postgres!.statementTimeoutMs))}`);
  return client;
}
