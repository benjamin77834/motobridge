# Mono Bridge relay

Servidor UDP de reenvío (Python 3.9+, solo stdlib). Protocolo y operación: [docs/INTERNET_RELAY.md](../../docs/INTERNET_RELAY.md).

- `relay.py`: servidor. Variables: `RELAY_PORT` (47800), `RELAY_GROUPS_FILE` (`/etc/monobridge-relay/groups.conf`).
- `groups.conf.example`: formato del archivo de códigos (el real vive solo en el servidor).
- `test_relay.py`: `python3 -m unittest -v test_relay`
- `testclient.py`, `e2e_test.py`: cliente de prueba y prueba extremo a extremo (`RELAY_HOST`, `RELAY_PORT`, `RELAY_GROUP`; sin ellas levanta un servidor local).
- `deploy/`: scripts de AWS (`provision.sh`, `deploy.sh`, `teardown.sh`) y la unidad systemd.

Sin cifrado: el relay ve el audio en claro.
