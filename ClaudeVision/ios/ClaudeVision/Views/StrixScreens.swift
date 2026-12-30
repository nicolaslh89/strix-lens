import SwiftUI
import AVFoundation

// MARK: - Chat

struct ChatView: View {
    @ObservedObject var viewModel: SessionViewModel
    @State private var draft = ""
    @State private var confirmNew = false
    @FocusState private var typing: Bool

    private var selected: AssistantKind { viewModel.config.defaultAssistantKind }

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.transcript.isEmpty {
                VStack(spacing: 14) {
                    Image("Owl").resizable().scaledToFit().frame(width: 104, height: 104)
                        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                        .accessibilityHidden(true)
                    Text("Di «Oye \(selected.nick)»").font(.title3).foregroundStyle(Strix.muted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 14) {
                            ForEach(viewModel.transcript) { ChatBubble(message: $0).id($0.id) }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 16)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onAppear { scroll(proxy) }
                    .onChange(of: viewModel.transcript.count) { _, _ in withAnimation { scroll(proxy) } }
                }
            }
            bottom
        }
        .strixScreen("Chat")
        .confirmationDialog("¿Empezar de nuevo?", isPresented: $confirmNew, titleVisibility: .visible) {
            Button("Nueva conversación", role: .destructive) { Task { await viewModel.resetConversation() } }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Se borra este chat.")
        }
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        if let last = viewModel.transcript.last { proxy.scrollTo(last.id, anchor: .bottom) }
    }

    private var bottom: some View {
        VStack(spacing: 12) {
            if let error = viewModel.errorMessage {
                Text(verbatim: error).font(.footnote).foregroundStyle(Strix.bad).multilineTextAlignment(.center)
            }
            HStack(spacing: 10) {
                TextField("Escribe a \(selected.nick)", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($typing)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 13)
                    .strixCard(24)
                Button(action: send) {
                    if viewModel.isProcessing {
                        ProgressView().tint(Strix.gold).frame(width: 48, height: 48)
                    } else {
                        RoundIcon(name: "arrow.up", size: 48, filled: true)
                    }
                }
                .buttonStyle(PressStyle())
                .disabled(cleanDraft.isEmpty || viewModel.isProcessing)
                .opacity(cleanDraft.isEmpty && !viewModel.isProcessing ? 0.4 : 1)
                .accessibilityLabel(Text("Enviar"))
            }
            if !viewModel.transcript.isEmpty && !typing {
                Button { confirmNew = true } label: { Label("Nueva conversación", systemImage: "square.and.pencil") }
                    .buttonStyle(LineButtonStyle())
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 12)
    }

    private var cleanDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func send() {
        let text = cleanDraft
        guard !text.isEmpty else { return }
        guard viewModel.canTalk else {
            viewModel.errorMessage = String(localized: "Falta tu permiso o conectar a \(selected.nick).")
            return
        }
        draft = ""
        Task { await viewModel.sendText(text) }
    }
}

struct ChatBubble: View {
    let message: TranscriptMessage

    var body: some View {
        if message.role == .user {
            VStack(alignment: .trailing, spacing: 8) {
                Text(verbatim: message.text)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(Strix.amber, in: UnevenRoundedRectangle(topLeadingRadius: 20, bottomLeadingRadius: 20, bottomTrailingRadius: 6, topTrailingRadius: 20))
                if let photo = message.photo {
                    Image(uiImage: photo).resizable().scaledToFill()
                        .frame(width: 170, height: 210)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .accessibilityLabel(Text("Foto enviada"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 48)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: (message.assistant ?? .claude).nick)
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Strix.gold)
                Text(verbatim: message.text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .strixCard(20)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 36)
        }
    }
}

// MARK: - Try the glasses

struct TestView: View {
    @ObservedObject var viewModel: SessionViewModel
    @State private var levels = [Double](repeating: 0, count: 21)
    @State private var status = String(localized: "Toca para probar")
    @State private var micOK = false
    @State private var soundOK = false
    @State private var photo: UIImage?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                ZStack {
                    if let photo {
                        Image(uiImage: photo).resizable().scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                            .accessibilityLabel(Text("Foto de prueba"))
                    } else {
                        HStack(spacing: 6) {
                            ForEach(levels.indices, id: \.self) { i in
                                Capsule().fill(Strix.gold).frame(width: 7, height: 8 + 130 * levels[i])
                            }
                        }
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: levels)
                        .accessibilityHidden(true)
                    }
                }
                .frame(height: photo == nil ? 150 : 280)

