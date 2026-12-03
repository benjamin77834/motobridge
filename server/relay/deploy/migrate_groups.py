#!/usr/bin/env python3
"""Migra el grupo de groups.conf (leido por SSH) al secreto de Secrets Manager.

Guarda solo sal + hash (vigencia 7 dias desde ahora, name 'migrado', max 6).
El codigo nunca se imprime ni se escribe en disco.
Entorno: SECRET_ARN, SECRET_REGION (def. us-east-1), SSH_HOST (ec2-user@ip), SSH_KEY_FILE.
"""
import hashlib, json, os, secrets, subprocess, sys, tempfile, time

TTL = 7 * 24 * 3600


def aws(*args):
    return subprocess.run(["aws", *args, "--region", os.environ.get("SECRET_REGION", "us-east-1")],
                          check=True, capture_output=True, text=True).stdout


def main():
    arn, host, key = os.environ["SECRET_ARN"], os.environ["SSH_HOST"], os.environ["SSH_KEY_FILE"]
    out = subprocess.run(["ssh", "-i", key, "-o", "IdentitiesOnly=yes", host,
                          "sudo cat /etc/monobridge-relay/groups.conf"],
                         check=True, capture_output=True, text=True).stdout
    codes = [l.strip() for l in out.splitlines() if l.strip() and not l.startswith("#")]
    if not codes:
        sys.exit("groups.conf vacio")
    state = json.loads(aws("secretsmanager", "get-secret-value", "--secret-id", arn,
                           "--query", "SecretString", "--output", "text"))
    groups = [g for g in state.get("groups", []) if g.get("name") != "migrado"]
    now = int(time.time())
    for code in codes:
        salt = secrets.token_hex(16)
        groups.append({"id": secrets.token_hex(8), "name": "migrado", "salt": salt,
                       "hash": hashlib.sha256((salt + code).encode()).hexdigest(),
                       "max": 6, "created": now, "expires": now + TTL, "active": True})
    with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
        json.dump({**state, "groups": groups}, f)
        f.flush()
        aws("secretsmanager", "put-secret-value", "--secret-id", arn, "--secret-string", "file://" + f.name)
    print(f"Migrados {len(codes)} grupo(s); vencen en 7 dias.")


if __name__ == "__main__":
    main()
