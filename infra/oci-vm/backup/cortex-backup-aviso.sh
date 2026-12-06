#!/usr/bin/env bash
# Publica en OCI Notifications que el respaldo falló, con las últimas líneas del log.
# Lo ejecuta cortex-backup-aviso.service; ALERT_TOPIC_ID viene de /etc/cortex-backup.env.
# La VM solo puede publicar en ese topic (policy cortex-vm-backup-aviso).
set -euo pipefail
: "${ALERT_TOPIC_ID:?Falta ALERT_TOPIC_ID en /etc/cortex-backup.env}"

export OCI_CLI_AUTH=instance_principal
export OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING=True

unidad="${1:-cortex-backup.service}"
log=$(journalctl -u "$unidad" -n 30 --no-pager -o short-iso 2>&1 || true)

cuerpo=$(printf 'El respaldo nocturno de K3s-Cortex falló en %s.\n\nRevisar en la VM:\n  journalctl -u %s -n 100\n  sudo systemctl start %s\n\nÚltimas líneas:\n%s\n' \
  "$(hostname)" "$unidad" "$unidad" "$log")

oci ons message publish \
  --topic-id "$ALERT_TOPIC_ID" \
  --title "K3s-Cortex: falló el respaldo nocturno" \
  --body "$cuerpo" \
  >/dev/null
echo "Aviso publicado en OCI Notifications"
