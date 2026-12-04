package com.motobridge.android

import android.content.Context
import android.os.Build
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.motobridge.android.audio.AudioIO
import com.motobridge.android.audio.AudioCodecChoice
import com.motobridge.android.net.ListenMode
import com.motobridge.android.net.InternetEndpoint
import com.motobridge.android.net.InternetNetworkWatcher
import com.motobridge.android.net.InternetTransport
import com.motobridge.android.net.KeyValueStore
import com.motobridge.android.net.InternetPathSelector
import com.motobridge.android.net.LocalNetworkTransport
import com.motobridge.android.net.RiderName
import com.motobridge.android.net.RiderNamePromptPolicy
import com.motobridge.android.net.TransportState

/**
 * Une el audio (AudioIO) con el transporte de red (LocalNetworkTransport).
 * Expone estado observable para la UI Compose.
 */
class BridgeController(context: Context) {

    companion object {
        /** Instancia activa, para que el BridgeService (notificación "Detener")
         *  pueda parar el bridge. Se asigna al construir el controlador. */
        @Volatile var shared: BridgeController? = null
            private set
    }

    private val appContext = context.applicationContext
    private val prefs = appContext.getSharedPreferences("monobridge", Context.MODE_PRIVATE)
    private val audioManager = appContext.getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
    /** UID propio de la app: ANDROID_ID (sin permisos) o un UUID guardado si no hay. */
    private val deviceUid: String = run {
        val aid = runCatching {
            android.provider.Settings.Secure.getString(appContext.contentResolver, android.provider.Settings.Secure.ANDROID_ID)
        }.getOrNull()
        if (!aid.isNullOrBlank() && aid != "9774d56d682e549c") aid
        else prefs.getString("deviceUID", null) ?: java.util.UUID.randomUUID().toString().also {
            prefs.edit().putString("deviceUID", it).apply()
        }
    }
    private val store = object : KeyValueStore {
        override fun getString(key: String) = prefs.getString(key, null)
        override fun getInt(key: String) = prefs.getInt(key, 0)
        override fun getBoolean(key: String) = prefs.getBoolean(key, false)
        override fun putString(key: String, value: String) { prefs.edit().putString(key, value).apply() }
        override fun putInt(key: String, value: Int) { prefs.edit().putInt(key, value).apply() }
        override fun putBoolean(key: String, value: Boolean) { prefs.edit().putBoolean(key, value).apply() }
    }
    private val promptPolicy = RiderNamePromptPolicy(store)
    private fun effectiveName() = RiderName.effective(
        prefs.getString(RiderName.KEY_NAME, null), "Android", deviceUid,
        prefs.getBoolean(RiderName.KEY_COLLISION, false))
    private var localName = effectiveName()
    private var namePendingApply = false
    /** Nombre automático sugerido (Android-XXXX) para la pregunta "¿Cuál es tu nombre?". */
    val suggestedRiderName: String get() = RiderName.automatic("Android", deviceUid)
    var showNamePrompt by mutableStateOf(false); private set
    /** Pide el nombre si corresponde (máx. 2 veces). No bloquea el audio. */
    fun checkNamePrompt(trigger: RiderNamePromptPolicy.Trigger) {
        if (showNamePrompt || !promptPolicy.shouldPrompt(trigger)) return
        promptPolicy.markShown()
        showNamePrompt = true
    }
    fun submitNamePrompt(name: String) {
        showNamePrompt = false
        if (promptPolicy.save(name)) applyRiderName(name)
    }
    fun skipNamePrompt() { showNamePrompt = false }
    private fun rebuildTransportForName() {
        namePendingApply = false
        localName = effectiveName()
        transport = LocalNetworkTransport(appContext, localName)
        wire()
    }

    private val audio = AudioIO()
    private var transport = LocalNetworkTransport(appContext, localName)

    // Estado para Compose.
    var riderName by mutableStateOf(prefs.getString("riderName", "") ?: ""); private set
    var isRunning by mutableStateOf(false); private set
    var state by mutableStateOf(TransportState.NOT_CONNECTED); private set
    var peerName by mutableStateOf<String?>(null); private set
    var isTransmitting by mutableStateOf(false); private set
    var inputLevel by mutableStateOf(0f); private set
    var events by mutableStateOf(listOf<String>()); private set

    // --- Pickup y dispositivos cercanos ---

    /** Dispositivos vistos por NSD que aún no están conectados (botón "Conectar"). */
    var nearby by mutableStateOf(listOf<String>()); private set
    /** Aviso visible "X quiere conectarse" (se borra solo). */
    var pickupNotice by mutableStateOf<String?>(null); private set
    private val lastPickup = HashMap<String, Long>()
    private val uiHandler = android.os.Handler(android.os.Looper.getMainLooper())
    private val clearPickup = Runnable { pickupNotice = null }

    /**
     * Conecta a un dispositivo cercano y le manda un pickup ("X quiere conectarse").
     * El otro lado suena un timbre suave y conecta de vuelta. Retrocompatible: las
     * apps viejas descartan el tipo de canal desconocido.
     */
    fun connectToNearby(name: String) {
        if (!isRunning) return
        val plain = com.motobridge.android.net.VoiceChannel.wrapPickup(
            localName, com.motobridge.android.net.VoiceChannel.idFor(name))
        val toSend = if (meshEnabled) mesh.wrapOutgoing(plain) else plain
        transport.connectTo(name, toSend)
    }

    /** Pickup recibido: aviso visual + timbre suave. La conexión de vuelta ya existe:
     *  UDP agrega al emisor como peer al recibir su paquete. */
    private fun handlePickup(from: String) {
        uiHandler.post {
            val now = System.currentTimeMillis()
            if (now - (lastPickup[from] ?: 0L) < 8000) return@post
            lastPickup[from] = now
            pickupNotice = "$from quiere conectarse"
            events = (listOf(timestamp() + " · 📞 $from quiere conectarse") + events).take(12)
            if (isRunning) com.motobridge.android.audio.ChimePlayer.play(
                com.motobridge.android.audio.ChimePlayer.Kind.PICKUP)
            uiHandler.removeCallbacks(clearPickup)
            uiHandler.postDelayed(clearPickup, 6000)
        }
    }

    /** Consejo de conexión cuando el bridge corre pero no hay riders conectados. */
    val connectionHint: String
        get() {
            val peers = peerName?.split(",")?.map { it.trim() }?.filter { it.isNotBlank() } ?: emptyList()
            if (!isRunning || peers.isNotEmpty() || internetPeerNames.isNotEmpty()) return ""
            return "Buscando riders… Todos deben estar en la MISMA red WiFi (o el mismo hotspot) con el bridge iniciado. Para incluir iPhones, uno debe activar el modo Puente."
        }

    // Estado observable para los sliders de Compose.
    var micGain by mutableStateOf(1.5f)   // baja por defecto: evita saturar y meter gis
        private set
    var speakerGain by mutableStateOf(1.0f)
        private set
    var noiseGate by mutableStateOf(0.015f)
        private set

