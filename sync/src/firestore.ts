// Cliente mínimo de Firestore por REST (sin firebase-admin).
// Motivo: el agente se distribuye como un único archivo .cjs que corre con un
// node.exe portable; firebase-admin/gRPC no se empaqueta bien y pesa mucho.
// Solo usa fetch y crypto nativos de Node.
import { createSign } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { withRetry, HttpError } from './retry.js';

export type FsValue = Record<string, unknown>;
export type FsFields = Record<string, FsValue>;

export type Write =
  | { kind: 'set'; path: string; data: Record<string, unknown> }
  | { kind: 'delete'; path: string };

const SCOPE = 'https://www.googleapis.com/auth/datastore';

// ---------- Conversión de valores JS -> formato REST de Firestore ----------

export function toValue(v: unknown, nested = false): FsValue {
  if (v === null || v === undefined) return { nullValue: null };
  if (typeof v === 'boolean') return { booleanValue: v };
  if (typeof v === 'bigint') return { integerValue: v.toString() };
  if (typeof v === 'number') {
    if (!Number.isFinite(v)) return { stringValue: String(v) };
    if (Number.isSafeInteger(v)) return { integerValue: String(v) };
    return { doubleValue: v };
  }
  if (typeof v === 'string') return { stringValue: v };
  if (v instanceof Date) return Number.isNaN(v.getTime()) ? { nullValue: null } : { timestampValue: v.toISOString() };
  if (Buffer.isBuffer(v)) return { bytesValue: v.toString('base64') };
  if (Array.isArray(v)) {
    // Firestore no admite arrays dentro de arrays: el interno se guarda como JSON.
    if (nested) return { stringValue: JSON.stringify(v) };
    return { arrayValue: { values: v.map((x) => toValue(x, true)) } };
  }
  if (typeof v === 'object') return { mapValue: { fields: toFields(v as Record<string, unknown>) } };
  return { stringValue: String(v) };
}

export function toFields(obj: Record<string, unknown>): FsFields {
  const out: FsFields = {};
  for (const [k, v] of Object.entries(obj)) out[k] = toValue(v);
  return out;
}

