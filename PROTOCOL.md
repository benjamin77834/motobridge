# PROTOCOL.md — Protocolo de red neutral MotoBridge (modo Universal)

Este documento define el protocolo que usa el **modo Universal** del bridge, para que **iOS y Android interoperen**. La app iOS ya lo implementa en `LocalNetworkTransport.swift`. La futura app Android debe implementar exactamente lo mismo.

> El modo **Apple (Multipeer)** NO usa este protocolo (es propietario de Apple, solo iPhone↔iPhone/iPad). Este protocolo aplica solo al modo **Universal (Android)**.

---

## 1. Modelo de red

- Ambos dispositivos deben estar en la **misma red local** (WiFi de infraestructura o hotspot de uno de ellos).
- Descubrimiento por **Bonjour/mDNS**.
- Transporte de audio por **UDP** (baja latencia; se acepta pérdida ocasional de paquetes).
- Topología: **grupo (malla)** de hasta **6 personas** (5 peers + tú). Cada dispositivo envía su audio a **todos** los demás y **mezcla** los streams entrantes. También funciona 1 a 1 (piloto ↔ copiloto).
- Límite común iOS/Android: `maxPeers = 5` conexiones.

---

## 2. Descubrimiento (Bonjour / mDNS)

- **Tipo de servicio:** `_motobridge._udp`
- **Dominio:** `local.`
- **Nombre de instancia:** el nombre del rider, que debe ser único en el grupo. Es el nombre elegido por el usuario o, por defecto, `iPhone-XXXX` / `iPad-XXXX` / `Mac-XXXX` / `Android-XXXX`, con XXXX = 4 caracteres derivados del UID estable de la app (en Android, ANDROID_ID). Si se detecta otro peer con el mismo nombre, se añade el sufijo del UID. Spec: `.kiro/specs/unique-rider-name/`.
- **Compatibilidad:** las versiones anteriores siguen anunciando el nombre del dispositivo (p. ej. "iPhone"); con ellas los nombres pueden repetirse y la regla de §3 y los mensajes privados por nombre (§ hash FNV-1a) no distinguen entre dos nombres iguales. El formato en el cable no cambia. Actualizar todas las apps del grupo lo resuelve.

Cada dispositivo:
1. **Publica** un servicio `_motobridge._udp` con un puerto UDP donde escucha.
2. **Busca** servicios `_motobridge._udp` en la red.
3. Al encontrar un peer con **nombre distinto**, aplica la regla de conexión (§3).

### Android
- Usar **NsdManager** (Network Service Discovery) para publicar y descubrir `_motobridge._udp`.
- Resolver el servicio para obtener host + puerto del peer.

### iOS (referencia)
- `NWListener` con `NWListener.Service(name:type:)` publica el servicio.
- `NWBrowser` con `.bonjour(type:domain:)` descubre.

---

## 3. Regla de conexión (evitar doble conexión cruzada)

Para que solo un lado inicie la conexión y no se crucen:

- Comparar los **nombres de instancia** como cadenas.
- **El de nombre "menor" (orden lexicográfico) inicia** la conexión UDP hacia el otro.
- El de nombre "mayor" **espera** la conexión entrante.

Esto garantiza una única sesión 1:1 determinista.

---

## 4. Formato del datagrama de audio

Cada paquete UDP transporta un bloque de audio con esta cabecera de 4 bytes seguida del PCM:

```
Offset  Tamaño  Campo         Valor
0       1       magic         0x4D  ('M')
1       1       version       0x01
2       1       type          0x01  (audio PCM)
3       1       reserved      0x00
4..N    var     payload       byte de códec + datos de audio a 16 kHz (ver abajo)
```

