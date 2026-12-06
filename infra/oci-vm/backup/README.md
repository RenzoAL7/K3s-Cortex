# Respaldo de la VM

Cada noche a las 03:00 (hora de Lima) la VM sube a OCI Object Storage lo necesario
para reconstruir el clúster y sus bases de datos. Llega un correo si el respaldo falla
y también si pasan 26 horas sin uno exitoso (timer desactivado, VM apagada, etc.).

```text
cortex-backup.timer (03:00 America/Lima)
  └─▶ cortex-backup.service ──ok──▶ cortex-backups/ocivm/<fecha>/
           │                   └──▶ métrica respaldo_ok ─┐
           └──falla──▶ cortex-backup-aviso.service ─┐     │ 26 h sin datos
                                                     ▼     ▼
                                   topic cortex-alertas ◀─ alarma cortex-respaldo-ausente
                                            └─▶ correo
```

## Qué se guarda

| Archivo | Contenido |
|---|---|
| `k3s-server.tar.gz` | `state.db` (copia consistente con la API de backup de SQLite), `token`, `cred/`, `tls/`, `etc/`, `manifests/` y `/etc/rancher/k3s/config.yaml` |
| `postgres-lima-rent.sql.gz` | `pg_dumpall` de `lima-rent-postgres-0` (MLflow) |
| `postgres-gasto-publico.sql.gz` | `pg_dumpall` de `airflow-postgres-0` |
| `SHA256SUMS` | Se sube al final. Si falta, esa copia quedó a medias: no usarla |

`cred/encryption-config.json` es imprescindible: el clúster usa `secrets-encryption`
y sin esa clave los Secrets de `state.db` son ilegibles.

Aparte, OCI respalda el boot volume completo una vez al mes (policy
`cortex-mensual-gratis`). Sirve para recuperar la VM entera (sistema, firewalld,
units de systemd, drop-in del kubelet) sin reinstalar. Con 40 días de retención nunca
hay más de 2 a la vez: Always Free incluye 5 backups de volumen (por cantidad, no por
tamaño, sumando boot y block volumes de todo el tenancy). Cualquier backup manual
cuenta para ese límite: pasar de 5 tiene costo.

No se guarda `gasto-data` (el pipeline de peru-spend-tracker lo regenera), las
imágenes (están en GHCR) ni los manifiestos de las aplicaciones (están en Git).

El archivo de K3s contiene secretos: el token, las llaves de la CA y la clave de
cifrado. El bucket es privado.

## Recursos en OCI

| Recurso | Para qué |
|---|---|
| Bucket `cortex-backups` (compartment Cloud) | Privado, Standard, sin versionado |
| Lifecycle `borrar-a-30-dias` | Borra las copias de más de 30 días |
| Policy `objectstorage-lifecycle-cortex-backups` | Object Storage necesita permiso propio para aplicar el lifecycle |
| Dynamic group `cortex-vm-backup` | Contiene solo a `OCI_VM`, por su OCID |
| Policy `cortex-vm-backup-escritura` | La VM solo puede crear y listar objetos del bucket |
| Topic `cortex-alertas` + suscripción por correo | Aviso de fallo |
| Policy `cortex-vm-backup-aviso` | La VM solo puede publicar en ese topic |
| Policy `cortex-vm-backup-metricas` | La VM solo puede publicar métricas del namespace `cortex_backup` |
| Policy de backup `cortex-mensual-gratis` (Block Volume) | Backup incremental del boot volume de `OCI_VM` el día 1 de cada mes, 09:00 UTC, retenido 40 días |
| Alarma `cortex-respaldo-ausente` (Monitoring) | `respaldo_ok[1h]{host = "ocivm"}.groupBy(host).absent(26h)`, crítica, al topic `cortex-alertas` |

La VM se autentica con instance principal: no guarda claves. Tampoco puede leer,
sobrescribir ni borrar copias, así que alguien que entre a la VM no puede destruir
los respaldos. Para leerlos hace falta la cuenta del propietario.

## Instalación en la VM

Requiere `python39-oci-cli` (repositorio `ol9_oci_included`). Desde el Mac:

```bash
scp infra/oci-vm/backup/{cortex-backup.sh,cortex-backup-aviso.sh,*.service,*.timer,cortex-backup.env.example} OCI_VM:/tmp/
```

En la VM:

