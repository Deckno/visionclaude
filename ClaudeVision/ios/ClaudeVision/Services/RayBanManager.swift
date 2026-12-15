import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera

// DAT 1.x: registration -> DeviceSession (started) -> camera permission -> addCamera -> camera.stream.
// Mirrors the SDK's CameraAccess sample (CameraViewModel / WearablesViewModel).
@MainActor
class RayBanManager: NSObject, ObservableObject, FrameSource {

    /// Set by ClaudeVisionApp when Wearables.configure() throws. The SDK is not touched while set.
    static var configureError: String?

    // MARK: - FrameSource Protocol

    // Frame data is not @Published: SettingsView observes this object and frames arrive ~30x/s.
    // RayBanVideoView polls latestImage; views that only need "is there a frame" watch hasFrame.
    var latestFrame: Data?
    var latestImage: UIImage? {
        didSet { if hasFrame != (latestImage != nil) { hasFrame = latestImage != nil } }
    }
    @Published private(set) var hasFrame = false
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected

    let sourceType: FrameSourceType = .rayBan

    // MARK: - State

    @Published var glassesName: String = "Not Connected"
    @Published var hasActiveDevice: Bool = false
    @Published var registrationState: String = "unregistered"
    @Published var isRegistered: Bool = false
    /// Last configure / registration / permission / session error. Shown in Settings regardless of camera source.
    @Published var lastError: String?

    // DAT SDK
    private lazy var deviceSelector = AutoDeviceSelector(wearables: Wearables.shared)
    private var deviceSession: DeviceSession?
    private var camera: MWDATCamera.Camera?
    // A fresh bag per session / camera: clear() is nonisolated and may run after new tokens are inserted.
    private var sessionTokens = ListenerTokenBag()
    private var streamTokens = ListenerTokenBag()
    private var registrationTask: Task<Void, Never>?
    private var availabilityTask: Task<Void, Never>?
    private var cameraStartTask: Task<Void, Never>?
    private var registrationInFlight = false
    /// start() was called and stop() wasn't: start a session again when registration or the device comes back.
    private var wantsStream = false
    /// requestPermission switches to Meta AI; auto-starts (reconnects, hinges reopened) must not do that repeatedly.
    private var askedCameraPermission = false
    private var waitTask: Task<Void, Never>?
    private static let waitingPrefix = "Waiting for glasses…"

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    private func sdkConfigured() -> Bool {
        guard let error = Self.configureError else { return true }
        lastError = "Meta DAT SDK failed to configure: \(error)"
        return false
    }

    // MARK: - Registration (MUST complete before streaming)

    func startMonitoringRegistration() {
        guard sdkConfigured() else { return }
        let wearables = Wearables.shared
        apply(wearables.registrationState)
        registrationTask = Task { @MainActor [weak self] in
            for await state in wearables.registrationStateStream() {
                self?.apply(state)
            }
        }
        // Watched for the app's lifetime, session or not: reopening the hinges brings the device back
        // but does not restart a session (session-lifecycle skill), so we have to.
        let selector = deviceSelector
        availabilityTask = Task { @MainActor [weak self] in
            for await device in selector.activeDeviceStream() {
                guard let self else { return }
                let cameBack = device != nil && !self.hasActiveDevice
                self.hasActiveDevice = device != nil
                self.glassesName = device.flatMap { wearables.deviceForIdentifier($0)?.nameOrId() } ?? "No Device"
                print("[RayBan] Active device: \(device ?? "none")")
                if cameBack { self.autoStart() }
            }
        }
    }

    private static let unavailableHint = "Meta AI registration unavailable. Open Meta AI, check the glasses are connected there and Developer Mode is on."

