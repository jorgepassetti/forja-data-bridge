// Núcleo: ejecuta cada job, escribe en Firestore y avanza el estado local.
import { createHash } from 'node:crypto';
import { createRequire } from 'node:module';
import { basename, isAbsolute, join } from 'node:path';
import type pg from 'pg';
import type { Config, JobConfig } from './config.js';
import { Firestore, toDocId, type Write } from './firestore.js';
import type { Logger } from './log.js';
import { CURSOR_COL, ID_COL, incrementalPage, snapshotPage } from './postgres.js';
import { fileSignature, qlikSerialToDate, readQvd, type QvdRow } from './qvd.js';
import { loadState, saveState, type JobState } from './state.js';

interface Item {
  id: string | null;
  data: Record<string, unknown>;
}

/** Contexto que recibe una transformación de filas QVD. */
export interface TransformContext {
  /** Nombre del archivo que se está leyendo, sin .qvd (ej. "EncabezadoServer1"). */
  origen: string;
  params: Record<string, unknown>;
  /** Todas las filas de otro .qvd (se lee una sola vez por corrida). */
  table(file: string): QvdRow[];
  /** Índice clave -> fila de otro .qvd (la primera fila gana, como un left join de QlikView). */
  index(file: string, key: string | ((r: QvdRow) => unknown)): Map<string, QvdRow>;
  serialToDate(serial: number): Date;
}

export type TransformFn = (row: QvdRow, ctx: TransformContext) => Record<string, unknown> | null | undefined;

export interface JobResult {
  job: string;
  ok: boolean;
  read: number;
  written: number;
  unchanged: number;
  deleted: number;
  skipped: number;
  cursor?: string | null;
  error?: string;
  more?: boolean;
  /** qvd: los archivos no cambiaron, no se leyó nada. */
  unchangedFiles?: boolean;
}

export interface RunOptions {
  dryRun?: boolean;
}

/** Hash estable del contenido de la fila (las claves se ordenan). */
export function rowHash(row: Record<string, unknown>): string {
  const norm = (v: unknown): unknown => {
    if (v instanceof Date) return v.toISOString();
    if (Buffer.isBuffer(v)) return v.toString('base64');
    if (typeof v === 'bigint') return v.toString();
    if (Array.isArray(v)) return v.map(norm);
    if (v && typeof v === 'object') {
      return Object.fromEntries(Object.keys(v).sort().map((k) => [k, norm((v as any)[k])]));
    }
    return v;
  };
  return createHash('sha1').update(JSON.stringify(norm(row))).digest('base64url').slice(0, 16);
}

function splitRow(row: Record<string, unknown>) {
  const { [CURSOR_COL]: cursor, [ID_COL]: id, ...data } = row;
  return { cursor: cursor as string | null, id: id as string | null, data };
}

export class JobRunner {
  private readonly tables = new Map<string, QvdRow[]>();
  private readonly indexes = new Map<string, Map<string, QvdRow>>();

  constructor(
    private readonly cfg: Config,
    private readonly db: pg.Client | null,
    private readonly fs: Firestore,
    private readonly log: Logger,
  ) {}

  qvdPath(file: string): string {
    if (isAbsolute(file) || /^\\\\/.test(file) || /^[A-Za-z]:[\\/]/.test(file)) return file;
    if (!this.cfg.qvdFolder) throw new Error('Falta qvdFolder en config.json');
    return join(this.cfg.qvdFolder, file);
  }

  loadTransform(job: JobConfig): TransformFn | null {
    if (!job.transform) return null;
    const [file, fn] = job.transform.split('#');
    const mod = createRequire(file)(file);
    if (typeof mod[fn] !== 'function') throw new Error(`${file} no exporta la función "${fn}"`);
    return mod[fn] as TransformFn;
  }

  private context(job: JobConfig, origen: string): TransformContext {
    return {
      origen,
      params: job.params,
      table: (file) => {
        const p = this.qvdPath(file);
        if (!this.tables.has(p)) this.tables.set(p, [...readQvd(p).rows()]);
        return this.tables.get(p)!;
      },
      index: (file, key) => {
        const k = `${this.qvdPath(file)}|${typeof key === 'string' ? key : key.toString()}`;
        if (!this.indexes.has(k)) {
          const m = new Map<string, QvdRow>();
          const getKey = typeof key === 'string' ? (r: QvdRow) => r[key] : key;
          for (const r of this.context(job, origen).table(file)) {
            const v = getKey(r);
            if (v === null || v === undefined) continue;
            const ks = String(v);
            if (!m.has(ks)) m.set(ks, r);
          }
          this.indexes.set(k, m);
        }
        return this.indexes.get(k)!;
      },
      serialToDate: qlikSerialToDate,
    };
  }

