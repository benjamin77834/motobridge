# Portal admin de grupos (Mono Bridge)

Crea, lista, desactiva y renueva (+7 días) grupos del relay. Los NIP se guardan con hash y sal en el secreto `monobridge/relay/groups`, que el relay lee.

- `lambda/`: `groups.mjs` (lógica pura, `node --test`) e `index.mjs` (handler HTTP API).
- `web/`: sitio estático (login Cognito, QR, lista). `config.json` lo genera `deploy.sh`. QR: `qrcode.js` (MIT, ver `LICENSE-qrcode.txt`); el texto es `servidor:puerto` y el NIP en dos líneas.
- `deploy/`: `provision.sh` (una vez), `deploy.sh` (Lambda y sitio), `teardown.sh`. Estado local en `deploy/.state.env` (no versionado). Región `us-east-1` (Amplify no existe en mx-central-1); el relay en mx-central-1 lee el secreto cruzando región.
- `deploy/policies/`: IAM de la Lambda, limitado al ARN del secreto.

Admin único: `benjamin@monkeyphone.net`. Cognito envía la contraseña temporal por correo y el portal pide definir una propia al primer acceso. Si no llega: repetir `admin-create-user --message-action RESEND` o `admin-reset-user-password`.
