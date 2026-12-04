import SwiftUI

/// Mono Bridge Relay (macOS): nodo de malla fijo. La Mac se une a la red de los
/// iPhones (Multipeer) y a los Android (canal Universal, red local) como un peer
/// más, repite entre ambos canales para unirlos, y muestra el radar de quién está
/// conectado. Pensado como nodo de respaldo en emergencias.
@main
struct RelayApp: App {
    @StateObject private var relay = RelaySession()

    var body: some Scene {
        WindowGroup {
            RelayView()
                .environmentObject(relay)
                .frame(minWidth: 420, minHeight: 520)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 480, height: 760)
    }
}

struct RelayView: View {
    @EnvironmentObject private var relay: RelaySession
    /// Modo de voz: push-to-talk (mantener) o manos libres (toggle).
    @State private var pushToTalk = true
    /// Texto del mensaje a enviar.
    @State private var messageText = ""
    /// Destinatario del mensaje: "" = todo el grupo, o el nombre de una persona.
    @State private var recipient = ""
    /// ¿Está el cursor en el campo de mensaje? Si sí, la barra espaciadora debe
    /// escribir un espacio y NO activar el push-to-talk.
    @FocusState private var messageFocused: Bool
    @State private var nameField = UserDefaults.standard.string(forKey: "relayName") ?? ""

