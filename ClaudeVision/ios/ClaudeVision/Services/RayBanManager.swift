import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera

/// Meta's SDK stops the whole app if it is used after its setup failed, so everything asks
/// here first. Without it Strix still opens and says the glasses aren't available.
enum GlassesSDK {
    private(set) static var ready = false
    private(set) static var problem = ""

    static func configure() {
        do {
            try Wearables.configure()
            ready = true
        } catch WearablesError.alreadyConfigured {
            ready = true
        } catch {
            problem = "\(error)"
            FaultLog.note("gafas", "configuración: \(error)")
            print("[App] DAT SDK configuration failed: \(error)")
        }
    }
}

@MainActor
class RayBanManager: NSObject, ObservableObject, FrameSource {

    // MARK: - FrameSource Protocol

    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected {
        didSet { if case .error(let why) = connectionStatus { FaultLog.note("gafas", why) } }
    }
    @Published var frameCount: Int = 0

    let sourceType: FrameSourceType = .rayBan

    // MARK: - State

    @Published var glassesName: String = String(localized: "Not Connected")
    @Published var hasActiveDevice: Bool = false
    @Published var registrationState: String = "unregistered"
    @Published var isRegistered: Bool = false
    /// Glasses battery percent and charging, live from the SDK (nil until known).
    @Published var batteryLevel: Int?
    @Published var isCharging: Bool = false
    private var batteryToken: (any AnyListenerToken)?

    // DAT SDK 1.x: DeviceSession -> Camera -> Stream
    private var deviceSession: DeviceSession?
    private var camera: Camera?
    /// The camera only runs on demand (a request that needs to see).
    @Published private(set) var cameraOn = false
    /// Why the camera can't be used right now (hot, low battery, folded...), or nil.
    @Published private(set) var cameraProblem: String? {
        didSet { if let cameraProblem { FaultLog.note("cámara", cameraProblem) } }
    }
    private var framesSinceStart = 0
    private var cameraStarting = false
    private var cameraAfterRestart = false
    private var lastCameraSessionRestart = Date.distantPast
    private var cameraStartBegan = Date.distantPast
    private var cameraIdleTimer: Timer?
    private static let cameraIdleSeconds: TimeInterval = 10
    private var deviceSelector: AutoDeviceSelector?
    private let sessionTokens = ListenerTokenBag()
    private let streamTokens = ListenerTokenBag()
    private var deviceMonitorTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?
    /// start() was asked for before registration finished; resume once registered.
    private var startAfterRegistration = false

    // Camera recovery: bring the camera back by itself when the glasses drop it.
    /// Goes up with every camera start and stop, so late events from an old stream are ignored.
    private var cameraGeneration = 0
    private var cameraRecoveryTask: Task<Void, Never>?
    private var cameraRecoveryAttempts = 0
    private var cameraWatchdog: Task<Void, Never>?
    private var lastFrameAt = Date.distantPast
    private var capturesInProgress = 0
    private var sessionResumeTask: Task<Void, Never>?
    private var sessionRetryTask: Task<Void, Never>?
    private var fullResets = 0
    private static let maxFullResets = 3
    private static let maxCameraRecoveries = 5
    private static let maxSessionAttempts = 6
    /// Without frames for this long, a running camera counts as frozen.
    private static let frozenSeconds: TimeInterval = 6
    /// The first frame can take longer (Wi-Fi prompts, exposure).
    private static let firstFrameSeconds: TimeInterval = 20

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

    /// Ask the glasses for a real photo (full sensor, like the capture button) instead of
    /// using a frame of the live video. Over Bluetooth the video is only 504x896 and the SDK
    /// lowers its quality further when the link is busy, so frames come out soft.
    var highQualityPhotos = true
    private var photoWaiter: CheckedContinuation<Data?, Never>?
    /// Longest side of the photo sent to Claude. Claude downsizes larger images anyway.
    private static let photoMaxSide: CGFloat = 1920

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    // MARK: - Registration (MUST complete before streaming)

