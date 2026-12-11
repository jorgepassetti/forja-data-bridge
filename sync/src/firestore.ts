// Cliente mínimo de Firestore por REST (sin firebase-admin).
// Motivo: el agente se distribuye como un único archivo .cjs que corre con un
// node.exe portable; firebase-admin/gRPC no se empaqueta bien y pesa mucho.
// Entra como el usuario robot de Firebase Auth (email + contraseña): las reglas de Firestore
// se aplican, así que solo puede escribir lo que ellas permiten (erp_* y _bridge).
// Solo usa fetch nativo de Node.
import { withRetry, HttpError } from './retry.js';

export type FsValue = Record<string, unknown>;
export type FsFields = Record<string, FsValue>;

export type Write =
  | { kind: 'set'; path: string; data: Record<string, unknown> }
  | { kind: 'delete'; path: string };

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

/** Convierte un texto en un ID de documento válido. */
export function toDocId(raw: string): string | null {
  const s = String(raw ?? '').trim();
  if (!s) return null;
  let id = s.replace(/%/g, '%25').replace(/\//g, '%2F');
  if (id === '.' || id === '..' || /^__.*__$/.test(id)) id = `id-${id}`;
  if (Buffer.byteLength(id, 'utf8') > 1500) return null;
  return id;
}

// ---------- Cliente ----------

export interface FirestoreOptions {
  projectId: string;
  databaseId: string;
  /** Web API key del proyecto (es pública: va en la app web). */
  apiKey: string;
  /** Usuario robot. */
  email: string;
  password?: string;
  /** host:puerto de los emuladores (o env FIRESTORE_EMULATOR_HOST / FIREBASE_AUTH_EMULATOR_HOST). */
  emulatorHost?: string;
  authEmulatorHost?: string;
  timeoutMs?: number;
}

export class Firestore {
  private token: { value: string; exp: number } | null = null;
  private readonly baseUrl: string;
  private readonly root: string;
  private readonly authUrl: string;

  constructor(private readonly opts: FirestoreOptions) {
    const emu = opts.emulatorHost ?? process.env.FIRESTORE_EMULATOR_HOST;
    const authEmu = opts.authEmulatorHost ?? process.env.FIREBASE_AUTH_EMULATOR_HOST;
    this.authUrl = authEmu ? `http://${authEmu}/identitytoolkit.googleapis.com/v1` : 'https://identitytoolkit.googleapis.com/v1';
    this.baseUrl = emu ? `http://${emu}/v1` : 'https://firestore.googleapis.com/v1';
    this.root = `projects/${opts.projectId}/databases/${opts.databaseId}/documents`;
  }

  docName(path: string): string {
    return `${this.root}/${path}`;
  }

  /** ID token del robot (vale 1 hora; se renueva entrando de nuevo). */
  private async getToken(): Promise<string> {
    if (this.token && this.token.exp - 120 > Date.now() / 1000) return this.token.value;
    const { apiKey, email, password } = this.opts;
    if (!apiKey || !email) throw new Error('Faltan firebase.apiKey y firebase.email en config.json');
    if (!password) throw new Error('Falta la contraseña del usuario robot (la pone run-sync.ps1; reinstalar o usar install-sync.ps1 -CambiarClave)');
    const res = await withRetry(() =>
      this.fetchJson(`${this.authUrl}/accounts:signInWithPassword?key=${encodeURIComponent(apiKey)}`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ email, password, returnSecureToken: true }),
      }),
    ).catch((e) => {
      if (e instanceof HttpError && e.status === 400) {
        const code = /"message":\s*"([A-Z_]+)/.exec(e.body)?.[1] ?? 'desconocido';
        const motivos: Record<string, string> = {
          INVALID_LOGIN_CREDENTIALS: 'email o contraseña incorrectos (¿se regeneró la contraseña? usar install-sync.ps1 -CambiarClave)',
          INVALID_PASSWORD: 'contraseña incorrecta (usar install-sync.ps1 -CambiarClave)',
          EMAIL_NOT_FOUND: 'el usuario robot no existe (crearlo con npm run seed:sync-user en el repo del CRM)',
          USER_DISABLED: 'el usuario robot está deshabilitado en Firebase',
          TOO_MANY_ATTEMPTS_TRY_LATER: 'demasiados intentos fallidos; Firebase lo bloqueó por un rato',
        };
        throw new Error(`Firebase rechazó el login del usuario robot ${email}: ${motivos[code] ?? code}`);
      }
      if (e instanceof HttpError && e.status === 403 && /API key|API_KEY/i.test(e.body)) {
        throw new Error('Firebase rechazó la apiKey de config.json (revisar firebase.apiKey)');
      }
      throw e;
    });
    this.token = { value: res.idToken, exp: Date.now() / 1000 + Number(res.expiresIn ?? 3600) };
    return this.token.value;
  }

  private async fetchJson(url: string, init: RequestInit): Promise<any> {
    const r = await fetch(url, { ...init, signal: AbortSignal.timeout(this.opts.timeoutMs ?? 30000) });
    const text = await r.text();
    if (!r.ok) throw new HttpError(r.status, text);
    return text ? JSON.parse(text) : {};
  }

  private async api(method: string, path: string, body?: unknown): Promise<any> {
    const token = await this.getToken();
    return withRetry(() =>
      this.fetchJson(`${this.baseUrl}/${path}`, {
        method,
        headers: { authorization: `Bearer ${token}`, 'content-type': 'application/json' },
        body: body === undefined ? undefined : JSON.stringify(body),
      }),
    ).catch((e) => {
      if (e instanceof HttpError && e.status === 403) {
        throw new Error(
          'Firestore no le da permiso al usuario robot. Revisar que tenga el claim role "sync" ' +
            '(npm run seed:sync-user) y que las reglas con erp_*/_bridge estén desplegadas. Detalle: ' + e.body.slice(0, 200),
        );
      }
      throw e;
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