  /** Filas de los .qvd del job, ya transformadas y con su ID. */
  *qvdItems(job: JobConfig): Generator<Item> {
    const transform = this.loadTransform(job);
    for (const file of job.files) {
      const origen = basename(file).replace(/\.qvd$/i, '');
      const ctx = this.context(job, origen);
      for (const row of readQvd(this.qvdPath(file)).rows()) {
        let data: Record<string, unknown> | null | undefined;
        if (transform) data = transform(row, ctx);
        else if (job.fields) data = Object.fromEntries(job.fields.map((f) => [f, row[f] ?? null]));
        else data = { ...row };
        if (!data) {
          yield { id: null, data: {} }; // filtrada por la transformación
          continue;
        }
        const partes = job.idFields.map((f) => (f === '_origen' ? origen : (data![f] ?? row[f])));
        const id = partes.some((x) => x === null || x === undefined || x === '') ? null : toDocId(partes.map(String).join('-'));
        yield { id, data };
      }
    }
  }

  /** Firma de todos los archivos que usa el job: si no cambió, no hace falta releerlos. */
  qvdSignature(job: JobConfig): string {
    return [...job.files, ...job.dependsOn].map((f) => `${f}:${fileSignature(this.qvdPath(f))}`).join('|');
  }

  async run(job: JobConfig, opts: RunOptions = {}): Promise<JobResult> {
    const result: JobResult = { job: job.name, ok: true, read: 0, written: 0, unchanged: 0, deleted: 0, skipped: 0 };
    try {
      const state = loadState(this.cfg.stateDir, job.name);
      if (job.source === 'qvd') await this.qvd(job, state, result, opts);
      else if (job.mode === 'incremental') await this.incremental(job, state, result, opts);
      else await this.snapshot(job, state, result, opts);
      result.cursor = job.source === 'qvd' ? null : (state.cursor?.value ?? null);
    } catch (e: any) {
      result.ok = false;
      result.error = String(e?.message ?? e);
    }
    return result;
  }

  private async incremental(job: JobConfig, state: JobState, r: JobResult, opts: RunOptions) {
    while (r.read < job.maxRowsPerRun) {
      const limit = Math.min(job.batchSize, job.maxRowsPerRun - r.read);
      const q = incrementalPage(job, state.cursor, limit);
      const { rows } = await this.db!.query(q.text, q.values);
      if (rows.length === 0) break;
      r.read += rows.length;

      const writes: Write[] = [];
      const newHashes: Record<string, string> = {};
      let last: { value: string; id: string } | null = null;
      for (const row of rows) {
        const { cursor, id: rawId, data } = splitRow(row);
        last = { value: String(cursor), id: String(rawId) };
        const id = toDocId(String(rawId ?? ''));
        if (!id) {
          r.skipped++;
          continue;
        }
        const h = rowHash(data);
        if (state.hashes[id] === h) {
          r.unchanged++;
          continue;
        }
        newHashes[id] = h;
        writes.push({ kind: 'set', path: `${job.collection}/${id}`, data });
      }

      if (opts.dryRun) {
        r.written += writes.length;
        if (r.read === rows.length && writes[0]) this.log.info(`[${job.name}] ejemplo de documento`, { doc: writes[0] });
        break; // en dry-run se mira solo la primera página
      }

      await this.fs.commit(writes);
      r.written += writes.length;
      // El estado avanza recién después de que Firestore confirmó la página:
      // si algo falla a mitad, la próxima corrida retoma desde la última página buena.
      Object.assign(state.hashes, newHashes);
      state.cursor = last;
      state.lastSuccessAt = new Date().toISOString();
      saveState(this.cfg.stateDir, job.name, state);

      if (rows.length < limit) break;
    }
    r.more = r.read >= job.maxRowsPerRun;
    if (r.more) this.log.warn(`[${job.name}] se alcanzó maxRowsPerRun (${job.maxRowsPerRun}); continúa en la próxima corrida`);
    if (!opts.dryRun && r.read === 0) {
      state.lastSuccessAt = new Date().toISOString();
      saveState(this.cfg.stateDir, job.name, state);
    }
  }

