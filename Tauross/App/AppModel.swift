import SwiftUI
import AVFoundation
import Combine

@MainActor
final class AppModel: ObservableObject {
    @Published var devices: [MirrorDevice] = []
    @Published var selectedID: String?
    @Published var options = StreamOptions()
    @Published var androidRecording = RecordingOptions.load(for: .android) {
        didSet { androidRecording.save(for: .android) }
    }
    @Published var iosRecording = RecordingOptions.load(for: .ios) {
        didSet { iosRecording.save(for: .ios) }
    }
    @Published private(set) var sessions: [String: MirrorSession] = [:]
    @Published private(set) var focusedSessionID: String?
    @Published private(set) var settingUpWiFi = false
    @Published var isRefreshing = false
    @Published var error: String?
    @Published var notice: String?
    @Published private(set) var lastCapture: URL?
    @Published private(set) var captureFolder = CaptureStorage.root
    @Published var diagnostics = ""
    @Published private(set) var iosDiscoveryIssue: String?
    private var monitoring: Task<Void, Never>?
    private var lastEndpoints: [IOSDeviceEndpoint] = []
    private var developerDevices: [DeveloperDevice] = []
    private var pendingConnections: Set<String> = []
    private var finishingSessions: [UUID: MirrorSession] = [:]
    private var observations: [String: AnyCancellable] = [:]
    private let sessionFactory: @MainActor (AppModel, MirrorDevice, StreamOptions) -> MirrorSession
    let requestIOSAccess: () async -> Bool

    init(sessionFactory: @escaping @MainActor (AppModel, MirrorDevice, StreamOptions) -> MirrorSession = {
        MirrorSession(owner: $0, device: $1, options: $2)
    }, requestIOSAccess: @escaping () async -> Bool = { await AVCaptureDevice.requestAccess(for: .video) }) {
        self.sessionFactory = sessionFactory
        self.requestIOSAccess = requestIOSAccess
    }

    var selectedDevice: MirrorDevice? { devices.first { $0.id == selectedID } }
    var commandSession: MirrorSession? { focusedSessionID.flatMap { sessions[$0] } ?? selectedID.flatMap { sessions[$0] } }
    var hasSessions: Bool { !sessions.isEmpty }
    var hasRecordings: Bool { sessions.values.contains(where: \.hasRecording) || finishingSessions.values.contains(where: \.hasRecording) }

    func select(_ device: MirrorDevice) {
        selectedID = device.id
        focusedSessionID = nil
    }

    func focus(_ session: MirrorSession) {
        guard sessions[session.device.id] === session else { return }
        focusedSessionID = session.device.id
        selectedID = session.device.id
    }

    func recordingOptions(for platform: DevicePlatform) -> RecordingOptions {
        platform == .android ? androidRecording : iosRecording
    }

    func startMonitoring() {
        guard monitoring == nil else { return }
        monitoring = Task { await run() }
    }

