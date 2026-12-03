#!/usr/bin/env bash
# Rol de instancia del relay: solo GetSecretValue sobre el ARN del secreto. Idempotente.
# Requiere provision.sh (SECRET_ARN) y server/relay/deploy/.state.env (INSTANCE_ID).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
: "${SECRET_ARN:?falta provision.sh}"
. "$DEPLOY_DIR/../../server/relay/deploy/.state.env"
EC2_REGION="mx-central-1"
RELAY_ROLE="monobridge-relay-instance"
ERR="$(mktemp)"; TMP="$(mktemp -d)"; trap 'rm -rf "$ERR" "$TMP"' EXIT
TAGS_KV="Key=$TAG_KEY,Value=$TAG_VALUE"
if ! aws iam get-role --role-name "$RELAY_ROLE" > /dev/null 2>&1; then
  aws iam create-role --role-name "$RELAY_ROLE" --assume-role-policy-document "file://$DEPLOY_DIR/policies/ec2-trust.json" \
    --tags "$TAGS_KV" > /dev/null 2> "$ERR" || die_unauthorized "$ERR"
  aws iam create-instance-profile --instance-profile-name "$RELAY_ROLE" --tags "$TAGS_KV" > /dev/null 2> "$ERR" || die_unauthorized "$ERR"
  aws iam add-role-to-instance-profile --instance-profile-name "$RELAY_ROLE" --role-name "$RELAY_ROLE" 2> "$ERR" || die_unauthorized "$ERR"
fi
sed "s|__SECRET_ARN__|$SECRET_ARN|" "$DEPLOY_DIR/policies/relay-policy.json" > "$TMP/p.json"
aws iam put-role-policy --role-name "$RELAY_ROLE" --policy-name read-groups-secret \
  --policy-document "file://$TMP/p.json" 2> "$ERR" || die_unauthorized "$ERR"
sleep 10
N="$(aws ec2 describe-iam-instance-profile-associations --region "$EC2_REGION" \
  --filters Name=instance-id,Values="$INSTANCE_ID" Name=state,Values=associated,associating \
  --query 'length(IamInstanceProfileAssociations)' --output text)"
if [ "$N" = "0" ]; then
  aws ec2 associate-iam-instance-profile --region "$EC2_REGION" --instance-id "$INSTANCE_ID" \
    --iam-instance-profile "Name=$RELAY_ROLE" > /dev/null 2> "$ERR" || die_unauthorized "$ERR"
fi
echo "Rol de instancia asociado."
