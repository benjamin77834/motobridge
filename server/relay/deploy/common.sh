# Shared settings. Sourced by the other scripts.
export AWS_DEFAULT_REGION="mx-central-1"
export AWS_PAGER=""
REGION="mx-central-1"
TAG_KEY="Project"
TAG_VALUE="monobridge-prueba"
VPC_ID="vpc-0a2a378ba97af9f47"
SUBNET_ID="subnet-012465ba420b1eee3"
SG_NAME="monobridge-relay-sg"
KEY_NAME="monkey2"
RELAY_PORT="${RELAY_PORT:-47800}"
SSH_KEY_FILE="${SSH_KEY_FILE:-$HOME/Documents/llaves/monkey2.pem}"
DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_FILE="$DEPLOY_DIR/.state.env"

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
}
