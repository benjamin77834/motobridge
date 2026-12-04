# Mono Bridge por internet (relay UDP)

Prueba pequeña para 2 a 6 personas lejos una de otra. Un servidor de reenvío en AWS (mx-central-1) recibe los paquetes de cada rider y los reenvía a los demás del mismo grupo. Código en `server/relay/`.

## Arquitectura
- Instancia EC2 `t4g.nano` (Amazon Linux 2023 arm64) con Elastic IP, encendida siempre.
- Servicio systemd `monobridge-relay` (Python 3 stdlib, usuario `relay` sin shell, `Restart=always`).
- Security group: solo UDP 47800 abierto a internet y SSH (22/tcp) a una sola IP /32 (la del operador al aprovisionar).
- Los grupos válidos viven en AWS Secrets Manager (us-east-1), solo como sal + hash SHA-256, con vigencia de 7 días, tope de 6 miembros y activo/inactivo. Se administran desde el portal ([ADMIN_PORTAL.md](ADMIN_PORTAL.md)). El relay los lee cada 60 s con el rol de instancia `monobridge-relay-instance` (solo `GetSecretValue` sobre ese secreto). Si falla la lectura conserva la última lista válida; con lista vacía rechaza todo. Tras 5 rechazos de una IP en 10 min se ignora esa IP 15 min.
- `/etc/monobridge-relay/groups.conf` ya no se usa en el servicio (queda como respaldo del grupo migrado; borrarlo cuando ya no haga falta).
- Todo lleva el tag `Project=monobridge-prueba`.

## Protocolo cliente ↔ relay
UDP, big-endian. Cabecera de 4 bytes como PROTOCOL.md §4: `0x4D`, `0x01`, `type`, `0x00`.

| type | nombre | dirección | payload |
|---|---|---|---|
| 0x20 | REGISTER | C→S | `u8 len + grupo`, `u8 len + uid`, `u8 len + nombre` (UTF-8, cada len ≤ 64) |
| 0x21 | REGISTER_OK | S→C | `u8 miembros` |
| 0x22 | REJECT | S→C | `u8 motivo`: 1 grupo no válido, 2 mal formado, 3 grupo lleno, 4 límite de tasa, 5 no registrado |
| 0x23 | PING | C→S | `u64 t_ms` (se devuelve igual). Es también el keepalive |
| 0x24 | PONG | S→C | `u64 t_ms` + `u8 n` + n×(`u8 len + nombre`) = roster sin el receptor |
| 0x25 | ROSTER | S→grupo | `u8 n` + n×(`u8 len + nombre`), cuando alguien entra o sale |
| 0x26 | BYE | C→S | vacío |
| 0x02 | RELAY | C↔S | `u32 originId`, `u32 packetId`, `data` (los bytes de `AudioTransport.sendAudio`). Se reenvía sin cambios a los demás miembros, no al emisor |

Reglas del servidor: RELAY de 12 a 1200 bytes; 100 paquetes/s por miembro (ráfaga 200); REGISTER máx. 10/min por IP; REJECT máx. 20/min por IP (no amplifica); 6 miembros por grupo, 64 en total; un miembro sin tráfico 30 s se elimina; el cliente manda PING cada 5 s. Un paquete de una dirección no registrada recibe REJECT 5. Los logs solo guardan los 4 primeros caracteres del SHA-256 del código.

## Regla R (sin voz duplicada)
Si otro rider llega por red local e internet a la vez, se oye solo el camino local. El receptor marca un origen como activo local si su última presencia local tiene ≤ 3 s; los paquetes de internet de ese origen se descartan. Si el local se cae, hay un hueco de hasta 3 s antes de que el audio pase por internet.

