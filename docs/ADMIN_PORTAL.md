# Portal de administración de grupos
Sitio `https://admin.monkeyfon.com` para crear y administrar los NIP de grupo del relay. Código en `admin-portal/`.
## Arquitectura (us-east-1, tag `Project=monobridge-prueba`)
- Amplify Hosting (sitio estático, despliegue manual) con dominio `admin.monkeyfon.com` y certificado administrado por Amplify. Los registros DNS (validación del certificado y CNAME de `admin`) están en Route 53, zona `monkeyfon.com`.
- Cognito: user pool `monobridge-admin`, solo el administrador crea usuarios (sin registro público), contraseña mínima de 12 caracteres, MFA TOTP opcional.
- API Gateway HTTP API con authorizer JWT de Cognito, que invoca la Lambda `monobridge-admin-groups` (Node 20).
- Secrets Manager `monobridge/relay/groups`: lista de grupos como sal + hash SHA-256. El NIP en claro solo se muestra una vez, al crear el grupo. La Lambda y el relay tienen permisos solo sobre ese secreto.
- El relay (EC2 en mx-central-1) lee el secreto cada 60 s con el rol de instancia `monobridge-relay-instance`.
## Entrar
El administrador único es `benjamin@monkeyphone.net` (usuario = correo).
1. Cognito envía una contraseña temporal a ese correo (válida 7 días).
2. En el portal, entrar con correo y contraseña temporal. El portal pide definir una contraseña propia (≥ 12 caracteres, mayúscula, minúscula y número).
3. Opcional: activar MFA TOTP en el user pool.
- **Si el correo no llega:** `aws cognito-idp admin-create-user --region us-east-1 --user-pool-id <pool> --username benjamin@monkeyphone.net --message-action RESEND`
- **Olvidó la contraseña:** `aws cognito-idp admin-reset-user-password --region us-east-1 --user-pool-id <pool> --username benjamin@monkeyphone.net`
## Uso
- **Crear:** nombre del grupo, vigencia 7 días, máximo 6 miembros. El NIP (10 caracteres sin 0/O/1/I/L) y su QR aparecen una sola vez; copiarlo en ese momento.
- **Renovar:** +7 días desde ahora (también reactiva un grupo desactivado).
- **Desactivar:** el relay expulsa a los miembros en ≤ 60 s.
- **Hash:** `sha256(sal + NIP)` en hex. Con el hash no se puede recuperar el NIP. Si se pierde, crear otro grupo.
- **QR:** contiene dos líneas: `monogateway.monkeyfon.com:47800` y el NIP. **Pendiente:** escanearlo desde las apps (hoy se escribe a mano).
## Operación
Los IDs están en `admin-portal/deploy/.state.env` (no versionado).
- Aprovisionar: `admin-portal/deploy/provision.sh`; subir Lambda y sitio: `deploy.sh`; permiso del relay sobre el secreto: `relay-access.sh`.
- Migrar un código viejo del servidor: `server/relay/deploy/migrate_groups.py`.
## Costos (precios públicos de AWS; verificar en las páginas oficiales)
Con una prueba de pocas personas:
- Secrets Manager: 0.40 USD por secreto al mes + 0.05 USD por 10,000 llamadas. El relay lee 1 vez por minuto (~43,200 al mes, ~0.22 USD). Total ~0.6 USD al mes. https://aws.amazon.com/secrets-manager/pricing/
- Amplify Hosting: 0.15 USD por GB servido y 0.023 USD por GB almacenado; el sitio pesa unos KB. https://aws.amazon.com/amplify/pricing/
- API Gateway HTTP API: 1.00 USD por millón de solicitudes. Lambda: 0.20 USD por millón y capa gratuita mensual. Cognito: capa gratuita de 10,000 usuarios activos al mes. Uso del portal: centavos.
- Route 53: 0.50 USD por zona al mes (ya existente).
## Apagar o borrar
- Dejar de aceptar grupos: desactivarlos en el portal, o vaciar el secreto (`{"groups":[]}`): el relay rechaza todo.
- Borrar el portal: `admin-portal/deploy/teardown.sh` (pide `BORRAR`). Conserva el secreto; para borrarlo: `aws secretsmanager delete-secret --region us-east-1 --secret-id monobridge/relay/groups --recovery-window-in-days 7`. Si se borra el secreto, el relay rechaza todo.
- Quitar también el rol `monobridge-relay-instance` (desasociar de la instancia, borrar perfil y rol) y los dos CNAME en Route 53 (`admin` y `_...` de validación).
## Límites
Sin cifrado de extremo a extremo; el relay ve el audio. Un solo administrador. La Lambda escribe el secreto con lectura y escritura no atómicas (basta para un administrador).
