import Foundation
import Combine
import AVFoundation
import UIKit

enum SessionState: String {
    case disconnected = "Disconnected"
    case idle = "Ready"
    case standby = "Waiting for wake word"
    case listening = "Listening"
    case thinking = "Thinking"
    case speaking = "Speaking"
    /// "Button only" listening, waiting for the mic or glasses button.
    case paused = "Press to talk"

    /// Shown in the state pill, in the iPhone's language.
    var label: String {
        switch self {
        case .disconnected: return String(localized: "Disconnected")
        case .idle: return String(localized: "Ready")
        case .standby: return String(localized: "Waiting for wake word")
        case .listening: return String(localized: "Listening")
        case .thinking: return String(localized: "Thinking")
        case .speaking: return String(localized: "Speaking")
        case .paused: return String(localized: "Press to talk")
        }
    }
}

@MainActor
class SessionViewModel: ObservableObject {
    @Published var state: SessionState = .disconnected
    @Published var transcript: [TranscriptMessage] = []
    @Published var currentTranscription: String = ""
    @Published var isConnected: Bool = false
    @Published var errorMessage: String? {
        didSet { if let errorMessage, errorMessage != oldValue { FaultLog.note("app", errorMessage) } }
    }
    @Published var isProcessing: Bool = false
    @Published var connectionMode: ClaudeBridge.ConnectionMode = .channel

    @Published var config: ClaudeConfig {
        didSet {
            bridge.updateConfig(config)
            speechManager.configureElevenLabs(
                apiKey: config.elevenLabsAPIKey,
                voiceId: config.elevenLabsVoiceId
            )
            speechManager.setVoice(config.elevenLabsVoiceId)
            speechManager.setRate(config.speechRate)
            speechManager.configureHomeAssistantVoice(baseURL: config.homeAssistantBaseURL, engineId: config.homeAssistantVoice)
            if speechManager.language != config.language {
                speechManager.setLanguage(config.language)
                // Restart recognition so the new language applies right away.
                if speechManager.isListening { startListening() }
            }
            if oldValue.listenMode != config.listenMode { listenModeChanged() }
            if oldValue.cameraMode != config.cameraMode { cameraModeChanged() }
            applyCameraSettings()
            config.save()
        }
    }

    // Frame sources
    // Remembered between launches so you don't have to reselect Meta Ray-Ban.
    // Glasses only: the iPhone-camera source was removed from the UI.
    @Published var activeFrameSource: FrameSourceType = .rayBan {
        didSet {
            UserDefaults.standard.set(activeFrameSource.rawValue, forKey: "activeFrameSource")
            switchFrameSource()
        }
    }
    @Published var frameSourceStatus: FrameSourceStatus = .disconnected
    @Published var glassesCameraOn = false
    /// The next request was started with a double press, so it should include what the glasses see.
    private var lookRequested = false
    /// The picture just sent to Claude, shown over the live preview for a moment.
    @Published var photoFlash: UIImage?
    /// When a request last included a picture. A follow-up shortly after, with the
    /// camera still on ("there, now you can see it"), gets a picture too.
    private var lastLookAt: Date?
    private static let lookFollowUpWindow: TimeInterval = 30
    @Published var rayBanFrame: UIImage?
    @Published var glassesBattery: Int?
    @Published var glassesCharging = false

    // Mode system
    @Published var modeManager = ModeManager()

    // QR/Barcode toast
    @Published var codeToastMessage: String?
    @Published var codeToastDetectedCode: DetectedCode?

    let bridge: ClaudeBridge
    let speechManager = SpeechManager()
    let cameraManager = CameraManager()
    let rayBanManager = RayBanManager()
    private var cancellables = Set<AnyCancellable>()

    init(config: ClaudeConfig = ClaudeConfig.load()) {
        self.config = config
        self.bridge = ClaudeBridge(config: config)
        setupBindings()
        setupBridgeCallbacks()
        setupCodeDetection()
        rayBanManager.startMonitoringRegistration()
        speechManager.configureElevenLabs(
            apiKey: config.elevenLabsAPIKey,
            voiceId: config.elevenLabsVoiceId
        )
        speechManager.configureHomeAssistantVoice(baseURL: config.homeAssistantBaseURL, engineId: config.homeAssistantVoice)
        speechManager.setLanguage(config.language)
        speechManager.setRate(config.speechRate)

        // Forward Ray-Ban frames for SwiftUI reactivity
        rayBanManager.$latestImage
            .receive(on: RunLoop.main)
            .assign(to: &$rayBanFrame)

        // Meta's own sample treats 0 as "not known yet".
        rayBanManager.$batteryLevel.map { (level: Int?) -> Int? in (level ?? 0) > 0 ? level : nil }.receive(on: RunLoop.main).assign(to: &$glassesBattery)
        rayBanManager.$isCharging.receive(on: RunLoop.main).assign(to: &$glassesCharging)
        rayBanManager.$cameraOn.receive(on: RunLoop.main).assign(to: &$glassesCameraOn)

        // Forward Ray-Ban connection status
        rayBanManager.$connectionStatus
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self, self.activeFrameSource == .rayBan else { return }
                self.frameSourceStatus = status
                if status.isConnected { self.autoStartListening() }
            }
            .store(in: &cancellables)

        // Forward bridge connection state
        bridge.$isConnected
            .receive(on: RunLoop.main)
            .assign(to: &$isConnected)

