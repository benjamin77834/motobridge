import Foundation

/// Parte el audio capturado en tramas fijas de 20 ms (320 muestras Int16 a 16 kHz = 640 B)
/// para que cada datagrama quepa en el relay de internet (≤ 1180 B). Igual que iOS y Android.
enum CaptureFraming {
    static let frameBytes = 320 * MemoryLayout<Int16>.size
    /// Concatena `new` a `pending` y devuelve todas las tramas completas; el resto queda en `pending`.
    static func splitFrames(pending: inout Data, new: Data, frameBytes: Int = CaptureFraming.frameBytes) -> [Data] {
        pending.append(new)
        var frames: [Data] = []
        while pending.count >= frameBytes {
            frames.append(Data(pending.prefix(frameBytes)))
            pending = Data(pending.dropFirst(frameBytes))
        }
        return frames
    }
}
