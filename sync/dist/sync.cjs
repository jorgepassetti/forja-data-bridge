"use strict";

// src/cli.ts
var import_node_os = require("node:os");
var import_node_fs5 = require("node:fs");
var import_node_path5 = require("node:path");

// src/config.ts
var import_node_fs = require("node:fs");
var import_node_path = require("node:path");
var NAME_RE = /^[A-Za-z0-9_-]+$/;
var ConfigError = class extends Error {
};
function req(value, path) {
  if (value === void 0 || value === null || value === "") throw new ConfigError(`Falta "${path}" en config.json`);
  return value;
}
function validCollectionPath(p) {
  const parts = p.split("/");
  return parts.length % 2 === 1 && parts.every((s) => s.length > 0 && s !== "." && s !== "..");
}
var isRooted = (p) => (0, import_node_path.isAbsolute)(p) || /^\\\\/.test(p) || /^[A-Za-z]:[\\/]/.test(p);
function parseConfig(raw, baseDir) {
  if (!raw || typeof raw !== "object") throw new ConfigError("config.json no es un objeto JSON");
  const c = raw;
  const fb = req(c.firebase, "firebase");
  const abs = (p) => isRooted(p) ? p : (0, import_node_path.resolve)(baseDir, p);
  const jobsRaw = req(c.jobs, "jobs");
  if (!Array.isArray(jobsRaw) || jobsRaw.length === 0) throw new ConfigError('"jobs" debe ser una lista con al menos un job');
  const names = /* @__PURE__ */ new Set();
  const jobs = jobsRaw.map((j, i) => {
    const where = `jobs[${i}]`;
    const name = req(j.name, `${where}.name`);
    if (!NAME_RE.test(name)) throw new ConfigError(`${where}.name solo admite letras, n\xFAmeros, "_" y "-"`);
    if (names.has(name)) throw new ConfigError(`Job repetido: ${name}`);
    names.add(name);
    const collection = req(j.collection, `${where}.collection`);
    if (!validCollectionPath(collection)) throw new ConfigError(`${where}.collection no es una ruta de colecci\xF3n v\xE1lida: ${collection}`);
    const batchSize = Number(j.batchSize ?? 500);
    if (!(batchSize >= 1 && batchSize <= 500)) throw new ConfigError(`${where}.batchSize debe estar entre 1 y 500 (l\xEDmite de Firestore)`);
    const files = req(j.files, `${where}.files`);
    if (!Array.isArray(files) || !files.length) throw new ConfigError(`${where}.files debe ser una lista de archivos .qvd`);
    const REF = /^[^#]+#[A-Za-z_$][\w$]*$/;
    if (j.generator && !REF.test(j.generator)) throw new ConfigError(`${where}.generator debe tener la forma "archivo.cjs#funcion"`);
    const idFields = j.generator ? j.idFields ?? [] : req(j.idFields, `${where}.idFields`);
    if (!Array.isArray(idFields) || !j.generator && !idFields.length) throw new ConfigError(`${where}.idFields debe ser una lista de campos`);
    if (j.transform && !REF.test(j.transform)) throw new ConfigError(`${where}.transform debe tener la forma "archivo.cjs#funcion"`);
    const [tFile, tFn] = j.transform ? String(j.transform).split("#") : [];
    const [gFile, gFn] = j.generator ? String(j.generator).split("#") : [];
    return {
      name,
      collection,
      files: files.map(String),
      dependsOn: (j.dependsOn ?? []).map(String),
      idFields: idFields.map(String),
      fields: j.fields,
      transform: j.transform ? `${abs(tFile)}#${tFn}` : void 0,
      generator: j.generator ? `${abs(gFile)}#${gFn}` : void 0,
      params: j.params ?? {},
      maxWritesPerRun: Number(j.maxWritesPerRun ?? 5e4),
      deleteMissing: Boolean(j.deleteMissing),
      allowMassDelete: Boolean(j.allowMassDelete),
      batchSize
    };
  });
  if (!c.qvdFolder && jobs.some((j) => [...j.files, ...j.dependsOn].some((f) => !isRooted(f)))) {
    throw new ConfigError('Falta "qvdFolder" (carpeta de los .qvd) en config.json');
  }
  const agentId = String(c.agentId ?? "default");
  if (!NAME_RE.test(agentId)) throw new ConfigError('"agentId" solo admite letras, n\xFAmeros, "_" y "-"');
  return {
    agentId,
    timezone: c.timezone,
    qvdFolder: c.qvdFolder ? String(c.qvdFolder) : void 0,
    firebase: {
      projectId: req(fb.projectId, "firebase.projectId"),
      databaseId: fb.databaseId ?? "(default)",
      apiKey: req(fb.apiKey, "firebase.apiKey"),
      email: req(fb.email, "firebase.email"),
      statusCollection: fb.statusCollection ?? "_bridge"
    },
    stateDir: abs(c.stateDir ?? "./state"),
    logDir: abs(c.logDir ?? "./logs"),
    logRetentionDays: Number(c.logRetentionDays ?? 14),
    maxRunMinutes: Number(c.maxRunMinutes ?? 20),
    jobs
  };
}
function loadConfig(path) {
  let text;
  try {
    text = (0, import_node_fs.readFileSync)(path, "utf8").replace(/^﻿/, "");
  } catch (e) {
    throw new ConfigError(`No se pudo leer ${path}: ${e.code ?? e.message}`);
  }
  let raw;
  try {
    raw = JSON.parse(text);
  } catch (e) {
    throw new ConfigError(`config.json no es JSON v\xE1lido: ${e.message}`);
  }
  return parseConfig(raw, (0, import_node_path.dirname)((0, import_node_path.resolve)(path)));
}

// src/retry.ts
var HttpError = class extends Error {
  constructor(status, body) {
    super(`HTTP ${status}: ${body.slice(0, 500)}`);
    this.status = status;
    this.body = body;
  }
};
var RETRYABLE_STATUS = /* @__PURE__ */ new Set([408, 429, 500, 502, 503, 504]);
function isRetryable(e) {
  if (e instanceof HttpError) return RETRYABLE_STATUS.has(e.status);
  const err = e;
  return err?.name === "TimeoutError" || err?.name === "AbortError" || err?.message === "fetch failed" || ["ECONNRESET", "ETIMEDOUT", "ECONNREFUSED", "EAI_AGAIN", "ENOTFOUND", "EPIPE"].includes(err?.code ?? err?.cause?.code);
}
async function withRetry(fn, { attempts = 4, baseMs = 1e3, sleep = (ms) => new Promise((r) => setTimeout(r, ms)) } = {}) {
  let last;
  for (let i = 0; i < attempts; i++) {
    try {
      return await fn();
    } catch (e) {
      last = e;
      if (i === attempts - 1 || !isRetryable(e)) break;
      await sleep(baseMs * 2 ** i + Math.floor(Math.random() * 250));
    }
  }
  throw last;
}

// src/firestore.ts
function toValue(v, nested = false) {
  if (v === null || v === void 0) return { nullValue: null };
  if (typeof v === "boolean") return { booleanValue: v };
  if (typeof v === "bigint") return { integerValue: v.toString() };
  if (typeof v === "number") {
    if (!Number.isFinite(v)) return { stringValue: String(v) };
    if (Number.isSafeInteger(v)) return { integerValue: String(v) };
    return { doubleValue: v };
  }
  if (typeof v === "string") return { stringValue: v };
  if (v instanceof Date) return Number.isNaN(v.getTime()) ? { nullValue: null } : { timestampValue: v.toISOString() };
  if (Buffer.isBuffer(v)) return { bytesValue: v.toString("base64") };
  if (Array.isArray(v)) {
    if (nested) return { stringValue: JSON.stringify(v) };
    return { arrayValue: { values: v.map((x) => toValue(x, true)) } };
  }
  if (typeof v === "object") return { mapValue: { fields: toFields(v) } };
  return { stringValue: String(v) };
}
function toFields(obj) {
  const out = {};
  for (const [k, v] of Object.entries(obj)) out[k] = toValue(v);
  return out;
}
function toDocId(raw) {
  const s = String(raw ?? "").trim();
  if (!s) return null;
  let id = s.replace(/%/g, "%25").replace(/\//g, "%2F");
  if (id === "." || id === ".." || /^__.*__$/.test(id)) id = `id-${id}`;
  if (Buffer.byteLength(id, "utf8") > 1500) return null;
  return id;
}
var Firestore = class {
  constructor(opts) {
    this.opts = opts;
    const emu = opts.emulatorHost ?? process.env.FIRESTORE_EMULATOR_HOST;
    const authEmu = opts.authEmulatorHost ?? process.env.FIREBASE_AUTH_EMULATOR_HOST;
    this.authUrl = authEmu ? `http://${authEmu}/identitytoolkit.googleapis.com/v1` : "https://identitytoolkit.googleapis.com/v1";
    this.baseUrl = emu ? `http://${emu}/v1` : "https://firestore.googleapis.com/v1";
    this.root = `projects/${opts.projectId}/databases/${opts.databaseId}/documents`;
  }
  token = null;
  baseUrl;
  root;
  authUrl;
  docName(path) {
    return `${this.root}/${path}`;
  }
  /** ID token del robot (vale 1 hora; se renueva entrando de nuevo). */
  async getToken() {
    if (this.token && this.token.exp - 120 > Date.now() / 1e3) return this.token.value;
    const { apiKey, email, password } = this.opts;
    if (!apiKey || !email) throw new Error("Faltan firebase.apiKey y firebase.email en config.json");
    if (!password) throw new Error("Falta la contrase\xF1a del usuario robot (la pone run-sync.ps1; reinstalar o usar install-sync.ps1 -CambiarClave)");
    const res = await withRetry(
      () => this.fetchJson(`${this.authUrl}/accounts:signInWithPassword?key=${encodeURIComponent(apiKey)}`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ email, password, returnSecureToken: true })
      })
    ).catch((e) => {
      if (e instanceof HttpError && e.status === 400) {
        const code = /"message":\s*"([A-Z_]+)/.exec(e.body)?.[1] ?? "desconocido";
        const motivos = {
          INVALID_LOGIN_CREDENTIALS: "email o contrase\xF1a incorrectos (\xBFse regener\xF3 la contrase\xF1a? usar install-sync.ps1 -CambiarClave)",
          INVALID_PASSWORD: "contrase\xF1a incorrecta (usar install-sync.ps1 -CambiarClave)",
          EMAIL_NOT_FOUND: "el usuario robot no existe (crearlo con npm run seed:sync-user en el repo del CRM)",
          USER_DISABLED: "el usuario robot est\xE1 deshabilitado en Firebase",
          TOO_MANY_ATTEMPTS_TRY_LATER: "demasiados intentos fallidos; Firebase lo bloque\xF3 por un rato"
        };
        throw new Error(`Firebase rechaz\xF3 el login del usuario robot ${email}: ${motivos[code] ?? code}`);
      }
      if (e instanceof HttpError && e.status === 403 && /API key|API_KEY/i.test(e.body)) {
        throw new Error("Firebase rechaz\xF3 la apiKey de config.json (revisar firebase.apiKey)");
      }
      throw e;
    });
    this.token = { value: res.idToken, exp: Date.now() / 1e3 + Number(res.expiresIn ?? 3600) };
    return this.token.value;
  }
  async fetchJson(url, init) {
    const r = await fetch(url, { ...init, signal: AbortSignal.timeout(this.opts.timeoutMs ?? 3e4) });
    const text = await r.text();
    if (!r.ok) throw new HttpError(r.status, text);
    return text ? JSON.parse(text) : {};
  }
  async api(method, path, body) {
    const token = await this.getToken();
    return withRetry(
      () => this.fetchJson(`${this.baseUrl}/${path}`, {
        method,
        headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
        body: body === void 0 ? void 0 : JSON.stringify(body)
      })
    ).catch((e) => {
      if (e instanceof HttpError && e.status === 403) {
        throw new Error(
          'Firestore no le da permiso al usuario robot. Revisar que tenga el claim role "sync" (npm run seed:sync-user) y que las reglas con erp_*/_bridge est\xE9n desplegadas. Detalle: ' + e.body.slice(0, 200)
        );
      }
      throw e;
    });
  }
  /** Escribe hasta 500 operaciones en un commit atómico. Reintentar es seguro (son idempotentes). */
  async commit(writes) {
    if (writes.length === 0) return;
    if (writes.length > 500) throw new Error("Firestore admite como m\xE1ximo 500 escrituras por commit");
    const body = {
      writes: writes.map(
        (w) => w.kind === "delete" ? { delete: this.docName(w.path) } : {
          update: { name: this.docName(w.path), fields: toFields(w.data) },
          updateTransforms: [{ fieldPath: "_syncedAt", setToServerValue: "REQUEST_TIME" }]
        }
      )
    };
    await this.api("POST", `${this.root}:commit`, body);
  }
  /** Lee un documento (null si no existe). Usado por el comando "test". */
  async get(path) {
    try {
      const encoded = this.docName(path).split("/").map(encodeURIComponent).join("/");
      const doc = await this.api("GET", encoded);
      return doc.fields ?? {};
    } catch (e) {
      if (e instanceof HttpError && e.status === 404) return null;
      throw e;
    }
  }
};

