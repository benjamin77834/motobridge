#!/usr/bin/env bash
# Borra los recursos del portal. Pide escribir BORRAR. El secreto se borra aparte (puede tener grupos vivos).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
read -r -p "Esto borra Amplify, API, Lambda, Cognito y rol. Escribe BORRAR: " ANS
[ "$ANS" = "BORRAR" ] || { echo "Cancelado."; exit 1; }
[ -n "${AMPLIFY_APP_ID:-}" ] && aws amplify delete-app --region "$AMPLIFY_REGION" --app-id "$AMPLIFY_APP_ID" > /dev/null
[ -n "${API_ID:-}" ] && aws apigatewayv2 delete-api --api-id "$API_ID"
aws lambda delete-function --function-name "$LAMBDA_NAME"
[ -n "${POOL_ID:-}" ] && aws cognito-idp delete-user-pool --user-pool-id "$POOL_ID"
aws iam delete-role-policy --role-name "$ROLE_NAME" --policy-name secret-and-logs
aws iam delete-role --role-name "$ROLE_NAME"
rm -f "$STATE_FILE"
echo "Listo. El secreto $SECRET_NAME se conserva; para borrarlo:"
echo "  aws secretsmanager delete-secret --secret-id $SECRET_NAME --recovery-window-in-days 7"
