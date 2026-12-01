#!/usr/bin/env bash
# Creates key pair (if missing), security group, t4g.nano instance and Elastic IP.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
ERR="$(mktemp)"; trap 'rm -f "$ERR"' EXIT
tags_spec() { echo "ResourceType=$1,Tags=[{Key=$TAG_KEY,Value=$TAG_VALUE},{Key=Name,Value=monobridge-relay}]"; }

[ -f "$SSH_KEY_FILE" ] || { echo "No existe SSH_KEY_FILE=$SSH_KEY_FILE" >&2; exit 1; }
chmod 400 "$SSH_KEY_FILE"

# key pair
existing=$(aws ec2 describe-key-pairs --key-names "$KEY_NAME" --query 'KeyPairs[0].KeyName' --output text 2>/dev/null || true)
if [ "$existing" != "$KEY_NAME" ]; then
  PUB="$(mktemp)"
  ssh-keygen -y -f "$SSH_KEY_FILE" > "$PUB"
  aws ec2 import-key-pair --key-name "$KEY_NAME" --public-key-material "fileb://$PUB" \
    --tag-specifications "$(tags_spec key-pair)" >/dev/null 2>"$ERR" || die_unauthorized "$ERR"
  rm -f "$PUB"
  save_state KEY_IMPORTED yes
fi
save_state KEY_NAME "$KEY_NAME"

# security group: UDP relay port open to the world, SSH only from the operator's IP
MYIP="$(curl -s https://checkip.amazonaws.com | tr -d '[:space:]')"
[ -n "$MYIP" ] || { echo "No pude obtener la IP pública" >&2; exit 1; }
SG_ID=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$SG_NAME" "Name=vpc-id,Values=$VPC_ID" \
  --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || true)
if [ -z "$SG_ID" ] || [ "$SG_ID" = "None" ]; then
  SG_ID=$(aws ec2 create-security-group --group-name "$SG_NAME" --description "Mono Bridge relay" \
    --vpc-id "$VPC_ID" --tag-specifications "$(tags_spec security-group)" --query GroupId --output text 2>"$ERR") || die_unauthorized "$ERR"
  aws ec2 authorize-security-group-ingress --group-id "$SG_ID" \
    --ip-permissions "IpProtocol=udp,FromPort=$RELAY_PORT,ToPort=$RELAY_PORT,IpRanges=[{CidrIp=0.0.0.0/0,Description=relay}]" \
                     "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=$MYIP/32,Description=ssh-operador}]" >/dev/null 2>"$ERR" || die_unauthorized "$ERR"
fi
save_state SG_ID "$SG_ID"

AMI=$(aws ssm get-parameter --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64 \
  --query Parameter.Value --output text)

IID=$(aws ec2 run-instances --image-id "$AMI" --instance-type t4g.nano --key-name "$KEY_NAME" \
  --subnet-id "$SUBNET_ID" --security-group-ids "$SG_ID" --associate-public-ip-address \
  --metadata-options HttpTokens=required,HttpEndpoint=enabled \
  --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=8,VolumeType=gp3,Encrypted=true,DeleteOnTermination=true}' \
  --tag-specifications "$(tags_spec instance)" "$(tags_spec volume)" \
  --query 'Instances[0].InstanceId' --output text 2>"$ERR") || die_unauthorized "$ERR"
save_state INSTANCE_ID "$IID"
aws ec2 wait instance-running --instance-ids "$IID"

ALLOC=$(aws ec2 allocate-address --domain vpc --tag-specifications "$(tags_spec elastic-ip)" \
  --query AllocationId --output text 2>"$ERR") || die_unauthorized "$ERR"
save_state ALLOC_ID "$ALLOC"
aws ec2 associate-address --instance-id "$IID" --allocation-id "$ALLOC" >/dev/null 2>"$ERR" || die_unauthorized "$ERR"
EIP=$(aws ec2 describe-addresses --allocation-ids "$ALLOC" --query 'Addresses[0].PublicIp' --output text)
save_state PUBLIC_IP "$EIP"
save_state RELAY_PORT "$RELAY_PORT"
echo "Listo. Instancia=$IID SG=$SG_ID EIP alloc=$ALLOC (IP en $STATE_FILE)"
