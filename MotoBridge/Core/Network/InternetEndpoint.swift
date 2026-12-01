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
}
