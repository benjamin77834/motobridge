package com.motobridge.android

import android.Manifest
import android.content.pm.PackageManager
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.ui.platform.LocalContext
import com.motobridge.android.net.RiderNamePromptPolicy
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.ContextCompat
import com.motobridge.android.net.TransportState

class MainActivity : ComponentActivity() {

    private lateinit var controller: BridgeController
    private val micGranted = mutableStateOf(false)

    private val requestMic = registerForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { granted -> micGranted.value = granted }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        controller = BridgeController(this)

        micGranted.value = ContextCompat.checkSelfPermission(
            this, Manifest.permission.RECORD_AUDIO
        ) == PackageManager.PERMISSION_GRANTED

        // Permiso de notificaciones (Android 13+) para avisar de riders conectados.
        if (android.os.Build.VERSION.SDK_INT >= 33) {
            if (ContextCompat.checkSelfPermission(this, "android.permission.POST_NOTIFICATIONS")
                != PackageManager.PERMISSION_GRANTED) {
                requestPermissions(arrayOf("android.permission.POST_NOTIFICATIONS"), 101)
            }
        }

        handleCommand(intent)

        setContent {
            MaterialTheme(colorScheme = darkColorScheme()) {
                Surface(Modifier.fillMaxSize()) {
                    BridgeScreen(
                        controller = controller,
                        micGranted = micGranted.value,
                        onRequestMic = { requestMic.launch(Manifest.permission.RECORD_AUDIO) }
                    )
                }
            }
        }
    }

    override fun onNewIntent(intent: android.content.Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleCommand(intent)
    }

    /** Ejecuta comandos que llegan por deep link (voz/asistente/accesos directos). */
    private fun handleCommand(intent: android.content.Intent?) {
        val data = intent?.data ?: return
        if (data.scheme != "motobridge") return
        when (data.lastPathSegment) {
            "start" -> controller.start()
            "stop" -> controller.stop()
            "mic_on" -> controller.updateTransmitting(true)
            "mic_off" -> controller.updateTransmitting(false)
            "volume_up" -> controller.updateSpeakerGain((controller.speakerGain + 1f).coerceAtMost(6f))
            "volume_down" -> controller.updateSpeakerGain((controller.speakerGain - 1f).coerceAtLeast(1f))
        }
    }

    override fun onDestroy() {
        controller.stop()
        super.onDestroy()
    }
}

@Composable
fun BridgeScreen(
    controller: BridgeController,
    micGranted: Boolean,
    onRequestMic: () -> Unit
) {
    var showSettings by remember { mutableStateOf(false) }
    var promptName by remember { mutableStateOf("") }
    LaunchedEffect(Unit) { controller.checkNamePrompt(RiderNamePromptPolicy.Trigger.APP_OPEN) }
    if (controller.showNamePrompt) {
        LaunchedEffect(Unit) { promptName = controller.suggestedRiderName }
        AlertDialog(
            onDismissRequest = { controller.skipNamePrompt() },
            title = { Text("¿Cuál es tu nombre?") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("Así te verán los demás riders. Si lo omites usaremos ${controller.suggestedRiderName}. Puedes cambiarlo en Configuración.")
                    OutlinedTextField(value = promptName, onValueChange = { promptName = it }, singleLine = true)
                }
            },
            confirmButton = { TextButton(onClick = { controller.submitNamePrompt(promptName) }) { Text("Guardar") } },
            dismissButton = { TextButton(onClick = { controller.skipNamePrompt() }) { Text("Omitir") } }
        )
    }
    Column(
        Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp)
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(if (showSettings) "Configuración" else "Mono Bridge",
                 fontSize = 28.sp, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f))
            if (showSettings) {
                TextButton(onClick = { showSettings = false }) { Text("Listo") }
            } else {
                TextButton(onClick = { controller.shutdownAndExit() }) {
                    Text("Cerrar", color = Color(0xFFFF6B6B))
                }
            }
        }

        if (!micGranted) {
            Card(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(16.dp)) {
                    Text("Se necesita permiso de micrófono para transmitir tu voz.")
                    Spacer(Modifier.height(8.dp))
                    Button(onClick = onRequestMic) { Text("Conceder permiso") }
                }
            }
        }

        if (!showSettings) {
            MainControls(controller) { showSettings = true }
        } else {
            SettingsControls(controller)
        }
    }
}

