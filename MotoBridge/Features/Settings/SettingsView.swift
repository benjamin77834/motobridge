import SwiftUI

/// Pantalla Settings: dispositivos, diagnóstico, permisos y acerca de.
/// Ajuste "Diagnóstico": muestra las pantallas técnicas. Apagado por defecto.
enum DiagnosticsSetting {
    static let key = "diagnosticsEnabled"
}

struct SettingsView: View {
    @EnvironmentObject private var logger: Logger
    @AppStorage(DiagnosticsSetting.key) private var diagnosticsEnabled = false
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
            Section("Diagnóstico") {
                Toggle("Mostrar herramientas de diagnóstico", isOn: $diagnosticsEnabled)
                if diagnosticsEnabled {
                    NavigationLink("Diagnostics") {
                        LogView()
                    }
                }
                Text("Muestra en el menú el estado de dispositivos, el diagnóstico de audio y compartir el log.")
                    .font(.caption).foregroundStyle(.secondary)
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
                NavigationLink("Licencias de código abierto") {
                    LicensesView()
                }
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

/// Avisos de licencia de componentes de terceros.
struct LicensesView: View {
    var body: some View {
        ScrollView {
            Text(Self.text).font(.caption).padding()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Licencias")
    }

    static let text = """
    Opus codec (libopus)
    Copyright 2001-2011 Xiph.Org, Skype Limited, Octasic, Jean-Marc Valin, Timothy B. Terriberry, CSIRO, Gregory Maxwell, Mark Borgerding, Erik de Castro Lopo

    swift-opus
    BSD 3-Clause License. Copyright (c) 2021, Alta Software. All rights reserved.

    Redistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met:

    - Redistributions of source code must retain the above copyright notice, this list of conditions and the following disclaimer.
    - Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following disclaimer in the documentation and/or other materials provided with the distribution.
    - Neither the name of the copyright holder nor the names of its contributors may be used to endorse or promote products derived from this software without specific prior written permission.

    THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
    """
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