                Text(verbatim: status)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .frame(minHeight: 52)
                    .accessibilityAddTraits(.updatesFrequently)

                HStack(spacing: 10) {
                    tile("mic", "Micrófono", done: micOK) { await testMic() }
                    tile("speaker.wave.2", "Sonido", done: soundOK) { await testSound() }
                    tile("camera", "Cámara", done: photo != nil) { await testCamera() }
                }

                Label("Nada sale de tu iPhone", systemImage: "lock")
                    .font(.subheadline)
                    .foregroundStyle(Strix.muted)

                if !viewModel.frameSourceStatus.isConnected {
                    Button { viewModel.reconnectGlasses() } label: { Label("Conectar gafas", systemImage: "eyeglasses") }
                        .buttonStyle(LineButtonStyle())
                }
            }
            .padding(20)
        }
        .strixScreen("Probar")
        .onReceive(viewModel.$micLevel) { level in
            levels.removeFirst()
            levels.append(level)
        }
    }

    private func tile(_ icon: String, _ name: LocalizedStringKey, done: Bool, run: @escaping () async -> Void) -> some View {
        Button { Strix.tap(); Task { await run() } } label: {
            VStack(spacing: 12) {
                RoundIcon(name: done ? "checkmark" : icon, size: 62, filled: done)
                Text(name).font(.callout.weight(.semibold)).minimumScaleFactor(0.7).lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 146)
            .strixCard(26)
        }
        .buttonStyle(PressStyle())
        .disabled(viewModel.isTesting)
        .opacity(viewModel.isTesting ? 0.5 : 1)
        .accessibilityValue(done ? Text("Bien") : Text(""))
    }

    private func testMic() async {
        photo = nil
        micOK = false
        status = String(localized: "Habla ahora. Luego te escucharás")
        let problem = await viewModel.testMic()
        micOK = problem == nil
        status = problem ?? String(localized: "¿Te oíste? El micrófono va bien")
    }

    private func testSound() async {
        photo = nil
        status = String(localized: "Sonando…")
        await viewModel.testSound()
        soundOK = true
        status = String(localized: "¿Lo oíste en las gafas?")
    }

    private func testCamera() async {
        photo = nil
        guard viewModel.frameSourceStatus.isConnected else {
            status = String(localized: "Conecta primero las gafas")
            return
        }
        status = String(localized: "Mira algo…")
        photo = await viewModel.testCamera()
        status = photo == nil
            ? (viewModel.cameraProblem ?? String(localized: "No llegó la foto. Prueba otra vez"))
            : String(localized: "Esto ven tus gafas")
    }
}

// MARK: - Settings

struct StrixSettingsView: View {
    @ObservedObject var viewModel: SessionViewModel
    @Binding var path: [StrixRoute]
    let openGuide: () -> Void

