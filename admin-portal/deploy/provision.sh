#!/usr/bin/env bash
# Crea secreto, rol, Lambda, HTTP API + JWT authorizer, Cognito y Amplify. Idempotente via .state.env.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
ERR="$(mktemp)"; TMP="$(mktemp -d)"; trap 'rm -rf "$ERR" "$TMP"' EXIT
TAGS_KV="Key=$TAG_KEY,Value=$TAG_VALUE"
ACCT="$(ACCOUNT_ID 2> "$ERR")" || die_unauthorized "$ERR"

# 1. Secreto con grupos vacios (formato que lee el relay)
if [ -z "${SECRET_ARN:-}" ]; then
  echo "Secreto $SECRET_NAME"
  aws secretsmanager create-secret --name "$SECRET_NAME" --secret-string '{"groups":[]}' \
    --tags "$TAGS_KV" --query ARN --output text > "$TMP/o" 2> "$ERR" || die_unauthorized "$ERR"
  save_state SECRET_ARN "$(cat "$TMP/o")"
fi

# 2. Rol de la Lambda: solo ese ARN + logs
if [ -z "${ROLE_ARN:-}" ]; then
  echo "Rol $ROLE_NAME"
  aws iam create-role --role-name "$ROLE_NAME" \
    --assume-role-policy-document "file://$DEPLOY_DIR/policies/lambda-trust.json" \
    --tags "$TAGS_KV" --query Role.Arn --output text > "$TMP/o" 2> "$ERR" || die_unauthorized "$ERR"
  save_state ROLE_ARN "$(cat "$TMP/o")"
  sed -e "s|__SECRET_ARN__|$SECRET_ARN|" -e "s|__REGION__|$REGION|" \
      -e "s|__ACCOUNT__|$ACCT|" -e "s|__LAMBDA_NAME__|$LAMBDA_NAME|" \
      "$DEPLOY_DIR/policies/lambda-policy.json" > "$TMP/policy.json"
  aws iam put-role-policy --role-name "$ROLE_NAME" --policy-name secret-and-logs \
    --policy-document "file://$TMP/policy.json" 2> "$ERR" || die_unauthorized "$ERR"
  sleep 10 # propagacion IAM
fi

# 3. Lambda
if [ -z "${LAMBDA_ARN:-}" ]; then
  echo "Lambda $LAMBDA_NAME"
  zip_lambda "$TMP/lambda.zip"
  aws lambda create-function --function-name "$LAMBDA_NAME" --runtime nodejs20.x \
    --handler index.handler --role "$ROLE_ARN" --timeout 10 --memory-size 128 \
    --environment "Variables={SECRET_ID=$SECRET_ARN}" \
    --zip-file "fileb://$TMP/lambda.zip" --tags "$TAG_KEY=$TAG_VALUE" \
    --query FunctionArn --output text > "$TMP/o" 2> "$ERR" || die_unauthorized "$ERR"
  save_state LAMBDA_ARN "$(cat "$TMP/o")"
fi

# 4. Cognito: solo admin crea usuarios, sin registro publico, MFA TOTP opcional
if [ -z "${POOL_ID:-}" ]; then
  echo "User pool $POOL_NAME"
  aws cognito-idp create-user-pool --pool-name "$POOL_NAME" \
    --admin-create-user-config AllowAdminCreateUserOnly=true \
    --username-attributes email --auto-verified-attributes email \
    --mfa-configuration OPTIONAL \
    --policies 'PasswordPolicy={MinimumLength=12,RequireUppercase=true,RequireLowercase=true,RequireNumbers=true,RequireSymbols=false,TemporaryPasswordValidityDays=7}' \
    --user-pool-tags "$TAG_KEY=$TAG_VALUE" \
    --query UserPool.Id --output text > "$TMP/o" 2> "$ERR" || die_unauthorized "$ERR"
  save_state POOL_ID "$(cat "$TMP/o")"
  aws cognito-idp set-user-pool-mfa-config --user-pool-id "$POOL_ID" --mfa-configuration OPTIONAL \
    --software-token-mfa-configuration Enabled=true > /dev/null 2> "$ERR" || die_unauthorized "$ERR"
fi
if [ -z "${CLIENT_ID:-}" ]; then
  aws cognito-idp create-user-pool-client --user-pool-id "$POOL_ID" --client-name "$POOL_NAME-web" \
    --no-generate-secret --explicit-auth-flows ALLOW_USER_PASSWORD_AUTH ALLOW_REFRESH_TOKEN_AUTH \
    --prevent-user-existence-errors ENABLED \
    --query UserPoolClient.ClientId --output text > "$TMP/o" 2> "$ERR" || die_unauthorized "$ERR"
  save_state CLIENT_ID "$(cat "$TMP/o")"
