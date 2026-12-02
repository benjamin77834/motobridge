import Foundation

/// Detector de actividad de voz por energía ("ahorro de datos"). Foundation puro: lo comparten iOS y Mac
/// y Android lo porta con los mismos parámetros (VoiceActivityGate.kt).
///
/// Se aplica por trama de 20 ms (320 muestras Int16, 16 kHz) DESPUÉS de VoiceEnhancer y ANTES de codificar:
/// devuelve las tramas que hay que enviar (vacío = no enviar nada).
/// - Suelo de ruido adaptativo: baja al instante al valor de la trama; sube lento (1 %/trama en espera,
///   0,5 %/trama mientras se envía) y se limita a `maxFloor`. Umbral = max(suelo × 3, 0,02).
///   El viento estacionario sube el suelo hasta quedar por debajo del umbral y deja de disparar.
/// - Pre-roll: las últimas 10 tramas (200 ms) se envían junto con la primera trama con voz.
/// - Hangover: 40 tramas (800 ms) más tras la última trama con voz.
/// Limitación: si VoiceEnhancer normaliza el viento a un nivel parecido al de la voz, el nivel no los distingue;
/// el gate del enhancer (gateThreshold) ya lo cierra en la mayoría de los casos.
final class VoiceActivityGate {
    static let preRollFrames = 10
    static let hangoverFrames = 40
    static let minThreshold: Float = 0.02
    static let thresholdFactor: Float = 3
    static let minFloor: Float = 0.0005
    static let maxFloor: Float = 0.05
    static let idleRise: Float = 1.01
    static let activeRise: Float = 1.005

    private(set) var isActive = false
    private(set) var noiseFloor: Float = VoiceActivityGate.minFloor
    private var hangover = 0
    private var preRoll: [Data] = []
    private let lock = NSLock()

    var threshold: Float { max(noiseFloor * Self.thresholdFactor, Self.minThreshold) }

    /// Procesa una trama PCM Int16 LE. Devuelve las tramas a enviar, en orden.
    func process(_ frame: Data) -> [Data] {
        lock.lock(); defer { lock.unlock() }
        let level = Self.rms(frame)
        let voice = level > threshold
        // El suelo se actualiza con el nivel de la trama (antes de decidir la siguiente).
        if level < noiseFloor {
            noiseFloor = max(Self.minFloor, level)
        } else {
            noiseFloor = min(Self.maxFloor, noiseFloor * (isActive ? Self.activeRise : Self.idleRise))
        }
        if voice {
            hangover = Self.hangoverFrames
            if !isActive {
                isActive = true
                let out = preRoll + [frame]
                preRoll.removeAll()
                return out
            }
            return [frame]
        }
        if isActive {
            if hangover > 0 {
                hangover -= 1
                return [frame]
            }
            isActive = false
        }
        preRoll.append(frame)
        if preRoll.count > Self.preRollFrames { preRoll.removeFirst(preRoll.count - Self.preRollFrames) }
        return []
    }

    /// Vuelve a escucha y borra el pre-roll (p. ej. al cerrar el micrófono).
    func reset() {
        lock.lock(); isActive = false; hangover = 0; preRoll.removeAll(); lock.unlock()
    }

    /// RMS normalizado 0..1 de una trama PCM Int16 LE.
    static func rms(_ frame: Data) -> Float {
        let n = frame.count / 2
        guard n > 0 else { return 0 }
        var sum: Double = 0
        frame.withUnsafeBytes { raw in
            for i in 0..<n {
                let v = Double(Int16(bitPattern: UInt16(raw[2 * i]) | (UInt16(raw[2 * i + 1]) << 8))) / 32768.0
                sum += v * v
            }
        }
        return Float((sum / Double(n)).squareRoot())
    }
}