    private func apply(_ state: RegistrationState) {
        let wasRegistered = isRegistered
        switch state {
        case .registered: registrationState = "registered"
        case .registering: registrationState = "registering"
        case .available: registrationState = "unregistered"
        case .unavailable: registrationState = "unavailable"
        }
        isRegistered = state == .registered
        if isRegistered || lastError == Self.unavailableHint { lastError = nil }
        if state == .unavailable, lastError == nil { lastError = Self.unavailableHint }
        print("[RayBan] Registration state: \(registrationState)")
        if isRegistered, !wasRegistered { autoStart() }
    }

    /// Fires only on transitions (registered, device came back), never from session/stream events, so a start that
    /// keeps failing cannot loop.
    private func autoStart() {
        guard wantsStream, isRegistered, deviceSession == nil else { return }
        start(retryIfBusy: true)
    }

    func register() async {
        guard sdkConfigured() else { return }
        let wearables = Wearables.shared
        apply(wearables.registrationState)
        guard !isRegistered else {
            print("[RayBan] Already registered")
            return
        }
        guard !registrationInFlight, wearables.registrationState != .registering else {
            lastError = "Registration already in progress. Finish it in Meta AI, then come back here."
            return
        }
        registrationInFlight = true
        defer { registrationInFlight = false }

        lastError = nil
        do {
            print("[RayBan] Starting registration with Meta AI...")
            connectionStatus = .connecting
            try await wearables.startRegistration()
            // Returned without throwing; success arrives later via handleUrl -> .registered (which clears this).
            if wearables.registrationState == .available || wearables.registrationState == .unavailable {
                lastError = "Meta AI didn't confirm registration. If it didn't open, check it's installed and signed in, the glasses are connected there and Developer Mode is on, then tap Connect again."
                if deviceSession == nil { disconnectUnlessError() }
            }
        } catch {
            fail("Registration failed: \(describe(error))")
        }
    }

    /// Meta AI calls back via claudevision://?metaWearablesAction=... after registration / permission flows.
    func handleUrl(_ url: URL) async {
        guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .contains(where: { $0.name == "metaWearablesAction" }) == true,
              sdkConfigured()
        else { return }

        print("[RayBan] Received DAT SDK callback: \(url)")
        do {
            _ = try await Wearables.shared.handleUrl(url)
        } catch {
            fail("Meta AI callback failed: \(describe(error))")
        }
    }

    // MARK: - FrameSource Implementation

    func start() throws { start(retryIfBusy: true) }

    private func start(retryIfBusy: Bool) {
        guard sdkConfigured() else { return }
        wantsStream = true
        if let session = deviceSession {
            // Session still up but its camera is gone (permission denied, addCamera nil, stream error): add it again.
            if session.state == .started, camera == nil {
                connectionStatus = .connecting
                startCamera(on: session)
            }
            return
        }

        let wearables = Wearables.shared
        guard wearables.registrationState == .registered else {
            // No auto-register here: it would bounce the user into Meta AI on every launch/reconnect.
            // apply() starts the session once registration completes.
            // Keep an existing lastError: it may hold the real cause from register() (e.g. unauthorized).
            let msg = "Not registered with Meta AI. Tap 'Connect Glasses via Meta AI' in Settings."
            connectionStatus = .error(msg)
            if lastError == nil { lastError = msg }
            return
        }

        // AutoDeviceSelector fills its active device asynchronously; createSession before it has one throws
        // noEligibleDevice. If it hasn't picked a pair, name a connected one directly (Meta's BirdSpotter sample
        // always does). Neither: wait; the availability monitor or the 2 s poll retries.
        let selector: any DeviceSelector
        if deviceSelector.activeDevice != nil {
            selector = deviceSelector
        } else if let id = connectedDevice() {
            print("[RayBan] Auto selector has no device; using connected device \(id)")
            selector = SpecificDeviceSelector(device: id)
        } else {
            connectionStatus = .connecting
            lastError = Self.waitingPrefix + "\n" + deviceDiagnosis()
            if waitTask == nil {  // ponytail: 2 s poll keeps the diagnosis live; per-device listeners if it ever matters
                waitTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    self?.waitTask = nil
                    self?.autoStart()  // no-op once stopped, registered-out or a session exists
                }
            }
            return
        }

