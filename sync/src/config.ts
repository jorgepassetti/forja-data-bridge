// Carga y validación de config.json.
// La config NO contiene secretos: la contraseña del usuario robot llega por la variable de entorno
// FORJA_FIREBASE_PASSWORD (la pone run-sync.ps1 desde un archivo cifrado con DPAPI).
import { readFileSync } from 'node:fs';
import { dirname, isAbsolute, resolve } from 'node:path';

export interface JobConfig {
  name: string;
  collection: string;
  /** Archivos .qvd a leer (se concatenan), relativos a qvdFolder o absolutos. */
  files: string[];
  /** Archivos que usa la transformación como búsqueda (si cambian, se vuelve a procesar). */
  dependsOn: string[];
  /** Campos que forman el ID ("_origen" = nombre del archivo sin .qvd). */
  idFields: string[];
  /** Campos a copiar (por defecto todos). Se ignora si hay transform. */
  fields?: string[];
  /** "archivo.cjs#funcion" con la transformación por fila (relativo a config.json). */
  transform?: string;
  /**
   * "archivo.cjs#funcion" que arma los documentos a partir de todos los archivos (ej. resúmenes):
   * recibe el contexto y devuelve { id, data } por documento. Reemplaza a transform/idFields.
   */
  generator?: string;
  /** Parámetros libres para la transformación. */
  params: Record<string, unknown>;
  /** Tope de escrituras a Firestore por corrida (la carga inicial se completa en varias). */
  maxWritesPerRun: number;
  /** Borrar en Firestore los documentos que ya no salen de los archivos. */
  deleteMissing: boolean;
  /** Permitir borrar más del 50 % de los documentos en una corrida. */
  allowMassDelete: boolean;
  batchSize: number;
}

export interface Config {
  agentId: string;
  /** Zona horaria para interpretar las fechas de Qlik (que no tienen zona). */
  timezone?: string;
  /** Carpeta de los .qvd (ej. \\\\SERVIDOR\\QVD). */
  qvdFolder?: string;
  firebase: {
    projectId: string;
    databaseId: string;
    /** Web API key del proyecto (pública). */
    apiKey: string;
    /** Email del usuario robot (Firebase Auth, claim role 'sync'). */
    email: string;
    statusCollection: string;
  };
  stateDir: string;
  logDir: string;
  logRetentionDays: number;
  /** Cada corrida deja de escribir pasado este tiempo (la tarea de Windows corta a los 30 min). */
  maxRunMinutes: number;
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

const isRooted = (p: string) => isAbsolute(p) || /^\\\\/.test(p) || /^[A-Za-z]:[\\/]/.test(p);

export function parseConfig(raw: unknown, baseDir: string): Config {
  if (!raw || typeof raw !== 'object') throw new ConfigError('config.json no es un objeto JSON');
  const c = raw as Record<string, any>;
  const fb = req(c.firebase, 'firebase');
  const abs = (p: string) => (isRooted(p) ? p : resolve(baseDir, p));

  const jobsRaw = req(c.jobs, 'jobs');
  if (!Array.isArray(jobsRaw) || jobsRaw.length === 0) throw new ConfigError('"jobs" debe ser una lista con al menos un job');

  const names = new Set<string>();
  const jobs: JobConfig[] = jobsRaw.map((j: any, i: number) => {
    const where = `jobs[${i}]`;
    const name = req(j.name, `${where}.name`);
    if (!NAME_RE.test(name)) throw new ConfigError(`${where}.name solo admite letras, números, "_" y "-"`);
    if (names.has(name)) throw new ConfigError(`Job repetido: ${name}`);
    names.add(name);
    const collection = req(j.collection, `${where}.collection`);
    if (!validCollectionPath(collection)) throw new ConfigError(`${where}.collection no es una ruta de colección válida: ${collection}`);
    const batchSize = Number(j.batchSize ?? 500);
    if (!(batchSize >= 1 && batchSize <= 500)) throw new ConfigError(`${where}.batchSize debe estar entre 1 y 500 (límite de Firestore)`);
    const files = req(j.files, `${where}.files`);
    if (!Array.isArray(files) || !files.length) throw new ConfigError(`${where}.files debe ser una lista de archivos .qvd`);
    const REF = /^[^#]+#[A-Za-z_$][\w$]*$/;
    if (j.generator && !REF.test(j.generator)) throw new ConfigError(`${where}.generator debe tener la forma "archivo.cjs#funcion"`);
    const idFields = j.generator ? (j.idFields ?? []) : req(j.idFields, `${where}.idFields`);
    if (!Array.isArray(idFields) || (!j.generator && !idFields.length)) throw new ConfigError(`${where}.idFields debe ser una lista de campos`);
    if (j.transform && !REF.test(j.transform)) throw new ConfigError(`${where}.transform debe tener la forma "archivo.cjs#funcion"`);
    const [tFile, tFn] = j.transform ? String(j.transform).split('#') : [];
    const [gFile, gFn] = j.generator ? String(j.generator).split('#') : [];
    return {
      name,
      collection,
      files: files.map(String),
      dependsOn: (j.dependsOn ?? []).map(String),
      idFields: idFields.map(String),
      fields: j.fields,
      transform: j.transform ? `${abs(tFile)}#${tFn}` : undefined,
      generator: j.generator ? `${abs(gFile)}#${gFn}` : undefined,
      params: j.params ?? {},
      maxWritesPerRun: Number(j.maxWritesPerRun ?? 50000),
      deleteMissing: Boolean(j.deleteMissing),
      allowMassDelete: Boolean(j.allowMassDelete),
      batchSize,
    };
  });

  if (!c.qvdFolder && jobs.some((j) => [...j.files, ...j.dependsOn].some((f) => !isRooted(f)))) {
    throw new ConfigError('Falta "qvdFolder" (carpeta de los .qvd) en config.json');
  }

  const agentId = String(c.agentId ?? 'default');
  if (!NAME_RE.test(agentId)) throw new ConfigError('"agentId" solo admite letras, números, "_" y "-"');

  return {
    agentId,
    timezone: c.timezone,
    qvdFolder: c.qvdFolder ? String(c.qvdFolder) : undefined,
    firebase: {
      projectId: req(fb.projectId, 'firebase.projectId'),
      databaseId: fb.databaseId ?? '(default)',
      apiKey: req(fb.apiKey, 'firebase.apiKey'),
      email: req(fb.email, 'firebase.email'),
      statusCollection: fb.statusCollection ?? '_bridge',
    },
    stateDir: abs(c.stateDir ?? './state'),
    logDir: abs(c.logDir ?? './logs'),
    logRetentionDays: Number(c.logRetentionDays ?? 14),
    maxRunMinutes: Number(c.maxRunMinutes ?? 20),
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
