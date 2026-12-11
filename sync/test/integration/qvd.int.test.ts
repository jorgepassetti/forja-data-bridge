// Punta a punta con archivos QVD: .qvd generados con la estructura de HD -> transformaciones -> emulador de Firestore.
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { beforeAll, describe, expect, it } from 'vitest';
import { writeQvd, type Cell } from '../helpers/qvdWriter.js';

const emu = process.env.FIRESTORE_EMULATOR_HOST!;
const authEmu = process.env.FIREBASE_AUTH_EMULATOR_HOST!;
const ROBOT = { email: 'robot@demo-forja.test', password: 'clave-del-robot-123' };
const PROJECT = 'demo-forja';
const bundle = resolve(__dirname, '../../dist/sync.cjs');
const dir = mkdtempSync(join(tmpdir(), 'fdb-qvd-'));
const qvdDir = join(dir, 'qvd');
const D = (dia: number) => ({ n: 46000 + dia, t: `fecha ${dia}` }); // dual fecha (campo DATE)

function qvd(file: string, fields: (string | [string, string])[], rows: Cell[][]) {
  const specs = fields.map((f) => (Array.isArray(f) ? { name: f[0], type: f[1] } : { name: f }));
  const p = join(qvdDir, file);
  writeFileSync(p, writeQvd(file.replace('.qvd', ''), specs, rows));
  return p;
}

const ENC = ['NroMovVenta', 'CodFormulario', 'Signo', 'NetoComprobante', 'TotalComprobante', 'PorDescuento', 'CodCliente', 'CodVendedorAsignado', 'CodVendedorFactura', ['FechaFactura', 'DATE'] as [string, string], 'PeriodoFactura', 'NroFactura', 'capitalize(RazonSocial)', 'Domicilio', 'ZonaFactura'];
const DET = ['NroMovVenta', 'NroRenglon', 'CodArticulo', 'Producto', 'Cantidad', 'Unidades', 'PrecioLista', 'PrecioVenta', 'PrecioCosto', 'CostoVenta'];

function detalleServer1(precio: number, conRenglon2: boolean) {
  const rows: Cell[][] = [
    [100, 1, 'A1', 'Queso Cremoso', 2, 2, 120, precio, 60, 120],
    [101, 1, 'OFERTA 3', 'Oferta', 1, 1, 50, 50, 30, 30],
  ];
  if (conRenglon2) rows.push([100, 2, 'A2', 'Queso Sardo', 1, 1, 80, 80, 40, 40]);
  rows.push([999, 1, 'A1', 'Sin encabezado', 1, 1, 1, 1, 1, 1]);
  return qvd('DetalleServer1.qvd', DET, rows);
}

function runSync(cmd: string, password = ROBOT.password, config = join(dir, 'config.json')) {
  const r = spawnSync(process.execPath, [bundle, cmd, '--config', config], {
    encoding: 'utf8',
    env: { ...process.env, TZ: 'America/Argentina/Buenos_Aires', FORJA_FIREBASE_PASSWORD: password },
  });
  return { code: r.status, out: r.stdout + r.stderr };
}

async function getDoc(path: string) {
  const enc = path.split('/').map(encodeURIComponent).join('/');
  const r = await fetch(`http://${emu}/v1/projects/${PROJECT}/databases/(default)/documents/${enc}`, { headers: { authorization: 'Bearer owner' } });
  return r.status === 404 ? null : ((await r.json()) as any).fields;
}
const n = (v: any) => (v ? Number(v.integerValue ?? v.doubleValue) : undefined);

/** Crea un usuario en el emulador de Auth; con claim role 'sync' si es el robot. */
async function crearUsuario(email: string, password: string, claims?: Record<string, unknown>) {
  const base = `http://${authEmu}/identitytoolkit.googleapis.com/v1`;
  const r = await fetch(`${base}/accounts:signUp?key=demo`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ email, password, returnSecureToken: true }),
  });
  const { localId } = (await r.json()) as any;
  if (claims) {
    await fetch(`${base}/projects/${PROJECT}/accounts:update`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: 'Bearer owner' },
      body: JSON.stringify({ localId, customAttributes: JSON.stringify(claims) }),
    });
  }
}

