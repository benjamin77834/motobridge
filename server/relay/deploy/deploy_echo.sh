#!/usr/bin/env bash
# Instala echo_bot.py y su unidad systemd en la instancia. Requiere que ya exista
# /etc/monobridge-relay/echo.env con ECHO_GROUP_CODE=... (ver create_demo_group.py);
# si no existe, instala todo pero no arranca el servicio.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$STATE_FILE"
SSH_OPTS=(-i "$SSH_KEY_FILE" -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes)
HOST="ec2-user@$PUBLIC_IP"
scp "${SSH_OPTS[@]}" "$DEPLOY_DIR/../echo_bot.py" "$DEPLOY_DIR/monobridge-echo.service" "$HOST:/tmp/"
ssh "${SSH_OPTS[@]}" "$HOST" "sudo bash -s" <<'REMOTE'
set -euo pipefail
install -d -m 755 /opt/monobridge-relay
install -m 644 /tmp/echo_bot.py /opt/monobridge-relay/echo_bot.py
install -m 644 /tmp/monobridge-echo.service /etc/systemd/system/monobridge-echo.service
rm -f /tmp/echo_bot.py /tmp/monobridge-echo.service
systemctl daemon-reload
if [ -s /etc/monobridge-relay/echo.env ]; then
  chown root:relay /etc/monobridge-relay/echo.env
  chmod 640 /etc/monobridge-relay/echo.env
  systemctl enable monobridge-echo
  systemctl restart monobridge-echo
  sleep 1
  systemctl is-active monobridge-echo
else
  echo "Falta /etc/monobridge-relay/echo.env (ECHO_GROUP_CODE=...); servicio instalado pero no arrancado."
fi
REMOTE