/** Convierte un valor de PostgreSQL (texto) en un ID de documento válido. */
export function toDocId(raw: string): string | null {
  const s = String(raw ?? '').trim();
  if (!s) return null;
  let id = s.replace(/%/g, '%25').replace(/\//g, '%2F');
  if (id === '.' || id === '..' || /^__.*__$/.test(id)) id = `id-${id}`;
  if (Buffer.byteLength(id, 'utf8') > 1500) return null;
  return id;
}

// ---------- Autenticación con service account (JWT -> access token) ----------

interface ServiceAccount {
  client_email: string;
  private_key: string;
  token_uri?: string;
  project_id?: string;
}

const b64url = (b: Buffer | string) => Buffer.from(b).toString('base64url');

export function buildJwt(sa: ServiceAccount, nowSec = Math.floor(Date.now() / 1000)): string {
  const header = b64url(JSON.stringify({ alg: 'RS256', typ: 'JWT' }));
  const payload = b64url(
    JSON.stringify({
      iss: sa.client_email,
      scope: SCOPE,
      aud: sa.token_uri ?? 'https://oauth2.googleapis.com/token',
      iat: nowSec,
      exp: nowSec + 3600,
    }),
  );
  const signature = createSign('RSA-SHA256').update(`${header}.${payload}`).sign(sa.private_key);
  return `${header}.${payload}.${b64url(signature)}`;
}

export function readServiceAccount(path: string): ServiceAccount {
  let sa: ServiceAccount;
  try {
    sa = JSON.parse(readFileSync(path, 'utf8').replace(/^﻿/, ''));
  } catch (e: any) {
    throw new Error(`No se pudo leer la service account (${path}): ${e.code ?? e.message}`);
  }
  if (!sa.client_email || !sa.private_key) throw new Error('El archivo de service account no tiene client_email/private_key');
  return sa;
}

// ---------- Cliente ----------

export interface FirestoreOptions {
  projectId: string;
  databaseId: string;
  serviceAccountPath?: string;
  /** host:puerto del emulador (o env FIRESTORE_EMULATOR_HOST). */
  emulatorHost?: string;
  timeoutMs?: number;
}

export class Firestore {
  private token: { value: string; exp: number } | null = null;
  private readonly baseUrl: string;
  private readonly root: string;
  private readonly emulator: boolean;
  private sa: ServiceAccount | null = null;

  constructor(private readonly opts: FirestoreOptions) {
    const emu = opts.emulatorHost ?? process.env.FIRESTORE_EMULATOR_HOST;
    this.emulator = Boolean(emu);
    this.baseUrl = emu ? `http://${emu}/v1` : 'https://firestore.googleapis.com/v1';
    this.root = `projects/${opts.projectId}/databases/${opts.databaseId}/documents`;
  }

  docName(path: string): string {
    return `${this.root}/${path}`;
  }

  private async getToken(): Promise<string> {
    if (this.emulator) return 'owner';
    if (this.token && this.token.exp - 60 > Date.now() / 1000) return this.token.value;
    if (!this.opts.serviceAccountPath) throw new Error('Falta firebase.serviceAccountPath en config.json');
    this.sa ??= readServiceAccount(this.opts.serviceAccountPath);
    const sa = this.sa;
    const res = await withRetry(() =>
      this.fetchJson(sa.token_uri ?? 'https://oauth2.googleapis.com/token', {
        method: 'POST',
        headers: { 'content-type': 'application/x-www-form-urlencoded' },
        body: new URLSearchParams({
          grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
          assertion: buildJwt(sa),
        }).toString(),
      }),
    ).catch((e) => {
      if (e instanceof HttpError && /invalid_grant/.test(e.body)) {
        throw new Error(
          'Google rechazó la service account (invalid_grant). Causas típicas: el reloj del servidor está desfasado ' +
            'más de unos minutos, o la clave fue revocada. Detalle: ' + e.body.slice(0, 300),
        );
      }
      throw e;
    });
    this.token = { value: res.access_token, exp: Date.now() / 1000 + Number(res.expires_in ?? 3600) };
    return this.token.value;
  }

  private async fetchJson(url: string, init: RequestInit): Promise<any> {
    const r = await fetch(url, { ...init, signal: AbortSignal.timeout(this.opts.timeoutMs ?? 30000) });
    const text = await r.text();
    if (!r.ok) throw new HttpError(r.status, text);
    return text ? JSON.parse(text) : {};
  }

  private async api(method: string, path: string, body?: unknown): Promise<any> {
    return withRetry(async () => {
      const token = await this.getToken();
      return this.fetchJson(`${this.baseUrl}/${path}`, {
        method,
        headers: { authorization: `Bearer ${token}`, 'content-type': 'application/json' },
        body: body === undefined ? undefined : JSON.stringify(body),
      });
    });
  }

  /** Escribe hasta 500 operaciones en un commit atómico. Reintentar es seguro (son idempotentes). */
  async commit(writes: Write[]): Promise<void> {
    if (writes.length === 0) return;
    if (writes.length > 500) throw new Error('Firestore admite como máximo 500 escrituras por commit');
    const body = {
      writes: writes.map((w) =>
        w.kind === 'delete'
          ? { delete: this.docName(w.path) }
          : {
              update: { name: this.docName(w.path), fields: toFields(w.data) },
              updateTransforms: [{ fieldPath: '_syncedAt', setToServerValue: 'REQUEST_TIME' }],
            },
      ),
    };
    await this.api('POST', `${this.root}:commit`, body);
  }

  /** Lee un documento (null si no existe). Usado por el comando "test". */
  async get(path: string): Promise<FsFields | null> {
    try {
      const encoded = this.docName(path).split('/').map(encodeURIComponent).join('/');
      const doc = await this.api('GET', encoded);
      return doc.fields ?? {};
    } catch (e) {
      if (e instanceof HttpError && e.status === 404) return null;
      throw e;
    }
  }
}
