import SwiftUI

// MARK: - Home: the owl looks at you

enum StrixRoute: Hashable {
    case chat, test, settings, computer, status, faults
}

struct ContentView: View {
    @StateObject private var viewModel = SessionViewModel()
    @AppStorage("strix.guideDone") private var guideDone = false
    @State private var showGuide = false
    @State private var path: [StrixRoute] = []
    @State private var keySheet: AssistantKind?

    private var guideVisible: Bool { showGuide || !guideDone }

    var body: some View {
        ZStack {
            if guideVisible {
                GuideView(viewModel: viewModel, startAt: guideDone && !viewModel.hasConsent ? 2 : 0) { openComputer in
                    guideDone = true
                    withAnimation(.easeOut(duration: 0.25)) { showGuide = false }
                    if openComputer { path = [.computer] }
                    Task { await viewModel.open() }
                }
                .transition(.opacity)
            } else {
                NavigationStack(path: $path) {
                    HomeView(viewModel: viewModel, path: $path, keySheet: $keySheet) { showGuide = true }
                        .toolbar(.hidden, for: .navigationBar)
                        .navigationDestination(for: StrixRoute.self) { route in
                            switch route {
                            case .chat: ChatView(viewModel: viewModel)
                            case .test: TestView(viewModel: viewModel)
                            case .settings: StrixSettingsView(viewModel: viewModel, path: $path) { path = []; showGuide = true }
                            case .computer: ComputerView(viewModel: viewModel)
                            case .status: StatusView(viewModel: viewModel, path: $path)
                            case .faults: FaultsView()
                            }
                        }
                }
                .tint(Strix.gold)
            }
        }
        .background(Strix.black.ignoresSafeArea())
        .sheet(item: $keySheet) { who in
            AssistantSheet(viewModel: viewModel, who: who) { path = [.computer] }
        }
        .alert(
            "¿Conectar con esta computadora?",
            isPresented: Binding(get: { viewModel.pendingSetup != nil },
                                 set: { if !$0 { viewModel.pendingSetup = nil } }),
            presenting: viewModel.pendingSetup
        ) { _ in
            Button("Conectar") { viewModel.applyPendingSetup(); path = [] }
            Button("Cancelar", role: .cancel) { viewModel.pendingSetup = nil }
        } message: { link in
            Text("Lo que le digas a Duet y lo que vean las gafas irá a \(link.host). Acepta solo un código de tu propia computadora.")
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .task { if guideDone { await viewModel.open() } }
    }
}

extension AssistantKind: Identifiable {
    var id: String { rawValue }
}

struct HomeView: View {
    @ObservedObject var viewModel: SessionViewModel
    @Binding var path: [StrixRoute]
    @Binding var keySheet: AssistantKind?
    let openGuide: () -> Void
    @ObservedObject var network = NetworkWatch.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var selected: AssistantKind { viewModel.config.defaultAssistantKind }
    /// The eye that shines: whoever is answering, or whoever is chosen.
    private var shown: AssistantKind {
        viewModel.isProcessing || viewModel.state == .speaking ? viewModel.activeAssistant : selected
    }

    private var busy: Bool {
        viewModel.isProcessing || viewModel.state == .speaking || viewModel.state == .listening
    }

    private var glow: Double {
        switch viewModel.state {
        case .listening: return 0.6
        case .thinking: return 1
        case .speaking: return 0.8
        default: return viewModel.isReady(selected) ? 0.15 : 0
        }
    }

