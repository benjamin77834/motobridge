import Foundation
import AVFoundation
import os

private let alog = os.Logger(subsystem: "com.motobridge.relay", category: "audio")

/// Motor de audio para la app de macOS: captura el micrófono y reproduce el
/// audio entrante, con el MISMO formato de red que iOS (PCM Int16 16 kHz mono).
/// Permite que la Mac sea un participante de voz más ("puesto base").
///
/// Diferencias con iOS: en macOS NO existe AVAudioSession; AVAudioEngine usa el
/// dispositivo de audio por defecto del sistema directamente. Usamos
/// setVoiceProcessingEnabled para que el cancelador de eco del sistema evite el
/// acople altavoz↔micrófono (la Mac típicamente usa bocinas + mic abiertos).
final class RelayAudio {

    static let networkSampleRate: Double = 16_000
    static let networkChannels: AVAudioChannelCount = 1

    private let engine = AVAudioEngine()
    private let networkFormat: AVAudioFormat
    private var captureConverter: AVAudioConverter?
    private var playbackFormat: AVAudioFormat?
    private var isRunning = false

    /// Se llama con cada bloque capturado, ya en formato de red (1 byte codec + PCM).
    var onCapturedAudio: ((Data) -> Void)?
    /// Si es false, se captura pero NO se emite (micrófono "en silencio").
    var isTransmitting = false {
        didSet { if !isTransmitting { voiceGate.reset(); publishVoiceState(false) } }
    }

    /// Un emisor remoto: su propio jitter buffer (mismo PlaybackJitterGate que iOS: colchón de 60–120 ms,
    /// arranque diferido tras un hueco, descarte de lo más viejo si se acumula > 400 ms), su reproductor
    /// y su conversor de muestreo. El gate y la programación se tocan con `gateLock` tomado; crear,
    /// adjuntar, arrancar, parar y soltar nodos solo con `lifecycleLock`.
    private final class Source {
        let gate = PlaybackJitterGate<AVAudioPCMBuffer>()
        let node = AVAudioPlayerNode()
        let converter: AVAudioConverter?
        var lastScheduled: AVAudioPCMBuffer?
        var lastUsedMs = 0
        var alive = true
        init(converter: AVAudioConverter?) { self.converter = converter }
    }
    private var sources: [String: Source] = [:]
    private static let maxSources = 8
    private let gateLock = NSLock()
    /// Serializa start/stop y la creación/liberación de fuentes (adjuntar/conectar/play/stop/detach).
    /// play() llega desde MCSession.callbackQueue, el UDP universal y el transporte de internet.
    /// Orden de toma: lifecycleLock → gateLock. Nunca se para un nodo con gateLock tomado: stop()
    /// del nodo espera a sus completion handlers, que toman gateLock.
    private let lifecycleLock = NSLock()
    private var gateGeneration = 0
    private static func nowMs() -> Int { Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

    /// Códec de envío (selector de Ajustes). El receptor decodifica por el byte de cada paquete.
    private var codec: AudioCodec = PCMCodec()
    var codecChoice: AudioCodecChoice = .pcm {
        didSet { codec = codecChoice.make() }
    }
    private let receiveDecoder = ReceiveDecoder()
    /// Ahorro de datos: solo se envía con voz detectada (pre-roll 200 ms, hangover 800 ms).
    var dataSaverEnabled = true
    let voiceGate = VoiceActivityGate()
    var onVoiceStateChange: ((Bool) -> Void)?
    private var lastVoiceState = false
    private func publishVoiceState(_ active: Bool) {
        guard active != lastVoiceState else { return }
        lastVoiceState = active
        onVoiceStateChange?(active)
    }
    /// Realce de voz (filtro paso-banda + noise gate), igual que iOS. Limpia el
    /// "gis"/estática del micrófono de la Mac antes de enviar.
    private let voiceEnhancer = VoiceEnhancer()

    init() {
        // Gate un poco más alto que iOS: la Mac con bocinas+mic abiertos capta
        // más ruido de fondo; corta mejor el "gis" entre palabras.
        voiceEnhancer.gateThreshold = 0.02
        self.networkFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Self.networkSampleRate,
            channels: Self.networkChannels,
            interleaved: true
        )!
    }