// src/log.ts
var import_node_fs2 = require("node:fs");
var import_node_path2 = require("node:path");
function redact(text) {
  return text.replace(/-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----/g, "[CLAVE PRIVADA OCULTA]").replace(/(password|passwd|pwd|secret|token|private_key)(["']?\s*[:=]\s*["']?)[^\s"',;]+/gi, "$1$2***").replace(/(\/\/[^/\s:@]+:)[^@\s/]+@/g, "$1***@").replace(/Bearer\s+[A-Za-z0-9._-]+/g, "Bearer ***");
}
var Logger = class {
  constructor(dir, quiet = false) {
    this.dir = dir;
    this.quiet = quiet;
    if (dir) (0, import_node_fs2.mkdirSync)(dir, { recursive: true });
  }
  log(level, msg, extra) {
    const line = redact(`${(/* @__PURE__ */ new Date()).toISOString()} ${level} ${msg}${extra ? " " + JSON.stringify(extra) : ""}`);
    if (!this.quiet || level !== "INFO") (level === "ERROR" ? console.error : console.log)(line);
    if (this.dir) {
      const day = (/* @__PURE__ */ new Date()).toISOString().slice(0, 10);
      try {
        (0, import_node_fs2.appendFileSync)((0, import_node_path2.join)(this.dir, `sync-${day}.log`), line + "\n");
      } catch {
      }
    }
  }
  info(msg, extra) {
    this.log("INFO", msg, extra);
  }
  warn(msg, extra) {
    this.log("WARN", msg, extra);
  }
  error(msg, extra) {
    this.log("ERROR", msg, extra);
  }
  cleanup(retentionDays) {
    if (!this.dir) return;
    const limit = Date.now() - retentionDays * 864e5;
    for (const f of (0, import_node_fs2.readdirSync)(this.dir)) {
      if (!/^sync-\d{4}-\d{2}-\d{2}\.log$/.test(f)) continue;
      const p = (0, import_node_path2.join)(this.dir, f);
      if ((0, import_node_fs2.statSync)(p).mtimeMs < limit) (0, import_node_fs2.rmSync)(p, { force: true });
    }
  }
};

// src/qvd.ts
var import_node_fs3 = require("node:fs");
var decodeXml = (s) => s.replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&apos;/g, "'").replace(/&#(\d+);/g, (_, n) => String.fromCodePoint(Number(n))).replace(/&#x([0-9a-f]+);/gi, (_, n) => String.fromCodePoint(parseInt(n, 16))).replace(/&amp;/g, "&");
function tag(xml, name) {
  const m = xml.match(new RegExp(`<${name}>([\\s\\S]*?)</${name}>`));
  return m ? decodeXml(m[1]) : "";
}
var num = (xml, name) => Number(tag(xml, name) || 0);
var QvdError = class extends Error {
};
function parseHeader(buf) {
  const endTag = "</QvdTableHeader>";
  const end = buf.indexOf(endTag, 0, "utf8");
  if (end < 0) throw new QvdError("No es un QVD v\xE1lido (falta </QvdTableHeader>)");
  const xml = buf.toString("utf8", 0, end + endTag.length);
  let dataStart = end + endTag.length;
  while (dataStart < buf.length && (buf[dataStart] === 13 || buf[dataStart] === 10 || buf[dataStart] === 0)) dataStart++;
  const fieldsXml = xml.match(/<QvdFieldHeader>[\s\S]*?<\/QvdFieldHeader>/g) ?? [];
  const fields = fieldsXml.map((f) => ({
    name: tag(f, "FieldName"),
    bitOffset: num(f, "BitOffset"),
    bitWidth: num(f, "BitWidth"),
    bias: num(f, "Bias"),
    noOfSymbols: num(f, "NoOfSymbols"),
    offset: num(f, "Offset"),
    length: num(f, "Length"),
    type: (tag(f.replace(/<Tags>[\s\S]*?<\/Tags>/, ""), "Type") || "UNKNOWN").toUpperCase()
  }));
  const resto = xml.replace(/<Fields>[\s\S]*<\/Fields>/, "");
  const lineage = (resto.match(/<LineageInfo>[\s\S]*?<\/LineageInfo>/g) ?? []).map((l) => ({
    discriminator: tag(l, "Discriminator"),
    statement: tag(l, "Statement")
  }));
  const header = {
    tableName: tag(resto, "TableName"),
    creatorDoc: tag(resto, "CreatorDoc"),
    createUtcTime: tag(resto, "CreateUtcTime"),
    noOfRecords: num(resto, "NoOfRecords"),
    recordByteSize: num(resto, "RecordByteSize"),
    offset: num(resto.replace(/<Lineage>[\s\S]*<\/Lineage>/, ""), "Offset"),
    length: num(resto.replace(/<Lineage>[\s\S]*<\/Lineage>/, ""), "Length"),
    fields,
    lineage
  };
  if (header.recordByteSize > 0 && header.length !== header.noOfRecords * header.recordByteSize) {
    throw new QvdError(`Cabecera inconsistente: Length ${header.length} \u2260 ${header.noOfRecords} \xD7 ${header.recordByteSize}`);
  }
  return { header, dataStart };
}
var FECHA_TEXTO = /^\d{1,4}[/.-]\d{1,2}[/.-]\d{1,4}/;
var NUMERO_TEXTO = /^[\s$%+-]*\d[\d.,\s]*%?$/;
function qlikSerialToDate(serial) {
  const ms = Math.round((serial - 25569) * 864e5);
  const u = new Date(ms);
  return new Date(u.getUTCFullYear(), u.getUTCMonth(), u.getUTCDate(), u.getUTCHours(), u.getUTCMinutes(), u.getUTCSeconds(), u.getUTCMilliseconds());
}
function readSymbols(buf, start, field) {
  const out = new Array(field.noOfSymbols);
  let p = start;
  const end = start + field.length;
  const str = () => {
    const z = buf.indexOf(0, p);
    if (z < 0 || z >= end + 1) throw new QvdError(`Texto sin terminar en el campo ${field.name}`);
    const s = buf.toString("utf8", p, z);
    p = z + 1;
    return s;
  };
  for (let i = 0; i < field.noOfSymbols; i++) {
    const type = buf[p++];
    switch (type) {
      case 1:
        out[i] = { n: buf.readInt32LE(p), t: null };
        p += 4;
        break;
      case 2:
        out[i] = { n: buf.readDoubleLE(p), t: null };
        p += 8;
        break;
      case 4:
        out[i] = { n: null, t: str() };
        break;
      case 5: {
        const n = buf.readInt32LE(p);
        p += 4;
        out[i] = { n, t: str() };
        break;
      }
      case 6: {
        const n = buf.readDoubleLE(p);
        p += 8;
        out[i] = { n, t: str() };
        break;
      }
      default:
        throw new QvdError(`Tipo de s\xEDmbolo desconocido ${type} en el campo ${field.name}`);
    }
  }
  return out;
}
function toValue2(s, type) {
  const esFecha = type === "DATE" || type === "TIMESTAMP";
  if (s.n !== null && s.t === null) return esFecha ? qlikSerialToDate(s.n) : s.n;
  if (s.n === null) return s.t;
  if (esFecha || FECHA_TEXTO.test(s.t) && s.n > 0 && s.n < 2e5 && type !== "ASCII") return qlikSerialToDate(s.n);
  if (type === "ASCII") return s.t;
  if (NUMERO_TEXTO.test(s.t)) return s.n;
  return s.t;
}
function readQvdBuffer(buf) {
  const { header, dataStart } = parseHeader(buf);
  const tableStart = dataStart + header.offset;
  if (tableStart + header.length > buf.length) {
    throw new QvdError("El archivo est\xE1 incompleto (\xBFQlikView lo est\xE1 escribiendo?)");
  }
  const valores = header.fields.map((f) => readSymbols(buf, dataStart + f.offset, f).map((s) => toValue2(s, f.type)));
  function* rows() {
    const fields = header.fields;
    const size = header.recordByteSize;
    for (let r = 0; r < header.noOfRecords; r++) {
      const base = tableStart + r * size;
      const row = {};
      for (let k = 0; k < fields.length; k++) {
        const f = fields[k];
        let raw = 0;
        if (f.bitWidth > 0) {
          const first = base + (f.bitOffset >> 3);
          const shift = f.bitOffset & 7;
          const nBytes = shift + f.bitWidth + 7 >> 3;
          let acc = 0;
          for (let b = nBytes - 1; b >= 0; b--) acc = acc * 256 + buf[first + b];
          raw = Math.floor(acc / 2 ** shift) % 2 ** f.bitWidth;
        }
        const idx = raw + f.bias;
        row[f.name] = idx < 0 ? null : valores[k][idx] ?? null;
      }
      yield row;
    }
  }
  return { header, rows };
}
function readQvd(path) {
  return readQvdBuffer((0, import_node_fs3.readFileSync)(path));
}
function fileSignature(path) {
  const s = (0, import_node_fs3.statSync)(path);
  return `${s.size}-${Math.floor(s.mtimeMs)}`;
}

// src/state.ts
var import_node_fs4 = require("node:fs");
var import_node_path3 = require("node:path");
var emptyState = () => ({ cursor: null, hashes: {}, lastSuccessAt: null });
function loadState(dir, job) {
  const file = (0, import_node_path3.join)(dir, `${job}.json`);
  if (!(0, import_node_fs4.existsSync)(file)) return emptyState();
  try {
    return { ...emptyState(), ...JSON.parse((0, import_node_fs4.readFileSync)(file, "utf8")) };
  } catch {
    (0, import_node_fs4.renameSync)(file, `${file}.corrupt-${Date.now()}`);
    return emptyState();
  }
}
function saveState(dir, job, state) {
  (0, import_node_fs4.mkdirSync)(dir, { recursive: true });
  const file = (0, import_node_path3.join)(dir, `${job}.json`);
  const tmp = `${file}.tmp`;
  (0, import_node_fs4.writeFileSync)(tmp, JSON.stringify(state));
  (0, import_node_fs4.renameSync)(tmp, file);
}
function pidAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (e) {
    return e.code === "EPERM";
  }
}
function acquireLock(dir, staleMs = 60 * 60 * 1e3) {
  (0, import_node_fs4.mkdirSync)(dir, { recursive: true });
  const file = (0, import_node_path3.join)(dir, "sync.lock");
  for (let attempt = 0; attempt < 2; attempt++) {
    try {
      const fd = (0, import_node_fs4.openSync)(file, "wx");
      (0, import_node_fs4.writeFileSync)(fd, JSON.stringify({ pid: process.pid, startedAt: (/* @__PURE__ */ new Date()).toISOString() }));
      (0, import_node_fs4.closeSync)(fd);
      return () => (0, import_node_fs4.rmSync)(file, { force: true });
    } catch (e) {
      if (e.code !== "EEXIST") throw e;
      let stale = false;
      try {
        const info = JSON.parse((0, import_node_fs4.readFileSync)(file, "utf8"));
        stale = !pidAlive(Number(info.pid)) || Date.now() - (0, import_node_fs4.statSync)(file).mtimeMs > staleMs;
      } catch {
        stale = true;
      }
      if (!stale) return null;
      (0, import_node_fs4.rmSync)(file, { force: true });
    }
  }
  return null;
}

