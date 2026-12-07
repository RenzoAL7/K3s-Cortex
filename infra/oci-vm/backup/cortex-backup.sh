#!/usr/bin/env bash
# Respaldo de K3s-Cortex hacia OCI Object Storage (bucket cortex-backups).
# Ejecutar en la VM: sudo /usr/local/sbin/cortex-backup
#
# Sube con instance principal: la VM pertenece al dynamic group cortex-vm-backup,
# que solo puede crear y listar objetos en el bucket (no leer, sobrescribir ni
# borrar). La regla de lifecycle del bucket borra las copias de más de 30 días.
#
# Cada corrida deja en ocivm/<fecha>/:
#   k3s-server.tar.gz            state.db (copia consistente), token, cred, tls...
#   postgres-<namespace>.sql.gz  pg_dumpall de cada Postgres del clúster
#   SHA256SUMS                   se sube al final: si falta, la copia quedó a medias
#
# Contiene secretos (token, llaves de la CA, clave de cifrado de Secrets): el
# bucket es privado y solo el propietario de la cuenta puede leerlo.
set -euo pipefail
umask 077
[[ "$EUID" -eq 0 ]] || { echo 'Ejecuta con sudo.' >&2; exit 1; }

OS_NAMESPACE="${OS_NAMESPACE:-idur1kkrru56}"
BUCKET="${BUCKET:-cortex-backups}"
K3S_SERVER=/var/lib/rancher/k3s/server
KUBECTL=(/usr/local/bin/k3s kubectl)
# namespace/pod. pg_dumpall guarda roles y todas las bases de esa instancia.
POSTGRES_PODS=(
  lima-rent/lima-rent-postgres-0
  gasto-publico/airflow-postgres-0
)
# gasto-data (peru-spend-tracker) no se respalda: el pipeline lo regenera.

export OCI_CLI_AUTH=instance_principal
export OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING=True

fecha=$(date -u +%Y-%m-%dT%H%M%SZ)
prefijo="ocivm/$fecha"
trabajo=$(mktemp -d /var/tmp/cortex-backup.XXXXXX)
trap 'rm -rf "$trabajo"' EXIT

log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"; }

log "Inicio del respaldo $prefijo"

# 1. Estado de K3s. Copiar state.db con cp mientras K3s escribe puede dar una
#    base corrupta; la API de backup de SQLite saca una copia consistente.
python3 - "$K3S_SERVER/db/state.db" "$trabajo/state.db" <<'PY'
import sqlite3, sys
origen = sqlite3.connect(sys.argv[1], timeout=30)
destino = sqlite3.connect(sys.argv[2])
origen.backup(destino)
resultado = destino.execute("pragma integrity_check").fetchone()[0]
destino.close()
origen.close()
if resultado != "ok":
    sys.exit(f"state.db: integrity_check devolvió {resultado}")
PY
log "state.db copiado e íntegro"

# Sin token, cred y tls la base no sirve: los Secrets están cifrados con la
# clave de cred/ y los certificados del clúster salen de tls/.
tar -czf "$trabajo/k3s-server.tar.gz" \
  -C / \
  etc/rancher/k3s/config.yaml \
  var/lib/rancher/k3s/server/token \
  var/lib/rancher/k3s/server/cred \
  var/lib/rancher/k3s/server/tls \
  var/lib/rancher/k3s/server/etc \
  var/lib/rancher/k3s/server/manifests \
  -C "$trabajo" state.db
rm -f "$trabajo/state.db"
log "k3s-server.tar.gz listo"

# 2. Postgres. kubectl exec no pasa por las NetworkPolicies.
for ref in "${POSTGRES_PODS[@]}"; do
  ns=${ref%%/*}
  pod=${ref#*/}
  salida="$trabajo/postgres-$ns.sql.gz"
  "${KUBECTL[@]}" -n "$ns" exec "$pod" -- \
    sh -c 'pg_dumpall -U "$POSTGRES_USER"' | gzip -9 > "$salida"
  # pg_dumpall escribe esta línea al terminar: si falta, el dump quedó cortado.
  [[ "$(zcat "$salida" | tail -n 5)" == *'PostgreSQL database cluster dump complete'* ]] \
    || { echo "Dump incompleto de $ref" >&2; exit 1; }
  log "postgres-$ns.sql.gz listo"
done

# 3. Verificar y subir. --no-overwrite: la VM tampoco tiene permiso para pisar.
(cd "$trabajo" && gzip -t ./*.gz && sha256sum ./*.gz > SHA256SUMS)

subir() {
  local salida
  # La CLI escribe "Uploading object" en stderr: solo se muestra si falla.
  if ! salida=$(oci os object put \
    --namespace "$OS_NAMESPACE" \
    --bucket-name "$BUCKET" \
    --name "$prefijo/$1" \
    --file "$trabajo/$1" \
    --no-overwrite \
    --no-multipart 2>&1); then
    echo "No se pudo subir $1:" >&2
    echo "$salida" >&2
    return 1
  fi
}

for archivo in "$trabajo"/*.gz; do
  subir "$(basename "$archivo")"
done
subir SHA256SUMS

log "Subido a $BUCKET/$prefijo:"
(cd "$trabajo" && du -h ./*.gz SHA256SUMS | sed 's#\./##')

# 4. Hora del último respaldo exitoso. cortex-backup-latido la convierte cada
# 15 min en la métrica respaldo_edad_horas, que vigilan las alarmas.
# Escritura atómica: el latido nunca lee un archivo a medias.
install -d -m 755 /var/lib/cortex-backup
date -u +%s > /var/lib/cortex-backup/ultimo-ok.tmp
mv -f /var/lib/cortex-backup/ultimo-ok.tmp /var/lib/cortex-backup/ultimo-ok
log "Registrado en /var/lib/cortex-backup/ultimo-ok"

# 5. Métrica respaldo_ok (valor: bytes subidos), para ver en Monitoring cuándo
# hubo respaldo y de qué tamaño. Ninguna alarma depende de ella. Un fallo aquí
# no anula la copia ya subida.
publicar_metrica() {
  local datos="$trabajo/metrica.json" bytes salida
  bytes=$(cat "$trabajo"/*.gz "$trabajo/SHA256SUMS" | wc -c)
  printf '[{"namespace":"cortex_backup","compartmentId":"%s","name":"respaldo_ok","dimensions":{"host":"ocivm"},"datapoints":[{"timestamp":"%s","value":%s}]}]\n' \
    "$METRICS_COMPARTMENT_ID" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$bytes" > "$datos"
  salida=$(oci monitoring metric-data post \
    --metric-data "file://$datos" \
    --endpoint "https://telemetry-ingestion.${OCI_REGION:-us-ashburn-1}.oraclecloud.com" 2>&1) \
    && grep -q '"failed-metrics-count": 0' <<<"$salida" \
    || { echo "AVISO: no se pudo publicar la métrica respaldo_ok:" >&2; echo "$salida" >&2; return 0; }
  log "Métrica respaldo_ok publicada ($bytes bytes)"
}
if [[ -n "${METRICS_COMPARTMENT_ID:-}" ]]; then
  publicar_metrica
else
  log "AVISO: falta METRICS_COMPARTMENT_ID en /etc/cortex-backup.env; no se publica la métrica"
fi
log "Respaldo terminado"