    private enum Sheet: String, Identifiable {
        case dot, duet, voice, advanced, privacy
        var id: String { rawValue }
    }
    @State private var sheet: Sheet?

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                cameraModes
                Text(cameraHelp)
                    .font(.subheadline).foregroundStyle(Strix.muted)
                    .multilineTextAlignment(.center)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible())], spacing: 12) {
                    tile("eye", "Dot", keyState(.chatgpt)) { sheet = .dot }
                    tile("eye", "Duet", keyState(.claude)) { sheet = .duet }
                    tile("desktopcomputer", "PC o servidor", viewModel.isConnected ? "Conectado" : "Para Duet") { path.append(.computer) }
                    tile("waveform.path.ecg", "Probar", "Gafas") { path.append(.test) }
                    tile("gauge.with.needle", "Estado", "Batería y tokens") { path.append(.status) }
                    tile("speaker.wave.2", "Voz", "Velocidad y nombre") { sheet = .voice }
                    tile("slider.horizontal.3", "Avanzado", "Servidor y casa") { sheet = .advanced }
                }
                Button(action: openGuide) { Label("Ver la guía", systemImage: "questionmark.circle") }
                    .buttonStyle(LineButtonStyle())
                Button("Privacidad y licencias") { sheet = .privacy }
                    .font(.subheadline)
                    .foregroundStyle(Strix.muted)
                    .frame(minHeight: 44)
            }
            .padding(20)
        }
        .strixScreen("Ajustes")
        .sheet(item: $sheet) { which in
            switch which {
            case .dot: AssistantSheet(viewModel: viewModel, who: .chatgpt) { path = [.computer] }
            case .duet: AssistantSheet(viewModel: viewModel, who: .claude) { path = [.computer] }
            case .voice: VoiceSheet(viewModel: viewModel)
            case .privacy: NavigationStack { PrivacyView() }.tint(Strix.gold)
            case .advanced:
                SettingsView(
                    config: $viewModel.config,
                    activeFrameSource: $viewModel.activeFrameSource,
                    isConnected: viewModel.isConnected,
                    frameSourceStatus: viewModel.frameSourceStatus,
                    rayBanManager: viewModel.rayBanManager,
                    modeManager: viewModel.modeManager,
                    onConnect: { Task { await viewModel.connect() } },
                    onConnectGlasses: { Task { await viewModel.connectGlasses() } },
                    onPreviewVoice: { viewModel.previewVoice() }
                )
                .onDisappear { viewModel.refreshKeys() }
            }
        }
    }

    private func keyState(_ who: AssistantKind) -> LocalizedStringKey {
        viewModel.isReady(who) ? "Listo" : "Sin conectar"
    }

    private var cameraHelp: LocalizedStringKey {
        switch viewModel.config.cameraMode {
        case "always": return "Una foto en cada pregunta. Gasta más batería."
        case "off": return "Nunca toma fotos."
        default: return "Mira solo cuando se lo pides."
        }
    }

    private var cameraModes: some View {
        HStack(spacing: 6) {
            mode("auto", "bolt", "Auto")
            mode("always", "infinity", "Siempre")
            mode("off", "camera.slash", "Apagada")
        }
        .padding(6)
        .strixCard()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Cámara de las gafas"))
    }

    private func mode(_ id: String, _ icon: String, _ name: LocalizedStringKey) -> some View {
        let on = viewModel.config.cameraMode == id
        return Button { Strix.tap(); viewModel.config.cameraMode = id } label: {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.title3)
                Text(name).font(.subheadline.weight(.semibold)).minimumScaleFactor(0.7).lineLimit(1)
            }
            .foregroundStyle(on ? Strix.ink : Strix.text)
            .frame(maxWidth: .infinity, minHeight: 72)
            .background { if on { RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Strix.shine) } }
        }
        .buttonStyle(PressStyle())
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    private func tile(_ icon: String, _ name: LocalizedStringKey, _ sub: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button { Strix.tap(); action() } label: {
            VStack(alignment: .leading, spacing: 14) {
                Image(systemName: icon).font(.title2).foregroundStyle(Strix.gold).frame(height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.headline)
                    Text(sub).font(.footnote).foregroundStyle(Strix.muted).multilineTextAlignment(.leading)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 112, alignment: .leading)
            .strixCard()
        }
        .buttonStyle(PressStyle())
    }
}

// MARK: - Dot and Duet

struct AssistantSheet: View {
    @ObservedObject var viewModel: SessionViewModel
    let who: AssistantKind
    var openComputer: () -> Void = {}
    @ObservedObject private var account = ChatGPTAccount.shared
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var hasKey = false
    @State private var showKey = false
    @State private var problem: String?

    init(viewModel: SessionViewModel, who: AssistantKind, openComputer: @escaping () -> Void = {}) {
        self.viewModel = viewModel
        self.who = who
        self.openComputer = openComputer
    }

    private var ready: Bool { viewModel.isReady(who) }
    private var member: Bool { who == .chatgpt ? account.connected : viewModel.isConnected }

