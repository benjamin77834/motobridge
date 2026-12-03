# Shared settings. Sourced by the other scripts. Mismo estilo que server/relay/deploy/common.sh.
export AWS_PAGER=""
REGION="${REGION:-us-east-1}"            # secreto, Lambda, API y Cognito (Amplify no existe en mx-central-1; el relay lee cruzando region)
AMPLIFY_REGION="${AMPLIFY_REGION:-us-east-1}" # Amplify Hosting; cambiar si hay soporte en mx-central-1
export AWS_DEFAULT_REGION="$REGION"
TAG_KEY="Project"
TAG_VALUE="monobridge-prueba"
SECRET_NAME="monobridge/relay/groups"
LAMBDA_NAME="monobridge-admin-groups"
ROLE_NAME="monobridge-admin-lambda"
API_NAME="monobridge-admin-api"
POOL_NAME="monobridge-admin"
AMPLIFY_APP_NAME="monobridge-admin"
ADMIN_EMAIL="benjamin@monkeyphone.net"
ROOT_DOMAIN="monkeyfon.com"
SUB_DOMAIN="admin"
RELAY_SERVER="monogateway.monkeyfon.com:47800"
DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$DEPLOY_DIR/.." && pwd)"
STATE_FILE="$DEPLOY_DIR/.state.env"
[ -f "$STATE_FILE" ] && . "$STATE_FILE"
die_unauthorized() {
  # Usage: cmd 2> err || die_unauthorized err
  if grep -q "UnauthorizedOperation\|AccessDenied" "$1"; then
    echo "PERMISO FALTANTE: $(cat "$1")" >&2
  else
    cat "$1" >&2
  fi
  exit 1
}
save_state() { # key value
  touch "$STATE_FILE"
  grep -v "^$1=" "$STATE_FILE" > "$STATE_FILE.tmp" || true
  echo "$1=$2" >> "$STATE_FILE.tmp"
  mv "$STATE_FILE.tmp" "$STATE_FILE"
  export "$1=$2"
}
ACCOUNT_ID() { aws sts get-caller-identity --query Account --output text; }
zip_lambda() { # out.zip
  (cd "$ROOT_DIR/lambda" && zip -q -j "$1" index.mjs groups.mjs package.json)
}
