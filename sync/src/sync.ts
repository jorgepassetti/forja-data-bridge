// Núcleo: ejecuta cada job, escribe en Firestore y avanza el estado local.
import { createHash } from 'node:crypto';
import type pg from 'pg';
import type { Config, JobConfig } from './config.js';
import { Firestore, toDocId, type Write } from './firestore.js';
import type { Logger } from './log.js';
import { CURSOR_COL, ID_COL, incrementalPage, snapshotPage } from './postgres.js';
import { loadState, saveState, type JobState } from './state.js';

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
  constructor(
    private readonly cfg: Config,
    private readonly db: pg.Client,
    private readonly fs: Firestore,
    private readonly log: Logger,
  ) {}

  async run(job: JobConfig, opts: RunOptions = {}): Promise<JobResult> {
    const result: JobResult = { job: job.name, ok: true, read: 0, written: 0, unchanged: 0, deleted: 0, skipped: 0 };
    try {
      const state = loadState(this.cfg.stateDir, job.name);
      if (job.mode === 'incremental') await this.incremental(job, state, result, opts);
      else await this.snapshot(job, state, result, opts);
      result.cursor = state.cursor?.value ?? null;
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
      const { rows } = await this.db.query(q.text, q.values);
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

  private async snapshot(job: JobConfig, state: JobState, r: JobResult, opts: RunOptions) {
    const seen: Record<string, string> = {};
    let afterId: string | null = null;
    let pending: Write[] = [];
    const flush = async () => {
      if (opts.dryRun) {
        r.written += pending.length;
      } else {
        await this.fs.commit(pending);
        r.written += pending.length;
      }
      pending = [];
    };

    for (;;) {
      const q = snapshotPage(job, afterId, job.batchSize);
      const { rows } = await this.db.query(q.text, q.values);
      if (rows.length === 0) break;
      r.read += rows.length;
      for (const row of rows) {
        const { id: rawId, data } = splitRow(row);
        afterId = String(rawId);
        const id = toDocId(String(rawId ?? ''));
        if (!id) {
          r.skipped++;
          continue;
        }
        const h = rowHash(data);
        seen[id] = h;
        if (state.hashes[id] === h) {
          r.unchanged++;
          continue;
        }
        pending.push({ kind: 'set', path: `${job.collection}/${id}`, data });
        if (pending.length >= job.batchSize) await flush();
      }
      if (rows.length < job.batchSize) break;
      if (r.read > job.maxRowsPerRun) {
        throw new Error(
          `La consulta devuelve más de maxRowsPerRun (${job.maxRowsPerRun}) filas. ` +
            'El modo snapshot es para tablas chicas; usá modo incremental o subí el límite.',
        );
      }
    }
    await flush();

    // Borrados: ids que estaban en la corrida anterior y ya no aparecen.
    const missing = Object.keys(state.hashes).filter((id) => !(id in seen));
    if (missing.length > 0 && job.deleteMissing) {
      const prev = Object.keys(state.hashes).length;
      if (!job.allowMassDelete && missing.length > 10 && missing.length > prev * 0.5) {
        throw new Error(
          `Se iban a borrar ${missing.length} de ${prev} documentos. Se cancela por seguridad ` +
            '(¿la consulta cambió o devolvió vacío?). Si es correcto, poné "allowMassDelete": true.',
        );
      }
      for (let i = 0; i < missing.length; i += 500) {
        const chunk = missing.slice(i, i + 500);
        if (!opts.dryRun) await this.fs.commit(chunk.map((id) => ({ kind: 'delete' as const, path: `${job.collection}/${id}` })));
        r.deleted += chunk.length;
      }
    }

    if (!opts.dryRun) {
      state.hashes = seen;
      state.lastSuccessAt = new Date().toISOString();
      saveState(this.cfg.stateDir, job.name, state);
    }
  }
}