beforeAll(async () => {
  expect(emu && authEmu, 'correr con npm run test:integration').toBeTruthy();
  await crearUsuario(ROBOT.email, ROBOT.password, { role: 'sync' });
  await crearUsuario('persona@demo-forja.test', 'otra-clave-123');
  mkdirSync(qvdDir);
  qvd('EncabezadoServer1.qvd', ENC, [
    [100, 1, 1, 1000, 1210, 10, 'C1', 'V1', 'V1', D(1), '2025-12', 'A-0001-100', 'Almacen Uno', 'SAN MARTIN 10', 'CENTRO'],
    [101, 3, -1, 500, 605, 0, 'C1', 'V1', 'V1', D(2), '2025-12', 'NC-0001-5', 'Almacen Uno', 'SAN MARTIN 10', 'CENTRO'],
    [102, 0, 1, 1, 1, 0, 'C1', 'V1', 'V1', D(2), '2025-12', 'X', 'x', 'x', 'x'], // CodFormulario 0: se descarta
    [103, 1, 1, 9, 9, 0, 'C1', 'V1', 'V1', { n: 44000, t: 'vieja' }, '2020-06', 'VIEJA', 'x', 'x', 'x'], // antes de "desde"
  ]);
  qvd('EncabezadoServer2.qvd', ENC, [[100, 1, 1, 300, 363, 0, 'C9', 'V2', 'V2', D(3), '2025-12', 'B-0002-100', 'Kiosco Dos', 'MITRE 5', 'NORTE']]);
  detalleServer1(110, true);
  qvd('DetalleServer2.qvd', DET, [[100, 1, 'A1', 'Queso Cremoso', 3, 3, 120, 100, 60, 180]]);
  qvd('Ven_Clientes.qvd', ['CodCliente', 'Vendedor', 'NombreComercial', 'Domicilio', 'ZonaRep', 'ListaPrecio', 'CliEstado'], [
    ['C1', 'V1', 'ALMACEN UNO', 'SAN MARTIN 10', 'Z1', 'L1', 1],
    ['C2', 'V1', 'CERRADO', 'X', 'Z1', 'L1', 0],
  ]);
  qvd('Com_Proveedores.qvd', ['CodProveed', 'RazonSocial'], [['V1', 'JUAN PEREZ'], ['P77', 'LACTEOS SA']]);
  qvd('ZonaRep.qvd', ['Codigo', 'Nombre'], [['Z1', 'ZONA CENTRO']]);
  qvd('Stk_ListaPrecios.qvd', ['CodListaPrecios', 'Nombre', 'ListaConIva', 'PorSobreBase'], [['L1', 'LISTA MAYORISTA', 'S', 10]]);
  qvd('Ven_VendedorCliente.qvd', ['Vendedor', 'CodCliente', 'Zona', 'VisitaLunes', 'VisitaMartes', 'VisitaMiercoles', 'VisitaJueves', 'VisitaViernes', 'VisitaSabado', 'VisitaDomingo'], [['V1', 'C1', 'Z1', 1, 0, 0, 1, 0, 0, 0]]);
  qvd('StkFer_Articulos.qvd', ['CodArticulo_text', 'Descripcion', 'PrecioUnitario', 'PorMargenUtilidad', 'CodigoTazaIVA', 'DetalleMedida', 'UnidadMedida', 'NacionalImportado', 'Peso', 'Equivalencia'], [
    ['A1', 'QUESO CREMOSO', 100, 25, 1, 'KILO', 'KG', '1', 1, 1],
    ['A2', 'QUESO SARDO', 80, 30, 1, 'KILO', 'KG', '9', 1, 1],
  ]);
  qvd('Stk_TiposArticulos.qvd', ['CodigoTipo', 'Descripcion'], [['1', 'NACIONAL']]);

  const cfg = JSON.parse(readFileSync(resolve(__dirname, '../../clients/hd/config.json'), 'utf8'));
  cfg.qvdFolder = qvdDir;
  cfg.firebase.projectId = PROJECT;
  cfg.firebase.apiKey = 'demo';
  cfg.firebase.email = ROBOT.email;
  const abs = (ref: string) => resolve(__dirname, '../../clients/hd', ref.split('#')[0]) + '#' + ref.split('#')[1];
  for (const j of cfg.jobs) for (const k of ['transform', 'generator']) if (j[k]) j[k] = abs(j[k]);
  writeFileSync(join(dir, 'config.json'), JSON.stringify(cfg));
});

