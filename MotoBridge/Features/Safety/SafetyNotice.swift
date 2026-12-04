import SwiftUI

/// Aviso de seguridad al conducir. Se muestra en el primer uso y hasta que el usuario lo acepta.
enum SafetyNotice {
    static let acceptedKey = "safetyNoticeAccepted"

    static func isAccepted(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: acceptedKey)
    }

    static func accept(_ defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: acceptedKey)
    }
}

struct SafetyNoticeView: View {
    let onAccept: () -> Void
    @State private var understood = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 44)).foregroundStyle(.yellow)
                Text("Seguridad al conducir").font(.title.bold())
                Text("Configura Mono Bridge antes de arrancar. No manipules el teléfono mientras conduces.")
                Text("Cumple las leyes de tu país sobre el uso de cascos y auriculares al conducir.")
                Text("El botón EMERGENCIA solo avisa a los miembros de tu grupo. No llama a servicios de emergencia (911, 112 u otros).")
                Toggle("He leído y entiendo este aviso", isOn: $understood)
                    .padding(.top, 8)
                Button {
                    onAccept()
                } label: {
                    Text("Continuar").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!understood)
            }
            .padding(24)
        }
        .interactiveDismissDisabled()
    }
}
