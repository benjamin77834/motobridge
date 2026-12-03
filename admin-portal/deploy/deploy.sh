#!/usr/bin/env bash
# Sube el codigo de la Lambda y el sitio estatico a Amplify (despliegue manual).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
: "${AMPLIFY_APP_ID:?falta provision.sh}"
ERR="$(mktemp)"; TMP="$(mktemp -d)"; trap 'rm -rf "$ERR" "$TMP"' EXIT

zip_lambda "$TMP/lambda.zip"
aws lambda update-function-code --function-name "$LAMBDA_NAME" --zip-file "fileb://$TMP/lambda.zip" \
  > /dev/null 2> "$ERR" || die_unauthorized "$ERR"
echo "Lambda actualizada."

mkdir "$TMP/site"
cp "$ROOT_DIR"/web/* "$TMP/site/"
cat > "$TMP/site/config.json" <<JSON
{"region":"$REGION","clientId":"$CLIENT_ID","apiUrl":"$API_URL","relayServer":"$RELAY_SERVER"}
JSON
(cd "$TMP/site" && zip -q -r ../site.zip .)
aws amplify create-deployment --region "$AMPLIFY_REGION" --app-id "$AMPLIFY_APP_ID" --branch-name main \
  --query '[jobId,zipUploadUrl]' --output text > "$TMP/o" 2> "$ERR" || die_unauthorized "$ERR"
JOB_ID="$(cut -f1 "$TMP/o")"; UPLOAD_URL="$(cut -f2 "$TMP/o")"
curl -fsS -X PUT -H 'Content-Type: application/zip' --data-binary "@$TMP/site.zip" "$UPLOAD_URL" > /dev/null
aws amplify start-deployment --region "$AMPLIFY_REGION" --app-id "$AMPLIFY_APP_ID" --branch-name main \
  --job-id "$JOB_ID" --query jobSummary.status --output text 2> "$ERR" || die_unauthorized "$ERR"
echo "Sitio enviado a https://$SUB_DOMAIN.$ROOT_DOMAIN"