fi
if [ -z "${ADMIN_CREATED:-}" ]; then
  # Cognito envia la contrasena temporal por correo; no se imprime ni se guarda aqui.
  # Si no llega: --message-action RESEND con este mismo comando, o admin-reset-user-password.
  aws cognito-idp admin-create-user --user-pool-id "$POOL_ID" --username "$ADMIN_EMAIL" \
    --user-attributes Name=email,Value="$ADMIN_EMAIL" Name=email_verified,Value=true \
    --desired-delivery-mediums EMAIL > /dev/null 2> "$ERR" || die_unauthorized "$ERR"
  save_state ADMIN_CREATED 1
  echo "Usuario admin creado; Cognito envio la contrasena temporal por correo."
fi

# 5. HTTP API + JWT authorizer
if [ -z "${API_ID:-}" ]; then
  echo "HTTP API $API_NAME"
  aws apigatewayv2 create-api --name "$API_NAME" --protocol-type HTTP \
    --cors-configuration "AllowOrigins=https://$SUB_DOMAIN.$ROOT_DOMAIN,AllowMethods=GET,POST,OPTIONS,AllowHeaders=authorization,content-type" \
    --tags "$TAG_KEY=$TAG_VALUE" --query ApiId --output text > "$TMP/o" 2> "$ERR" || die_unauthorized "$ERR"
  save_state API_ID "$(cat "$TMP/o")"
  AUTH_ID="$(aws apigatewayv2 create-authorizer --api-id "$API_ID" --name cognito-jwt \
    --authorizer-type JWT --identity-source '$request.header.Authorization' \
    --jwt-configuration "Audience=$CLIENT_ID,Issuer=https://cognito-idp.$REGION.amazonaws.com/$POOL_ID" \
    --query AuthorizerId --output text 2> "$ERR")" || die_unauthorized "$ERR"
  INTEG_ID="$(aws apigatewayv2 create-integration --api-id "$API_ID" --integration-type AWS_PROXY \
    --integration-uri "$LAMBDA_ARN" --payload-format-version 2.0 \
    --query IntegrationId --output text 2> "$ERR")" || die_unauthorized "$ERR"
  for RK in 'GET /groups' 'POST /groups' 'POST /groups/{id}/deactivate' 'POST /groups/{id}/renew'; do
    aws apigatewayv2 create-route --api-id "$API_ID" --route-key "$RK" --target "integrations/$INTEG_ID" \
      --authorization-type JWT --authorizer-id "$AUTH_ID" > /dev/null 2> "$ERR" || die_unauthorized "$ERR"
  done
  aws apigatewayv2 create-stage --api-id "$API_ID" --stage-name '$default' --auto-deploy \
    --default-route-settings ThrottlingBurstLimit=10,ThrottlingRateLimit=5 \
    --tags "$TAG_KEY=$TAG_VALUE" > /dev/null 2> "$ERR" || die_unauthorized "$ERR"
  aws lambda add-permission --function-name "$LAMBDA_NAME" --statement-id apigw-invoke \
    --action lambda:InvokeFunction --principal apigateway.amazonaws.com \
    --source-arn "arn:aws:execute-api:$REGION:$ACCT:$API_ID/*/*/groups*" > /dev/null 2> "$ERR" || die_unauthorized "$ERR"
  save_state API_URL "https://$API_ID.execute-api.$REGION.amazonaws.com"
fi

# 6. Amplify (app + branch; el sitio se sube con deploy.sh)
if [ -z "${AMPLIFY_APP_ID:-}" ]; then
  echo "Amplify $AMPLIFY_APP_NAME ($AMPLIFY_REGION)"
  aws amplify create-app --region "$AMPLIFY_REGION" --name "$AMPLIFY_APP_NAME" \
    --tags "$TAG_KEY=$TAG_VALUE" --query app.appId --output text > "$TMP/o" 2> "$ERR" || die_unauthorized "$ERR"
  save_state AMPLIFY_APP_ID "$(cat "$TMP/o")"
  aws amplify create-branch --region "$AMPLIFY_REGION" --app-id "$AMPLIFY_APP_ID" --branch-name main \
    > /dev/null 2> "$ERR" || die_unauthorized "$ERR"
fi
if [ -z "${DOMAIN_ASSOCIATED:-}" ]; then
  # Si Amplify exige certificado/DNS que falta (ACM), detenerse y reportar.
  aws amplify create-domain-association --region "$AMPLIFY_REGION" --app-id "$AMPLIFY_APP_ID" \
    --domain-name "$ROOT_DOMAIN" --sub-domain-settings "prefix=$SUB_DOMAIN,branchName=main" \
    > /dev/null 2> "$ERR" || die_unauthorized "$ERR"
  save_state DOMAIN_ASSOCIATED 1
  echo "Dominio asociado. Revisar estado/registros DNS:"
  echo "  aws amplify get-domain-association --region $AMPLIFY_REGION --app-id \$AMPLIFY_APP_ID --domain-name $ROOT_DOMAIN"
fi
echo "Listo. Ejecuta deploy.sh para subir Lambda y sitio."
