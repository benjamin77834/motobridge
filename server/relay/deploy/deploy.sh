#!/usr/bin/env bash
# Installs relay.py + systemd unit on the instance. Creates the group code on the
# server only if none exists; the code is never stored in the repo.
# To read the code: ssh ... 'sudo cat /etc/monobridge-relay/groups.conf'
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$STATE_FILE"
SSH_OPTS=(-i "$SSH_KEY_FILE" -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes)
HOST="ec2-user@$PUBLIC_IP"

for _ in $(seq 1 40); do ssh "${SSH_OPTS[@]}" -o ConnectTimeout=5 "$HOST" true 2>/dev/null && break; sleep 5; done

scp "${SSH_OPTS[@]}" "$DEPLOY_DIR/../relay.py" "$DEPLOY_DIR/monobridge-relay.service" "$HOST:/tmp/"
# SECRET_ARN (admin-portal/deploy/.state.env): si existe, los grupos viven en Secrets Manager.
SECRET_ARN="$(sed -n 's/^SECRET_ARN=//p' "$DEPLOY_DIR/../../../admin-portal/deploy/.state.env" 2>/dev/null || true)"
sed "s|__SECRET_ARN__|$SECRET_ARN|" "$DEPLOY_DIR/monobridge-relay.service" > /tmp/monobridge-relay.service.$$
scp "${SSH_OPTS[@]}" /tmp/monobridge-relay.service.$$ "$HOST:/tmp/monobridge-relay.service"
rm -f /tmp/monobridge-relay.service.$$
NEWCODE="$(python3 -c 'import secrets;print(secrets.token_urlsafe(12))')"
ssh "${SSH_OPTS[@]}" "$HOST" "sudo bash -s" <<REMOTE
set -euo pipefail
id relay >/dev/null 2>&1 || useradd --system --shell /sbin/nologin --home-dir /nonexistent relay
install -d -m 755 /opt/monobridge-relay
install -m 644 /tmp/relay.py /opt/monobridge-relay/relay.py
install -d -m 750 -o root -g relay /etc/monobridge-relay
if [ -z '$SECRET_ARN' ] && [ ! -s /etc/monobridge-relay/groups.conf ]; then
  umask 027
  printf '%s\n' '$NEWCODE' > /etc/monobridge-relay/groups.conf
  chown root:relay /etc/monobridge-relay/groups.conf
  chmod 640 /etc/monobridge-relay/groups.conf
  echo "Código de grupo creado en el servidor (léelo por SSH, no se imprime aquí)."
fi
install -m 644 /tmp/monobridge-relay.service /etc/systemd/system/monobridge-relay.service
rm -f /tmp/relay.py /tmp/monobridge-relay.service
systemctl daemon-reload
systemctl enable monobridge-relay
systemctl restart monobridge-relay
sleep 1
systemctl is-active monobridge-relay
REMOTE