        ChatGPTAccount.shared.$connected.receive(on: RunLoop.main).assign(to: &$planReady)
        rayBanManager.$isRegistered.receive(on: RunLoop.main).assign(to: &$glassesRegistered)
        rayBanManager.$hasActiveDevice.receive(on: RunLoop.main).assign(to: &$glassesPresent)
        rayBanManager.$cameraProblem.receive(on: RunLoop.main).assign(to: &$cameraProblem)
        speechManager.$micLevel.receive(on: RunLoop.main).assign(to: &$micLevel)

        // Glasses approved in Meta AI (or already approved at launch): connect to them.
        rayBanManager.$isRegistered
            .removeDuplicates()
            .filter { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.startActiveFrameSource() }
            .store(in: &cancellables)

        bridge.$mode
            .receive(on: RunLoop.main)
            .assign(to: &$connectionMode)

        // Thinking sound: starts just after the "sent" taps, stops when the answer
        // arrives (or the request is dropped).
        $isProcessing
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] processing in
                guard let self else { return }
                if !processing { self.speechManager.stopThinkingSound(); return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                    guard let self, self.isProcessing, self.config.thinkingSound,
                          !self.speechManager.isSpeaking else { return }
                    self.speechManager.startThinkingSound()
                }
            }
            .store(in: &cancellables)

        // Set up from the dashboard's QR (claudevision://setup?host=…&port=…&token=…).
        NotificationCenter.default.publisher(for: .visionClaudeSetupLink)
            .compactMap { $0.object as? SetupLink }
            .receive(on: RunLoop.main)
            .sink { [weak self] link in
                // Any web page or message can open this link, so ask before switching servers.
                print("[Session] Setup link received: host \(link.host), port \(link.port); asking to confirm")
                self?.pendingSetup = link
            }
            .store(in: &cancellables)
    }

    // MARK: - Ready to talk (computer or keys)

    /// True once the person accepted what is sent and to whom. Nothing is sent before.
    @Published private(set) var hasConsent = UserDefaults.standard.bool(forKey: "strix.aiConsent")
    /// The optional paid key. Dot uses the ChatGPT plan first (`planReady`).
    @Published private(set) var openAIReady = !OpenAIKey.load().isEmpty
    @Published private(set) var planReady = false
    @Published private(set) var anthropicReady = !AnthropicKey.load().isEmpty
    @Published private(set) var sessionOpen = false
    /// Who the current (or last) request went to.
    @Published private(set) var activeAssistant: AssistantKind = .chatgpt
    @Published private(set) var glassesRegistered = false
    @Published private(set) var glassesPresent = false
    @Published private(set) var cameraProblem: String?
    @Published private(set) var micLevel: Double = 0
    /// A mic, sound or camera test is running: listening waits.
    @Published private(set) var isTesting = false
    private let anthropic = AnthropicClient()

    /// Dot needs the ChatGPT plan; Duet, the person's own Claude Code on their PC or server.
    /// A paid key also works for either, but nobody has to have one.
    func isReady(_ who: AssistantKind) -> Bool {
        who == .chatgpt ? (planReady || openAIReady) : (isConnected || anthropicReady)
    }

    var canTalk: Bool { sessionOpen && hasConsent && (isReady(.chatgpt) || isReady(.claude)) }

    /// Signs in with ChatGPT. Returns nil when it went well, or what to tell the person.
    func signInChatGPT() async -> String? {
        do {
            try await ChatGPTAccount.shared.signIn()
            planReady = ChatGPTAccount.shared.connected
            openAI.forgetPlanModels()
            if canTalk && state == .disconnected { state = .idle }
            autoStartListening()
            return nil
        } catch ChatGPTPlanError.cancelled {
            return nil
        } catch {
            FaultLog.note("entrada ChatGPT", error.localizedDescription)
            return error.localizedDescription
        }
    }

    /// Connects to a server of the person's own, always over HTTPS.
    func connectServer(address: String, code: String) async {
        let host = ClaudeConfig.clean(address)
        guard ClaudeConfig.isUsable(host) else { errorMessage = String(localized: "Revisa la dirección del servidor"); return }
        var new = config
        new.gatewayHost = "https://" + host
        new.awayHost = ""
        new.channelToken = code.trimmingCharacters(in: .whitespacesAndNewlines)
        config = new
        bridge.disconnect()
        if hasConsent && !sessionOpen { await open() } else { await connect() }
    }

    func setConsent(_ accepted: Bool) {
        hasConsent = accepted
        UserDefaults.standard.set(accepted, forKey: "strix.aiConsent")
        if !accepted { speechManager.shutdownMic(); state = .idle }
    }

    func saveKey(_ key: String, for who: AssistantKind) {
        if who == .chatgpt { OpenAIKey.save(key) } else { AnthropicKey.save(key) }
        refreshKeys()
        if canTalk && state == .disconnected { state = .idle }
        autoStartListening()
    }

    func refreshKeys() {
        openAIReady = !OpenAIKey.load().isEmpty
        anthropicReady = !AnthropicKey.load().isEmpty
    }

    /// Opens the app's session: permissions, audio, glasses, and the computer if there is one.
    func open() async {
        guard hasConsent, !sessionOpen else { return }
        _ = await AVAudioApplication.requestRecordPermission()
        let speechOK = await speechManager.requestAuthorization()
        sessionOpen = true
        refreshKeys()
        if !speechOK { errorMessage = String(localized: "Activa Micrófono y Voz para Strix en Ajustes del iPhone.") }
        try? AudioSessionManager.shared.configureForVoiceChat()
        if state == .disconnected { state = .idle }
        startActiveFrameSource()
        autoStartListening()
        if config.anyHostIsUsable { await connect() }
    }

    /// Connects the glasses again from the app, without touching the glasses.
    func reconnectGlasses() {
        errorMessage = nil
        rayBanManager.stop()
        rayBanManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
        do { try rayBanManager.start() } catch { errorMessage = error.localizedDescription }
    }

    /// The big gold button: talk, send, interrupt or cancel, whichever makes sense now.
    func mainButtonTapped() {
        if state == .speaking || speechManager.isSpeaking { interruptSpeaking(); return }
        if isProcessing { cancelRequest(); return }
        micButtonTapped()
    }

    private var dropRepliesUntil = Date.distantPast

    private func cancelRequest() {
        currentRequestId = nil
        // A computer answer that is still on its way must not be spoken after cancelling.
        if activeAssistant == .claude && isConnected { dropRepliesUntil = Date().addingTimeInterval(45) }
        isProcessing = false
        state = .idle
        startListening()
    }

    // MARK: - Tests (nothing leaves the iPhone)

    /// Records three seconds, plays them back in the glasses and forgets them.
    /// Returns nil when it went well, or what to tell the person.
    func testMic() async -> String? {
        guard !isTesting, !isProcessing else { return String(localized: "Espera un momento") }
        isTesting = true
        defer { endTest() }
        guard await AVAudioApplication.requestRecordPermission() else {
            return String(localized: "Activa el micrófono en Ajustes del iPhone")
        }
        speechManager.stopSpeaking()
        do {
            guard let sample = try await speechManager.recordTestSample(seconds: 3) else {
                return String(localized: "El micrófono no responde")
            }
            guard sample.peak > 0.25 else { return String(localized: "Casi no te oigo. Habla más fuerte") }
            await speechManager.playTestSample(sample.wav)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func testSound() async {
        guard !isTesting else { return }
        isTesting = true
        defer { endTest() }
        speechManager.stopListening()
        speechManager.stopSpeaking()
        await speechManager.playTestChime()
    }

    /// Takes a photo with the glasses and only shows it on screen.
    func testCamera() async -> UIImage? {
        guard !isTesting else { return nil }
        isTesting = true
        defer { endTest() }
        guard frameSourceStatus.isConnected, let data = await rayBanManager.captureFrame(timeout: 10) else { return nil }
        if !config.cameraAlways { rayBanManager.stopCamera() }
        return UIImage(data: data)
    }

    private func endTest() {
        isTesting = false
        if canTalk && frameSourceStatus.isConnected { startListening() }
    }

    /// A setup QR/link waiting for the user to confirm it on screen.
    @Published var pendingSetup: SetupLink?

    /// Says a short sample with the current voice and speed (from Settings).
    func previewVoice() {
        speechManager.stopSpeaking()
        speechManager.speak(config.isSpanish
            ? "Así sueno cuando te contesto."
            : "This is how I sound when I answer.")
    }

    func applyPendingSetup() {
        guard let link = pendingSetup else { return }
        pendingSetup = nil
        print("[Session] Setup link applied: host \(link.host), port \(link.port)")
        config.gatewayHost = link.port == 443 ? "https://" + link.host : link.host
        config.gatewayPort = link.port
        config.channelToken = link.token
        bridge.disconnect()
        Task {
            if hasConsent && !sessionOpen { await open() } else { await connect() }
        }
    }

    // MARK: - Bridge Callbacks

    private func setupBridgeCallbacks() {
        // When Claude replies via the channel
        bridge.onReply = { [weak self] text, audioUrl in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if Date() < self.dropRepliesUntil {
                    print("[Session] Reply to a cancelled request; ignored")
                    self.dropRepliesUntil = .distantPast
                    return
                }

                self.transcript.append(TranscriptMessage(role: .assistant, text: text, assistant: .claude))
                self.lastReplyAsked = text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
                self.isProcessing = false

                if let audioUrl, let url = URL(string: audioUrl) {
                    // Play TTS audio from channel server
                    self.state = .speaking
                    self.speechManager.playRemoteAudio(url: url) { [weak self] in
                        Task { @MainActor in
                            guard let self, self.canTalk, self.state == .speaking else { return }
                            self.startListening(followUp: true)
                        }
                    }
                } else {
                    // Fallback to local TTS
                    self.state = .speaking
                    self.speechManager.speak(text)
                    self.observeSpeechCompletion()
                }
            }
        }

        bridge.onStatus = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if status == "connected" {
                    guard self.sessionOpen else { return }
                    if self.state == .disconnected { self.state = .idle }
                    self.errorMessage = nil
                    try? AudioSessionManager.shared.configureForVoiceChat()
                    self.startActiveFrameSource()
                    self.autoStartListening()
                }
            }
        }

        bridge.onDisconnect = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // Without the computer, Dot can still answer.
                if !self.canTalk { self.state = .disconnected }
            }
        }
    }

    // MARK: - QR/Barcode Detection

    private func setupCodeDetection() {
        cameraManager.$lastDetectedCode
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] code in
                guard let self else { return }
                self.handleDetectedCode(code)
            }
            .store(in: &cancellables)
    }

    private func handleDetectedCode(_ code: DetectedCode) {
        if modeManager.activeMode.id == "qr_scanner" {
            // In QR Scanner mode: automatically send to Claude
            let message = scannedMessage(code)
            Task { await self.sendText(message) }
        } else {
            // In other modes: show a toast notification
            codeToastDetectedCode = code
            codeToastMessage = "\(code.type): \(code.value)"
            // Auto-dismiss toast after 5 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                if self?.codeToastDetectedCode?.timestamp == code.timestamp {
                    self?.codeToastMessage = nil
                    self?.codeToastDetectedCode = nil
                }
            }
        }
    }

    func sendCodeToChat(_ code: DetectedCode) {
        codeToastMessage = nil
        codeToastDetectedCode = nil
        let message = scannedMessage(code)
        Task { await self.sendText(message) }
    }

    private func scannedMessage(_ code: DetectedCode) -> String {
        config.isSpanish
            ? "Escaneé un código \(code.type): \(code.value). ¿Qué es?"
            : "I scanned a \(code.type) code: \(code.value). What is this?"
    }

    func copyCodeToClipboard(_ code: DetectedCode) {
        UIPasteboard.general.string = code.value
        codeToastMessage = String(localized: "Copied!")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.codeToastMessage = nil
            self?.codeToastDetectedCode = nil
        }
    }

    // MARK: - Connection

    func connect() async {
        errorMessage = nil
        guard config.anyHostIsUsable else {
            if !isReady(.chatgpt) && !isReady(.claude) { errorMessage = config.hostProblem }
            return
        }

        // Try channel mode first (WebSocket -> Claude Code session)
        bridge.mode = .channel
        bridge.connectWebSocket()

        // Also check health endpoint for status
        do {
            let health = try await bridge.checkHealth()
            if health.status == "ok" {
                print("[Session] Channel server health OK")
            }
        } catch {
            print("[Session] Health check failed (channel may still connect via WS): \(error.localizedDescription)")
        }
    }

    func disconnect() {
        speechManager.shutdownMic()
        speechManager.stopSpeaking()
        cameraManager.stop()
        rayBanManager.stop()
        bridge.disconnect()
        frameSourceStatus = .disconnected
        sessionOpen = false
        state = .disconnected
    }

    func connectGlasses() async {
        // start() asks Meta AI for approval when it's missing, and connects right after it.
        reconnectGlasses()
    }

    // MARK: - Frame Source

    private func switchFrameSource() {
        cameraManager.stop()
        rayBanManager.stop()

        if activeFrameSource == .rayBan {
            // Reconfigure audio session for Bluetooth, then route mic
            try? AudioSessionManager.shared.configureForVoiceChat()
            // Retry mic routing after DAT SDK has had time to set up streaming
            // The SDK may reset the audio route when it starts
            // No timed re-routing here: changing the audio route while the DAT session starts makes the glasses report "Device unavailable".
            if canTalk && !speechManager.isListening {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.startListening()
                }
            }
        }
        startActiveFrameSource()
    }

    private func startActiveFrameSource() {
        do {
            switch activeFrameSource {
            case .iPhone:
                cameraManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
                try cameraManager.start()
                frameSourceStatus = .connected
            case .rayBan:
                // Not approved in Meta AI yet: wait for the person to tap "Conectar",
                // instead of jumping to the other app by surprise.
                guard rayBanManager.isRegistered else { return }
                rayBanManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
                try rayBanManager.start()
            }
            errorMessage = nil
        } catch {
            frameSourceStatus = .error(error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Interrupt

    func interruptSpeaking() {
        speechManager.stopSpeaking()
        print("[Session] Speaking interrupted by user — resuming listening")
        // Brief delay for audio session to settle after stopping playback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.startListening()
        }
    }

    // MARK: - Voice

    func toggleListening() {
        if state == .standby {
            talkPressed("screen")
            return
        }
        if speechManager.isListening {
            speechManager.stopListening()
            state = .idle
        } else {
            startListening()
        }
    }

    /// Wake-word mode: true while what's said next will be sent without the wake word
    /// (after the wake word alone, a glasses button press, or a reply that asked a question).
    private var armed = false
    /// Who gets what's said while armed: set by a bare wake word ("Hey Dot") or a
    /// follow-up to a reply; nil = the default assistant.
    private var armedTarget: AssistantKind?
    /// Who answered last, so a follow-up goes back to them.
    private var lastAssistant: AssistantKind = .claude
    private let openAI = OpenAIClient()
    /// The computer keeps its own memory, so the first message after "Nueva conversación" says so.
    private var bridgeNeedsFreshStart = false
    private var micRetryPending = false
    private var micFailures = 0
    private var currentRequestId: UUID?
    private var armTimer: Timer?
    /// The last reply ended with a question, so a follow-up is expected.
    private var lastReplyAsked = false
    private static let followUpWindow: TimeInterval = 8
    private static let buttonWindow: TimeInterval = 10

    private var wakeMode: Bool { config.listenMode == "wake" }
    /// "Button only": nothing is recognized until the mic or glasses button is pressed.
    var manualMode: Bool { config.listenMode == "manual" }
    private var buttonOnly: Bool { manualMode }

    /// Main-screen mic button. It means "talk" in every listening mode:
    /// tap, talk, tap again to send now (or it sends after a pause). With nothing said yet,
    /// the second tap cancels. While Claude speaks, the screen interrupts instead.
    func micButtonTapped() {
        guard canTalk, !isTesting else { return }
        let hearingRequest = speechManager.isListening && (armed || config.listenMode == "always")
        if hearingRequest {
            if speechManager.finishNow() { return }
            if armed { disarm(tone: true); return }
        }
        talkPressed("screen")
    }

    private func listenModeChanged() {
        armTimer?.invalidate()
        armed = false
        guard canTalk, !isTesting else { return }
        if manualMode {
            speechManager.stopListening()
            speechManager.ensureMicRunning()
            state = .paused
        } else {
            startListening()
        }
    }

    /// Start the mic by itself once both Claude and the glasses video are up,
    /// so the wake word works without pressing anything first. Waits a moment so
    /// the glasses' audio route isn't changed while their session is starting.
    func autoStartListening() {
        guard canTalk, !isTesting, frameSourceStatus.isConnected else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.canTalk, !self.isTesting, !self.speechManager.isListening,
                  !self.speechManager.isSpeaking, !self.isProcessing else { return }
            print("[Session] Auto-starting listening")
            self.startListening()
        }
    }

    func startListening(followUp: Bool) {
        if followUp && (wakeMode || buttonOnly) && lastReplyAsked {
            armedTarget = lastAssistant
            arm(for: Self.followUpWindow)
        }
        startListening()
    }

    private func arm(for seconds: TimeInterval) {
        armed = true
        if state == .standby || state == .paused { state = .listening }
        scheduleDisarm(after: seconds)
    }

    private func scheduleDisarm(after seconds: TimeInterval) {
        armTimer?.invalidate()
        armTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.armed else { return }
                // Still talking: wait for the pause instead of cutting off mid-sentence.
                if !self.speechManager.transcribedText.trimmingCharacters(in: .whitespaces).isEmpty {
                    self.scheduleDisarm(after: 1.5)
                    return
                }
                self.disarm(tone: true)
            }
        }
    }

    private func disarm(tone: Bool) {
        armTimer?.invalidate()
        armTimer = nil
        guard armed else { return }
        armed = false
        armedTarget = nil
        if buttonOnly && (state == .listening || state == .standby) {
            // Voice note / paused mic: stop hearing until the next press.
            speechManager.stopListening()
            state = .paused
            if tone { speechManager.playEarcon(up: false) }
        } else if wakeMode && state == .listening {
            state = .standby
            if tone { speechManager.playEarcon(up: false) }
        }
    }

    /// Glasses button / touchpad / on-screen mic in standby: start listening now,
    /// fresh, and send whatever is said next (until a pause), no wake word needed.
    func talkPressed(_ source: String) {
        guard canTalk, !isTesting else { return }
        print("[Session] Talk pressed (\(source))")
        if speechManager.isSpeaking { speechManager.stopSpeaking() }
        speechManager.playEarcon(up: true)
        armed = true
        armedTarget = nil
        startListening()
        scheduleDisarm(after: Self.buttonWindow)
    }

    /// Returns the text to send, or nil to ignore it and keep listening.
    /// Double press: turn the camera on and listen. The camera warms up while you talk.
    func lookPressed(_ source: String) {
        guard canTalk, !isTesting else { return }
        if config.cameraOff {
            // Camera off means never, so a double press is just a press.
            print("[Session] Look pressed (\(source)) with the camera off; listening only")
            talkPressed(source)
            return
        }
        print("[Session] Look pressed (\(source))")
        lookRequested = true
        Task { await rayBanManager.startCamera() }
        // A double press may arrive right after its first press already started listening.
        if armed && speechManager.isListening {
            scheduleDisarm(after: Self.buttonWindow)
        } else {
            talkPressed(source)
        }
    }

    private func gate(_ text: String) -> (text: String, to: AssistantKind)? {
        // "Button only": nothing is sent unless a press armed it.
        if buttonOnly && !armed { return nil }
        let named = addressee(of: text)
        let fallback = armedTarget ?? config.defaultAssistantKind
        if let named, named.rest.isEmpty {
            // Just a name ("Hey Dot"): listen for the actual request, for that assistant.
            speechManager.playEarcon(up: true)
            armedTarget = named.to
            arm(for: Self.buttonWindow)
            return nil
        }
        if let named { return (text: named.rest, to: named.to) }
        // No name said: only buttons, "Always" mode or an armed follow-up send it.
        if wakeMode && !armed { return nil }
        return (text: text, to: fallback)
    }

    /// Which assistant a sentence starts by naming, and the rest of it.
    /// "Hey Dot, what's the weather?" -> (.chatgpt, "What's the weather?"). The longest
    /// match wins, so "Chat GPT" isn't taken as a shorter name that starts the same way.
    func addressee(of text: String) -> (to: AssistantKind, rest: String)? {
        var best: (to: AssistantKind, rest: String, end: Int)?
        let lists: [(AssistantKind, [String])] = [(.claude, config.claudeWakeWords), (.chatgpt, config.chatGPTWords)]
        for (who, words) in lists {
            guard let m = Self.matchWakeWord(text, words: words) else { continue }
            if best == nil || m.end > best!.end { best = (who, m.rest, m.end) }
        }
        guard let best else { return nil }
        return (to: best.to, rest: best.rest)
    }

    /// Every name the recognizer should listen for, with the greetings people say first.
    private var wakePhrases: [String] {
        (config.claudeWakeWords + config.chatGPTWords).flatMap { w in
            config.isSpanish ? ["Oye \(w)", "Hola \(w)", w] : ["Hey \(w)", w]
        }
    }

    /// "Hey Claude, turn off the lamp" -> "turn off the lamp"; "Hey Claude" -> "";
    /// no wake word at the start -> nil. Accepts common mishearings of some names.
    static func stripWakeWord(_ text: String, word: String) -> String? {
        matchWakeWord(text, words: ClaudeConfig.wakeWords(word))?.rest
    }

    /// Like stripWakeWord, for any of several names; `end` is where the name ended.
    static func matchWakeWord(_ text: String, words: [String]) -> (rest: String, end: Int)? {
        var variants = [String]()
        for word in words {
            let w = word.lowercased().trimmingCharacters(in: .whitespaces)
            guard !w.isEmpty else { continue }
            // Longest first, so "Mark's" isn't cut short at "Mark".
            if w == "mars" { variants += ["mars's", "mark's", "mar's", "mars'", "marks", "mark"] }
            // Spanish recognition tends to hear "Claude" as "Clod", "Clot", "Cloud" or "Claud".
            if w == "claude" { variants += ["claude's", "cloud's", "clouds", "cloud", "claud", "clod", "clot", "clode", "clau"] }
            // Short names are easy to mishear at the start of a sentence.
            if w == "dot" { variants += ["dott", "dots", "dod", "doth", "dat", "dort"] }
            if w == "duet" { variants += ["duett", "duette", "duetto", "dueto", "duets", "dúet", "dúo et"] }
            // "ChatGPT" comes out spelled many ways, in English and Spanish.
            if w.replacingOccurrences(of: " ", with: "") == "chatgpt" {
                variants += ["chat gpt's", "chat g p t", "chat g pt", "chat ge pe te", "chat ye pe te", "chat yi pi ti",
                             "chat ji pi ti", "chat jipiti", "chachi pi ti", "chachipiti", "chat gpt", "chad gpt", "chatgpt"]
            }
            variants.append(w)
        }
        guard !variants.isEmpty else { return nil }
        // Longest first, so a longer spelling wins over a shorter one it starts with.
        // Spaces in a name match any spacing or a hyphen ("Chat GPT", "Chat-GPT", "ChatGPT").
        variants = variants.sorted { $0.count > $1.count }.map {
            NSRegularExpression.escapedPattern(for: $0).replacingOccurrences(of: " ", with: "[\\s-]*")
        }
        // Greetings in English and Spanish: "Hey Claude", "Oye Claude", "Hola Claude".
        let greetings = "hey|hi|hay|okay|ok|yo|oye|óyeme|oyes|hola|ey|ei|oiga"
        let pattern = "^\\W*(?:(?:" + greetings + ")[\\s,]+)?(?:" + variants.joined(separator: "|") + ")\\b[\\s,.!?¡:;-]*"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var rest = ns.substring(from: m.range.upperBound).trimmingCharacters(in: .whitespacesAndNewlines)
        // Capitalize the first letter, after a Spanish "¿" if there is one.
        let lead = rest.hasPrefix("¿") ? "¿" : ""
        var body = rest.dropFirst(lead.count)
        if let first = body.first { body = Substring(first.uppercased()) + body.dropFirst() }
        rest = lead + body
        return (rest, m.range.upperBound)
    }

    func startListening() {
        guard canTalk, !isTesting else { return }
        if speechManager.isSpeaking {
            speechManager.stopSpeaking()
        }
        if buttonOnly && !armed {
            // Voice note / paused mic: keep the mic itself alive, recognize nothing.
            speechManager.stopListening()
            speechManager.ensureMicRunning()
            state = .paused
            return
        }
        do {
            speechManager.contextualStrings = wakePhrases
            try speechManager.startListening()
            if micFailures > 0 { print("[Session] Mic back after \(micFailures) failed starts") }
            micFailures = 0
            state = (wakeMode && !armed) ? .standby : .listening
            errorMessage = nil
        } catch {
            micFailures += 1
            errorMessage = String(localized: "Mic: \(error.localizedDescription)")
            if micFailures == 1 || micFailures % 10 == 0 {
                print("[Session] Mic start failed (\(micFailures)x): \(error.localizedDescription); retrying")
            }
            // A stale engine keeps failing after the audio route changes while locked: rebuild it.
            if micFailures >= 3 { speechManager.rebuildAudioEngine() }
            if !micRetryPending {
                micRetryPending = true
                let delay = micFailures < 3 ? 1.0 : 2.5
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self else { return }
                    self.micRetryPending = false
                    if self.canTalk && !self.speechManager.isListening && !self.speechManager.isSpeaking && !self.isProcessing {
                        self.startListening()
                    }
                }
            }
        }
    }

    /// Camera "always" keeps the glasses camera on; photo quality and the send pause follow Settings.
    func applyCameraSettings() {
        speechManager.setPauseThreshold(config.speechPauseThreshold)
        rayBanManager.keepCameraOn = config.cameraAlways
        rayBanManager.highQualityPhotos = config.highQualityPhotos
    }

    private func cameraModeChanged() {
        print("[Session] Camera mode: \(config.cameraMode)")
        lookRequested = false
        if config.cameraOff {
            lastLookAt = nil
            rayBanManager.stopCamera()
        }
    }

    private func setupBindings() {
        // When the glasses' audio link comes back, get the mic going again right away.
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.micFailures > 0, self.canTalk,
                      !self.speechManager.isListening, !self.speechManager.isSpeaking, !self.isProcessing else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self, !self.speechManager.isListening else { return }
                    print("[Session] Audio route changed; retrying mic")
                    self.speechManager.rebuildAudioEngine()
                    self.startListening()
                }
            }
            .store(in: &cancellables)

        // Warm the camera up mid-sentence when you point at something ("this", "that lamp"),
        // instead of waiting for you to finish talking.
        speechManager.$transcribedText
            .receive(on: RunLoop.main)
            .sink { [weak self] partial in
                guard let self, !self.config.cameraOff, !self.rayBanManager.cameraOn, !partial.isEmpty,
                      HomeAssistantClient.pointsAtSomething(partial) else { return }
                let addressed = !self.wakeMode || self.armed
                    || self.addressee(of: partial) != nil
                guard addressed else { return }
                print("[Session] Pointing words heard, warming camera")
                Task { await self.rayBanManager.startCamera() }
            }
            .store(in: &cancellables)

        speechManager.$transcribedText
            .receive(on: RunLoop.main)
            .assign(to: &$currentTranscription)

        speechManager.onSpeechPause = { [weak self] text in
            Task { @MainActor in
                guard let self else { return }
                if let send = self.gate(text) {
                    self.armTimer?.invalidate()
                    self.armed = false
                    self.armedTarget = nil
                    await self.handleUserSpeech(send.text, to: send.to)
                } else {
                    print("[Session] Heard, not sent (no wake word): \"\(text.prefix(60))\"")
                    self.startListening()
                }
            }
        }

        speechManager.onRecognitionEnded = { [weak self] in
            Task { @MainActor in
                guard let self, self.canTalk, !self.isProcessing,
                      !self.speechManager.isSpeaking,
                      self.state == .standby || self.state == .listening else { return }
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !self.speechManager.isListening, !self.speechManager.isSpeaking else { return }
                self.startListening()
            }
        }

        // Back on screen: revive whatever had given up (computer, glasses, mic).
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.sessionOpen else { return }
                self.bridge.retryNow()
                self.rayBanManager.retryIfGivenUp()
                self.autoStartListening()
            }
            .store(in: &cancellables)

        applyCameraSettings()

        NotificationCenter.default.publisher(for: .audioInterruptionBegan)
            .sink { [weak self] _ in
                self?.speechManager.shutdownMic()
                self?.speechManager.stopSpeaking()
                self?.state = .idle
            }
            .store(in: &cancellables)

        // A call or Siri is over: listen again without touching anything.
        NotificationCenter.default.publisher(for: .audioInterruptionEnded)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.autoStartListening() }
            .store(in: &cancellables)
    }

    // MARK: - Send Message

    func sendText(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Typed text can name an assistant too ("ChatGPT, ..."); otherwise it goes to the default.
        if let named = addressee(of: trimmed), !named.rest.isEmpty {
            await handleUserSpeech(named.rest, to: named.to)
        } else {
            await handleUserSpeech(trimmed, to: config.defaultAssistantKind)
        }
    }

    private func handleUserSpeech(_ text: String, to target: AssistantKind) async {
        guard !isProcessing else {
            print("[Session] Busy with the last request; dropped: \"\(text)\"")
            return
        }
        guard hasConsent else {
            print("[Session] No consent yet; nothing sent")
            return
        }
        isProcessing = true
        activeAssistant = target
        speechManager.playSentEarcon()
        // Safety net: never stay stuck "thinking" (lost reply, hung camera) and ignore the user.
        let requestId = UUID()
        currentRequestId = requestId
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            guard let self, self.currentRequestId == requestId, self.isProcessing else { return }
            print("[Session] No reply after 60 s; unsticking")
            self.currentRequestId = nil
            self.isProcessing = false
            self.state = .idle
            self.errorMessage = String(localized: "\(target.nick) tardó demasiado. Pregunta otra vez.")
            self.startListening()
        }

        let userMessage = TranscriptMessage(role: .user, text: text, assistant: target)
        transcript.append(userMessage)
        currentTranscription = ""
        state = .thinking
        errorMessage = nil

        // A follow-up right after a picture, with the camera still on, gets one too
        // ("there, now you can see it").
        let recentLook = lastLookAt.map { Date().timeIntervalSince($0) < Self.lookFollowUpWindow } ?? false
        let followUpLook = recentLook && rayBanManager.cameraOn
        let wantsLook = !config.cameraOff
            && (lookRequested || config.cameraAlways || followUpLook || HomeAssistantClient.pointsAtSomething(text))
        lookRequested = false
        if wantsLook { lastLookAt = Date() }

        // Fast path: plain home commands go straight to Home Assistant.
        if !wantsLook, !HomeAssistantClient.needsVision(text), !HomeAssistantClient.isPersonalQuestion(text),
           config.homeAssistantFirst, let haURL = config.homeAssistantBaseURL,
           !HomeAssistantClient.needsVision(text) {
            let token = HomeAssistantToken.load()
            if !token.isEmpty,
               let result = await HomeAssistantClient(baseURL: haURL, token: token, language: config.languageCode).handle(text) {
                transcript.append(TranscriptMessage(role: .assistant, text: result.speech))
                bridge.logLocalExchange(heard: text, said: result.speech)
                lastReplyAsked = result.speech.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
                state = .speaking
                speechManager.speak(result.speech)
                observeSpeechCompletion()
                isProcessing = false
                return
            }
        }

        // Vision modes were removed; the session's own instructions cover behavior.
        var fullText = text
        if bridgeNeedsFreshStart, target == .claude, isConnected {
            bridgeNeedsFreshStart = false
            fullText = (config.isSpanish ? "(Conversación nueva: no uses lo anterior.) " : "(New conversation: ignore what came before.) ") + text
        }

        // Grab latest frame
        var image: Data?
        let source: String
        switch activeFrameSource {
        case .iPhone:
            image = cameraManager.consumeFrame()
            source = "iphone"
        case .rayBan:
            // Camera runs only on demand: a double press, or words like "this"/"that".
            image = wantsLook ? await rayBanManager.captureFrame() : nil
            source = "rayban"
        }
        // Cancelled while the camera was getting ready.
        guard currentRequestId == requestId else { return }
        if let image { showSentPhoto(image, for: userMessage.id) }

        // While the camera sends, the iPhone is on the glasses' own Wi-Fi. Leave it now, so the
        // question goes out over the home Wi-Fi or mobile data.
        let throughComputer = target == .claude && isConnected
        if image != nil, RayBanManager.usesWiFiStreaming {
            rayBanManager.stopCamera()
            if throughComputer, await !bridge.waitUntilConnected(seconds: 20) {
                guard currentRequestId == requestId else { return }
                currentRequestId = nil
                isProcessing = false
                state = .idle
                errorMessage = String(localized: "No llego a tu PC o servidor. Revisa que esté encendido y en la misma red.")
                startListening()
                return
            }
            guard currentRequestId == requestId else { return }
        }

        // Dot always answers straight from the iPhone; Duet does when there's no computer.
        if !throughComputer {
            await askDirectly(target, text: fullText, image: image, requestId: requestId)
            return
        }
        lastAssistant = .claude
        dropRepliesUntil = .distantPast

        if bridge.mode == .channel {
            // Channel mode: send via WebSocket or HTTP upload
            if let imageData = image, imageData.count > 100_000 {
                // Large images: use HTTP multipart (avoids base64 bloat)
                do {
                    try await bridge.uploadImage(text: fullText, image: imageData, source: source)
                } catch {
                    print("[Session] Upload error, falling back to WS: \(error)")
                    bridge.sendMessage(text: fullText, image: imageData, source: source)
                }
            } else {
                // Small images or text-only: send via WebSocket
                bridge.sendMessage(text: fullText, image: image, source: source)
            }
            print("[Session] Sent to channel: \"\(text)\" with \(image != nil ? "image" : "no image")")
            // Reply comes back via onReply callback — don't set isProcessing = false here

        } else {
            // Gateway mode: REST fallback
            do {
                let response = try await bridge.chatREST(text: fullText, images: image.map { [$0] } ?? [])
                transcript.append(TranscriptMessage(
                    role: .assistant,
                    text: response.text,
                    toolCalls: response.tool_calls
                ))
                state = .speaking
                speechManager.speak(response.text)
                observeSpeechCompletion()
            } catch {
                errorMessage = error.localizedDescription
                state = .idle
            }
            isProcessing = false
        }
    }

    /// Dot or Duet answers straight from the iPhone, with the ChatGPT plan or the person's own key.
    private func askDirectly(_ who: AssistantKind, text: String, image: Data?, requestId: UUID) async {
        let key = who == .chatgpt ? OpenAIKey.load() : AnthropicKey.load()
        let usePlan = who == .chatgpt && planReady
        var reply = ""
        if key.isEmpty && !usePlan {
            reply = config.isSpanish
                ? "\(who.nick) no está conectado. Conéctalo en Ajustes."
                : "\(who.nick) isn't connected. Connect it in Settings."
        } else {
            // The network can take a moment to come back after a photo: one more try, only for that.
            for attempt in 1...2 {
                do {
                    if usePlan {
                        // Only the plan: a paid key is never used behind the person's back.
                        reply = try await openAI.askWithPlan(text, image: image, model: config.openAIModel, spanish: config.isSpanish)
                    } else if who == .chatgpt {
                        reply = try await openAI.ask(text, image: image, apiKey: key, model: config.openAIModel, spanish: config.isSpanish)
                    } else {
                        reply = try await anthropic.ask(text, image: image, apiKey: key, model: config.claudeModel, spanish: config.isSpanish)
                    }
                    break
                } catch {
                    print("[Session] \(who.nick) error: \(error)")
                    FaultLog.note(who.nick, error.localizedDescription)
                    let lost: [URLError.Code] = [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                                                 .cannotConnectToHost, .dnsLookupFailed]
                    if attempt == 1, let network = error as? URLError, lost.contains(network.code) {
                        try? await Task.sleep(for: .seconds(3))
                        guard currentRequestId == requestId else { return }
                        continue
                    }
                    reply = (config.isSpanish ? "\(who.nick) no respondió. " : "\(who.nick) didn't answer. ") + error.localizedDescription
                }
            }
        }
        // Cancelled, or gave up waiting already: don't talk over whatever came next.
        guard currentRequestId == requestId, isProcessing else { return }
        print("[Session] \(who.nick) replied: \"\(reply.prefix(60))\"")
        lastAssistant = who
        transcript.append(TranscriptMessage(role: .assistant, text: reply, assistant: who))
        if isConnected { bridge.logLocalExchange(heard: text, said: reply, via: who.rawValue) }
        lastReplyAsked = reply.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
        isProcessing = false
        state = .speaking
        speechManager.speak(reply)
        observeSpeechCompletion()
    }

    /// Show what Claude was sent: a thumbnail on the request, and briefly over the live preview.
    private func showSentPhoto(_ data: Data, for messageId: UUID) {
        guard let photo = UIImage(data: data) else { return }
        if let i = transcript.firstIndex(where: { $0.id == messageId }) { transcript[i].photo = photo }
        photoFlash = photo
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            if self?.photoFlash === photo { self?.photoFlash = nil }
        }
    }

    private func observeSpeechCompletion() {
        speechManager.$isSpeaking
            .dropFirst()
            .filter { !$0 }
            .first()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.canTalk, self.state == .speaking else { return }
                self.startListening(followUp: true)
            }
            .store(in: &cancellables)
    }

    func resetConversation() async {
        transcript.removeAll()
        bridge.resetConversation()
        openAI.reset()
        anthropic.reset()
        bridgeNeedsFreshStart = true
        lastLookAt = nil
        lastReplyAsked = false
        errorMessage = nil
    }
}
