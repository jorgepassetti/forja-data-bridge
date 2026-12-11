# Forja Data Bridge

Kit para llevar datos de una base **PostgreSQL** en un servidor Windows de un cliente hacia **Firestore**, sin exponer la base a Internet.

Tiene 3 pasos, cada uno con un `.bat` para correr con doble clic:

| Paso | Archivo | Qué hace | ¿Modifica algo? |
|---|---|---|---|
| 1 | `1-diagnostico.bat` | Releva el servidor: Windows, herramientas, PostgreSQL, ODBC/QlikView, red, proxy, firewall, servicios, reloj | **No.** Solo escribe el reporte en `reports\` |
| 1b | `1b-diagnostico-qlikview.bat` | En la PC de QlikView: cómo se conecta (DSN, cadena de conexión, SQL de cada QVD), recargas programadas, si la base responde desde ahí y si se podrían sacar los datos desde esa PC | **No** |
| 1c | `1c-extraer-qlikview.bat` | En la PC de QlikView (con QlikView cerrado): extrae el script de carga de cada `.qvw` (sobre una copia), analiza de dónde salen los datos (conexiones, SQL, archivos), lista proveedores OLE DB, inventaría archivos de datos y propone cómo llevarlos a Firebase | **No** |
| 2 | `2-probar-postgres.bat` | Prueba DNS → puerto → protocolo → login → consultas de lectura. Opcional: exporta la **estructura** de la base (sin datos) | **No.** Sesión `READ ONLY` |
| 3 | `3-instalar-sync.bat` | Instala el sincronizador como tarea programada cada 5 minutos | Sí: crea `C:\ForjaDataBridge` y una tarea programada. Pide confirmación. Requiere administrador |

Requisitos: Windows 10 / Server 2016 o superior (o Server 2012 R2 con WMF 5.1). **No hace falta instalar Node.js, psql ni nada para los pasos 1 y 2.**

## Cómo bajarlo en el servidor

1. En GitHub: **Code → Download ZIP** (o la última *Release*).
2. Antes de descomprimir: clic derecho en el ZIP → **Propiedades** → tildar **Desbloquear** → Aceptar. (Si no, Windows puede mostrar avisos de "archivo descargado de Internet".)
3. Descomprimir en, por ejemplo, `C:\Temp\forja-data-bridge`.

No se ejecuta código remoto: todo lo que corre está en el ZIP y se puede leer antes.

> Si el repo es privado, bajar el ZIP desde tu PC y llevarlo en un pendrive. El kit no contiene secretos, así que también puede ser un repo público.

## Paso 1 — Diagnóstico

Doble clic en `1-diagnostico.bat`. Si es posible, con **clic derecho → Ejecutar como administrador** (ve más cosas, por ejemplo la configuración de PostgreSQL; sin admin también funciona).

Desde una consola:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\diagnostic\diagnostico.ps1            # completo
.\diagnostic\diagnostico.ps1 -SinRed    # sin ninguna prueba de Internet
```

