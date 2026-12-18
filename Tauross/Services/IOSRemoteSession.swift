import AppKit
import CoreImage

struct DeviceTunnel {
    let name, host, peer: String

    static func resolve(_ address: String) throws -> Self {
        var peer = in6_addr(), list: UnsafeMutablePointer<ifaddrs>?
        guard inet_pton(AF_INET6, address, &peer) == 1, getifaddrs(&list) == 0, let first = list else {
            throw TaurossError.message("The CoreDevice tunnel has no IPv6 address.")
        }
        defer { freeifaddrs(first) }
        // Match the /64, never select the first tunnel on a multi-device Mac.
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let name = String(cString: item.pointee.ifa_name)
            guard name.hasPrefix("utun"), let socket = item.pointee.ifa_addr,
                  socket.pointee.sa_family == AF_INET6 else { continue }
            var host = socket.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard memcmp(&host, &peer, 8) == 0,
                  inet_ntop(AF_INET6, &host, &buffer, socklen_t(buffer.count)) != nil else { continue }
            return Self(name: name, host: String(cString: buffer), peer: address)
        }
        throw TaurossError.message("No matching CoreDevice tunnel. Check Wi-Fi and reconnect in Device Hub.")
    }
}

enum IOSFrameReader {
    static func read(_ file: FileHandle) throws -> Data? {
        func exact(_ count: Int) throws -> Data {
            var bytes = Data()
            while bytes.count < count, let part = try file.read(upToCount: count - bytes.count), !part.isEmpty {
                bytes.append(part)
            }
            return bytes
        }
        let header = try exact(4)
        if header.isEmpty { return nil }
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard header.count == 4, (1...32_000_000).contains(length) else {
            throw TaurossError.message("Invalid CoreDevice video frame size.")
        }
        let data = try exact(length)
        guard data.count == length else { throw TaurossError.message("Incomplete CoreDevice video frame.") }
        return data
    }

    static func builtInStream(_ file: FileHandle, to surface: VideoSurface) throws {
        let decoder = H264Decoder(surface: surface)
        let start = DispatchTime.now().uptimeNanoseconds
        var previousConfig: Data?
        while let data = try read(file) {
            guard data.count > 5, let flags = data.first, flags <= 3 else {
                throw TaurossError.message("Invalid built-in video packet.")
            }
            let config = flags & 1 != 0
            if config && data == previousConfig { continue }
            if config { previousConfig = data }
            surface.addBytes(data.count)
            try decoder.consume(Data(data.dropFirst()), pts: (DispatchTime.now().uptimeNanoseconds - start) / 1000,
                                config: config, hevc: flags & 2 != 0)
        }
    }

    static func stream(_ file: FileHandle, to surface: VideoSurface) throws {
        let context = CIContext(options: [.cacheIntermediates: false])
        while let data = try read(file) {
            try autoreleasepool {
                var buffer: CVPixelBuffer?
                guard let image = CIImage(data: data), image.extent.width * image.extent.height <= 24_000_000,
                      CVPixelBufferCreate(nil, Int(image.extent.width), Int(image.extent.height),
                                          kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                                          &buffer) == kCVReturnSuccess, let buffer else {
                    throw TaurossError.message("Unable to decode CoreDevice video.")
                }
                context.render(image, to: buffer)
                surface.addBytes(data.count)
                surface.publish(buffer)
            }
        }
    }
}

// The fixed-size HID reports use little-endian coordinates and a 48-bit host clock.
// See the iphone-use attribution in DEPENDENCIES.md.
enum IOSInput {
    static let hoverPreferenceKey = "ios.pointerHover"
    case hover(CGPoint)
    case touch(CGPoint, down: Bool)
    case key(UInt8, shift: Bool)
    case home

    // ipb AbsolutePointerReport. Coordinates are unsigned 16.16 fractions of
    // the displayed image. No button is held, so moving never creates a tap.
    static func hoverReport(_ point: CGPoint, timestamp: UInt64 = mach_absolute_time()) -> Data {
        var data = Data([0x13])
        for axis in [point.x, point.y] {
            var value = UInt32((min(1, max(0, axis)) * 65536).rounded()).littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: [0, 0])
        var time = timestamp.littleEndian
        withUnsafeBytes(of: &time) { data.append(contentsOf: $0) }
        return data
    }