## Cerca / Internet por rider (cambio automático)
Con "Conectar por internet" activo, el audio solo sale por internet si hay al menos un rider del grupo de internet que no se alcanza por el camino local (Multipeer, UDP local o malla). Si todos están cerca, sale cero audio por internet. El interruptor sigue siendo la llave general.
- **Quién es miembro**: un origen es miembro si de él llegó algún paquete por el relay (presencia o audio, el `originId` va en la cabecera RELAY) en los últimos 10 s. La presencia sale cada 1 s por la red local y cada 2 s por internet siempre (≈ 100 bytes cada 2 s; cada 8 s en "escucha profunda", tras 5 min sin voz de nadie, con caducidad de miembros de 30 s mientras dure); es lo que da a conocer a los miembros. Además, si el roster del relay (PONG/ROSTER) trae más riders que miembros identificados, se asume que hay alguien lejos y el audio sale (mejor un duplicado que un hueco).
- **Quién está cerca**: presencia local con `ID=<8 hex>` (formato `PV=2` existente, sin cambios) que llega por Multipeer, UDP local, malla o puente. El `ID=` de la presencia local y el `originId` del relay son el mismo número.
- **Histéresis por origen**: pasa a Internet tras 1,5 s sin presencia ni audio local (el audio recibido por la red local con `originId` conocido, con malla activa, también refresca la cercanía); vuelve a Local tras 10 s de señal local continua (un hueco de más de 1,5 s reinicia la cuenta). Un origen no visto localmente está en Internet.
- **Qué sale por internet**: presencia siempre; voz, texto y acuses solo si el emisor decide que hay alguien lejos. Registro y keepalive (PING cada 5 s) siguen activos, así el cambio es inmediato.
- **Receptor**: sin cambios. Descarta por origen el audio de internet si hay presencia local ≤ 3 s, y aplica el dedupe `originId+packetId` de la malla. Si el emisor es una versión anterior (envía siempre en paralelo), su audio duplicado se sigue descartando; si el receptor es anterior, recibe lo mismo que antes cuando hay alguien lejos y por el camino local cuando están cerca.
- **Compatibilidad**: no cambia ningún formato de paquete ni el servidor. Las versiones que envían en paralelo siguen contando como miembros porque su presencia llega por el relay.
- **Datos**: Ajustes muestra los bytes enviados/recibidos por internet en la sesión (datagramas más 28 bytes de cabeceras IP/UDP; se reinicia al iniciar el bridge). El radar muestra "Cerca" o "Internet" por rider cuando internet está activo.
- **Límites**: la voz de un rider que se acaba de alejar tarda hasta 1,5 s en salir por internet; al reencontrarse, se sigue enviando por internet hasta 10 s más. Un rider que solo se oye por internet y cuya presencia no llega no tiene etiqueta.
- **Código**: `InternetPathSelector.swift` (lógica pura con pruebas `InternetPathSelectorTests`), integración en `NetworkBridgeController.sendInternet`. Prueba contra el relay real: `InternetPathE2ETests` (solo con `TEST_RUNNER_RELAY_HOST/PORT/GROUP`).
## Operación
Los comandos usan la región `mx-central-1`. Los IDs están en `server/relay/deploy/.state.env` (no versionado).

- **Desplegar de cero:** `server/relay/deploy/provision.sh` y luego `server/relay/deploy/deploy.sh`.
- **Actualizar el código del relay:** `deploy.sh` otra vez (no cambia el código de grupo existente).
- **Ver logs:** `ssh -i <llave> ec2-user@<IP> 'sudo journalctl -u monobridge-relay -f'`
- **Estado:** `ssh ... 'systemctl is-active monobridge-relay'`
- **Reiniciar servicio:** `ssh ... 'sudo systemctl restart monobridge-relay'`
- **Reiniciar la instancia:** `aws ec2 reboot-instances --region mx-central-1 --instance-ids <id>`. El servicio arranca solo.
- **Crear, renovar o desactivar grupos:** desde el portal (docs/ADMIN_PORTAL.md). Los cambios llegan al relay en ≤ 60 s y expulsan a los miembros de grupos vencidos o desactivados.
- **Migrar un código viejo de `groups.conf` al secreto:** `server/relay/deploy/migrate_groups.py` (guarda solo hash, vigencia 7 días, no imprime el código).
- **Apagar:** `aws ec2 stop-instances --region mx-central-1 --instance-ids <id>`. Con la instancia detenida el Elastic IP sigue cobrando (IPv4 pública) y el disco también. Para volver: `start-instances`; la IP se conserva.