```bash
sudo dnf install -y python39-oci-cli
sudo install -m 700 /tmp/cortex-backup.sh /usr/local/sbin/cortex-backup
sudo install -m 700 /tmp/cortex-backup-aviso.sh /usr/local/sbin/cortex-backup-aviso
sudo install -m 644 /tmp/cortex-backup{,-aviso}.service /tmp/cortex-backup.timer /etc/systemd/system/
sudo install -m 600 /tmp/cortex-backup.env.example /etc/cortex-backup.env   # completar ALERT_TOPIC_ID y METRICS_COMPARTMENT_ID
sudo systemctl daemon-reload
sudo systemctl enable --now cortex-backup.timer
```

## Operación

```bash
systemctl list-timers cortex-backup.timer      # próxima corrida
sudo systemctl start cortex-backup.service     # respaldo ahora
journalctl -u cortex-backup.service -n 50      # log de la última corrida
```

Estado de la alarma y último dato de la métrica, desde el Mac (`$COMP` = OCID del
compartment Cloud):

```bash
oci monitoring alarm-status list-alarms-status --compartment-id "$COMP" \
  --query 'data[?"display-name"==`cortex-respaldo-ausente`].{estado:status,desde:"timestamp-triggered"}'
oci monitoring metric-data summarize-metrics-data --compartment-id "$COMP" --namespace cortex_backup \
  --query-text 'respaldo_ok[1d]{host = "ocivm"}.max()' --start-time "$(date -u -v-3d +%FT%TZ)" \
  --query 'data[]."aggregated-datapoints"[-1]'
```

Listar las copias, desde el Mac:

```bash
oci os object list -bn cortex-backups --prefix ocivm/ --query 'data[].name' --output table
```

## Restaurar

Las copias se descargan desde el Mac (la VM no puede leerlas) y se comprueban:

```bash
oci os object bulk-download -bn cortex-backups --prefix ocivm/<fecha>/ --download-dir restore
cd restore/ocivm/<fecha> && shasum -a 256 -c SHA256SUMS
```

### Una base de datos

Con la copia ya en la VM (`scp`). `--force` corta las conexiones de MLflow, que
reconecta solo; mientras tanto la app puede dar errores:

```bash
kubectl -n lima-rent exec lima-rent-postgres-0 -- sh -c 'dropdb -U "$POSTGRES_USER" --force mlflow'
gzip -dc postgres-lima-rent.sql.gz | kubectl -n lima-rent exec -i lima-rent-postgres-0 -- \
  sh -c 'psql -U "$POSTGRES_USER" -d postgres'
```

El error `role "mlflow" already exists` es esperable y no afecta.

### El clúster completo en una VM nueva

Antes de instalar K3s, colocar el estado respaldado para que arranque con él en
vez de crear un clúster vacío:

```bash
mkdir /tmp/r && sudo tar -xzf k3s-server.tar.gz -C /tmp/r
sudo install -d -m 700 /etc/rancher/k3s /var/lib/rancher/k3s/server/db
sudo cp -a /tmp/r/etc/rancher/k3s/config.yaml /etc/rancher/k3s/
sudo cp -a /tmp/r/var/lib/rancher/k3s/server/. /var/lib/rancher/k3s/server/
sudo install -m 600 /tmp/r/state.db /var/lib/rancher/k3s/server/db/state.db
sudo rm -rf /tmp/r
```

Luego seguir `install-k3s.sh` desde la instalación de `kubelet-imagenes.conf` en
adelante, con la misma versión de K3s (`v1.36.4+k3s1`). Ese drop-in del kubelet
vive en `agent/` y no entra en la copia. El script se detiene si ya existe `config.yaml`.
Argo CD vuelve con sus Applications y resincroniza desde Git. Los PVC de
`local-path` vuelven vacíos: restaurar cada Postgres como en la sección anterior.

## Prueba de restauración

6 de diciembre de 2026, con la copia `ocivm/2026-12-06T154456Z`:

- `postgres-lima-rent.sql.gz` restaurado en un `postgres:17.6-alpine` local: la
  corrida de MLflow del 4 de diciembre, el modelo `lima-rent` v1 y sus métricas
  (MAE holdout 807,14) coinciden con producción.
- `k3s-server.tar.gz` levantado en `rancher/k3s:v1.36.4-k3s1` con
  `server --disable-agent --secrets-encryption` sobre un volumen de Docker (en un
  bind mount de macOS falla el socket de kine). La API respondió en unos 9 s con los
  13 namespaces, las 9 Applications, 28 Deployments y los 20 Secrets descifrables.

No se ensayó todavía la restauración completa en una VM nueva.

## Límites

- La alarma de ausencia tarda hasta 26 h en avisar. Si el respaldo falla, el aviso
  del propio servicio llega en el momento.
- Las copias viven en la misma región y cuenta de OCI que la VM.