    /** Codec con el que ENVIO (PCM por defecto, persistido). Recibo PCM, Opus y ADPCM segun el byte de cada paquete.
     *  Las apps anteriores a ADPCM no entienden 0x02 (PROTOCOL.md). */
    var audioCodec by mutableStateOf(AudioCodecChoice.fromId(prefs.getString("audioCodec", null)))
        private set
    /** Aviso si el codec elegido no se pudo crear y se envia PCM (el selector sigue mostrando la eleccion). */
    var audioCodecNotice by mutableStateOf<String?>(null)
        private set
    /** Ahorro de datos: solo enviar audio cuando hablas. Activado por defecto; no aplica en walkie. */
    var dataSaver by mutableStateOf(prefs.getBoolean("dataSaver", true))
        private set
    /** true mientras mi voz se esta enviando (voz detectada + hangover). */
    var voiceTransmitting by mutableStateOf(false)
        private set
    /** "Escucha profunda": 5 min sin voz de nadie (presencia por internet cada 8 s). */
    var deepListening by mutableStateOf(false)
        private set
    /** Audio enviado/recibido en esta sesion (bytes de aplicacion, sin presencia ni cabeceras IP/UDP). */
    var sessionAudioBytesSent by mutableStateOf(0L)
        private set
    var sessionAudioBytesReceived by mutableStateOf(0L)
        private set
    private val sessionSentRaw = java.util.concurrent.atomic.AtomicLong()
    private val sessionReceivedRaw = java.util.concurrent.atomic.AtomicLong()
    private val listenMode = ListenMode()
    private var lastInternetPresenceAt = 0L
    // --- Diagnostico de codec (se refresca con el ciclo de 1 s) ---
    /** "Envias: Opus · 55 B/trama" (o "Envias: nada aun"). */
    var sentCodecText by mutableStateOf("Envias: nada aun")
        private set
    /** Por emisor: codec recibido, tramas decodificadas y fallos. */
    var riderCodecStats by mutableStateOf(listOf<Pair<String, com.motobridge.android.audio.CodecStats>>())
        private set
    /** Avisos visibles: rider con codec desconocido para este telefono; Opus recibido sin decodificador en este equipo. */
    var codecWarnings by mutableStateOf(listOf<String>())
        private set
    private fun refreshCodecDiagnostics() {
        val id = audio.lastSentCodecId
        val text = if (id < 0) "Envias: nada aun"
            else "Envias: ${com.motobridge.android.audio.CodecNames.of(id)} · ${audio.lastSentFrameBytes} B/trama"
        if (sentCodecText != text) sentCodecText = text
        val snap = audio.receiver.snapshot().map { (k, v) -> (if (k.startsWith("i:")) "internet " + k.drop(2) else k) to v }.sortedBy { it.first }
        if (snap != riderCodecStats) riderCodecStats = snap
        val warns = ArrayList<String>()
        snap.filter { it.second.unknownCodec }.forEach {
            warns.add("${it.first} manda un codec que este telefono no entiende (version vieja o mas nueva de la app). Su audio no se oye.")
        }
        if (audio.receiver.opusMissingHit) warns.add("Un rider manda Opus y este equipo no tiene decodificador Opus: su audio no se oye. Pidele PCM o ADPCM.")
        if (warns != codecWarnings) codecWarnings = warns
    }
    fun updateAudioCodec(choice: AudioCodecChoice) {
        audioCodec = choice
        prefs.edit().putString("audioCodec", choice.id).apply()
        applyAudioCodec()
    }
    private fun applyAudioCodec() {
        val ok = audio.setCodec(audioCodec)
        audioCodecNotice = if (ok) null else "Opus no esta disponible en este equipo: se envia PCM."
    }
    fun updateDataSaver(on: Boolean) {
        dataSaver = on
        prefs.edit().putBoolean("dataSaver", on).apply()
        applyDataSaver()
    }
    private fun applyDataSaver() {
        audio.dataSaverEnabled = dataSaver && !walkieMode
        if (!dataSaver) { deepListening = false; pathSelector.deepListen = false }
    }
    private fun refreshDeepListen() {
        val deep = dataSaver && !walkieMode && listenMode.isDeep
        pathSelector.deepListen = deep
        if (deepListening != deep) {
            uiHandler.post { deepListening = deep }
            if (!deep) lastInternetPresenceAt = 0L   // al salir, la presencia vuelve a 2 s ya
        }
    }

    /** Modo "Música + intercom automático": mientras nadie habla, se libera el
     *  micrófono para que Spotify/CarPlay suene a todo volumen; al hablar tú o
     *  llegar voz de un rider, se abre el intercom (la música baja) y al cesar
     *  la voz vuelve la música. */
    var autoMusicMode by mutableStateOf(prefs.getBoolean("autoMusicMode", false))
        private set
    fun updateAutoMusicMode(on: Boolean) {
        if (autoMusicMode == on) return
        autoMusicMode = on
        prefs.edit().putBoolean("autoMusicMode", on).apply()
        if (isRunning) { stop(); android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({ gate.runIfActive { start() } }, 400) }
    }

    /** Destino de salida elegido manualmente: cascos (intercom) o bocinas (música). */
    var outputTarget by mutableStateOf(prefs.getString("outputTarget", "headset") ?: "headset")
        private set

    /** Modo Walkie-Talkie: usa el ALTAVOZ y micrófono del propio teléfono, en
     *  manos libres (sin audífonos). Pensado para campismo, cuevas y emergencias.
     *  El AEC del sistema reduce el eco; igual conviene turnarse para hablar. */
    var walkieMode by mutableStateOf(prefs.getBoolean("walkieMode", false))
        private set
    fun updateWalkieMode(on: Boolean) {
        if (walkieMode == on) return
        walkieMode = on
        prefs.edit().putBoolean("walkieMode", on).apply()
        applyDataSaver()   // el walkie sigue como hoy: sin gate de voz
        if (isRunning) {
            if (on) {
                routeToSpeakerphone(); audio.start(); updateTransmitting(true)
            } else {
                // Vuelve al comportamiento normal según la salida elegida.
                updateTransmitting(false)
                if (outputTarget == "speakers") { audio.stop(); routeToMedia() }
                else { routeToHeadset(); audio.start() }
            }
        }
    }

    /** Enruta al ALTAVOZ del teléfono (speakerphone) con el micrófono del teléfono. */
    private fun routeToSpeakerphone() {
        try {
            audioManager.mode = android.media.AudioManager.MODE_IN_COMMUNICATION
            if (android.os.Build.VERSION.SDK_INT >= 31) {
                val spk = audioManager.availableCommunicationDevices.firstOrNull {
                    it.type == android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                }
                if (spk != null) audioManager.setCommunicationDevice(spk)
            } else {
                @Suppress("DEPRECATION")
                audioManager.isSpeakerphoneOn = true
            }
        } catch (_: Exception) {}
    }

    /** Cambia la salida. Bocinas = libera mic (música por A2DP/CarPlay).
     *  Cascos = intercom por el audífono/Hysnox (HFP/SCO). */
    fun setOutput(target: String) {
        if (outputTarget == target) return
        outputTarget = target
        prefs.edit().putString("outputTarget", target).apply()
        if (!isRunning || autoMusicMode) return
        if (target == "speakers") { audio.stop(); routeToMedia() }
        else { routeToHeadset(); audio.start() }
    }

    /** Enruta al audífono/Hysnox (HFP): modo comunicación + SCO. */
    private fun routeToHeadset() {
        try {
            audioManager.mode = android.media.AudioManager.MODE_IN_COMMUNICATION
            if (android.os.Build.VERSION.SDK_INT >= 31) {
                val dev = audioManager.availableCommunicationDevices.firstOrNull {
                    it.type == android.media.AudioDeviceInfo.TYPE_BLUETOOTH_SCO
                }
                if (dev != null) audioManager.setCommunicationDevice(dev)
            } else {
                @Suppress("DEPRECATION")
                audioManager.startBluetoothSco()
                @Suppress("DEPRECATION")
                audioManager.isBluetoothScoOn = true
            }
        } catch (_: Exception) {}
    }

    /** Enruta a media (A2DP/CarPlay): modo normal, sin SCO. */
    private fun routeToMedia() {
        try {
            if (android.os.Build.VERSION.SDK_INT >= 31) {
                audioManager.clearCommunicationDevice()
            } else {
                @Suppress("DEPRECATION")
                audioManager.isBluetoothScoOn = false
                @Suppress("DEPRECATION")
                audioManager.stopBluetoothSco()
            }
            audioManager.mode = android.media.AudioManager.MODE_NORMAL
        } catch (_: Exception) {}
    }

    fun toggleOutput() { setOutput(if (outputTarget == "headset") "speakers" else "headset") }