### Borrar todo
`server/relay/deploy/teardown.sh` (pide escribir `BORRAR`). Equivalente paso a paso:
```
aws ec2 terminate-instances --region mx-central-1 --instance-ids <instancia>
aws ec2 wait instance-terminated --region mx-central-1 --instance-ids <instancia>
aws ec2 disassociate-address --region mx-central-1 --association-id <assoc>   # si sigue asociada
aws ec2 release-address --region mx-central-1 --allocation-id <eipalloc>
aws ec2 delete-security-group --region mx-central-1 --group-id <sg>
aws ec2 delete-key-pair --region mx-central-1 --key-name monkey2             # solo si lo importó provision.sh
```
El archivo `.pem` local no se toca.

## Costo estimado
Aproximadamente 8 USD al mes (más el portal, ver ADMIN_PORTAL.md): instancia ~3.0, IPv4 pública ~3.7, disco EBS ~0.7. El tráfico de una prueba de 2 personas es despreciable.

## Límites
- **Sin cifrado de extremo a extremo.** El relay ve el audio en claro y el tráfico viaja sin cifrar. El spec `audio-encryption` lo cubre después.
- El código de grupo es la única autenticación y viaja en claro en el REGISTER.
- La app Mac se describe en su sección.
- Sin puente: lo que llega por internet no se reenvía a la red local ni al revés.
## App iOS
- **Ajustes** (pantalla principal del bridge): "Conectar por internet" (apagado por defecto), "Servidor (host:puerto)" y "Código de grupo". Se guardan en UserDefaults (`internetEnabled`, `internetServer`, `internetGroupCode`). Los cambios de texto se aplican 1 s después de dejar de escribir, para no registrar con un código a medias.
- **Estado**: punto verde/amarillo/rojo y texto ("Internet: Conectado · 48 ms · 1 rider", "Conectando…", "Código no válido", "Sin conexión"). La latencia es el RTT del PING/PONG suavizado; es aproximada.
- **Paralelo**: el transporte Internet no es un `TransportMode` elegible y no reenvía nada entre ambos caminos. Desde el cambio "Cerca / Internet" (ver arriba) ya no envía todo en paralelo: solo la presencia siempre y el resto cuando hay alguien lejos.
- **Reconexión**: `NWPathMonitor` detecta el cambio WiFi↔datos, abre otro socket y se registra de inmediato (el relay mueve al miembro por su uid). Sin respuesta en 15 s también reconstruye. Un código inválido (REJECT 1) detiene los reintentos; grupo lleno o límite de tasa reintenta con espera de 5 a 30 s.
- **Decisión de deduplicación (regla R, "la malla local gana por origen")**: cada presencia local marca su `originId` como activo local durante 3 s. El audio que llega por internet con ese `originId` se descarta (contador `internetDuplicatesDropped`). No se usa `packetId` entre caminos porque el formato local sin malla no lo lleva y cambiarlo rompería Android y versiones viejas; tampoco se prefiere internet porque suma latencia y gasta datos. Costo aceptado: si el camino local se cae, hay un hueco de hasta 3 s antes de que suene el de internet. Con la malla encendida, el audio de internet pasa además por el dedupe `originId+packetId` existente.
- **Límites**: sin cifrado de extremo a extremo (el relay ve el audio en claro; el spec `audio-encryption` lo cubre después). Mac queda para después. Un rider local con B e internet con C no hace de puente entre B y C. Probado solo con pruebas unitarias y compilación; no con dos iPhones reales.
## App Android
Mismo protocolo y misma regla R que iOS. Código en `android/app/src/main/java/com/motobridge/android/net/`: `InternetRelayPacket.kt` (códec, `InternetEndpoint`), `InternetTransport.kt` (UDP con `DatagramSocket`) e `InternetNetworkWatcher.kt` (`ConnectivityManager.NetworkCallback`, reconecta al pasar de WiFi a datos).
- **Configuración** (pantalla de configuración): "Conectar por internet" (apagado por defecto), "Servidor (host:puerto)" y "Código de grupo", guardados en SharedPreferences (`internetEnabled`, `internetServer`, `internetGroupCode`). Los cambios de texto se aplican 1 s después de dejar de escribir. El estado ("Internet: Conectado · 48 ms · 1 rider") aparece en la pantalla principal y en la configuración.
- **Con la pantalla apagada** corre dentro del `BridgeService` en primer plano existente (WakeLock y WifiLock).
- **Permisos**: `INTERNET` y `ACCESS_NETWORK_STATE`.
- **Pruebas**: `InternetRelayTest` (mismos vectores que `InternetRelayTests.swift`) y `InternetRelayE2ETest`, que solo corre con `RELAY_HOST`, `RELAY_PORT` y `RELAY_GROUP` en el entorno.
- Sin cifrado, igual que iOS.