    var body: some View {
        ZStack {
            art.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar.padding(.horizontal, 20).padding(.top, 6)
                Spacer(minLength: 0)
                bottom.padding(.horizontal, 22).padding(.bottom, 12)
            }
        }
        .foregroundStyle(Strix.text)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .overlay(alignment: .top) { sentPhoto }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: viewModel.state)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: viewModel.photoFlash != nil)
    }

    private var art: some View {
        GeometryReader { geo in
            let full = geo.size
            let side = full.width * 1.872
            // The eyes sit above the words, also on short iPhones.
            let eyeY = min(full.width * 0.84, full.height * 0.387)
            let fade = eyeY + full.width * 0.05
            ZStack(alignment: .top) {
                Strix.black
                ZStack(alignment: .topLeading) {
                    OwlFace(selected: shown, glow: glow)
                    eyeButton(.chatgpt, at: OwlFace.leftEye, side: side)
                    eyeButton(.claude, at: OwlFace.rightEye, side: side)
                }
                .frame(width: side, height: side)
                .position(x: full.width / 2, y: eyeY + (0.5 - OwlFace.leftEye.y) * side)
                VStack(spacing: 0) {
                    LinearGradient(colors: [Strix.black.opacity(0), Strix.black], startPoint: .top, endPoint: .bottom)
                        .frame(height: 150)
                    Strix.black
                }
                .padding(.top, fade)
                .allowsHitTesting(false)
            }
            .frame(width: full.width, height: full.height)
            .clipped()
        }
    }

    private func eyeButton(_ who: AssistantKind, at point: CGPoint, side: CGFloat) -> some View {
        Button { choose(who) } label: { Circle().fill(Color.white.opacity(0.001)) }
            .buttonStyle(.plain)
            .frame(width: side * OwlFace.eyeSize, height: side * OwlFace.eyeSize)
            .position(x: point.x * side, y: point.y * side)
            .accessibilityHidden(true) // The Dot and Duet buttons below do the same.
    }

    private func choose(_ who: AssistantKind) {
        Strix.tap()
        viewModel.config.defaultAssistant = who.rawValue
    }

    // MARK: Top

    private var glasses: (text: String, icon: String, color: Color) {
        switch viewModel.frameSourceStatus {
        case .connected:
            if let battery = viewModel.glassesBattery {
                let color = battery <= 15 ? Strix.bad : battery <= 35 ? Strix.gold : Strix.good
                return ("\(battery)%", viewModel.glassesCharging ? "bolt.fill" : "eyeglasses", color)
            }
            return (String(localized: "Listas"), "eyeglasses", Strix.good)
        case .connecting: return (String(localized: "Conectando…"), "eyeglasses", Strix.gold)
        case .error: return (String(localized: "Sin gafas"), "eyeglasses", Strix.bad)
        case .disconnected: return (String(localized: "Gafas"), "eyeglasses", Strix.muted)
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button { path.append(.status) } label: {
                HStack(spacing: 8) {
                    Image(systemName: glasses.icon).foregroundStyle(glasses.color)
                    if let battery = viewModel.glassesBattery, viewModel.frameSourceStatus.isConnected {
                        BatteryGlyph(fraction: Double(battery) / 100, color: glasses.color)
                    }
                    Text(verbatim: glasses.text)
                    Image(systemName: network.online == false ? "wifi.slash" : "wifi")
                        .foregroundStyle(network.online == nil ? Strix.muted : network.online == true ? Strix.good : Strix.bad)
                }
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(Strix.panel, in: Capsule())
                .overlay(Capsule().strokeBorder(Strix.line, lineWidth: 1))
            }
            .buttonStyle(PressStyle())
            .accessibilityLabel(network.online == false ? Text("Gafas: \(glasses.text). Sin internet. Ver estado") : Text("Gafas: \(glasses.text). Ver estado"))
            Spacer()
            Button(action: openGuide) { RoundIcon(name: "questionmark") }
                .buttonStyle(PressStyle())
                .accessibilityLabel(Text("Ver la guía"))
            Button { path.append(.settings) } label: { RoundIcon(name: "gearshape") }
                .buttonStyle(PressStyle())
                .accessibilityLabel(Text("Ajustes"))
        }
    }

    // MARK: Words

    private struct Message {
        var title: String
        var sub: String
        var action: (() -> Void)?
    }

    private var message: Message {
        if !viewModel.hasConsent {
            return Message(title: String(localized: "Falta tu permiso"), sub: String(localized: "Toca aquí para ver qué se envía"), action: openGuide)
        }
        if !viewModel.isReady(selected) {
            return Message(title: String(localized: "Conecta a \(selected.nick)"), sub: String(localized: "Toca aquí y usa tu membresía"),
                           action: { keySheet = selected })
        }
        switch viewModel.state {
        case .listening:
            return Message(title: String(localized: "Te escucho"), sub: viewModel.currentTranscription)
        case .thinking:
            return Message(title: String(localized: "\(viewModel.activeAssistant.nick) está pensando"), sub: viewModel.transcript.last(where: { $0.role == .user })?.text ?? "")
        case .speaking:
            return Message(title: String(localized: "\(viewModel.activeAssistant.nick) responde"), sub: viewModel.transcript.last(where: { $0.role == .assistant })?.text ?? "")
        default: break
        }
        if network.online == false {
            return Message(title: String(localized: "Sin internet"), sub: String(localized: "Revisa el Wi-Fi o los datos del iPhone"))
        }
        if let error = viewModel.errorMessage {
            return Message(title: String(localized: "Algo falló"), sub: error)
        }
        if let problem = viewModel.cameraProblem {
            return Message(title: String(localized: "La cámara está en pausa"), sub: problem)
        }
        if !viewModel.glassesRegistered {
            return Message(title: String(localized: "Conecta tus gafas"), sub: String(localized: "Toca aquí y acepta en Meta AI"),
                           action: { Task { await viewModel.connectGlasses() } })
        }
        if case .error(let detail) = viewModel.frameSourceStatus {
            return Message(title: String(localized: "Las gafas no responden"), sub: detail, action: { viewModel.reconnectGlasses() })
        }
        if viewModel.state == .standby {
            return Message(title: String(localized: "Di «Oye \(selected.nick)»"), sub: String(localized: "o toca el micrófono"))
        }
        return Message(title: String(localized: "Toca y habla"), sub: String(localized: "\(selected.nick) te responde al oído"))
    }

    @ViewBuilder
    private var words: some View {
        let m = message
        let label = VStack(spacing: 5) {
            Text(verbatim: m.title)
                .font(.title.weight(.semibold))
                .minimumScaleFactor(0.7)
                .lineLimit(2)
            Text(verbatim: m.sub)
                .font(.callout)
                .foregroundStyle(m.action == nil ? Strix.muted : Strix.light)
                .lineLimit(3)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, minHeight: 66)
        if let action = m.action {
            Button { Strix.tap(); action() } label: { label }.buttonStyle(PressStyle())
        } else {
            label.accessibilityElement(children: .combine).accessibilityAddTraits(.updatesFrequently)
        }
    }

    // MARK: Bottom

    private var bottom: some View {
        VStack(spacing: 18) {
            words
            AssistantPicker(selected: selected, pick: choose)
            HStack(alignment: .top) {
                smallAction(viewModel.config.cameraOff ? "camera.slash" : "camera",
                            viewModel.config.cameraOff ? "Cámara apagada" : (viewModel.glassesCameraOn ? "Cerrar cámara" : "Cámara")) {
                    toggleCamera()
                }
                Spacer()
                talkButton
                Spacer()
                smallAction("bubble.left", "Chat") { path.append(.chat) }
            }
        }
    }

    /// Tap while it's on: close it now. Tap while it's idle: never use it, and back.
    private func toggleCamera() {
        if viewModel.glassesCameraOn && !viewModel.config.cameraAlways {
            viewModel.rayBanManager.stopCamera()
        } else {
            viewModel.config.cameraMode = viewModel.config.cameraOff ? "auto" : "off"
        }
    }

    private func smallAction(_ icon: String, _ label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button { Strix.tap(); action() } label: {
            VStack(spacing: 8) {
                RoundIcon(name: icon, size: 56)
                Text(label)
                    .font(.footnote.weight(.medium))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 92)
        }
        .buttonStyle(PressStyle())
    }

    private var talkButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            if !viewModel.hasConsent { openGuide() }
            else if !viewModel.isReady(selected) { keySheet = selected }
            else { viewModel.mainButtonTapped() }
        } label: {
            Image(systemName: talkIcon)
                .font(.system(size: 36, weight: .medium))
                .foregroundStyle(Strix.ink)
                .frame(width: 94, height: 94)
                .background(Circle().fill(Strix.shine))
                .shadow(color: Strix.gold.opacity(busy ? 0.7 : 0.25), radius: busy ? 26 : 10)
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(Text(talkLabel))
    }

    private var talkIcon: String {
        if viewModel.isProcessing || viewModel.state == .speaking { return "stop.fill" }
        if viewModel.state == .listening { return viewModel.currentTranscription.isEmpty ? "waveform" : "arrow.up" }
        return "mic.fill"
    }

    private var talkLabel: LocalizedStringKey {
        if viewModel.isProcessing { return "Cancelar" }
        if viewModel.state == .speaking { return "Callar" }
        if viewModel.state == .listening { return "Enviar" }
        return "Hablar"
    }

    /// The photo just sent, for a moment, so you always know what they saw.
    @ViewBuilder
    private var sentPhoto: some View {
        if let photo = viewModel.photoFlash {
            Image(uiImage: photo)
                .resizable()
                .scaledToFill()
                .frame(width: 168, height: 224)
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(Strix.gold, lineWidth: 2))
                .shadow(color: .black.opacity(0.6), radius: 24)
                .padding(.top, 74)
                .transition(.scale(scale: 0.85).combined(with: .opacity))
                .accessibilityLabel(Text("Foto enviada"))
        }
    }
}