    private var keyPage: URL {
        URL(string: who == .chatgpt ? "https://platform.openai.com/api-keys" : "https://platform.claude.com/settings/keys")!
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    HStack(spacing: 16) {
                        RoundIcon(name: ready ? "checkmark" : "person.crop.circle", size: 64, filled: ready)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: who.displayName).font(.title2.weight(.semibold))
                            Text(stateText).foregroundStyle(Strix.muted)
                        }
                        Spacer(minLength: 0)
                    }
                    if who == .chatgpt { chatGPT } else { claude }
                    if let problem {
                        Text(verbatim: problem).font(.callout).foregroundStyle(Strix.bad).multilineTextAlignment(.center)
                    }
                    if ready && !(who == .claude && viewModel.isConnected) { model }
                    optionalKey
                }
                .padding(22)
            }
            .strixScreen(who == .chatgpt ? "Dot" : "Duet")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Cerrar") { dismiss() } } }
        }
        .tint(Strix.gold)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .onAppear { hasKey = who == .chatgpt ? viewModel.openAIReady : viewModel.anthropicReady }
    }

    private var stateText: LocalizedStringKey {
        if member { return "Con tu membresía" }
        return hasKey ? "Con tu clave" : "Sin conectar"
    }

    @ViewBuilder
    private var chatGPT: some View {
        if account.connected {
            Text("Dot usa tu plan de ChatGPT. Puedes ver y limitar su uso en ChatGPT.")
                .font(.callout).foregroundStyle(Strix.muted).multilineTextAlignment(.center)
            Link(destination: ChatGPTAccount.usagePage) { Label("Ver uso", systemImage: "arrow.up.right") }
                .buttonStyle(LineButtonStyle())
            Button("Salir de ChatGPT", role: .destructive) {
                Task {
                    let confirmed = await account.signOut()
                    problem = confirmed ? nil : String(localized: "Saliste en este iPhone. Quita también Strix en los ajustes de ChatGPT.")
                }
            }
            .foregroundStyle(Strix.bad)
            .frame(minHeight: 44)
        } else if ChatGPTAccount.available {
            Button {
                problem = nil
                Task {
                    problem = await viewModel.signInChatGPT()
                    if account.connected { UINotificationFeedbackGenerator().notificationOccurred(.success) }
                }
            } label: {
                if account.busy { Text("Esperando…") } else { Text("Continuar con ChatGPT") }
            }
            .buttonStyle(GoldButtonStyle())
            .disabled(account.busy)
            Text("Con tu ChatGPT Plus o Pro, sin pagar aparte. Tu contraseña la escribes en la página de OpenAI.")
                .font(.footnote).foregroundStyle(Strix.muted).multilineTextAlignment(.center)
        }
    }

    @ViewBuilder
    private var claude: some View {
        if viewModel.isConnected {
            Text("Duet responde con el Claude Code de tu PC o servidor.")
                .font(.callout).foregroundStyle(Strix.muted).multilineTextAlignment(.center)
        } else {
            Button("Conectar mi PC o servidor") { dismiss(); openComputer() }
                .buttonStyle(GoldButtonStyle())
            Text("Con tu membresía de Claude, sin pagar aparte. Entras en tu cuenta en Claude Code, no en Strix.")
                .font(.footnote).foregroundStyle(Strix.muted).multilineTextAlignment(.center)
        }
    }

    /// For people who prefer to pay by use. Never needed.
    private var optionalKey: some View {
        DisclosureGroup(isExpanded: $showKey) {
            VStack(spacing: 14) {
                if hasKey {
                    Button("Quitar la clave", role: .destructive) {
                        viewModel.saveKey("", for: who)
                        hasKey = false
                    }
                    .foregroundStyle(Strix.bad)
                    .frame(minHeight: 44)
                } else {
                    Link(destination: keyPage) { Label("1. Crear mi clave", systemImage: "arrow.up.right") }
                        .buttonStyle(LineButtonStyle())
                    SecureField("2. Pega la clave aquí", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(18)
                        .strixCard(22)
                    Button("3. Guardar") {
                        viewModel.saveKey(key, for: who)
                        key = ""
                        hasKey = true
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    }
                    .buttonStyle(LineButtonStyle())
                    .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).count < 20)
                    Text("La clave se guarda solo en el llavero de este iPhone. \(who.company) cobra su uso aparte.")
                        .font(.footnote).foregroundStyle(Strix.muted).multilineTextAlignment(.center)
                }
            }
            .padding(.top, 12)
        } label: {
            Text("Clave de API (opcional, de pago)").font(.callout).foregroundStyle(Strix.muted)
        }
        .padding(16)
        .strixCard(22)
    }

    private var model: some View {
        HStack {
            Text("Modelo")
            Spacer()
            if who == .chatgpt {
                Picker("Modelo", selection: $viewModel.config.openAIModel) {
                    ForEach(ClaudeConfig.openAIModels, id: \.id) { Text(verbatim: $0.name).tag($0.id) }
                }
            } else {
                Picker("Modelo", selection: $viewModel.config.claudeModel) {
                    ForEach(ClaudeConfig.claudeModels, id: \.id) { Text(verbatim: $0.name).tag($0.id) }
                }
            }
        }
        .labelsHidden()
        .padding(.horizontal, 18)
        .frame(minHeight: 58)
        .strixCard(22)
    }
}

// MARK: - Voice

