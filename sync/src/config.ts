// Carga y validación de config.json.
// La config NO contiene secretos: la contraseña de PostgreSQL llega por la
// variable de entorno PGPASSWORD (la pone run-sync.ps1 desde un archivo cifrado
// con DPAPI) y la service account es un archivo aparte con permisos restringidos.
import { readFileSync } from 'node:fs';
import { dirname, isAbsolute, resolve } from 'node:path';

export type JobMode = 'incremental' | 'snapshot';
export type JobSource = 'postgres' | 'qvd';

export interface JobConfig {
  name: string;
  collection: string;
  source: JobSource;
  mode: JobMode;
  /** postgres: SELECT base, sin ORDER BY / LIMIT / ";" final. El agente lo envuelve. */
  query: string;
  /** postgres: columna única que pasa a ser el ID del documento en Firestore. */
  idColumn: string;
  /** qvd: archivos a leer (se concatenan), relativos a qvdFolder o absolutos. */
  files: string[];
  /** qvd: archivos que usa la transformación como búsqueda (si cambian, se vuelve a procesar). */
  dependsOn: string[];
  /** qvd: campos que forman el ID ("_origen" = nombre del archivo sin .qvd). */
  idFields: string[];
  /** qvd: campos a copiar (por defecto todos). Se ignora si hay transform. */
  fields?: string[];
  /** qvd: "archivo.cjs#funcion" con la transformación por fila (relativo a config.json). */
  transform?: string;
  /** Parámetros libres para la transformación. */
  params: Record<string, unknown>;
  /** Tope de escrituras a Firestore por corrida (la carga inicial se completa en varias). */
  maxWritesPerRun: number;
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
  /** Carpeta de los .qvd (ej. \\\\SERVIDOR\\QVD o Z:\\QVD). */
  qvdFolder?: string;
  postgres?: {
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
  const fb = req(c.firebase, 'firebase');
  const abs = (p: string) => (isAbsolute(p) || /^\\\\/.test(p) ? p : resolve(baseDir, p));

  const jobsRaw = req(c.jobs, 'jobs');
  if (!Array.isArray(jobsRaw) || jobsRaw.length === 0) throw new ConfigError('"jobs" debe ser una lista con al menos un job');

  const names = new Set<string>();
  const jobs: JobConfig[] = jobsRaw.map((j: any, i: number) => {
    const where = `jobs[${i}]`;
    const name = req(j.name, `${where}.name`);
    if (!NAME_RE.test(name)) throw new ConfigError(`${where}.name solo admite letras, números, "_" y "-"`);
    if (names.has(name)) throw new ConfigError(`Job repetido: ${name}`);
    names.add(name);
    const source: JobSource = j.source ?? (j.files ? 'qvd' : 'postgres');
    if (source !== 'postgres' && source !== 'qvd') throw new ConfigError(`${where}.source debe ser "postgres" o "qvd"`);
    const collection = req(j.collection, `${where}.collection`);
    if (!validCollectionPath(collection)) throw new ConfigError(`${where}.collection no es una ruta de colección válida: ${collection}`);
    const batchSize = Number(j.batchSize ?? 500);
    if (!(batchSize >= 1 && batchSize <= 500)) throw new ConfigError(`${where}.batchSize debe estar entre 1 y 500 (límite de Firestore)`);
    const common = {
      name,
      collection,
      source,
      deleteMissing: Boolean(j.deleteMissing),
      allowMassDelete: Boolean(j.allowMassDelete),
      batchSize,
      params: j.params ?? {},
      maxWritesPerRun: Number(j.maxWritesPerRun ?? 50000),
    };

    if (source === 'qvd') {
      const files = req(j.files, `${where}.files`);
      if (!Array.isArray(files) || !files.length) throw new ConfigError(`${where}.files debe ser una lista de archivos .qvd`);
      const idFields = req(j.idFields, `${where}.idFields`);
      if (!Array.isArray(idFields) || !idFields.length) throw new ConfigError(`${where}.idFields debe ser una lista de campos`);
      if (j.transform && !/^[^#]+#[A-Za-z_$][\w$]*$/.test(j.transform)) throw new ConfigError(`${where}.transform debe tener la forma "archivo.cjs#funcion"`);
      return {
        ...common,
        mode: 'snapshot' as JobMode,
        query: '',
        idColumn: '',
        files: files.map(String),
        dependsOn: (j.dependsOn ?? []).map(String),
        idFields: idFields.map(String),
        fields: j.fields,
        transform: j.transform ? abs(String(j.transform).split('#')[0]) + '#' + String(j.transform).split('#')[1] : undefined,
        maxRowsPerRun: Number(j.maxRowsPerRun ?? Number.MAX_SAFE_INTEGER),
      };
    }

    const mode: JobMode = j.mode ?? (j.cursorColumn ? 'incremental' : 'snapshot');
    if (mode !== 'incremental' && mode !== 'snapshot') throw new ConfigError(`${where}.mode debe ser "incremental" o "snapshot"`);
    if (mode === 'incremental' && !j.cursorColumn) throw new ConfigError(`${where}: el modo incremental necesita "cursorColumn"`);
    const query = String(req(j.query, `${where}.query`)).trim().replace(/;+\s*$/, '');
    if (/;/.test(query)) throw new ConfigError(`${where}.query debe ser una sola sentencia SELECT`);
    if (!/^(select|with)\b/i.test(query)) throw new ConfigError(`${where}.query debe empezar con SELECT o WITH`);
    return {
      ...common,
      mode,
      query,
      idColumn: req(j.idColumn, `${where}.idColumn`),
      cursorColumn: j.cursorColumn,
      initialCursor: j.initialCursor,
      files: [],
      dependsOn: [],
      idFields: [],
      maxRowsPerRun: Number(j.maxRowsPerRun ?? 20000),
    };
  });

  const usaPg = jobs.some((j) => j.source === 'postgres');
  const usaQvd = jobs.some((j) => j.source === 'qvd');
  const pg = usaPg ? req(c.postgres, 'postgres') : c.postgres;
  if (usaQvd && !c.qvdFolder && jobs.some((j) => j.source === 'qvd' && j.files.some((f) => !isAbsolute(f) && !/^\\\\/.test(f)))) {
    throw new ConfigError('Falta "qvdFolder" (carpeta de los .qvd) en config.json');
  }

  const agentId = String(c.agentId ?? 'default');
  if (!NAME_RE.test(agentId)) throw new ConfigError('"agentId" solo admite letras, números, "_" y "-"');

  return {
    agentId,
    timezone: c.timezone,
    numericAs: c.numericAs === 'string' ? 'string' : 'number',
    qvdFolder: c.qvdFolder ? String(c.qvdFolder) : undefined,
    postgres: pg
      ? {
          host: req(pg.host, 'postgres.host'),
          port: Number(pg.port ?? 5432),
          database: req(pg.database, 'postgres.database'),
          user: req(pg.user, 'postgres.user'),
          ssl: pg.ssl,
          statementTimeoutMs: Number(pg.statementTimeoutMs ?? 120000),
        }
      : undefined,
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
