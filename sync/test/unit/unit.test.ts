import { mkdtempSync, writeFileSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { generateKeyPairSync, createVerify } from 'node:crypto';
import { describe, expect, it } from 'vitest';
import { ConfigError, parseConfig } from '../../src/config.js';
import { buildJwt, toDocId, toValue } from '../../src/firestore.js';
import { redact } from '../../src/log.js';
import { incrementalPage, snapshotPage } from '../../src/postgres.js';
import { HttpError, withRetry } from '../../src/retry.js';
import { acquireLock, loadState, saveState } from '../../src/state.js';
import { rowHash } from '../../src/sync.js';

const base = {
  postgres: { host: 'h', database: 'd', user: 'u' },
  firebase: { projectId: 'p' },
  jobs: [{ name: 'ventas', collection: 'ventas', query: 'SELECT * FROM v;', idColumn: 'id', cursorColumn: 'upd' }],
};

describe('config', () => {
  it('aplica valores por defecto e infiere el modo', () => {
    const c = parseConfig(base, '/base');
    expect(c.jobs[0].mode).toBe('incremental');
    expect(c.jobs[0].query).toBe('SELECT * FROM v');
    expect(c.jobs[0].batchSize).toBe(500);
    expect(c.stateDir).toBe('/base/state');
    expect(c.postgres!.port).toBe(5432);
  });

  it('rechaza consultas que no son SELECT o tienen varias sentencias', () => {
    const bad = (query: string) => parseConfig({ ...base, jobs: [{ ...base.jobs[0], query }] }, '/');
    expect(() => bad('DELETE FROM v')).toThrow(ConfigError);
    expect(() => bad('SELECT 1; DROP TABLE v')).toThrow(ConfigError);
  });

  it('rechaza rutas de colección inválidas y batch > 500', () => {
    expect(() => parseConfig({ ...base, jobs: [{ ...base.jobs[0], collection: 'a/b' }] }, '/')).toThrow(ConfigError);
    expect(() => parseConfig({ ...base, jobs: [{ ...base.jobs[0], batchSize: 501 }] }, '/')).toThrow(ConfigError);
  });

  it('incremental sin cursorColumn es un error', () => {
    expect(() => parseConfig({ ...base, jobs: [{ ...base.jobs[0], mode: 'incremental', cursorColumn: undefined }] }, '/')).toThrow(
      /cursorColumn/,
    );
  });
});

describe('conversión a Firestore', () => {
  it('convierte tipos', () => {
    expect(toValue(5)).toEqual({ integerValue: '5' });
    expect(toValue(5.5)).toEqual({ doubleValue: 5.5 });
    expect(toValue('x')).toEqual({ stringValue: 'x' });
    expect(toValue(null)).toEqual({ nullValue: null });
    expect(toValue(new Date('2026-01-02T03:04:05Z'))).toEqual({ timestampValue: '2026-01-02T03:04:05.000Z' });
    expect(toValue(Buffer.from('hi'))).toEqual({ bytesValue: 'aGk=' });
    expect(toValue([1, [2]])).toEqual({ arrayValue: { values: [{ integerValue: '1' }, { stringValue: '[2]' }] } });
    expect(toValue({ a: true })).toEqual({ mapValue: { fields: { a: { booleanValue: true } } } });
    expect(toValue(NaN)).toEqual({ stringValue: 'NaN' });
  });

  it('genera IDs de documento válidos', () => {
    expect(toDocId('A-0001/2')).toBe('A-0001%2F2');
    expect(toDocId('..')).toBe('id-..');
    expect(toDocId('__x__')).toBe('id-__x__');
    expect(toDocId('  ')).toBeNull();
    expect(toDocId('42')).toBe('42');
  });

  it('firma un JWT verificable', () => {
    const { privateKey, publicKey } = generateKeyPairSync('rsa', { modulusLength: 2048 });
    const jwt = buildJwt({ client_email: 'x@y.iam', private_key: privateKey.export({ type: 'pkcs8', format: 'pem' }) as string }, 1000);
    const [h, p, s] = jwt.split('.');
    expect(JSON.parse(Buffer.from(p, 'base64url').toString())).toMatchObject({ iss: 'x@y.iam', iat: 1000, exp: 4600 });
    expect(createVerify('RSA-SHA256').update(`${h}.${p}`).verify(publicKey, Buffer.from(s, 'base64url'))).toBe(true);
  });
});

describe('consultas paginadas', () => {
  const job = parseConfig(base, '/').jobs[0];

  it('primera página incremental sin cursor', () => {
    const q = incrementalPage(job, null, 10);
    expect(q.text).toContain('FROM (SELECT * FROM v) q');
    expect(q.text).toContain('ORDER BY q."upd", q."id" LIMIT $1');
    expect(q.values).toEqual([10]);
  });

  it('keyset (cursor, id) para no perder empates', () => {
    const q = incrementalPage(job, { value: '2026-01-01 10:00:00', id: '7' }, 10);
    expect(q.text).toContain('q."upd" >= $1 AND (q."upd" > $1 OR q."id" > $2)');
    expect(q.values).toEqual(['2026-01-01 10:00:00', '7', 10]);
  });

  it('usa initialCursor en la primera corrida', () => {
    const q = incrementalPage({ ...job, initialCursor: '2026-01-01' }, null, 5);
    expect(q.values).toEqual(['2026-01-01', 5]);
  });

  it('escapa identificadores', () => {
    const q = snapshotPage({ ...job, idColumn: 'raro"col' }, '3', 5);
    expect(q.text).toContain('q."raro""col" > $1');
  });
});

describe('hash, redacción, reintentos', () => {
  it('el hash no depende del orden de las claves', () => {
    expect(rowHash({ a: 1, b: new Date(0) })).toBe(rowHash({ b: new Date(0), a: 1 }));
    expect(rowHash({ a: 1 })).not.toBe(rowHash({ a: 2 }));
  });

  it('redacta secretos', () => {
    const s = redact('password=Sup3r http://user:clave@proxy:8080 Bearer abc.def "private_key": "-----BEGIN PRIVATE KEY-----\nAAA\n-----END PRIVATE KEY-----"');
    expect(s).not.toMatch(/Sup3r|clave@|abc\.def|AAA/);
  });

  it('reintenta errores transitorios y no los definitivos', async () => {
    let n = 0;
    const ok = await withRetry(async () => {
      if (++n < 3) throw new HttpError(503, 'x');
      return 'ok';
    }, { sleep: async () => {} });
    expect(ok).toBe('ok');
    let m = 0;
    await expect(
      withRetry(async () => {
        m++;
        throw new HttpError(403, 'no');
      }, { sleep: async () => {} }),
    ).rejects.toThrow('403');
    expect(m).toBe(1);
  });
});

describe('estado y lock', () => {
  it('guarda y recupera estado; tolera archivo corrupto', () => {
    const dir = mkdtempSync(join(tmpdir(), 'fdb-'));
    saveState(dir, 'j', { cursor: { value: 'a', id: '1' }, hashes: { x: 'h' }, lastSuccessAt: null });
    expect(loadState(dir, 'j').cursor).toEqual({ value: 'a', id: '1' });
    writeFileSync(join(dir, 'k.json'), '{roto');
    expect(loadState(dir, 'k').hashes).toEqual({});
  });

  it('no permite dos ejecuciones simultáneas y limpia locks huérfanos', () => {
    const dir = mkdtempSync(join(tmpdir(), 'fdb-'));
    const release = acquireLock(dir)!;
    expect(release).toBeTypeOf('function');
    expect(acquireLock(dir)).toBeNull();
    release();
    expect(existsSync(join(dir, 'sync.lock'))).toBe(false);
    writeFileSync(join(dir, 'sync.lock'), JSON.stringify({ pid: 999999, startedAt: '' }));
    const again = acquireLock(dir);
    expect(again).toBeTypeOf('function');
    again!();
  });
});
