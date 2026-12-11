// Lector de archivos QVD (formato nativo de QlikView), sin dependencias.
//
// Estructura de un .qvd:
//   1. Cabecera XML <QvdTableHeader> ... </QvdTableHeader>, seguida de \r\n y un byte 0.
//   2. Por cada campo, su tabla de símbolos (valores distintos) en [inicio + Offset, + Length).
//      Cada símbolo empieza con un byte de tipo:
//        1 = entero 32 bits LE        2 = double 64 bits LE       4 = texto terminado en \0
//        5 = entero + texto (dual)    6 = double + texto (dual)
//   3. Tabla de registros en [inicio + Offset de la tabla, + Length): NoOfRecords registros de
//      RecordByteSize bytes. Cada registro es un campo de bits little-endian; para cada campo,
//      los bits [BitOffset, BitOffset + BitWidth) + Bias dan el índice del símbolo
//      (índice negativo = NULL).
import { readFileSync, statSync } from 'node:fs';

export interface QvdField {
  name: string;
  bitOffset: number;
  bitWidth: number;
  bias: number;
  noOfSymbols: number;
  offset: number;
  length: number;
  /** Tipo de formato numérico de QlikView: UNKNOWN, ASCII, INTEGER, REAL, FIX, MONEY, DATE, TIME, TIMESTAMP, INTERVAL */
  type: string;
}

export interface QvdLineage {
  discriminator: string;
  statement: string;
}

export interface QvdHeader {
  tableName: string;
  creatorDoc: string;
  createUtcTime: string;
  noOfRecords: number;
  recordByteSize: number;
  offset: number;
  length: number;
  fields: QvdField[];
  lineage: QvdLineage[];
}

export type QvdValue = string | number | Date | null;
export type QvdRow = Record<string, QvdValue>;

