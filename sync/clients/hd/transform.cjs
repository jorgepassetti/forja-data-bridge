// Transformaciones para HD: replican las reglas del script de QlikView
// (AnalisisVentasFinal.qvw) al leer los .qvd del extractor.
//
// Cada función recibe una fila del .qvd y el contexto:
//   ctx.origen  -> archivo sin .qvd (ej. "EncabezadoServer1")
//   ctx.params  -> "params" del job en config.json
//   ctx.index(archivo, campo | fn) -> Map clave -> fila (left join / applymap de QlikView)
// y devuelve el documento a guardar, o null para descartar la fila.
// Se conservan todos los campos originales del .qvd y se agregan/ajustan los calculados.
'use strict';

// capitalize() de QlikView: primera letra de cada palabra en mayúscula, el resto en minúscula.
function cap(v) {
  if (v === null || v === undefined) return v;
  return String(v)
    .toLowerCase()
    .replace(/(^|[\s\-/.(])(\p{L})/gu, (_, sep, letra) => sep + letra.toUpperCase());
}

const num = (v, def = 0) => (typeof v === 'number' && Number.isFinite(v) ? v : def);
const txt = (v) => (v === null || v === undefined ? null : String(v));
/** "EncabezadoServer1" -> "Server1": las dos bases del sistema de gestión. */
const base = (origen) => (origen.match(/(Server\d+)$/i) || [null, 'Server'])[1];

function desde(ctx) {
  return ctx.params.desde ? new Date(`${ctx.params.desde}T00:00:00`) : null;
}

// --- Encabezado de comprobantes ------------------------------------------------
// QlikView: FROM EncabezadoServerN.qvd where CodFormulario<>0, importes * Signo,
// KeyClienteMaestro = CodVendedorAsignado & '-' & CodCliente.
const IMPORTES_ENCABEZADO = [
  'NetoComprobante', 'NoGravado', 'TotImpuInternos', 'IVAComprobante',
  'RecargoIVA', 'PercepcionIVA', 'TotalComprobante', 'CantBultos',
];

function encabezadoValido(r) {
  return r && r.CodFormulario !== null && r.CodFormulario !== undefined && Number(r.CodFormulario) !== 0;
}

exports.ventas = (r, ctx) => {
  if (!encabezadoValido(r)) return null;
  const d = desde(ctx);
  if (d && r.FechaFactura instanceof Date && r.FechaFactura < d) return null;
  const signo = num(r.Signo, 1) || 1;
  const doc = { ...r, base: base(ctx.origen) };
  for (const f of IMPORTES_ENCABEZADO) if (typeof r[f] === 'number') doc[f] = r[f] * signo;
  doc.KeyClienteMaestro = `${r.CodVendedorAsignado}-${r.CodCliente}`;
  // En el .qvd el campo se llama literalmente "capitalize(RazonSocial)"
  doc.RazonSocial = r['capitalize(RazonSocial)'] ?? cap(r.RazonSocial);
  delete doc['capitalize(RazonSocial)'];
  doc.Domicilio = cap(r.Domicilio);
  doc.ZonaFactura = cap(r.ZonaFactura);
  doc.PeriodoEstadistica = r.PeriodoFactura;
  return doc;
};

// --- Detalle de comprobantes ---------------------------------------------------
// QlikView: cantidades e importes * applymap('SignoNroMov', NroMovVenta, 1);
// PrecioVenta = Tmp_PrecioVenta - Tmp_PrecioVenta * PorDescuento(encabezado) / 100;
// ImporteNetoLinea y UtilidadNetoLinea; productos "OFERTA n" renombrados.
const OFERTAS = {
  'OFERTA 1': 'Cremoso La Paulina',
  'OFERTA 2': 'Cremoso La Paulina',
  'OFERTA 4': 'Senda La Paulina',
  'OFERTA 5': 'Senda La Paulina',
  'OFERTA 3': 'Sardo San Lucas',
  'OFERTA 7': 'Dambo  La Paulina',
  'OFERTA 8': 'Muzarella San Lucas',
  'OFERTA 9': 'Por Salut La Paulina',
  'OFERTA 10': 'Barra/Tybo San Lucas',
  'OFERTA 11': 'Tybo Ricrem',
  'OFERTA 12': 'Cuartirolo  Ricrem',
  'OFERTA6': 'Cremoso San Lucas',
};

/** Importes de una línea de detalle (mismas fórmulas que el script de QlikView). */
function calcLinea(r, signo, descuento) {
  const s = signo || 1;
  const cantidad = num(r.Cantidad) * s;
  const tmpPrecio = num(r.PrecioVenta) * s;
  const precioCosto = num(r.PrecioCosto) * s;
  const precioVenta = tmpPrecio - (tmpPrecio * descuento) / 100;
  return {
    cantidad,
    unidades: num(r.Unidades) * s,
    precioCosto,
    precioVenta,
    importe: cantidad * precioVenta * s,
    utilidad: cantidad * (precioVenta - precioCosto) * s,
  };
}

exports.ventasDetalle = (r, ctx) => {
  // Diferencia con QlikView: allá el mapping de signo y el descuento se toman del Encabezado
  // de las DOS bases juntas; acá se usa el de la misma base (evita cruces si NroMovVenta se repite).
  const enc = ctx.index(ctx.origen.replace(/^Detalle/i, 'Encabezado') + '.qvd', 'NroMovVenta').get(String(r.NroMovVenta));
  // Sin encabezado válido QlikView deja PrecioVenta en NULL: esas filas no sirven para análisis.
  if (!encabezadoValido(enc)) return null;
  const d = desde(ctx);
  if (d && enc.FechaFactura instanceof Date && enc.FechaFactura < d) return null;

  const s = num(enc.Signo, 1) || 1;
  const descuento = num(enc.PorDescuento, 0);
  const l = calcLinea(r, s, descuento);
  const codArticulo = txt(r.CodArticulo);

  return {
    ...r,
    base: base(ctx.origen),
    Cantidad: l.cantidad,
    Unidades: l.unidades,
    PrecioLista: num(r.PrecioLista) * s,
    PrecioCosto: l.precioCosto,
    CostoVenta: num(r.CostoVenta) * s,
    PrecioVenta: l.precioVenta,
    DescuentoEncabezado: descuento,
    ImporteNetoLinea: l.importe,
    UtilidadNetoLinea: l.utilidad,
    CodArticulo: codArticulo,
    Producto: OFERTAS[codArticulo] || r.Producto,
    // Datos del encabezado, para poder filtrar el detalle sin cruzar colecciones en Firestore
    FechaFactura: enc.FechaFactura ?? null,
    PeriodoFactura: enc.PeriodoFactura ?? null,
    CodCliente: enc.CodCliente ?? null,
    KeyClienteMaestro: `${enc.CodVendedorAsignado}-${enc.CodCliente}`,
    CodVendedorFactura: enc.CodVendedorFactura ?? null,
    NroFactura: enc.NroFactura ?? null,
  };
};

// --- Clientes ------------------------------------------------------------------
// QlikView: Ven_Clientes where CliEstado=1, KeyClienteMaestro = Vendedor & '-' & CodCliente,
// + nombre del vendedor (Com_Proveedores), zona de reparto (ZonaRep) y días de visita (Ven_VendedorCliente).
const DIAS = ['Lunes', 'Martes', 'Miercoles', 'Jueves', 'Viernes', 'Sabado', 'Domingo'];

exports.clientes = (r, ctx) => {
  if (Number(r.CliEstado) !== 1) return null;
  const key = `${r.Vendedor}-${r.CodCliente}`;
  const vendedor = ctx.index('Com_Proveedores.qvd', 'CodProveed').get(String(r.Vendedor));
  const zona = ctx.index('ZonaRep.qvd', 'Codigo').get(String(r.ZonaRep));
  const lista = ctx.index('Stk_ListaPrecios.qvd', 'CodListaPrecios').get(String(r.ListaPrecio));
  const visita = ctx.index('Ven_VendedorCliente.qvd', (x) => `${x.Vendedor}-${x.CodCliente}`).get(key);
  const dias = visita ? DIAS.filter((d) => Number(visita[`Visita${d}`]) === 1) : [];
  return {
    ...r,
    KeyClienteMaestro: key,
    ClienteMaestro: cap(r.NombreComercial),
    DomicilioMaestro: cap(r.Domicilio),
    VendedorAsignado: vendedor ? cap(vendedor.RazonSocial) : null,
    ZonaReparto: zona ? cap(zona.Nombre) : null,
    ListaPrecioCliente: lista ? cap(lista.Nombre) : null,
    CodZona: visita ? visita.Zona ?? null : null,
    DiasVisita: dias,
  };
};

// --- Artículos -----------------------------------------------------------------
// QlikView: StkFer_Articulos + tipo de producto (Stk_TiposArticulos por NacionalImportado).
exports.articulos = (r, ctx) => {
  const codTipo = txt(r.NacionalImportado);
  const tipo = ctx.index('Stk_TiposArticulos.qvd', 'CodigoTipo').get(String(codTipo));
  const doc = {
    ...r,
    CodArticulo: txt(r.CodArticulo_text ?? r.CodArticulo),
    PorMargen: typeof r.PorMargenUtilidad === 'number' ? r.PorMargenUtilidad / 100 : null,
    CodigoTasaIva: r.CodigoTazaIVA ?? null,
    DetalleMedida: cap(r.DetalleMedida),
    CodTipoProducto: !codTipo || codTipo === '0' ? '0' : codTipo,
    TipoProducto: tipo && tipo.Descripcion ? cap(tipo.Descripcion) : 'Sin Tipo Producto',
  };
  return doc;
};

// --- Listas de precios, zonas y vendedores --------------------------------------
exports.listasPrecios = (r) => ({
  ...r,
  ListaPrecio: cap(r.Nombre),
  DtoListaPrecio: typeof r.PorSobreBase === 'number' ? r.PorSobreBase / 100 : null,
});

exports.zonas = (r) => ({ ...r, ZonaReparto: cap(r.Nombre) });

// Com_Proveedores tiene proveedores y vendedores: solo se guardan los que son vendedores de algún cliente.
exports.vendedores = (r, ctx) => {
  const usados = ctx.index('Ven_Clientes.qvd', 'Vendedor');
  if (!usados.has(String(r.CodProveed))) return null;
  return { CodVendedor: r.CodProveed, Vendedor: cap(r.RazonSocial) };
};

// --- Resúmenes para el tablero de ventas del CRM -------------------------------
// Un documento por mes ("2026-03") con totales y cortes chicos (vendedor, zona, tipo de producto,
// día) y otro ("2026-03-detalle") con los cortes grandes (cliente, artículo). Los cortes van como
// texto JSON: un solo campo por corte (Firestore limita la cantidad de campos por documento).
// Mismas reglas que el resto: comprobantes con CodFormulario<>0, importes * Signo, neto del
// encabezado, utilidad y cantidades del detalle; "clientes con 1 / 2+ compras" como la tabla
// Estadistica del script (facturas = CodFormulario 1 o 2, fechas distintas en el mes).
const r2 = (n) => Math.round(n * 100) / 100;

function acumulador(extra) {
  return { neto: 0, netoL: 0, util: 0, comp: 0, clientes: new Set(), ...extra };
}
function tabla(map, orden = 'neto') {
  return JSON.stringify(
    [...map.values()]
      .map(({ clientes, ...a }) => {
        const o = { ...a, cli: clientes ? clientes.size : undefined };
        for (const k of ['neto', 'netoL', 'util', 'cant', 'unid']) if (typeof o[k] === 'number') o[k] = r2(o[k]);
        return o;
      })
      .sort((a, b) => (b[orden] || 0) - (a[orden] || 0)),
  );
}
function obtener(map, k, crear) {
  let a = map.get(k);
  if (!a) map.set(k, (a = crear()));
  return a;
}

exports.resumenVentas = function* (ctx) {
  const d = desde(ctx);
  const meses = new Map();
  const mes = (periodo) =>
    obtener(meses, periodo, () => ({
      neto: 0, comp: 0, nc: 0, netoNC: 0, netoL: 0, util: 0, cant: 0, unid: 0,
      fechasCliente: new Map(), vend: new Map(), zona: new Map(), tipo: new Map(), dia: new Map(), cli: new Map(), art: new Map(),
    }));
  // Encabezados válidos, en forma compacta, para cruzar el detalle sin guardar filas enteras.
  const cab = new Map();

  for (const file of ['EncabezadoServer1.qvd', 'EncabezadoServer2.qvd']) {
    const origen = file.replace(/\.qvd$/i, '');
    const sub = { ...ctx, origen };
    for (const r of ctx.rows(file)) {
      const v = exports.ventas(r, sub);
      if (!v) continue;
      const f = v.FechaFactura instanceof Date ? v.FechaFactura : null;
      if (!f && d) continue;
      const periodo = /^\d{4}-\d{2}$/.test(String(v.PeriodoFactura))
        ? String(v.PeriodoFactura)
        : f ? `${f.getFullYear()}-${String(f.getMonth() + 1).padStart(2, '0')}` : null;
      if (!periodo) continue;
      const m = mes(periodo);
      const neto = num(v.NetoComprobante);
      const signo = num(r.Signo, 1) || 1;
      const key = v.KeyClienteMaestro;
      const vendK = txt(v.CodVendedorAsignado) ?? '-';
      const vendN = cap(v.VendedorAsignado) || vendK;
      const zonaN = v.ZonaFactura || 'Sin zona';
      m.neto += neto;
      m.comp++;
      if (signo < 0) { m.nc++; m.netoNC += neto; }
      const formulario = Number(r.CodFormulario);
      if ((formulario === 1 || formulario === 2) && f) obtener(m.fechasCliente, key, () => new Set()).add(f.getDate());
      for (const a of [
        obtener(m.vend, vendK, () => acumulador({ k: vendK, n: vendN })),
        obtener(m.zona, zonaN, () => acumulador({ k: zonaN, n: zonaN })),
      ]) { a.neto += neto; a.comp++; a.clientes.add(key); }
      const c = obtener(m.cli, key, () => ({ k: key, n: v.RazonSocial || cap(v.Cliente) || key, v: vendN, z: zonaN, neto: 0, netoL: 0, util: 0, comp: 0 }));
      c.neto += neto; c.comp++;
      if (f) { const dd = obtener(m.dia, f.getDate(), () => ({ d: f.getDate(), neto: 0, comp: 0 })); dd.neto += neto; dd.comp++; }
      cab.set(`${base(origen)}|${v.NroMovVenta}`, { periodo, key, vendK, zonaN, signo, desc: num(r.PorDescuento, 0) });
    }
  }

  const articulos = ctx.index('StkFer_Articulos.qvd', (x) => txt(x.CodArticulo_text ?? x.CodArticulo));
  const tipos = ctx.index('Stk_TiposArticulos.qvd', 'CodigoTipo');
  const tipoDe = new Map();
  const tipoArticulo = (cod) => {
    if (!tipoDe.has(cod)) {
      const a = articulos.get(String(cod));
      const t = a ? tipos.get(String(txt(a.NacionalImportado))) : null;
      tipoDe.set(cod, t && t.Descripcion ? cap(t.Descripcion) : 'Sin Tipo Producto');
    }
    return tipoDe.get(cod);
  };

  for (const file of ['DetalleServer1.qvd', 'DetalleServer2.qvd']) {
    const b = base(file.replace(/\.qvd$/i, ''));
    for (const r of ctx.rows(file)) {
      const h = cab.get(`${b}|${r.NroMovVenta}`);
      if (!h) continue;
      const l = calcLinea(r, h.signo, h.desc);
      const m = mes(h.periodo);
      m.netoL += l.importe; m.util += l.utilidad; m.cant += l.cantidad; m.unid += l.unidades;
      for (const a of [m.vend.get(h.vendK), m.zona.get(h.zonaN), m.cli.get(h.key)]) if (a) { a.netoL += l.importe; a.util += l.utilidad; }
      const cod = txt(r.CodArticulo) ?? '-';
      const tipo = tipoArticulo(cod);
      const t = obtener(m.tipo, tipo, () => ({ k: tipo, n: tipo, netoL: 0, util: 0, cant: 0, clientes: new Set() }));
      t.netoL += l.importe; t.util += l.utilidad; t.cant += l.cantidad; t.clientes.add(h.key);
      const a = obtener(m.art, cod, () => ({ k: cod, n: OFERTAS[cod] || cap(r.Producto) || cod, t: tipo, netoL: 0, util: 0, cant: 0, unid: 0, clientes: new Set() }));
      a.netoL += l.importe; a.util += l.utilidad; a.cant += l.cantidad; a.unid += l.unidades; a.clientes.add(h.key);
    }
  }

  for (const periodo of [...meses.keys()].sort()) {
    const m = meses.get(periodo);
    const [anio, nroMes] = periodo.split('-').map(Number);
    let c1 = 0, c2 = 0;
    for (const fechas of m.fechasCliente.values()) fechas.size > 1 ? c2++ : c1++;
    const comun = { periodo, anio, mes: nroMes };
    yield {
      id: periodo,
      data: {
        ...comun,
        tipo: 'mes',
        neto: r2(m.neto), netoLineas: r2(m.netoL), utilidad: r2(m.util),
        comprobantes: m.comp, notasCredito: m.nc, netoNotasCredito: r2(m.netoNC),
        cantidad: r2(m.cant), unidades: r2(m.unid),
        clientes: m.fechasCliente.size, clientes1: c1, clientes2: c2,
        porVendedor: tabla(m.vend), porZona: tabla(m.zona), porTipo: tabla(m.tipo, 'netoL'),
        porDia: JSON.stringify([...m.dia.values()].sort((x, y) => x.d - y.d).map((x) => ({ ...x, neto: r2(x.neto) }))),
      },
    };
    yield { id: `${periodo}-detalle`, data: { ...comun, tipo: 'detalle', porCliente: tabla(m.cli), porArticulo: tabla(m.art, 'netoL') } };
  }
};
