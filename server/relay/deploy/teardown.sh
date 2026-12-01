#!/usr/bin/env bash
# Deletes everything created by provision.sh. Asks for typed confirmation.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$STATE_FILE"
echo "Se borrarán: instancia ${INSTANCE_ID:-?}, Elastic IP ${ALLOC_ID:-?}, SG ${SG_ID:-?}$([ "${KEY_IMPORTED:-}" = yes ] && echo ", key pair $KEY_NAME")."
read -r -p 'Escribe BORRAR para continuar: ' ans
[ "$ans" = "BORRAR" ] || { echo "Cancelado."; exit 1; }
if [ -n "${INSTANCE_ID:-}" ]; then
  aws ec2 terminate-instances --instance-ids "$INSTANCE_ID" >/dev/null
  aws ec2 wait instance-terminated --instance-ids "$INSTANCE_ID"
fi
if [ -n "${ALLOC_ID:-}" ]; then
  ASSOC=$(aws ec2 describe-addresses --allocation-ids "$ALLOC_ID" --query 'Addresses[0].AssociationId' --output text 2>/dev/null || true)
  if [ -n "$ASSOC" ] && [ "$ASSOC" != "None" ]; then aws ec2 disassociate-address --association-id "$ASSOC"; fi
  aws ec2 release-address --allocation-id "$ALLOC_ID"
fi
if [ -n "${SG_ID:-}" ]; then aws ec2 delete-security-group --group-id "$SG_ID"; fi
if [ "${KEY_IMPORTED:-}" = yes ]; then aws ec2 delete-key-pair --key-name "$KEY_NAME"; fi
rm -f "$STATE_FILE"
echo "Todo borrado."
