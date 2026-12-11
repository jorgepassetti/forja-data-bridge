# Forja Data Bridge

Sincroniza hacia **Firestore** los datos de ventas que QlikView ya tiene en archivos `.qvd`: encabezados y detalle de ventas, clientes, artículos, listas de precios, zonas y vendedores. Lee los mismos archivos que usa QlikView y aplica las mismas reglas de su script de carga. No toca QlikView ni el ERP.

Corre en una PC con Windows como tarea programada cada 30 minutos (cambiable con `-IntervaloMinutos`). Si QlikView no recargó los `.qvd`, la corrida no lee ni escribe nada.

## Instalación

1. En GitHub: **Code → Download ZIP**. Antes de descomprimir: clic derecho en el ZIP → **Propiedades** → tildar **Desbloquear** → Aceptar.
2. Descomprimir, por ejemplo en `C:\Temp\forja-data-bridge`.
3. Tener la contraseña del **usuario robot** de Firebase. Se genera desde el repo del CRM con `npm run seed:sync-user --workspace=functions`, que la muestra una sola vez. Ese usuario solo puede escribir las ventas (`erp_*`) y su estado (`_bridge`): no puede leer ni tocar pedidos, chats ni usuarios.
4. Clic derecho en `instalar-sync.bat` → **Ejecutar como administrador**, y responder lo que pregunta:
   - **Carpeta de los `.qvd`**: la busca sola en los recursos compartidos de `192.168.0.103` y en las unidades de red (la reconoce porque tiene `EncabezadoServer1.qvd`) y pide confirmarla. Si no la encuentra, pide la ruta. En QlikView es la variable `vQVDExtract`.
   - **Usuario de Windows para la tarea**: si la carpeta está en la red, propone el usuario con la sesión abierta en la PC (Enter para aceptarlo) y después pide **su contraseña de Windows**. Si el usuario no tiene contraseña, se deja vacío: la tarea corre mientras ese usuario tenga la sesión abierta, en segundo plano y sin ventanas.
   - **Contraseña del robot** (paso 3).

   También se pueden pasar de entrada: `.\installer\install-sync.ps1 -CarpetaQvd \\servidor\carpeta\QVD_Extract -Usuario EQUIPO\usuario`. Dónde buscar se configura en `qvdBuscar` de `sync\clients\hd\config.json`.

El instalador:
- instala Node portable desde nodejs.org, con el SHA-256 y la firma digital verificados;
- copia todo a `C:\ForjaDataBridge`;
- guarda la contraseña del robot cifrada con Windows (DPAPI: copiada a otra PC no sirve), en una carpeta que solo leen SYSTEM, Administradores y el usuario de la tarea;
- ejecuta una **prueba completa**: lee los `.qvd`, corre las transformaciones y escribe y lee en Firestore;
- recién después registra la tarea `\Forja\ForjaDataBridge-Sync`.

Comandos útiles:

```powershell
C:\ForjaDataBridge\app\run-sync.ps1 -Comando test      # probar
C:\ForjaDataBridge\app\run-sync.ps1 -Comando dry-run   # ver qué escribiría, sin escribir
C:\ForjaDataBridge\app\run-sync.ps1                    # sincronizar ahora
C:\ForjaDataBridge\runtime\node\node.exe C:\ForjaDataBridge\app\sync.cjs inspect-qvd \\SERVIDOR\carpeta\ZonaRep.qvd   # campos y 5 filas de un QVD
.\installer\install-sync.ps1 -SoloActualizar           # actualizar el programa
.\installer\install-sync.ps1 -CambiarClave             # después de regenerar la contraseña del robot
.\installer\install-sync.ps1 -Desinstalar
```

Logs en `C:\ForjaDataBridge\logs\` (14 días). El estado de la última corrida queda también en Firestore, en `_bridge/hd-qlikview`.

## Qué se sincroniza

| Colección | Archivos `.qvd` | Reglas (las del script de QlikView) |
|---|---|---|
| `erp_ventas` | `EncabezadoServer1/2` | Sin `CodFormulario=0`; importes × `Signo`; `KeyClienteMaestro`; desde `params.desde` |
| `erp_ventasDetalle` | `DetalleServer1/2` | Descuento del encabezado; importe y utilidad neta por línea; mapa de OFERTAS; datos del encabezado |
| `erp_clientes` | `Ven_Clientes` | Activos (`CliEstado=1`) con vendedor, zona, lista de precios y días de visita |
| `erp_articulos` | `StkFer_Articulos` | Con tipo de producto |
| `erp_listasPrecios`, `erp_zonas`, `erp_vendedores` | `Stk_ListaPrecios`, `ZonaRep`, `Com_Proveedores` | Vendedores = proveedores usados como vendedor en clientes |

Las reglas están en [sync/clients/hd/transform.cjs](sync/clients/hd/transform.cjs). El funcionamiento interno se explica en [docs/architecture.md](docs/architecture.md).

## Seguridad

- Los `.qvd` solo se leen. No se modifica QlikView, el ERP, el firewall, los puertos ni los servicios.
- Solo hace conexiones **salientes** HTTPS a `identitytoolkit.googleapis.com` (login) y `firestore.googleapis.com`.
- Entra como un usuario robot al que las reglas de Firestore solo le permiten escribir `erp_*` y `_bridge`. Si alguien se llevara su contraseña, no podría ver ni borrar los datos del CRM. Para cortarle el acceso: Firebase Console → Authentication → deshabilitar el usuario.
- Nada se instala sin confirmación. Los secretos se ocultan en los logs.
- **No compartir nunca** la contraseña del robot ni el contenido de `C:\ForjaDataBridge\secrets\`.

## Desarrollo

```bash
cd sync && npm install
npm test                    # unitarias
npm run test:integration    # .qvd generados + emuladores de Firestore (con reglas) y Auth (requiere Java 21)
npm run build               # regenera sync/dist/sync.cjs (se versiona: la PC no necesita npm)
```

```text
forja-data-bridge/
├── instalar-sync.bat
├── installer/    install-node.ps1, install-sync.ps1, run-sync.ps1
├── sync/         agente Node + TypeScript (src/, test/, dist/sync.cjs)
│   └── clients/hd/   config.json + transform.cjs
└── docs/         architecture.md
```