    private func run() async {
        do { try IOSCaptureService.enableScreenDevices() } catch { diagnostics = error.localizedDescription }
        await refresh()
        var tick = 0
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            for session in Array(sessions.values) { session.updateMetrics() }
            tick += 1
            if tick % 4 == 0 { Task { await refresh(silent: true) } }
        }
    }

    func refresh(silent: Bool = false) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        async let android = refreshAndroid(silent: silent)
        let usb = IOSCaptureService.discover()
        let provider = IOSProvider.current
        let endpoints: [IOSDeviceEndpoint]? = provider == .xcode ? [] : try? await BuiltInIOS.inventory()
        if let endpoints {
            lastEndpoints = endpoints
            LocationWindows.shared.updateEndpoints(endpoints)
        }
        await refreshIOS(usb: usb, endpoints: lastEndpoints, provider: provider) {
            guard DeviceControl.installed else { return [] }
            return try await DeviceControl.devices()
        }
        if endpoints == nil { iosDiscoveryIssue = "Built-in device discovery failed. Reconnect and refresh." }
        let androidStatus = await android
        let iosStatus = iosDiscoveryIssue ?? provider.rawValue
        diagnostics = "\(androidStatus)\niOS · \(iosStatus)\n\n" + devices.map { "\($0.name) · \($0.connection) · \($0.state)" }.joined(separator: "\n")
    }

    func enableDeviceWiFi(_ device: MirrorDevice) async {
        guard device.usesIOSControl, let endpoint = device.locationEndpoint, endpoint.wired, !settingUpWiFi else { return }
        settingUpWiFi = true
        defer { settingUpWiFi = false }
        do {
            try await BuiltInIOS.enableWiFi(endpoint.id)
            notice = "Wi-Fi enabled for " + device.name + "."
            await refresh(silent: true)
        } catch { reportError(error.localizedDescription, for: device) }
    }

    private func refreshAndroid(silent: Bool) async -> String {
        do {
            let android = try await ADBService.devices()
            updateDevices(android + devices.filter { $0.platform == .ios }, verifiedPlatforms: [.android])
            return "Bundled ADB · 35.0.2\nscrcpy-server · 3.3.4\nVideo · H.264 / VideoToolbox"
        } catch {
            if !silent { self.error = "Unable to discover Android devices.\n" + error.localizedDescription }
            return error.localizedDescription
        }
    }

    func refreshIOS(usb: [MirrorDevice], endpoints: [IOSDeviceEndpoint] = [], provider: IOSProvider = .automatic,
                    discover: () async throws -> [DeveloperDevice] = DeviceControl.devices) async {
        func publish() {
            let screens = BuiltInIOS.bindScreens(usb, endpoints: provider == .xcode ? [] : endpoints,
                                                 developers: developerDevices, previous: devices)
            let rows = DeveloperDevice.combine(developerDevices, usb: screens)
            var ios = BuiltInIOS.combine(rows, endpoints: endpoints, developers: developerDevices,
                                         provider: provider, active: Set(sessions.keys))
            // If several identical phones have opaque capture IDs, keep the real
            // screens and suppress redundant, unusable USB placeholders.
            let unidentified = screens.filter { UUID(uuidString: $0.id) != nil && $0.usbScreenID == nil }
            if !unidentified.isEmpty {
                ios.removeAll { row in
                    !row.usesIOSControl && row.usbScreenID == nil &&
                    !screens.contains(where: { IOSIdentifier.matches($0.id, row.id) }) &&
                    unidentified.contains(where: { $0.name == row.name })
                }
            }
            // Preserve the session key when AVFoundation publishes a differently formatted UDID.
            for index in ios.indices {
                let id = ios[index].id
                if let previous = devices.first(where: { $0.platform == .ios && IOSIdentifier.matches($0.id, id) }) {
                    ios[index].id = previous.id
                }
            }
            updateDevices(devices.filter { $0.platform == .android } + ios, verifiedPlatforms: [.ios])
        }
        // USB capture and Xcode discovery are independent. Keep the last paired
        // inventory while Xcode starts, including during a temporary scan failure.
        if provider == .builtIn {
            developerDevices = []
            iosDiscoveryIssue = nil
            publish()
            return
        }
        if !usb.isEmpty || !endpoints.isEmpty { publish() }
        do {
            developerDevices = try await discover()
            iosDiscoveryIssue = nil
        } catch {
            iosDiscoveryIssue = error.localizedDescription
        }
        publish()
    }

    func updateDevices(_ devices: [MirrorDevice], verifiedPlatforms: Set<DevicePlatform> = [.android, .ios]) {
        self.devices = devices
        if !devices.contains(where: { $0.id == selectedID }) { selectedID = devices.first(where: \.isReady)?.id ?? devices.first?.id }
        for row in devices where row.platform == .ios {
            sessions[row.id]?.refreshLocation(from: row)
        }
        let disconnected = sessions.values.filter { session in
            verifiedPlatforms.contains(session.device.platform) && !devices.contains {
                $0.id == session.device.id && ($0.isReady || session.isWaitingForUnlock)
            }
        }
        for session in disconnected {
            sessionFailed(session, message: "Device disconnected. Check the USB cable or Wi-Fi connection and try again.")
        }
    }

    func connect(viewOnly: Bool = false) async {
        guard let device = selectedDevice else { return }
        if let session = sessions[device.id] { session.showMirror(); return }
        guard device.isReady, pendingConnections.insert(device.id).inserted else { return }
        defer { pendingConnections.remove(device.id) }
        error = nil
        if viewOnly && !device.offersUSBViewOnly { return }
        let captureUSB = device.platform == .ios && (viewOnly || !device.usesIOSControl)
        if captureUSB {
            guard await requestIOSAccess() else {
                reportError("Allow Tauross in System Settings → Privacy & Security → Camera to access the iPhone screen source.", for: device)
                return
            }
        }
        // A permission prompt may outlive selection, disconnection, or another open request.
        guard var refreshed = selectedDevice, refreshed.id == device.id, refreshed.isReady else { return }
        if captureUSB && refreshed.usesIOSControl {
            guard refreshed.offersUSBViewOnly else { return }
            refreshed.builtInEndpoint = nil
            refreshed.fallbackCoreID = nil
        }
        if let existing = sessions[device.id] { existing.showMirror(); return }
        let session = sessionFactory(self, refreshed, options)
        sessions[device.id] = session
        observations[device.id] = session.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        session.start()
    }

    func close(_ session: MirrorSession) {
        guard sessions[session.device.id] === session else { return }
        sessions.removeValue(forKey: session.device.id)
        observations.removeValue(forKey: session.device.id)
        if focusedSessionID == session.device.id { focusedSessionID = nil }
        session.stop()
        // Retain a closed window's recording until its file has been finalized.
        if session.hasRecording {
            finishingSessions[session.id] = session
            session.stopRecording { [weak self] in self?.finishingSessions.removeValue(forKey: session.id) }
        }
    }

    func stopAll(onFinished: (() -> Void)? = nil) {
        let active = Array(sessions.values)
        let all = active + Array(finishingSessions.values)
        active.forEach { close($0) }
        guard !all.isEmpty else { onFinished?(); return }
        var remaining = all.count
        for session in all {
            session.stopRecording {
                remaining -= 1
                if remaining == 0 { onFinished?() }
            }
        }
    }

    func sessionFailed(_ session: MirrorSession, message: String) {
        guard sessions[session.device.id] === session else { return }
        close(session)
        reportError(message, for: session.device)
    }

    func reportError(_ message: String, for device: MirrorDevice) { error = "\(device.name): \(message)" }

    func savedCapture(_ url: URL, notice: String, for device: MirrorDevice) {
        lastCapture = url; self.notice = "\(device.name): \(notice)"
    }

    func applyOptions(to session: MirrorSession) {
        guard sessions[session.device.id] === session else { return }
        session.applyOptions(options)
    }

    func showCaptures() {
        do {
            try FileManager.default.createDirectory(at: CaptureStorage.root, withIntermediateDirectories: true)
            NSWorkspace.shared.open(CaptureStorage.root)
        } catch { self.error = error.localizedDescription }
    }

    func chooseCaptureFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Capture Folder"
        panel.prompt = "Choose"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = captureFolder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try CaptureStorage.setRoot(url)
            captureFolder = CaptureStorage.root
        } catch { self.error = error.localizedDescription }
    }
}