- **magic**: siempre `0x4D`. Los paquetes que no empiecen con este byte se descartan.
- **version**: `0x01` en esta versión del protocolo.
- **type**: `0x01` = audio. (Reservado para futuros tipos: control, ping, etc.)
- **payload**: primer byte = códec (`0x00` PCM, `0x01` Opus, `0x02` ADPCM IMA); el resto son los datos de audio mono a **16 kHz** (PCM Int16 little-endian, Opus o ADPCM). El receptor decodifica según el byte de CADA paquete, así que cada emisor puede elegir un códec distinto. Un códec desconocido se descarta (nunca se trata como PCM).
- **Cabecera de malla (9 bytes, opcional):** si la malla está activa, el datagrama lleva antes del payload `originId`(4) + `packetId`(4) + `ttl`(1), big-endian. Un paquete que empieza con el magic de canal `0x56` no la lleva.
- **Tipos de canal (`VoiceChannel`, 0 a 7):** 0 grupo, 1 privado, 2 alarma, 3 texto, 4 subgrupo, 5 presencia, 6 ack, 7 pickup. Un tipo desconocido lo reproducen las apps viejas como audio crudo (clic): no crear tipos nuevos sin comprobarlo.
- **Servicio Bonjour:** `_motobridge._udp`.

### Tamaño de bloque recomendado
- Bloques de ~20–128 ms de audio (p. ej. 160–1024 muestras). Bloques pequeños = menor latencia.

### Decodificación
Un receptor válido:
1. Verifica `packet.length > 4`, `packet[0] == 0x4D`, `packet[2] == 0x01`.
2. Extrae `payload = packet[4..]`, lee el byte de códec y reproduce el audio a 16 kHz.

---

## 5. Parámetros de audio (obligatorios para interoperar)

| Parámetro | Valor |
|---|---|
| Codec | PCM lineal (`0x00`), Opus (`0x01`) o ADPCM IMA (`0x02`), indicado por el primer byte del payload |
| Profundidad | 16 bits con signo (Int16) |
| Endianness | Little-endian |
| Canales | 1 (mono) |
| Sample rate | 16000 Hz |

### Códec 0x02: ADPCM IMA (4 bits por muestra)
Implementación propia (sin códecs del sistema), idéntica en iOS, Android y Mac. Cada trama de 20 ms (320 muestras Int16) es autocontenida: lleva su predictor e índice iniciales, así que perder o reordenar tramas no afecta a las demás.
```
Offset  Tamaño  Campo
0       2       predictor inicial = muestra[0], Int16 little-endian (sin cuantizar)
2       1       índice inicial de paso, 0..88
3       1       reservado 0x00 (el decodificador lo ignora)
4..163  160     nibbles de muestra[1]..muestra[319] + 1 nibble de relleno 0; nibble bajo primero
```
- Trama de 164 B; con el byte de códec, 165 B (PCM: 641 B). Muestras de salida = `2 * (len(trama) - 4)`. El decodificador rechaza `len < 5`, `len > 2004` e índice > 88.
- Nibble: bit 3 = signo, bits 2..0 = magnitud. Tabla IMA estándar de 89 pasos y ajuste `[-1,-1,-1,-1,2,4,6,8]`, aritmética entera, predictor saturado a Int16 e índice a 0..88. Codificación por muestra: `step=T[i]; diff=s-p; sign=diff<0 ? 8 : 0; diff=|diff|; vp=step>>3; si diff>=step {c|=4; diff-=step; vp+=step}; step>>=1; si diff>=step {c|=2; diff-=step; vp+=step}; step>>=1; si diff>=step {c|=1; vp+=step}; p=clamp(p∓vp); i=clamp(i+IX[c&7])`.
- Índice inicial (solo lo calcula el codificador): `avg = (Σ|s[k]-s[k-1]|, k=1..n-1) / (n-1)` con división entera; índice = menor `i` con `T[i] >= avg` (88 si ninguno).
- Vectores de prueba (iguales en `CodecTests.swift` y `AdpcmCodecTest.kt`; generador `.agents/tasks/codec-adpcm/adpcm_ref.py`): `[0,100,-100,1000,-1000,32767,-32768,0]` → `000053008080f703`; 320 ceros → 164 bytes `00`; `s[k]=((k*997)%8001)-4000` (k=0..319) → 164 B que empiezan por `60f03a0012233224df10` y con sha256 `442f9607…0b2c`.
- **Compatibilidad:** las apps anteriores a este cambio no entienden `0x02`: iOS/Android lo reproducen como ruido (tratan todo byte distinto de `0x01` como PCM) y la Mac anterior lo ignora. No usar ADPCM hasta que todos los dispositivos del grupo estén actualizados. Las apps nuevas descartan los códecs desconocidos. El formato de los demás tipos de paquete no cambia.
- **Selector:** Ajustes → "Sin comprimir (PCM)" (por defecto), "Opus", "ADPCM". Es el códec con el que ENVÍA cada dispositivo.
### Ahorro de datos (no cambia el formato)
Con "Ahorro de datos: solo enviar cuando hablas" (activado por defecto) un dispositivo en manos libres envía audio solo con voz detectada (VAD por energía, umbral adaptativo al ruido de fondo, pre-roll de 200 ms y hangover de 800 ms). En silencio solo salen presencia y keepalive; los receptores viejos simplemente reciben menos paquetes. Tras 5 min sin voz de nadie ("escucha profunda") la presencia por internet pasa de cada 2 s a cada 8 s, y el selector cerca/internet usa 30 s de caducidad de miembros (en vez de 10 s) mientras dure; la presencia local no cambia. Al oír o enviar voz se vuelve al instante a 2 s y 10 s.
> Nota: versiones anteriores de este documento decían 8 kHz; el código usa 16 kHz. Todo cambio de formato futuro se anuncia por capacidad (`CAP`, abajo).

