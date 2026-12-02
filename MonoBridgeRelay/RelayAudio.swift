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
    /// y su conversor de muestreo. Todo se toca con `gateLock` tomado.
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

        engine.prepare()
        try engine.start()
        isRunning = true
        alog.info("engine iniciado OK")
    }

    func stop() {
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        gateLock.lock()
        for src in sources.values { removeLocked(src) }
        sources.removeAll()
        gateGeneration += 1
        gateLock.unlock()
        engine.stop()
        captureConverter = nil
        captureRemainder = Data()
        receiveDecoder.reset()
        isRunning = false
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
        guard isRunning else { alog.error("play: engine no corriendo"); return }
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
        if src.alive { schedule(src.gate.push(out, nowMs: Self.nowMs()), src: src, generation: gateGeneration) }
        gateLock.unlock()
    }

    private func sourceFor(_ key: String) -> Source? {
        gateLock.lock(); defer { gateLock.unlock() }
        if let s = sources[key] { s.lastUsedMs = Self.nowMs(); return s }
        guard let fmt = playbackFormat else { return nil }
        if sources.count >= Self.maxSources,
           let oldest = sources.min(by: { $0.value.lastUsedMs < $1.value.lastUsedMs }) {
            removeLocked(oldest.value); sources[oldest.key] = nil
        }
        let src = Source(converter: AVAudioConverter(from: networkFormat, to: fmt))
        src.lastUsedMs = Self.nowMs()
        engine.attach(src.node)
        engine.connect(src.node, to: engine.mainMixerNode, format: fmt)
        src.node.play()
        sources[key] = src
        return src
    }

    private func removeLocked(_ src: Source) {
        src.alive = false
        src.gate.reset()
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