    /** Estado visible del botón play/pausa. */
    var musicPlaying by mutableStateOf(false)
        private set

    /** Play/Pausa de la música (Spotify/YT Music/etc.) sin salir de la app.
     *  Envía la tecla multimedia PLAY_PAUSE al reproductor activo del sistema. */
    fun toggleMusic() {
        try {
            val down = android.view.KeyEvent(android.view.KeyEvent.ACTION_DOWN,
                android.view.KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE)
            val up = android.view.KeyEvent(android.view.KeyEvent.ACTION_UP,
                android.view.KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE)
            audioManager.dispatchMediaKeyEvent(down)
            audioManager.dispatchMediaKeyEvent(up)
            musicPlaying = !musicPlaying
        } catch (_: Exception) {}
    }

    // Conmutador música/voz.
    private enum class AudioFocusState { MUSIC, VOICE }
    private var audioFocus = AudioFocusState.MUSIC
    private var lastVoiceActivity = 0L
    private val voiceHangoverMs = 1500L
    private var focusHandler: android.os.Handler? = null
    private var focusRunnable: Runnable? = null

    fun updateMicGain(v: Float) { micGain = v; audio.captureGain = v }
    fun updateSpeakerGain(v: Float) { speakerGain = v; audio.outputGain = v }
    fun updateNoiseGate(v: Float) { noiseGate = v; audio.gateThreshold = v }

    // Radar de riders (LED por saltos). altitudeMeters/batteryPercent llegan
    // solo en latidos de Modo Rescate (null si el otro no los envía).
    data class RiderSignal(
        val name: String,
        var hops: Int,
        var lastSeen: Long,
        var altitudeMeters: Double? = null,
        var batteryPercent: Int? = null,
        /** Con internet activo: "Cerca" o "Internet". null = n/d. */
        val path: String? = null,
    ) {
        enum class Level { NEAR, FAR, LOST }
        fun level(): Level {
            val age = System.currentTimeMillis() - lastSeen
            if (age > 7000) return Level.LOST
            return if (hops <= 1) Level.NEAR else Level.FAR
        }
    }
    var riderSignals by mutableStateOf<List<RiderSignal>>(emptyList())
        private set
    private var presenceHandler: android.os.Handler? = null
    private var presenceRunnable: Runnable? = null

    private fun noteRiderSeen(name: String, hops: Int,
                             altitudeMeters: Double? = null, batteryPercent: Int? = null) {
        if (name == localName) return
        val list = riderSignals.toMutableList()
        val idx = list.indexOfFirst { it.name == name }
        if (idx >= 0) {
            list[idx].hops = hops; list[idx].lastSeen = System.currentTimeMillis()
            if (altitudeMeters != null) list[idx].altitudeMeters = altitudeMeters
            if (batteryPercent != null) list[idx].batteryPercent = batteryPercent
        } else {
            list.add(RiderSignal(name, hops, System.currentTimeMillis(), altitudeMeters, batteryPercent))
        }
        riderSignals = list
    }

    /** Capacidades por vecino/origen (spec protocol-capabilities-baseline). */
    val capabilities = com.motobridge.android.net.CapabilityTable()
    /** Peers legacy (sin PV) vistos en 14 días. Solo local; se muestra en el log. */
    private val legacyPeers = com.motobridge.android.net.LegacyPeerCounter(
        initial = prefs.getString("legacyPeerSightings", "").orEmpty().split(";")
            .mapNotNull { e -> e.lastIndexOf('|').takeIf { it > 0 }?.let { e.substring(0, it) to (e.substring(it + 1).toLongOrNull() ?: return@let null) } }
            .toMap(),
        save = { m -> prefs.edit().putString("legacyPeerSightings", m.entries.joinToString(";") { "${it.key.replace(";", "").replace("|", "")}|${it.value}" }).apply() }
    )
    private var presenceOversizeCount = 0
    private fun sendPresence(toInternet: Boolean = true) {
        if (!isRunning || localName.isBlank()) return
        var text = localName
        if (rescueMode) {
            rescueSensors.relativeAltitudeMeters?.let { text += "\nALT=${String.format("%.2f", it)}" }
            currentBatteryPercent()?.let { text += "\nBAT=$it" }
        }
        text += "\n" + com.motobridge.android.net.PresenceCodec.capabilityLines(mesh.localOriginId)
        val payload = text.toByteArray(Charsets.UTF_8)
        val channeled = com.motobridge.android.net.VoiceChannel.wrap(payload, com.motobridge.android.net.VoiceChannel.PRESENCE, 0)
        val toSend = if (meshEnabled) mesh.wrapOutgoing(channeled) else channeled
        sendOut(toSend, alwaysSend = true, toInternet = toInternet)   // la presencia siempre sale por internet (mínima)
    }

    // MARK: Modo Rescate (localizar persona atrapada sin GPS)

    /** Sensores del teléfono: barómetro (altura/pisos) + brújula. */
    val rescueSensors = RescueSensors(appContext)

    /** ¿Está activo el Modo Rescate? Al activarse, el latido de presencia incluye
     *  la altura barométrica y la batería, y se arrancan los sensores. */
    var rescueMode by mutableStateOf(prefs.getBoolean("rescueMode", false))
        private set
    fun updateRescueMode(on: Boolean) {
        if (rescueMode == on) return
        rescueMode = on
        prefs.edit().putBoolean("rescueMode", on).apply()
        if (on) {
            rescueSensors.onUpdate = { riderSignals = riderSignals.toList() }
            rescueSensors.start()
        } else {
            rescueSensors.stop()
        }
    }

    /** Batería del propio teléfono (0–100), o null si no se sabe. */
    private fun currentBatteryPercent(): Int? {
        val bm = appContext.getSystemService(Context.BATTERY_SERVICE) as? android.os.BatteryManager
        val lvl = bm?.getIntProperty(android.os.BatteryManager.BATTERY_PROPERTY_CAPACITY) ?: return null
        return if (lvl in 0..100) lvl else null
    }

    /** Diferencia de ALTURA en metros entre OTRA persona y yo, con signo.
     *  Positivo = la otra persona está ARRIBA; negativo = ABAJO. null si falta dato. */
    fun metersTo(sig: RiderSignal): Double? {
        val theirAlt = sig.altitudeMeters ?: return null
        val myAlt = rescueSensors.relativeAltitudeMeters ?: return null
        return theirAlt - myAlt
    }

    /** Diferencia de PISOS entre OTRA persona y yo, con signo. */
    fun floorsTo(sig: RiderSignal): Int? {
        val m = metersTo(sig) ?: return null
        return RescueSensors.floorsFrom(m)
    }

    private fun startPresenceTimer() {
        stopPresenceTimer()
        val h = android.os.Handler(android.os.Looper.getMainLooper())
        presenceHandler = h
        var tick = 0
        // Presencia local cada 1 s (la cercanía se pierde a 1.5 s); a internet cada 2 s como antes.
        val r = object : Runnable {
            override fun run() {
                if (!isRunning) return
                tick++
                refreshDeepListen()
                // Internet: cada 2 s (cada 8 s en escucha profunda); la local sigue cada 1 s.
                val interval = if (deepListening) ListenMode.DEEP_INTERNET_PRESENCE_MS else ListenMode.NORMAL_INTERNET_PRESENCE_MS
                val nowMs = System.currentTimeMillis()
                val due = nowMs - lastInternetPresenceAt >= interval - 100
                if (due) lastInternetPresenceAt = nowMs
                sendPresence(toInternet = due)
                refreshInternetPathsAndUsage()
                riderSignals = riderSignals.toList() // refresca para recalcular LED
                h.postDelayed(this, 1000)
            }
        }
        presenceRunnable = r
        h.postDelayed(r, 1000)
    }
    private fun stopPresenceTimer() {
        presenceRunnable?.let { presenceHandler?.removeCallbacks(it) }
        presenceRunnable = null; presenceHandler = null
        riderSignals = emptyList()
    }

