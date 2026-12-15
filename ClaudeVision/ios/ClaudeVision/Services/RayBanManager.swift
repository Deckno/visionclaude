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

    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount: Int = 0

    let sourceType: FrameSourceType = .rayBan

    // MARK: - State

    @Published var glassesName: String = "Not Connected"
    @Published var hasActiveDevice: Bool = false
    @Published var registrationState: String = "unregistered"
    @Published var isRegistered: Bool = false
    /// Last configure / registration / permission / session error. Shown in Settings regardless of camera source.
    @Published var lastError: String?

    // DAT SDK
    private var deviceSession: DeviceSession?
    private var camera: MWDATCamera.Camera?
    private let sessionTokens = ListenerTokenBag()
    private let streamTokens = ListenerTokenBag()
    private var deviceMonitorTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?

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
    }

    private func apply(_ state: RegistrationState) {
        switch state {
        case .registered: registrationState = "registered"
        case .registering: registrationState = "registering"
        case .available: registrationState = "unregistered"
        case .unavailable: registrationState = "unavailable"
        }
        isRegistered = state == .registered
        if isRegistered { lastError = nil }
        print("[RayBan] Registration state: \(registrationState)")
    }

    func register() async {
        guard sdkConfigured() else { return }
        let wearables = Wearables.shared
        apply(wearables.registrationState)
        guard !isRegistered else {
            print("[RayBan] Already registered")
            return
        }

        lastError = nil
        do {
            print("[RayBan] Starting registration with Meta AI...")
            connectionStatus = .connecting
            try await wearables.startRegistration()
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

    func start() throws {
        guard deviceSession == nil, sdkConfigured() else { return }

        let wearables = Wearables.shared
        apply(wearables.registrationState)
        guard isRegistered else {
            print("[RayBan] Not registered — starting registration first")
            connectionStatus = .error("Tap 'Connect Glasses' in Settings to register with Meta AI first")
            Task { await register() }
            return
        }

        connectionStatus = .connecting
        print("[RayBan] Starting device session...")

        let selector = AutoDeviceSelector(wearables: wearables)
        deviceMonitorTask = Task { @MainActor [weak self] in
            for await device in selector.activeDeviceStream() {
                guard let self else { return }
                self.hasActiveDevice = device != nil
                self.glassesName = device.flatMap { wearables.deviceForIdentifier($0)?.nameOrId() } ?? "No Device"
                print("[RayBan] Active device: \(device ?? "none")")
            }
        }

        do {
            let session = try wearables.createSession(deviceSelector: selector)
            deviceSession = session
            // Subscribe before start() so no transitions are missed.
            session.statePublisher.listen { [weak self] state in
                Task { @MainActor [weak self] in self?.handleSessionState(state, session: session) }
            }.store(in: sessionTokens)
            session.errorPublisher.listen { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.fail(self.describe(error))
                }
            }.store(in: sessionTokens)
            try session.start()
        } catch {
            fail(describe(error))
            tearDown()
        }
    }

    private func handleSessionState(_ state: DeviceSessionState, session: DeviceSession) {
        guard session === deviceSession else { return }
        print("[RayBan] Session state: \(state.description)")
        switch state {
        case .started:
            if camera == nil { Task { await startCamera(on: session) } }
        case .stopped:
            // Session ended by the SDK (device lost, unregistered...). Next start() creates a fresh one.
            tearDown()
            disconnectUnlessError()
        case .idle, .starting, .paused, .stopping:
            if !isRunning { connectionStatus = .connecting }
        }
    }

    /// Camera permission check/request (opens Meta AI if needed), then add the camera and start streaming.
    private func startCamera(on session: DeviceSession) async {
        let wearables = Wearables.shared
        do {
            let status = try await wearables.checkPermissionStatus(.camera)
            print("[RayBan] Camera permission status: \(status)")
            if status != .granted {
                print("[RayBan] Requesting camera permission (will open Meta AI)...")
                guard try await wearables.requestPermission(.camera) == .granted else {
                    fail("Camera permission denied. Grant in Meta AI app.")
                    return
                }
            }
        } catch {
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
            observe(newCamera.stream)
            newCamera.stream.start()
            print("[RayBan] Camera stream started")
        } catch {
            fail(describe(error))
        }
    }

    private func observe(_ stream: MWDATCamera.Stream) {
        stream.statePublisher.listen { [weak self] state in
            Task { @MainActor [weak self] in self?.handleStreamState(state) }
        }.store(in: streamTokens)

        stream.videoFramePublisher.listen { [weak self] frame in
            guard let image = frame.makeUIImage() else { return }
            Task { @MainActor [weak self] in self?.handleFrame(image) }
        }.store(in: streamTokens)

        stream.errorPublisher.listen { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let msg = self.describe(error)
                print("[RayBan] Stream error: \(msg)")
                self.connectionStatus = .error(msg)
            }
        }.store(in: streamTokens)
    }

    private func handleStreamState(_ state: StreamState) {
        print("[RayBan] Stream state: \(state)")
        switch state {
        case .streaming:
            isRunning = true
            connectionStatus = .connected
        case .stopped:
            isRunning = false
            // Detach so a later addCamera() can register a new one (teardown cascades parent -> child only).
            streamTokens.clear()
            camera?.stop()
            camera = nil
            disconnectUnlessError()
        case .waitingForDevice, .starting, .stopping, .paused:
            connectionStatus = .connecting
        }
    }

    private func handleFrame(_ image: UIImage) {
        // Always update preview
        latestImage = image
        frameCount += 1

        // Throttle JPEG for Claude
        let now = Date()
        guard now.timeIntervalSince(lastCaptureTime) >= frameInterval,
              let jpegData = image.jpegData(compressionQuality: jpegQuality) else { return }
        lastCaptureTime = now
        latestFrame = jpegData
    }

    func stop() {
        // Stopping the session cascades to the camera and its stream.
        deviceSession?.stop()
        tearDown()
        connectionStatus = .disconnected
        latestFrame = nil
        latestImage = nil
        glassesName = "Not Connected"
        hasActiveDevice = false
    }

    private func tearDown() {
        sessionTokens.clear()
        streamTokens.clear()
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        camera = nil
        deviceSession = nil
        isRunning = false
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
    }

    // MARK: - Errors

    private func fail(_ message: String) {
        print("[RayBan] Error: \(message)")
        lastError = message
        connectionStatus = .error(message)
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
            case .noEligibleDevice: return "No eligible glasses. Check they're connected in Meta AI with Developer Mode on."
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