    func startMonitoringRegistration() {
        guard GlassesSDK.ready else { connectionStatus = .error(Self.sdkProblem); return }
        let wearables = Wearables.shared
        registrationTask = Task { @MainActor in
            for await state in wearables.registrationStateStream() {
                switch state {
                case .registered:
                    self.registrationState = "registered"
                    self.isRegistered = true
                    print("[RayBan] Registration complete")
                    if self.startAfterRegistration {
                        self.startAfterRegistration = false
                        try? self.start()
                    }
                case .registering:
                    self.registrationState = "registering"
                    print("[RayBan] Registration in progress...")
                case .available, .unavailable:
                    self.registrationState = "unregistered"
                    self.isRegistered = false
                    print("[RayBan] Not registered")
                @unknown default:
                    break
                }
            }
        }

        // Check current state
        let currentState = wearables.registrationState
        switch currentState {
        case .registered:
            isRegistered = true
            registrationState = "registered"
        case .registering:
            registrationState = "registering"
        case .available, .unavailable:
            registrationState = "unregistered"
        @unknown default:
            break
        }
    }

    private static var sdkProblem: String { String(localized: "No se pudo preparar la conexión con las gafas. Cierra Strix y ábrela otra vez.") }

    func register() async {
        guard GlassesSDK.ready else { connectionStatus = .error(Self.sdkProblem); return }
        guard !isRegistered else {
            print("[RayBan] Already registered")
            return
        }

        do {
            print("[RayBan] Starting registration with Meta AI...")
            connectionStatus = .connecting
            try await Wearables.shared.startRegistration()
        } catch {
            print("[RayBan] Registration error: \(error)")
            connectionStatus = .error(String(localized: "Registration failed: \(error.localizedDescription)"))
        }
    }

    // MARK: - FrameSource Implementation

    func start() throws {
        guard GlassesSDK.ready else { connectionStatus = .error(Self.sdkProblem); return }
        guard !isRunning, deviceSelector == nil else { return }

        let wearables = Wearables.shared
        if wearables.registrationState == .registered {
            isRegistered = true
            registrationState = "registered"
        }
        guard isRegistered else {
            print("[RayBan] Not registered (state: \(wearables.registrationState)) — starting registration first")
            connectionStatus = .error(String(localized: "Aprueba Strix en la app Meta AI."))
            startAfterRegistration = true
            Task { await register() }
            return
        }

        connectionStatus = .connecting
        let selector = AutoDeviceSelector(wearables: wearables)
        deviceSelector = selector

        // Create the session only once the selector has an active device;
        // creating it earlier fails with noEligibleDevice.
        deviceMonitorTask = Task { @MainActor in
            for await device in selector.activeDeviceStream() {
                self.hasActiveDevice = device != nil
                self.glassesName = device != nil ? String(localized: "Gafas Meta") : String(localized: "No Device")
                print("[RayBan] Active device: \(device != nil)")
                if let id = device {
                    self.logDevice(id)
                    self.watchBattery(id)
                } else {
                    // The last reading is stale once the glasses are out of reach.
                    self.batteryToken = nil
                    self.batteryLevel = nil
                    self.isCharging = false
                    // Folded or out of range: the next connection starts with fresh attempts.
                    self.sessionAttempts = 0
                }
                if device != nil && self.deviceSession == nil {
                    await self.waitForAudioToSettle()
                    if self.deviceSession == nil, self.deviceSelector === selector {
                        self.startSession(with: selector)
                    }
                }
            }
        }
    }

    private var sessionAttempts = 0

    /// True when the app was built with VC_WIFI_STREAMING = YES (Config/Local.xcconfig). Xcode writes the
    /// value into Info.plist (VCWiFiStreaming) along with the `_bonjour._tcp` service Meta's SDK needs.
    static let usesWiFiStreaming: Bool =
        (Bundle.main.object(forInfoDictionaryKey: "VCWiFiStreaming") as? String)?.uppercased() == "YES"

