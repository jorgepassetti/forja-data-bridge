# Arquitectura del sincronizador

```text
 Red del cliente                                        Google Cloud
┌──────────────────────────────────────────┐         ┌──────────────────────┐
│ \\SERVIDOR\...\*.qvd  (QlikView los      │         │                      │
│     ▲                  recarga; se leen) │  HTTPS  │ identitytoolkit login│
│     │  Task Scheduler cada 30 min        │ saliente│ firestore.googleapis │
│ run-sync.ps1 ──► node.exe sync.cjs ──────┼────────►│   colecciones erp_*  │
│                                          │   443   │   _bridge/<agentId>  │
└──────────────────────────────────────────┘         └──────────────────────┘
```

Nada entra a la red del cliente: el agente solo abre conexiones salientes.

## Decisiones

| Tema | Decisión | Por qué |
|---|---|---|
| Origen | Los `.qvd` que QlikView ya genera | Es la misma información que ven en QlikView; no hace falta acceso a la base del ERP |
| Runtime | `node.exe` **portable** (zip oficial) en `C:\ForjaDataBridge\runtime\node` | No requiere MSI, PATH ni tocar el Node que el cliente pudiera tener |
| Distribución | Un solo archivo `sync/dist/sync.cjs` (esbuild), versionado en el repo y sin dependencias | La PC no necesita `npm install` ni acceso al registry de npm |
| Firestore | API REST (`documents:commit`) con el ID token del usuario robot | `firebase-admin`/gRPC no se empaqueta bien en un solo archivo y pesa ~50 MB |
| Programación | Windows Task Scheduler, `MultipleInstances=IgnoreNew`, límite 30 min | Sobrevive reinicios, no necesita un servicio residente, fácil de ver y deshabilitar |
| Ejecución única | Task Scheduler + archivo `state/sync.lock` (detecta locks huérfanos por PID) | También cubre ejecuciones manuales en paralelo |
| Credencial | Usuario robot de Firebase Auth (claim `role: 'sync'`, sin perfil en `users/`). Contraseña cifrada con DPAPI en `secrets\firebase-password.bin`, ACL solo SYSTEM + Administradores (+ usuario de la tarea) | Una service account ignora las reglas y puede todo en la base. El robot pasa por las reglas: solo escribe `erp_*` y `_bridge`, no lee nada del CRM |
| Usuario de la tarea | `-Usuario` con acceso a la carpeta de red | SYSTEM no ve unidades mapeadas y entra a la red como la cuenta del equipo |
| Proxy | `"proxy"` en config → `HTTPS_PROXY` + `NODE_USE_ENV_PROXY=1` | Soporte nativo de Node ≥ 22.21 / 24 |
| Inspección TLS | `node --use-system-ca` | Node confía en los certificados raíz instalados en Windows |

## Jobs

```json
{
  "qvdFolder": "\\\\SERVIDOR\\Qlikview\\QVD",
  "jobs": [{
    "name": "ventasDetalle",
    "collection": "erp_ventasDetalle",
    "files": ["DetalleServer1.qvd", "DetalleServer2.qvd"],
    "dependsOn": ["EncabezadoServer1.qvd", "EncabezadoServer2.qvd"],
    "idFields": ["base", "NroMovVenta", "NroRenglon"],
    "transform": "transform.cjs#ventasDetalle",
    "params": { "desde": "2024-01-01" },
    "deleteMissing": true
  }]
}
```

- **Lector propio** (`src/qvd.ts`, sin dependencias):
  - Lee la cabecera XML, las tablas de símbolos y los registros empaquetados por bits.
  - Las fechas de Qlik (días desde el 30/12/1899) pasan a Timestamp, interpretadas en `timezone`.
  - Los valores duales (número + texto) quedan como número o como texto, según corresponda.
  - Lee el archivo completo en memoria.