## App Mac (Mono Bridge Relay)
Mismo protocolo, misma selección Cerca/Internet y misma regla R que iOS. Código en `MonoBridgeRelay/RelaySession.swift` (integración) y `RelayApp.swift` (tarjeta "Conectar por internet").
- **Código compartido, no copiado**: el target Mac compila directamente los archivos de iOS `InternetRelayPacket`, `InternetEndpoint`, `InternetPathSelector`, `InternetTransport`, `AudioTransport` y `Logger` (ver `project.yml`). Único cambio en iOS: `InternetTransport` tiene una init con `uid` y `localName` explícitos; la init anterior sigue existiendo bajo `#if os(iOS)` y hace exactamente lo mismo que antes. La Mac pasa su UID y su nombre (`relayName`).
- **Ajustes** (en la ventana principal): "Conectar por internet" (apagado por defecto), "Servidor (host:puerto)" y "Código de grupo" (campo oculto), guardados en UserDefaults (`relayInternetEnabled`, `relayInternetServer`, `relayInternetGroupCode`). Los cambios de texto se aplican 1 s después de dejar de escribir. Muestra estado, latencia, riders, datos enviados/recibidos de la sesión (se reinician al activar el nodo) y duplicados descartados.
- **Cerca / Internet**: etiqueta por rider en la lista y en el radar (cada 1 s se evalúa; las etiquetas se refrescan con la presencia). Un rider que solo llega por internet se dibuja en el anillo lejano con "por internet".
- **Qué sale por internet**: presencia siempre (cada 2 s); alarma, mensajes (grupo y a persona), pickup ("Llamar" a un rider de internet) y audio en vivo solo si algún miembro no está cerca (`shouldSendInternet`). Con internet activo la presencia local pasa a 1 s y también sale por Multipeer, para que los iPhones vean a la Mac como cercana. Con internet apagado todo queda como antes.
- **Qué entra**: lo de internet pasa por la regla R (se descarta si ese origen se oyó en local en ≤ 3 s), por el dedupe de malla si trae cabecera y luego por el mismo manejo de presencia, alarma, texto y pickup que lo local. El audio en vivo de internet solo se reproduce si el audio de la Mac está encendido (experimental, apagado por defecto).
- **Decisión sobre el puente**: la Mac NO reenvía entre la red local e internet (ni audio ni avisos). Motivo: un iPhone con internet recibiría el mismo paquete por la Mac (local) y por su propio relay, sin `originId`/`packetId` en el formato local sin malla para deduplicar; además la presencia reenviada marcaría como "cerca" a un rider lejano y apagaría el envío por internet de los demás (rompe la histéresis). Bucles y duplicados quedan evitados porque cada camino termina en la Mac. La Mac sigue repitiendo entre Multipeer y Universal como antes. Si más adelante se quiere, un puente solo de avisos (alarma/texto) necesitaría `packetId` en el formato local; queda fuera.
- **Red**: reconexión al cambiar de red con `NWPathMonitor` (del transporte compartido). Entitlements: `network.client` y `network.server` (ya presentes).
- **Pruebas**: target `MonoBridgeRelayTests` (scheme `MonoBridgeRelayTests`) reutiliza `InternetRelayTests.swift` de iOS (códec, selección de camino, E2E con `TEST_RUNNER_RELAY_*`) y añade `MacInternetTransportTests`. No se probó con teléfonos reales.