  private async qvd(job: JobConfig, state: JobState, r: JobResult, opts: RunOptions) {
    const firma = this.qvdSignature(job);
    if (!opts.dryRun && state.cursor?.value === firma && !state.cursor.id) {
      r.unchangedFiles = true; // los .qvd no cambiaron desde la última corrida completa
      return;
    }
    const pendientes = await this.syncItems(job, state, r, opts, this.qvdItems(job), false);
    if (!opts.dryRun) {
      // cursor.id = 'pendiente' si quedó trabajo (tope de escrituras): la próxima corrida relee aunque no cambien los archivos
      state.cursor = { value: firma, id: pendientes ? 'pendiente' : '' };
      saveState(this.cfg.stateDir, job.name, state);
    }
  }

  private async snapshot(job: JobConfig, state: JobState, r: JobResult, opts: RunOptions) {
    const db = this.db!;
    async function* pages(): AsyncGenerator<Item> {
      let afterId: string | null = null;
      let leidas = 0;
      for (;;) {
        const q = snapshotPage(job, afterId, job.batchSize);
        const { rows } = await db.query(q.text, q.values);
        if (rows.length === 0) return;
        leidas += rows.length;
        for (const row of rows) {
          const { id: rawId, data } = splitRow(row);
          afterId = String(rawId);
          yield { id: toDocId(String(rawId ?? '')), data };
        }
        if (rows.length < job.batchSize) return;
        if (leidas > job.maxRowsPerRun) {
          throw new Error(
            `La consulta devuelve más de maxRowsPerRun (${job.maxRowsPerRun}) filas. ` +
              'El modo snapshot es para tablas chicas; usá modo incremental o subí el límite.',
          );
        }
      }
    }
    await this.syncItems(job, state, r, opts, pages(), true);
    if (!opts.dryRun) saveState(this.cfg.stateDir, job.name, state);
  }

  /**
   * Sincronización por comparación completa: escribe lo que cambió, borra lo que ya no está.
   * Devuelve true si quedaron escrituras pendientes por el tope maxWritesPerRun.
   */
  private async syncItems(
    job: JobConfig,
    state: JobState,
    r: JobResult,
    opts: RunOptions,
    items: AsyncIterable<Item> | Iterable<Item>,
    _postgres: boolean,
  ): Promise<boolean> {
    const seen = new Set<string>();
    const synced: Record<string, string> = {};
    let pending: (Write & { id: string; h: string })[] = [];
    let tope = false;
    let ejemplo = false;
    const flush = async () => {
      if (!pending.length) return;
      if (!opts.dryRun) await this.fs.commit(pending);
      for (const w of pending) synced[w.id] = w.h;
      r.written += pending.length;
      pending = [];
    };

    for await (const item of items) {
      r.read++;
      if (!item.id) {
        r.skipped++;
        continue;
      }
      if (seen.has(item.id)) {
        r.skipped++; // ID repetido: vale la primera fila (como LOAD DISTINCT)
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
      if (opts.dryRun && !ejemplo) {
        ejemplo = true;
        this.log.info(`[${job.name}] ejemplo de documento ${job.collection}/${item.id}`, { doc: item.data });
      }
      pending.push({ kind: 'set', path: `${job.collection}/${item.id}`, data: item.data, id: item.id, h });
      if (pending.length >= job.batchSize) await flush();
    }
    await flush();

    // Borrados: IDs de la corrida anterior que ya no aparecen.
    const missing = Object.keys(state.hashes).filter((id) => !seen.has(id));
    if (missing.length && job.deleteMissing) {
      if (tope) {
        for (const id of missing) synced[id] = state.hashes[id]; // se borran cuando termine la carga
      } else {
        const prev = Object.keys(state.hashes).length;
        if (!job.allowMassDelete && missing.length > 10 && missing.length > prev * 0.5) {
          throw new Error(
            `Se iban a borrar ${missing.length} de ${prev} documentos. Se cancela por seguridad ` +
              '(¿la consulta o el archivo cambió o vino vacío?). Si es correcto, poné "allowMassDelete": true.',
          );
        }
        for (let i = 0; i < missing.length; i += 500) {
          const chunk = missing.slice(i, i + 500);
          if (!opts.dryRun) await this.fs.commit(chunk.map((id) => ({ kind: 'delete' as const, path: `${job.collection}/${id}` })));
          r.deleted += chunk.length;
        }
      }
    }

    if (tope) {
      r.more = true;
      this.log.warn(`[${job.name}] se alcanzó maxWritesPerRun (${job.maxWritesPerRun}); continúa en la próxima corrida`);
    }
    if (!opts.dryRun) {
      state.hashes = synced;
      state.lastSuccessAt = new Date().toISOString();
    }
    return tope;
  }
}