    /** Relay de malla para extender alcance (compatible con iOS). */
    private val mesh = com.motobridge.android.net.MeshRelay()
    // Desactivado por defecto: solo útil con 3+ motos. Debe estar igual en todos.
    var meshEnabled by mutableStateOf(false)
        private set
    fun updateMesh(on: Boolean) { meshEnabled = on }

    init {
        shared = this
        wire()
        initTTS() // aviso por voz al conectar riders
        // PCM por defecto; el codec de envio se elige en Ajustes (selector persistido).
        applyAudioCodec()
        applyDataSaver()
        audio.onVoiceStateChange = { active ->
            if (active) { listenMode.noteVoice(); refreshDeepListen() }
            uiHandler.post { voiceTransmitting = active }
        }
        audio.onCaptured = { bytes, len ->
            listenMode.noteVoice()
            sessionSentRaw.addAndGet(len.toLong())
            val raw = if (bytes.size == len) bytes else bytes.copyOf(len)
            val channeled = if (channelType == com.motobridge.android.net.VoiceChannel.SUBGROUP && activeSubgroupTargets.isNotEmpty()) {
                // Voz dirigida a un subgrupo de riders elegidos.
                com.motobridge.android.net.VoiceChannel.wrapSubgroup(raw, activeSubgroupTargets, false)
            } else {
                // En alarma, el targetId transporta MI id de nombre. En privado, el id del destinatario.
                val target = if (channelType == com.motobridge.android.net.VoiceChannel.ALARM) myNameId else privateTargetId
                com.motobridge.android.net.VoiceChannel.wrap(raw, channelType, target)
            }
            val toSend = if (meshEnabled) mesh.wrapOutgoing(channeled) else channeled
            sendOut(toSend)
        }
        audio.onLevel = { level -> inputLevel = level }
    }

    /** Voz (grupo, privado, alarma, subgrupo) o audio crudo sin cabecera de canal. */
    private fun isVoiceFrame(data: ByteArray): Boolean {
        val m = com.motobridge.android.net.VoiceChannel.unwrap(data) ?: return true
        return when (m.type) {
            com.motobridge.android.net.VoiceChannel.GROUP, com.motobridge.android.net.VoiceChannel.PRIVATE,
            com.motobridge.android.net.VoiceChannel.ALARM, com.motobridge.android.net.VoiceChannel.SUBGROUP -> true
            else -> false
        }
    }
    /** origen que cada vecino local anunció en su presencia (para atribuir su audio sin malla) */
    private val localNeighborOrigins = java.util.concurrent.ConcurrentHashMap<String, Int>()
    /** Audio recibido por un camino local: confirma el origen (cabecera de malla o presencia del vecino). */
    private fun noteLocalVoice(payload: ByteArray, meshOrigin: Int?, peerId: String) {
        if (!isVoiceFrame(payload)) return
        val o = meshOrigin ?: localNeighborOrigins[peerId] ?: return
        if (o != mesh.localOriginId) pathSelector.noteLocalAudio(o)
    }
    private fun wire() {
        transport.onAudio = { peerId, packet ->
            if (meshEnabled) {
                val inc = mesh.processIncoming(packet)
                if (inc != null) {
                    // El audio recibido por el camino local también refresca la cercanía de su origen.
                    if (inc.origin != mesh.localOriginId) pathSelector.noteLocal(inc.origin)
                    noteLocalVoice(inc.payload, inc.origin, peerId)
                    if (inc.isNew) playChanneled(peerId, inc.payload, inc.hops)
                    if (peerName != null && peerName!!.contains(",")) {
                        inc.relay?.let { transport.sendAudio(it, it.size) }
                    }
                }
            } else {
                noteLocalVoice(packet, null, peerId)
                playChanneled(peerId, packet, 0)
            }
        }
        transport.onState = { s -> state = s }
        transport.onNearby = { list -> uiHandler.post { nearby = list } }
        transport.onPeer = { name ->
            // Detectar riders nuevos para notificar quién se conectó.
            val newSet = name?.split(",")?.map { it.trim() }?.filter { it.isNotBlank() }?.toSet() ?: emptySet()
            val added = newSet - knownPeers
            // Si ya había gente y llega alguien nuevo: timbre suave (además de la voz).
            if (added.isNotEmpty() && knownPeers.isNotEmpty() && isRunning) {
                com.motobridge.android.audio.ChimePlayer.play(com.motobridge.android.audio.ChimePlayer.Kind.CONNECTED)
            }
            for (r in added) notifyRiderConnected(r)
            // Modo intercom: al conectar el primer rider, abrir el micrófono solo.
            if (autoIntercom && knownPeers.isEmpty() && newSet.isNotEmpty()) {
                updateTransmitting(true)
            }
            if (RiderName.collides(localName, newSet) && !prefs.getBoolean(RiderName.KEY_COLLISION, false)) {
                // Otro peer con mi mismo nombre: sufijo del UID al reiniciar el transporte.
                prefs.edit().putBoolean(RiderName.KEY_COLLISION, true).apply()
                namePendingApply = true
            }
            localPeerNames = newSet
            retainCapabilityNeighbors()
            peerName = name
            // Radar: sembrar con los peers conectados (verde). El presence refina saltos.
            for (r in newSet) noteRiderSeen(r, 0)
            riderSignals = riderSignals.filter { newSet.contains(it.name) || internetPeerNames.contains(it.name) }
        }
        transport.onEvent = { line ->
            events = (listOf(timestamp() + " · " + line) + events).take(12)
        }
    }


    // MARK: - Internet (relay)

    /**
     * Envía a la red local y, si está activo, al relay de internet solo si algún miembro del
     * grupo no se alcanza por el camino local. La presencia (alwaysSend) siempre sale.
     */
    private fun sendOut(toSend: ByteArray, alwaysSend: Boolean = false, toInternet: Boolean = true) {
        transport.sendAudio(toSend, toSend.size)
        if (!toInternet) return
        val t = internetTransport ?: return
        if (alwaysSend || pathSelector.shouldSendInternet(internetRosterCount)) t.sendAudio(toSend, toSend.size)
    }
    /** Actualiza "Cerca"/"Internet" por rider y los datos usados. Corre en main cada 2 s. */
    private fun refreshInternetPathsAndUsage() {
        riderSignals = riderSignals.map { sig ->
            var label: String? = null
            val origin = riderOrigins[sig.name]
            if (internetEnabled && origin != null) {
                label = if (pathSelector.isMember(origin)) {
                    if (pathSelector.path(origin) == InternetPathSelector.Path.LOCAL) "Cerca" else "Internet"
                } else if (pathSelector.isActiveLocal(origin)) "Cerca" else null
            }
            if (sig.path == label) sig else sig.copy(path = label)
        }
        val stats = pathSelector.audioStats()
        val rows = riderOrigins.mapNotNull { (name, origin) ->
            val st = stats[origin] ?: return@mapNotNull null
            if (st.local + st.internet + st.duplicatesDropped == 0) null else RiderAudioStats(name, st.local, st.internet, st.duplicatesDropped)
        }.sortedBy { it.name }
        if (rows != riderAudioStats) {
            riderAudioStats = rows
            rows.forEach { android.util.Log.i("BridgeController", "Audio por camino: ${it.name} local=${it.local} internet=${it.internet} duplicados=${it.duplicates}") }
        }
        refreshCodecDiagnostics()
        if (sessionAudioBytesSent != sessionSentRaw.get()) sessionAudioBytesSent = sessionSentRaw.get()
        if (sessionAudioBytesReceived != sessionReceivedRaw.get()) sessionAudioBytesReceived = sessionReceivedRaw.get()
        val t = internetTransport
        val sent = internetUsageBase.first + (t?.dataSent ?: 0L)
        val received = internetUsageBase.second + (t?.dataReceived ?: 0L)
        if (internetBytesSent != sent) internetBytesSent = sent
        if (internetBytesReceived != received) internetBytesReceived = received
    }

