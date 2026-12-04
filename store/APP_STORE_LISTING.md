# Ficha App Store (iOS) — Mono Bridge

Textos listos para copiar/pegar en App Store Connect → tu app → **Distribución / Preparar para enviar**.

---

## Nombre de la app (máx 30 caracteres)
```
Mono Bridge
```

## Subtítulo (máx 30 caracteres)
```
Intercom de moto, local o internet
```

## URL de política de privacidad (obligatoria)
```
https://motobridge.monkeyfon.com/privacy.html
```

## Categoría
- Principal: **Viajes** (o "Estilo de vida")
- Secundaria (opcional): **Utilidades**

---

## Texto promocional (máx 170 caracteres · se puede cambiar sin re-enviar)
```
Habla con tu grupo de moto sin manos y sin hardware extra. Conecta tu grupo por WiFi local o por internet con un código de grupo.
```

## Descripción (máx 4000 caracteres)
```
Mono Bridge convierte tu iPhone en un intercomunicador de motocicleta. Conecta a varios motociclistas por red local (WiFi o hotspot) o por internet con un código de grupo, y habla con tu grupo mientras ruedan, sin importar la marca de casco.

CARACTERÍSTICAS
• Voz en vivo entre teléfonos por red local, sin internet.
• Relay por internet opcional: tu grupo se conecta con un código de grupo (hasta 6 riders), aunque no estén en la misma red.
• Grupo de varios riders a la vez.
• Push-to-talk (mantén para hablar) o manos libres.
• Canal privado 1 a 1 y grupos privados.
• Botón de emergencia que avisa a todo el grupo (no llama a servicios de emergencia).
• Mensajes escritos que el casco lee por voz.
• Comandos de voz con Siri para no tocar el teléfono.
• Red malla entre iPhones para extender el alcance.
• Modo Puente para incluir también un teléfono Android.
• Cambio entre cascos (intercom) y bocinas de la moto.
• Compatible con AirPods, audífonos Bluetooth e intercomunicadores.
• Diseño simple y de alto contraste, pensado para la moto.

CÓMO FUNCIONA
Cada rider instala Mono Bridge y usa su casco o audífono habitual. Con todos en la misma red WiFi o en el hotspot de uno, la app los conecta y pueden hablar entre ellos. Si están lejos, activan el relay por internet e introducen el mismo código de grupo. El audio se transmite en vivo y no se graba. Entre iPhones se conectan solos; para incluir un Android se usa el modo Puente.

IMPORTANTE
• Necesitas un audífono o intercomunicador con micrófono para hablar y escuchar.
• El alcance por WiFi directo es de decenas de metros; para grupos en marcha, mantengan las motos razonablemente cerca o usen la red malla.
• Usa la app de forma responsable. Configura todo antes de arrancar y no manipules el teléfono mientras conduces.

Mono Bridge es ideal para rodadas en grupo, comunicación piloto-copiloto y paseos donde quieres mantenerte en contacto con tus compañeros.
```

## Palabras clave (máx 100 caracteres, separadas por comas, SIN espacios tras la coma)
```
intercom,moto,motocicleta,walkie,comunicacion,rodada,grupo,casco,intercomunicador,bici
```

## URL de soporte (obligatoria)
```
https://motobridge.monkeyfon.com
```

## URL de marketing (opcional)
```
https://motobridge.monkeyfon.com
```

---

## Información de copyright
```
2026 MonkeyPhone
```

## Datos de contacto para revisión (App Review)
- Nombre: Benjamin Garcia
- Teléfono: +52 563 501 3278
- Email: benjamin@monkeyphone.net

## Notas para el revisor de Apple (Review Notes) — IMPORTANTE
Rellenar antes de enviar: `<DEMO_CODE>` (código de grupo de demo), `<DATE>` (fecha hasta la que es válido) (el teléfono ya está incluido). La nota supone un segundo participante de prueba ("Reviewer Echo") siempre conectado al grupo de demo y un vídeo adjunto; si no existen, quita esas frases o prepáralos antes de enviar.
```
Mono Bridge is a real-time voice intercom for motorcycle riders. Riders in the same group talk to each other hands-free with a push-to-talk or voice-activated mode. No account or login is required.

HOW IT CONNECTS
1) Nearby: devices on the same Wi-Fi/hotspot or within Bluetooth/Wi-Fi range connect through Multipeer Connectivity and local UDP (Bonjour). This needs the Local Network and Bluetooth permissions.
2) Internet (optional): Settings → Internet. The app connects over UDP to monogateway.monkeyfon.com:47800 using a group code. The relay forwards live audio between members of a group. Audio is not recorded or stored.

HOW TO TEST WITHOUT A SECOND PHONE
- Open the app, accept the safety notice, allow Microphone and Local Network, tap start.
- Go to the Internet section, turn it on, and enter this group code: <DEMO_CODE> (valid until <DATE>, server is already default).
- A test participant ("Reviewer Echo") is permanently connected to that group. When you speak, it replies, so you can hear the audio path. A demo video is attached.
- If you have two devices, enter the same code on both.

NOTES
- Background mode "audio": the intercom must keep sending and receiving voice with the screen locked or while another app (maps, music) is in the foreground.
- CallKit is used only to route Bluetooth headset audio during an active intercom session. It is optional. If iOS refuses it, the app shows an informational notice and keeps working without it. There is no incoming-call/VoIP push.
- Location is used only for the compass heading in "Rescue Mode"; motion/barometer only for relative altitude; Apple Music permission only to pause/play music.
- Group codes are issued by the developer (free during this version). No purchases, subscriptions or external payment links in the app.
- Safety: the app shows a notice on first launch to configure it before riding and not to handle the phone while driving. The Emergency button only alerts group members; it does not contact emergency services.
- Privacy: audio is relayed in real time and not stored. The server receives a random device ID, the rider's display name and the group code (hashed on the server). Privacy policy: https://motobridge.monkeyfon.com/privacy.html

Contact: Benjamin Garcia, +52 563 501 3278, benjamin@monkeyphone.net
```
---

## Cumplimiento de encriptación
Pregunta: ¿usa encriptación?  → **No** (solo usa la encriptación estándar del sistema, exenta).
Opción a marcar: "None of the algorithms mentioned above".
(Opcional: añadir `ITSAppUsesNonExemptEncryption = NO` al Info.plist para no repetir la pregunta.)

---

## MATERIAL GRÁFICO que falta subir

### Icono de la app
- 1024 × 1024 px, PNG sin transparencia. (El del gorila en moto.)

### Capturas de pantalla (obligatorias)
App Store exige al menos un tamaño. Lo mínimo recomendado:
- **iPhone 6.9"** (1290 × 2796) — iPhone 15/16/17 Pro Max. OBLIGATORIO.
- **iPhone 6.5"** (1242 × 2688) — opcional pero recomendado.
- **iPad 13"** (2064 × 2752) — solo si la app soporta iPad (la tuya sí).

Mínimo 1 captura por tamaño; se recomiendan 3-5 mostrando: pantalla principal (botón HABLAR),
switch cascos/bocinas, canal/grupos, radar de riders.