## Reviewer Echo (demo para App Store)
Un revisor de Apple tiene un solo iPhone y no puede probar el audio entre dos personas. El relay tiene un participante extra, "Reviewer Echo", que repite lo que oye.
- **Qué hace**: se registra en un grupo de demo con el nombre `Reviewer Echo`. Cuando un miembro deja de hablar 0.8 s, reenvía lo que dijo (hasta 10 s; si habla más, repite los primeros 10 s) con su propia identidad, con el mismo ritmo y 0.3 s después. Solo repite voz de grupo; ignora presencia, texto, susurros y alarmas. Ocupa 1 de los 6 lugares del grupo.
- **Códecs**: no decodifica. Los frames PCM, ADPCM y Opus salen byte a byte. Solo cambia lo que identifica al emisor: `originId` y `packetId` de la cabecera RELAY y, si el emisor usaba malla (cabecera de 9 bytes antes del canal `V`), también el `originId`/`packetId` de la malla. Sin eso la app del hablante descartaría el eco como duplicado de su propio paquete (`MeshRelay.processIncoming`). Detecta si hay cabecera de malla por el magic `0x56` del canal en el byte 9 con TTL 1 a 6; si no, en el byte 0. Sin cambios en el protocolo ni en las apps.
- **Código**: `server/relay/echo_bot.py` (pruebas en `test_echo_bot.py`, incluida una prueba contra `RelayState`). Servicio systemd `monobridge-echo` (`deploy/monobridge-echo.service`), habla con el relay por `127.0.0.1:47800`. El código de grupo vive solo en `/etc/monobridge-relay/echo.env` (`ECHO_GROUP_CODE=...`, root:relay 640).
- **Código de grupo de demo**: es una entrada normal del secreto, creada con `server/relay/deploy/create_demo_group.py [--days 180]` (mínimo 90, nombre "Reviewer Demo", máx. 6). El relay solo compara `expires` con la hora, por eso no se tocó el relay ni la regla de 7 días de los códigos normales (la aplica el portal). **No renovar este grupo desde el portal**: "Renovar" lo deja en +7 días desde ese momento. Para extenderlo, volver a ejecutar el script (genera un código nuevo y reemplaza el anterior; hay que actualizar `echo.env` y la nota de revisión).
- **Demo vigente**: grupo "Reviewer Demo" creado el 2026-12-04 con vigencia de 180 días, **vence el 2027-06-02**. El código no se guarda en el repo (solo en `echo.env` del servidor y en la nota de revisión de App Store). Para extender: volver a ejecutar `create_demo_group.py` antes de esa fecha, actualizar `echo.env` y reiniciar el bot.
- **Reiniciar**: `ssh -i ~/Documents/llaves/monkey2.pem ec2-user@78.14.184.48 'sudo systemctl restart monobridge-echo'` (SSH solo desde la IP permitida en el security group). Estado: `systemctl is-active monobridge-echo`.
- **Instalar**: crear el grupo (`--env-file`), copiar el archivo a `/etc/monobridge-relay/echo.env` en el servidor y ejecutar `server/relay/deploy/deploy_echo.sh`. Ver estado: `systemctl is-active monobridge-echo`; logs: `journalctl -u monobridge-echo`.
- **Límites**: sin cifrado, igual que el relay. Si el relay se reinicia, el bot se vuelve a registrar solo (cada 7 s como máximo por el límite de 10 REGISTER/min).