struct VoiceSheet: View {
    @ObservedObject var viewModel: SessionViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Velocidad") {
                    Slider(value: $viewModel.config.speechRate, in: 0.7...1.5, step: 0.1) {
                        Text("Velocidad")
                    } minimumValueLabel: {
                        Image(systemName: "tortoise")
                    } maximumValueLabel: {
                        Image(systemName: "hare")
                    } onEditingChanged: { editing in
                        if !editing { viewModel.previewVoice() }
                    }
                    Button { viewModel.previewVoice() } label: { Label("Escuchar", systemImage: "play.fill") }
                }
                .listRowBackground(Strix.panel)
                Section("Escuchar") {
                    Picker("Cuándo", selection: $viewModel.config.listenMode) {
                        Text("Al oír su nombre").tag("wake")
                        Text("Siempre").tag("always")
                        Text("Solo con botón").tag("manual")
                    }
                    Picker("Idioma", selection: $viewModel.config.language) {
                        ForEach(ClaudeConfig.supportedLanguages, id: \.id) { Text(verbatim: $0.name).tag($0.id) }
                    }
                    Toggle("Sonido al pensar", isOn: $viewModel.config.thinkingSound)
                }
                .listRowBackground(Strix.panel)
            }
            .scrollContentBackground(.hidden)
            .strixScreen("Voz")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Cerrar") { dismiss() } } }
        }
        .tint(Strix.gold)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
    }
}

// MARK: - The computer (optional)

struct ComputerView: View {
    @ObservedObject var viewModel: SessionViewModel
    @State private var scanning = false
    @State private var note: LocalizedStringKey?
    @State private var showServer = false
    @State private var address = ""
    @State private var code = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                ZStack {
                    RoundedRectangle(cornerRadius: 28, style: .continuous).fill(Strix.panel)
                    if scanning {
                        QRScanner { text in
                            if let url = URL(string: text), let link = SetupLink(url: url) {
                                scanning = false
                                UINotificationFeedbackGenerator().notificationOccurred(.success)
                                viewModel.pendingSetup = link
                            } else {
                                note = "Ese código no es de Strix"
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                    } else {
                        Image(systemName: viewModel.isConnected ? "checkmark" : "qrcode.viewfinder")
                            .font(.system(size: 92, weight: .thin))
                            .foregroundStyle(Strix.gold)
                            .accessibilityHidden(true)
                    }
                    ScannerCorners().stroke(Strix.gold, style: StrokeStyle(lineWidth: 3, lineCap: .round)).padding(24)
                        .accessibilityHidden(true)
                }
                .frame(height: 300)

                if let note {
                    Text(note).font(.callout).foregroundStyle(Strix.bad)
                }

                if viewModel.isConnected {
                    Text("Conectado").font(.title3.weight(.semibold))
                } else {
                    HStack(spacing: 10) {
                        stepCard("desktopcomputer", "Abre Strix en tu PC")
                        stepCard("qrcode.viewfinder", "Escanea el código")
                        stepCard("checkmark.circle", "Listo")
                    }
                }

                Button { Task { await toggleScan() } } label: {
                    Label(scanning ? "Parar" : "Escanear", systemImage: scanning ? "stop.fill" : "qrcode")
                }
                .buttonStyle(GoldButtonStyle())

                Text("El iPhone y la PC deben usar el mismo Wi-Fi.")
                    .font(.footnote).foregroundStyle(Strix.muted).multilineTextAlignment(.center)

                server
            }
            .padding(20)
        }
        .strixScreen("PC o servidor")
        .onDisappear { scanning = false }
    }

    /// Works away from home and with the PC off.
    private var server: some View {
        DisclosureGroup(isExpanded: $showServer) {
            VStack(spacing: 14) {
                TextField("Dirección del servidor", text: $address)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .padding(18)
                    .strixCard(22)
                SecureField("Código del servidor", text: $code)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(18)
                    .strixCard(22)
                Button("Conectar") {
                    Task { await viewModel.connectServer(address: address, code: code); code = "" }
                }
                .buttonStyle(LineButtonStyle())
                .disabled(address.isEmpty || code.count < 16)
                if let error = viewModel.errorMessage {
                    Text(verbatim: error).font(.footnote).foregroundStyle(Strix.bad)
                }
                Text("Funciona con la PC apagada. Usa un servidor tuyo, con tu propio Claude Code.")
                    .font(.footnote).foregroundStyle(Strix.muted).multilineTextAlignment(.center)
            }
            .padding(.top, 12)
        } label: {
            Label("Tengo un servidor", systemImage: "server.rack").font(.callout.weight(.medium))
        }
        .padding(16)
        .strixCard(22)
    }

    private func toggleScan() async {
        note = nil
        if scanning { scanning = false; return }
        if await AVCaptureDevice.requestAccess(for: .video) {
            scanning = true
        } else {
            note = "Activa la cámara para Strix en Ajustes del iPhone"
        }
    }

    private func stepCard(_ icon: String, _ text: LocalizedStringKey) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.title2).foregroundStyle(Strix.gold)
            Text(text).font(.footnote.weight(.medium)).multilineTextAlignment(.center)
        }
        .padding(8)
        .frame(maxWidth: .infinity, minHeight: 108)
        .strixCard(22)
        .accessibilityElement(children: .combine)
    }
}

