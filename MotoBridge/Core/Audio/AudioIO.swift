import Foundation
import AVFoundation

/// Captura del micrófono y reproducción de audio en vivo con AVAudioEngine.
///
/// Diseño para baja latencia y bajo ancho de banda:
/// - Formato de transporte: PCM Int16, mono, 16 kHz (voz clara, ~256 kbps).
/// - La captura se convierte al formato de transporte y se entrega como Data.
/// - La reproducción recibe Data, la convierte al formato del engine y la
///   programa en un AVAudioPlayerNode.
///
/// NOTA: en esta versión NO se accede al audio de intercoms Bluetooth Classic
/// (iOS no lo permite, ver FEASIBILITY_REPORT). Usa el micrófono/salida que
/// AVAudioSession tenga como ruta activa (mic del teléfono, AirPods, o el
/// intercom si es la ruta HFP activa).
enum AudioIOError: Error {
    case invalidInputFormat
    /// `lifecycleLock` no se consiguió a tiempo: otro start/stop/restart sigue dentro del engine (posible cuelgue).
    case busy
}

final class AudioIO {
    /// Sample rate y canales de la entrada vigente. Inyectable para pruebas.
    var inputFormatProvider: (AudioIO) -> (sampleRate: Double, channels: AVAudioChannelCount) = {
        let f = $0.engine.inputNode.outputFormat(forBus: 0)
        return (f.sampleRate, f.channelCount)
    }
    /// El formato de entrada sirve para instalar el tap solo con sample rate y canales > 0.
    static func isUsableInputFormat(sampleRate: Double, channels: AVAudioChannelCount) -> Bool {
        sampleRate > 0 && channels > 0
    }

    /// Formato de red: PCM entero de 16 bits, mono, 16 kHz.
    /// 16 kHz da margen para el realce de voz. Si la fuente es HFP (8 kHz, como
    /// el Hysnox), el conversor la sube y aplicamos filtros de mejora para que
    /// suene más clara e inteligible dentro de su límite (menos "radio AM").
    static let networkSampleRate: Double = 16_000
    static let networkChannels: AVAudioChannelCount = 1

    /// Activa el realce de voz (paso-banda + presencia + gate + normalización).
    var voiceEnhancementEnabled: Bool = true

    /// Umbral del noise gate (delegado al VoiceEnhancer).
    var gateThreshold: Float {
        get { voiceEnhancer.gateThreshold }
        set { voiceEnhancer.gateThreshold = newValue }
    }

    /// Códec del audio enviado (selector de Ajustes). PCM por defecto; el receptor decodifica por el byte de cada paquete.
    var codecChoice: AudioCodecChoice = .pcm {
        didSet { let c = codecChoice.make(); codecLock.lock(); _codec = c; codecLock.unlock() }
    }
    /// Ahorro de datos: con voz detectada se envía; en silencio no sale audio (ver VoiceActivityGate).
    var dataSaverEnabled: Bool = true
    /// Detector de voz; se aplica por trama de 20 ms tras el realce y antes de codificar.
    let voiceGate = VoiceActivityGate()
    /// Cambia a true al detectar voz propia y a false al terminar el hangover (puede llamarse en el hilo de captura).
    var onVoiceStateChange: ((Bool) -> Void)?
    private var lastVoiceState = false

    /// Se sustituye por uno nuevo si un arranque fallido lo deja con la entrada en 0 Hz (ver `recreateEngine`).
    private(set) var engine = AVAudioEngine()
    /// Veces que se recreó el engine tras un arranque fallido (diagnóstico y pruebas).
    private(set) var engineRecreations = 0

    /// Formato en el que viaja el audio por la red.
    private let networkFormat: AVAudioFormat

    /// Conversores entre el formato del hardware y el de red.
    private var captureConverter: AVAudioConverter?

    /// Formato con el que está conectado el playerNode al mixer.
    private var playbackNodeFormat: AVAudioFormat?

    /// Se llama con cada bloque de audio capturado, ya en formato de red (Data).
    var onCapturedAudio: ((Data) -> Void)?

