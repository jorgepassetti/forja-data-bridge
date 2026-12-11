import { describe, expect, it } from 'vitest';
import { qlikSerialToDate, readQvdBuffer } from '../../src/qvd.js';
import { writeQvd } from '../helpers/qvdWriter.js';

describe('lector QVD', () => {
  it('lee enteros, decimales, textos, duales, fechas y NULL', () => {
    const buf = writeQvd(
      'Ventas',
      [{ name: 'NroMovVenta', type: 'INTEGER' }, { name: 'Neto' }, { name: 'Cliente' }, { name: 'FechaFactura', type: 'DATE' }, { name: 'Importe' }, { name: 'Mes' }, { name: 'Año' }],
      [
        [1, 10.5, 'Almacén Ñandú', { n: 46000, t: '09/12/2025' }, { n: 1234.5, t: '1.234,50' }, { n: 1, t: 'ene' }, '2025'],
        [2, null, 'Kiosco "Uno" <&>', { n: 46001, t: '10/12/2025' }, { n: -3, t: '-3' }, { n: 2, t: 'feb' }, '2025'],
        [3, 7, null, null, 0, { n: 1, t: 'ene' }, '2025'],
      ],
    );
    const q = readQvdBuffer(buf);
    expect(q.header.tableName).toBe('Ventas');
    expect(q.header.noOfRecords).toBe(3);
    expect(q.header.fields.map((f) => f.name)).toContain('Año');
    expect(q.header.lineage[0].statement).toBe('SQL SELECT * FROM Ventas');
    const rows = [...q.rows()];
    expect(rows[0]).toMatchObject({ NroMovVenta: 1, Neto: 10.5, Cliente: 'Almacén Ñandú', Importe: 1234.5, Mes: 'ene', Año: '2025' });
    expect(rows[1]).toMatchObject({ NroMovVenta: 2, Neto: null, Cliente: 'Kiosco "Uno" <&>', Importe: -3, Mes: 'feb' });
    expect(rows[2]).toMatchObject({ Cliente: null, FechaFactura: null, Importe: 0 });
    const f = rows[0].FechaFactura as Date;
    expect([f.getFullYear(), f.getMonth() + 1, f.getDate(), f.getHours()]).toEqual([2025, 12, 9, 0]);
  });

  it('campo de un solo valor (ancho 0 bits) y muchos símbolos (> 8 bits)', () => {
    const filas = Array.from({ length: 1000 }, (_, i) => ['fijo', i * 3, `c${i % 300}`]);
    const q = readQvdBuffer(writeQvd('T', [{ name: 'A' }, { name: 'B' }, { name: 'C' }], filas));
    expect(q.header.fields[0].bitWidth).toBe(0);
    expect(q.header.fields[1].bitWidth).toBe(10);
    const rows = [...q.rows()];
    expect(rows[999]).toEqual({ A: 'fijo', B: 2997, C: 'c99' });
    expect(rows.every((r, i) => r.B === i * 3)).toBe(true);
  });

  it('detecta archivos incompletos', () => {
    const buf = writeQvd('T', [{ name: 'A' }], [[1], [2], [3]]);
    expect(() => readQvdBuffer(buf.subarray(0, buf.length - 2))).toThrow(/incompleto/);
    expect(() => readQvdBuffer(Buffer.from('hola'))).toThrow(/QVD válido/);
  });

  it('convierte números de serie de QlikView a fechas', () => {
    const d = qlikSerialToDate(46000.5);
    expect([d.getFullYear(), d.getMonth() + 1, d.getDate(), d.getHours()]).toEqual([2025, 12, 9, 12]);
  });
});