// src/sync.ts
var import_node_crypto = require("node:crypto");
var import_node_module = require("node:module");
var import_node_path4 = require("node:path");
var CHECKPOINT_MS = 2 * 60 * 1e3;
function rowHash(row) {
  const norm = (v) => {
    if (v instanceof Date) return v.toISOString();
    if (Buffer.isBuffer(v)) return v.toString("base64");
    if (typeof v === "bigint") return v.toString();
    if (Array.isArray(v)) return v.map(norm);
    if (v && typeof v === "object") {
      return Object.fromEntries(Object.keys(v).sort().map((k) => [k, norm(v[k])]));
    }
    return v;
  };
  return (0, import_node_crypto.createHash)("sha1").update(JSON.stringify(norm(row))).digest("base64url").slice(0, 16);
}
var JobRunner = class {
  constructor(cfg, fs, log) {
    this.cfg = cfg;
    this.fs = fs;
    this.log = log;
  }
  tables = /* @__PURE__ */ new Map();
  indexes = /* @__PURE__ */ new Map();
  qvdPath(file) {
    if ((0, import_node_path4.isAbsolute)(file) || /^\\\\/.test(file) || /^[A-Za-z]:[\\/]/.test(file)) return file;
    if (!this.cfg.qvdFolder) throw new Error("Falta qvdFolder en config.json");
    return (0, import_node_path4.join)(this.cfg.qvdFolder, file);
  }
  loadTransform(job) {
    return job.transform ? this.loadFn(job.transform) : null;
  }
  loadFn(ref) {
    const [file, fn] = ref.split("#");
    const mod = (0, import_node_module.createRequire)(file)(file);
    if (typeof mod[fn] !== "function") throw new Error(`${file} no exporta la funci\xF3n "${fn}"`);
    return mod[fn];
  }
  context(job, origen) {
    return {
      origen,
      params: job.params,
      table: (file) => {
        const p = this.qvdPath(file);
        if (!this.tables.has(p)) this.tables.set(p, [...readQvd(p).rows()]);
        return this.tables.get(p);
      },
      rows: (file) => readQvd(this.qvdPath(file)).rows(),
      index: (file, key) => {
        const k = `${this.qvdPath(file)}|${typeof key === "string" ? key : key.toString()}`;
        if (!this.indexes.has(k)) {
          const m = /* @__PURE__ */ new Map();
          const getKey = typeof key === "string" ? (r) => r[key] : key;
          for (const r of this.context(job, origen).table(file)) {
            const v = getKey(r);
            if (v === null || v === void 0) continue;
            const ks = String(v);
            if (!m.has(ks)) m.set(ks, r);
          }
          this.indexes.set(k, m);
        }
        return this.indexes.get(k);
      },
      serialToDate: qlikSerialToDate
    };
  }
  /** Filas de los .qvd del job, ya transformadas y con su ID. */
  *qvdItems(job) {
    if (job.generator) {
      const gen = this.loadFn(job.generator);
      for (const it of gen(this.context(job, ""))) yield { id: toDocId(String(it.id ?? "")), data: it.data };
      return;
    }
    const transform = this.loadTransform(job);
    for (const file of job.files) {
      const origen = (0, import_node_path4.basename)(file).replace(/\.qvd$/i, "");
      const ctx = this.context(job, origen);
      for (const row of readQvd(this.qvdPath(file)).rows()) {
        let data;
        if (transform) data = transform(row, ctx);
        else if (job.fields) data = Object.fromEntries(job.fields.map((f) => [f, row[f] ?? null]));
        else data = { ...row };
        if (!data) {
          yield { id: null, data: {} };
          continue;
        }
        const partes = job.idFields.map((f) => f === "_origen" ? origen : data[f] ?? row[f]);
        const id = partes.some((x) => x === null || x === void 0 || x === "") ? null : toDocId(partes.map(String).join("-"));
        yield { id, data };
      }
    }
  }
  /** Firma de todos los archivos que usa el job: si no cambió, no hace falta releerlos. */
  qvdSignature(job) {
    return [...job.files, ...job.dependsOn].map((f) => `${f}:${fileSignature(this.qvdPath(f))}`).join("|");
  }
  async run(job, opts = {}) {
    const result = { job: job.name, ok: true, read: 0, written: 0, unchanged: 0, deleted: 0, skipped: 0 };
    try {
      const state = loadState(this.cfg.stateDir, job.name);
      await this.qvd(job, state, result, opts);
    } catch (e) {
      result.ok = false;
      result.error = String(e?.message ?? e);
    } finally {
      this.tables.clear();
      this.indexes.clear();
    }
    return result;
  }
  async qvd(job, state, r, opts) {
    const firma = this.qvdSignature(job);
    if (!opts.dryRun && state.cursor?.value === firma && !state.cursor.id) {
      r.unchangedFiles = true;
      return;
    }
    const pendientes = await this.syncItems(job, state, r, opts, this.qvdItems(job));
    if (!opts.dryRun) {
      state.cursor = { value: firma, id: pendientes ? "pendiente" : "" };
      saveState(this.cfg.stateDir, job.name, state);
    }
  }
  /**
   * Sincronización por comparación completa: escribe lo que cambió, borra lo que ya no está.
   * Devuelve true si quedaron escrituras pendientes por el tope maxWritesPerRun.
   */
  async syncItems(job, state, r, opts, items) {
    const seen = /* @__PURE__ */ new Set();
    const synced = {};
    let pending = [];
    let tope = false;
    let porTiempo = false;
    let ejemplo = false;
    let ultimoGuardado = Date.now();
    const flush = async () => {
      if (!pending.length) return;
      if (!opts.dryRun) await this.fs.commit(pending);
      for (const w of pending) synced[w.id] = w.h;
      r.written += pending.length;
      pending = [];
      if (!opts.dryRun && Date.now() - ultimoGuardado > CHECKPOINT_MS) {
        saveState(this.cfg.stateDir, job.name, { ...state, hashes: { ...state.hashes, ...synced } });
        ultimoGuardado = Date.now();
      }
    };
    for (const item of items) {
      r.read++;
      if (!item.id) {
        r.skipped++;
        continue;
      }
      if (seen.has(item.id)) {
        r.skipped++;
        continue;
      }
      seen.add(item.id);
      const h = rowHash(item.data);
      if (state.hashes[item.id] === h) {
        synced[item.id] = h;
        r.unchanged++;
        continue;
      }
      if (r.written + pending.length >= job.maxWritesPerRun) {
        tope = true;
        continue;
      }
      if (opts.deadline && Date.now() > opts.deadline) {
        tope = porTiempo = true;
        continue;
      }
      if (opts.dryRun && !ejemplo) {
        ejemplo = true;
        this.log.info(`[${job.name}] ejemplo de documento ${job.collection}/${item.id}`, { doc: item.data });
      }
      pending.push({ kind: "set", path: `${job.collection}/${item.id}`, data: item.data, id: item.id, h });
      if (pending.length >= job.batchSize) await flush();
    }
    await flush();
    const missing = Object.keys(state.hashes).filter((id) => !seen.has(id));
    if (missing.length && job.deleteMissing) {
      if (tope) {
        for (const id of missing) synced[id] = state.hashes[id];
      } else {
        const prev = Object.keys(state.hashes).length;
        if (!job.allowMassDelete && missing.length > 10 && missing.length > prev * 0.5) {
          throw new Error(
            `Se iban a borrar ${missing.length} de ${prev} documentos. Se cancela por seguridad (\xBFel archivo cambi\xF3 o vino vac\xEDo?). Si es correcto, pon\xE9 "allowMassDelete": true.`
          );
        }
        for (let i = 0; i < missing.length; i += 500) {
          const chunk = missing.slice(i, i + 500);
          if (!opts.dryRun) await this.fs.commit(chunk.map((id) => ({ kind: "delete", path: `${job.collection}/${id}` })));
          r.deleted += chunk.length;
        }
      }
    }
    if (tope) {
      r.more = true;
      this.log.warn(
        porTiempo ? `[${job.name}] se alcanz\xF3 el tiempo m\xE1ximo de la corrida; contin\xFAa en la pr\xF3xima` : `[${job.name}] se alcanz\xF3 maxWritesPerRun (${job.maxWritesPerRun}); contin\xFAa en la pr\xF3xima corrida`
      );
    }
    if (!opts.dryRun) {
      state.hashes = synced;
      state.lastSuccessAt = (/* @__PURE__ */ new Date()).toISOString();
    }
    return tope;
  }
};

