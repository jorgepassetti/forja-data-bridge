// Carga y validación de config.json.
// La config NO contiene secretos: la contraseña de PostgreSQL llega por la
// variable de entorno PGPASSWORD (la pone run-sync.ps1 desde un archivo cifrado
// con DPAPI) y la service account es un archivo aparte con permisos restringidos.
import { readFileSync } from 'node:fs';
import { dirname, isAbsolute, resolve } from 'node:path';

export type JobMode = 'incremental' | 'snapshot';

export interface JobConfig {
  name: string;
  collection: string;
  mode: JobMode;
  /** SELECT base, sin ORDER BY / LIMIT / ";" final. El agente lo envuelve. */
  query: string;
  /** Columna única que pasa a ser el ID del documento en Firestore. */
  idColumn: string;
  /** Solo incremental: columna que crece cuando la fila cambia (ej: updated_at). */
  cursorColumn?: string;
  /** Solo incremental: desde dónde arrancar la primera vez (texto que PostgreSQL entienda). */
  initialCursor?: string;
  /** Solo snapshot: borrar en Firestore los documentos que ya no devuelve la consulta. */
  deleteMissing?: boolean;
  /** Solo snapshot: permitir borrar más del 50 % de los documentos en una corrida. */
  allowMassDelete?: boolean;
  batchSize: number;
  maxRowsPerRun: number;
}

export interface Config {
  agentId: string;
  timezone?: string;
  numericAs: 'number' | 'string';
  postgres: {
    host: string;
    port: number;
    database: string;
    user: string;
    ssl?: boolean | { rejectUnauthorized?: boolean };
    statementTimeoutMs: number;
  };
  firebase: {
    projectId: string;
    databaseId: string;
    serviceAccountPath?: string;
    statusCollection: string;
  };
  stateDir: string;
  logDir: string;
  logRetentionDays: number;
  jobs: JobConfig[];
}

const NAME_RE = /^[A-Za-z0-9_-]+$/;

export class ConfigError extends Error {}

function req<T>(value: T | undefined | null, path: string): T {
  if (value === undefined || value === null || value === '') throw new ConfigError(`Falta "${path}" en config.json`);
  return value;
}

function validCollectionPath(p: string): boolean {
  const parts = p.split('/');
  return parts.length % 2 === 1 && parts.every((s) => s.length > 0 && s !== '.' && s !== '..');
}

export function parseConfig(raw: unknown, baseDir: string): Config {
  if (!raw || typeof raw !== 'object') throw new ConfigError('config.json no es un objeto JSON');
  const c = raw as Record<string, any>;
  const pg = req(c.postgres, 'postgres');
  const fb = req(c.firebase, 'firebase');
  const abs = (p: string) => (isAbsolute(p) ? p : resolve(baseDir, p));

  const jobsRaw = req(c.jobs, 'jobs');
  if (!Array.isArray(jobsRaw) || jobsRaw.length === 0) throw new ConfigError('"jobs" debe ser una lista con al menos un job');

  const names = new Set<string>();
  const jobs: JobConfig[] = jobsRaw.map((j: any, i: number) => {
    const where = `jobs[${i}]`;
    const name = req(j.name, `${where}.name`);
    if (!NAME_RE.test(name)) throw new ConfigError(`${where}.name solo admite letras, números, "_" y "-"`);
    if (names.has(name)) throw new ConfigError(`Job repetido: ${name}`);
    names.add(name);
    const mode: JobMode = j.mode ?? (j.cursorColumn ? 'incremental' : 'snapshot');
    if (mode !== 'incremental' && mode !== 'snapshot') throw new ConfigError(`${where}.mode debe ser "incremental" o "snapshot"`);
    if (mode === 'incremental' && !j.cursorColumn) throw new ConfigError(`${where}: el modo incremental necesita "cursorColumn"`);
    const collection = req(j.collection, `${where}.collection`);
    if (!validCollectionPath(collection)) throw new ConfigError(`${where}.collection no es una ruta de colección válida: ${collection}`);
    const query = String(req(j.query, `${where}.query`)).trim().replace(/;+\s*$/, '');
    if (/;/.test(query)) throw new ConfigError(`${where}.query debe ser una sola sentencia SELECT`);
    if (!/^(select|with)\b/i.test(query)) throw new ConfigError(`${where}.query debe empezar con SELECT o WITH`);
    const batchSize = Number(j.batchSize ?? 500);
    if (!(batchSize >= 1 && batchSize <= 500)) throw new ConfigError(`${where}.batchSize debe estar entre 1 y 500 (límite de Firestore)`);
    return {
      name,
      collection,
      mode,
      query,
      idColumn: req(j.idColumn, `${where}.idColumn`),
      cursorColumn: j.cursorColumn,
      initialCursor: j.initialCursor,
      deleteMissing: Boolean(j.deleteMissing),
      allowMassDelete: Boolean(j.allowMassDelete),
      batchSize,
      maxRowsPerRun: Number(j.maxRowsPerRun ?? 20000),
    };
  });

  const agentId = String(c.agentId ?? 'default');
  if (!NAME_RE.test(agentId)) throw new ConfigError('"agentId" solo admite letras, números, "_" y "-"');

  return {
    agentId,
    timezone: c.timezone,
    numericAs: c.numericAs === 'string' ? 'string' : 'number',
    postgres: {
      host: req(pg.host, 'postgres.host'),
      port: Number(pg.port ?? 5432),
      database: req(pg.database, 'postgres.database'),
      user: req(pg.user, 'postgres.user'),
      ssl: pg.ssl,
      statementTimeoutMs: Number(pg.statementTimeoutMs ?? 120000),
    },
    firebase: {
      projectId: req(fb.projectId, 'firebase.projectId'),
      databaseId: fb.databaseId ?? '(default)',
      serviceAccountPath: fb.serviceAccountPath ? abs(fb.serviceAccountPath) : undefined,
      statusCollection: fb.statusCollection ?? '_bridge',
    },
    stateDir: abs(c.stateDir ?? './state'),
    logDir: abs(c.logDir ?? './logs'),
    logRetentionDays: Number(c.logRetentionDays ?? 14),
    jobs,
  };
}

export function loadConfig(path: string): Config {
  let text: string;
  try {
    text = readFileSync(path, 'utf8').replace(/^﻿/, ''); // tolera BOM (Notepad de Windows)
  } catch (e: any) {
    throw new ConfigError(`No se pudo leer ${path}: ${e.code ?? e.message}`);
  }
  let raw: unknown;
  try {
    raw = JSON.parse(text);
  } catch (e: any) {
    throw new ConfigError(`config.json no es JSON válido: ${e.message}`);
  }
  return parseConfig(raw, dirname(resolve(path)));
}
