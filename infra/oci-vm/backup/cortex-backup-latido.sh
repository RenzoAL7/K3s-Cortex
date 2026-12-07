#!/usr/bin/env bash
# Latido del respaldo de K3s-Cortex: publica en OCI Monitoring cuántas horas
# pasaron desde el último respaldo exitoso (métrica respaldo_edad_horas,
# namespace cortex_backup, dimensión host=ocivm).
# Lo corre cortex-backup-latido.timer cada 15 min. Prueba manual:
#   sudo systemctl start cortex-backup-latido.service
#
# Por qué un latido y no vigilar respaldo_ok directamente: en OCI, absent() se
# dispara apenas la ventana de la consulta (máx. 1 h) queda sin datos, y el
# respaldo publica un solo dato al día. Con un dato cada 15 min, dos alarmas
# cubren todo:
#   respaldo_edad_horas > 26  -> no hubo respaldo exitoso (timer parado o fallos)
#   respaldo_edad_horas ausente 1 h -> la VM está apagada o no puede publicar
set -euo pipefail
[[ "$EUID" -eq 0 ]] || { echo 'Ejecuta con sudo.' >&2; exit 1; }
: "${METRICS_COMPARTMENT_ID:?falta METRICS_COMPARTMENT_ID en /etc/cortex-backup.env}"

# Lo escribe cortex-backup al terminar bien: segundos desde epoch, UTC.
ULTIMO_OK="${ULTIMO_OK:-/var/lib/cortex-backup/ultimo-ok}"
# Sin registro de un respaldo exitoso, se publica un valor que dispara la alarma.
SIN_REGISTRO=999

export OCI_CLI_AUTH=instance_principal
export OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING=True

ahora=$(date -u +%s)
if ultimo=$(cat "$ULTIMO_OK" 2>/dev/null) && [[ "$ultimo" =~ ^[0-9]+$ ]]; then
  edad=$(awk -v a="$ahora" -v u="$ultimo" 'BEGIN { printf "%.2f", (a - u) / 3600 }')
else
  echo "AVISO: no hay registro válido en $ULTIMO_OK; se publica $SIN_REGISTRO" >&2
  edad=$SIN_REGISTRO
fi

datos=$(printf '[{"namespace":"cortex_backup","compartmentId":"%s","name":"respaldo_edad_horas","dimensions":{"host":"ocivm"},"datapoints":[{"timestamp":"%s","value":%s}]}]' \
  "$METRICS_COMPARTMENT_ID" "$(date -u -d "@$ahora" +%Y-%m-%dT%H:%M:%SZ)" "$edad")

salida=$(oci monitoring metric-data post \
  --metric-data "$datos" \
  --endpoint "https://telemetry-ingestion.${OCI_REGION:-us-ashburn-1}.oraclecloud.com" 2>&1) \
  && grep -q '"failed-metrics-count": 0' <<<"$salida" \
  || { echo "No se pudo publicar respaldo_edad_horas:" >&2; echo "$salida" >&2; exit 1; }

echo "respaldo_edad_horas=$edad publicado"
