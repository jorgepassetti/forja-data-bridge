// Estado local por job (cursor + hash de cada fila) y lock de ejecución única.
import { closeSync, existsSync, mkdirSync, openSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

export interface JobState {
  /** Último cursor confirmado (texto tal cual lo devuelve PostgreSQL) + id para desempatar. */
  cursor: { value: string; id: string } | null;
  /** id de documento -> hash corto del contenido sincronizado. Evita reescribir filas sin cambios. */
  hashes: Record<string, string>;
  lastSuccessAt: string | null;
}

export const emptyState = (): JobState => ({ cursor: null, hashes: {}, lastSuccessAt: null });

export function loadState(dir: string, job: string): JobState {
  const file = join(dir, `${job}.json`);
  if (!existsSync(file)) return emptyState();
  try {
    return { ...emptyState(), ...JSON.parse(readFileSync(file, 'utf8')) };
  } catch {
    // Un estado corrupto no debe frenar todo: se renombra y se arranca de cero
    // (los hashes vacíos solo provocan reescrituras idempotentes).
    renameSync(file, `${file}.corrupt-${Date.now()}`);
    return emptyState();
  }
}

/** Escritura atómica: archivo temporal + rename, para no dejar JSON a medias si se corta la luz. */
export function saveState(dir: string, job: string, state: JobState): void {
  mkdirSync(dir, { recursive: true });
  const file = join(dir, `${job}.json`);
  const tmp = `${file}.tmp`;
  writeFileSync(tmp, JSON.stringify(state));
  renameSync(tmp, file);
}

function pidAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (e: any) {
    return e.code === 'EPERM';
  }
}

/**
 * Lock por archivo. Task Scheduler ya está configurado para no superponer
 * instancias, pero esto también cubre ejecuciones manuales.
 * Un lock es "viejo" si su proceso ya no existe o tiene más de staleMs.
 */
export function acquireLock(dir: string, staleMs = 60 * 60 * 1000): (() => void) | null {
  mkdirSync(dir, { recursive: true });
  const file = join(dir, 'sync.lock');
  for (let attempt = 0; attempt < 2; attempt++) {
    try {
      const fd = openSync(file, 'wx');
      writeFileSync(fd, JSON.stringify({ pid: process.pid, startedAt: new Date().toISOString() }));
      closeSync(fd);
      return () => rmSync(file, { force: true });
    } catch (e: any) {
      if (e.code !== 'EEXIST') throw e;
      let stale = false;
      try {
        const info = JSON.parse(readFileSync(file, 'utf8'));
        stale = !pidAlive(Number(info.pid)) || Date.now() - statSync(file).mtimeMs > staleMs;
      } catch {
        stale = true;
      }
      if (!stale) return null;
      rmSync(file, { force: true });
    }
  }
  return null;
}