    private var internetTransport: InternetTransport? = null
    private var internetWatcher: InternetNetworkWatcher? = null
    /** Orígenes oídos por la red local (regla R: la red local gana por origen). */
    private val pathSelector = InternetPathSelector()
    /** Riders que el relay reporta en el grupo (sin mí). Se lee desde hilos de audio. */
    @Volatile private var internetRosterCount = 0
    /** Origen (ID= de la presencia) por nombre de rider. */
    private val riderOrigins = java.util.concurrent.ConcurrentHashMap<String, Int>()
    /** Datos usados por internet en esta sesión (con cabeceras IP/UDP estimadas). */
    var internetBytesSent by mutableStateOf(0L); private set
    var internetBytesReceived by mutableStateOf(0L); private set
    private var internetUsageBase = Pair(0L, 0L)
    private val internetNeighborIds = java.util.Collections.synchronizedSet(HashSet<String>())
    private var internetCodeInvalid by mutableStateOf(false)
    private var internetApplyRunnable: Runnable? = null

    /** "Conectar por internet": apagado por defecto. Sin cifrado de extremo a extremo. */
    var internetEnabled by mutableStateOf(prefs.getBoolean("internetEnabled", false)); private set
    var internetServer by mutableStateOf(InternetEndpoint.migratedSaved(prefs.getString("internetServer", "") ?: "")); private set
    var internetGroupCode by mutableStateOf(prefs.getString("internetGroupCode", "") ?: ""); private set
    var internetState by mutableStateOf(TransportState.NOT_CONNECTED); private set
    var internetLatencyMs by mutableStateOf<Int?>(null); private set
    var internetPeers by mutableStateOf<List<String>>(emptyList()); private set
    /** Paquetes de internet descartados porque ese rider se oye por la red local. */
    var internetDuplicatesDropped by mutableStateOf(0); private set
    /** Audio recibido por rider y camino (local / internet) y duplicados descartados. */
    data class RiderAudioStats(val name: String, val local: Int, val internet: Int, val duplicates: Int)
    var riderAudioStats by mutableStateOf<List<RiderAudioStats>>(emptyList()); private set

    fun updateInternetEnabled(on: Boolean) {
        internetEnabled = on
        prefs.edit().putBoolean("internetEnabled", on).apply()
        applyInternetTransport()
    }

    fun updateInternetServer(text: String) {
        internetServer = text
        prefs.edit().putString("internetServer", text).apply()
        scheduleInternetApply()
    }

    fun updateInternetGroupCode(text: String) {
        val code = InternetEndpoint.extractCode(text)
        internetGroupCode = code
        prefs.edit().putString("internetGroupCode", code).apply()
        scheduleInternetApply()
    }

    /** Texto de Ajustes: esperar 1 s a que termine de escribir (el relay limita los REGISTER). */
    private fun scheduleInternetApply() {
        internetApplyRunnable?.let { uiHandler.removeCallbacks(it) }
        val r = Runnable { applyInternetTransport() }
        internetApplyRunnable = r
        uiHandler.postDelayed(r, 1000)
    }

    private fun internetConfigValid() =
        InternetEndpoint.resolve(internetServer) != null && internetGroupCode.trim().isNotEmpty()

    private fun applyInternetTransport() {
        internetApplyRunnable?.let { uiHandler.removeCallbacks(it) }
        internetApplyRunnable = null
        internetWatcher?.stop(); internetWatcher = null
        internetTransport?.let { old ->
            internetUsageBase = Pair(internetUsageBase.first + old.dataSent, internetUsageBase.second + old.dataReceived)
            old.onState = null; old.onPeers = null; old.onAudio = null
            old.onEvent = null; old.onLatency = null; old.onInvalidGroup = null
            old.stop()
        }
        internetTransport = null
        internetCodeInvalid = false
        internetState = TransportState.NOT_CONNECTED
        internetLatencyMs = null
        internetPeers = emptyList()
        internetPeerNames = emptySet()
        internetNeighborIds.clear()
        retainCapabilityNeighbors()
        pathSelector.removeAll()
        internetRosterCount = 0
        val ep = InternetEndpoint.resolve(internetServer)
        val code = internetGroupCode.trim()
        if (internetEnabled && isRunning && ep != null && code.isNotEmpty()) {
            val t = InternetTransport(ep.host, ep.port, code, deviceUid, localName, mesh.localOriginId)
            wireInternetTransport(t)
            internetTransport = t
            t.start()
            internetWatcher = InternetNetworkWatcher(appContext,
                onAvailable = { sig -> t.onNetworkAvailable(sig) },
                onLost = { t.onNetworkLost() }).also { it.start() }
        }
    }

    /** Estado del enlace por internet para la UI ("" si está apagado). */
    val internetStatusText: String
        get() {
            if (!internetEnabled) return ""
            return when {
                !internetConfigValid() -> "Internet: falta servidor (host:puerto) o código"
                internetCodeInvalid -> "Internet: Código no válido"
                !isRunning -> "Internet: se conecta al iniciar el bridge"
                else -> when (internetState) {
                    TransportState.CONNECTED -> {
                        var t = "Internet: Conectado"
                        internetLatencyMs?.let { t += " · $it ms" }
                        t + " · ${internetPeers.size} rider${if (internetPeers.size == 1) "" else "s"}"
                    }
                    TransportState.CONNECTING -> "Internet: Conectando…"
                    TransportState.NOT_CONNECTED -> "Internet: Sin conexión"
                }
            }
        }

    private fun retainCapabilityNeighbors() {
        val ids = HashSet<String>(localPeerNames)
        synchronized(internetNeighborIds) { ids.addAll(internetNeighborIds) }
        capabilities.retainNeighbors(ids)
    }

    private fun wireInternetTransport(t: InternetTransport) {
        t.onAudio = { neighborId, data -> run handle@{
            val origin = neighborId.removePrefix("i:").toLongOrNull(16)?.toInt()
            origin?.let { pathSelector.noteInternet(it) }   // miembro del grupo de internet
            var payload = data
            var hops = 0
            var drop = false
            if (meshEnabled) {
                // Dedupe por originId+packetId; lo de internet nunca se reenvía (sin puente).
                val inc = mesh.processIncoming(data)
                if (inc == null) return@handle
                if (!inc.isNew) {
                    origin?.let { pathSelector.noteDuplicateDropped(it) }
                    uiHandler.post { internetDuplicatesDropped++ }
                    return@handle
                }
                payload = inc.payload; hops = inc.hops
            }
            if (origin != null) {
                if (isVoiceFrame(payload)) {
                    // La voz solo se descarta si ese origen entregó AUDIO por la red local hace ≤ 3 s.
                    // Que su presencia llegue por local no basta: sería descartar su único audio.
                    if (!pathSelector.acceptInternetAudio(origin)) drop = true
                } else if (pathSelector.isActiveLocal(origin)) drop = true   // presencia/texto duplicados
            }
            if (drop) {
                uiHandler.post { internetDuplicatesDropped++ }
            } else {
                internetNeighborIds.add(neighborId)
                playChanneled(neighborId, payload, hops)
            }
        } }
        t.onState = { s -> uiHandler.post { internetState = s } }
        t.onLatency = { ms -> uiHandler.post { internetLatencyMs = ms } }
        t.onInvalidGroup = { uiHandler.post { internetCodeInvalid = true } }
        t.onPeers = { names ->
            internetRosterCount = names.size
            uiHandler.post {
                val set = names.toSet()
                val added = set - knownPeers
                if (added.isNotEmpty() && knownPeers.isNotEmpty() && isRunning) {
                    com.motobridge.android.audio.ChimePlayer.play(com.motobridge.android.audio.ChimePlayer.Kind.CONNECTED)
                }
                for (r in added) notifyRiderConnected(r)
                if (autoIntercom && knownPeers.isEmpty() && set.isNotEmpty()) updateTransmitting(true)
                internetPeerNames = set
                internetPeers = names
                if (names.isEmpty()) internetNeighborIds.clear()
                retainCapabilityNeighbors()
                riderSignals = riderSignals.filter { localPeerNames.contains(it.name) || set.contains(it.name) }
            }
        }
        t.onEvent = { line ->
            uiHandler.post { events = (listOf(timestamp() + " · [Internet] " + line) + events).take(12) }
        }
    }

