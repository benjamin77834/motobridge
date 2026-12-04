# Mono Bridge relay

Servidor UDP de reenvío (Python 3.9+, solo stdlib). Protocolo y operación: [docs/INTERNET_RELAY.md](../../docs/INTERNET_RELAY.md).

- `relay.py`: servidor. Variables: `RELAY_PORT` (47800), `RELAY_GROUPS_FILE` (`/etc/monobridge-relay/groups.conf`), `RELAY_SECRET_ID` + `AWS_DEFAULT_REGION` (si existe `RELAY_SECRET_ID`, los grupos se leen de Secrets Manager cada 60 s con el aws cli y el archivo se ignora).
- `groups.conf.example`: formato del archivo de códigos (el real vive solo en el servidor).
- `test_relay.py`: `python3 -m unittest -v test_relay test_echo_bot`
- `testclient.py`, `e2e_test.py`: cliente de prueba y prueba extremo a extremo (`RELAY_HOST`, `RELAY_PORT`, `RELAY_GROUP`; sin ellas levanta un servidor local).
- `deploy/`: scripts de AWS (`provision.sh`, `deploy.sh`, `teardown.sh`), `migrate_groups.py` (pasa un código de `groups.conf` al secreto) y la unidad systemd.

Sin cifrado: el relay ve el audio en claro.
- `echo_bot.py`: participante "Reviewer Echo" (repite lo que oye, para el revisor de App Store); pruebas en `test_echo_bot.py`. Variables: `ECHO_GROUP_CODE`, `ECHO_RELAY_HOST` (127.0.0.1), `ECHO_RELAY_PORT` (47800). Ver docs/INTERNET_RELAY.md.