/** Pantalla principal simple para usar en moto. */
@Composable
private fun MainControls(controller: BridgeController, onSettings: () -> Unit) {
    // Estado + iniciar/detener
    val statusColor = when (controller.state) {
        TransportState.CONNECTED -> Color(0xFF34C759)
        TransportState.CONNECTING -> Color(0xFFFFCC00)
        TransportState.NOT_CONNECTED -> Color(0xFFFF3B30)
    }
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.size(16.dp).clip(RoundedCornerShape(8.dp)).background(statusColor))
                Spacer(Modifier.width(10.dp))
                Text(when (controller.state) {
                    TransportState.CONNECTED -> "CONECTADO"
                    TransportState.CONNECTING -> "CONECTANDO"
                    TransportState.NOT_CONNECTED -> "SIN CONEXIÓN"
                }, fontWeight = FontWeight.Bold)
                Spacer(Modifier.weight(1f))
                Text(controller.peerName ?: "—")
            }
            Button(
                onClick = { if (controller.isRunning) controller.stop() else controller.start() },
                modifier = Modifier.fillMaxWidth().height(56.dp)
            ) {
                Text(if (controller.isRunning) "DETENER" else "INICIAR BRIDGE", fontWeight = FontWeight.Bold)
            }
            InternetStatusLine(controller)
            if (controller.connectionHint.isNotEmpty()) {
                Text("ℹ️ ${controller.connectionHint}", fontSize = 12.sp, color = Color(0xFF8AB4F8))
            }
        }
    }

    // Modo Rescate: localizar persona atrapada sin GPS (altímetro + batería).
    Card(
        Modifier.fillMaxWidth(),
        colors = CardDefaults.cardColors(
            containerColor = if (controller.rescueMode) Color(0xFF3A1A1A) else Color(0xFF1C1C1E))
    ) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text("🚑 MODO RESCATE", fontSize = 12.sp,
                         color = Color(0xFFFF3B30), fontWeight = FontWeight.SemiBold)
                    Text("Localiza a una persona sin GPS (terremoto, derrumbe, cueva). Estima en qué piso está con el barómetro.",
                         fontSize = 11.sp, color = Color.Gray)
                }
                Switch(checked = controller.rescueMode,
                       onCheckedChange = { controller.updateRescueMode(it) })
            }
            if (controller.rescueMode) {
                val sensorTxt = if (controller.rescueSensors.hasBarometer)
                    "Barómetro activo. La altura de cada persona aparece en el radar."
                else "⚠️ Este teléfono no tiene barómetro: no puede estimar pisos (sí nombre y señal)."
                Text(sensorTxt, fontSize = 11.sp, color = Color(0xFFD9A0A0))
                Text("Aproximado: concreto y clima afectan. Apoyo al rescate, NO reemplaza al 911 ni a Protección Civil.",
                     fontSize = 10.sp, color = Color.Gray)
            }
        }
    }

    // Aviso de pickup: otro dispositivo quiere conectarse.
    controller.pickupNotice?.let { notice ->
        Card(Modifier.fillMaxWidth(), colors = CardDefaults.cardColors(containerColor = Color(0xFF1A2A3A))) {
            Text("📞 $notice", Modifier.padding(12.dp), fontWeight = FontWeight.SemiBold)
        }
    }

    // Dispositivos cercanos (descubiertos, aún no conectados): botón Conectar + pickup.
    if (controller.isRunning && controller.nearby.isNotEmpty()) {
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("DISPOSITIVOS CERCANOS", fontSize = 12.sp, color = Color.Gray, fontWeight = FontWeight.SemiBold)
                for (name in controller.nearby) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(name, Modifier.weight(1f), fontWeight = FontWeight.SemiBold)
                        Button(onClick = { controller.connectToNearby(name) }) { Text("Conectar") }
                    }
                }
            }
        }
    }

    // Radar de riders: LED de color por cercanía
    if (controller.isRunning && controller.riderSignals.isNotEmpty()) {
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("RADAR DE RIDERS", fontSize = 12.sp, color = Color.Gray, fontWeight = FontWeight.SemiBold)
                for (sig in controller.riderSignals) {
                    val lvl = sig.level()
                    val c = when (lvl) {
                        BridgeController.RiderSignal.Level.NEAR -> Color(0xFF34C759)
                        BridgeController.RiderSignal.Level.FAR -> Color(0xFFFFCC00)
                        BridgeController.RiderSignal.Level.LOST -> Color(0xFFFF3B30)
                    }
                    val label = when (lvl) {
                        BridgeController.RiderSignal.Level.NEAR -> "cerca"
                        BridgeController.RiderSignal.Level.FAR -> "lejos (${sig.hops} saltos)"
                        BridgeController.RiderSignal.Level.LOST -> "fuera de alcance"
                    }
                    Column {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Box(Modifier.size(16.dp).clip(CircleShape).background(c))
                            Spacer(Modifier.width(10.dp))
                            Text(sig.name, Modifier.weight(1f), fontWeight = FontWeight.SemiBold)
                            sig.path?.let { p ->
                                if (lvl != BridgeController.RiderSignal.Level.LOST) {
                                    Text(p, fontSize = 11.sp, fontWeight = FontWeight.SemiBold,
                                         color = if (p == "Cerca") Color(0xFF34C759) else Color(0xFF0A84FF))
                                    Spacer(Modifier.width(8.dp))
                                }
                            }
                            Text(label, fontSize = 12.sp, color = Color.Gray)
                        }
                        // Modo Rescate: altura (metros + pisos) y batería del otro.
                        if (controller.rescueMode) {
                            val meters = controller.metersTo(sig)
                            val altText = if (meters == null) "Altura: sin dato"
                                else {
                                    val m = Math.abs(meters)
                                    if (m < 1.0) "Mismo nivel que tú (±1 m)"
                                    else {
                                        val dir = if (meters > 0) "ARRIBA" else "ABAJO"
                                        val floors = controller.floorsTo(sig) ?: 0
                                        val n = Math.abs(floors)
                                        val pisoTxt = if (n == 0) "" else " (${n} ${if (n == 1) "piso" else "pisos"})"
                                        "≈ ${String.format("%.0f", m)} m $dir$pisoTxt"
                                    }
                                }
                            val bat = sig.batteryPercent
                            Row(Modifier.padding(start = 26.dp, top = 2.dp)) {
                                Text(altText, fontSize = 11.sp,
                                     color = if (meters != null && Math.abs(meters) < 1.0) Color(0xFF34C759) else Color(0xFFFF9500))
                                if (bat != null) {
                                    Spacer(Modifier.width(10.dp))
                                    Text("🔋 $bat%", fontSize = 11.sp,
                                         color = if (bat <= 15) Color(0xFFFF3B30) else Color.Gray)
                                }
                            }
                        }
                    }
                }
                Text("🟢 cerca · 🟡 lejos · 🔴 fuera de alcance", fontSize = 11.sp, color = Color.Gray)
            }
        }
    }

    // Botón grande de HABLAR (verde) + manos libres
    val talking = controller.isTransmitting
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                Box(
                    Modifier.size(190.dp).clip(CircleShape)
                        .background(if (talking) Color(0xFF2E7D32) else Color(0xFF34C759))
                        .pointerInput(controller.isRunning) {
                            detectTapGestures(onPress = {
                                if (controller.isRunning) {
                                    controller.updateTransmitting(true)
                                    tryAwaitRelease()
                                    controller.updateTransmitting(false)
                                }
                            })
                        },
                    contentAlignment = Alignment.Center
                ) {
                    Text(if (talking) "HABLANDO" else "HABLAR",
                         fontWeight = FontWeight.Black, fontSize = 28.sp, color = Color.White)
                }
            }
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Manos libres", Modifier.weight(1f))
                Switch(checked = talking,
                       onCheckedChange = { controller.updateTransmitting(it) },
                       enabled = controller.isRunning)
            }
        }
    }

    // Canal privado rápido
    val peers = controller.peerName?.split(",")?.map { it.trim() }?.filter { it.isNotBlank() } ?: emptyList()
    if (peers.isNotEmpty()) {
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("Canal", fontWeight = FontWeight.Bold)
                val activeSg = controller.activeSubgroupName
                val privName = controller.privatePeerName
                if (privName != null) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("🔒 Con $privName", Modifier.weight(1f), color = Color(0xFFFFA000))
                        Button(onClick = { controller.backToGroup() }) { Text("Grupo") }
                    }
                } else if (activeSg != null) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("👥 Grupo $activeSg", Modifier.weight(1f), color = Color(0xFF7E57C2))
                        Button(onClick = { controller.backToGroup() }) { Text("Grupo") }
                    }
                } else {
                    for (p in peers) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text(p, Modifier.weight(1f))
                            OutlinedButton(onClick = { controller.startPrivate(p) }) { Text("Privado") }
                        }
                    }
                    // Subgrupos guardados
                    if (controller.subgroups.isNotEmpty()) {
                        Text("Grupos privados:", fontSize = 12.sp, color = Color.Gray)
                        for (sg in controller.subgroups) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Text("👥 ${sg.name} (${sg.members.size})", Modifier.weight(1f))
                                OutlinedButton(onClick = { controller.startSubgroup(sg.name) }) { Text("Hablar") }
                                TextButton(onClick = { controller.deleteSubgroup(sg.name) }) { Text("🗑") }
                            }
                        }
                    }
                    // Crear subgrupo
                    var sgName by remember { mutableStateOf("") }
                    val sgMembers = remember { mutableStateListOf<String>() }
                    Divider()
                    Text("Nuevo grupo privado:", fontSize = 12.sp, color = Color.Gray)
                    OutlinedTextField(value = sgName, onValueChange = { sgName = it },
                        placeholder = { Text("Nombre (ej. Adelante)") }, modifier = Modifier.fillMaxWidth())
                    for (p in peers) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Checkbox(checked = sgMembers.contains(p), onCheckedChange = {
                                if (it) sgMembers.add(p) else sgMembers.remove(p)
                            })
                            Text(p)
                        }
                    }
                    Button(
                        onClick = { controller.saveSubgroup(sgName, sgMembers.toList()); sgName = ""; sgMembers.clear() },
                        enabled = sgName.isNotBlank() && sgMembers.isNotEmpty(),
                        modifier = Modifier.fillMaxWidth()
                    ) { Text("Guardar grupo privado") }
                }
            }
        }
    }

    // Salida de audio: Cascos <-> Bocinas
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Text("SALIDA DE AUDIO", fontSize = 12.sp, color = Color.Gray, fontWeight = FontWeight.SemiBold)
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Button(
                    onClick = { controller.setOutput("headset") },
                    enabled = controller.isRunning && !controller.autoMusicMode,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = if (controller.outputTarget == "headset") Color(0xFF34C759) else Color.Gray),
                    modifier = Modifier.weight(1f).height(48.dp)
                ) { Text("🎧 Cascos", fontWeight = FontWeight.Bold) }
                Button(
                    onClick = { controller.setOutput("speakers") },
                    enabled = controller.isRunning && !controller.autoMusicMode,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = if (controller.outputTarget == "speakers") Color(0xFF34C759) else Color.Gray),
                    modifier = Modifier.weight(1f).height(48.dp)
                ) { Text("🔊 Bocinas", fontWeight = FontWeight.Bold) }
            }
            // Play/Pausa de la música sin salir de la app.
            Button(
                onClick = { controller.toggleMusic() },
                colors = ButtonDefaults.buttonColors(containerColor = Color(0xFFFF7A1A)),
                modifier = Modifier.fillMaxWidth().height(48.dp)
            ) { Text(if (controller.musicPlaying) "⏸ Pausar música" else "▶ Reproducir música",
                     fontWeight = FontWeight.Bold, color = Color.White) }
            Text(if (controller.autoMusicMode) "En modo automático la salida cambia sola al hablar."
                 else "Cascos = intercom. Bocinas = música (CarPlay). El botón de música controla Spotify/YT Music sin salir de la app.",
                 fontSize = 11.sp, color = Color.Gray)
        }
    }

    // Modo Walkie-Talkie: altavoz + mic del teléfono, manos libres (sin audífonos).
    Card(
        Modifier.fillMaxWidth(),
        colors = CardDefaults.cardColors(
            containerColor = if (controller.walkieMode) Color(0xFF1E3A1A) else Color(0xFF1C1C1E))
    ) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text("📣 MODO WALKIE-TALKIE", fontSize = 12.sp,
                         color = Color(0xFF34C759), fontWeight = FontWeight.SemiBold)
                    Text("Altavoz y micrófono del teléfono, manos libres. Para campismo, cuevas y emergencias.",
                         fontSize = 11.sp, color = Color.Gray)
                }
                Switch(checked = controller.walkieMode,
                       onCheckedChange = { controller.updateWalkieMode(it) })
            }
            if (controller.walkieMode) {
                Text("Deja el teléfono y habla: todos se oyen por el altavoz. Conviene turnarse para hablar (puede haber algo de eco).",
                     fontSize = 11.sp, color = Color(0xFFAAD9A0))
            }
        }
    }

    // Mensaje escrito → leído por voz en el casco
    var messageField by remember { mutableStateOf("") }
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("MENSAJE ESCRITO", fontSize = 12.sp, color = Color.Gray, fontWeight = FontWeight.SemiBold)
            OutlinedTextField(
                value = messageField,
                onValueChange = { messageField = it },
                placeholder = { Text("Escribe un mensaje…") },
                modifier = Modifier.fillMaxWidth(),
                maxLines = 3
            )
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Button(
                    onClick = { controller.sendTextMessage(messageField); messageField = "" },
                    enabled = controller.isRunning && messageField.isNotBlank(),
                    modifier = Modifier.weight(1f).height(44.dp)
                ) { Text("📢 A todos", fontWeight = FontWeight.Bold) }
                Button(
                    onClick = {
                        val priv = controller.privatePeerName
                        val sg = controller.activeSubgroupName
                        when {
                            priv != null -> { controller.sendTextMessage(messageField, priv); messageField = "" }
                            sg != null -> { controller.sendTextToSubgroup(messageField, sg); messageField = "" }
                        }
                    },
                    enabled = controller.isRunning && messageField.isNotBlank() &&
                        (controller.privatePeerName != null || controller.activeSubgroupName != null),
                    colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF7E57C2)),
                    modifier = Modifier.weight(1f).height(44.dp)
                ) { Text(if (controller.activeSubgroupName != null) "👥 Al grupo" else "🔒 Privado",
                         fontWeight = FontWeight.Bold, color = Color.White) }
            }
            Text(when {
                    controller.privatePeerName != null -> "«Privado» lo lee solo ${controller.privatePeerName}."
                    controller.activeSubgroupName != null -> "«Al grupo» lo lee el grupo ${controller.activeSubgroupName}."
                    else -> "Se lee por voz en el casco de todos. Para dirigirlo, elige un rider o grupo en Canal."
                 },
                 fontSize = 11.sp, color = Color.Gray)
            // Estado de entrega del último mensaje (acuse de recibo).
            if (controller.lastMessageStatus.isNotEmpty()) {
                val delivered = controller.lastMessageDeliveredTo.isNotEmpty()
                Text((if (delivered) "✓ " else "⏳ ") + controller.lastMessageStatus,
                     fontSize = 11.sp,
                     color = if (delivered) Color(0xFF34C759) else Color.Gray)
            }
        }
    }

    // Emergencia
    Button(
        onClick = { controller.sendAlarm() },
        enabled = controller.isRunning,
        colors = ButtonDefaults.buttonColors(containerColor = Color(0xFFD32F2F)),
        modifier = Modifier.fillMaxWidth().height(56.dp)
    ) {
        Text(if (controller.alarmActive) "ALARMA ACTIVA" else "EMERGENCIA",
             fontWeight = FontWeight.Black, color = Color.White, fontSize = 18.sp)
    }

    // Configuración
    OutlinedButton(onClick = onSettings, modifier = Modifier.fillMaxWidth().height(50.dp)) {
        Text("⚙  Configuración")
    }
}