    private fun playChanneled(peerId: String, data: ByteArray, hops: Int = 0) {
        val msg = com.motobridge.android.net.VoiceChannel.unwrap(data)
        if (msg == null) { sessionReceivedRaw.addAndGet(data.size.toLong()); audio.playFrom(peerId, data); return }
        if (msg.type != com.motobridge.android.net.VoiceChannel.PRESENCE) sessionReceivedRaw.addAndGet(data.size.toLong())
        if (msg.type == com.motobridge.android.net.VoiceChannel.PRESENCE) {
            // Primera línea = nombre; en Modo Rescate trae ALT=/BAT= extra.
            when (val r = com.motobridge.android.net.PresenceCodec.parse(msg.audio)) {
                is com.motobridge.android.net.PresenceCodec.Result.Ok -> {
                    val info = r.parsed
                    capabilities.update(peerId, info, direct = hops == 0)
                    // Regla R: presencia por la red local marca ese origen como activo local.
                    if (!peerId.startsWith("i:")) info.originId?.let {
                        pathSelector.noteLocal(it.toInt()); localNeighborOrigins[peerId] = it.toInt()
                    }
                    info.originId?.let { riderOrigins[info.name] = it.toInt() }
                    if (info.isLegacy) {
                        val before = legacyPeers.count()
                        legacyPeers.noteLegacy(info.name)
                        val after = legacyPeers.count()
                        if (after != before) android.util.Log.i("BridgeController", "peers legacy (14 días): $after")
                    }
                    noteRiderSeen(info.name, hops, info.alt, info.bat)
                }
                is com.motobridge.android.net.PresenceCodec.Result.Oversize -> presenceOversizeCount++
                else -> {}
            }
            return
        }
        when (msg.type) {
            com.motobridge.android.net.VoiceChannel.PRIVATE ->
                if (msg.targetId == myNameId) { noteVoiceActivity(); audio.playFrom(peerId, msg.audio) }
            com.motobridge.android.net.VoiceChannel.ALARM -> {
                noteVoiceActivity()
                audio.playFrom(peerId, msg.audio)
                val now = System.currentTimeMillis()
                if (ttsReady && now - lastAlarmAnnounce > 4000) {
                    lastAlarmAnnounce = now
                    // Anunciar QUIÉN pide ayuda (targetId trae el id de nombre del emisor).
                    val who = nameForId(msg.targetId)
                    val text = if (who.isBlank()) "Emergencia. Un rider necesita ayuda"
                               else "Emergencia. $who necesita ayuda"
                    tts?.speak(text, android.speech.tts.TextToSpeech.QUEUE_ADD, null, "alarm-rx")
                }
            }
            com.motobridge.android.net.VoiceChannel.TEXT -> {
                // Mensaje escrito: privado solo si es para mí; 0 = grupo. Se lee por TTS.
                if (msg.targetId != 0 && msg.targetId != myNameId) return
                val text = String(msg.audio, Charsets.UTF_8)
                if (text.isNotEmpty() && ttsReady) {
                    val prefix = if (msg.targetId == 0) "Mensaje del grupo. " else "Mensaje privado. "
                    tts?.speak(prefix + text, android.speech.tts.TextToSpeech.QUEUE_ADD, null, "txt-rx")
                }
                sendAck()   // confirmar al emisor que lo recibí
            }
            com.motobridge.android.net.VoiceChannel.SUBGROUP -> {
                // Subgrupo: solo si mi nameId está en la lista de destinatarios.
                if (!msg.targets.contains(myNameId)) return
                if (msg.isText) {
                    val text = String(msg.audio, Charsets.UTF_8)
                    if (text.isNotEmpty() && ttsReady) {
                        tts?.speak("Mensaje de grupo privado. $text", android.speech.tts.TextToSpeech.QUEUE_ADD, null, "txt-rx")
                    }
                    sendAck()   // confirmar recibo del texto de subgrupo
                } else {
                    noteVoiceActivity(); audio.playFrom(peerId, msg.audio)
                }
            }
            com.motobridge.android.net.VoiceChannel.PICKUP -> {
                val who = String(msg.audio, Charsets.UTF_8)
                if ((msg.targetId == 0 || msg.targetId == myNameId) && who.isNotBlank()) handlePickup(who)
            }
            com.motobridge.android.net.VoiceChannel.ACK -> {
                // Acuse de recibo de un mensaje que YO envié.
                handleAck(msg.targetId)
            }
            else -> { noteVoiceActivity(); audio.playFrom(peerId, msg.audio) } // grupo: siempre
        }
    }

    private var localPeerNames: Set<String> = emptySet()
    private var internetPeerNames: Set<String> = emptySet()
    private val knownPeers: Set<String> get() = localPeerNames + internetPeerNames

    private var tts: android.speech.tts.TextToSpeech? = null
    private var ttsReady = false

    private fun initTTS() {
        if (tts != null) return
        tts = android.speech.tts.TextToSpeech(appContext) { status ->
            if (status == android.speech.tts.TextToSpeech.SUCCESS) {
                tts?.language = java.util.Locale("es", "MX")
                ttsReady = true
            }
        }
    }

    private val lastVibrate = mutableMapOf<String, Long>()

    /** Vibración corta al conectar un rider; una vez por rider (ignora reconexiones < 10 s). */
    private fun vibrateForRider(rider: String) {
        val now = android.os.SystemClock.elapsedRealtime()
        val last = lastVibrate[rider]
        if (last != null && now - last < 10_000) return
        lastVibrate[rider] = now
        try {
            val effect = android.os.VibrationEffect.createOneShot(200, android.os.VibrationEffect.DEFAULT_AMPLITUDE)
            if (Build.VERSION.SDK_INT >= 31) {
                val vm = appContext.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? android.os.VibratorManager
                vm?.defaultVibrator?.vibrate(effect)
            } else {
                @Suppress("DEPRECATION")
                val v = appContext.getSystemService(Context.VIBRATOR_SERVICE) as? android.os.Vibrator
                v?.vibrate(effect)
            }
        } catch (_: Exception) {}
    }

    private fun notifyRiderConnected(rider: String) {
        vibrateForRider(rider)
        // 1) Aviso por voz (se oye en el audífono/intercom, ideal para moto).
        try {
            if (ttsReady) {
                tts?.speak("$rider se conectó", android.speech.tts.TextToSpeech.QUEUE_ADD, null, "rider-$rider")
            }
        } catch (_: Exception) {}

        // 2) Notificación visual (por si estás mirando el teléfono).
        try {
            val nm = appContext.getSystemService(Context.NOTIFICATION_SERVICE) as android.app.NotificationManager
            val channelId = "monobridge_riders"
            if (android.os.Build.VERSION.SDK_INT >= 26) {
                val ch = android.app.NotificationChannel(channelId, "Riders conectados",
                    android.app.NotificationManager.IMPORTANCE_DEFAULT)
                nm.createNotificationChannel(ch)
            }
            val notif = androidx.core.app.NotificationCompat.Builder(appContext, channelId)
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setContentTitle("Rider conectado")
                .setContentText("$rider se unió al grupo")
                .setAutoCancel(true)
                .build()
            nm.notify(rider.hashCode(), notif)
        } catch (_: Exception) {}
    }

