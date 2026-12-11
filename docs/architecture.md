# Arquitectura del sincronizador

```text
 Red del cliente                                        Google Cloud
┌──────────────────────────────────────────┐         ┌──────────────────────┐
│ PostgreSQL ◄── SELECT (sesión READ ONLY) │         │                      │
│  o archivos .qvd de QlikView (lectura)   │         │                      │
│     ▲                                    │  HTTPS  │ oauth2.googleapis.com│
│     │  Task Scheduler cada 5 min         │ saliente│ firestore.googleapis │
│ run-sync.ps1 ──► node.exe sync.cjs ──────┼────────►│   colecciones        │
│  (descifra la clave DPAPI)               │   443   │   _bridge/<agentId>  │
└──────────────────────────────────────────┘         └──────────────────────┘
```

Nada entra a la red del cliente: el agente solo abre conexiones salientes. PostgreSQL no se expone.

## Decisiones

| Tema | Decisión | Por qué |
|---|---|---|
| Runtime | `node.exe` **portable** (zip oficial) en `C:\ForjaDataBridge\runtime\node` | No requiere MSI, PATH ni tocar el Node que el cliente pudiera tener |
| Distribución | Un solo archivo `sync/dist/sync.cjs` (esbuild) versionado en el repo | El servidor no necesita `npm install` ni acceso al registry de npm |
| Firestore | API REST (`documents:commit`) + JWT de la service account firmado con `crypto` nativo | `firebase-admin`/gRPC no se empaqueta bien en un solo archivo y pesa ~50 MB. Con REST solo hay una dependencia: `pg` |
| Programación | Windows Task Scheduler, `MultipleInstances=IgnoreNew`, límite 30 min | Sobrevive reinicios, no necesita un servicio residente, fácil de ver y deshabilitar por sistemas |
| Ejecución única | Task Scheduler + archivo `state/sync.lock` (detecta locks huérfanos por PID) | También cubre ejecuciones manuales en paralelo |
| Contraseña PostgreSQL | DPAPI `LocalMachine` en `secrets\pg-password.bin`; ACL solo SYSTEM + Administradores | No queda en texto plano; el archivo copiado a otro equipo no sirve |
| Service account | `secrets\service-account.json` con la misma ACL | Rol mínimo: *Cloud Datastore User* en el proyecto |
| Sesión SQL | `SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY` + `statement_timeout` | Aunque una consulta o el usuario permitieran escribir, falla (probado en el test de integración) |
| Proxy | `"proxy"` en config → `HTTPS_PROXY` + `NODE_USE_ENV_PROXY=1` | Soporte nativo de Node ≥ 22.21 / 24 |
| Inspección TLS | `node --use-system-ca` | Node confía en los certificados raíz instalados en Windows (los que agrega la empresa) |

## Jobs

Cada job es una consulta `SELECT` que se copia a una colección. El agente envuelve la consulta, así que se escribe "plana", sin `ORDER BY` ni `LIMIT`:

```json
{
  "name": "ventas",
  "collection": "ventas",
  "mode": "incremental",
  "query": "SELECT v.id, v.fecha, v.cliente_id, v.total, v.fecha_modificacion FROM ventas v",
  "idColumn": "id",
  "cursorColumn": "fecha_modificacion",
  "initialCursor": "2026-01-01"
}
```

### Modo `incremental` (tablas grandes: ventas, comprobantes, movimientos)

- Requiere una columna que **cambie cada vez que cambia la fila** (`fecha_modificacion`, `updated_at`, un número de versión, o un ID autoincremental si las filas nunca se editan).
- Pagina por `(cursor, id)`: no pierde filas que comparten el mismo valor de cursor en el límite de una página.
- El cursor se guarda como texto generado por PostgreSQL (`::text`), así no hay corrimientos de zona horaria con `timestamp without time zone`.
- El estado avanza **después** de que Firestore confirma cada página de hasta 500 filas. Si se corta a mitad, la próxima corrida sigue desde la última página confirmada. Las escrituras son idempotentes (mismo ID de documento).
- `maxRowsPerRun` (20 000) limita cada corrida; la carga inicial se completa en varias corridas.
- **Borrados**: este modo no los ve. Si el ERP anula en lugar de borrar (`anulada = true`), alcanza con incluir esa columna. Si borra físicamente, agregar un job `snapshot` con ventana (ver abajo) o un job sobre la tabla de auditoría.

### Modo `snapshot` (tablas chicas: clientes, artículos, vendedores, listas de precios)

- Lee toda la consulta en cada corrida, compara contra los hashes de la corrida anterior y solo escribe lo que cambió.
- Con `"deleteMissing": true` borra en Firestore los documentos cuya fila ya no existe.
- **Freno de seguridad**: si se fuera a borrar más del 50 % (y más de 10 documentos) cancela el job. Evita vaciar la colección si la consulta cambió o devolvió vacío por un error. Se desactiva con `"allowMassDelete": true`.
- Para borrados en tablas grandes: snapshot con ventana, p. ej. `... WHERE fecha >= current_date - 60` **sin** `deleteMissing` y validado caso a caso (cuando una fila sale de la ventana parecería borrada).

### Sin cambios = sin escrituras