    /// Meta: "the HFP route must be settled before the stream starts."
    /// Wait until the glasses mic is the input and the route has been quiet for 2s (max ~8s).
    private func waitForAudioToSettle() async {
        let audio = AudioSessionManager.shared
        for _ in 0..<16 {
            if audio.hasGlassesMic && Date().timeIntervalSince(audio.lastRouteChange) >= 2.0 { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        print("[RayBan] Audio settled (glasses mic: \(audio.hasGlassesMic)) — starting session")
    }

    private func watchBattery(_ id: DeviceIdentifier) {
        guard let d = Wearables.shared.deviceForIdentifier(id) else { return }
        batteryLevel = d.batteryLevel
        isCharging = d.chargingState == .charging
        print("[RayBan] Battery: \(d.batteryLevel.map { "\($0)%" } ?? "unknown")\(isCharging ? " (charging)" : "")")
        batteryToken = d.addDeviceStateListener { [weak self] state in
            Task { @MainActor [weak self] in
                self?.batteryLevel = state.batteryLevel
                self?.isCharging = state.chargingState == .charging
                self?.wearStateChanged(state.donState)
            }
        }
    }

    private var lastDonState: DonState = .unknown

    /// Putting the glasses back on is a good moment to reconnect if we had given up.
    private func wearStateChanged(_ state: DonState) {
        guard state != lastDonState else { return }
        lastDonState = state
        guard state == .donned, deviceSession == nil, deviceSelector != nil else { return }
        print("[RayBan] Glasses put on; reconnecting")
        sessionAttempts = 0
        fullResets = 0
        // Don't wait out a long pause that was already running.
        sessionRetryTask?.cancel()
        sessionRetryTask = nil
        scheduleSessionRetry()
    }

    /// Start a new glasses session after a growing pause (3, 6, 12, 24, 30 s).
    private func scheduleSessionRetry() {
        guard let selector = deviceSelector, sessionRetryTask == nil else { return }
        guard hasActiveDevice else {
            // Folded or out of range: the device monitor starts the session when they're back.
            print("[RayBan] No glasses in reach; waiting for them")
            connectionStatus = .connecting
            return
        }
        guard sessionAttempts < Self.maxSessionAttempts else {
            if fullResets < Self.maxFullResets { scheduleFullReset(); return }
            connectionStatus = .error(String(localized: "Apágalas y enciéndelas con su interruptor."))
            return
        }
        let delay = min(3.0 * pow(2.0, Double(max(0, sessionAttempts - 1))), 30.0)
        print("[RayBan] Retrying the session in \(Int(delay)) s (attempt \(sessionAttempts + 1))")
        sessionRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.waitForAudioToSettle()
            guard !Task.isCancelled, let self else { return }
            self.sessionRetryTask = nil
            if self.deviceSession == nil, self.deviceSelector === selector {
                self.connectionStatus = .connecting
                self.startSession(with: selector)
            }
        }
    }

    /// When new sessions keep failing, restart the app's whole glasses connection by itself
    /// (after 30, 60 and 120 s), as if the app had been closed and opened. The audio setup is
    /// left alone: changing it is one of the things that makes the glasses refuse sessions.
    private func scheduleFullReset() {
        fullResets += 1
        let delay = 30.0 * pow(2.0, Double(fullResets - 1))
        print("[RayBan] Restarting the glasses connection in \(Int(delay)) s (\(fullResets) of \(Self.maxFullResets))")
        connectionStatus = .connecting
        sessionRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            let filming = self.cameraAfterRestart
            self.stop()
            self.cameraAfterRestart = filming
            try? self.start()
        }
    }

    private func logDevice(_ id: DeviceIdentifier) {
        guard let d = Wearables.shared.deviceForIdentifier(id) else {
            print("[RayBan] Device \(id): no metadata"); return
        }
        let compat = d.compatibility()
        print("[RayBan] Device '\(d.nameOrId())' type=\(d.deviceType()) link=\(d.linkState) compatibility=\(compat)")
        switch compat {
        case .deviceUpdateRequired:
            connectionStatus = .error(String(localized: "Glasses firmware update required — update them in the Meta AI app."))
        case .sdkUpdateRequired:
            connectionStatus = .error(String(localized: "Meta SDK update required for these glasses."))
        default: break
        }
    }

