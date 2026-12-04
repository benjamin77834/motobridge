#!/usr/bin/env python3
"""Crea el grupo de demo para el revisor de App Store en el secreto de Secrets Manager.
Es una entrada normal del secreto (sal + hash, activo, max 6); solo cambia `expires`
(por defecto 180 dias, minimo 90) y el nombre "Reviewer Demo". El relay solo compara
`expires` con la hora actual, asi que no hace falta cambiar el relay ni la regla de
7 dias de los codigos normales (que aplica el portal al crear/renovar).
Imprime el codigo UNA vez en stdout; con --env-file lo escribe tambien como
ECHO_GROUP_CODE=... (modo 600) para copiarlo al servidor. Reemplaza el grupo
"Reviewer Demo" anterior si existe.
Entorno: SECRET_ARN (o RELAY_SECRET_ID), SECRET_REGION (def. us-east-1).
Uso: create_demo_group.py [--days 180] [--env-file ruta]
"""
import argparse, hashlib, json, os, secrets, subprocess, sys, tempfile, time
NAME = "Reviewer Demo"
ALPHABET = "23456789ABCDEFGHJKMNPQRSTUVWXYZ"  # sin 0/O/1/I/L, como el portal
MIN_DAYS = 90
def aws(*args):
    return subprocess.run(["aws", *args, "--region", os.environ.get("SECRET_REGION", "us-east-1")],
                          check=True, capture_output=True, text=True).stdout
def new_entry(code, days, now):
    salt = secrets.token_hex(16)
    return {"id": secrets.token_hex(8), "name": NAME, "salt": salt,
            "hash": hashlib.sha256((salt + code).encode()).hexdigest(),
            "max": 6, "created": now, "expires": now + days * 86400, "active": True}
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=int, default=180)
    ap.add_argument("--env-file")
    a = ap.parse_args()
    if a.days < MIN_DAYS:
        sys.exit("--days debe ser >= %d" % MIN_DAYS)
    secret = os.environ.get("SECRET_ARN") or os.environ["RELAY_SECRET_ID"]
    code = "".join(secrets.choice(ALPHABET) for _ in range(16))
    state = json.loads(aws("secretsmanager", "get-secret-value", "--secret-id", secret,
                           "--query", "SecretString", "--output", "text"))
    groups = [g for g in state.get("groups", []) if g.get("name") != NAME]
    groups.append(new_entry(code, a.days, int(time.time())))
    with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
        json.dump({**state, "groups": groups}, f)
        f.flush()
        aws("secretsmanager", "put-secret-value", "--secret-id", secret, "--secret-string", "file://" + f.name)
    if a.env_file:
        fd = os.open(a.env_file, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write("ECHO_GROUP_CODE=%s\n" % code)
    print(code)
    print("Vence en %d dias. No lo renueves desde el portal (renovar deja +7 dias)." % a.days, file=sys.stderr)
if __name__ == "__main__":
    main()
