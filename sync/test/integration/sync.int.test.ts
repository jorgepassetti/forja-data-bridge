// Prueba de punta a punta: PostgreSQL temporal (initdb local) -> emulador de Firestore.
// Ejecutar con: npm run test:integration  (requiere initdb/pg_ctl en el PATH y Java para el emulador)
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import pg from 'pg';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';

const PORT = 55433;
const dir = mkdtempSync(join(tmpdir(), 'fdb-int-'));
const dataDir = join(dir, 'pgdata');
const emu = process.env.FIRESTORE_EMULATOR_HOST!;
const PROJECT = 'demo-forja';
const bundle = resolve(__dirname, '../../dist/sync.cjs');
let admin: pg.Client;

function runSync(cmd: string, config: string) {
  const r = spawnSync(process.execPath, [bundle, cmd, '--config', config], { encoding: 'utf8', env: { ...process.env } });
  return { code: r.status, out: r.stdout + r.stderr };
}

async function getDoc(path: string) {
  const enc = path.split('/').map(encodeURIComponent).join('/');
  const r = await fetch(`http://${emu}/v1/projects/${PROJECT}/databases/(default)/documents/${enc}`, {
    headers: { authorization: 'Bearer owner' },
  });
  return r.status === 404 ? null : ((await r.json()) as any).fields;
}

beforeAll(async () => {
  expect(emu, 'correr con npm run test:integration').toBeTruthy();
  execFileSync('initdb', ['-D', dataDir, '-U', 'postgres', '--auth=trust', '-E', 'UTF8'], { stdio: 'ignore' });
  execFileSync('pg_ctl', ['-D', dataDir, '-o', `-p ${PORT} -k ${dir} -c listen_addresses=127.0.0.1`, '-l', join(dir, 'pg.log'), '-w', 'start'], {
    stdio: 'ignore',
  });
  admin = new pg.Client({ host: '127.0.0.1', port: PORT, user: 'postgres', database: 'postgres' });
  await admin.connect();
  await admin.query(`
    CREATE TABLE ventas (id int PRIMARY KEY, fecha date, total numeric(12,2), cliente text, actualizado timestamp NOT NULL);
    CREATE TABLE clientes (codigo text PRIMARY KEY, nombre text);
    INSERT INTO ventas SELECT g, '2026-12-01', g * 10.5, 'C' || g, '2026-12-01 10:00:00' FROM generate_series(1, 1203) g;
    INSERT INTO clientes VALUES ('C1','Uno'),('C2','Dos'),('C/3','Tres');
    CREATE ROLE lectura LOGIN; GRANT SELECT ON ventas, clientes TO lectura;
  `);

  const cfg = {
    agentId: 'test',
    postgres: { host: '127.0.0.1', port: PORT, database: 'postgres', user: 'lectura' },
    firebase: { projectId: PROJECT },
    jobs: [
      { name: 'ventas', collection: 'ventas', query: 'SELECT id, fecha, total, cliente, actualizado FROM ventas', idColumn: 'id', cursorColumn: 'actualizado', batchSize: 500 },
      { name: 'clientes', collection: 'clientes', mode: 'snapshot', query: 'SELECT codigo, nombre FROM clientes', idColumn: 'codigo', deleteMissing: true },
    ],
  };
  writeFileSync(join(dir, 'config.json'), JSON.stringify(cfg));
}, 60000);

afterAll(async () => {
  await admin?.end();
  spawnSync('pg_ctl', ['-D', dataDir, '-m', 'immediate', 'stop'], { stdio: 'ignore' });
});

describe('sincronización de punta a punta', () => {
  const config = () => join(dir, 'config.json');

  it('test valida Postgres, consultas y Firestore', () => {
    const r = runSync('test', config());
    expect(r.out).toContain('Todo OK');
    expect(r.code).toBe(0);
  });

  it('primera corrida copia todo (empates de cursor en 3 páginas)', async () => {
    const r = runSync('run', config());
    expect(r.code, r.out).toBe(0);
    expect(r.out).toMatch(/\[ventas\] ok .*"read":1203,"written":1203/);
    const v = await getDoc('ventas/1203');
    expect(v.total).toEqual({ doubleValue: 12631.5 });
    expect(v.fecha.timestampValue).toBeTruthy();
    expect(v._syncedAt.timestampValue).toBeTruthy();
    expect(await getDoc('clientes/C%2F3')).toMatchObject({ nombre: { stringValue: 'Tres' } });
    const status = await getDoc('_bridge/test');
    expect(status.ok).toEqual({ booleanValue: true });
  });

  it('segunda corrida sin cambios no escribe nada', () => {
    const r = runSync('run', config());
    expect(r.out).toMatch(/\[ventas\] ok .*"read":0,"written":0/);
    expect(r.out).toMatch(/\[clientes\] ok .*"read":3,"written":0,"unchanged":3/);
  });

  it('toma modificaciones y borrados', async () => {
    await admin.query(`UPDATE ventas SET total = 1, actualizado = '2026-12-02 09:00' WHERE id = 5`);
    await admin.query(`INSERT INTO ventas VALUES (5000, '2026-12-02', 99, 'C9', '2026-12-02 09:00')`);
    await admin.query(`DELETE FROM clientes WHERE codigo = 'C2'`);
    const r = runSync('run', config());
    expect(r.code, r.out).toBe(0);
    expect(r.out).toMatch(/\[ventas\] ok .*"read":2,"written":2/);
    expect(r.out).toMatch(/\[clientes\] ok .*"deleted":1/);
    expect((await getDoc('ventas/5')).total).toEqual({ integerValue: '1' });
    expect(await getDoc('ventas/5000')).toBeTruthy();
    expect(await getDoc('clientes/C2')).toBeNull();
  });

  it('frena un borrado masivo', async () => {
    await admin.query(`DELETE FROM clientes`);
    await admin.query(`INSERT INTO clientes SELECT 'X' || g, 'n' FROM generate_series(1, 20) g`);
    runSync('run', config());
    await admin.query(`DELETE FROM clientes`);
    const r = runSync('run', config());
    expect(r.code).toBe(1);
    expect(r.out).toContain('Se cancela por seguridad');
    expect(await getDoc('clientes/X1')).toBeTruthy();
  });

  it('la sesión es de solo lectura', async () => {
    await admin.query('CREATE SEQUENCE s; GRANT USAGE ON SEQUENCE s TO lectura');
    const cfgPath = join(dir, 'config-rw.json');
    const cfg = JSON.parse(readFileSync(config(), 'utf8'));
    cfg.jobs = [{ name: 'malo', collection: 'x', mode: 'snapshot', query: "SELECT nextval('s') AS id", idColumn: 'id' }];
    writeFileSync(cfgPath, JSON.stringify(cfg));
    const r = runSync('run', cfgPath);
    expect(r.code).toBe(1);
    expect(r.out).toMatch(/read-only transaction/);
    const { rows } = await admin.query('SELECT last_value::int n, is_called FROM s');
    expect(rows[0].is_called).toBe(false);
  });
});