    private func startSession(with selector: AutoDeviceSelector) {
        sessionAttempts += 1
        let wearables = Wearables.shared
        do {
            let session = try wearables.createSession(deviceSelector: selector)
            deviceSession = session
            session.statePublisher.listen { [weak self] (state: DeviceSessionState) in
                Task { @MainActor [weak self] in self?.handleSessionState(state) }
            }.store(in: sessionTokens)
            session.errorPublisher.listen { [weak self] (error: DeviceSessionError) in
                Task { @MainActor [weak self] in
                    print("[RayBan] Session error: \(error)")
                    FaultLog.note("gafas", "sesión: \(error)")
                    if error == .datAppOnTheGlassesUpdateRequired {
                        self?.connectionStatus = .error(String(localized: "Your glasses need a Meta software update. Opening Meta AI…"))
                        try? await Wearables.shared.openDATGlassesAppUpdate()
                    } else {
                        self?.connectionStatus = .error(error.localizedDescription)
                    }
                }
            }.store(in: sessionTokens)
            print("[RayBan] Starting device session...")
            try session.start()
        } catch {
            print("[RayBan] Could not start session: \(error)")
            connectionStatus = .error(error.localizedDescription)
            deviceSession = nil
            sessionTokens.clear()
            scheduleSessionRetry()
        }
    }

    private func handleSessionState(_ state: DeviceSessionState) {
        print("[RayBan] Session state: \(state)")
        switch state {
        case .started:
            sessionResumeTask?.cancel()
            sessionResumeTask = nil
            // Frames stop during a pause; don't count that time as a frozen camera.
            lastFrameAt = Date()
            // Glasses are ready: camera off until it's needed.
            sessionAttempts = 0
            fullResets = 0
            connectionStatus = .connected
            if cameraAfterRestart || keepCameraOn {
                cameraAfterRestart = false
                Task { await self.startCamera() }
            }
        case .paused:
            // The glasses can pause a session on their own. Meta: resume it, never restart it.
            finishPhoto(nil)
            resumePausedSession()
        case .stopped:
            sessionResumeTask?.cancel()
            sessionResumeTask = nil
            // A camera that was in use comes back with the next session.
            if cameraWanted { cameraAfterRestart = true }
            endCameraRecovery()
            finishPhoto(nil)
            streamTokens.clear()
            cameraGeneration += 1
            camera = nil
            cameraOn = false
            latestFrame = nil
            latestImage = nil
            cameraIdleTimer?.invalidate()
            cameraIdleTimer = nil
            deviceSession = nil
            sessionTokens.clear()
            isRunning = false
            if deviceSelector != nil { connectionStatus = .connecting }
            scheduleSessionRetry()
        default:
            break
        }
    }

    // MARK: - Camera Recovery

    /// Someone needs the camera right now: "Always" mode, a photo under way, or a recent request.
    private var cameraWanted: Bool {
        keepCameraOn || capturesInProgress > 0 || cameraIdleTimer?.isValid == true
    }