/// Four corners of a viewfinder.
struct ScannerCorners: Shape {
    func path(in r: CGRect) -> Path {
        let l: CGFloat = 40
        var p = Path()
        for (x, y, dx, dy) in [(r.minX, r.minY, l, l), (r.maxX, r.minY, -l, l), (r.minX, r.maxY, l, -l), (r.maxX, r.maxY, -l, -l)] {
            p.move(to: CGPoint(x: x + dx, y: y))
            p.addQuadCurve(to: CGPoint(x: x, y: y + dy), control: CGPoint(x: x, y: y))
        }
        return p
    }
}

/// Reads QR codes with the iPhone's camera. The picture isn't saved or sent.
struct QRScanner: UIViewRepresentable {
    let onCode: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = context.coordinator.session
        view.previewLayer.videoGravity = .resizeAspectFill
        context.coordinator.start()
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}

    static func dismantleUIView(_ uiView: PreviewView, coordinator: Coordinator) { coordinator.stop() }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "strix.qr")
        private let onCode: (String) -> Void
        private var last = ""

        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func start() {
            queue.async { [self] in
                // Leave the glasses' audio alone while scanning.
                session.automaticallyConfiguresApplicationAudioSession = false
                guard session.inputs.isEmpty,
                      let device = AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return }
                session.beginConfiguration()
                session.addInput(input)
                let output = AVCaptureMetadataOutput()
                if session.canAddOutput(output) {
                    session.addOutput(output)
                    output.setMetadataObjectsDelegate(self, queue: .main)
                    if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }
                }
                session.commitConfiguration()
                session.startRunning()
            }
        }

        func stop() { queue.async { [self] in session.stopRunning() } }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard let code = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue, code != last else { return }
            last = code
            onCode(code)
        }
    }
}

// MARK: - Privacy and licenses

struct PrivacyView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                block("text.bubble", "Qué se envía", "Cuando preguntas, tu pregunta y, si hace falta ver, una foto de las gafas. Dot las envía a OpenAI. Duet las envía a tu PC o servidor y de ahí a Anthropic, o directamente a Anthropic si usas una clave.")
                block("waveform", "Tu voz", "El iPhone la convierte en texto. Si tu idioma no se puede reconocer en el iPhone, lo hace Apple. Strix no guarda el audio.")
                block("internaldrive", "Qué se guarda", "El chat se borra al cerrar la app o al tocar Nueva conversación. Tu acceso a ChatGPT y tus claves quedan en el llavero de este iPhone. Strix no ve tus contraseñas.")
                block("person.crop.circle.badge.xmark", "Personas", "Strix no identifica a nadie por su cara. Pide permiso antes de fotografiar a otros.")
                block("hand.raised", "Tú decides", "Apaga la cámara en Ajustes o desconecta a Dot y Duet cuando quieras. Para retirar tu permiso, abre la guía y toca Ahora no.")
                Text("Strix es de Space Digital. No está afiliada a Meta, OpenAI ni Anthropic.")
                    .font(.footnote).foregroundStyle(Strix.muted)
                DisclosureGroup("Licencias") {
                    Text(verbatim: Self.license)
                        .font(.caption)
                        .foregroundStyle(Strix.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 10)
                }
                .tint(Strix.gold)
            }
            .padding(22)
        }
        .strixScreen("Privacidad")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Cerrar") { dismiss() } } }
        .preferredColorScheme(.dark)
    }

    private func block(_ icon: String, _ title: LocalizedStringKey, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.title3).foregroundStyle(Strix.gold).frame(width: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(text).font(.callout).foregroundStyle(Strix.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private static let license = """
    Strix uses code from VisionClaude (github.com/marqdomi/visionclaude-glasses).

    MIT License

    Copyright (c) 2026 MR Dula Solutions

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.
    """
}
