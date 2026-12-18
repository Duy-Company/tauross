import Foundation
import Combine

struct LocationTarget: Equatable {
    let coreID: String?
    let endpoint: IOSDeviceEndpoint?
}

extension MirrorDevice {
    var locationTarget: LocationTarget? {
        guard platform == .ios, coreDeviceID != nil || locationEndpoint != nil else { return nil }
        return LocationTarget(coreID: coreDeviceID, endpoint: locationEndpoint)
    }
}

enum BuiltInLocation {
    struct Request: Encodable {
        var points: [LocationPoint] = []
        var speed = 0.0
        var clear = false
        var download = false

        init(_ command: LocationCommand, download: Bool) throws {
            self.download = download
            switch command {
            case .clear: clear = true
            case .coordinate(let lat, let lon): points = [.init(latitude: lat, longitude: lon)]
            case .route(let route, let speed) where route.count >= 2 && speed > 0:
                points = route
                self.speed = speed
            default: throw TaurossError.message("Choose a pin or a route with at least two points.")
            }
        }
    }
}

@MainActor
final class BuiltInLocationSession: ObservableObject {
    private struct Event: Decodable { let state, message: String }
    let target: LocationTarget
    @Published private(set) var message: String?
    @Published private(set) var error: String?
    @Published private(set) var busy = false
    @Published private(set) var running = false
    @Published var needsDownload = false
    @Published var fallbackCommand: LocationCommand?
    private var closing = false
    private var pending: LocationCommand?
    private var process: Process?
    private var input: FileHandle?
    private var activeEndpoint: IOSDeviceEndpoint?
    private let executable: URL

    init(target: LocationTarget, executable: URL = BuiltInIOS.executable) {
        self.target = target
        self.executable = executable
    }

    func retryWithDownload(endpoint: IOSDeviceEndpoint) {
        guard let pending else { return }
        apply(pending, endpoint: endpoint, download: true)
    }

    func apply(_ command: LocationCommand, endpoint: IOSDeviceEndpoint, download: Bool = false) {
        guard !busy, target.endpoint == endpoint, !endpoint.id.isEmpty, activeEndpoint == nil || activeEndpoint == endpoint else { return }
        error = nil
        pending = command
        do {
            let request = try BuiltInLocation.Request(command, download: download)
            var data = try JSONEncoder().encode(request)
            data.append(10)
            guard data.count < 1024 * 1024 else { throw TaurossError.message("This route has too many points.") }
            if process == nil { try start(endpoint) }
            busy = true
            message = command == .clear ? "Stopping…" : "Preparing location…"
            guard let input else { throw TaurossError.message("Built-in helper unavailable.") }
            try input.write(contentsOf: data)
        } catch {
            self.error = error.localizedDescription
            close()
        }
    }

    private func start(_ endpoint: IOSDeviceEndpoint) throws {
        let child = Process(), commands = Pipe(), events = Pipe()
        child.executableURL = executable
        child.arguments = ["run", endpoint.id, endpoint.transport]
        child.standardInput = commands
        child.standardOutput = events
        child.standardError = FileHandle.nullDevice
        try child.run()
        closing = false
        process = child
        activeEndpoint = endpoint
        input = commands.fileHandleForWriting
        // The device can disconnect just before a write to the helper.
        _ = fcntl(commands.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        running = true
        Task { [weak self] in
            var last: Event?
            var connected = false
            do {
                for try await line in events.fileHandleForReading.bytes.lines {
                    guard let self, self.process === child else { return }
                    guard let event = try? JSONDecoder().decode(Event.self, from: Data(line.utf8)) else { continue }
                    last = event
                    self.message = event.message
                    if event.state == "connected" || event.state == "active" { connected = true }
                    if event.state == "active" { self.busy = false }
                }
            } catch {
                if child.isRunning { child.terminate() }
            }
            guard let self, self.process === child else { return }
            self.process = nil
            self.activeEndpoint = nil
            self.input = nil
            self.running = false
            self.busy = false
            switch last?.state {
            case "download": self.needsDownload = true
            case "stopped": break
            case "error":
                self.error = last?.message
                if !connected, !self.closing, self.target.coreID != nil, self.pending != .clear {
                    self.fallbackCommand = self.pending
                }
            default: self.error = "Built-in location ended unexpectedly. Reconnect and press Stop."
            }
        }
    }

    func updateEndpoints(_ endpoints: [IOSDeviceEndpoint]) {
        guard let activeEndpoint, !endpoints.contains(where: { $0.rowID == activeEndpoint.rowID }) else { return }
        close()
        error = "Device disconnected. Reconnect the device and press Stop to restore its location."
    }

    func close() {
        closing = true
        // Closing stdin tells the helper to stop simulation before leaving the tunnel.
        try? input?.close()
        input = nil
        if let child = process {
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
                if child.isRunning { child.terminate() }
            }
        }
    }
}
