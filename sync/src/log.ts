// Log a consola y a logs/sync-AAAA-MM-DD.log, con limpieza de archivos viejos.
import { appendFileSync, mkdirSync, readdirSync, rmSync, statSync } from 'node:fs';
import { join } from 'node:path';

export type Level = 'INFO' | 'WARN' | 'ERROR';

/** Quita cosas que parezcan secretos antes de escribir (defensa extra). */
export function redact(text: string): string {
  return text
    .replace(/-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----/g, '[CLAVE PRIVADA OCULTA]')
    .replace(/(password|passwd|pwd|secret|token|private_key)(["']?\s*[:=]\s*["']?)[^\s"',;]+/gi, '$1$2***')
    .replace(/(\/\/[^/\s:@]+:)[^@\s/]+@/g, '$1***@')
    .replace(/Bearer\s+[A-Za-z0-9._-]+/g, 'Bearer ***');
}

export class Logger {
  constructor(
    private readonly dir: string | null,
    private readonly quiet = false,
  ) {
    if (dir) mkdirSync(dir, { recursive: true });
  }

  log(level: Level, msg: string, extra?: Record<string, unknown>): void {
    const line = redact(`${new Date().toISOString()} ${level} ${msg}${extra ? ' ' + JSON.stringify(extra) : ''}`);
    if (!this.quiet || level !== 'INFO') (level === 'ERROR' ? console.error : console.log)(line);
    if (this.dir) {
      const day = new Date().toISOString().slice(0, 10);
      try {
        appendFileSync(join(this.dir, `sync-${day}.log`), line + '\n');
      } catch {
        /* un fallo de disco en el log no debe tirar la sincronización */
      }
    }
  }

  info(msg: string, extra?: Record<string, unknown>) {
    this.log('INFO', msg, extra);
  }
  warn(msg: string, extra?: Record<string, unknown>) {
    this.log('WARN', msg, extra);
  }
  error(msg: string, extra?: Record<string, unknown>) {
    this.log('ERROR', msg, extra);
  }

  cleanup(retentionDays: number): void {
    if (!this.dir) return;
    const limit = Date.now() - retentionDays * 86400_000;
    for (const f of readdirSync(this.dir)) {
      if (!/^sync-\d{4}-\d{2}-\d{2}\.log$/.test(f)) continue;
      const p = join(this.dir, f);
      if (statSync(p).mtimeMs < limit) rmSync(p, { force: true });
    }
  }
}