const decodeXml = (s: string) =>
  s
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&#(\d+);/g, (_, n) => String.fromCodePoint(Number(n)))
    .replace(/&#x([0-9a-f]+);/gi, (_, n) => String.fromCodePoint(parseInt(n, 16)))
    .replace(/&amp;/g, '&');

function tag(xml: string, name: string): string {
  const m = xml.match(new RegExp(`<${name}>([\\s\\S]*?)</${name}>`));
  return m ? decodeXml(m[1]) : '';
}

const num = (xml: string, name: string) => Number(tag(xml, name) || 0);

export class QvdError extends Error {}

export function parseHeader(buf: Buffer): { header: QvdHeader; dataStart: number } {
  const endTag = '</QvdTableHeader>';
  const end = buf.indexOf(endTag, 0, 'utf8');
  if (end < 0) throw new QvdError('No es un QVD válido (falta </QvdTableHeader>)');
  const xml = buf.toString('utf8', 0, end + endTag.length);
  let dataStart = end + endTag.length;
  // Separador entre la cabecera y los datos: \r, \n y un byte 0.
  while (dataStart < buf.length && (buf[dataStart] === 0x0d || buf[dataStart] === 0x0a || buf[dataStart] === 0x00)) dataStart++;

  const fieldsXml = xml.match(/<QvdFieldHeader>[\s\S]*?<\/QvdFieldHeader>/g) ?? [];
  const fields: QvdField[] = fieldsXml.map((f) => ({
    name: tag(f, 'FieldName'),
    bitOffset: num(f, 'BitOffset'),
    bitWidth: num(f, 'BitWidth'),
    bias: num(f, 'Bias'),
    noOfSymbols: num(f, 'NoOfSymbols'),
    offset: num(f, 'Offset'),
    length: num(f, 'Length'),
    type: (tag(f.replace(/<Tags>[\s\S]*?<\/Tags>/, ''), 'Type') || 'UNKNOWN').toUpperCase(),
  }));

  // Lo que queda fuera de <Fields> son los datos de la tabla.
  const resto = xml.replace(/<Fields>[\s\S]*<\/Fields>/, '');
  const lineage = (resto.match(/<LineageInfo>[\s\S]*?<\/LineageInfo>/g) ?? []).map((l) => ({
    discriminator: tag(l, 'Discriminator'),
    statement: tag(l, 'Statement'),
  }));
  const header: QvdHeader = {
    tableName: tag(resto, 'TableName'),
    creatorDoc: tag(resto, 'CreatorDoc'),
    createUtcTime: tag(resto, 'CreateUtcTime'),
    noOfRecords: num(resto, 'NoOfRecords'),
    recordByteSize: num(resto, 'RecordByteSize'),
    offset: num(resto.replace(/<Lineage>[\s\S]*<\/Lineage>/, ''), 'Offset'),
    length: num(resto.replace(/<Lineage>[\s\S]*<\/Lineage>/, ''), 'Length'),
    fields,
    lineage,
  };
  if (header.recordByteSize > 0 && header.length !== header.noOfRecords * header.recordByteSize) {
    throw new QvdError(`Cabecera inconsistente: Length ${header.length} ≠ ${header.noOfRecords} × ${header.recordByteSize}`);
  }
  return { header, dataStart };
}

const FECHA_TEXTO = /^\d{1,4}[/.-]\d{1,2}[/.-]\d{1,4}/;
const NUMERO_TEXTO = /^[\s$%+-]*\d[\d.,\s]*%?$/;

/** Convierte un número de serie de fecha de QlikView (días desde 30/12/1899) a Date en la zona horaria del proceso. */
export function qlikSerialToDate(serial: number): Date {
  const ms = Math.round((serial - 25569) * 86400000);
  const u = new Date(ms); // componentes "de reloj" tal cual los guarda QlikView, sin zona horaria
  return new Date(u.getUTCFullYear(), u.getUTCMonth(), u.getUTCDate(), u.getUTCHours(), u.getUTCMinutes(), u.getUTCSeconds(), u.getUTCMilliseconds());
}

interface Symbol {
  n: number | null;
  t: string | null;
}

function readSymbols(buf: Buffer, start: number, field: QvdField): Symbol[] {
  const out: Symbol[] = new Array(field.noOfSymbols);
  let p = start;
  const end = start + field.length;
  const str = () => {
    const z = buf.indexOf(0, p);
    if (z < 0 || z >= end + 1) throw new QvdError(`Texto sin terminar en el campo ${field.name}`);
    const s = buf.toString('utf8', p, z);
    p = z + 1;
    return s;
  };
  for (let i = 0; i < field.noOfSymbols; i++) {
    const type = buf[p++];
    switch (type) {
      case 1: out[i] = { n: buf.readInt32LE(p), t: null }; p += 4; break;
      case 2: out[i] = { n: buf.readDoubleLE(p), t: null }; p += 8; break;
      case 4: out[i] = { n: null, t: str() }; break;
      case 5: { const n = buf.readInt32LE(p); p += 4; out[i] = { n, t: str() }; break; }
      case 6: { const n = buf.readDoubleLE(p); p += 8; out[i] = { n, t: str() }; break; }
      default: throw new QvdError(`Tipo de símbolo desconocido ${type} en el campo ${field.name}`);
    }
  }
  return out;
}

/** Decide el valor JS de un símbolo según el formato del campo (fechas -> Date, duales numéricos -> número). */
function toValue(s: Symbol, type: string): QvdValue {
  const esFecha = type === 'DATE' || type === 'TIMESTAMP';
  if (s.n !== null && s.t === null) return esFecha ? qlikSerialToDate(s.n) : s.n;
  if (s.n === null) return s.t;
  // Dual: número + texto
  if (esFecha || (FECHA_TEXTO.test(s.t!) && s.n > 0 && s.n < 200000 && type !== 'ASCII')) return qlikSerialToDate(s.n);
  if (type === 'ASCII') return s.t;
  if (NUMERO_TEXTO.test(s.t!)) return s.n;
  return s.t; // ej. nombres de mes: texto 'ene' con número 1
}

export interface QvdFile {
  header: QvdHeader;
  rows(): Generator<QvdRow>;
}

export function readQvdBuffer(buf: Buffer): QvdFile {
  const { header, dataStart } = parseHeader(buf);
  const tableStart = dataStart + header.offset;
  if (tableStart + header.length > buf.length) {
    throw new QvdError('El archivo está incompleto (¿QlikView lo está escribiendo?)');
  }
  const valores = header.fields.map((f) => readSymbols(buf, dataStart + f.offset, f).map((s) => toValue(s, f.type)));

  function* rows(): Generator<QvdRow> {
    const fields = header.fields;
    const size = header.recordByteSize;
    for (let r = 0; r < header.noOfRecords; r++) {
      const base = tableStart + r * size;
      const row: QvdRow = {};
      for (let k = 0; k < fields.length; k++) {
        const f = fields[k];
        let raw = 0;
        if (f.bitWidth > 0) {
          // Hasta 5 bytes (bitWidth ≤ 32 + desplazamiento ≤ 7): cabe en un Number sin perder precisión.
          const first = base + (f.bitOffset >> 3);
          const shift = f.bitOffset & 7;
          const nBytes = (shift + f.bitWidth + 7) >> 3;
          let acc = 0;
          for (let b = nBytes - 1; b >= 0; b--) acc = acc * 256 + buf[first + b];
          raw = Math.floor(acc / 2 ** shift) % 2 ** f.bitWidth;
        }
        const idx = raw + f.bias;
        row[f.name] = idx < 0 ? null : (valores[k][idx] ?? null);
      }
      yield row;
    }
  }
  return { header, rows };
}

export function readQvd(path: string): QvdFile {
  return readQvdBuffer(readFileSync(path));
}

/** Firma barata para saber si el archivo cambió desde la última corrida. */
export function fileSignature(path: string): string {
  const s = statSync(path);
  return `${s.size}-${Math.floor(s.mtimeMs)}`;
}