    static func touchReport(_ point: CGPoint, down: Bool) -> Data {
        var data = Data([9, 1, 5, down ? 0xC2 : 2])
        for axis in [point.x, point.y] {
            let value = UInt16((max(0, min(1, axis)) * 65535).rounded())
            data.append(UInt8(truncatingIfNeeded: value))
            data.append(UInt8(value >> 8))
        }
        data.append(Data(count: 32))
        data.append(contentsOf: [2, 0, 0, 0])
        stamp(&data)
        data.append(Data(count: 8))
        return data
    }

    static func keyboardReport(_ usages: [UInt8]) -> Data {
        var data = Data(count: 31)
        data[0] = 1
        for usage in usages where usage < 240 { data[1 + Int(usage / 8)] |= 1 << (usage % 8) }
        stamp(&data)
        data.append(contentsOf: [0, 0])
        return data
    }

    private static func stamp(_ data: inout Data) {
        let now = DispatchTime.now().uptimeNanoseconds
        for shift in stride(from: 0, to: 48, by: 8) { data.append(UInt8(truncatingIfNeeded: now >> shift)) }
    }

    static func keyboardEvent(_ event: NSEvent) -> IOSInput? {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return nil }
        let special: [UInt16: UInt8] = [36: 40, 53: 41, 51: 42, 48: 43, 49: 44, 117: 76,
                                        124: 79, 123: 80, 125: 81, 126: 82]
        if let usage = special[event.keyCode] { return .key(usage, shift: event.modifierFlags.contains(.shift)) }
        guard let text = event.characters, text.count == 1, let character = text.first else { return nil }
        let normal = Array("abcdefghijklmnopqrstuvwxyz1234567890-=[]\\;',./")
        let shifted = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ!@#$%^&*()_+{}|:\"<>?")
        let index = normal.firstIndex(of: character) ?? shifted.firstIndex(of: character)
        guard let index else { return nil }
        let usage: UInt8 = index < 36 ? UInt8(4 + index) : [45,46,47,48,49,51,52,54,55,56][index - 36]
        return .key(usage, shift: shifted.contains(character))
    }
}

@MainActor
final class IOSRemoteSession {
    private var task: Task<Void, Never>?
    private var bridge: IOSBridge?

    func start(device initialDevice: String, endpoint initialEndpoint: IOSDeviceEndpoint? = nil, surface: VideoSurface,
               fallback: @escaping () -> String? = { nil }, onLegacyUSB: (() async -> Void)? = nil,
               onWaiting: @escaping (Bool) -> Void,
               onFailure: @escaping @Sendable (String) -> Void) {
        task = Task {
            do {
                var device = initialDevice
                var endpoint = initialEndpoint
                var allowDownload = false
                var receivedVideo = false
                try await Self.mirror(isLocked: {
                    if endpoint != nil { return nil }
                    return await DeviceControl.isLocked(device)
                }, onWaiting: onWaiting) { ready in
                    while true {
                        try Task.checkCancellation()
                        let connection = IOSBridge()
                        self.bridge = connection
                        defer { connection.stop(); self.bridge = nil }
                        guard let selected = endpoint else {
                            try await connection.run(device: device, surface: surface, ready: ready)
                            return
                        }
                        do {
                            try await connection.runBuiltIn(selected, download: allowDownload, surface: surface) {
                                receivedVideo = true
                                ready()
                            }
                            return
                        } catch is IOSBridge.LegacyDevice {
                            try Task.checkCancellation()
                            guard selected.wired, let onLegacyUSB else {
                                throw TaurossError.message("Control requires iOS 27 or later. Connect by USB to view the screen.")
                            }
                            await onLegacyUSB()
                            return
                        } catch is IOSBridge.DownloadRequired {
                            try Task.checkCancellation()
                            guard !allowDownload else { throw TaurossError.message("Device support is still unavailable.") }
                            let alert = NSAlert()
                            alert.messageText = "Download iOS device support?"
                            alert.informativeText = "Tauross will verify about 17 MB from the doronz88/DeveloperDiskImage mirror on GitHub and request a device-specific signature from Apple."
                            alert.addButton(withTitle: "Download & Continue")
                            alert.addButton(withTitle: "Cancel")
                            guard alert.runModal() == .alertFirstButtonReturn else {
                                throw TaurossError.message("Device support download cancelled.")
                            }
                            allowDownload = true
                        } catch {
                            try Task.checkCancellation()
                            guard Self.canRetrySetup(error, receivedVideo: receivedVideo || surface.metrics().1 > 0),
                                  let coreID = fallback() else { throw error }
                            device = coreID
                            endpoint = nil
                        }
                    }
                }
            } catch {
                if !Task.isCancelled { onFailure(error.localizedDescription) }
            }
        }
    }