    /** Guarda el nombre del rider y recrea el transporte para aplicarlo (con el bridge detenido). */
    fun applyRiderName(name: String) {
        val clean = RiderName.sanitize(name)
        prefs.edit().putString(RiderName.KEY_NAME, clean).putBoolean(RiderName.KEY_COLLISION, false).apply()
        riderName = clean
        if (isRunning) { namePendingApply = true; return }  // se aplica al detener
        rebuildTransportForName()
    }

    private val gate = com.motobridge.android.audio.ShutdownGate()
    /** Boton de apagar: detiene TODO (NSD/UDP, internet, AudioRecord/AudioTrack, servicio en primer plano con sus
     *  WakeLock/WifiLock, temporizadores) y evita que algo lo reinicie. Idempotente; funciona aunque el bridge ya estuviera parado. */
    fun shutdown() {
        gate.shutDown()
        uiHandler.removeCallbacksAndMessages(null)   // pickup, reinicios diferidos, aplicar internet
        stop()
        // Por si el bridge ya estaba detenido o stop() no llego a todo: cada paso es idempotente.
        stopPresenceTimer(); stopFocusTimer()
        remote.stop()
        transport.stop()
        applyInternetTransport()
        audio.stop()
        try { tts?.shutdown() } catch (_: Exception) {}
        tts = null
        BridgeService.stop(appContext)
    }
    /** Apaga todo y termina el proceso (comportamiento previo de "Cerrar"). */
    fun shutdownAndExit() {
        shutdown()
        android.os.Process.killProcess(android.os.Process.myPid())
    }
    fun start() {
        if (isRunning || gate.isShutDown) return
        isRunning = true
        checkNamePrompt(RiderNamePromptPolicy.Trigger.BRIDGE_START)  // recordatorio; no espera
        // Servicio en primer plano: mantiene audio y red vivos con la pantalla
        // apagada (si no, Android suspende el proceso al dormir el teléfono).
        BridgeService.start(appContext)
        detectAudioQuality()
        transport.start()
        applyInternetTransport()
        if (walkieMode) {
            // Modo Walkie-Talkie: altavoz + micrófono del teléfono, manos libres.
            // Pensado para campismo, cuevas y emergencias (sin audífonos).
            routeToSpeakerphone()
            audio.start()
            updateTransmitting(true)
        } else if (autoMusicMode) {
            // Arrancar en reposo: micrófono liberado, música full. Se abre al hablar.
            audioFocus = AudioFocusState.MUSIC
            lastVoiceActivity = 0L
            startFocusTimer()
        } else if (outputTarget == "speakers") {
            // Salida a bocinas: no capturar mic, deja que la música suene por A2DP.
            routeToMedia()
        } else {
            routeToHeadset()
            audio.start()
        }
        remote.start()
        internetUsageBase = Pair(0L, 0L)
        sessionSentRaw.set(0); sessionReceivedRaw.set(0)
        startPresenceTimer()  // radar: latido de presencia
        if (rescueMode) {     // altímetro + brújula para rescate
            rescueSensors.onUpdate = { riderSignals = riderSignals.toList() }
            rescueSensors.start()
        }
    }

    fun stop() {
        if (!isRunning) return
        isRunning = false
        stopPresenceTimer()
        rescueSensors.stop()
        remote.stop()
        stopFocusTimer()
        audioFocus = AudioFocusState.MUSIC
        updateTransmitting(false)
        localPeerNames = emptySet()
        internetPeerNames = emptySet()
        transport.stop()
        applyInternetTransport()   // isRunning=false: detiene el transporte de internet
        audio.stop()
        routeToMedia() // restaurar modo normal al salir
        BridgeService.stop(appContext) // quitar servicio en primer plano
        if (namePendingApply) rebuildTransportForName()
    }

    /** Lee los botones multimedia del intercom (Hysnox) vía MediaSession:
     *  play/pause = hablar (toggle), next = bocinas, previous = cascos. */
    private val remote by lazy {
        com.motobridge.android.net.RemoteControlManager(appContext).apply {
            onToggle = {
                if (isRunning) android.os.Handler(android.os.Looper.getMainLooper()).post {
                    updateTransmitting(!isTransmitting)
                }
            }
            onNext = { android.os.Handler(android.os.Looper.getMainLooper()).post { setOutput("speakers") } }
            onPrevious = { android.os.Handler(android.os.Looper.getMainLooper()).post { setOutput("headset") } }
        }
    }

    /** Registra actividad de voz (mi mic o audio entrante) y, si estábamos en
     *  música, abre el intercom. */
    private fun noteVoiceActivity() {
        lastVoiceActivity = System.currentTimeMillis()
        listenMode.noteVoice()   // voz recibida: sale de escucha profunda al instante
        if (deepListening) refreshDeepListen()
        if (autoMusicMode && audioFocus == AudioFocusState.MUSIC) switchFocus(AudioFocusState.VOICE)
    }

    private fun startFocusTimer() {
        stopFocusTimer()
        if (!autoMusicMode) return
        val h = android.os.Handler(android.os.Looper.getMainLooper())
        focusHandler = h
        val r = object : Runnable {
            override fun run() {
                if (autoMusicMode && isRunning &&
                    audioFocus == AudioFocusState.VOICE && !isTransmitting &&
                    System.currentTimeMillis() - lastVoiceActivity > voiceHangoverMs) {
                    switchFocus(AudioFocusState.MUSIC)
                }
                if (isRunning) h.postDelayed(this, 300)
            }
        }
        focusRunnable = r
        h.postDelayed(r, 300)
    }

    private fun stopFocusTimer() {
        focusRunnable?.let { focusHandler?.removeCallbacks(it) }
        focusRunnable = null
        focusHandler = null
    }

    /** Alterna entre música (mic liberado, Spotify full) y voz (intercom activo). */
    private fun switchFocus(focus: AudioFocusState) {
        if (audioFocus == focus) return
        audioFocus = focus
        when (focus) {
            AudioFocusState.MUSIC -> audio.stop()   // libera mic → música full
            AudioFocusState.VOICE -> audio.start()  // abre intercom → música baja (ducking del sistema)
        }
    }

    /** Si true, al conectar un rider se abre el micrófono automáticamente
     *  (modo intercom manos libres, como una llamada). */
    var autoIntercom by mutableStateOf(true)
        private set
    fun updateAutoIntercom(on: Boolean) { autoIntercom = on }

    /** Calidad de audio detectada según el dispositivo conectado. */
    var detectedQuality by mutableStateOf("Estándar")
        private set

    /** ¿Se detectaron unas Ray-Ban Meta? (volumen bajo → sube ganancia). */
    var rayBanDetected by mutableStateOf(false)
        private set
    private var rayBanAutoBoosted = false

    // Canal de voz: grupo / privado / alarma.
    var channelType by mutableStateOf(com.motobridge.android.net.VoiceChannel.GROUP)
        private set
    var privatePeerName by mutableStateOf<String?>(null)
        private set
    private var privateTargetId = 0
    private val myNameId get() = com.motobridge.android.net.VoiceChannel.idFor(localName)

    /** Traduce un id de nombre (FNV-1a) al nombre visible de un rider conectado.
     *  Se usa en la alarma para anunciar quién pide ayuda. "" si no se reconoce. */
    private fun nameForId(id: Int): String {
        if (id == 0) return ""
        return knownPeers.firstOrNull { com.motobridge.android.net.VoiceChannel.idFor(it) == id } ?: ""
    }

    // Subgrupos (varios riders elegidos).
    data class Subgroup(val name: String, val members: List<String>)
    var subgroups by mutableStateOf(loadSubgroups())
        private set
    var activeSubgroupName by mutableStateOf<String?>(null)
        private set
    private var activeSubgroupTargets = IntArray(0)