        connectionStatus = .connecting
        print("[RayBan] Starting device session...")
        do {
            let session = try wearables.createSession(deviceSelector: selector)
            deviceSession = session
            // Subscribe before start() so no transitions are missed.
            session.statePublisher.listen { [weak self] state in
                Task { @MainActor [weak self] in self?.handleSessionState(state, session: session) }
            }.store(in: sessionTokens)
            session.errorPublisher.listen { [weak self] error in
                Task { @MainActor [weak self] in self?.handleSessionError(error) }
            }.store(in: sessionTokens)
            try session.start()
        } catch {
            tearDown()
            if retryIfBusy, (error as? DeviceSessionError) == .sessionAlreadyExists {
                // stop() lets go of the old session before it reaches .stopped; give it a second, retry once.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, self.wantsStream, self.deviceSession == nil else { return }
                    self.start(retryIfBusy: false)
                }
                return
            }
            fail(describe(error))
        }
    }

    private func handleSessionState(_ state: DeviceSessionState, session: DeviceSession) {
        guard session === deviceSession else { return }
        print("[RayBan] Session state: \(state.description)")
        switch state {
        case .started:
            startCamera(on: session)
        case .stopped:
            // Ended by the SDK (hinges closed, device lost, unregistered...). The availability monitor / apply()
            // start a fresh one when the device or registration comes back.
            tearDown()
            disconnectUnlessError()
        case .idle, .starting, .paused, .stopping:
            if !isRunning { connectionStatus = .connecting }
        }
    }

    private func handleSessionError(_ error: DeviceSessionError) {
        // Non-blocking compatibility warning (CHANGELOG 1.1): show it, keep going.
        if error == .dwaOutOfStuRange {
            lastError = describe(error)
            return
        }
        fail(describe(error))
    }

    /// One camera start in flight at a time: a duplicate .started would hit PermissionError.requestInProgress.
    private func startCamera(on session: DeviceSession) {
        guard camera == nil, cameraStartTask == nil else { return }
        cameraStartTask = Task { @MainActor [weak self] in
            await self?.addCamera(on: session)
            // When cancelled, tearDown() already reset it (and a newer task may own the slot).
            if !Task.isCancelled { self?.cameraStartTask = nil }
        }
    }

    /// Camera permission check/request (opens Meta AI if needed), then add the camera and start streaming.
    private func addCamera(on session: DeviceSession) async {
        let wearables = Wearables.shared
        do {
            let status = try await wearables.checkPermissionStatus(.camera)
            print("[RayBan] Camera permission status: \(status)")
            if status != .granted {
                guard !askedCameraPermission else {
                    fail("Camera permission not granted. Allow VisionClaude's camera in Meta AI, then switch camera source to retry.")
                    return
                }
                askedCameraPermission = true
                print("[RayBan] Requesting camera permission (will open Meta AI)...")
                guard try await wearables.requestPermission(.camera) == .granted else {
                    fail("Camera permission denied. Grant in Meta AI app.")
                    return
                }
            }
        } catch {
            guard !Task.isCancelled else { return }  // torn down meanwhile
            // Try starting anyway — Developer Mode may bypass permissions; the stream reports permissionDenied if not.
            lastError = "Camera permission check failed: \(describe(error))"
            print("[RayBan] \(lastError ?? "")")
        }

        guard session === deviceSession, session.state == .started, camera == nil else { return }

        // 30fps, high resolution (720x1280), raw frames
        let config = StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 30)
        do {
            guard let newCamera = try session.addCamera(config: config) else {
                fail("Couldn't create the glasses camera. Try again.")
                return
            }
            camera = newCamera
            observe(newCamera)
            newCamera.stream.start()
            print("[RayBan] Camera stream started")
        } catch {
            fail(describe(error))
        }
    }

    private func observe(_ cam: MWDATCamera.Camera) {
        let stream = cam.stream
        stream.statePublisher.listen { [weak self] state in
            Task { @MainActor [weak self] in self?.handleStreamState(state, of: cam) }
        }.store(in: streamTokens)

        stream.videoFramePublisher.listen { [weak self] frame in
            guard let image = frame.makeUIImage() else { return }
            Task { @MainActor [weak self] in
                guard let self, self.camera === cam else { return }  // queued before teardown: stale
                self.handleFrame(image)
            }
        }.store(in: streamTokens)

        stream.errorPublisher.listen { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                print("[RayBan] Stream error: \(error)")
                self.fail(self.describe(error))
            }
        }.store(in: streamTokens)
    }

    private func handleStreamState(_ state: StreamState, of cam: MWDATCamera.Camera) {
        guard cam === camera else { return }  // late event from a previous camera
        print("[RayBan] Stream state: \(state)")
        switch state {
        case .streaming:
            isRunning = true
            lastError = nil
            connectionStatus = .connected
        case .stopped:
            isRunning = false
            // Detach so a later addCamera() can register a new one (teardown cascades parent -> child only).
            streamTokens.clear()
            streamTokens = ListenerTokenBag()
            cam.stop()
            camera = nil
            // Never hand Claude (or the preview) a frame from a stream that's gone.
            latestFrame = nil
            latestImage = nil
            disconnectUnlessError()
        case .paused:
            latestFrame = nil  // preview keeps the frozen frame; Claude gets none until frames resume
            connectionStatus = .connecting
        case .waitingForDevice, .starting, .stopping:
            connectionStatus = .connecting
        }
    }

    private func handleFrame(_ image: UIImage) {
        // Always update preview
        latestImage = image

        // Throttle JPEG for Claude
        let now = Date()
        guard now.timeIntervalSince(lastCaptureTime) >= frameInterval,
              let jpegData = image.jpegData(compressionQuality: jpegQuality) else { return }
        lastCaptureTime = now
        latestFrame = jpegData
    }

    func stop() {
        wantsStream = false
        askedCameraPermission = false  // stop() is user-driven (source switch): the next start may ask again
        if lastError?.hasPrefix(Self.waitingPrefix) == true { lastError = nil }
        // Stopping the session cascades to the camera and its stream.
        deviceSession?.stop()
        tearDown()
        connectionStatus = .disconnected
    }

    private func tearDown() {
        sessionTokens.clear()
        sessionTokens = ListenerTokenBag()
        streamTokens.clear()
        streamTokens = ListenerTokenBag()
        cameraStartTask?.cancel()
        cameraStartTask = nil
        camera = nil
        deviceSession = nil
        isRunning = false
        latestFrame = nil
        latestImage = nil
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
        availabilityTask?.cancel()
        availabilityTask = nil
    }

    // MARK: - Errors

    private func fail(_ message: String) {
        print("[RayBan] Error: \(message)")
        lastError = message
        connectionStatus = .error(message)
    }

    /// A connected pair, worn first (BirdSpotter's ranking). Compatibility isn't filtered: if it's wrong,
    /// createSession reports the precise reason (update required, SDK too old) instead of us waiting forever.
    private func connectedDevice() -> DeviceIdentifier? {
        let wearables = Wearables.shared
        let connected = wearables.devices.compactMap { wearables.deviceForIdentifier($0) }
            .filter { $0.linkState == .connected }
        return (connected.first(where: { $0.donState == .donned }) ?? connected.first)?.identifier
    }

    /// What the SDK knows about each paired pair of glasses, for when the selector finds none eligible.
    private func deviceDiagnosis() -> String {
        let wearables = Wearables.shared
        let devices = wearables.devices.compactMap { wearables.deviceForIdentifier($0) }
        guard !devices.isEmpty else {
            return "Meta's toolkit sees no glasses. In Meta AI: glasses connected and Developer Mode on, then reopen VisionClaude."
        }
        return devices.map { d in
            var line = "\(d.nameOrId()) (\(d.deviceType())): link \(d.linkState), \(d.compatibility().displayString), hinges \(d.hingeState), worn \(d.donState)"
            switch d.compatibility() {
            case .deviceUpdateRequired: line += ". Update the glasses in Meta AI."
            case .sdkUpdateRequired: line += ". This build's Meta toolkit (1.1.1) is too old for these glasses."
            default: break
            }
            return line
        }.joined(separator: "\n")
    }

    private func disconnectUnlessError() {
        if case .error = connectionStatus { return }
        connectionStatus = .disconnected
    }

    private func describe(_ error: Error) -> String {
        switch error {
        case let e as StreamError:
            switch e {
            case .deviceNotFound: return "Glasses not found. Power on and open hinges."
            case .deviceNotConnected: return "Glasses not connected for streaming. Check Bluetooth and that Meta AI shows them connected."
            case .permissionDenied: return "Camera permission denied. Grant in Meta AI app Settings."
            case .hingesClosed: return "Open the glasses hinges (and wear them) to stream."
            case .thermalHot: return "Glasses too hot. Streaming paused."
            case .batteryLow: return "Glasses battery too low to stream."
            case .peakPowerLimit: return "Glasses at peak power limit. Try again shortly."
            case .timeout: return "Connection timed out. Try again."
            case .videoStreamingError: return "Video stream failed. Restart app."
            case .audioStreamingError: return "Glasses audio stream failed."
            case .photoCaptureFailed: return "Photo capture failed."
            case .internalError: return "Internal SDK error. Restart app."
            @unknown default: return e.description
            }
        case let e as DeviceSessionError:
            switch e {
            case .notRegistered: return "Not registered with Meta AI. Tap 'Connect Glasses via Meta AI'."
            case .noEligibleDevice: return "No eligible glasses.\n" + deviceDiagnosis()
            case .insufficientSDKVersion: return "Glasses require a newer Meta DAT SDK than this build (1.1.1). Rebuild VisionClaude with a newer SDK."
            case .datAppOnTheGlassesUpdateRequired: return "The DAT app on the glasses needs an update. Update the glasses in Meta AI."
            case .dwaOutOfStuRange: return "Glasses software version is outside the supported range (non-blocking). Consider updating glasses/Meta AI."
            case .dwaUnavailable: return "Glasses app unavailable (\(e.description)). Update the glasses in Meta AI."
            case .thermalCritical, .thermalEmergency: return "Glasses too hot. Let them cool down."
            case .batteryCritical: return "Glasses battery critically low."
            case .peakPowerShutdown: return "Glasses hit their peak power limit. Try again shortly."
            case .sessionAlreadyExists, .sessionAlreadyStopped, .sessionIdle,
                 .capabilityAlreadyActive, .capabilityNotFound, .unexpectedError:
                return "Glasses session error: \(e.description)"
            @unknown default: return e.description
            }
        case let e as RegistrationError:
            switch e {
            case .unauthorized: return "Meta Wearables says this app isn't authorized to register (unauthorized). Check Developer Mode is ON for these glasses in Meta AI."
            case .metaAINotInstalled: return "Meta AI app is not installed."
            case .networkUnavailable: return "No internet. Registration needs a network connection."
            case .configurationInvalid: return "DAT configuration invalid (Info.plist MWDAT keys)."
            case .alreadyRegistered: return "Already registered."
            case .unknown: return "Unknown registration error (\(e.description))."
            @unknown default: return e.description
            }
        case let e as DatError:
            // PermissionError, WearablesHandleURLError, WearablesError, ...
            return e.description
        default:
            return error.localizedDescription
        }
    }
}