    static func canRetrySetup(_ error: Error, receivedVideo: Bool) -> Bool {
        !receivedVideo && !(error is DeviceControl.DeviceLocked) && !(error is CancellationError)
    }

    static func mirror(isLocked: () async -> Bool?, onWaiting: @escaping (Bool) -> Void,
                       pause: () async throws -> Void = { try await Task.sleep(for: .seconds(2)) },
                       stream: (_ ready: @escaping () -> Void) async throws -> Void) async throws {
        var waiting = false
        while true {
            try Task.checkCancellation()
            let locked = await isLocked()
            try Task.checkCancellation()
            if locked != true {
                do {
                    // Keep the dialog visible until the display query succeeds. A
                    // missing lockState response by itself never confirms an unlock.
                    try await stream {
                        if waiting { onWaiting(false); waiting = false }
                    }
                    return
                } catch is DeviceControl.DeviceLocked {
                    // The device can also lock between the preflight and stream startup.
                    try Task.checkCancellation()
                }
            }
            if !waiting { onWaiting(true); waiting = true }
            try await pause()
        }
    }

    func send(_ event: IOSInput) { bridge?.send(event) }

    func stop() {
        task?.cancel()
        bridge?.stop()
    }
}

// A Process and its pipes are single-use. Recreate them after each unlock.
@MainActor
private final class IOSBridge {
    private let process = Process()
    private let lease = Process()
    private let input = Pipe()
    private let sender = DispatchQueue(label: "com.tauross.ios.input", qos: .userInteractive)
    private var heldTouch: Task<Void, Never>?
    private var touchStarted: Date?

    private var lockedDuringStream = false
    private var builtIn = false
    struct LegacyDevice: Error {}
    struct DownloadRequired: Error {}