### Android — captura y reproducción
- **Captura:** `AudioRecord` con `MediaRecorder.AudioSource.VOICE_COMMUNICATION` (activa AEC/NS del sistema), `SAMPLE_RATE = 16000`, `CHANNEL_IN_MONO`, `ENCODING_PCM_16BIT`.
- **Reproducción:** `AudioTrack` con `STREAM_VOICE_CALL` o `AudioAttributes` de comunicación, mismos parámetros.
- **Eco:** habilitar `AcousticEchoCanceler` y `NoiseSuppressor` sobre el `AudioRecord.audioSessionId` si el dispositivo los soporta.

---

## 6. Ciclo de vida

1. **Start:** publicar servicio + empezar a buscar.
2. **Descubierto un peer** con nombre distinto → aplicar regla §3.
3. **Conexión UDP** establecida → empezar a enviar/recibir datagramas de audio.
4. **Push-to-talk:** solo se envían datagramas mientras el usuario transmite (o micrófono abierto).
5. **Desconexión:** Android y Mac quitan un peer sin tráfico en 30 s; el radar de iOS marca perdido a un rider tras 7 s sin presencia (8 s en el radar de Mac). Si la conexión falla, volver a descubrimiento y reconectar (regla §3).
6. **Stop:** cancelar listener, browser y conexión.

---

## 7. Consideraciones

- **Sin cifrado por ahora:** el modo Universal envía audio en claro por la red local. Para producción se recomienda añadir cifrado (p. ej. DTLS) en una versión futura del protocolo (subir `version`).
- **Hotspot con aislamiento de clientes:** algunos hotspots aíslan a los clientes entre sí y bloquean el tráfico UDP directo. En ese caso, usar un WiFi compartido normal o el modo Apple entre dispositivos Apple.
- **NAT/redes distintas:** este protocolo es para **red local**. Comunicación entre redes distintas (por internet) requeriría un servidor de señalización + TURN (fase futura, p. ej. WebRTC).
- **Internet (prueba):** relay UDP propio en AWS, ver `docs/INTERNET_RELAY.md` (tipos de control 0x20..0x26 y RELAY 0x02 solo entre la app y el relay).

---

## 8. Checklist para la app Android

- [ ] Publicar y descubrir `_motobridge._udp` con `NsdManager`.
- [ ] Regla de conexión por nombre (§3).
- [ ] Socket UDP (`DatagramSocket`) enviando/recibiendo datagramas con la cabecera §4.
- [ ] Captura `AudioRecord` 16 kHz mono Int16 + AEC/NS.
- [ ] Reproducción `AudioTrack` 16 kHz mono Int16.
- [ ] Push-to-talk y ganancias (opcional, equivalentes a la app iOS).
- [ ] Permisos: `RECORD_AUDIO`, `ACCESS_WIFI_STATE`, `CHANGE_WIFI_MULTICAST_STATE` (para mDNS), `INTERNET`.

Con esto, un teléfono Android y un iPhone en modo Universal, en la misma red WiFi/hotspot, deberían establecer audio bidireccional.

---

## 9. Pickup ("X quiere conectarse") y timbre de conexión

**Decisión:** no se crea un tipo nuevo de datagrama (§4). El pickup reutiliza la capa de canal `VoiceChannel` (la misma de grupo/privado/alarma/texto/presencia) con un **tipo nuevo reservado**:

