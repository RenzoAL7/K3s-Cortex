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
#   cloud-quiz-datos.tar.gz      avance de Cloud Quiz: un JSON por persona
#   SHA256SUMS                   se sube al final: si falta, la copia quedó a medias
#
# Contiene secretos (token, llaves de la CA, clave de cifrado de Secrets) y los
# correos de las personas invitadas a Cloud Quiz: el bucket es privado y solo el
# propietario de la cuenta puede leerlo.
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
# namespace/pvc con el avance de Cloud Quiz.
CLOUD_QUIZ_PVC=cloud-quiz/cloud-quiz-datos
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

# 3. Avance de Cloud Quiz. Su imagen es distroless (sin shell ni tar) y no sirve
#    kubectl exec: se lee la carpeta del volumen local-path en el host. El servidor
#    reemplaza cada archivo con rename, así que en caliente sale siempre entero.
#    Devuelve 1 si no se pudo consultar el volumen o copiarlo.
respaldar_cloud_quiz() {
  local ns=${CLOUD_QUIZ_PVC%%/*} pvc=${CLOUD_QUIZ_PVC#*/}
  local lista="$trabajo/cloud-quiz.lista" salida="$trabajo/cloud-quiz-datos.tar.gz"
  local pv ruta rc=0
  # Se llama desde un if, donde set -e no actúa: cada fallo se revisa a mano.
  pv=$("${KUBECTL[@]}" -n "$ns" get pvc "$pvc" --ignore-not-found \
    -o jsonpath='{.spec.volumeName}') || return 1
  if [[ -z "$pv" ]]; then
    log "AVISO: el PVC $CLOUD_QUIZ_PVC no existe o aún no tiene volumen; se sigue sin él"
    return 0
  fi
  # local-path crea PV de tipo hostPath o local según su configuración.
  ruta=$("${KUBECTL[@]}" get pv "$pv" \
    -o jsonpath='{.spec.hostPath.path}{.spec.local.path}') || return 1
  [[ -d "$ruta" ]] || { echo "El volumen $pv no tiene carpeta en el host: '$ruta'" >&2; return 1; }

  # Quedan fuera los candados (*.json.lock) y los temporales (.nuevo-*, .prueba-*).
  # Los nombres van con ./ para que tar nunca tome uno por opción.
  (cd "$ruta" && find . -maxdepth 1 -type f -name '*.json' ! -name '.*' -print0) > "$lista" || return 1
  if [[ ! -s "$lista" ]]; then
    log "AVISO: el PVC $CLOUD_QUIZ_PVC está vacío; se sigue sin él"
    return 0
  fi
  # tar sale con 1 si un archivo cambió mientras lo leía: la copia sirve. Con 2 o más, no.
  tar -czf "$salida" -C "$ruta" --null -T "$lista" || rc=$?
  if (( rc > 1 )); then
    rm -f "$salida"
    return 1
  fi
  log "cloud-quiz-datos.tar.gz listo ($(tr -cd '\0' < "$lista" | wc -c) archivos)"
}
# Un fallo aquí no impide subir lo demás: se informa al final, con la copia ya a salvo.
cloud_quiz_fallo=0
if ! respaldar_cloud_quiz; then
  cloud_quiz_fallo=1
  echo "ERROR: no se pudo copiar $CLOUD_QUIZ_PVC; se sigue con lo demás" >&2
fi

# 4. Verificar y subir. --no-overwrite: la VM tampoco tiene permiso para pisar.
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

# 5. Hora del último respaldo exitoso. cortex-backup-latido la convierte cada
# 15 min en la métrica respaldo_edad_horas, que vigilan las alarmas.
# Escritura atómica: el latido nunca lee un archivo a medias.
install -d -m 755 /var/lib/cortex-backup
date -u +%s > /var/lib/cortex-backup/ultimo-ok.tmp
mv -f /var/lib/cortex-backup/ultimo-ok.tmp /var/lib/cortex-backup/ultimo-ok
log "Registrado en /var/lib/cortex-backup/ultimo-ok"

# 6. Métrica respaldo_ok (valor: bytes subidos), para ver en Monitoring cuándo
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

# Salir con error dispara el correo de cortex-backup-aviso.
if (( cloud_quiz_fallo )); then
  echo "Respaldo subido, pero sin cloud-quiz-datos.tar.gz: ver el ERROR de arriba" >&2
  exit 1
fi
log "Respaldo terminado"