    private fun loadSubgroups(): List<Subgroup> {
        val raw = prefs.getString("subgroups", null) ?: return emptyList()
        return try {
            val arr = org.json.JSONArray(raw)
            (0 until arr.length()).map { i ->
                val o = arr.getJSONObject(i)
                val mem = o.getJSONArray("members")
                Subgroup(o.getString("name"), (0 until mem.length()).map { mem.getString(it) })
            }
        } catch (_: Exception) { emptyList() }
    }
    private fun saveSubgroupsToPrefs() {
        val arr = org.json.JSONArray()
        for (sg in subgroups) {
            val o = org.json.JSONObject()
            o.put("name", sg.name)
            o.put("members", org.json.JSONArray(sg.members))
            arr.put(o)
        }
        prefs.edit().putString("subgroups", arr.toString()).apply()
    }

    fun saveSubgroup(name: String, members: List<String>) {
        val clean = name.trim()
        if (clean.isEmpty() || members.isEmpty()) return
        val list = subgroups.toMutableList()
        val idx = list.indexOfFirst { it.name == clean }
        if (idx >= 0) list[idx] = Subgroup(clean, members) else list.add(Subgroup(clean, members))
        subgroups = list
        saveSubgroupsToPrefs()
    }

    fun deleteSubgroup(name: String) {
        subgroups = subgroups.filter { it.name != name }
        if (activeSubgroupName == name) backToGroup()
        saveSubgroupsToPrefs()
    }

    fun startSubgroup(name: String) {
        val sg = subgroups.firstOrNull { it.name == name } ?: return
        activeSubgroupTargets = sg.members.map { com.motobridge.android.net.VoiceChannel.idFor(it) }.toIntArray()
        activeSubgroupName = name
        privatePeerName = null
        privateTargetId = 0
        channelType = com.motobridge.android.net.VoiceChannel.SUBGROUP
    }

    /** Texto a un subgrupo: todos sus miembros lo leen por voz. */
    fun sendTextToSubgroup(text: String, subgroup: String) {
        val clean = text.trim()
        val sg = subgroups.firstOrNull { it.name == subgroup } ?: return
        if (!isRunning || clean.isEmpty()) return
        val targets = sg.members.map { com.motobridge.android.net.VoiceChannel.idFor(it) }.toIntArray()
        val payload = clean.toByteArray(Charsets.UTF_8)
        val channeled = com.motobridge.android.net.VoiceChannel.wrapSubgroup(payload, targets, true)
        val toSend = if (meshEnabled) mesh.wrapOutgoing(channeled) else channeled
        sendOut(toSend)
        if (ttsReady) tts?.speak("Mensaje enviado al grupo $subgroup", android.speech.tts.TextToSpeech.QUEUE_ADD, null, "txt-tx")
    }

    fun startPrivate(peerName: String) {
        privateTargetId = com.motobridge.android.net.VoiceChannel.idFor(peerName)
        privatePeerName = peerName
        activeSubgroupName = null
        activeSubgroupTargets = IntArray(0)
        channelType = com.motobridge.android.net.VoiceChannel.PRIVATE
    }
    fun backToGroup() {
        channelType = com.motobridge.android.net.VoiceChannel.GROUP
        privatePeerName = null
        privateTargetId = 0
        activeSubgroupName = null
        activeSubgroupTargets = IntArray(0)
    }

    // Estado de entrega del último mensaje (acuse de recibo).
    var lastMessageDeliveredTo by mutableStateOf<List<String>>(emptyList())
        private set
    var lastMessageStatus by mutableStateOf("")
        private set

    /** Envía un mensaje ESCRITO que el receptor leerá por voz (TTS).
     *  privateTo = nombre del rider (null = a todo el grupo). */
    fun sendTextMessage(text: String, privateTo: String? = null) {
        val clean = text.trim()
        if (!isRunning || clean.isEmpty()) return
        val target = if (privateTo != null) com.motobridge.android.net.VoiceChannel.idFor(privateTo) else 0
        val payload = clean.toByteArray(Charsets.UTF_8)
        val channeled = com.motobridge.android.net.VoiceChannel.wrap(payload, com.motobridge.android.net.VoiceChannel.TEXT, target)
        val toSend = if (meshEnabled) mesh.wrapOutgoing(channeled) else channeled
        sendOut(toSend)
        lastMessageDeliveredTo = emptyList()
        lastMessageStatus = "Enviado · esperando confirmación…"
        val who = if (privateTo != null) "a $privateTo" else "al grupo"
        if (ttsReady) tts?.speak("Mensaje enviado $who", android.speech.tts.TextToSpeech.QUEUE_ADD, null, "txt-tx")
    }

    /** Envía un acuse de recibo al emisor (targetId = mi nameId). */
    private fun sendAck() {
        if (!isRunning) return
        val channeled = com.motobridge.android.net.VoiceChannel.wrap(ByteArray(0), com.motobridge.android.net.VoiceChannel.ACK, myNameId)
        val toSend = if (meshEnabled) mesh.wrapOutgoing(channeled) else channeled
        sendOut(toSend)
    }

    /** Procesa un acuse de recibo: marca que ese rider recibió el mensaje. */
    private fun handleAck(id: Int) {
        val name = nameForId(id)
        if (name.isBlank()) return
        android.os.Handler(android.os.Looper.getMainLooper()).post {
            if (!lastMessageDeliveredTo.contains(name)) {
                lastMessageDeliveredTo = lastMessageDeliveredTo + name
            }
            lastMessageStatus = "Entregado a " + lastMessageDeliveredTo.joinToString(", ") + " ✓"
        }
    }

    var alarmActive by mutableStateOf(false)
        private set
    private var lastAlarmAnnounce = 0L

    /** Envía alarma de emergencia a todo el grupo (~6s), abre mic y avisa por voz. */
    fun sendAlarm() {
        if (!isRunning) return
        channelType = com.motobridge.android.net.VoiceChannel.ALARM
        alarmActive = true
        updateTransmitting(true)
        if (ttsReady) tts?.speak("Alarma enviada", android.speech.tts.TextToSpeech.QUEUE_FLUSH, null, "alarm")
        android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
            updateTransmitting(false)
            alarmActive = false
            channelType = if (privatePeerName != null) com.motobridge.android.net.VoiceChannel.PRIVATE
                          else com.motobridge.android.net.VoiceChannel.GROUP
        }, 6000)
    }

    /** Detecta AirPods/Beats/audífonos buenos y ajusta el procesamiento. */
    fun detectAudioQuality() {
        try {
            val am = appContext.getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
            val devices = am.getDevices(android.media.AudioManager.GET_DEVICES_OUTPUTS)
            var high = false
            var rayBan = false
            for (d in devices) {
                val name = (d.productName ?: "").toString().lowercase()
                val t = d.type
                if (name.contains("airpod") || name.contains("beats") ||
                    t == android.media.AudioDeviceInfo.TYPE_BLUETOOTH_A2DP) {
                    high = true
                }
                if (name.contains("ray-ban") || name.contains("ray ban") || name.contains("rayban") || name.contains("meta")) {
                    rayBan = true
                }
            }
            rayBanDetected = rayBan
            if (rayBan && !rayBanAutoBoosted) {
                rayBanAutoBoosted = true
                if (speakerGain < 3.0f) updateSpeakerGain(3.0f)  // sube volumen de escucha
            } else if (!rayBan) {
                rayBanAutoBoosted = false
            }
            if (high) {
                detectedQuality = "Alta (audífonos)"
                audio.gateThreshold = 0.006f
                audio.voiceEnhancementEnabled = false
            } else {
                detectedQuality = "Voz (intercom)"
                audio.gateThreshold = 0.015f
                audio.voiceEnhancementEnabled = true
            }
        } catch (_: Exception) {}
    }

    fun updateTransmitting(v: Boolean) {
        // En modo música, abrir el mic implica pasar a foco voz (arranca audio).
        if (v) noteVoiceActivity()
        isTransmitting = v
        audio.isTransmitting = v
    }

    fun localDeviceName(): String = localName

    private fun timestamp(): String {
        val f = java.text.SimpleDateFormat("HH:mm:ss", java.util.Locale.US)
        return f.format(java.util.Date())
    }
}