- **Transformaciones** (`"archivo.cjs#funcion"`, ruta relativa al config): una función JS que recibe cada fila y devuelve el documento, o `null` para descartarla. Tiene a mano:
  - `ctx.table(archivo)` y `ctx.index(archivo, clave)`, para cruzar con otros QVD (los `ApplyMap`/`Join` del script de Qlik);
  - `ctx.params`;
  - `ctx.origen`, el archivo del que vino la fila.
- **Generadores** (`"generator": "archivo.cjs#funcion"`): en lugar de un documento por fila, la función recorre los archivos (`ctx.rows(archivo)`, sin cargarlos enteros en memoria) y devuelve los documentos que quiera, con su `id`. Así se arma `erp_resumen`: un documento por mes (`2026-03`) con totales y cortes por vendedor, zona, tipo de producto y día, y otro (`2026-03-detalle`) por cliente y artículo. Los cortes van como texto JSON en un solo campo, porque Firestore limita la cantidad de campos por documento. Lo usa el tablero de ventas del CRM.
- **ID del documento**: los valores de `idFields` unidos con `-` (ej. `Server1-100-2`); `/` se codifica como `%2F`. El transform puede agregar campos derivados, como `base`, que sale del nombre del archivo. Si dos filas tienen el mismo ID, vale la primera.
- **Campos**: los que devuelve el transform, más `_syncedAt` (hora del servidor de Firestore).

### Sin cambios = sin lecturas ni escrituras

- La firma de un job es el tamaño y la fecha de modificación de todos sus `files` y `dependsOn`. Si nada cambió desde la última corrida completa, el job no lee nada (`unchangedFiles: true`).
- Si algo cambió, recorre todo y escribe solo los documentos cuyo hash cambió (los hashes se guardan en `state/<job>.json`).
- Con `"deleteMissing": true` borra en Firestore los documentos que ya no salen de los archivos.
- **Freno de seguridad**: si se fuera a borrar más del 50 % de los documentos (y más de 10), cancela el job. Evita vaciar la colección si un archivo vino vacío. Se desactiva con `"allowMassDelete": true`.
- **Tope**: `maxWritesPerRun` (50 000 por defecto) limita las escrituras de cada corrida. La carga inicial grande se completa en varias corridas, y los borrados se aplican recién cuando no queda nada pendiente.

## Comandos

| Comando | Uso |
|---|---|
| `run` | Lo ejecuta la tarea programada |
| `test` | Lee las cabeceras de los `.qvd`, carga el transform y verifica que salgan documentos con ID. Escribe, lee y borra un documento de prueba en Firestore |
| `dry-run` | Lee todo y muestra un documento de ejemplo por job, sin escribir |
| `reset --job X` | Borra el estado local del job: la próxima corrida relee los archivos y reescribe todo |
| `inspect-qvd <archivo> [--filas 5]` | Tabla, campos, registros, origen (lineage) y filas de ejemplo, con los secretos ocultos |

En `_bridge/<agentId>` queda la última corrida: duración, `ok`, `lastSuccessAt` y, por job, las filas leídas, escritas, sin cambios y borradas, más el error si lo hubo. Sirve para mostrar "última sincronización" en el CRM y para alertar si `lastSuccessAt` quedó viejo.

## Errores y reintentos

- HTTP 408/429/5xx y errores de red: 4 intentos con espera exponencial.
- Un job que falla no frena a los demás. El proceso termina con código 1 (se ve en "Último resultado" del Programador de tareas) y el error queda en `_bridge`.
- `invalid_grant` de Google → mensaje explícito sobre el reloj del equipo o la clave revocada.

## Pendiente

1. La carpeta real de los `.qvd` (`vQVDExtract` en QlikView) y validar el lector con archivos reales.
2. Desplegar las reglas con `erp_*`/`_bridge` (están en `firestore.rules` del CRM y de flota) y crear el robot con `npm run seed:sync-user`.
3. Alertas: una Cloud Function programada que avise si `_bridge/<agentId>.lastSuccessAt` tiene más de X minutos.
4. Validar los scripts de PowerShell en un Windows real.
