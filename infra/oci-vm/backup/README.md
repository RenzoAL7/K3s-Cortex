# Respaldo de la VM

Cada noche a las 03:00 (hora de Lima) la VM sube a OCI Object Storage lo necesario
para reconstruir el clúster y sus bases de datos. Llega un correo si el respaldo falla,
si pasan 26 horas sin uno exitoso (timer desactivado, fallos repetidos) y si la VM
deja de dar señales durante 1 hora (apagada, sin red).

```text
cortex-backup.timer (03:00 America/Lima)
  └─▶ cortex-backup.service ──ok──▶ cortex-backups/ocivm/<fecha>/
           │                   └──▶ /var/lib/cortex-backup/ultimo-ok
           └──falla──▶ cortex-backup-aviso.service ──────────┐
                                                             │
cortex-backup-latido.timer (cada 15 min)                     │
  └─▶ cortex-backup-latido.service                           │
           └──▶ métrica respaldo_edad_horas ─┬─ > 26 ────────┤ alarma cortex-respaldo-ausente
                                             └─ 1 h sin datos┤ alarma cortex-latido-ausente
                                                             ▼
                                          topic cortex-alertas ─▶ correo
```

### Por qué un latido

En OCI, `absent()` se dispara en cuanto la ventana de la consulta (aquí `[1h]`) queda
sin datos; el número entre paréntesis, como en `absent(26h)`, no es un
plazo de gracia sino cuánto tiempo sigue evaluándose la ausencia. Y el retraso de
disparo (`pending-duration`) llega como mucho a 1 h. Una métrica diaria no se puede
vigilar con `absent()`: la primera versión de la alarma avisaba una hora después de
cada respaldo. Por eso la VM publica cada 15 min cuántas horas lleva sin respaldo
exitoso, y las alarmas vigilan ese valor.

## Qué se guarda

| Archivo | Contenido |
|---|---|
| `k3s-server.tar.gz` | `state.db` (copia consistente con la API de backup de SQLite), `token`, `cred/`, `tls/`, `etc/`, `manifests/` y `/etc/rancher/k3s/config.yaml` |
| `postgres-lima-rent.sql.gz` | `pg_dumpall` de `lima-rent-postgres-0` (MLflow) |
| `postgres-gasto-publico.sql.gz` | `pg_dumpall` de `airflow-postgres-0` |
| `cloud-quiz-datos.tar.gz` | Cuentas y avance de Cloud Quiz, del PVC `cloud-quiz-datos`: `cuentas.json` (personas, sesiones e invitaciones) y un `<id>.json` por cuenta con su avance. El `id` son 32 caracteres hexadecimales y está en `cuentas.json` |
| `SHA256SUMS` | Se sube al final. Si falta, esa copia quedó a medias: no usarla |

`cred/encryption-config.json` es imprescindible: el clúster usa `secrets-encryption`
y sin esa clave los Secrets de `state.db` son ilegibles.

Los datos de Cloud Quiz se leen de la carpeta del volumen en el host, porque su imagen
no trae shell ni `tar`. Solo se copian los `*.json`: quedan fuera los candados
(`*.json.lock`) y los temporales (`.nuevo-*`, `.prueba-*`). Si el PVC no existe o está
vacío, el log deja un `AVISO` y esa copia va sin el archivo. Si el volumen existe y no se
puede copiar, lo demás se sube igual y el servicio termina con error, para que llegue el
correo.

Aparte, OCI respalda el boot volume completo una vez al mes (policy
`cortex-mensual-gratis`). Sirve para recuperar la VM entera (sistema, firewalld,
units de systemd, drop-in del kubelet) sin reinstalar. Con 40 días de retención nunca
hay más de 2 a la vez: Always Free incluye 5 backups de volumen (por cantidad, no por
tamaño, sumando boot y block volumes de todo el tenancy). Cualquier backup manual
cuenta para ese límite: pasar de 5 tiene costo.

No se guarda `gasto-data` (el pipeline de peru-spend-tracker lo regenera), las
imágenes (están en GHCR) ni los manifiestos de las aplicaciones (están en Git).

El archivo de K3s contiene secretos: el token, las llaves de la CA y la clave de
cifrado. El de Cloud Quiz contiene el nombre que se le puso a cada persona, en qué
equipos entró y su avance con sus notas. De las sesiones y las invitaciones solo lleva
el hash SHA-256, así que no sirve para entrar, y las cuentas no llevan correo. El bucket
es privado.

Hasta el 17 de diciembre de 2026 Cloud Quiz guardaba un archivo por correo
(`<sha256 del correo>.json`, 64 caracteres) con el correo dentro. Las copias de esos
días lo contienen, y también las posteriores si esos archivos siguen en el volumen. El
servidor ya no los usa.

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
| Policy `cortex-vm-backup-metricas` | La VM solo puede publicar métricas del namespace `cortex_backup` (`respaldo_edad_horas` y `respaldo_ok`) |
| Policy de backup `cortex-mensual-gratis` (Block Volume) | Backup incremental del boot volume de `OCI_VM` el día 1 de cada mes, 09:00 UTC, retenido 40 días |
| Alarma `cortex-respaldo-ausente` (Monitoring) | `respaldo_edad_horas[1h]{host = "ocivm"}.groupBy(host).last() > 26`, crítica, al topic `cortex-alertas` |
| Alarma `cortex-latido-ausente` (Monitoring) | `respaldo_edad_horas[1h]{host = "ocivm"}.groupBy(host).absent(72h)`, crítica, al topic `cortex-alertas` |

La VM se autentica con instance principal: no guarda claves. Tampoco puede leer,
sobrescribir ni borrar copias, así que alguien que entre a la VM no puede destruir
los respaldos. Para leerlos hace falta la cuenta del propietario.

