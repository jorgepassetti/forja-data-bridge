# Forja Data Bridge

Kit para llevar datos de una base **PostgreSQL** en un servidor Windows de un cliente hacia **Firestore**, sin exponer la base a Internet.

Tiene 3 pasos, cada uno con un `.bat` para correr con doble clic:

| Paso | Archivo | Qué hace | ¿Modifica algo? |
|---|---|---|---|
| 1 | `1-diagnostico.bat` | Releva el servidor: Windows, herramientas, PostgreSQL, ODBC/QlikView, red, proxy, firewall, servicios, reloj | **No.** Solo escribe el reporte en `reports\` |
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

El instalador: instala Node portable (verificado), copia todo a `C:\ForjaDataBridge`, guarda la contraseña de PostgreSQL cifrada con DPAPI y la service account en una carpeta que solo leen SYSTEM y Administradores, ejecuta una **prueba completa** y recién ahí registra la tarea `\Forja\ForjaDataBridge-Sync`.

```powershell
C:\ForjaDataBridge\app\run-sync.ps1 -Comando test      # probar
C:\ForjaDataBridge\app\run-sync.ps1 -Comando dry-run   # ver qué escribiría, sin escribir
C:\ForjaDataBridge\app\run-sync.ps1                    # sincronizar ahora
.\installer\install-sync.ps1 -SoloActualizar           # actualizar el programa
.\installer\install-sync.ps1 -Desinstalar
```

Logs en `C:\ForjaDataBridge\logs\` (14 días). El estado de la última corrida queda también en Firestore, en `_bridge/<agentId>`.

## Qué compartir y qué no

**Compartir** (no tienen secretos):
- `reports\diagnostico-*.json`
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
├── 1-diagnostico.bat  2-probar-postgres.bat  3-instalar-sync.bat
├── diagnostic/   diagnostico.ps1, test-postgres.ps1
├── installer/    install-node.ps1, install-sync.ps1, run-sync.ps1
├── sync/         agente Node + TypeScript (src/, test/, dist/sync.cjs, config.example.json)
├── tests/        run-tests.ps1
├── docs/         architecture.md, visita-cliente.md
└── reports/      salida de los pasos 1 y 2 (ignorada por git)
```
