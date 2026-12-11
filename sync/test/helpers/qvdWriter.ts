// Generador de .qvd para pruebas: escribe el mismo formato que QlikView
// (cabecera XML, tablas de símbolos y registros empaquetados en bits little-endian).
export type Dual = { n: number; t: string };
export type Cell = string | number | Dual | null;

export interface FieldSpec {
  name: string;
  type?: string; // NumberFormat/Type: UNKNOWN, INTEGER, REAL, DATE, TIMESTAMP, ASCII...
}

const esc = (s: string) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const key = (v: Cell) => (v === null ? 'null' : typeof v === 'object' ? `d:${v.n}:${v.t}` : `${typeof v}:${v}`);

function encodeSymbol(v: Exclude<Cell, null>): Buffer {
  if (typeof v === 'string') return Buffer.concat([Buffer.from([4]), Buffer.from(v, 'utf8'), Buffer.from([0])]);
  if (typeof v === 'number') {
    if (Number.isInteger(v) && v >= -(2 ** 31) && v < 2 ** 31) {
      const b = Buffer.alloc(5);
      b[0] = 1;
      b.writeInt32LE(v, 1);
      return b;
    }
    const b = Buffer.alloc(9);
    b[0] = 2;
    b.writeDoubleLE(v, 1);
    return b;
  }
  const entero = Number.isInteger(v.n) && v.n >= -(2 ** 31) && v.n < 2 ** 31;
  const b = Buffer.alloc(entero ? 5 : 9);
  b[0] = entero ? 5 : 6;
  if (entero) b.writeInt32LE(v.n, 1);
  else b.writeDoubleLE(v.n, 1);
  return Buffer.concat([b, Buffer.from(v.t, 'utf8'), Buffer.from([0])]);
}

export function writeQvd(tableName: string, fields: FieldSpec[], rows: Cell[][], lineage?: { discriminator: string; statement: string }): Buffer {
  let bitOffset = 0;
  const symbolBufs: Buffer[] = [];
  let symOffset = 0;
  const meta = fields.map((f, k) => {
    const valores: Exclude<Cell, null>[] = [];
    const pos = new Map<string, number>();
    let hayNull = false;
    for (const r of rows) {
      const v = r[k];
      if (v === null) {
        hayNull = true;
        continue;
      }
      if (!pos.has(key(v))) {
        pos.set(key(v), valores.length);
        valores.push(v);
      }
    }
    const bias = hayNull ? -2 : 0;
    const maxRaw = valores.length - 1 - bias;
    const width = !hayNull && valores.length <= 1 ? 0 : Math.max(1, Math.ceil(Math.log2(maxRaw + 1)));
    const buf = Buffer.concat(valores.map(encodeSymbol));
    const m = { f, valores, pos, bias, width, bitOffset, offset: symOffset, length: buf.length };
    symbolBufs.push(buf);
    symOffset += buf.length;
    bitOffset += width;
    return m;
  });
  const recordByteSize = Math.max(1, Math.ceil(bitOffset / 8));
  const table = Buffer.alloc(rows.length * recordByteSize);
  rows.forEach((r, i) => {
    meta.forEach((m, k) => {
      if (!m.width) return;
      const v = r[k];
      const raw = (v === null ? -2 : m.pos.get(key(v))!) - m.bias;
      for (let b = 0; b < m.width; b++) {
        if ((Math.floor(raw / 2 ** b) & 1) === 1) {
          const bit = m.bitOffset + b;
          table[i * recordByteSize + (bit >> 3)] |= 1 << (bit & 7);
        }
      }
    });
  });

  const camposXml = meta
    .map(
      (m) => `    <QvdFieldHeader>
      <FieldName>${esc(m.f.name)}</FieldName>
      <BitOffset>${m.bitOffset}</BitOffset>
      <BitWidth>${m.width}</BitWidth>
      <Bias>${m.bias}</Bias>
      <NumberFormat><Type>${m.f.type ?? 'UNKNOWN'}</Type><nDec>0</nDec><UseThou>0</UseThou><Fmt></Fmt><Dec></Dec><Thou></Thou></NumberFormat>
      <NoOfSymbols>${m.valores.length}</NoOfSymbols>
      <Offset>${m.offset}</Offset>
      <Length>${m.length}</Length>
      <Comment></Comment>
      <Tags><String>$numeric</String></Tags>
    </QvdFieldHeader>`,
    )
    .join('\n');
  const xml = `<?xml version="1.0" encoding="UTF-8" standalone="yes" ?>
<QvdTableHeader>
  <QvBuildNo>6261</QvBuildNo>
  <CreatorDoc>C:\\QlikView\\Extract.qvw</CreatorDoc>
  <CreateUtcTime>2026-12-11 09:00:00</CreateUtcTime>
  <SourceCreateUtcTime></SourceCreateUtcTime>
  <SourceFileUtcTime></SourceFileUtcTime>
  <SourceFileSize>-1</SourceFileSize>
  <StaleUtcTime></StaleUtcTime>
  <TableName>${esc(tableName)}</TableName>
  <Fields>
${camposXml}
  </Fields>
  <Compression></Compression>
  <RecordByteSize>${recordByteSize}</RecordByteSize>
  <NoOfRecords>${rows.length}</NoOfRecords>
  <Offset>${symOffset}</Offset>
  <Length>${table.length}</Length>
  <Lineage>
    <LineageInfo>
      <Discriminator>${esc(lineage?.discriminator ?? 'OLEDB CONNECT TO [Provider=SQLOLEDB.1;Data Source=SRV;Initial Catalog=Gestion]')}</Discriminator>
      <Statement>${esc(lineage?.statement ?? `SQL SELECT * FROM ${tableName}`)}</Statement>
    </LineageInfo>
  </Lineage>
  <Comment></Comment>
</QvdTableHeader>
`;
  return Buffer.concat([Buffer.from(xml.replace(/\n/g, '\r\n'), 'utf8'), Buffer.from([0]), ...symbolBufs, table]);
}
