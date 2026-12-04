import SwiftUI

@main
struct MotoBridgeApp: App {
    @StateObject private var appState = AppState()
    @State private var safetyAccepted = SafetyNotice.isAccepted()

    init() {
        // El delegado de WatchConnectivity debe existir antes de que llegue un
        // mensaje del reloj (la app puede lanzarse en segundo plano).
        WatchBridge.shared.activate()
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                // El Network Bridge es la función principal → vista de inicio.
                NetworkBridgeView()
            }
            .environmentObject(appState)
            .environmentObject(appState.audioSession)
            .environmentObject(appState.logger)
            .preferredColorScheme(.dark) // Dark Mode por defecto (sección 12)
            .fullScreenCover(isPresented: Binding(get: { !safetyAccepted }, set: { _ in })) {
                SafetyNoticeView {
                    SafetyNotice.accept()
                    safetyAccepted = true
                }
                .preferredColorScheme(.dark)
            }
        }
    }
}