    func start() throws {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        guard !isRunning else { return }

        // NOTA: en macOS, setVoiceProcessingEnabled suele fallar (error -10875)
        // y deja el engine en estado inconsistente. Lo omitimos: el eco se maneja
        // con push-to-talk (micrófono abierto solo al hablar) o audífonos.
        // Cada emisor tiene su propio AVAudioPlayerNode (se crea con su primer paquete); el mixer los suma.
        playbackFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.networkSampleRate,
            channels: Self.networkChannels,
            interleaved: false
        )!
        // Tap del micrófono con format: nil. El formato real del inputNode no
        // está listo inmediatamente tras activar voiceProcessing (sale sr=0), así
        // que pasar un formato explícito ahí rompe el engine. Con nil, el engine
        // usa el formato real vigente y el conversor se crea con el formato de
        // cada buffer entrante (igual que iOS).
        let input = engine.inputNode
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            self?.handleCaptured(buffer)
        }

        // Crea y conecta mainMixer→salida ANTES de arrancar; si se hace con el motor corriendo el
        // reproductor queda "disconnected" y play() lanza NSException.
        _ = engine.mainMixerNode
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        gateLock.lock(); isRunning = true; gateLock.unlock()
        alog.info("engine iniciado OK")
    }

    func stop() {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        guard isRunning else { return }
        // Primero se marca apagado (play() descarta y no programa más) y se para el motor;
        // después se sueltan los nodos, sin gateLock tomado.
        gateLock.lock()
        isRunning = false
        gateGeneration += 1
        let old = Array(sources.values)
        sources.removeAll()
        for src in old { retireLocked(src) }
        gateLock.unlock()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        for src in old { release(src) }
        captureConverter = nil
        captureRemainder = Data()
        receiveDecoder.reset()
    }

    // MARK: - Captura

    private var capCount = 0
    private func handleCaptured(_ buffer: AVAudioPCMBuffer) {
        capCount += 1
        if capCount % 50 == 1 {
            alog.info("tap buffer #\(self.capCount) transmit=\(self.isTransmitting) frames=\(buffer.frameLength)")
        }
        guard isTransmitting else { return }
        if captureConverter == nil || captureConverter?.inputFormat != buffer.format {
            captureConverter = AVAudioConverter(from: buffer.format, to: networkFormat)
        }
        guard let converter = captureConverter else { return }
        let ratio = Self.networkSampleRate / buffer.format.sampleRate
        let cap = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: networkFormat, frameCapacity: cap) else { return }
        var consumed = false
        let status = converter.convert(to: out, error: nil) { _, s in
            if consumed { s.pointee = .noDataNow; return nil }
            consumed = true; s.pointee = .haveData; return buffer
        }
        guard status != .error, out.frameLength > 0 else {
            alog.error("conversion captura fallo o vacia")
            return
        }
        // Realce de voz in-place sobre el buffer 16 kHz mono: filtro paso-banda
        // de voz (300–3400 Hz) + noise gate. Esto quita el "gis"/estática del
        // micrófono de la Mac antes de enviar (igual que hace el iPhone).
        if let ch = out.int16ChannelData {
            voiceEnhancer.process(ch[0], count: Int(out.frameLength), sampleRate: Self.networkSampleRate)
        }
        guard let data = Self.data(from: out) else { return }
        // El tap puede entregar bloques de ~100 ms: se parten en tramas de 20 ms para que
        // quepan en el relay de internet (≤ 1180 B).
        for frame in CaptureFraming.splitFrames(pending: &captureRemainder, new: data) {
            let toSend = dataSaverEnabled ? voiceGate.process(frame) : [frame]
            if dataSaverEnabled { publishVoiceState(voiceGate.isActive) }
            for f in toSend {
                guard let payload = codec.encode(f) else { continue }
                var packet = Data([codec.codecId])
                packet.append(payload)
                if capCount % 50 == 2 { alog.info("enviando audio \(packet.count) bytes") }
                onCapturedAudio?(packet)
            }
        }
    }
    /// Resto de PCM que no completa una trama de 20 ms; se une al siguiente bloque.
    private var captureRemainder = Data()

    // MARK: - Reproducción

    private var playCount = 0
    /// Reproduce un paquete de audio entrante (1 byte de códec + datos: PCM, Opus o ADPCM; otro códec se descarta).
    /// `source` identifica al emisor (vecino de transporte); cada uno tiene su propio jitter buffer.
    func play(_ packet: Data, source: String = "") {
        gateLock.lock()
        let running = isRunning && engine.isRunning
        gateLock.unlock()
        guard running else { return }   // audio apagado o motor parado: se descarta el paquete
        guard packet.count > 1 else { return }
        playCount += 1
        let codecByte = packet[packet.startIndex]
        if playCount % 50 == 1 {
            alog.info("play #\(self.playCount) bytes=\(packet.count) codec=\(codecByte)")
        }
        guard let payload = receiveDecoder.decode(packet: packet, source: source) else {
            if playCount % 50 == 1 { alog.error("play: códec \(codecByte) no decodificable, descartado") }
            return
        }
        guard let inBuffer = Self.buffer(from: payload, format: networkFormat),
              let src = sourceFor(source), let converter = src.converter else { return }
        let targetFormat = converter.outputFormat
        let ratio = targetFormat.sampleRate / networkFormat.sampleRate
        let cap = AVAudioFrameCount(Double(inBuffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: cap) else { return }
        var consumed = false
        let status = converter.convert(to: out, error: nil) { _, s in
            if consumed { s.pointee = .noDataNow; return nil }
            consumed = true; s.pointee = .haveData; return inBuffer
        }
        guard status != .error, out.frameLength > 0 else { return }
        gateLock.lock()
        if src.alive, isRunning { schedule(src.gate.push(out, nowMs: Self.nowMs()), src: src, generation: gateGeneration) }
        gateLock.unlock()
    }

    private func sourceFor(_ key: String) -> Source? {
        gateLock.lock()
        if isRunning, let s = sources[key] { s.lastUsedMs = Self.nowMs(); gateLock.unlock(); return s }
        gateLock.unlock()

        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        // AVAudioPlayerNode.play lanza NSException si el motor no corre o el nodo no está conectado:
        // con el audio apagado no se crean fuentes y el paquete se descarta.
        guard isRunning, engine.isRunning, let fmt = playbackFormat else { return nil }
        gateLock.lock()
        if let s = sources[key] { s.lastUsedMs = Self.nowMs(); gateLock.unlock(); return s }
        var evicted: Source?
        if sources.count >= Self.maxSources,
           let oldest = sources.min(by: { $0.value.lastUsedMs < $1.value.lastUsedMs }) {
            retireLocked(oldest.value); sources[oldest.key] = nil; evicted = oldest.value
        }
        gateLock.unlock()
        if let evicted { release(evicted) }
        let src = Source(converter: AVAudioConverter(from: networkFormat, to: fmt))
        src.lastUsedMs = Self.nowMs()
        engine.attach(src.node)
        engine.connect(src.node, to: engine.mainMixerNode, format: fmt)
        guard src.node.engine === engine, engine.isRunning,
              !engine.outputConnectionPoints(for: src.node, outputBus: 0).isEmpty,
              !engine.outputConnectionPoints(for: engine.mainMixerNode, outputBus: 0).isEmpty else {
            if src.node.engine === engine { engine.detach(src.node) }
            return nil
        }
        src.node.play()
        gateLock.lock(); sources[key] = src; gateLock.unlock()
        return src
    }

    /// Marca la fuente como muerta (no se programa más en ella). Llamar con gateLock tomado.
    private func retireLocked(_ src: Source) {
        src.alive = false
        src.gate.reset()
    }

    /// Para y suelta el nodo. Llamar con lifecycleLock tomado y SIN gateLock.
    private func release(_ src: Source) {
        guard src.node.engine === engine else { return }
        src.node.stop()
        engine.detach(src.node)
    }

    /// Programa lo que liberó el gate (llamar con gateLock tomado para conservar el orden).
    private func schedule(_ rel: PlaybackJitterGate<AVAudioPCMBuffer>.Release, src: Source, generation: Int) {
        if rel.concealGap, let last = src.lastScheduled, let c = PlaybackJitterGate<AVAudioPCMBuffer>.concealment(from: last) {
            src.node.scheduleBuffer(c, at: nil, options: [], completionHandler: nil)
        }
        if let l = rel.items.last { src.lastScheduled = l }
        for (i, buf) in rel.items.enumerated() {
            var when: AVAudioTime?
            if i == 0, let d = rel.startDelayMs {
                if let ch = buf.floatChannelData {   // arranque suave tras un hueco: sin clic
                    let n = min(64, Int(buf.frameLength))
                    for k in 0..<n { ch[0][k] *= Float(k + 1) / Float(n) }
                }
                when = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: Double(d) / 1000))
            }
            src.node.scheduleBuffer(buf, at: when, options: [], completionCallbackType: .dataPlayedBack) { [weak self, weak src] _ in
                guard let self, let src else { return }
                self.gateLock.lock()
                if self.gateGeneration == generation, src.alive {
                    self.schedule(src.gate.played(nowMs: Self.nowMs()), src: src, generation: generation)
                }
                self.gateLock.unlock()
            }
        }
    }

    // MARK: - Serialización PCM Int16 <-> Data

    private static func data(from buffer: AVAudioPCMBuffer) -> Data? {
        guard let ch = buffer.int16ChannelData else { return nil }
        return Data(bytes: ch[0], count: Int(buffer.frameLength) * MemoryLayout<Int16>.size)
    }

    private static func buffer(from data: Data, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(data.count / MemoryLayout<Int16>.size)
        guard frames > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let ch = buf.int16ChannelData else { return nil }
        buf.frameLength = frames
        data.withUnsafeBytes { raw in
            if let base = raw.bindMemory(to: Int16.self).baseAddress {
                ch[0].update(from: base, count: Int(frames))
            }
        }
        return buf
    }

    /// Pide permiso de micrófono (macOS). Llama a completion con el resultado.
    static func requestMicPermission(_ completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                DispatchQueue.main.async { completion(ok) }
            }
        default: completion(false)
        }
    }
}