private fun formatBytes(n: Long): String = when {
    n < 1024 -> "$n B"
    n < 1024 * 1024 -> String.format("%.1f KB", n / 1024.0)
    else -> String.format("%.1f MB", n / 1048576.0)
}
/** Punto de color + texto del enlace por internet (nada si está apagado). */
@Composable
private fun InternetStatusLine(controller: BridgeController) {
    val text = controller.internetStatusText
    if (text.isEmpty()) return
    val color = when {
        !controller.isRunning -> Color.Gray
        controller.internetState == TransportState.CONNECTED -> Color(0xFF34C759)
        controller.internetState == TransportState.CONNECTING -> Color(0xFFFFCC00)
        else -> Color(0xFFFF3B30)
    }
    Row(verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.size(10.dp).clip(RoundedCornerShape(5.dp)).background(color))
        Spacer(Modifier.width(8.dp))
        Text(text, fontSize = 12.sp)
    }
}

/** Pantalla de configuración (todo el setup). */
@Composable
private fun SettingsControls(controller: BridgeController) {
    var nameField by remember { mutableStateOf(controller.riderName) }
    HotspotGuideCard()

    // Nombre del rider
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("Mi nombre", fontWeight = FontWeight.Bold)
            Row(verticalAlignment = Alignment.CenterVertically) {
                OutlinedTextField(
                    value = nameField, onValueChange = { nameField = it },
                    placeholder = { Text(controller.suggestedRiderName) },
                    singleLine = true,
                    modifier = Modifier.weight(1f)
                )
                Spacer(Modifier.width(8.dp))
                Button(onClick = { controller.applyRiderName(nameField) },
                       enabled = nameField.isNotBlank()) { Text("Guardar") }
            }
        }
    }

    // Internet (relay UDP): apagado por defecto. Sin cifrado de extremo a extremo.
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text("Conectar por internet", fontWeight = FontWeight.Bold)
                    Text("Para hablar con riders lejos, por un servidor relay. El audio viaja sin cifrar.",
                         fontSize = 11.sp, color = Color.Gray)
                }
                Switch(checked = controller.internetEnabled, onCheckedChange = { controller.updateInternetEnabled(it) })
            }
            OutlinedTextField(
                value = controller.internetServer, onValueChange = { controller.updateInternetServer(it) },
                label = { Text("Servidor (host:puerto)") },
                placeholder = { Text("monogateway.monkeyfon.com:47800") }, singleLine = true,
                modifier = Modifier.fillMaxWidth()
            )
            OutlinedTextField(
                value = controller.internetGroupCode, onValueChange = { controller.updateInternetGroupCode(it) },
                label = { Text("Código de grupo") }, singleLine = true,
                modifier = Modifier.fillMaxWidth()
            )
            if (controller.internetGroupCode.isNotBlank()) {
                val ctx = LocalContext.current
                OutlinedButton(onClick = {
                    val send = android.content.Intent(android.content.Intent.ACTION_SEND).apply {
                        type = "text/plain"
                        putExtra(android.content.Intent.EXTRA_TEXT,
                            com.motobridge.android.net.InternetEndpoint.shareText(controller.internetServer, controller.internetGroupCode))
                    }
                    ctx.startActivity(android.content.Intent.createChooser(send, "Compartir código de grupo"))
                }) { Text("Compartir") }
            }
            InternetStatusLine(controller)
            if (controller.internetEnabled) {
                Text("Datos por internet (sesión): ↑ ${formatBytes(controller.internetBytesSent)} · ↓ ${formatBytes(controller.internetBytesReceived)}",
                     fontSize = 11.sp, color = Color.Gray)
                controller.riderAudioStats.forEach {
                    Text("Audio de ${it.name}: local ${it.local} · internet ${it.internet} · duplicados ${it.duplicates}",
                         fontSize = 11.sp, color = Color.Gray)
                }
                Text("Solo se usa internet para riders que no están cerca.",
                     fontSize = 11.sp, color = Color.Gray)
            }
        }
    }
    // Nivel de micrófono
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Text("Nivel de micrófono")
            LinearProgressIndicator(
                progress = { controller.inputLevel.coerceIn(0f, 1f) },
                modifier = Modifier.fillMaxWidth().height(12.dp)
            )
        }
    }

    // Controles de audio
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text("Audio", fontWeight = FontWeight.Bold)
            Text("Ganancia de micrófono: ${"%.1f".format(controller.micGain)}×", fontSize = 13.sp)
            Slider(value = controller.micGain, onValueChange = { controller.updateMicGain(it) },
                   valueRange = 1f..6f, steps = 9)
            Text("Volumen de escucha: ${"%.1f".format(controller.speakerGain)}×", fontSize = 13.sp)
            Slider(value = controller.speakerGain, onValueChange = { controller.updateSpeakerGain(it) },
                   valueRange = 1f..6f, steps = 9)
            Text("Filtro de ruido / música: ${(controller.noiseGate * 1000).toInt()}", fontSize = 13.sp)
            Slider(value = controller.noiseGate, onValueChange = { controller.updateNoiseGate(it) },
                   valueRange = 0f..0.08f, steps = 15)
            Text("Codec de audio (el que ENVIAS)", fontWeight = FontWeight.Bold)
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                com.motobridge.android.audio.AudioCodecChoice.values().forEach { c ->
                    FilterChip(
                        selected = controller.audioCodec == c,
                        onClick = { controller.updateAudioCodec(c) },
                        label = { Text(c.label, fontSize = 11.sp) }
                    )
                }
            }
            Text(controller.sentCodecText, fontSize = 12.sp, fontWeight = FontWeight.Bold)
            controller.riderCodecStats.forEach { (who, st) ->
                Text("Codec de $who: ${st.codecName} · ${st.decoded} ok · ${st.failed} fallos", fontSize = 11.sp,
                     color = if (st.failed > 0) Color(0xFFFF7A1A) else Color.Gray)
            }
            controller.codecWarnings.forEach { Text("⚠ $it", fontSize = 11.sp, color = Color(0xFFFF7A1A)) }
            Text("Cada paquete lleva su codec y recibes los tres. PCM: maxima compatibilidad. Opus: ~10x menos datos. " +
                 "ADPCM: 4x menos datos; las apps anteriores a esta version no lo entienden.",
                 fontSize = 11.sp, color = Color.Gray)
            controller.audioCodecNotice?.let { Text(it, fontSize = 11.sp, color = Color(0xFFFF7A1A)) }
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Ahorro de datos: solo enviar cuando hablas", Modifier.weight(1f))
                Switch(checked = controller.dataSaver, onCheckedChange = { controller.updateDataSaver(it) })
            }
            Text("Sin voz no se envia audio (sigues conectado y escuchando). No aplica en modo walkie.",
                 fontSize = 11.sp, color = Color.Gray)
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    if (controller.deepListening) "Escucha profunda"
                    else if (controller.voiceTransmitting) "Transmitiendo voz" else "En escucha",
                    fontSize = 12.sp, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f))
                Text("Enviado ${formatBytes(controller.sessionAudioBytesSent)} · Recibido ${formatBytes(controller.sessionAudioBytesReceived)}",
                     fontSize = 11.sp, color = Color.Gray)
            }
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Calidad: ${controller.detectedQuality}", fontSize = 12.sp,
                     color = if (controller.detectedQuality.startsWith("Alta")) Color(0xFF34C759) else Color.Gray,
                     modifier = Modifier.weight(1f))
                TextButton(onClick = { controller.detectAudioQuality() }) { Text("Detectar") }
            }
            if (controller.rayBanDetected) {
                Text("👓 Ray-Ban Meta detectadas — subí el volumen de escucha. Su botón no controla la app; usa el botón HABLAR.",
                     fontSize = 11.sp, color = Color(0xFFFF7A1A))
            }
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Iniciar en intercom al conectar", Modifier.weight(1f))
                Switch(checked = controller.autoIntercom, onCheckedChange = { controller.updateAutoIntercom(it) })
            }
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text("Música + intercom automático 🎵")
                    Text("La música suena a todo volumen y baja sola cuando alguien habla.",
                         fontSize = 11.sp, color = Color.Gray)
                }
                Switch(checked = controller.autoMusicMode, onCheckedChange = { controller.updateAutoMusicMode(it) })
            }
        }
    }

    Text("Ambos dispositivos deben estar en la misma red WiFi o hotspot. Usa audífonos para evitar eco.",
         fontSize = 12.sp, color = Color.Gray)
}
