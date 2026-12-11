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
  const cantidad = num(r.Cantidad) * s;
  const tmpPrecio = num(r.PrecioVenta) * s;
  const precioCosto = num(r.PrecioCosto) * s;
  const precioVenta = tmpPrecio - (tmpPrecio * descuento) / 100;
  const codArticulo = txt(r.CodArticulo);

  return {
    ...r,
    base: base(ctx.origen),
    Cantidad: cantidad,
    Unidades: num(r.Unidades) * s,
    PrecioLista: num(r.PrecioLista) * s,
    PrecioCosto: precioCosto,
    CostoVenta: num(r.CostoVenta) * s,
    PrecioVenta: precioVenta,
    DescuentoEncabezado: descuento,
    ImporteNetoLinea: cantidad * precioVenta * s,
    UtilidadNetoLinea: cantidad * (precioVenta - precioCosto) * s,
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
