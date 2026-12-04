import Foundation

/// Servidor del relay de internet escrito como "host:puerto".
enum InternetEndpoint {
    static func parse(_ text: String) -> (host: String, port: UInt16)? {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = s.lastIndex(of: ":") else { return nil }
        let host = String(s[s.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
        let portText = String(s[s.index(after: colon)...])
        guard !host.isEmpty, !portText.isEmpty, portText.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = UInt16(portText), port >= 1 else { return nil }
        return (host, port)
    }

    /// Servidor fijo por defecto. Solo se cambia a mano en el campo de servidor.
    static let defaultServer = "monogateway.monkeyfon.com:47800"
    /// Servidor efectivo: el texto si no está vacío; si está vacío, el dominio fijo.
    /// Un texto no vacío e inválido devuelve nil (no se conecta a un destino inesperado).
    static func resolve(_ text: String) -> (host: String, port: UInt16)? {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return parse(s.isEmpty ? defaultServer : s)
    }
    /// Valor guardado de versiones anteriores: un servidor con IP literal (antes se escribía
    /// a mano) se descarta para usar el dominio fijo. Un dominio personalizado se conserva.
    static func migratedSaved(_ text: String) -> String {
        guard let ep = parse(text) else { return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : text }
        let parts = ep.host.split(separator: ".", omittingEmptySubsequences: false)
        let isIPv4 = parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }
        return isIPv4 ? "" : text
    }
    /// Texto para compartir con otro rider.
    static func shareText(server: String, code: String) -> String {
        let s = server.trimmingCharacters(in: .whitespacesAndNewlines)
        return "Mono Bridge: grupo por internet\nServidor: \(s.isEmpty ? defaultServer : s)\nCódigo: \(code.trimmingCharacters(in: .whitespacesAndNewlines))"
    }
    /// Si se pega el texto compartido, extrae solo el código; si no, devuelve el texto tal cual.
    static func extractCode(_ text: String) -> String {
        guard let r = text.range(of: "Código:") else { return text }
        let rest = text[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
    }
}