```
byte 0     : 0x56 ('V')
byte 1     : 0x07  (pickup)
bytes 2..5 : targetId (UInt32 big-endian) = FNV-1a del nombre del destinatario; 0 = desconocido
bytes 6..N : nombre del emisor, UTF-8
```

Cuándo se envía: el usuario toca **Conectar** sobre un dispositivo de la lista de cercanos. Además de iniciar la conexión, se manda un pickup por el canal disponible:

- **Multipeer (iPhone/iPad/Mac):** como `context` de la invitación (`invitePeer(..., withContext:)`), porque aún no hay sesión por la que mandar datos. Los peers viejos ignoran el contexto.
- **UDP/Bonjour (Android/iOS/Mac):** como datagrama normal (§4, cabecera `M`) hacia el dispositivo, con malla (`MeshRelay`) si está activa. En Android basta resolver NSD y escribir; en iOS se abre la conexión saliente aunque la regla §3 diga que debía esperar.
- Si el dispositivo está en ambos canales llegan dos pickups: el receptor ignora repetidos del mismo emisor durante 8 s.

Al recibirlo (si `targetId` es 0 o el propio):
1. Aviso discreto: timbre corto de dos toques (volumen bajo) y texto "X quiere conectarse".
2. Conexión de vuelta: en Multipeer se **acepta la invitación** que lo transportó (aunque el auto-conectar esté apagado) y no se invita de vuelta durante 12 s; el desempate por UID (iOS/Mac) y la regla de nombre menor (UDP) no cambian. En UDP el emisor ya queda como peer al recibir su paquete y se evita abrir una segunda conexión hacia él.

**Retrocompatibilidad:** una app que no conoce el tipo `0x07` no lo reconoce como canal (`unwrap` devuelve nil/null) y lo trata como audio crudo de grupo: son ~10-30 bytes, un clic imperceptible de pocos ms, sin fallo ni cierre de conexión. En Multipeer viaja en el contexto de invitación, que las apps viejas no leen.

**Timbre de conexión:** no es un paquete. Cada app lo genera localmente (2 notas ascendentes, Mi5→Si5, con envolvente, ~0.8 s, volumen ~0.3) cuando **ya había gente conectada** y se conecta alguien nuevo. Se sintetiza por código (sin assets) y sale por la ruta de audio activa sin abrir el micrófono ni cambiar la sesión.

## 10. Presencia, versión y capacidades (protocolo 2)
La presencia (tipo de canal 5) se emite cada 2 s. Payload UTF-8 separado por `\n`:
```
<nombre>            primera línea, sin cambios
ALT=<metros>        opcional (Modo Rescate)
BAT=<porcentaje>    opcional (Modo Rescate)
PV=<entero>         versión de protocolo; 2 desde esta build. Sin PV = protocolo 1 (legacy)
ID=<8 hex>          originId de malla del nodo (aleatorio por sesión)
CAP=<tokens>        capacidades separadas por coma (vacío por ahora; TEST solo en depuración iOS)
```
Reglas: una línea o token desconocido se ignora; un `PV` no numérico cuenta como ausente; un payload de más de 512 bytes se descarta y se cuenta. Tokens reservados: `HB`, `SEQ`, `OPUS`, `SR`, `DP`, `ENC`. **Verificado en esta fase:** los parsers de iOS, Android y Mac Relay toman el nombre de la primera línea e ignoran el resto, con pruebas automáticas en iOS y Android (vectores en `.kiro/specs/protocol-capabilities-baseline/vectors/presence-vectors.txt`); en Mac Relay no hay target de pruebas y se verificó por revisión de código y compilación.

## 11. Retiro de la compatibilidad con peers legacy
Cada app cuenta localmente (sin enviar nada) los peers sin `PV` vistos en los últimos 14 días (pantalla Audio Diagnostics en iOS, log en Android y Mac). Se puede retirar la compatibilidad cuando: (a) todos los testers confirmen una build con `PV` 2 o mayor, (b) ese contador marque 0 durante 14 días seguidos y (c) el usuario lo apruebe por escrito. Los iPhone XS, XS Max y XR y los iPad sin iPadOS 26 quedan en la última build compatible y no podrán unirse a grupos nuevos cuando eso ocurra (spec 5).