    var body: some View {
        // ScrollView: el contenido es largo (radar, dispositivos, mensajes, log)
        // y la ventana puede ser más baja que él; así se puede desplazar.
        ScrollView(.vertical) {
        VStack(alignment: .leading, spacing: 16) {
            header

            if let notice = relay.pickupNotice {
                Label(notice, systemImage: "phone.arrow.down.left")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.blue.opacity(0.15))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            nameCard
            audioCard
            internetCard
            DisclosureGroup(HotspotGuideContent.entryTitle) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(HotspotGuideContent.intro).font(.callout)
                    ForEach(HotspotGuideContent.sections) { section in
                        Text(section.title).font(.subheadline.weight(.semibold)).padding(.top, 4)
                        ForEach(Array(section.steps.enumerated()), id: \.offset) { _, step in
                            Text("• " + step).font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button {
                relay.toggle()
            } label: {
                Text(relay.running ? "DETENER NODO" : "ACTIVAR NODO")
                    .font(.title3.weight(.bold))
                    .frame(maxWidth: .infinity, minHeight: 48)
            }
            .buttonStyle(.borderedProminent)
            .tint(relay.running ? .red : .green)

            // Mensajes y alarma: paquetes cortos, confiables (no audio continuo).
            if relay.running {
                devicesControls
                messageControls

                // Audio en vivo: APAGADO por defecto (desestabiliza la conexión).
                // Solo enciéndelo si de verdad quieres hablar/oír en vivo.
                Button {
                    relay.toggleAudio()
                } label: {
                    Label(relay.audioReady ? "APAGAR AUDIO EN VIVO" : "ACTIVAR AUDIO EN VIVO",
                          systemImage: relay.audioReady ? "speaker.wave.2.fill" : "speaker.slash")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(relay.audioReady ? .orange : .secondary)

                if relay.audioReady {
                    talkControls
                } else {
                    Text("Audio en vivo apagado. La alarma y los mensajes sí funcionan (más estables). Enciende el audio solo si quieres voz en vivo (puede desconectar).")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }

            radarVisual
            radarCard
            statsRow
            eventsCard
            Spacer()
            Text("Nodo de malla: une iPhones (Apple) y Android (red local), y opcionalmente el grupo de internet (sin puente hacia la red local). Radar, alarma y mensajes funcionan con ambos; el audio en vivo es solo con iPhone, es EXPERIMENTAL y puede desconectarse. El audio no se graba. No reemplaza a servicios de emergencia.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(20)
        }
        // Barra espaciadora = push-to-talk mientras se mantiene (solo en modo PTT).
        .focusable()
        .onKeyPress(phases: .down) { press in
            // Escribiendo en el campo de mensaje: dejar pasar la tecla (espacio normal).
            if messageFocused { return .ignored }
            if pushToTalk, relay.running, press.key == .space, !relay.talking {
                relay.setTalking(true); return .handled
            }
            return .ignored
        }
        .onKeyPress(phases: .up) { press in
            if messageFocused { return .ignored }
            if pushToTalk, press.key == .space, relay.talking {
                relay.setTalking(false); return .handled
            }
            return .ignored
        }
    }

    // Buscar dispositivos: escaneo on/off + lista con botón Conectar.
    private var devicesControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Conectar automáticamente", isOn: $relay.autoConnect)
                .font(.subheadline.weight(.semibold))
            Text(relay.autoConnect
                 ? "Se une solo a los dispositivos que encuentra."
                 : "Manual: pulsa Buscar y elige a cuál conectarte (ahorra batería).")
                .font(.caption2).foregroundStyle(.secondary)

            Button {
                relay.toggleScan()
            } label: {
                Label(relay.scanning ? "Buscando… (detener)" : "Buscar dispositivos",
                      systemImage: relay.scanning ? "stop.circle" : "magnifyingglass")
                    .font(.subheadline.weight(.bold))
                    .frame(maxWidth: .infinity, minHeight: 40)
            }
            .buttonStyle(.borderedProminent)
            .tint(relay.scanning ? .orange : .blue)

            // Canal Universal (Android u otros por red local): se unen solos.
            ForEach(relay.universalPeers, id: \.self) { name in
                HStack {
                    Image(systemName: "smartphone").foregroundStyle(.green)
                    Text(name)
                    Spacer()
                    Text("Conectado · red local").font(.caption).foregroundStyle(.secondary)
                }
            }
            // Riders del grupo de internet (con la conexión por internet encendida).
            ForEach(relay.internetPeers.filter { !relay.connectedPeers.contains($0) && !relay.universalPeers.contains($0) }, id: \.self) { name in
                HStack {
                    Image(systemName: "globe").foregroundStyle(.blue)
                    Text(name)
                    Spacer()
                    Text("Conectado · internet").font(.caption).foregroundStyle(.secondary)
                    Button("Llamar") { relay.callInternetPeer(name) }
                        .buttonStyle(.bordered)
                }
            }
            ForEach(relay.nearby, id: \.self) { name in
                HStack {
                    Image(systemName: "iphone.gen3").foregroundStyle(.blue)
                    Text(name)
                    Spacer()
                    Button("Conectar") { relay.connect(toName: name) }
                        .buttonStyle(.borderedProminent)
                }
            }
            if relay.scanning && relay.nearby.isEmpty && relay.allPeers.isEmpty {
                Text("Buscando… iPhones o Android con el bridge iniciado y Red local activada. Los Android deben estar en la misma WiFi.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Color.blue.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    // Alarma + mensajes: confiables (paquetes cortos, no audio continuo).
    private var messageControls: some View {
        VStack(spacing: 8) {
            // Botón de ALARMA de emergencia.
            Button {
                relay.sendAlarm()
            } label: {
                Label("ALARMA DE EMERGENCIA", systemImage: "exclamationmark.triangle.fill")
                    .font(.title3.weight(.heavy))
                    .frame(maxWidth: .infinity, minHeight: 50)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)

            // Destinatario: todo el grupo o una persona conectada.
            Picker("Para", selection: $recipient) {
                Text("Todo el grupo").tag("")
                ForEach(relay.allPeers, id: \.self) { name in
                    Text(name).tag(name)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, alignment: .leading)

            // Mensaje de texto (el iPhone o Android lo lee por voz).
            HStack(spacing: 8) {
                TextField(recipient.isEmpty ? "Mensaje al grupo…" : "Mensaje a \(recipient)…", text: $messageText)
                    .textFieldStyle(.roundedBorder)
                    .focused($messageFocused)
                    .onSubmit { enviarMensaje() }
                Button("Enviar") { enviarMensaje() }
                    .disabled(messageText.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Text("La alarma y los mensajes son avisos cortos: iPhone y Android los leen por voz. Más confiables que el audio en vivo.")
                .font(.caption2).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func enviarMensaje() {
        let t = messageText.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        relay.sendMessage(t, to: recipient.isEmpty ? nil : recipient)
        messageText = ""
    }

    // Control de voz: selector PTT/manos libres + botón de hablar.
    private var talkControls: some View {
        VStack(spacing: 8) {
            Picker("", selection: $pushToTalk) {
                Text("Mantener para hablar").tag(true)
                Text("Manos libres").tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: pushToTalk) { _, _ in
                relay.setPushToTalkMode(pushToTalk)
                // Al cambiar de modo, cerrar el micrófono por seguridad.
                relay.setTalking(false)
            }

            if pushToTalk {
                // Push-to-talk: abre el mic SOLO mientras mantienes presionado.
                // Es lo que evita el eco (mic abierto solo al hablar).
                Text(relay.talking ? "🎙️ HABLANDO…" : "MANTÉN PARA HABLAR")
                    .font(.title3.weight(.bold))
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(relay.talking ? Color.orange : Color.gray.opacity(0.3))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in if !relay.talking { relay.setTalking(true) } }
                            .onEnded { _ in relay.setTalking(false) }
                    )
                    .disabled(!relay.audioReady)
                Text("Mantén presionado (o la barra espaciadora) mientras hablas. Recomendado: evita el eco.")
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                // Manos libres: toggle (mic continuo). Puede meter eco sin audífonos.
                Button {
                    relay.toggleTalk()
                } label: {
                    Label(relay.talking ? "HABLANDO — toca para silenciar" : "HABLAR (manos libres)",
                          systemImage: relay.talking ? "mic.fill" : "mic")
                        .font(.title3.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 56)
                }
                .buttonStyle(.borderedProminent)
                .tint(relay.talking ? .orange : .gray)
                .disabled(!relay.audioReady)
                Text("Micrófono siempre abierto. Usa audífonos en la Mac para evitar eco.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    // Códec de envío y ahorro de datos.
    private var audioCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Códec de audio", selection: $relay.audioCodec) {
                ForEach(AudioCodecChoice.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Text("Códec con el que ENVÍAS; recibes los tres. Las apps anteriores a ADPCM no lo entienden.")
                .font(.caption2).foregroundStyle(.secondary)
            Toggle("Ahorro de datos: solo enviar cuando hablas", isOn: $relay.dataSaver)
                .font(.subheadline.weight(.semibold))
            Text("Solo en manos libres; con «Mantener para hablar» el micrófono ya solo envía al pulsar.")
                .font(.caption2).foregroundStyle(.secondary)
            HStack {
                Text(relay.deepListening ? "Escucha profunda" : (relay.voiceTransmitting ? "Transmitiendo voz" : "En escucha"))
                    .font(.caption.weight(.semibold))
                Spacer()
                Text("Enviado \(Self.bytes(relay.sessionAudioBytesSent)) · Recibido \(Self.bytes(relay.sessionAudioBytesReceived))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
    // Conexión por internet (relay): apagada por defecto. Cerca = red local, lejos = internet.
    private var internetCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Conectar por internet", isOn: $relay.internetEnabled)
                .font(.subheadline.weight(.semibold))
            if relay.internetEnabled {
                TextField("monogateway.monkeyfon.com:47800", text: $relay.internetServer)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                TextField("Código de grupo", text: $relay.internetGroupCode)
                    .textFieldStyle(.roundedBorder)
                if !relay.internetGroupCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ShareLink(item: InternetEndpoint.shareText(server: relay.internetServer, code: relay.internetGroupCode)) {
                        Label("Compartir", systemImage: "square.and.arrow.up")
                    }
                }
                Text(relay.internetStatusText).font(.caption).foregroundStyle(.secondary)
                Text("Datos de esta sesión: ↑ \(Self.bytes(relay.internetBytesSent)) · ↓ \(Self.bytes(relay.internetBytesReceived))"
                     + (relay.internetDuplicatesDropped > 0 ? " · \(relay.internetDuplicatesDropped) duplicados descartados" : ""))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Text("Cerca de los demás usa solo la red local; si alguien se aleja, el audio y los avisos salen por internet. Sin cifrado de extremo a extremo (prueba). La Mac no hace de puente entre la red local e internet.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(Color.blue.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private static func bytes(_ n: Int) -> String {
        n < 1024 ? "\(n) B" : String(format: n < 1_048_576 ? "%.1f KB" : "%.2f MB", Double(n) / (n < 1_048_576 ? 1024 : 1_048_576))
    }

    private var nameCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Mi nombre").font(.subheadline.weight(.semibold))
            if relay.showNameNotice {
                Text("¿Cuál es tu nombre? Si no lo eliges se usa \(relay.suggestedName).")
                    .font(.callout).foregroundStyle(.orange)
            }
            HStack {
                TextField(relay.suggestedName, text: $nameField).textFieldStyle(.roundedBorder)
                Button("Guardar") { relay.saveName(nameField) }.disabled(nameField.isEmpty)
            }
            Text("Se aplica al reiniciar la app. No afecta al audio.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 28)).foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text("Mono Bridge Relay").font(.title2.weight(.heavy))
                Text(relay.localName).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Circle()
                .fill(relay.running ? Color.green : Color.gray)
                .frame(width: 12, height: 12)
                .shadow(color: relay.running ? .green.opacity(0.8) : .clear, radius: 5)
        }
    }

    // Radar visual tipo pantalla de radar.
    private var radarVisual: some View {
        RadarView()
            .frame(height: 260)
            .padding(10)
            .background(Color.black.opacity(0.35))
            .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var radarCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("NODOS DETECTADOS").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if relay.riders.isEmpty {
                Text(relay.running ? "Buscando nodos en la malla…" : "Activa el nodo para empezar.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(relay.riders) { r in
                    HStack(spacing: 10) {
                        Circle().fill(color(r.level)).frame(width: 12, height: 12)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(r.name).font(.body.weight(.medium))
                                trendBadge(r.trend)
                                if let p = r.path {
                                    Text(p).font(.system(size: 9, weight: .bold))
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background((p == "Cerca" ? Color.green : Color.blue).opacity(0.25))
                                        .clipShape(Capsule())
                                }
                            }
                            if let d = detail(r) {
                                Text(d).font(.caption2).foregroundStyle(.orange)
                            }
                        }
                        Spacer()
                        // Rastro (mini-gráfica de proximidad en el tiempo).
                        TrailSparkline(trail: r.trail, color: color(r.level))
                            .frame(width: 70, height: 24)
                        Text(label(r.level, hops: r.hops, path: r.path))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(14)
        .background(Color.gray.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    /// Insignia de tendencia del rastro: acercándose / alejándose / estable.
    @ViewBuilder
    private func trendBadge(_ trend: Int) -> some View {
        switch trend {
        case 1:
            Label("se acerca", systemImage: "arrow.up.right")
                .font(.system(size: 9, weight: .bold)).foregroundStyle(.green)
        case -1:
            Label("se aleja", systemImage: "arrow.down.right")
                .font(.system(size: 9, weight: .bold)).foregroundStyle(.red)
        default:
            EmptyView()
        }
    }

    /// Detalle de altura/pisos + batería de un nodo (Modo Rescate).
    private func detail(_ node: RelaySession.RiderNode) -> String? {
        var parts: [String] = []
        if let m = relay.metersDelta(for: node) {
            let am = abs(m)
            if am < 1 { parts.append("Mismo nivel") }
            else {
                let dir = m > 0 ? "ARRIBA" : "ABAJO"
                let f = abs(relay.floors(for: node) ?? 0)
                parts.append(f == 0 ? "≈\(Int(am)) m \(dir)" : "≈\(Int(am)) m \(dir) (\(f) pisos)")
            }
        }
        if let b = node.batteryPercent { parts.append("🔋 \(b)%") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var statsRow: some View {
        HStack(spacing: 16) {
            stat("Conectados", "\(relay.allPeers.count)")
            stat("Nodos vistos", "\(relay.riders.count)")
            stat("Relevados", "\(relay.relayedPackets)")
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack {
            Text(value).font(.title3.weight(.bold)).foregroundStyle(.green)
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(Color.gray.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var eventsCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("ACTIVIDAD").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(relay.events.enumerated()), id: \.offset) { _, e in
                        Text(e).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 120)
        }
        .padding(14)
        .background(Color.gray.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func color(_ l: RelaySession.RiderNode.Level) -> Color {
        switch l { case .near: return .green; case .far: return .yellow; case .lost: return .red }
    }
    private func label(_ l: RelaySession.RiderNode.Level, hops: Int, path: String?) -> String {
        switch l {
        case .near: return "cerca"
        case .far: return path == "Internet" ? "por internet" : "lejos (\(hops) saltos)"
        case .lost: return "sin señal"
        }
    }
}