Se guarda un hash por documento (`state/<job>.json`). Una fila que no cambió no se vuelve a escribir: con 5 minutos de frecuencia, el costo de Firestore depende de lo que cambia, no del tamaño de la tabla.

### Documentos en Firestore

- ID = valor de `idColumn` como texto (`/` se codifica como `%2F`). Para claves compuestas, armar una columna en la consulta: `tipo || '-' || punto_venta || '-' || numero AS id`.
- Campos = columnas de la consulta (alias = nombre del campo) + `_syncedAt` (hora del servidor de Firestore).
- Tipos: `numeric` → número (`"numericAs": "string"` si hace falta precisión exacta), `bigint` → número si entra seguro, `date/timestamp` → Timestamp, `json` → mapa, `bytea` → bytes.
- `_bridge/<agentId>`: última corrida, duración, `ok`, `lastSuccessAt`, y por job filas leídas/escritas/sin cambios/borradas, cursor y error. Sirve para mostrar en el CRM "última sincronización" y alertar si `lastSuccessAt` es viejo.

## Origen QVD

Cuando la base no es accesible pero QlikView ya genera archivos `.qvd` (caso HD Distribuciones), el agente lee esos archivos directamente. Es "la misma info tal cual": son las tablas que QlikView extrae del ERP.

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

- **Lector propio** (`src/qvd.ts`, sin dependencias): cabecera XML + tablas de símbolos + registros empaquetados por bits. Fechas Qlik (días desde 30/12/1899) → Timestamp; duales número/texto → número o texto según corresponda. Se lee el archivo completo en memoria (los QVD de HD son de decenas de MB como mucho).
- **Solo lectura**: abre los `.qvd` para leer; no toca QlikView ni sus archivos.
- **Cambios**: firma = tamaño + fecha de modificación de `files` + `dependsOn`. Si nada cambió desde la última corrida completa, el job no lee nada (`unchangedFiles: true`). Si cambió, recorre todo y escribe solo los documentos cuyo hash cambió (igual que `snapshot`).
- **Transformaciones** (`transform: "archivo.cjs#funcion"`, relativo al config): función JS que recibe cada fila y devuelve el documento (o `null` para descartarla). Tiene `ctx.table(archivo)` y `ctx.index(archivo, clave)` para cruzar con otros QVD (los `ApplyMap`/`Join` del script de Qlik), `ctx.params` y `ctx.origen` (archivo de la fila). Las reglas de HD están en `sync/clients/hd/transform.cjs`: filtro `CodFormulario<>0`, importes × `Signo`, descuento del encabezado en el detalle, `KeyClienteMaestro`, mapa de OFERTAS, días de visita, etc.
- **ID**: `idFields` unidos con `-` (ej. `Server1-100-2`); el transform puede agregar campos derivados (como `base`, sacado del nombre del archivo).
- **Tope**: `maxWritesPerRun` (50 000) limita escrituras por corrida; la carga inicial grande se completa en varias corridas y los borrados se aplican recién cuando no quedan pendientes.
- **Permisos**: la tarea debe correr con un usuario que pueda leer la carpeta de red (SYSTEM no ve unidades mapeadas y entra a la red como la cuenta del equipo). Usar ruta UNC.
- `inspect-qvd <archivo> [--filas 5]` muestra tabla, campos, registros, lineage y filas de ejemplo (con secretos redactados).

## Comandos

| Comando | Uso |
|---|---|
| `run` | Lo ejecuta la tarea programada |
| `test` | Conecta a PostgreSQL y ejecuta cada consulta con `LIMIT 1`; en jobs QVD lee las cabeceras, carga el transform y verifica que salgan documentos con ID. Escribe/lee/borra un documento de prueba en Firestore |
| `inspect-qvd` | Estructura y filas de ejemplo de un `.qvd` |
| `dry-run` | Lee la primera página de cada job y muestra un documento de ejemplo, sin escribir |
| `reset --job X` | Borra el estado local del job: la próxima corrida resincroniza desde `initialCursor` |

## Errores y reintentos

- HTTP 408/429/5xx y errores de red: 4 intentos con espera exponencial.
- Un job que falla no frena a los demás; el proceso termina con código 1 (visible en "Último resultado" del Programador de tareas) y queda en `_bridge`.
- `invalid_grant` de Google → mensaje explícito sobre el reloj del servidor o la clave revocada.

## Pendiente / a definir con los datos reales

1. **Qué consultas** sincronizar y con qué forma de documento (sale de `esquema-*.json` y de lo que necesite el CRM).
2. **Columna de cambio** para cada tabla grande. Si no existe, opciones: trigger que mantenga `updated_at` (requiere aprobación del DBA, modifica la base), snapshot por ventana, o `xmin` (no recomendado: cambia con VACUUM FREEZE).
3. **Reglas de Firestore** para las colecciones nuevas (el agente escribe con la service account, que no pasa por las reglas; los clientes del CRM sí).
4. **Alertas**: Cloud Function programada que avise si `_bridge/<agentId>.lastSuccessAt` tiene más de X minutos.
5. **Firma de código** de los `.ps1` si el cliente exige `AllSigned`.
6. Validar en un Windows real los scripts de PowerShell (`tests\run-tests.ps1`).