    /// Ask a paused session to continue: after 2, 5 and 10 s. Another request tries again.
    private func resumePausedSession() {
        guard sessionResumeTask == nil else { return }
        print("[RayBan] Session paused by the glasses")
        sessionResumeTask = Task { @MainActor [weak self] in
            for delay in [2.0, 5.0, 10.0] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                guard let session = self.deviceSession, session.state == .paused else { break }
                print("[RayBan] Resuming the paused session")
                session.resume()
            }
            guard !Task.isCancelled else { return }
            self?.sessionResumeTask = nil
        }
    }

    /// Turn the camera on again inside the same session (1, 2, 4, 8, 8 s apart). Meta recommends
    /// this over a new session, which the glasses sometimes refuse.
    private func scheduleCameraRecovery(_ reason: String) {
        guard cameraRecoveryTask == nil else { return }
        guard cameraRecoveryAttempts < Self.maxCameraRecoveries else {
            print("[RayBan] Camera not back after \(cameraRecoveryAttempts) tries (\(reason)); waiting for the next request")
            return
        }
        cameraRecoveryAttempts += 1
        let delay = min(pow(2.0, Double(cameraRecoveryAttempts - 1)), 8.0)
        print("[RayBan] Camera lost (\(reason)); turning it on again in \(Int(delay)) s (try \(cameraRecoveryAttempts))")
        cameraRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.cameraRecoveryTask = nil
            guard self.camera == nil else { return }
            await self.startCamera()
        }
    }

    private func endCameraRecovery() {
        cameraRecoveryTask?.cancel()
        cameraRecoveryTask = nil
        cameraRecoveryAttempts = 0
        cameraWatchdog?.cancel()
        cameraWatchdog = nil
    }

    /// The camera went away without us asking. Clean up and bring it back if it's needed.
    private func cameraLost(_ reason: String) {
        FaultLog.note("cámara", reason)
        let wanted = cameraWanted
        let attempts = cameraRecoveryAttempts
        stopCamera()
        cameraRecoveryAttempts = attempts
        if wanted { scheduleCameraRecovery(reason) }
    }

    /// Notices a camera that says it's on but stopped sending frames.
    private func startCameraWatchdog(generation: Int) {
        cameraWatchdog?.cancel()
        cameraWatchdog = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, self.cameraGeneration == generation, self.camera != nil else { return }
                // A paused session sends no frames; resumePausedSession() takes care of it.
                guard self.deviceSession?.state == .started else { continue }
                let limit = self.framesSinceStart == 0 ? Self.firstFrameSeconds : Self.frozenSeconds
                if Date().timeIntervalSince(self.lastFrameAt) > limit {
                    self.cameraLost("no frames for \(Int(limit)) s")
                    return
                }
            }
        }
    }

    /// Turn the camera on (if needed) and return a fresh frame, or nil if none arrives in time.
    func captureFrame(timeout: TimeInterval = 6) async -> Data? {
        capturesInProgress += 1
        defer { capturesInProgress -= 1 }
        // Every request gets a fresh set of tries.
        cameraRecoveryAttempts = 0
        if deviceSession?.state == .paused { deviceSession?.resume() }
        // Never await the start itself: its permission check can hang while the phone is locked.
        if camera == nil && cameraStarting && Date().timeIntervalSince(cameraStartBegan) > 10 {
            print("[RayBan] Last camera start hung for over 10 s; trying again")
            cameraStarting = false
        }
        if camera == nil && !cameraStarting { Task { await self.startCamera() } }
        let deadline = Date().addingTimeInterval(timeout)
        // Skip the first few frames while exposure settles.
        let settle = Self.usesWiFiStreaming ? 12 : 8
        while Date() < deadline {
            if camera != nil, framesSinceStart >= settle, highQualityPhotos,
               let photo = await capturePhoto() {
                keepCameraAlive()
                return photo
            }
            if camera != nil, framesSinceStart >= settle, let image = latestImage,
               let jpeg = image.jpegData(compressionQuality: jpegQuality) {
                print("[RayBan] Captured frame after \(framesSinceStart) frames, \(Int(image.size.width * image.scale))x\(Int(image.size.height * image.scale)) (\(jpeg.count) bytes)")
                keepCameraAlive()
                return jpeg
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        FaultLog.note("cámara", "no llegó la foto en \(Int(timeout)) s (\(framesSinceStart) imágenes)")
        print("[RayBan] No frame within \(timeout)s (camera \(camera == nil ? "never started" : "started, \(framesSinceStart) frames"), starting: \(cameraStarting), app \(UIApplication.shared.applicationState == .background ? "in background" : "in foreground"))")
        keepCameraAlive()
        return latestFrame
    }

    /// Restart the idle countdown; the camera turns off after a quiet stretch to save battery.
    /// Filming mode: the camera stays on, so "turn this on" doesn't wait for it to start.
    var keepCameraOn = false {
        didSet {
            guard keepCameraOn != oldValue else { return }
            print("[RayBan] Filming mode \(keepCameraOn ? "on: camera stays on" : "off")")
            if keepCameraOn { cameraIdleTimer?.invalidate(); Task { await self.startCamera() } }
            else if camera != nil { keepCameraAlive() }
        }
    }

    func keepCameraAlive() {
        cameraIdleTimer?.invalidate()
        if keepCameraOn { return }
        cameraIdleTimer = Timer.scheduledTimer(withTimeInterval: Self.cameraIdleSeconds, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.stopCamera() }
        }
    }

    /// A full-quality still photo from the glasses while the stream runs, resized for Claude.
    /// nil if it fails or takes too long (the caller then uses a video frame).
    private func capturePhoto(timeout: TimeInterval = 7) async -> Data? {
        guard let stream = camera?.stream, photoWaiter == nil else { return nil }
        let started = Date()
        let raw: Data? = await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            photoWaiter = cont
            guard stream.capturePhoto(format: .jpeg) else {
                print("[RayBan] Photo capture refused; using a video frame")
                finishPhoto(nil)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, self.photoWaiter != nil else { return }
                print("[RayBan] Photo took over \(Int(timeout)) s; using a video frame")
                self.finishPhoto(nil)
            }
        }
        guard let raw, let image = UIImage(data: raw) else { return nil }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        let w = image.size.width * image.scale, h = image.size.height * image.scale
        let scale = min(1, Self.photoMaxSide / max(w, h))
        let target = CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = scale < 1
            ? UIGraphicsImageRenderer(size: target, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
            : image
        let jpeg = resized.jpegData(compressionQuality: 0.85)
        print("[RayBan] Photo \(Int(w))x\(Int(h)) in \(ms) ms → sent \(Int(target.width))x\(Int(target.height)) (\(jpeg?.count ?? 0) bytes)")
        return jpeg
    }

    private func finishPhoto(_ data: Data?) {
        let waiter = photoWaiter
        photoWaiter = nil
        waiter?.resume(returning: data)
    }

    func stopCamera() {
        cameraIdleTimer?.invalidate()
        cameraIdleTimer = nil
        endCameraRecovery()
        guard camera != nil else { return }
        print("[RayBan] Camera off")
        finishPhoto(nil)
        streamTokens.clear()
        cameraGeneration += 1
        camera?.stop()
        camera = nil
        cameraOn = false
        isRunning = false
        latestFrame = nil
        latestImage = nil
    }

    func startCamera() async {
        guard let session = deviceSession, session.state == .started, camera == nil, !cameraStarting else { return }
        cameraStarting = true
        cameraProblem = nil
        cameraStartBegan = Date()
        defer { cameraStarting = false }
        framesSinceStart = 0
        let wearables = Wearables.shared
        print("[RayBan] Starting camera (app \(UIApplication.shared.applicationState == .background ? "in background" : "in foreground"))")
        do {
            let status = try await wearables.checkPermissionStatus(.camera)
            print("[RayBan] Camera permission: \(status)")
            if status != .granted {
                print("[RayBan] Requesting camera permission (opens Meta AI)...")
                guard try await wearables.requestPermission(.camera) == .granted else {
                    connectionStatus = .error(String(localized: "Camera permission denied. Grant it in the Meta AI app."))
                    return
                }
            }
        } catch {
            print("[RayBan] Permission error: \(error)")
            connectionStatus = .error(error.localizedDescription)
            return
        }

        // Wi-Fi build (paid Apple team, VC_WIFI_STREAMING = YES): full 720x1280 @ 30fps, so Claude can
        // read small text. Bluetooth Classic (free Apple ID): 504x896 @ 15fps to fit the bandwidth.
        // Either way the SDK lowers quality on its own if the link can't keep up.
        let config = Self.usesWiFiStreaming
            ? StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 30)
            : StreamConfiguration(videoCodec: .raw, resolution: .medium, frameRate: 15)
        print("[RayBan] Requesting \(Self.usesWiFiStreaming ? "720x1280 @ 30fps (Wi-Fi build)" : "504x896 @ 15fps (Bluetooth build)")")
        do {
            guard let newCamera = try session.addCamera(config: config) else {
                connectionStatus = .error(String(localized: "Couldn't create the glasses camera. Try again."))
                return
            }
            camera = newCamera
            cameraOn = true
            cameraGeneration += 1
            let generation = cameraGeneration
            lastFrameAt = Date()
            startCameraWatchdog(generation: generation)
            keepCameraAlive()
            let stream = newCamera.stream

            stream.statePublisher.listen { [weak self] (state: StreamState) in
                Task { @MainActor [weak self] in
                    guard let self, self.cameraGeneration == generation else { return }
                    print("[RayBan] Stream state: \(state)")
                    switch state {
                    case .streaming:
                        self.isRunning = true
                    case .stopped:
                        self.cameraLost("the glasses stopped the video")
                    default:
                        break
                    }
                }
            }.store(in: streamTokens)

            stream.videoFramePublisher.listen { [weak self] (frame: VideoFrame) in
                guard let image = frame.makeUIImage() else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.cameraGeneration == generation else { return }
                    self.latestImage = image
                    self.frameCount += 1
                    self.framesSinceStart += 1
                    let now = Date()
                    self.lastFrameAt = now
                    // A steady picture again: forget earlier drops.
                    if self.framesSinceStart == 60 { self.cameraRecoveryAttempts = 0 }
                    if now.timeIntervalSince(self.lastCaptureTime) >= self.frameInterval {
                        self.lastCaptureTime = now
                        if let jpeg = image.jpegData(compressionQuality: self.jpegQuality) {
                            self.latestFrame = jpeg
                            if self.frameCount < 5 || self.frameCount % 300 == 0 {
                                print("[RayBan] Frame \(self.frameCount) (\(jpeg.count) bytes)")
                            }
                        }
                    }
                }
            }.store(in: streamTokens)

            stream.photoDataPublisher.listen { [weak self] (photo: PhotoData) in
                Task { @MainActor [weak self] in self?.finishPhoto(photo.data) }
            }.store(in: streamTokens)

            stream.errorPublisher.listen { [weak self] (error: StreamError) in
                Task { @MainActor [weak self] in
                    guard let self, self.cameraGeneration == generation else { return }
                    print("[RayBan] Stream error: \(error)")
                    // A failed photo doesn't stop the video: fall back to a frame.
                    if error == .photoCaptureFailed {
                        self.finishPhoto(nil)
                        return
                    }
                    // Trying again can't fix these; the user has to do something first.
                    let needsUser: [StreamError] = [.permissionDenied, .localNetworkPermissionDenied,
                                                    .hingesClosed, .thermalHot, .batteryLow, .peakPowerLimit]
                    if needsUser.contains(error) {
                        self.stopCamera()
                        self.cameraProblem = error.localizedDescription
                        return
                    }
                    let neverStreamed = self.framesSinceStart == 0
                    // The stream sometimes can't start again on the same session (seen on iPad):
                    // after two tries, restart the glasses session once and start the camera with it.
                    if neverStreamed, self.cameraRecoveryAttempts >= 2,
                       Date().timeIntervalSince(self.lastCameraSessionRestart) > 60 {
                        self.lastCameraSessionRestart = Date()
                        self.stopCamera()
                        self.cameraAfterRestart = true
                        print("[RayBan] Camera wouldn't start; restarting the glasses session")
                        self.deviceSession?.stop()
                        return
                    }
                    self.cameraLost("\(error)")
                }
            }.store(in: streamTokens)

            print("[RayBan] Starting camera stream...")
            stream.start()
        } catch {
            print("[RayBan] addCamera failed: \(error)")
            connectionStatus = .error(error.localizedDescription)
        }
    }

    /// Back on screen: if the glasses connection had given up, start it over.
    func retryIfGivenUp() {
        guard GlassesSDK.ready, isRegistered, deviceSession == nil, sessionRetryTask == nil else { return }
        guard case .error = connectionStatus else { return }
        stop()
        try? start()
    }

    func stop() {
        endCameraRecovery()
        sessionResumeTask?.cancel()
        sessionResumeTask = nil
        sessionRetryTask?.cancel()
        sessionRetryTask = nil
        cameraAfterRestart = false
        finishPhoto(nil)
        cameraGeneration += 1
        sessionAttempts = 0
        startAfterRegistration = false
        cameraIdleTimer?.invalidate()
        cameraIdleTimer = nil
        streamTokens.clear()
        camera?.stop()
        camera = nil
        cameraOn = false
        let session = deviceSession
        deviceSession = nil
        sessionTokens.clear()
        session?.stop()
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        deviceSelector = nil
        isRunning = false
        connectionStatus = .disconnected
        latestFrame = nil
        latestImage = nil
        glassesName = String(localized: "Not Connected")
        hasActiveDevice = false
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
    }
}