describe('sincronización desde QVD (reglas de HD)', () => {
  it('sin contraseña, con contraseña equivocada o sin el rol de robot: error claro', () => {
    expect(runSync('test', '').out).toMatch(/Falta la contraseña del usuario robot/);
    expect(runSync('test', 'mala').out).toMatch(/rechazó el login del usuario robot .*incorrect/);
    const otro = join(dir, 'config-persona.json');
    const c = JSON.parse(readFileSync(join(dir, 'config.json'), 'utf8'));
    c.firebase.email = 'persona@demo-forja.test';
    writeFileSync(otro, JSON.stringify(c));
    const r = runSync('test', 'otra-clave-123', otro);
    expect(r.out).toMatch(/no le da permiso al usuario robot/);
    expect(r.code).toBe(1);
  });

  it('test valida los archivos y las transformaciones', () => {
    const r = runSync('test');
    expect(r.out).toContain('Todo OK');
    expect(r.code, r.out).toBe(0);
  });

  it('primera corrida aplica las reglas de QlikView', async () => {
    const r = runSync('run');
    expect(r.code, r.out).toBe(0);

    // Encabezado: filtro CodFormulario<>0, fecha "desde", signo, clave de cliente, dos bases sin choque de IDs
    const fac = await getDoc('erp_ventas/Server1-100');
    expect(n(fac.NetoComprobante)).toBe(1000);
    expect(fac.KeyClienteMaestro.stringValue).toBe('V1-C1');
    expect(fac.RazonSocial.stringValue).toBe('Almacen Uno');
    expect(fac.Domicilio.stringValue).toBe('San Martin 10');
    expect(fac.FechaFactura.timestampValue).toBe('2025-12-10T03:00:00Z');
    expect(fac['capitalize(RazonSocial)']).toBeUndefined();
    expect(n((await getDoc('erp_ventas/Server1-101')).TotalComprobante)).toBe(-605);
    expect(await getDoc('erp_ventas/Server1-102')).toBeNull();
    expect(await getDoc('erp_ventas/Server1-103')).toBeNull();
    expect(n((await getDoc('erp_ventas/Server2-100')).NetoComprobante)).toBe(300);

    // Detalle: descuento del encabezado, importes, OFERTA, signo de la nota de crédito, sin encabezado = fuera
    const d1 = await getDoc('erp_ventasDetalle/Server1-100-1');
    expect(n(d1.PrecioVenta)).toBe(99); // 110 - 10%
    expect(n(d1.ImporteNetoLinea)).toBe(198);
    expect(n(d1.UtilidadNetoLinea)).toBe(78);
    expect(d1.KeyClienteMaestro.stringValue).toBe('V1-C1');
    const nc = await getDoc('erp_ventasDetalle/Server1-101-1');
    expect(nc.Producto.stringValue).toBe('Sardo San Lucas');
    expect(n(nc.Cantidad)).toBe(-1);
    expect(n(nc.ImporteNetoLinea)).toBe(-50);
    expect(await getDoc('erp_ventasDetalle/Server1-999-1')).toBeNull();
    expect(n((await getDoc('erp_ventasDetalle/Server2-100-1')).ImporteNetoLinea)).toBe(300);

    // Maestros
    const cli = await getDoc('erp_clientes/V1-C1');
    expect(cli.ClienteMaestro.stringValue).toBe('Almacen Uno');
    expect(cli.VendedorAsignado.stringValue).toBe('Juan Perez');
    expect(cli.ZonaReparto.stringValue).toBe('Zona Centro');
    expect(cli.ListaPrecioCliente.stringValue).toBe('Lista Mayorista');
    expect(cli.DiasVisita.arrayValue.values.map((v: any) => v.stringValue)).toEqual(['Lunes', 'Jueves']);
    expect(await getDoc('erp_clientes/V1-C2')).toBeNull();
    expect((await getDoc('erp_articulos/A1')).TipoProducto.stringValue).toBe('Nacional');
    expect((await getDoc('erp_articulos/A2')).TipoProducto.stringValue).toBe('Sin Tipo Producto');
    expect(n((await getDoc('erp_listasPrecios/L1')).DtoListaPrecio)).toBe(0.1);
    expect(await getDoc('erp_vendedores/V1')).toBeTruthy();
    expect(await getDoc('erp_vendedores/P77')).toBeNull();

    // Resumen mensual para el tablero: neto del encabezado, utilidad del detalle, clientes 1/2+ compras
    const res = await getDoc('erp_resumen/2025-12');
    expect(n(res.neto)).toBe(800); // 1000 - 500 (nota de crédito) + 300 (otra base)
    expect(n(res.netoLineas)).toBe(520); // 198 - 50 + 72 + 300
    expect(n(res.utilidad)).toBe(210); // 78 - 20 + 32 + 120
    expect(n(res.comprobantes)).toBe(3);
    expect(n(res.notasCredito)).toBe(1);
    expect(n(res.clientes)).toBe(2);
    expect(n(res.clientes1)).toBe(2);
    const vend = JSON.parse(res.porVendedor.stringValue);
    expect(vend.find((v: any) => v.k === 'V1')).toMatchObject({ neto: 500, util: 90, comp: 2, cli: 1 });
    const det = await getDoc('erp_resumen/2025-12-detalle');
    const arts = JSON.parse(det.porArticulo.stringValue);
    expect(arts.find((a: any) => a.k === 'A1')).toMatchObject({ netoL: 498, util: 198, t: 'Nacional', cli: 2 });
    expect(arts.find((a: any) => a.k === 'OFERTA 3').n).toBe('Sardo San Lucas');
    expect(JSON.parse(det.porCliente.stringValue).find((c: any) => c.k === 'V1-C1')).toMatchObject({ n: 'Almacen Uno', neto: 500 });
    expect(await getDoc('erp_resumen/2020-06')).toBeTruthy(); // el resumen va más atrás que el detalle (desde 2019)

    const st = await getDoc('_bridge/hd-qlikview');
    expect(st.ok.booleanValue).toBe(true);
  });

  it('si los .qvd no cambiaron, no lee nada', () => {
    const r = runSync('run');
    expect(r.code, r.out).toBe(0);
    expect(r.out.match(/"unchangedFiles":true/g)?.length).toBe(8);
  });

  it('cuando cambia un .qvd: actualiza lo modificado y borra lo que ya no está', async () => {
    const p = detalleServer1(200, false); // cambia el precio y desaparece el renglón 2
    utimesSync(p, new Date(), new Date(Date.now() + 5000));
    const r = runSync('run');
    expect(r.code, r.out).toBe(0);
    expect(r.out).toMatch(/\[ventasDetalle\] ok .*"written":1,"unchanged":2,"deleted":1/);
    expect(r.out).toMatch(/\[ventas\] ok .*"unchangedFiles":true/);
    expect(n((await getDoc('erp_ventasDetalle/Server1-100-1')).PrecioVenta)).toBe(180);
    expect(await getDoc('erp_ventasDetalle/Server1-100-2')).toBeNull();
    // el resumen se recalcula: utilidad 2*(180-60)=240 - 20 + 120
    expect(n((await getDoc('erp_resumen/2025-12')).utilidad)).toBe(340);
  });

  it('pasado el tiempo máximo de la corrida no escribe más y lo deja para la próxima', () => {
    const c = JSON.parse(readFileSync(join(dir, 'config.json'), 'utf8'));
    c.maxRunMinutes = 0;
    c.stateDir = join(dir, 'state-tiempo');
    const otro = join(dir, 'config-tiempo.json');
    writeFileSync(otro, JSON.stringify(c));
    const r = runSync('run', ROBOT.password, otro);
    expect(r.code, r.out).toBe(0);
    expect(r.out).toMatch(/\[clientes\] ok .*"written":0.*"more":true/);
    expect(r.out).toContain('se alcanzó el tiempo máximo de la corrida');
  });

  it('inspect-qvd muestra estructura y origen', () => {
    const r = spawnSync(process.execPath, [bundle, 'inspect-qvd', join(qvdDir, 'Ven_Clientes.qvd'), '--filas', '1'], { encoding: 'utf8' });
    expect(r.status).toBe(0);
    expect(r.stdout).toContain('Registros: 2');
    expect(r.stdout).toContain('SQLOLEDB');
    expect(r.stdout).toContain('"NombreComercial":"ALMACEN UNO"');
  });
});
