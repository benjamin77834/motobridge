package com.motobridge.android.net

import android.util.Log
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * Transporte por internet: habla UDP con el relay (docs/INTERNET_RELAY.md).
 * Corre en paralelo con LocalNetworkTransport. Misma lógica que el
 * InternetTransport de iOS. Sin cifrado de extremo a extremo.
 *
 * Una instancia se usa una sola vez: start() → stop(). Para cambiar de ajustes
 * se crea otra. Todo el estado se toca en un hilo ejecutor propio; los datos de
 * audio entrantes se entregan desde el hilo de recepción del socket.
 */
class InternetTransport(
    private val host: String,
    private val port: Int,
    private val group: String,
    private val uid: String,
    private val localName: String,
    private val originId: Int,
    private val clock: () -> Long = System::currentTimeMillis
) {
    companion object {
        private const val TAG = "MotoBridgeInternet"
        const val MAX_DATA_BYTES = 1180
        private const val REGISTER_INTERVAL_MS = 2000L
        private const val PING_INTERVAL_MS = 5000L
        private const val SILENCE_TIMEOUT_MS = 15000L
    }

    var onState: ((TransportState) -> Unit)? = null
    /** Nombres de los demás riders del grupo en el relay. */
    var onPeers: ((List<String>) -> Unit)? = null
    /** (neighborId "i:<origen 8 hex>", datos del paquete RELAY). */
    var onAudio: ((String, ByteArray) -> Unit)? = null
    var onEvent: ((String) -> Unit)? = null
    /** RTT suavizado en ms; null cuando no hay enlace. */
    var onLatency: ((Int?) -> Unit)? = null
    /** El relay rechazó el código de grupo (no se reintenta). */
    var onInvalidGroup: (() -> Unit)? = null

    private val exec = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "motobridge-internet").apply { isDaemon = true }
    }

    // Estado: se escribe solo en `exec`. `state` y `generation` son @Volatile porque
    // el hilo de recepción los lee.
    @Volatile private var state = TransportState.NOT_CONNECTED
    @Volatile private var generation = 0
    @Volatile private var running = false
    private var stopped = false
    private var halted = false
    private var socket: DatagramSocket? = null
    @Volatile private var lastRx = 0L
    private var lastRegister = 0L
    private var lastPing = 0L
    private var retryAt = 0L
    private var holdRegisterUntil = 0L
    private var backoffMs = 5000L
    private var nextPacketId = 1
    private var latency: Double? = null
    private var roster: List<String> = emptyList()
    private var pathSatisfied = true
    private var pathSig: String? = null
    private var hadLoss = false
    private val usageSent = java.util.concurrent.atomic.AtomicLong()
    private val usageReceived = java.util.concurrent.atomic.AtomicLong()
    /** Datos usados (datagramas + 28 bytes de cabeceras IP/UDP por datagrama). */
    val dataSent: Long get() = usageSent.get()
    val dataReceived: Long get() = usageReceived.get()

    // MARK: - Control

    fun start() {
        post {
            if (running || stopped) return@post
            running = true
            halted = false
            backoffMs = 5000
            emit("Conectando a $host:$port")
            exec.scheduleWithFixedDelay({ safe { tick() } }, 1, 1, TimeUnit.SECONDS)
            rebuild(null)
        }
    }

    fun stop() {
        post {
            if (stopped) return@post
            stopped = true
            val wasRunning = running
            running = false
            generation++
            val s = socket
            socket = null
            if (s != null && !s.isClosed) {
                try { s.send(dp(InternetRelayPacket.encodeBye())) } catch (_: Exception) {}
                s.close()
            }
            roster = emptyList()
            latency = null
            if (wasRunning) {
                onPeers?.invoke(emptyList())
                onLatency?.invoke(null)
                setState(TransportState.NOT_CONNECTED)
                emit("Detenido")
            }
        }
        try { exec.shutdown() } catch (_: Exception) {}
    }

    /** Envía un paquete ya armado (el mismo que va a la red local). */
    fun sendAudio(data: ByteArray, length: Int = data.size) {
        if (state != TransportState.CONNECTED) return
        if (length > MAX_DATA_BYTES) return
        val copy = if (length == data.size) data else data.copyOf(length)
        post {
            if (!running || state != TransportState.CONNECTED) return@post
            val s = socket ?: return@post
            val id = nextPacketId++
            sendOn(s, InternetRelayPacket.encodeRelay(originId, id, copy))
        }
    }

    /** Hay red por defecto (ConnectivityManager). `sig` identifica la red; si cambia, reconecta. */
    fun onNetworkAvailable(sig: String) {
        post {
            if (!running || halted) return@post
            val previous = pathSig
            pathSig = sig
            pathSatisfied = true
            if (previous == null && !hadLoss) return@post
            if (previous == sig && !hadLoss) return@post
            hadLoss = false
            retryAt = 0
            holdRegisterUntil = 0
            rebuild("Cambio de red, reconectando")
        }
    }

    fun onNetworkLost() {
        post {
            if (!running || halted) return@post
            pathSatisfied = false
            hadLoss = true
            generation++
            closeSocket()
            latency = null
            onLatency?.invoke(null)
            setState(TransportState.CONNECTING)
            emit("Sin red")
        }
    }

    // MARK: - Conexión

    private fun rebuild(reason: String?) {
        generation++
        val gen = generation
        closeSocket()
        reason?.let { emit(it) }
        if (state == TransportState.CONNECTED) { latency = null; onLatency?.invoke(null) }
        setState(TransportState.CONNECTING)
        val s: DatagramSocket
        try {
            val addr = InetAddress.getByName(host)
            s = DatagramSocket()
            s.connect(addr, port)
        } catch (e: Exception) {
            emit("No se pudo abrir el socket: ${e.message}")
            retryAt = clock() + 2000
            return
        }
        if (gen != generation || !running) { s.close(); return }
        socket = s
        lastRx = clock()
        startReceive(s, gen)
        if (!halted && clock() >= holdRegisterUntil) sendRegister()
    }

    private fun closeSocket() {
        val s = socket
        socket = null
        try { s?.close() } catch (_: Exception) {}
    }

    private fun startReceive(s: DatagramSocket, gen: Int) {
        thread(isDaemon = true, name = "motobridge-internet-rx") {
            val buf = ByteArray(2048)
            while (gen == generation && !s.isClosed) {
                try {
                    val p = DatagramPacket(buf, buf.size)
                    s.receive(p)
                    if (gen != generation) break
                    usageReceived.addAndGet(p.length + 28L)
                    val msg = InternetRelayPacket.decode(p.data, p.length) ?: continue
                    if (msg is InternetRelayPacket.Message.Relay) {
                        // Camino de audio: sin pasar por el ejecutor.
                        if (state == TransportState.CONNECTED) {
                            lastRx = clock()
                            onAudio?.invoke("i:" + InternetRelayPacket.idString(msg.origin), msg.data)
                        }
                    } else {
                        post { if (gen == generation) handle(msg) }
                    }
                } catch (e: java.net.PortUnreachableException) {
                    // ICMP del relay caído: el temporizador reintentará.
                } catch (e: Exception) {
                    if (gen == generation && !s.isClosed) Log.w(TAG, "recv error: ${e.message}")
                    if (s.isClosed) break
                }
            }
        }
    }

    private fun dp(data: ByteArray) = DatagramPacket(data, data.size)

    private fun sendOn(s: DatagramSocket, data: ByteArray) {
        usageSent.addAndGet(data.size + 28L)
        try { s.send(dp(data)) } catch (e: Exception) {
            if (!s.isClosed) Log.w(TAG, "send error: ${e.message}")
        }
    }

    private fun send(data: ByteArray) { socket?.let { sendOn(it, data) } }

    private fun sendRegister() {
        lastRegister = clock()
        send(InternetRelayPacket.encodeRegister(group, uid, localName))
    }

    private fun sendPing() {
        lastPing = clock()
        send(InternetRelayPacket.encodePing(System.currentTimeMillis()))
    }

    // MARK: - Mensajes

    private fun handle(msg: InternetRelayPacket.Message) {
        lastRx = clock()
        when (msg) {
            is InternetRelayPacket.Message.RegisterOk -> {
                backoffMs = 5000
                holdRegisterUntil = 0
                if (state != TransportState.CONNECTED) {
                    setState(TransportState.CONNECTED)
                    emit("✅ Conectado al relay (${msg.members} en el grupo)")
                }
                sendPing()
            }
            is InternetRelayPacket.Message.Reject -> when (msg.reason) {
                1 -> {
                    halted = true
                    generation++
                    closeSocket()
                    roster = emptyList(); latency = null
                    onPeers?.invoke(emptyList()); onLatency?.invoke(null)
                    setState(TransportState.NOT_CONNECTED)
                    emit("Código de grupo no válido")
                    onInvalidGroup?.invoke()
                }
                5 -> {
                    if (state == TransportState.CONNECTED) setState(TransportState.CONNECTING)
                    sendRegister()
                }
                else -> {
                    // 2 mal formado, 3 grupo lleno, 4 límite de tasa: reintento con espera.
                    if (state == TransportState.CONNECTED) setState(TransportState.CONNECTING)
                    holdRegisterUntil = clock() + backoffMs
                    emit("Relay rechazó el registro (${msg.reason}); reintento en ${backoffMs / 1000} s")
                    backoffMs = minOf(backoffMs * 2, 30000)
                }
            }
            is InternetRelayPacket.Message.Pong -> {
                val nowMs = System.currentTimeMillis()
                if (nowMs >= msg.t && nowMs - msg.t < 60_000) {
                    val rtt = (nowMs - msg.t).toDouble()
                    val l = latency?.let { 0.3 * rtt + 0.7 * it } ?: rtt
                    latency = l
                    onLatency?.invoke(Math.round(l).toInt())
                }
                updateRoster(msg.roster)
            }
            is InternetRelayPacket.Message.Roster -> updateRoster(msg.roster)
            is InternetRelayPacket.Message.Relay -> {}
        }
    }

    private fun updateRoster(names: List<String>) {
        if (names == roster) return
        roster = names
        onPeers?.invoke(names)
    }

    // MARK: - Temporizador

    private fun tick() {
        if (!running || halted) return
        val now = clock()
        if (socket == null) {
            if (now >= retryAt && pathSatisfied) rebuild(null)
            return
        }
        if (now - lastRx > SILENCE_TIMEOUT_MS) {
            rebuild("Sin respuesta del relay, reconectando")
            return
        }
        if (state == TransportState.CONNECTED) {
            if (now - lastPing >= PING_INTERVAL_MS) sendPing()
        } else if (now >= holdRegisterUntil && now - lastRegister >= REGISTER_INTERVAL_MS) {
            sendRegister()
        }
    }

    // MARK: - Utilidades

    private fun setState(s: TransportState) {
        if (s == state) return
        state = s
        onState?.invoke(s)
    }

    private fun emit(text: String) {
        Log.i(TAG, text)
        onEvent?.invoke(text)
    }

    private fun post(block: () -> Unit) {
        try { exec.execute { safe(block) } } catch (_: RejectedExecutionException) {}
    }

    private fun safe(block: () -> Unit) {
        try { block() } catch (e: Exception) { Log.w(TAG, "error: ${e.message}") }
    }
}
