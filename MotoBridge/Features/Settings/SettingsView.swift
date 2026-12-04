import SwiftUI

/// Pantalla Settings: dispositivos, permisos y acerca de.
struct SettingsView: View {
    @EnvironmentObject private var logger: Logger
    static let privacyURL = URL(string: "https://motobridge.monkeyfon.com/privacy.html")!
    static let supportEmail = "benjamin@monkeyphone.net"

    private var versionText: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "?"
        let b = info?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }

    var body: some View {
        List {
            Section("Device Management") {
                Text("La conexión Bluetooth de tus cascos se gestiona en Ajustes de iOS.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            NavigationLink("Diagnostics") {
                LogView()
            }
            Section("Permissions") {
                Text("Bluetooth, red local y micrófono se solicitan solo cuando son necesarios.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("About") {
                infoRow("App", "Mono Bridge")
                infoRow("Versión", versionText)
                Link("Política de privacidad", destination: Self.privacyURL)
                Link("Soporte: \(Self.supportEmail)", destination: URL(string: "mailto:\(Self.supportEmail)")!)
            }
        }
        .navigationTitle("Settings")
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value)
        }
    }
}

/// Vista del log central en vivo.
struct LogView: View {
    @EnvironmentObject private var logger: Logger

    var body: some View {
        List(logger.entries.reversed()) { entry in
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(entry.level.rawValue)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(color(for: entry.level))
                    Text(entry.category.rawValue)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text(entry.message).font(.caption)
            }
        }
        .navigationTitle("Logs")
        .toolbar {
            Button("Limpiar") { logger.clear() }
        }
    }

    private func color(for level: LogLevel) -> Color {
        switch level {
        case .debug: return .secondary
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }
}

#Preview {
    NavigationStack {
        SettingsView().environmentObject(Logger.shared)
    }
    .preferredColorScheme(.dark)
}
