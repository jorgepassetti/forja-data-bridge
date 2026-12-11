# Checklist para la visita al cliente

## Antes de ir

- [ ] Kit descargado en un pendrive (ZIP de GitHub, desbloqueado).
- [ ] Opcional, por si el servidor no tiene Internet: `node-vX.Y.Z-win-x64.zip` + `SHASUMS256.txt` de https://nodejs.org/dist/ en la misma carpeta del pendrive.

## En el servidor

1. [ ] Correr `1-diagnostico.bat` (si se puede, como administrador). Copiar `reports\` al pendrive.
2. [ ] En la PC con QlikView, correr `1b-diagnostico-qlikview.bat`: muestra cómo se conecta QlikView, qué tablas usa y si los datos se pueden sacar desde ahí. Si encuentra un DSN de PostgreSQL, probar el login con `test-postgres.ps1 -Dsn "<nombre>"`.
3. [ ] Con el usuario de lectura (ver abajo), correr `2-probar-postgres.bat` respondiendo "s" a exportar estructura.

## Preguntas para el cliente / sistemas

**Infraestructura**
- ¿En qué equipo está PostgreSQL? ¿Ese equipo queda prendido 24/7?
- ¿Sale a Internet? ¿Por proxy? ¿Con usuario y contraseña?
- ¿Hay firewall que filtre salida o inspeccione HTTPS (Fortinet, Sophos, etc.)?
- ¿Quién administra el servidor? ¿Hay políticas de dominio que bloqueen scripts?
- ¿Hay ventanas de mantenimiento o backups pesados a alguna hora?

**Datos**
- ¿Qué sistema (ERP) carga las ventas en PostgreSQL? ¿Hay documentación de sus tablas?
- ¿Qué informes de QlikView usan hoy? (sirven para identificar las tablas y fórmulas correctas)
- ¿Las ventas se **editan** o se **anulan** después de cargadas? ¿Se **borran** físicamente?
- ¿Las tablas tienen fecha de modificación (`fecha_modificacion`, `updated_at`, etc.)?
- ¿Cuántas ventas por día, aproximadamente? ¿Cuánto historial hace falta (último año, todo)?
- ¿Qué datos personales hay (DNI, teléfonos, emails)? Sincronizar solo lo necesario.

## Usuario de solo lectura (pedírselo al DBA)

Para que el DBA lo cree (ajustar nombres de base y esquema):

```sql
CREATE ROLE forja_lectura LOGIN PASSWORD 'una-clave-larga';
ALTER ROLE forja_lectura SET default_transaction_read_only = on;
GRANT CONNECT ON DATABASE nombre_base TO forja_lectura;
GRANT USAGE ON SCHEMA public TO forja_lectura;
-- Solo las tablas necesarias (mejor que ALL TABLES):
GRANT SELECT ON public.ventas, public.clientes TO forja_lectura;
```

Si el agente corre en otro equipo, el DBA también debe permitirlo en `pg_hba.conf`, solo desde esa IP:

```text
host  nombre_base  forja_lectura  192.168.1.50/32  scram-sha-256
```

y recargar la configuración (`SELECT pg_reload_conf();`). Si el agente corre en el mismo servidor que PostgreSQL, alcanza con `127.0.0.1/32`.

## Para Firebase

- [ ] Proyecto de Firebase destino.
- [ ] Service account con rol **Cloud Datastore User** (IAM → Cuentas de servicio → Claves → JSON). Llevarla en el pendrive y **borrarla** del pendrive después de instalar.

## Qué traer de vuelta

- `reports\diagnostico-*.json` (de cada equipo donde se corrió)
- `reports\diagnostico-qlikview-*.json`
- `reports\test-postgres-*.json`
- `reports\esquema-*.json`
- Respuestas a las preguntas de arriba