    /// Cuando es false, se captura pero NO se emite (push-to-talk soltado).
    var isTransmitting: Bool = false {
        didSet {
            if !isTransmitting { voiceGate.reset(); publishVoiceState(false) }
        }
    }
    private func publishVoiceState(_ active: Bool) {
        guard active != lastVoiceState else { return }
        lastVoiceState = active
        onVoiceStateChange?(active)
    }

    /// Ganancia digital de captura (multiplicador). 1.0 = sin cambio.
    /// Se aplica con protección anti-clipping. Rango útil ~1.0–6.0.
    var captureGain: Float = 3.0

    /// Volumen de reproducción (0.0–1.0 del playerNode, puede subir con gain).
    var playbackVolume: Float = 1.0 {
        didSet {
            pendingLock.lock(); defer { pendingLock.unlock() }
            for src in sources.values { src.node.volume = min(1.0, playbackVolume) }
        }
    }

    /// Ganancia digital de salida (multiplicador). Amplifica lo que se escucha,
    /// útil para dispositivos de salida "bajos" como las Ray-Ban Meta.
    /// Rango útil ~1.0–6.0, con recorte anti-distorsión.
    var outputGain: Float = 1.0

    private let log = Logger.shared
    private(set) var isRunning = false

    init() {
        self.networkFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Self.networkSampleRate,
            channels: Self.networkChannels,
            interleaved: true
        )!
        observeConfigurationChanges()
    }
    /// El observer queda ligado al engine concreto; hay que repetirlo al recrearlo.
    private func observeConfigurationChanges() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in self?.handleConfigurationChange() }
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
    }

    private var configObserver: NSObjectProtocol?
    /// Serializa start/stop/restart: la notificación de cambio de configuración (main) y la selección de
    /// AirPods (audioQueue) podían reiniciar a la vez.
    let lifecycleLock = NSRecursiveLock()
    /// Espera máxima por `lifecycleLock` en start/stop/restart (inyectable para pruebas).
    var lifecycleLockTimeout: TimeInterval = 3
    /// Cola propia para reiniciar tras un cambio de configuración: main nunca espera a `lifecycleLock`.
    private let configQueue = DispatchQueue(label: "motobridge.audio.config", qos: .userInitiated)
    /// Toma `lifecycleLock` con tope de espera; si no lo consigue lo registra y devuelve false.
    private func acquireLifecycle(_ op: String) -> Bool {
        if lifecycleLock.lock(before: Date(timeIntervalSinceNow: lifecycleLockTimeout)) { return true }
        log.error(.audioSession, "AudioIO.\(op): lifecycleLock ocupado tras \(String(format: "%.1f", lifecycleLockTimeout)) s (último paso: \(lastStep)); se omite")
        return false
    }
    // MARK: - Pasos medidos
    private let stepLock = NSLock()
    private var currentStep: (name: String, startMs: Int)?
    private var _lastStep = "ninguno"
    /// Nombre del último paso de engine iniciado (diagnóstico del watchdog).
    var lastStep: String { stepLock.lock(); defer { stepLock.unlock() }; return _lastStep }
    /// true si un paso del engine lleva dentro más de `wedgedAfter` segundos.
    func isWedged(after wedgedAfter: TimeInterval = 5) -> Bool {
        stepLock.lock(); defer { stepLock.unlock() }
        guard let c = currentStep else { return false }
        return Double(Self.nowMs() - c.startMs) >= wedgedAfter * 1000
    }
    /// Ejecuta `body` registrando inicio/fin con duración, cola y ruta actual.
    func timed<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        let queue = Thread.isMainThread ? "main" : String(cString: __dispatch_queue_get_label(nil))
        let t0 = Self.nowMs()
        stepLock.lock(); currentStep = (name, t0); _lastStep = name; stepLock.unlock()
        log.info(.audioSession, "Audio paso \(name) inicio [cola=\(queue)] ruta: \(Self.routeSummary())")
        defer {
            stepLock.lock(); currentStep = nil; stepLock.unlock()
            log.info(.audioSession, "Audio paso \(name) fin (\(Self.nowMs() - t0) ms) [cola=\(queue)] ruta: \(Self.routeSummary())")
        }
        return try body()
    }
    static func routeSummary() -> String {
        let r = AVAudioSession.sharedInstance().currentRoute
        let i = r.inputs.map { "\($0.portName)[\($0.portType.rawValue)]" }.joined(separator: ",")
        let o = r.outputs.map { "\($0.portName)[\($0.portType.rawValue)]" }.joined(separator: ",")
        return "In=\(i.isEmpty ? "-" : i) Out=\(o.isEmpty ? "-" : o)"
    }
    /// El sistema detuvo el engine (cambio de formato/ruta de hardware). Se
    /// reinicia para que no quede parado y descartando todo el audio entrante.
    /// Llega en main: solo despacha; el reinicio (que toma `lifecycleLock`) corre en `configQueue`.
    private func handleConfigurationChange() {
        guard isRunning else { return }
        log.warning(.audioSession, "AVAudioEngineConfigurationChange: reiniciando AudioIO")
        configQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            do { try self.restart() } catch {
                self.log.error(.audioSession, "Reinicio tras cambio de configuración falló: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Ciclo de vida

    /// Veces que se pidió arrancar el motor (las pruebas lo usan: en el simulador el motor no llega a arrancar).
    private(set) var startAttempts = 0
    func start() throws {
        guard acquireLifecycle("start") else { throw AudioIOError.busy }
        defer { lifecycleLock.unlock() }
        startAttempts += 1
        guard !isRunning else { return }
        do { try startEngine() } catch {
            recoverFromFailedStart()
            throw error
        }
    }
    /// Deja el engine limpio tras un arranque fallido (el siguiente intento parte de cero) y, si la entrada
    /// sigue en 0 Hz, lo sustituye por uno nuevo: el compartido quedaba con voice processing en mal estado.
    private func recoverFromFailedStart() {
        engine.inputNode.removeTap(onBus: 0)
        timed("engine.stop(recuperación)") { engine.stop() }
        resetPendingBuffers()   // con el engine ya parado, como en stop()
        engine.reset()
        try? engine.inputNode.setVoiceProcessingEnabled(false)
        try? engine.outputNode.setVoiceProcessingEnabled(false)
        let fmt = inputFormatProvider(self)
        if !Self.isUsableInputFormat(sampleRate: fmt.sampleRate, channels: fmt.channels) {
            recreateEngine()
        }
    }
    /// Sustituye el AVAudioEngine. Primero se paran y sueltan los nodos del engine viejo (engine.stop antes de
    /// detach, y detach solo si el nodo sigue en él, fa410c8); los nodos de reproducción se recrean al llegar audio.
    private func recreateEngine() {
        engine.stop()
        resetPendingBuffers()
        engine = AVAudioEngine()
        engineRecreations += 1
        captureConverter = nil
        captureRemainder = Data()
        observeConfigurationChanges()
        log.warning(.audioSession, "AVAudioEngine recreado (#\(engineRecreations)): la entrada seguía inválida tras el fallo de arranque")
    }
    private func startEngine() throws {

        // Cancelación de eco (AEC) nativa de iOS. Permite manos libres
        // bidireccional a la vez sin acoples/eco. Debe activarse antes de tocar
        // los formatos de los nodos.
        do {
            try timed("setVoiceProcessingEnabled") {
                try engine.inputNode.setVoiceProcessingEnabled(true)
                try engine.outputNode.setVoiceProcessingEnabled(true)
            }
            log.info(.audioSession, "Voice processing (AEC) habilitado")
        } catch {
            log.warning(.audioSession, "No se pudo habilitar AEC: \(error.localizedDescription)")
        }

        // Formato de reproducción de cada fuente: Float32 mono al mismo sample rate de red.
        // Cada emisor tiene su propio AVAudioPlayerNode (se crea al llegar su primer paquete) y el
        // mixer los suma; así su jitter buffer y su resampler no se mezclan con los de otro emisor.
        let playbackFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.networkSampleRate,
            channels: Self.networkChannels,
            interleaved: false
        )!
        self.playbackNodeFormat = playbackFormat
        // Captura del micrófono.
        // IMPORTANTE: pasamos format: nil al tap. Si pasamos un formato explícito
        // leído antes de que la ruta HFP esté lista (sample rate 0/inválido), el
        // tap no entrega buffers. Con nil, el engine usa el formato real vigente.
        // El conversor de captura se crea perezosamente con el formato real del
        // primer buffer que llega.
        let input = engine.inputNode
        // Con la ruta aún cambiando (p. ej. AirPods) el formato puede ser 0 Hz y
        // installTap lanza una NSException (SIGABRT). Se falla con un error normal.
        let inFmt = inputFormatProvider(self)
        guard Self.isUsableInputFormat(sampleRate: inFmt.sampleRate, channels: inFmt.channels) else {
            log.warning(.audioSession, "Formato de entrada inválido (\(inFmt.sampleRate) Hz, \(inFmt.channels) canales); no se instala el tap")
            throw AudioIOError.invalidInputFormat
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            self?.handleCapturedBuffer(buffer)
        }

        timed("engine.prepare") { engine.prepare() }
        do { try timed("engine.start") { try engine.start() } } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        isRunning = true
        let hwOut = engine.outputNode.inputFormat(forBus: 0)
        let route = AVAudioSession.sharedInstance().currentRoute
        let inNames = route.inputs.map { "\($0.portName)[\($0.portType.rawValue)]" }.joined(separator: ",")
        let outNames = route.outputs.map { "\($0.portName)[\($0.portType.rawValue)]" }.joined(separator: ",")
        log.info(.audioSession, "AudioIO iniciado. In=\(inNames) Out=\(outNames) HWOutSR=\(hwOut.sampleRate) NetSR=\(Self.networkSampleRate)")
    }

    func stop() {
        guard acquireLifecycle("stop") else { return }
        defer { lifecycleLock.unlock() }
        guard isRunning else { return }
        timed("stop") { stopLocked() }
    }
    private func stopLocked() {
        engine.inputNode.removeTap(onBus: 0)
        receiveDecoder.reset()
        // Primero se para el engine y después se sueltan los nodos: detach sobre un grafo en plena
        // reconfiguración de ruta lanzaba una NSException (SIGABRT, build 26). La generación evita que
        // los avisos de buffers pendientes cuenten.
        timed("engine.stop") { engine.stop() }
        resetPendingBuffers()
        captureConverter = nil
        captureRemainder = Data()
        isRunning = false
        log.info(.audioSession, "AudioIO detenido")
    }

    /// Reinicia el engine para que tome la nueva ruta de entrada/salida.
    /// Necesario tras cambiar la entrada preferida (setPreferredInput), porque
    /// el inputNode del engine queda ligado a la ruta anterior.
    func restart() throws {
        guard acquireLifecycle("restart") else { throw AudioIOError.busy }
        defer { lifecycleLock.unlock() }
        let wasTransmitting = isTransmitting
        try timed("restart") {
            stop()
            try start()
        }
        isTransmitting = wasTransmitting
        log.info(.audioSession, "AudioIO reiniciado tras cambio de entrada")
    }

    // MARK: - Captura

    private var capturedBufferCount = 0

    /// Nivel de entrada 0.0–1.0 (RMS normalizado). Se calcula siempre, aunque no
    /// se transmita, para diagnosticar si el micrófono realmente capta señal.
    var onInputLevel: ((Float) -> Void)?

    /// Nivel de la voz ENTRANTE 0.0–1.0 (RMS del audio recibido). En Modo Rescate
    /// se usa como medida de cercanía para el detector de rumbo (caliente/frío).
    var onReceivedLevel: ((Float) -> Void)?

    /// Diagnóstico de envío: códec y bytes de la última trama enviada (se leen desde main; carrera benigna).
    private(set) var lastSentCodecId: UInt8 = 0
    private(set) var lastSentFrameBytes = 0
    func receiveCodecStats() -> [String: ReceiveDecoder.SourceStats] { receiveDecoder.statsSnapshot() }
    func handleCapturedBuffer(_ buffer: AVAudioPCMBuffer) {
        capturedBufferCount += 1

        // Nivel de entrada (funciona con el formato float del inputNode).
        let level = Self.rmsLevel(buffer)
        onInputLevel?(level)

        if capturedBufferCount % 50 == 1 {
            log.debug(.audioSession, "Mic buffer #\(capturedBufferCount), transmit=\(isTransmitting), nivel=\(String(format: "%.3f", level)), inSR=\(buffer.format.sampleRate), frames=\(buffer.frameLength)")
        }
        guard isTransmitting else { return }

        // Crear/actualizar el conversor con el formato REAL del buffer entrante.
        if captureConverter == nil || captureConverter?.inputFormat != buffer.format {
            captureConverter = AVAudioConverter(from: buffer.format, to: networkFormat)
        }
        guard let converter = captureConverter else { return }

        let ratio = Self.networkSampleRate / buffer.format.sampleRate
        let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: networkFormat, frameCapacity: outCapacity) else { return }

        var consumed = false
        let status = converter.convert(to: outBuffer, error: nil) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard status != .error, outBuffer.frameLength > 0 else { return }
        applyGain(to: outBuffer, gain: captureGain)
        // Realce de voz: mejora la claridad de las fuentes de banda estrecha (HFP 8k).
        if voiceEnhancementEnabled, let ch = outBuffer.int16ChannelData {
            voiceEnhancer.process(ch[0], count: Int(outBuffer.frameLength), sampleRate: Self.networkSampleRate)
        }
        if let data = Self.data(from: outBuffer) {
            // El tap puede entregar bloques de hasta 100 ms (4800 frames a 48 kHz). Se parten en
            // tramas fijas de 20 ms para que cada datagrama quepa en el relay de internet (≤ 1180 B)
            // y Opus (máx. 60 ms por trama) pueda codificar. Es el mismo tamaño que manda Android.
            for frame in Self.splitFrames(pending: &captureRemainder, new: data) {
                // Ahorro de datos: sin voz (ni pre-roll/hangover) no sale nada. Desactivado = como antes.
                let toSend = dataSaverEnabled ? voiceGate.process(frame) : [frame]
                if dataSaverEnabled { publishVoiceState(voiceGate.isActive) }
                for f in toSend {
                    // Codificar (PCM/Opus/ADPCM) y anteponer 1 byte de códec.
                    // Una sola lectura de `codec`: el selector puede cambiarlo desde main entre encode y codecId.
                    let c = codec
                    guard let payload = c.encode(f) else { continue }
                    var packet = Data([c.codecId])
                    packet.append(payload)
                    lastSentCodecId = c.codecId; lastSentFrameBytes = packet.count
                    onCapturedAudio?(packet)
                }
            }
        }
    }
    /// Muestras por trama de red (20 ms a 16 kHz) y su tamaño en bytes (PCM Int16).
    static let frameBytes = 320 * MemoryLayout<Int16>.size
    /// Resto de PCM que no completa una trama de 20 ms; se une al siguiente bloque.
    private var captureRemainder = Data()
    /// Concatena `new` a `pending` y devuelve todas las tramas completas de `frameBytes`.
    static func splitFrames(pending: inout Data, new: Data, frameBytes: Int = AudioIO.frameBytes) -> [Data] {
        pending.append(new)
        var frames: [Data] = []
        while pending.count >= frameBytes {
            frames.append(Data(pending.prefix(frameBytes)))
            pending = Data(pending.dropFirst(frameBytes))
        }
        return frames
    }

    private let voiceEnhancer = VoiceEnhancer()

    /// Códec de audio de envío (ver `codecChoice`).
    /// Se lee en el hilo de audio y se reemplaza desde main: el acceso va bajo `codecLock` (una referencia Swift no es atómica).
    private let codecLock = NSLock()
    private var _codec: AudioCodec = PCMCodec()
    var codec: AudioCodec { codecLock.lock(); defer { codecLock.unlock() }; return _codec }
    /// Decodifica por el byte de códec de cada paquete (un decodificador Opus por emisor).
    private let receiveDecoder = ReceiveDecoder()

    /// Un emisor remoto: su propio jitter buffer (ver PlaybackJitterGate: colchón de 60–120 ms que sube
    /// con cada hueco, arranque diferido tras un hueco, descarte de lo MÁS VIEJO si se acumula > 400 ms),
    /// su reproductor y su conversor de muestreo. Todo se toca con `pendingLock` tomado.
    private final class Source {
        let gate = PlaybackJitterGate<AVAudioPCMBuffer>()
        let node = AVAudioPlayerNode()
        let converter: AVAudioConverter?
        var lastScheduled: AVAudioPCMBuffer?
        var lastUsedMs = 0
        var alive = true
        var lastLoggedGaps = 0
        init(converter: AVAudioConverter?) { self.converter = converter }
    }
    private var sources: [String: Source] = [:]
    private static let maxSources = 8
    let pendingLock = NSLock()
    /// Generación: al reiniciar se incrementa y los avisos de buffers viejos se ignoran.
    private var pendingGeneration = 0
    /// Se llama (en cualquier hilo) por cada paquete entrante descartado (engine parado o cola > 400 ms).
    var onPacketDropped: (() -> Void)?
    /// Huecos de reproducción y tramas descartadas (suma de todos los emisores) y colchón mayor (diagnóstico).
    var playbackStats: PlaybackJitterGate<AVAudioPCMBuffer>.Stats {
        pendingLock.lock(); defer { pendingLock.unlock() }
        var total = PlaybackJitterGate<AVAudioPCMBuffer>.Stats()
        for src in sources.values {
            let st = src.gate.stats
            total.gaps += st.gaps; total.droppedFrames += st.droppedFrames
            total.targetMs = max(total.targetMs, st.targetMs); total.depthMs += st.depthMs
        }
        return total
    }
    func resetPendingBuffers() {
        pendingLock.lock()
        for src in sources.values { removeLocked(src) }
        sources.removeAll()
        pendingGeneration += 1
        pendingLock.unlock()
    }
    private func removeLocked(_ src: Source) {
        src.alive = false
        src.gate.reset()
        src.node.stop()
        // detach de un nodo que no está en este engine lanza NSException.
        if src.node.engine === engine { engine.detach(src.node) }
    }
    #if DEBUG
    /// Solo pruebas: simula engine en marcha para ejercitar la cola de reproducción.
    func debugSetRunning(_ running: Bool) { isRunning = running }
    #endif
    #if DEBUG
    /// Solo pruebas: crea emisores con nodos adjuntos sin arrancar el engine.
    func debugAttachSources(_ keys: [String]) -> [AVAudioPlayerNode] {
        playbackNodeFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.networkSampleRate, channels: Self.networkChannels, interleaved: false)
        pendingLock.lock(); defer { pendingLock.unlock() }
        return keys.compactMap { sourceLocked($0)?.node }
    }
    #endif
    /// Devuelve (o crea) el emisor `key`. Con `pendingLock` tomado y el engine corriendo.
    private func sourceLocked(_ key: String) -> Source? {
        if let s = sources[key] { return s }
        guard let fmt = playbackNodeFormat else { return nil }
        if sources.count >= Self.maxSources,
           let oldest = sources.min(by: { $0.value.lastUsedMs < $1.value.lastUsedMs }) {
            removeLocked(oldest.value); sources[oldest.key] = nil
        }
        let src = Source(converter: AVAudioConverter(from: networkFormat, to: fmt))
        src.node.volume = min(1.0, playbackVolume)
        engine.attach(src.node)
        engine.connect(src.node, to: engine.mainMixerNode, format: fmt)
        src.node.play()
        sources[key] = src
        return src
    }
    private static func nowMs() -> Int { Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

    /// Programa en el reproductor del emisor lo que su gate liberó. El primer buffer de un arranque se
    /// programa a `startDelayMs` en el futuro; los siguientes van pegados (sin huecos entre tramas).
    private func schedule(_ rel: PlaybackJitterGate<AVAudioPCMBuffer>.Release, src: Source, generation: Int) {
        for _ in 0..<rel.droppedFrames { onPacketDropped?() }
        if rel.concealGap, let last = src.lastScheduled, let c = PlaybackJitterGate<AVAudioPCMBuffer>.concealment(from: last) {
            src.node.scheduleBuffer(c, at: nil, options: [], completionHandler: nil)
        }
        if let l = rel.items.last { src.lastScheduled = l }
        for (i, buf) in rel.items.enumerated() {
            var when: AVAudioTime?
            if i == 0, let d = rel.startDelayMs {
                Self.fadeIn(buf)   // arranque suave tras un hueco: sin clic
                when = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: Double(d) / 1000))
            }
            src.node.scheduleBuffer(buf, at: when, options: [], completionCallbackType: .dataPlayedBack) { [weak self, weak src] _ in
                guard let self, let src else { return }
                self.bufferPlayed(src, generation: generation)
            }
        }
    }

    private func bufferPlayed(_ src: Source, generation: Int) {
        pendingLock.lock()
        guard pendingGeneration == generation, src.alive else { pendingLock.unlock(); return }
        // Programar dentro del candado: el orden de las tramas en el playerNode debe ser el del gate.
        schedule(src.gate.played(nowMs: Self.nowMs()), src: src, generation: generation)
        pendingLock.unlock()
    }

    private static func fadeIn(_ buffer: AVAudioPCMBuffer) {
        guard let ch = buffer.floatChannelData else { return }
        let n = min(64, Int(buffer.frameLength))   // 4 ms a 16 kHz
        for i in 0..<n { ch[0][i] *= Float(i + 1) / Float(n) }
    }

    /// Aplica ganancia digital a un buffer Int16 con recorte suave (clamp) para
    /// evitar saturación que distorsione la voz.
    private func applyGain(to buffer: AVAudioPCMBuffer, gain: Float) {
        guard gain != 1.0, let ch = buffer.int16ChannelData else { return }
        let n = Int(buffer.frameLength)
        let ptr = ch[0]
        for i in 0..<n {
            let amplified = Float(ptr[i]) * gain
            // Clamp al rango Int16 para no envolver (wrap) la señal.
            let clamped = max(-32768, min(32767, amplified))
            ptr[i] = Int16(clamped)
        }
    }

    /// Aplica ganancia a un buffer Float32 con recorte a ±1.0 (anti-distorsión).
    private func applyFloatGain(to buffer: AVAudioPCMBuffer, gain: Float) {
        guard gain != 1.0, let ch = buffer.floatChannelData else { return }
        let n = Int(buffer.frameLength)
        let ptr = ch[0]
        for i in 0..<n {
            let amplified = ptr[i] * gain
            ptr[i] = max(-1.0, min(1.0, amplified))
        }
    }

    // MARK: - Reproducción

    /// Recibe Data (1 byte de códec + payload) y la reproduce.
    /// `source` identifica al emisor (vecino de transporte); cada uno tiene su propio jitter buffer.
    ///
    /// No bloquea al llamador: solo encola en `playbackQueue` (las colas de red llaman aquí). Si hay
    /// `maxPlaybackPending` paquetes pendientes (engine colgado) o el engine no corre, descarta.
    func playReceivedAudio(_ packet: Data, from source: String = "") {
        guard packet.count > 1 else { return }
        guard isRunning else { onPacketDropped?(); return }
        playbackCountLock.lock()
        if playbackPending >= Self.maxPlaybackPending {
            playbackCountLock.unlock()
            onPacketDropped?()
            return
        }
        playbackPending += 1
        playbackCountLock.unlock()
        playbackQueue.async { [weak self] in
            guard let self else { return }
            self.playbackCountLock.lock(); self.playbackPending -= 1; self.playbackCountLock.unlock()
            self.playReceivedAudioNow(packet, from: source)
        }
    }
    /// Cola serial de reproducción: aquí (y no en la red) se toca `pendingLock` y el engine.
    private let playbackQueue = DispatchQueue(label: "motobridge.audio.playback", qos: .userInitiated)
    static let maxPlaybackPending = 64
    private let playbackCountLock = NSLock()
    private var playbackPending = 0
    private func playReceivedAudioNow(_ packet: Data, from source: String) {
        guard isRunning else { onPacketDropped?(); return }
        pendingLock.lock()
        let src = sourceLocked(source)
        src?.lastUsedMs = Self.nowMs()
        pendingLock.unlock()
        // Leer cabecera de códec y decodificar el payload (códec desconocido o dañado → se descarta).
        let pcm = receiveDecoder.decode(packet: packet, source: source)
        guard let data = pcm,
              let inBuffer = Self.buffer(from: data, format: networkFormat),
              let src, let converter = src.converter else { return }

        // Nivel de la voz ENTRANTE (señal del otro). Sirve en Modo Rescate como
        // pista de cercanía: más fuerte = más cerca (imperfecto por el concreto,
        // pero útil combinado con la brújula para el "caliente/frío con rumbo").
        onReceivedLevel?(Self.rmsLevel(inBuffer))

        let targetFormat = converter.outputFormat
        let ratio = targetFormat.sampleRate / networkFormat.sampleRate
        let outCapacity = AVAudioFrameCount(Double(inBuffer.frameLength) * ratio) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

        var consumed = false
        let status = converter.convert(to: outBuffer, error: nil) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inBuffer
        }

        guard status != .error, outBuffer.frameLength > 0 else { return }
        applyFloatGain(to: outBuffer, gain: outputGain)
        pendingLock.lock()
        guard src.alive else { pendingLock.unlock(); return }
        let generation = pendingGeneration
        schedule(src.gate.push(outBuffer, nowMs: Self.nowMs()), src: src, generation: generation)
        let gaps = src.gate.stats.gaps
        let target = src.gate.stats.targetMs
        let dropped = src.gate.stats.droppedFrames
        let logGap = gaps != src.lastLoggedGaps
        src.lastLoggedGaps = gaps
        pendingLock.unlock()
        if logGap {
            log.warning(.audioSession, "Hueco de reproducción #\(gaps): colchón sube a \(target) ms, descartadas=\(dropped)")
        }
    }

    // MARK: - Serialización PCM Int16 <-> Data

    /// Calcula el nivel RMS normalizado (0.0–1.0) de un buffer, soportando
    /// formatos float y Int16.
    private static func rmsLevel(_ buffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return 0 }

        if let fch = buffer.floatChannelData {
            var sum: Float = 0
            let p = fch[0]
            for i in 0..<frames { sum += p[i] * p[i] }
            let rms = (sum / Float(frames)).squareRoot()
            return min(1.0, rms * 4) // escala para que sea visible
        } else if let ich = buffer.int16ChannelData {
            var sum: Float = 0
            let p = ich[0]
            for i in 0..<frames {
                let v = Float(p[i]) / 32768.0
                sum += v * v
            }
            let rms = (sum / Float(frames)).squareRoot()
            return min(1.0, rms * 4)
        }
        return 0
    }

    private static func data(from buffer: AVAudioPCMBuffer) -> Data? {
        guard let channelData = buffer.int16ChannelData else { return nil }
        let frames = Int(buffer.frameLength)
        let byteCount = frames * MemoryLayout<Int16>.size // mono
        return Data(bytes: channelData[0], count: byteCount)
    }

    private static func buffer(from data: Data, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frameCount = AVAudioFrameCount(data.count / MemoryLayout<Int16>.size)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channelData = buffer.int16ChannelData else { return nil }
        buffer.frameLength = frameCount
        data.withUnsafeBytes { raw in
            if let base = raw.bindMemory(to: Int16.self).baseAddress {
                channelData[0].update(from: base, count: Int(frameCount))
            }
        }
        return buffer
    }
}
