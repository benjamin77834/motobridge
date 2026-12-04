# Política de Privacidad — Mono Bridge

**Última actualización:** 4 de diciembre de 2026

Mono Bridge ("la app"), desarrollada por MonkeyPhone ("nosotros"), respeta tu privacidad. Esta política explica qué datos se usan y cómo.

## Resumen

Mono Bridge es un intercomunicador de voz para motociclistas. El audio viaja en tiempo real entre los teléfonos de tu grupo, por la red local o, si activas el relay, por internet a través de un servidor. **No grabamos ni guardamos el audio.** No hay cuentas, publicidad ni rastreadores, y no vendemos datos.

## Qué datos se usan

**Modo cercano (red local, Wi-Fi, Bluetooth):** el audio y tu nombre de rider viajan directamente entre los dispositivos del grupo. No pasan por nuestros servidores.

**Modo internet (relay, opcional):** al activarlo, la app envía por UDP a nuestro servidor (monogateway.monkeyfon.com, puerto 47800):

- El código de grupo que introduces (el servidor lo compara contra una lista de códigos válidos guardados solo como hash).
- Un identificador aleatorio del dispositivo, generado por la app, que no está ligado a tu identidad ni a tu cuenta de Apple.
- Tu nombre de rider (el que eliges en la app).
- El audio de voz en tiempo real, que el servidor reenvía a los demás miembros del grupo.

El servidor recibe tu dirección IP al recibir los paquetes. Los registros del servidor guardan solo los 4 primeros caracteres del hash del código de grupo, y pueden incluir direcciones IP y eventos de conexión con fines de operación y seguridad (por ejemplo, limitar abusos).

## Lo que no hacemos

- No grabamos ni almacenamos el audio de las conversaciones.
- No te rastreamos ni usamos publicidad o analítica de terceros.
- No vendemos ni compartimos tus datos con terceros con fines comerciales.
- No pedimos correo, teléfono ni crear una cuenta.

## Permisos del dispositivo

- **Micrófono:** para capturar tu voz y transmitirla al grupo.
- **Red local y Bluetooth:** para encontrar y conectar con otros riders cercanos.
- **Ubicación (solo al usar la app):** solo para la brújula (rumbo) del Modo Rescate. La ubicación no sale del dispositivo.
- **Movimiento y barómetro:** para estimar la diferencia de altura en el Modo Rescate. Los datos no salen del dispositivo.
- **Apple Music:** solo para pausar o reanudar tu música.

## Proveedor de servicios

El servidor del relay se aloja en Amazon Web Services (AWS), que actúa como procesador de infraestructura por cuenta nuestra. Los códigos de grupo válidos se administran en AWS.

## Seguridad

El audio y los paquetes del relay por internet no están cifrados de extremo a extremo en esta versión. No compartas tu código de grupo con quien no deba escuchar la conversación.

## Conservación y eliminación de datos

La app guarda en tu dispositivo ajustes, tu nombre de rider, el código de grupo y el identificador aleatorio. Para borrarlos, desinstala la app. El servidor no guarda audio. Solo mantiene en memoria los miembros conectados y los elimina tras 30 segundos sin actividad. Si quieres que borremos cualquier registro del servidor asociado a ti, escríbenos al correo de contacto.

## Menores de edad

La app no está dirigida a menores de 13 años y no recopilamos datos de menores de forma consciente. Si crees que un menor usó la app, escríbenos y lo atenderemos.

## Cambios a esta política

Podemos actualizar esta política. La versión vigente estará siempre en esta URL, con su fecha de actualización.

## Contacto

Para dudas, solicitudes de acceso o eliminación de datos: **benjamin@monkeyphone.net** (MonkeyPhone).