## Instalación en la VM

Requiere `python39-oci-cli` (repositorio `ol9_oci_included`). Desde el Mac:

```bash
scp infra/oci-vm/backup/{cortex-backup.sh,cortex-backup-aviso.sh,cortex-backup-latido.sh,*.service,*.timer,cortex-backup.env.example} OCI_VM:/tmp/
```

En la VM:

```bash
sudo dnf install -y python39-oci-cli
sudo install -m 700 /tmp/cortex-backup.sh /usr/local/sbin/cortex-backup
sudo install -m 700 /tmp/cortex-backup-aviso.sh /usr/local/sbin/cortex-backup-aviso
sudo install -m 700 /tmp/cortex-backup-latido.sh /usr/local/sbin/cortex-backup-latido
sudo install -m 644 /tmp/cortex-backup{,-aviso,-latido}.service /tmp/cortex-backup{,-latido}.timer /etc/systemd/system/
sudo install -m 600 /tmp/cortex-backup.env.example /etc/cortex-backup.env   # completar ALERT_TOPIC_ID y METRICS_COMPARTMENT_ID
sudo systemctl daemon-reload
sudo systemctl enable --now cortex-backup.timer cortex-backup-latido.timer
sudo systemctl start cortex-backup.service   # crea /var/lib/cortex-backup/ultimo-ok
```

Sin `ultimo-ok` el latido publica 999 y la alarma `cortex-respaldo-ausente` avisa:
correr un respaldo justo después de instalar.

## Operación

```bash
systemctl list-timers 'cortex-backup*'             # próximas corridas
sudo systemctl start cortex-backup.service         # respaldo ahora
journalctl -u cortex-backup.service -n 50          # log de la última corrida
journalctl -u cortex-backup-latido.service -n 5    # últimos latidos
```

Estado de las alarmas y último latido, desde el Mac (`$COMP` = OCID del
compartment Cloud):

```bash
oci monitoring alarm-status list-alarms-status --compartment-id "$COMP" \
  --query 'data[?starts_with("display-name",`cortex-`)].{alarma:"display-name",estado:status,desde:"timestamp-triggered"}'
oci monitoring metric-data summarize-metrics-data --compartment-id "$COMP" --namespace cortex_backup \
  --query-text 'respaldo_edad_horas[1m]{host = "ocivm"}.max()' --start-time "$(date -u -v-1H +%FT%TZ)" \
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

### Las cuentas y el avance de Cloud Quiz

Con la copia ya en la VM (`scp`). No hace falta detener nada: el servidor nota cuando un
archivo cambió y cada uno se reemplaza con un rename. Los archivos se extraen dentro
del propio volumen para que tomen su etiqueta de SELinux; traídos con `mv` desde `/tmp`,
el pod no podría leerlos.

```bash
PV=$(kubectl -n cloud-quiz get pvc cloud-quiz-datos -o jsonpath='{.spec.volumeName}')
RUTA=$(kubectl get pv "$PV" -o jsonpath='{.spec.hostPath.path}{.spec.local.path}')
sudo mkdir "${RUTA:?}/.restaurar"
sudo tar -xzf cloud-quiz-datos.tar.gz -C "$RUTA/.restaurar"
sudo find "$RUTA/.restaurar" -name '*.json' -exec mv -f -t "$RUTA" {} +
sudo rmdir "$RUTA/.restaurar"
```

Esto también restaura `cuentas.json`: las personas, los accesos y las sesiones vuelven a
como estaban en la fecha de la copia.

- Quien perdió el acceso o fue borrado después de esa fecha lo recupera. Revisar la lista
  en `#/admin` y quitárselo de nuevo.
- Quien fue invitado después deja de tener cuenta: hay que invitarlo otra vez.
- Si la sesión de admin no estaba en la copia, esto da un enlace nuevo para entrar:
  `kubectl -n cloud-quiz exec deploy/cloud-quiz -- /servidor admin`.

#### Una sola persona

Se restaura solo su archivo de avance, sin tocar `cuentas.json`. Su cuenta tiene que
existir todavía en el `cuentas.json` del volumen; si se borró, el servidor no usa el
archivo, y al invitarla de nuevo recibe otro `id`. Con `PV` y `RUTA` como arriba, buscar
el `id` por el nombre que aparece en `#/admin`:

```bash
sudo cat "${RUTA:?}/cuentas.json" | jq -r '.cuentas[] | select(.nombre=="Ana") | .id'
```

Debe salir un solo `id` (dos personas pueden tener el mismo nombre). Luego repetir los
pasos de arriba, pero extrayendo solo ese archivo:

```bash
sudo tar -xzf cloud-quiz-datos.tar.gz -C "$RUTA/.restaurar" "./<id>.json"
```

Al volver a sincronizar, cada navegador junta su copia con la restaurada y sube lo que
tenga más nuevo.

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
`local-path` vuelven vacíos: restaurar cada Postgres y los datos de Cloud Quiz como en
las secciones anteriores. Si la carpeta de `cloud-quiz-datos` no existe, crearla antes
con los permisos que le da `local-path` (paso sin ensayar):

```bash
sudo install -d -m 700 "$(dirname "${RUTA:?}")"
sudo install -d -m 777 "$RUTA"
sudo restorecon -R "$(dirname "$RUTA")"
```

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

- Si el timer del respaldo se detiene, el aviso llega cuando el último respaldo
  cumple 26 h (unas 2 h después de la hora en que debió correr). Si el respaldo
  falla, el aviso del propio servicio llega en el momento.
- Las copias viven en la misma región y cuenta de OCI que la VM.