// src/cli.ts
var VERSION = "0.1.0";
function args(argv) {
  const [cmd = "help", ...rest] = argv;
  const opts = {};
  for (let i = 0; i < rest.length; i++) {
    if (rest[i].startsWith("--")) opts[rest[i].slice(2)] = rest[i + 1]?.startsWith("--") ? "true" : rest[++i] ?? "true";
  }
  return { cmd, opts };
}
function newFirestore(cfg) {
  return new Firestore({
    projectId: cfg.firebase.projectId,
    databaseId: cfg.firebase.databaseId,
    apiKey: cfg.firebase.apiKey,
    email: cfg.firebase.email,
    password: process.env.FORJA_FIREBASE_PASSWORD
  });
}
async function writeStatus(fs, cfg, results, startedAt) {
  const ok = results.every((r) => r.ok);
  const now = /* @__PURE__ */ new Date();
  await fs.commit([
    {
      kind: "set",
      path: `${cfg.firebase.statusCollection}/${cfg.agentId}`,
      data: {
        agentId: cfg.agentId,
        host: (0, import_node_os.hostname)(),
        version: VERSION,
        ok,
        lastRunAt: startedAt,
        durationMs: now.getTime() - startedAt.getTime(),
        ...ok ? { lastSuccessAt: now } : {},
        jobs: Object.fromEntries(results.map(({ job, ...r }) => [job, r]))
      }
    }
  ]);
}
async function cmdRun(cfg, log, dryRun) {
  const release = acquireLock(cfg.stateDir);
  if (!release) {
    log.warn("Ya hay una sincronizaci\xF3n en curso; esta ejecuci\xF3n se omite.");
    return 0;
  }
  const startedAt = /* @__PURE__ */ new Date();
  try {
    const fs = newFirestore(cfg);
    const results = [];
    const runner = new JobRunner(cfg, fs, log);
    const deadline = startedAt.getTime() + cfg.maxRunMinutes * 6e4;
    for (const job of cfg.jobs) {
      const r = await runner.run(job, { dryRun, deadline });
      results.push(r);
      const { job: _j, ...summary } = r;
      if (r.ok) log.info(`[${job.name}] ok`, summary);
      else log.error(`[${job.name}] fall\xF3`, summary);
    }
    if (!dryRun) {
      try {
        await writeStatus(fs, cfg, results, startedAt);
      } catch (e) {
        log.error(`No se pudo escribir el estado en Firestore: ${e.message}`);
        return 1;
      }
    }
    return results.every((r) => r.ok) ? 0 : 1;
  } finally {
    release();
  }
}
async function cmdTest(cfg, log) {
  let failures = 0;
  const step = async (name, fn) => {
    try {
      const detail = await fn();
      log.info(`OK    ${name}${detail ? " \u2014 " + detail : ""}`);
    } catch (e) {
      failures++;
      log.error(`ERROR ${name} \u2014 ${e.message}`);
    }
  };
  const runner = new JobRunner(cfg, newFirestore(cfg), log);
  for (const job of cfg.jobs) {
    await step(`job "${job.name}"`, async () => {
      const partes = [];
      for (const f of [...job.files, ...job.dependsOn]) {
        const q = readQvd(runner.qvdPath(f));
        partes.push(`${f}: ${q.header.noOfRecords} registros`);
      }
      runner.loadTransform(job);
      let n = 0;
      for (const item of runner.qvdItems(job)) {
        if (item.id) {
          n++;
          break;
        }
      }
      if (!n) throw new Error("ninguna fila produjo un documento con ID (revisar idFields/transform)");
      return partes.join(" \xB7 ");
    });
  }
  await step(`Firestore proyecto ${cfg.firebase.projectId}`, async () => {
    const fs = newFirestore(cfg);
    const path = `${cfg.firebase.statusCollection}/${cfg.agentId}-test`;
    await fs.commit([{ kind: "set", path, data: { test: true, host: (0, import_node_os.hostname)(), at: /* @__PURE__ */ new Date() } }]);
    const back = await fs.get(path);
    if (!back) throw new Error("se escribi\xF3 pero no se pudo leer");
    await fs.commit([{ kind: "delete", path }]);
    return "escritura y lectura OK";
  });
  log.info(failures ? `${failures} prueba(s) fallaron` : "Todo OK");
  return failures ? 1 : 0;
}
function inspectQvd(path, filas) {
  if (!path) {
    console.error("Indic\xE1 el archivo: sync.cjs inspect-qvd <archivo.qvd>");
    return 2;
  }
  try {
    const q = readQvd(path);
    const h = q.header;
    console.log(`Tabla: ${h.tableName}   Registros: ${h.noOfRecords}   Creado (UTC): ${h.createUtcTime}`);
    console.log(`Documento que lo gener\xF3: ${h.creatorDoc}`);
    for (const l of h.lineage) console.log(`Origen: ${redact(l.discriminator)}
  ${redact(l.statement).slice(0, 500)}`);
    console.log(`Campos (${h.fields.length}):`);
    for (const f of h.fields) console.log(`  ${f.name}  [${f.type}, ${f.noOfSymbols} valores distintos]`);
    let i = 0;
    for (const row of q.rows()) {
      if (i++ >= filas) break;
      console.log(JSON.stringify(row));
    }
    return 0;
  } catch (e) {
    console.error(`No se pudo leer ${path}: ${e.message}`);
    return 1;
  }
}
async function main() {
  const { cmd, opts } = args(process.argv.slice(2));
  if (cmd === "inspect-qvd") return inspectQvd(process.argv[3], Number(opts.filas ?? 5));
  if (!["run", "test", "dry-run", "reset"].includes(cmd)) {
    console.log(
      `forja-data-bridge sync ${VERSION}
Uso: sync.cjs <run|test|dry-run|reset> --config <ruta config.json> [--job nombre]
     sync.cjs inspect-qvd <archivo.qvd> [--filas 5]`
    );
    return cmd === "help" || cmd === "--help" ? 0 : 2;
  }
  const configPath = opts.config ?? (0, import_node_path5.join)(process.cwd(), "config.json");
  let cfg;
  try {
    cfg = loadConfig(configPath);
  } catch (e) {
    console.error(e instanceof ConfigError ? `Config inv\xE1lida: ${e.message}` : e);
    return 2;
  }
  if (cfg.timezone) process.env.TZ = cfg.timezone;
  const log = new Logger(cmd === "run" ? cfg.logDir : null);
  if (cmd === "run") log.cleanup(cfg.logRetentionDays);
  try {
    if (cmd === "test") return await cmdTest(cfg, log);
    if (cmd === "reset") {
      const jobs = opts.job ? [opts.job] : [];
      if (!jobs.length) throw new Error("Indic\xE1 --job <nombre>");
      for (const j of jobs) (0, import_node_fs5.rmSync)((0, import_node_path5.join)(cfg.stateDir, `${j}.json`), { force: true });
      log.info(`Estado de ${jobs.join(", ")} borrado: la pr\xF3xima corrida relee los archivos y reescribe todo`);
      return 0;
    }
    log.info(`Inicio ${cmd} (v${VERSION}, agente ${cfg.agentId})`);
    const code = await cmdRun(cfg, log, cmd === "dry-run");
    log.info(`Fin ${cmd} (c\xF3digo ${code})`);
    return code;
  } catch (e) {
    log.error(`Error general: ${e?.message ?? e}`);
    return 1;
  }
}
main().then(
  (code) => process.exit(code),
  (e) => {
    console.error(e);
    process.exit(1);
  }
);