Tarda menos de 1 minuto. Genera en `reports\`:

- `diagnostico-EQUIPO-FECHA.json` → **este es el que hay que compartir** para el análisis.
- `resumen-EQUIPO-FECHA.txt` → resumen para leer: servidor, herramientas, Internet, problemas y próximos pasos.

### Cómo leer el JSON

| Clave | Qué mirar |
|---|---|
| `estadoGeneral` | `OK` / `WARNING` / `ERROR` / `UNKNOWN` (el peor de los hallazgos) |
| `hallazgos[]` | Cada problema con `estado`, `mensaje` y `recomendacion` |
| `recomendaciones[]` | Próximos pasos sugeridos |
| `sistema` | Windows, tipo (Server/PC), admin, dominio, zona horaria, discos |
| `herramientas[]` | Node, npm, psql, Git, Python, PowerShell, con ruta y versión |
| `postgres` | Servicios, versión, `port` y `listen_addresses`, reglas de `pg_hba.conf`, puertos escuchando |
| `odbc.dsn[]` | Conexiones ODBC configuradas (QlikView suele usar una): servidor, puerto, base. **Nunca contraseñas** |
| `servidoresDsn[]` | Si el PostgreSQL de cada DSN responde por TCP desde este equipo |
| `internet.destinos[]` | Por sitio: `dns`, `tcp443Directo`, `https`, `viaProxy`, `emisorCertificado`, `diagnostico` |
| `internet.reloj` | Desfase del reloj contra Google (más de 5 min rompe la autenticación) |
| `proxy` | Proxy de usuario, WinHTTP, PAC y variables de entorno (credenciales ocultas) |
| `firewall` | Perfiles activos y acción por defecto de salida |
| `erroresInternos[]` | Comprobaciones que no se pudieron hacer (no son errores del servidor) |

Cómo se distinguen las fallas de red: **DNS falla** → no resuelve nombres externos; **DNS OK + TCP falla + sin proxy** → firewall de salida; **HTTPS falla con certificado no confiable** o **emisor que no es Google** → un firewall/proxy inspecciona HTTPS.

## Paso 1b — PC con QlikView

En la PC donde está QlikView, doble clic en `1b-diagnostico-qlikview.bat`. Busca documentos `.qvw`, datos `.qvd` y scripts `.qvs` en `C:\Users`, `ProgramData\QlikTech`, los discos y las unidades de red (máximo 2 minutos), y:

- De cada `.qvd` lee **solo la cabecera** (no los datos): tabla, campos, registros, fecha y el *lineage*, que es la conexión y el `SQL SELECT` con que QlikView lo generó. Así se ve de qué base y de qué tablas salen los datos sin abrir QlikView.
- Lista los DSN ODBC, las tareas programadas que recargan QlikView (`qv.exe /r`) y prueba si la base de datos responde desde esa PC.
- Responde **"¿se pueden obtener los datos desde esta PC?"**: opción A, leer PostgreSQL directo como hace QlikView; opción B, leer los `.qvd` que QlikView ya actualiza.
- Las contraseñas de las conexiones (`PWD=`, `XPassword is ...`) se ocultan antes de guardar.

```powershell
.\diagnostic\diagnostico-qlikview.ps1 -Carpetas 'D:\Tableros','\\servidor\qlik'   # sumar carpetas
.\diagnostic\diagnostico-qlikview.ps1 -Carpetas 'D:\Tableros' -SoloCarpetas      # buscar solo ahí
```

Si encuentra un DSN de PostgreSQL, el siguiente paso es probar el login con ese mismo DSN: `test-postgres.ps1 -Dsn "<nombre>" -Usuario <usuario> -Explorar`.

## Paso 1c — Scripts de carga de QlikView

Cuando los `.qvw` tienen los datos adentro (sin `.qvd`), el origen solo se ve en el **script de carga**. Con QlikView **cerrado**, doble clic en `1c-extraer-qlikview.bat`:

1. Busca los `.qvw` (unidades de red, Documentos, Escritorio; los 10 más recientes) o usa `-Documentos`.
2. Copia cada uno a una carpeta temporal y abre **la copia** por automatización de QlikView (COM) solo para leer el script. No recarga, no guarda y el original nunca se abre. Si un documento pide usuario o muestra un diálogo, se corta a los 3 minutos.
3. Guarda cada script en `reports\scripts-qlikview-EQUIPO-FECHA\*.qvs` (contraseñas ocultas) y lo analiza: `CONNECT`, consultas `SQL`, archivos de `LOAD ... FROM` (resolviendo `DIRECTORY` y comodines; dice si existen y cuándo cambiaron), `BINARY`, `STORE` y las tablas que arma.
4. Prueba si cada base de datos responde desde esa PC, lista los proveedores OLE DB y hace un inventario de carpetas con `.dbf/.csv/.txt/.xls/.mdb/.qvd`.
5. Propone cómo replicarlo en Firebase: **A** mismas consultas SQL directo a la base, **B** leer los mismos archivos, **C** exportar desde QlikView las tablas ya armadas (`STORE ... INTO ... (txt)`).

Si la automatización no funciona, copiar el script a mano (abrir el `.qvw`, Ctrl+E, Ctrl+A, Ctrl+C, pegar en un `.txt`) y analizarlo con:

```powershell
.\diagnostic\extraer-qlikview.ps1 -Scripts C:\Temp\script.txt -SinCom
```

## Paso 2 — Prueba de PostgreSQL

Necesitás servidor, puerto, base y usuario (idealmente el usuario de solo lectura, ver [docs/visita-cliente.md](docs/visita-cliente.md)). Doble clic en `2-probar-postgres.bat` y responder las preguntas, o:

```powershell
.\diagnostic\test-postgres.ps1 -Servidor 127.0.0.1 -Base erp -Usuario forja_lectura -Explorar
.\diagnostic\test-postgres.ps1 -Dsn "Nombre del DSN de QlikView" -Usuario forja_lectura
.\diagnostic\test-postgres.ps1 -Servidor 10.0.0.5 -SoloRed      # solo red, sin pedir contraseña
```

- La contraseña se pide oculta (`SecureString`), no se imprime, no se guarda y no va en la línea de comandos.
- Usa `psql` si lo encuentra (PATH, `C:\Program Files\PostgreSQL\*\bin`, pgAdmin). Si no, el **driver ODBC** de PostgreSQL. Si no hay ninguno, hace solo las pruebas de red y explica alternativas (no instala nada).
- Si el driver ODBC es solo de 32 bits, indica cómo volver a correrlo con PowerShell de 32 bits.
- `-Explorar` guarda `reports\esquema-BASE-FECHA.json`: tablas, columnas, tipos, claves primarias, índices y filas estimadas. **Sin datos.** Además lista las tablas cuyo nombre sugiere ventas/clientes/artículos.

## Paso 3 — Sincronizador

Se hace **después** de analizar el diagnóstico y la estructura, para definir qué consultas sincronizar.

1. Copiar `sync\config.example.json` como `sync\config.json` y completar: conexión, proyecto de Firebase y los `jobs` (consultas). Ver [docs/architecture.md](docs/architecture.md).
2. Tener el JSON de una **service account** de Firebase con rol *Cloud Datastore User*.
3. Clic derecho en `3-instalar-sync.bat` → **Ejecutar como administrador**.

**Variante QVD (HD Distribuciones):** en lugar de consultar PostgreSQL, el sincronizador lee los mismos `.qvd` que usa QlikView y aplica las mismas reglas del script de carga. El config ya está armado en `sync\clients\hd\config.json` (+ `transform.cjs`); solo falta poner en `qvdFolder` la carpeta de los QVD **como ruta UNC** (`\\SERVIDOR\carpeta`, no `Z:`), e instalar con un usuario que tenga acceso a esa carpeta:

```powershell
.\installer\install-sync.ps1 -Config .\sync\clients\hd\config.json -Usuario EQUIPO\usuario
```

Los `.qvd` se leen solo cuando cambian (tamaño/fecha); si QlikView no recargó, la corrida no lee ni escribe nada. Ver [docs/architecture.md](docs/architecture.md#origen-qvd).

El instalador: instala Node portable (verificado), copia todo a `C:\ForjaDataBridge`, guarda la contraseña de PostgreSQL (si hay) cifrada con DPAPI y la service account en una carpeta que solo leen SYSTEM y Administradores, ejecuta una **prueba completa** y recién ahí registra la tarea `\Forja\ForjaDataBridge-Sync`.

```powershell
C:\ForjaDataBridge\app\run-sync.ps1 -Comando test      # probar
C:\ForjaDataBridge\app\run-sync.ps1 -Comando dry-run   # ver qué escribiría, sin escribir
C:\ForjaDataBridge\app\run-sync.ps1                    # sincronizar ahora
C:\ForjaDataBridge\runtime\node\node.exe C:\ForjaDataBridge\app\sync.cjs inspect-qvd X:\ruta\Tabla.qvd   # ver campos y 5 filas de un QVD
.\installer\install-sync.ps1 -SoloActualizar           # actualizar el programa
.\installer\install-sync.ps1 -Desinstalar
```

Logs en `C:\ForjaDataBridge\logs\` (14 días). El estado de la última corrida queda también en Firestore, en `_bridge/<agentId>`.

## Qué compartir y qué no

**Compartir** (no tienen secretos):
- `reports\diagnostico-*.json`, `reports\diagnostico-qlikview-*.json` y `reports\extraer-qlikview-*.json` con la carpeta `scripts-qlikview-*`
- `reports\test-postgres-*.json` y `reports\esquema-*.json`
- capturas de la consola si algo falla

**NO compartir nunca** (ni por WhatsApp, ni mail, ni en el repo):
- contraseñas de PostgreSQL o de Windows
- el JSON de la service account de Firebase
- el contenido de `C:\ForjaDataBridge\secrets\`
- `config.json` si alguien le agregó una contraseña a mano (no debería tener)
- exportaciones con datos reales de clientes

Los reportes sí contienen nombres de equipos, IPs internas y estructura de la base: tratarlos como información interna del cliente.

## Seguridad: qué garantiza el kit

- Diagnóstico y prueba de PostgreSQL: **solo lectura**. No modifican firewall, puertos, servicios, políticas ni PostgreSQL. No envían el reporte a ningún lado.
- Las credenciales se ocultan en todo lo que se escribe (`Pwd=`, `password=`, `usuario:clave@` en proxies, etc.).
- El sincronizador abre la sesión de PostgreSQL en modo `READ ONLY` y solo hace conexiones **salientes** HTTPS a `oauth2.googleapis.com` y `firestore.googleapis.com`. PostgreSQL nunca se expone a Internet.
- Node se descarga solo de `nodejs.org`, se verifica SHA-256 y firma digital, y se instala portable (sin MSI, sin tocar el PATH).
- Nada se instala sin confirmación explícita.

## Pruebas

```powershell
powershell -ExecutionPolicy Bypass -File tests\run-tests.ps1   # en Windows (PS 5.1)
```

```bash
cd sync && npm install
npm test                    # unitarias
npm run test:integration    # PostgreSQL temporal + emulador de Firestore (requiere initdb y Java 21)
npm run build               # regenera sync/dist/sync.cjs (se versiona: el servidor no necesita npm)
```

## Estructura

```text
forja-data-bridge/
├── 1-diagnostico.bat  1b-diagnostico-qlikview.bat  1c-extraer-qlikview.bat
├── 2-probar-postgres.bat  3-instalar-sync.bat
├── diagnostic/   diagnostico.ps1, diagnostico-qlikview.ps1, extraer-qlikview.ps1, test-postgres.ps1
├── installer/    install-node.ps1, install-sync.ps1, run-sync.ps1
├── sync/         agente Node + TypeScript (src/, test/, dist/sync.cjs, config.example.json)
├── tests/        run-tests.ps1
├── docs/         architecture.md, visita-cliente.md
└── reports/      salida de los pasos 1 y 2 (ignorada por git)
```