    func runBuiltIn(_ endpoint: IOSDeviceEndpoint, download: Bool, surface: VideoSurface, ready: @escaping () -> Void) async throws {
        builtIn = true
        let output = Pipe(), errors = Pipe()
        process.executableURL = BuiltInIOS.executable
        process.arguments = ["mirror", endpoint.id, endpoint.transport, download ? "download" : "cached"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        let diagnostics = Task.detached { errors.fileHandleForReading.readDataToEndOfFile() }
        let firstFrame = Task {
            while !Task.isCancelled {
                if surface.metrics().1 > 0 { ready(); return }
                try await Task.sleep(for: .milliseconds(80))
            }
        }
        defer { firstFrame.cancel() }
        try await Task.detached(priority: .userInitiated) {
            try IOSFrameReader.builtInStream(output.fileHandleForReading, to: surface)
        }.value
        let details = await diagnostics.value
        let code = await Task.detached { [process] in
            process.waitUntilExit()
            return process.terminationReason == .exit ? process.terminationStatus : -1
        }.value
        try Task.checkCancellation()
        if code == 10 { throw DeviceControl.DeviceLocked() }
        if code == 11 { throw DownloadRequired() }
        if code == 12 { throw LegacyDevice() }
        let last = String(decoding: details.suffix(1024), as: UTF8.self).split(separator: "\n").last
        throw TaurossError.message(last.map(String.init) ?? "Built-in mirroring ended. Reconnect and try again.")
    }

    func run(device: String, surface: VideoSurface, ready: () -> Void) async throws {
        let display = try await DeviceControl.run(["device", "info", "displays", "--device", device])
        try Task.checkCancellation()
        ready()
        let size = display.displays?.first(where: { $0.primary == true })?.nativeSize ?? []
        // A persistent observation keeps the developer tunnel leased even on static screens.
        lease.executableURL = DeviceControl.executable
        lease.arguments = ["device", "notification", "observe", "--device", device,
                           "--name", "com.tauross.mirror.keepalive", "--session-timeout", "86400", "--timeout", "86405"]
        lease.standardOutput = FileHandle.nullDevice
        lease.standardError = FileHandle.nullDevice
        try lease.run()
        let devices = try await DeviceControl.devices()
        try Task.checkCancellation()
        guard let address = devices.first(where: { $0.identifier == device })?.connectionProperties?.tunnelIPAddress else {
            throw TaurossError.message("Unlock the device, enable Developer Mode and reconnect in Device Hub.")
        }
        let tunnel = try DeviceTunnel.resolve(address)
        let output = Pipe(), errors = Pipe()
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/TaurossIOSBridge")
        process.arguments = [device, tunnel.name, tunnel.host, tunnel.peer] + (size.count == 2 ? size.map(String.init) : ["0", "0"])
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        let monitor = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(4))
                if await DeviceControl.isLocked(device) == true, !Task.isCancelled {
                    lockedDuringStream = true
                    stop()
                    return
                }
            }
        }
        defer { monitor.cancel() }
        let diagnostics = Task.detached { errors.fileHandleForReading.readDataToEndOfFile() }
        do {
            try await Task.detached(priority: .userInitiated) {
                try IOSFrameReader.stream(output.fileHandleForReading, to: surface)
            }.value
        } catch {
            if lockedDuringStream { throw DeviceControl.DeviceLocked() }
            throw error
        }
        let data = await diagnostics.value
        try Task.checkCancellation()
        let lockedExit = await Task.detached { [process] in
            process.waitUntilExit()
            return process.terminationReason == .exit && process.terminationStatus == 10
        }.value
        if lockedDuringStream || lockedExit { throw DeviceControl.DeviceLocked() }
        // A lock can close the transport before the periodic check notices it.
        if await DeviceControl.isLocked(device) == true { throw DeviceControl.DeviceLocked() }
        let detail = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw TaurossError.message(detail.isEmpty ? "CoreDevice stream ended. Check Device Hub or try USB view only." : String(detail.suffix(500)))
    }

    func send(_ event: IOSInput) {
        guard process.isRunning else { return }
        switch event {
        case .hover(let point):
            write(IOSInput.hoverReport(point))
        case let .touch(point, down):
            heldTouch?.cancel()
            if !down, let started = touchStarted, Date().timeIntervalSince(started) < 0.02 {
                // A very short click needs a second contact sample before release.
                write(IOSInput.touchReport(point, down: true), after: 0.012)
                write(IOSInput.touchReport(point, down: false), after: 0.012)
            } else {
                write(IOSInput.touchReport(point, down: down))
            }
            touchStarted = down ? (touchStarted ?? Date()) : nil
            if down {
                // A stationary finger still produces repeated contact samples.
                heldTouch = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                        guard let self, !Task.isCancelled else { return }
                        self.write(IOSInput.touchReport(point, down: true))
                    }
                }
            }
        case .home:
            write(Data([1]))
            write(Data([2]), after: 0.08)
        case let .key(usage, shift):
            write(IOSInput.keyboardReport(shift ? [225, usage] : [usage]))
            write(IOSInput.keyboardReport([]), after: 0.012)
        }
    }

    private func write(_ report: Data, after delay: TimeInterval = 0) {
        let handle = input.fileHandleForWriting
        sender.async {
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            try? handle.write(contentsOf: Data([UInt8(report.count)]) + report)
        }
    }

    func stop() {
        heldTouch?.cancel()
        if builtIn, process.isRunning {
            // EOF lets the helper stop the device's media stream before closing the tunnel.
            try? input.fileHandleForWriting.close()
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { [process] in
                if process.isRunning { process.terminate() }
            }
        } else if process.isRunning { process.terminate() }
        if lease.isRunning { lease.terminate() }
    }
}
