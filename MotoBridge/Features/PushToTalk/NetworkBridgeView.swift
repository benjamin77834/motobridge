import SwiftUI
import MultipeerConnectivity

/// Pantalla del bridge por red local (prototipo FASE 4).
/// Permite probar audio en vivo entre dos dispositivos (iPhone <-> iPad).
struct NetworkBridgeView: View {
    @StateObject private var controller = NetworkBridgeController.shared
    @ObservedObject private var multipeerMetrics = MultipeerMetrics.shared
    @State private var riderNameField = UserDefaults.standard.string(forKey: "riderName") ?? ""

    @State private var promptNameField = ""
    @State private var showSettings = false
    @AppStorage(DiagnosticsSetting.key) private var diagnosticsEnabled = false
    @State private var logShare: ShareItem?
    @State private var messageField = ""
    @State private var showSubgroups = false

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                // PANTALLA PRINCIPAL SIMPLE (uso en moto):
                if let notice = controller.pickupNotice {
                    Label(notice, systemImage: "phone.arrow.down.left")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Color.blue.opacity(0.15))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel(notice)
                }
                if controller.walkieMode {
                    walkieActiveBanner
                }
                if controller.micPermissionDenied {
                    micDeniedBanner
                }
                if !controller.unknownCodecRiders.isEmpty {
                    unknownCodecBanner
                }
                statusCard          // estado + iniciar/detener
                nearbyDevicesCard   // dispositivos cercanos: toca para conectar (tipo Bluetooth)
                radarCard           // LED de cercanía de cada rider
                outputCard          // switch Cascos <-> Bocinas (arriba, fácil alcance)
                walkieCard          // modo walkie-talkie (altavoz del teléfono)
                pttCard             // botón de hablar + manos libres
                messageCard         // mensaje escrito leído por voz
                quickChannelCard    // privado rápido + volver al grupo
                alarmCard           // emergencia
                settingsButton      // abre Configuración (todo lo demás)
            }
            .padding()
        }
        .navigationTitle("Mono Bridge")
        .onAppear {
            // NO activamos la sesión de grabación aquí: hacerlo al abrir la app
            // accede al micrófono en frío y puede terminar el proceso en un
            // dispositivo limpio (causa del rechazo de Apple por crash al inicio).
            // La detección de audífonos ocurre por el observador de routeChange
            // y al pulsar "Detectar audífonos" o "Iniciar bridge".
            controller.refreshMusicState()
            controller.refreshMicPermission()
            controller.checkNamePrompt(.appOpen)
        }
        .alert("¿Cuál es tu nombre?", isPresented: $controller.showNamePrompt) {
            TextField("Nombre", text: $promptNameField)
            Button("Guardar") {
                controller.submitNamePrompt(promptNameField)
                riderNameField = controller.riderName
            }
            Button("Omitir", role: .cancel) { controller.skipNamePrompt() }
        } message: {
            Text("Así te verán los demás riders. Si lo omites usaremos \(controller.suggestedRiderName). Puedes cambiarlo en Ajustes.")
        }
        .onChange(of: controller.showNamePrompt) { _, shown in
            if shown { promptNameField = controller.suggestedRiderName }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            controller.refreshMicPermission()
        }
        .sheet(item: $logShare) { item in
            ShareSheet(items: [item.url])
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                ScrollView {
                    VStack(spacing: 18) {
                        riderNameCard
                        audioSetupCard
                        modeSelectorCard
                        coexistCard
                        voiceCommandsCard
                        peersCard
                        metricsCard
                        diagnosticCard
                        tipCard
                    }
                    .padding()
                }
                .navigationTitle("Configuración")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Listo") { showSettings = false }
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(role: .destructive) {
                    controller.shutdown()
                } label: {
                    Label("Apagar", systemImage: "power")
                        .foregroundStyle(.red)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if diagnosticsEnabled {
                        NavigationLink {
                            DashboardView()
                        } label: {
                            Label("Estado de dispositivos", systemImage: "dot.radiowaves.left.and.right")
                        }
                        NavigationLink {
                            AudioDiagnosticsView()
                        } label: {
                            Label("Audio Diagnostics", systemImage: "waveform")
                        }
                        Button {
                            if let url = Logger.shared.exportToFile() {
                                logShare = ShareItem(url: url)
                            }
                        } label: {
                            Label("Compartir log", systemImage: "square.and.arrow.up")
                        }
                    }
                    NavigationLink {
                        HotspotGuideView()
                    } label: {
                        Label(HotspotGuideContent.entryTitle, systemImage: "wifi")
                    }
                    NavigationLink {
                        SettingsView()
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
    }

    // MARK: - Cards

    // Botón para abrir la configuración (todo lo de setup).
    private var settingsButton: some View {
        Button {
            showSettings = true
        } label: {
            Label("Configuración", systemImage: "gearshape.fill")
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 50)
        }
        .buttonStyle(.bordered)
    }

    // Canal privado rápido: elegir con quién hablar en privado desde la principal.
    private var quickChannelCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Canal").font(.headline)
            if controller.connectedPeers.isEmpty {
                Text("Sin riders conectados aún.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let priv = controller.privatePeerName {
                HStack {
                    Image(systemName: "lock.fill").foregroundStyle(.orange)
                    Text("Privado con \(priv)").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("Volver al grupo") { controller.backToGroup() }
                        .buttonStyle(.borderedProminent).tint(.orange)
                }
            } else if let sg = controller.activeSubgroupName {
                HStack {
                    Image(systemName: "person.3.fill").foregroundStyle(.purple)
                    Text("Hablando al grupo \(sg)").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("Volver al grupo") { controller.backToGroup() }
                        .buttonStyle(.borderedProminent).tint(.purple)
                }
            } else {
                Text("Toca un rider para hablar en privado (sigues oyendo al grupo):")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(controller.connectedPeers) { peer in
                    Button {
                        controller.startPrivate(with: peer.name)
                    } label: {
                        HStack {
                            Image(systemName: "lock").foregroundStyle(.blue)
                            Text(peer.name)
                            Spacer()
                            Text("Privado").font(.caption.weight(.bold)).foregroundStyle(.blue)
                        }
                    }
                    .buttonStyle(.bordered)
                }

                // Subgrupos guardados: hablar a varios riders a la vez.
                if !controller.subgroups.isEmpty {
                    Divider()
                    Text("Grupos privados:").font(.caption).foregroundStyle(.secondary)
                    ForEach(controller.subgroups) { sg in
                        Button {
                            controller.startSubgroup(sg.name)
                        } label: {
                            HStack {
                                Image(systemName: "person.3").foregroundStyle(.purple)
                                Text(sg.name)
                                Spacer()
                                Text("\(sg.members.count) riders").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }

                Button {
                    showSubgroups = true
                } label: {
                    Label("Gestionar grupos privados", systemImage: "person.3.sequence.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
        .sheet(isPresented: $showSubgroups) {
            SubgroupEditor(controller: controller)
        }
    }

    private var statusColor: Color {
        switch controller.state {
        case .connected: return .green
        case .connecting: return .yellow
        case .notConnected: return .red
        }
    }

    private var statusIcon: String {
        switch controller.state {
        case .connected: return "checkmark.circle.fill"
        case .connecting: return "arrow.triangle.2.circlepath"
        case .notConnected: return "xmark.circle.fill"
        }
    }

    // Dispositivos cercanos: pantalla tipo Bluetooth para VER y CONECTAR con un
    // toque. Pensada para iPhone↔iPhone cuando el automático no conecta: ves al
    // otro iPhone y le das clic para emparejar. Aparece con el bridge iniciado.
    @ViewBuilder private var nearbyDevicesCard: some View {
        if controller.isRunning && controller.mode != .universal {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(.blue)
                    Text("DISPOSITIVOS CERCANOS").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    if controller.isScanning { ProgressView().scaleEffect(0.7) }
                }

                // Botón Buscar: enciende/apaga el escaneo. Apagarlo ahorra pila
                // (no busca ni se anuncia). Enciéndelo solo para emparejar.
                Button {
                    controller.toggleScan()
                } label: {
                    Label(controller.isScanning ? "Buscando… (toca para detener)" : "Buscar dispositivos",
                          systemImage: controller.isScanning ? "stop.circle" : "magnifyingglass")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(controller.isScanning ? .orange : .blue)

                if !controller.isScanning {
                    Text("El escaneo está apagado para ahorrar batería. Enciéndelo para buscar y conectar iPhones cercanos.")
                        .font(.caption2).foregroundStyle(.secondary)
                }

                // Conectados (verde, con check).
                ForEach(controller.connectedPeers) { peer in
                    HStack(spacing: 12) {
                        Image(systemName: "iphone.gen3").foregroundStyle(.green)
                        Text(peer.name).font(.body.weight(.semibold))
                        Spacer()
                        Label("Conectado", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold)).foregroundStyle(.green)
                            .labelStyle(.titleAndIcon)
                    }
                    .padding(.vertical, 6)
                }

                // Descubiertos pero NO conectados: botón grande "Conectar".
                let pendientes = controller.discoveredPeers.filter { d in
                    !controller.connectedPeers.contains(where: { $0.id == d.id })
                }
                ForEach(pendientes) { peer in
                    Button {
                        controller.connectToPeer(named: peer.name)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "iphone.gen3").foregroundStyle(.blue)
                            Text(peer.name).font(.body.weight(.semibold)).foregroundStyle(.primary)
                            Spacer()
                            Text("Conectar")
                                .font(.subheadline.weight(.bold))
                                .padding(.horizontal, 14).padding(.vertical, 6)
                                .background(Color.blue).foregroundStyle(.white)
                                .clipShape(Capsule())
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }

                if controller.isScanning && controller.connectedPeers.isEmpty && pendientes.isEmpty {
                    Text("Buscando… Asegúrate de que el otro iPhone también tenga el bridge iniciado, esté buscando y con el permiso de Red local activado.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(Color.blue.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 16))
        }
    }

    private var internetStatusColor: Color {
        switch controller.internetState {
        case .connected: return .green
        case .connecting: return .yellow
        case .notConnected: return .red
        }
    }
    private static func formatBytes(_ n: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }
    private var internetStatusRow: some View {
        HStack(spacing: 8) {
            Circle().fill(internetStatusColor).frame(width: 10, height: 10)
            Text(controller.internetStatusText)
                .font(.caption.weight(.semibold))
        }
    }
    private var statusCard: some View {
        VStack(spacing: 16) {
            // Banner de estado grande y de alto contraste (legible en moto).
            HStack(spacing: 14) {
                Image(systemName: statusIcon)
                    .font(.system(size: 40, weight: .bold))
                    .foregroundStyle(statusColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(controller.state.rawValue.uppercased())
                        .font(.title2.weight(.heavy))
                    Text(controller.connectedPeers.isEmpty
                         ? "Sin dispositivos"
                         : "\(controller.connectedPeers.count) rider(s) en el grupo")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .padding()
            .background(statusColor.opacity(0.18))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            if controller.internetEnabled { internetStatusRow.frame(maxWidth: .infinity, alignment: .leading) }

            // Consejo de conexión cuando el bridge corre pero nadie se ha unido.
            if !controller.connectionHint.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle.fill").foregroundColor(.blue)
                    Text(controller.connectionHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.blue.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            // Aviso del audífono preparándose.
            if !controller.headsetPreparing.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.8)
                    Text(controller.headsetPreparing).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // Audífono premium detectado: la app ya asumió la mejor config.
            if !controller.premiumHeadsetName.isEmpty {
                Label("\(controller.premiumHeadsetName): optimizado para hablar y oír por ellos (baja latencia).",
                      systemImage: "airpods")
                    .font(.caption).foregroundStyle(.green)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button {
                if controller.isRunning { controller.stop() } else { controller.start() }
            } label: {
                Text(controller.isRunning ? "DETENER" : "INICIAR BRIDGE")
                    .font(.title2.weight(.bold))
                    .frame(maxWidth: .infinity, minHeight: 64)
            }
            .buttonStyle(.borderedProminent)
            .tint(controller.isRunning ? .red : .green)
            if controller.isShutDown {
                Text("Apagado: bridge, red y audio detenidos. El micrófono está libre.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .cardStyle()
    }

    private var diagnosticCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Diagnóstico").font(.headline)
            row("Modo", controller.mode.rawValue)
            row("Este dispositivo", controller.localName)
            row("Descubiertos", "\(controller.discoveredPeers.count)")
            row("Conectados", "\(controller.connectedPeers.count)")

            if !controller.events.isEmpty {
                Divider()
                Text("Eventos").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(controller.events, id: \.self) { ev in
                    Text(ev).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
    }

    private var peersCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Dispositivos cercanos")
                .font(.headline)

            if controller.connectedPeers.isEmpty && controller.discoveredPeers.isEmpty {
                Text(controller.isRunning ? "Buscando…" : "Inicia el bridge para buscar dispositivos.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            ForEach(controller.connectedPeers) { peer in
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(peer.name)
                    Spacer()
                    // Botón de canal privado (susurro) con este rider.
                    if controller.privatePeerName == peer.name {
                        Button {
                            controller.backToGroup()
                        } label: {
                            Label("Volver al grupo", systemImage: "lock.fill")
                                .font(.caption.weight(.bold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                    } else {
                        Button {
                            controller.startPrivate(with: peer.name)
                        } label: {
                            Label("Privado", systemImage: "lock")
                                .font(.caption.weight(.bold))
                        }
                        .buttonStyle(.bordered)
                        .tint(.blue)
                    }
                }
            }

            // Indicador de canal privado activo.
            if let priv = controller.privatePeerName {
                HStack {
                    Image(systemName: "lock.fill").foregroundStyle(.orange)
                    Text("Privado con \(priv) — solo tu voz le llega a esta persona")
                        .font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button("Grupo") { controller.backToGroup() }
                        .font(.caption.weight(.bold))
                }
            }

            ForEach(controller.discoveredPeers.filter { d in !controller.connectedPeers.contains(where: { $0.id == d.id }) }) { peer in
                HStack {
                    Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(.blue)
                    Text(peer.name)
                    Spacer()
                    Text("Detectado").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // Radar: LED de color por rider según cercanía (saltos de mesh).
    @ViewBuilder private var radarCard: some View {
        if controller.isRunning && !controller.riderSignals.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("RADAR DE RIDERS").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(controller.riderSignals) { sig in
                    HStack(spacing: 10) {
                        Circle()
                            .fill(ledColor(sig.level))
                            .frame(width: 16, height: 16)
                            .shadow(color: ledColor(sig.level).opacity(0.7), radius: 4)
                        Text(sig.name).font(.subheadline.weight(.semibold))
                        Spacer()
                        if let path = sig.path, sig.level != .lost {
                            Text(path)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background((path == "Cerca" ? Color.green : Color.blue).opacity(0.2),
                                            in: Capsule())
                        }
                        Text(ledLabel(sig.level, hops: sig.hops))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text("🟢 cerca · 🟡 lejos · 🔴 fuera de alcance")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardStyle()
        }
    }

    private func ledColor(_ level: NetworkBridgeController.RiderSignal.Level) -> Color {
        switch level {
        case .near: return .green
        case .far: return .yellow
        case .lost: return .red
        }
    }
    private func ledLabel(_ level: NetworkBridgeController.RiderSignal.Level, hops: Int) -> String {
        switch level {
        case .near: return "cerca"
        case .far: return "lejos (\(hops) saltos)"
        case .lost: return "fuera de alcance"
        }
    }

    // Switch de salida: Cascos (intercom) <-> Bocinas (música de la moto).
    private var outputCard: some View {
        VStack(spacing: 8) {
            Text("SALIDA DE AUDIO").font(.caption.weight(.semibold)).foregroundStyle(.secondary)

            // Acceso rápido: si hay AirPods/Beats conectados, un toque los deja
            // como entrada+salida optimizada (sin entrar a Configuración).
            if !controller.premiumHeadsetName.isEmpty {
                Button {
                    controller.selectPremiumHeadset()
                } label: {
                    Label("Usar \(controller.premiumHeadsetName)", systemImage: "airpods")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
            }

            HStack(spacing: 10) {
                Button {
                    controller.setOutput(.headset)
                } label: {
                    Label("Cascos", systemImage: "headphones")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.borderedProminent)
                .tint(controller.outputTarget == .headset ? .green : .gray)

                Button {
                    controller.setOutput(.speakers)
                } label: {
                    Label("Bocinas", systemImage: "speaker.wave.2.fill")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.borderedProminent)
                .tint(controller.outputTarget == .speakers ? .green : .gray)
            }
            .disabled(!controller.isRunning || controller.autoMusicMode)

            // Play/Pausa de la música (Spotify/Apple Music) sin salir de la app.
            Button {
                controller.toggleMusic()
            } label: {
                Label(controller.musicPlaying ? "Pausar música" : "Reproducir música",
                      systemImage: controller.musicPlaying ? "pause.fill" : "play.fill")
                    .font(.subheadline.weight(.bold))
                    .frame(maxWidth: .infinity, minHeight: 48)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)

            if controller.rayBanDetected {
                Label("Ray-Ban Meta detectadas — subí el volumen de escucha automáticamente. Su botón no controla la app; usa el botón HABLAR o Siri.",
                      systemImage: "eyeglasses")
                    .font(.caption2).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Text(controller.autoMusicMode
                 ? "En modo automático la salida cambia sola al hablar."
                 : "Cascos = intercom con micrófono. Bocinas = música de la moto (CarPlay). El botón de música reproduce o pausa lo que esté sonando.")
                .font(.caption2).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .cardStyle()
        .onAppear { controller.refreshMusicState() }
    }

    // Modo Walkie-Talkie: altavoz + micrófono del teléfono, manos libres (sin
    // audífonos). Para campismo, cuevas y emergencias.
    private var walkieCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { controller.walkieMode },
                set: { controller.updateWalkieMode($0) }
            )) {
                Label("Modo Walkie-Talkie", systemImage: "dot.radiowaves.left.and.right")
                    .font(.headline)
            }
            .tint(.green)

            Text("Altavoz y micrófono del teléfono, manos libres. Para campismo, cuevas y emergencias (sin audífonos).")
                .font(.caption).foregroundStyle(.secondary)

            if controller.walkieMode {
                Text("Deja el teléfono y habla: todos se oyen por el altavoz. Conviene turnarse para hablar (puede haber algo de eco).")
                    .font(.caption2).foregroundStyle(.green)
            }
        }
        .cardStyle()
    }

    // Mensaje escrito → el casco del destinatario lo lee por voz (TTS).
    private var messageCard: some View {
        VStack(spacing: 8) {
            Text("MENSAJE ESCRITO").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            TextField("Escribe un mensaje…", text: $messageField, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...3)
            HStack(spacing: 10) {
                Button {
                    controller.sendTextMessage(messageField)
                    messageField = ""
                } label: {
                    Label("A todos", systemImage: "megaphone.fill")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)

                Button {
                    if let peer = controller.privatePeerName {
                        controller.sendTextMessage(messageField, privateTo: peer)
                        messageField = ""
                    } else if let sg = controller.activeSubgroupName {
                        controller.sendTextToSubgroup(messageField, subgroup: sg)
                        messageField = ""
                    }
                } label: {
                    Label(controller.activeSubgroupName != nil ? "Al grupo priv." : "Privado",
                          systemImage: controller.activeSubgroupName != nil ? "person.3.fill" : "lock.fill")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(.purple)
                .disabled(controller.privatePeerName == nil && controller.activeSubgroupName == nil)
            }
            .disabled(!controller.isRunning || messageField.trimmingCharacters(in: .whitespaces).isEmpty)

            Text({
                if let p = controller.privatePeerName { return "«Privado» lo lee solo \(p)." }
                if let s = controller.activeSubgroupName { return "«Al grupo priv.» lo lee el grupo \(s)." }
                return "Se lee por voz en el casco de todos. Para dirigirlo, elige un rider o grupo privado en Canal."
            }())
                .font(.caption2).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            // Estado de entrega del último mensaje (acuse de recibo).
            if !controller.lastMessageStatus.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: controller.lastMessageDeliveredTo.isEmpty ? "clock" : "checkmark.circle.fill")
                        .foregroundColor(controller.lastMessageDeliveredTo.isEmpty ? .secondary : .green)
                    Text(controller.lastMessageStatus)
                        .font(.caption2)
                        .foregroundColor(controller.lastMessageDeliveredTo.isEmpty ? .secondary : .green)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .cardStyle()
    }

    private var alarmCard: some View {
        VStack(spacing: 8) {
            Button {
                controller.sendAlarm()
            } label: {
                Label(controller.alarmActive ? "ALARMA ACTIVA" : "EMERGENCIA",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.title3.weight(.heavy))
                    .frame(maxWidth: .infinity, minHeight: 56)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(!controller.isRunning)

            Text("Envía una alerta de voz a TODO el grupo, aunque estén en privado o con música. Solo avisa a tu grupo: no llama a servicios de emergencia.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .cardStyle()
    }

    private var coexistCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: $controller.autoMusicMode) {
                Text("Música + intercom automático 🎵")
                    .font(.headline)
            }
            .tint(.green)
            Text("Ideal para Spotify/CarPlay en la moto: la música suena a todo volumen por las bocinas y baja sola cuando alguien habla; al terminar, vuelve la música. El micrófono se libera mientras nadie habla. Desactiva el modo llamada.")
                .font(.caption).foregroundStyle(.secondary)

            Divider()

            Toggle(isOn: $controller.coexistWithOtherAudio) {
                Text("No interrumpir música de la moto")
                    .font(.headline)
            }
            .tint(.green)
            .disabled(controller.useCallKit || controller.autoMusicMode)
            Text("Activado: la voz del intercom se suma sobre la música de CarPlay/Spotify sin pausarla (baja un poco al hablar).")
                .font(.caption).foregroundStyle(.secondary)

            Divider()

            Toggle(isOn: $controller.useCallKit) {
                Text("Modo llamada (micrófono de intercom)")
                    .font(.headline)
            }
            .tint(.blue)
            .disabled(controller.autoMusicMode)
            if let notice = controller.callKitNotice {
                Text(notice).font(.caption).foregroundStyle(.orange)
            }
            Text("Recomendado (activado). iOS trata el bridge como una llamada real: así los comandos de voz de Siri siguen funcionando aunque estés conectado, y se activa el micrófono de intercoms como el FreedConn. No compatible con 'no interrumpir música'. Si el bridge está activo, se reinicia solo al cambiarlo.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // Paso 0: nombre del rider (cómo te identificas en el grupo).
    private var riderNameCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Mi nombre").font(.headline)
            HStack {
                TextField(controller.suggestedRiderName, text: $riderNameField)
                    .textFieldStyle(.roundedBorder)
                Button("Guardar") {
                    controller.applyRiderName(riderNameField)
                }
                .buttonStyle(.borderedProminent)
                .disabled(riderNameField.isEmpty)
            }
            Text(controller.isRunning
                 ? "Se aplicará al detener el bridge."
                 : "Así te verán los demás motociclistas del grupo.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // Paso 1: configurar audio ANTES de conectar. Elegir micrófono y salida
    // (audífono/intercom) primero, para que la ruta quede seteada.
    private var audioSetupCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("1. Audio (elige primero)").font(.headline)

            Button {
                controller.prepareAudioRoutes()
            } label: {
                Label("Detectar audífonos / intercom", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.bordered)

            if controller.availableInputs.isEmpty {
                Text("Pulsa para detectar tus dispositivos de audio conectados.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            ForEach(controller.availableInputs) { input in
                Button {
                    controller.selectInput(input)
                } label: {
                    HStack {
                        Image(systemName: controller.selectedInputUID == input.id
                              ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading) {
                            Text(input.name)
                            Text(input.type).font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
                .buttonStyle(.plain)
            }

            Divider()
            Text("Escuchar por").font(.subheadline.weight(.semibold))
            HStack(spacing: 10) {
                Button { controller.selectOutputSpeaker(false) } label: {
                    Label("Audífono / Intercom", systemImage: "headphones")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.bordered)
                Button { controller.selectOutputSpeaker(true) } label: {
                    Label("Altavoz", systemImage: "speaker.wave.2.fill")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.bordered)
            }

            Button {
                controller.forceBluetoothMic()
            } label: {
                Label("Micrófono de intercom (modo llamada)", systemImage: "phone.arrow.up.right")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)

            Text("Entrada actual: \(controller.inputRoute)")
                .font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Image(systemName: controller.detectedQuality == .high ? "star.fill" : "waveform")
                    .foregroundStyle(controller.detectedQuality == .high ? .green : .secondary)
                Text("Calidad: \(controller.detectedQuality.rawValue)")
                    .font(.caption2)
                    .foregroundStyle(controller.detectedQuality == .high ? .green : .secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    /// Indicador de un canal en modo Auto: verde y fuerte si tiene conexión,
    /// tenue si no. Deja ver cuál canal está llevando la conexión.
    private func channelBadge(name: String, count: Int, hint: String) -> some View {
        let active = count > 0
        return HStack(spacing: 6) {
            Circle()
                .fill(active ? Color.green : Color.gray.opacity(0.4))
                .frame(width: 10, height: 10)
                .shadow(color: active ? Color.green.opacity(0.8) : .clear, radius: active ? 4 : 0)
            VStack(alignment: .leading, spacing: 0) {
                Text(active ? "\(name) · \(count)" : name)
                    .font(.caption.weight(active ? .bold : .regular))
                    .foregroundStyle(active ? .green : .secondary)
                Text(hint).font(.system(size: 9)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(active ? Color.green.opacity(0.12) : Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .frame(maxWidth: .infinity)
    }

    private var modeSelectorCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("2. Modo de conexión").font(.headline)
            HStack(spacing: 8) {
                ForEach(TransportMode.selectable) { m in
                    Button {
                        controller.setMode(m)
                    } label: {
                        Text(m.shortName)
                            .font(.subheadline.weight(.bold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(controller.mode == m ? .green : .gray)
                    .disabled(controller.isRunning)
                }
            }

            Text(controller.mode.explanation)
                .font(.caption).foregroundStyle(.secondary)

            // En modo Auto, mostrar los DOS canales y resaltar el que conecta.
            if controller.mode == .gateway && controller.isRunning {
                HStack(spacing: 10) {
                    channelBadge(name: "Apple", count: controller.applePeerCount,
                                 hint: "iPhone↔iPhone")
                    channelBadge(name: "WiFi", count: controller.universalPeerCount,
                                 hint: "Android / iPhone")
                }
                .padding(.top, 2)
            }

            if controller.isRunning {
                Text("Detén el bridge para cambiar de modo.")
                    .font(.caption2).foregroundStyle(.orange)
            }

            Divider()

            // Conexión entre iPhones: automática o manual (tipo escáner).
            Toggle(isOn: $controller.peerAutoConnect) {
                Text("Conectar iPhones automáticamente")
                    .font(.subheadline.weight(.semibold))
            }
            .tint(.green)
            Text(controller.peerAutoConnect
                 ? "Los iPhones se conectan solos al encontrarse."
                 : "Manual: elige abajo a qué iPhone conectarte (como escanear y emparejar).")
                .font(.caption2).foregroundStyle(.secondary)

            // Modo manual: lista de iPhones descubiertos para tocar y conectar.
            if !controller.peerAutoConnect && controller.isRunning {
                if controller.discoveredPeers.isEmpty {
                    Text("Buscando iPhones cercanos…")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(controller.discoveredPeers) { p in
                        let connected = controller.connectedPeers.contains { $0.name == p.name }
                        Button {
                            controller.connectToPeer(named: p.name)
                        } label: {
                            HStack {
                                Image(systemName: connected ? "checkmark.circle.fill" : "iphone.gen3")
                                    .foregroundStyle(connected ? .green : .blue)
                                Text(p.name)
                                Spacer()
                                Text(connected ? "Conectado" : "Conectar")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(connected ? .green : .blue)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(connected)
                    }
                }
            }

            Divider()

            Toggle(isOn: $controller.meshEnabled) {
                Text("Malla / relay (3+ motos)")
                    .font(.subheadline.weight(.semibold))
            }
            .tint(.blue)
            Text("Cada moto retransmite para extender el alcance en grupos grandes. Déjalo APAGADO para 2 dispositivos. Debe estar igual en todos.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    private var inputSelectorCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Micrófono").font(.headline)
                Spacer()
                Button {
                    controller.refreshInputs()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }

            if controller.availableInputs.isEmpty {
                Text("Inicia el bridge para ver las entradas disponibles.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            ForEach(controller.availableInputs) { input in
                Button {
                    controller.selectInput(input)
                } label: {
                    HStack {
                        Image(systemName: controller.selectedInputUID == input.id
                              ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading) {
                            Text(input.name)
                            Text(input.type).font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
                .buttonStyle(.plain)
            }

            Button {
                controller.forceBluetoothMic()
            } label: {
                Label("Usar micrófono del intercom (modo llamada)", systemImage: "phone.arrow.up.right")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.bordered)

            Text("Si el intercom (FreedConn) solo activa el micrófono en llamadas, pulsa el botón de arriba: fuerza el modo llamada y su micrófono HFP.")
                .font(.caption).foregroundStyle(.secondary)

            Divider()

            // Salida: dónde escuchas (dispositivo BT/auto o altavoz del teléfono).
            Text("Escuchar por").font(.subheadline.weight(.semibold))
            HStack(spacing: 10) {
                Button { controller.selectOutputSpeaker(false) } label: {
                    Label("Audífono / Intercom", systemImage: "headphones")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.bordered)
                Button { controller.selectOutputSpeaker(true) } label: {
                    Label("Altavoz", systemImage: "speaker.wave.2.fill")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.bordered)
            }
            Text("Ruta actual — Entrada: \(controller.inputRoute)")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    private var pttCard: some View {
        VStack(spacing: 14) {
            Text("TRANSMISIÓN")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)

            // Modo micrófono siempre abierto (toggle) para probar sin depender
            // del gesto de PTT. Útil para diagnosticar.
            Toggle(isOn: Binding(
                get: { controller.isTransmitting },
                set: { controller.setTransmitting($0) }
            )) {
                Text("Micrófono abierto")
                    .font(.title3.weight(.bold))
            }
            .toggleStyle(.switch)
            .tint(.green)

            Toggle(isOn: $controller.autoIntercom) {
                Text("Iniciar en intercom al conectar")
                    .font(.subheadline)
            }
            .tint(.green)
            Toggle(isOn: $controller.vibrateOnConnect) {
                Text("Vibrar al conectar")
                    .font(.subheadline)
            }
            .tint(.green)
            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: $controller.internetEnabled) {
                    Text("Conectar por internet")
                        .font(.subheadline)
                }
                .tint(.green)
                TextField("monogateway.monkeyfon.com:47800", text: $controller.internetServer)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .disabled(!controller.internetEnabled)
                TextField("Código de grupo", text: $controller.internetGroupCode)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .disabled(!controller.internetEnabled)
                if !controller.internetGroupCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ShareLink(item: InternetEndpoint.shareText(server: controller.internetServer, code: controller.internetGroupCode)) {
                        Label("Compartir", systemImage: "square.and.arrow.up")
                            .font(.subheadline)
                    }
                }
                if controller.internetEnabled { internetStatusRow }
                if controller.internetEnabled {
                    Text("Datos por internet (sesión): ↑ \(Self.formatBytes(controller.internetBytesSent)) · ↓ \(Self.formatBytes(controller.internetBytesReceived))")
                        .font(.caption2).foregroundStyle(.secondary)
                    Text("Solo se usa internet para riders que no están cerca.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Text("Sin cifrado de extremo a extremo (prueba)")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            // Push-to-talk con gesto.
            // Botón CIRCULAR VERDE grande de hablar. Mantener para transmitir.
            HStack {
                Spacer()
                Text(controller.isTransmitting ? "HABLANDO" : "HABLAR")
                    .font(.title3.weight(.black))
                    .foregroundStyle(.white)
                    .frame(width: 130, height: 130)
                    .background(
                        Circle().fill(controller.isTransmitting ? Color(red: 0.18, green: 0.49, blue: 0.20) : Color(red: 0.20, green: 0.78, blue: 0.35))
                    )
                    .contentShape(Circle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in controller.setTransmitting(true) }
                            .onEnded { _ in controller.setTransmitting(false) }
                    )
                Spacer()
            }
            .padding(.vertical, 8)

            // Medidor de nivel del micrófono (funciona aunque no transmitas).
            VStack(alignment: .leading, spacing: 4) {
                Text("Nivel de micrófono")
                    .font(.subheadline)
                InputLevelBar(meter: controller.levelMeter)
                Text("Entrada: \(controller.inputRoute)")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Ganancia de micrófono: \(String(format: "%.1f×", controller.micGain))")
                    .font(.subheadline)
                Slider(value: $controller.micGain, in: 1.0...6.0, step: 0.5)
                    .tint(.blue)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Volumen de escucha: \(String(format: "%.1f×", controller.speakerGain))")
                    .font(.subheadline)
                Slider(value: $controller.speakerGain, in: 1.0...6.0, step: 0.5)
                    .tint(.green)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Filtro de ruido / música: \(Int(controller.noiseGate * 1000))")
                    .font(.subheadline)
                Slider(value: $controller.noiseGate, in: 0.0...0.08, step: 0.005)
                    .tint(.orange)
                Text("Sube este filtro para que la música/ruido de fondo no pase cuando no hablas. Filtra la banda de voz (300–3400 Hz).")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: $controller.voiceEnhancement) {
                    Text("Mejora de voz").font(.subheadline)
                }
                if controller.activeHeadsetName.isEmpty {
                    Text("Perfil de audífono: ninguno (micrófono y altavoz del teléfono).")
                        .font(.caption2).foregroundStyle(.secondary)
                } else {
                    Text("Perfil de \(controller.activeHeadsetName): \(controller.activeHeadsetHasProfile ? "guardado" : "valores por defecto, se guarda al ajustar"). Dos cascos del mismo modelo y nombre comparten perfil.")
                        .font(.caption2).foregroundStyle(.secondary)
                    Button("Restablecer perfil del audífono") { controller.resetActiveHeadsetProfile() }
                        .font(.caption)
                        .disabled(!controller.activeHeadsetHasProfile)
                }
            }
            Picker("Códec de audio", selection: $controller.audioCodec) {
                ForEach(AudioCodecChoice.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Text("Códec con el que ENVÍAS tu voz; cada paquete lleva su códec y recibes todos. PCM: máxima compatibilidad (~256 kbps). Opus: ~10× menos datos. ADPCM: 4× menos datos, sin depender de librerías; las apps anteriores a esta versión no lo entienden (se oye ruido o nada).")
                .font(.caption2).foregroundStyle(.secondary)
            Toggle(isOn: $controller.dataSaver) {
                Text("Ahorro de datos: solo enviar cuando hablas")
                    .font(.subheadline.weight(.semibold))
            }
            .tint(.blue)
            Text("Sin voz no se envía audio (sigues conectado y escuchando). No aplica en modo walkie.")
                .font(.caption2).foregroundStyle(.secondary)
            HStack {
                Label(controller.deepListening ? "Escucha profunda" : (controller.voiceTransmitting ? "Transmitiendo voz" : "En escucha"),
                      systemImage: controller.voiceTransmitting ? "waveform" : "ear")
                    .font(.caption.weight(.semibold))
                Spacer()
                Text("Enviado \(Self.formatBytes(controller.sessionAudioBytesSent)) · Recibido \(Self.formatBytes(controller.sessionAudioBytesReceived))")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            Text("Sube la ganancia de micrófono si tu voz llega baja. El volumen de escucha ayuda con salidas bajas (Ray-Ban). Para máximo aislamiento de voz: mientras hablas, abre el Centro de Control → Modo de micrófono → Aislamiento de voz.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .cardStyle()
    }

    private var unknownCodecBanner: some View {
        Label("\(controller.unknownCodecRiders.joined(separator: ", ")) manda un códec que este teléfono no entiende (versión distinta de la app). Pídele que actualice, o usa «Sin comprimir».", systemImage: "exclamationmark.triangle.fill")
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.orange.opacity(0.2))
            .clipShape(RoundedRectangle(cornerRadius: 12))
    }
    private var walkieActiveBanner: some View {
        let ignored = controller.walkieHeadsetIgnored
        return VStack(alignment: .leading, spacing: 8) {
            Label("Modo Walkie activo: altavoz y micrófono del teléfono", systemImage: "dot.radiowaves.left.and.right")
                .font(.subheadline.weight(.semibold))
            if ignored {
                Text("Se conectó un audífono, pero el Modo Walkie lo ignora.")
                    .font(.caption.weight(.semibold))
            }
            Button("Usar audífonos/intercom") { controller.useHeadsetInsteadOfWalkie() }
                .buttonStyle(.borderedProminent)
                .font(.subheadline)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.orange.opacity(ignored ? 0.35 : 0.18))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }
    private var micDeniedBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Micrófono denegado: los demás no te oirán. Actívalo en Ajustes → Mono Bridge → Micrófono.", systemImage: "mic.slash.fill")
                .font(.subheadline.weight(.semibold))
            Button("Abrir Ajustes") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .font(.subheadline)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.red.opacity(0.15))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var metricsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Métricas").font(.headline)
            HStack {
                Text("Paquetes enviados").foregroundStyle(.secondary)
                Spacer(); Text("\(controller.packetsSent)")
            }
            HStack {
                Text("Paquetes recibidos").foregroundStyle(.secondary)
                Spacer(); Text("\(controller.packetsReceived)")
            }
            HStack {
                Text("Paquetes descartados").foregroundStyle(.secondary)
                Spacer(); Text("\(controller.packetsDropped)")
            }
            ForEach(controller.riderAudioStats) { r in
                HStack {
                    Text("Audio de \(r.name)").foregroundStyle(.secondary)
                    Spacer()
                    Text("local \(r.local) · internet \(r.internet) · dup \(r.duplicates)")
                }
            }
            if !controller.sentCodecText.isEmpty {
                HStack {
                    Text("Envías").foregroundStyle(.secondary)
                    Spacer(); Text(controller.sentCodecText)
                }
            }
            ForEach(controller.riderCodecStats) { r in
                HStack {
                    Text("Códec de \(r.name)").foregroundStyle(.secondary)
                    Spacer()
                    Text("\(r.codec) · \(r.decoded) ok · \(r.failed) fallos")
                }
            }
            ForEach(multipeerMetrics.entries.prefix(3)) { e in
                HStack {
                    Text("Conexión con \(e.peer)").foregroundStyle(.secondary)
                    Spacer(); Text(String(format: "%.1f s", e.seconds))
                }
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // Lista de comandos de voz (Siri) disponibles.
    private var voiceCommandsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Comandos de voz (Siri)", systemImage: "mic.circle.fill")
                .font(.headline).foregroundStyle(.blue)
            Text("Di «Oye Siri…» seguido de:")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(Self.voiceCommands, id: \.0) { cmd in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: cmd.1).foregroundStyle(.blue).frame(width: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("«\(cmd.0)»").font(.subheadline.weight(.semibold))
                        Text(cmd.2).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            Text("Funciona mejor con el «Modo llamada» activo, para que Siri conviva con el intercom.")
                .font(.caption2).foregroundStyle(.secondary).padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // (frase, icono, descripción). "Mono Bridge" es el nombre de la app.
    private static let voiceCommands: [(String, String, String)] = [
        ("Inicia Mono Bridge", "antenna.radiowaves.left.and.right", "Activa el bridge"),
        ("Desconecta Mono Bridge", "xmark.circle", "Detiene el bridge"),
        ("Activa el micrófono en Mono Bridge", "mic.fill", "Abre el micrófono para hablar"),
        ("Silencia Mono Bridge", "mic.slash.fill", "Silencia el micrófono"),
        ("Sube el volumen en Mono Bridge", "speaker.plus.fill", "Sube el volumen de escucha"),
        ("Emergencia en Mono Bridge", "exclamationmark.triangle.fill", "Alarma a todo el grupo"),
        ("Cambia a cascos en Mono Bridge", "headphones", "Audio del intercom a los cascos"),
        ("Cambia a bocinas en Mono Bridge", "speaker.wave.2.fill", "Audio a las bocinas (CarPlay)"),
        ("Pon música en Mono Bridge", "play.fill", "Play/pausa de la música"),
        ("Vuelve al grupo en Mono Bridge", "person.3.fill", "Sale de privado/subgrupo")
    ]

    private var tipCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Consejo para la prueba", systemImage: "lightbulb.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text("Si los dos dispositivos están cerca sin audífonos, habrá eco/acople. Usa audífonos en al menos uno, o sepáralos. El push-to-talk evita que ambos micrófonos estén abiertos a la vez.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }
}

#Preview {
    NavigationStack {
        NetworkBridgeView()
    }
    .preferredColorScheme(.dark)
}

/// Editor de grupos privados (subgrupos): crear con nombre + miembros elegidos,
/// y borrar los existentes.
struct SubgroupEditor: View {
    @ObservedObject var controller: NetworkBridgeController
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var selected = Set<String>()

    var body: some View {
        NavigationStack {
            Form {
                Section("Nuevo grupo") {
                    TextField("Nombre del grupo (ej. Adelante)", text: $name)
                    if controller.connectedPeers.isEmpty {
                        Text("Conéctate con riders para elegir miembros.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(controller.connectedPeers) { peer in
                            Button {
                                if selected.contains(peer.name) { selected.remove(peer.name) }
                                else { selected.insert(peer.name) }
                            } label: {
                                HStack {
                                    Image(systemName: selected.contains(peer.name) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected.contains(peer.name) ? .green : .secondary)
                                    Text(peer.name).foregroundStyle(.primary)
                                    Spacer()
                                }
                            }
                        }
                    }
                    Button("Guardar grupo") {
                        controller.saveSubgroup(name: name, members: Array(selected))
                        name = ""; selected = []
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || selected.isEmpty)
                }

                if !controller.subgroups.isEmpty {
                    Section("Grupos guardados") {
                        ForEach(controller.subgroups) { sg in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(sg.name).font(.subheadline.weight(.semibold))
                                    Text(sg.members.joined(separator: ", "))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(role: .destructive) {
                                    controller.deleteSubgroup(name: sg.name)
                                } label: {
                                    Image(systemName: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Grupos privados")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
        }
    }
}

/// Barra del medidor de micrófono. Observa solo el medidor, así el resto de la pantalla no se redibuja con cada nivel.
private struct InputLevelBar: View {
    @ObservedObject var meter: InputLevelMeter
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.secondary.opacity(0.2))
                RoundedRectangle(cornerRadius: 6)
                    .fill(meter.level > 0.02 ? Color.green : Color.gray)
                    .frame(width: geo.size.width * CGFloat(min(1, meter.level)))
            }
        }
        .frame(height: 16)
    }
}
