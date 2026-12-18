import Foundation

enum IOSProvider: String, CaseIterable {
    case automatic = "Automatic", builtIn = "Built-in", xcode = "Xcode"

    static let preference = "ios.connectionProvider"
    static var current: Self {
        UserDefaults.standard.string(forKey: preference).flatMap(Self.init(rawValue:)) ?? .automatic
    }
}

struct IOSDeviceEndpoint: Codable, Equatable {
    let id: String
    let transport: String
    var wired: Bool { transport == "USB" }
    var label: String { wired ? "USB" : "Wi-Fi" }
    var rowID: String { "builtin:" + transport + ":" + IOSIdentifier.canonical(id) }
}

/// usbmuxd supplies the transports. Only a user-initiated command opens a device service.
enum BuiltInIOS {
    static var executable: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/TaurossLocation") }

    static func inventory() async throws -> [IOSDeviceEndpoint] {
        let data = try await run(["inventory"], timeout: 3)
        return try JSONDecoder().decode([IOSDeviceEndpoint].self, from: data)
    }

    static func enableWiFi(_ id: String) async throws {
        _ = try await run(["wifi", id], timeout: 50)
    }

    private static func run(_ args: [String], timeout: Double) async throws -> Data {
        try await Task.detached {
            let process = Process(), output = Pipe()
            process.executableURL = executable
            process.arguments = args
            process.standardOutput = output
            process.standardError = args.first == "wifi" ? output : FileHandle.nullDevice
            try process.run()
            let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
            defer { deadline.cancel() }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let message = String(decoding: data.suffix(300), as: UTF8.self)
                throw TaurossError.message(message.isEmpty ? "Check the cable, unlock the device and try again." : message)
            }
            return data
        }.value
    }

    // AVFoundation sometimes identifies a muxed USB screen by a UUID local to
    // macOS. Keep it for capture and use the hardware UDID for device services.
    static func bindScreens(_ screens: [MirrorDevice], endpoints: [IOSDeviceEndpoint],
                            developers: [DeveloperDevice], previous: [MirrorDevice]) -> [MirrorDevice] {
        let wired = developers.filter { $0.isPairedPhoneOrTablet && $0.connectionProperties?.transportType == "wired" }
        var hardware = [String: String]()
        for id in wired.compactMap({ $0.hardwareProperties?.udid }) + endpoints.filter(\.wired).map(\.id) where !id.isEmpty {
            hardware[IOSIdentifier.canonical(id)] = id
        }
        // An exact hardware match takes priority over any prior UUID mapping.
        for screen in screens { hardware.removeValue(forKey: IOSIdentifier.canonical(screen.id)) }
        var result = screens
        var unresolved = [Int]()
        for (index, screen) in screens.enumerated() {
            guard UUID(uuidString: screen.id) != nil else { continue }
            let exact = wired.first { IOSIdentifier.matches($0.identifier, screen.id) }?.hardwareProperties?.udid
            let prior = previous.first { $0.platform == .ios && $0.usbScreenID == screen.id }?.id
            if let match = exact ?? prior, let id = hardware.removeValue(forKey: IOSIdentifier.canonical(match)) {
                result[index].usbScreenID = screen.id
                result[index].id = id
            } else if prior == nil {
                unresolved.append(index)
            }
        }
        // Never choose by name alone, nor associate an opaque source with a
        // wireless device. Ambiguous USB sources stay view-only.
        if unresolved.count == 1, hardware.count == 1, let index = unresolved.first, let id = hardware.values.first {
            let name = wired.first { IOSIdentifier.matches($0.hardwareProperties?.udid, id) }?.deviceProperties?.name
            if name == nil || name == screens[index].name {
                result[index].usbScreenID = screens[index].id
                result[index].id = id
            }
        }
        return result
    }

    static func combine(_ rows: [MirrorDevice], endpoints: [IOSDeviceEndpoint], developers: [DeveloperDevice],
                        provider: IOSProvider = .automatic, active: Set<String> = []) -> [MirrorDevice] {
        guard provider != .xcode else { return rows }
        var result = rows
        var seen = Set<String>()
        var replaced = Set<String>()
        for endpoint in endpoints where !endpoint.id.isEmpty && (endpoint.wired || endpoint.transport == "Network") {
            guard seen.insert(endpoint.rowID).inserted else { continue }
            let record = developers.first { IOSIdentifier.matches($0.hardwareProperties?.udid, endpoint.id) }
            let core = record?.mirror
            let version = record?.deviceProperties?.osVersionNumber?.split(separator: ".")
            let major = version?.first.flatMap { Int($0) }
            let minor = version?.dropFirst().first.flatMap { Int($0) } ?? 0
            let supportsLocation = major.map { $0 > 17 || ($0 == 17 && minor >= 4) } ?? true
            let matches = rows.indices.filter { index in
                let row = rows[index]
                return row.platform == .ios && (IOSIdentifier.matches(row.id, endpoint.id) ||
                    (row.coreDeviceID != nil && row.coreDeviceID == core?.coreDeviceID))
            }
            for index in matches where supportsLocation && (result[index].locationEndpoint == nil || endpoint.wired) {
                result[index].locationEndpoint = endpoint
            }
            let name = core?.name ?? matches.first.map { rows[$0].name } ?? "iOS device · " + endpoint.id.suffix(6)
            if let major, major < 27 {
                if endpoint.wired {
                    // usbmuxd can already see the cable while CoreDevice still reports Wi-Fi.
                    let view = MirrorDevice(id: endpoint.id, name: name, platform: .ios,
                                            connection: "USB · View only", state: "device",
                                            coreDeviceID: core?.coreDeviceID, locationEndpoint: supportsLocation ? endpoint : nil)
                    if let index = matches.first {
                        if rows[index].usesIOSControl { result[index] = view }
                    } else {
                        result.append(view)
                    }
                }
                continue
            }

            // A provider is a way to open a transport, not a separate device.
            if let core, core.connection.hasPrefix(endpoint.label + " ·") || core.connection.hasPrefix("Paired ·") {
                if active.contains(core.id) { continue }
                replaced.insert(core.id)
            }
            let capture = endpoint.wired ? matches.first { !rows[$0].usesIOSControl } : nil
            let label = major == nil ? "Built-in · iOS 27+ to control" : "Built-in control"
            let fallback = provider == .automatic && core?.isReady == true ? core?.coreDeviceID : nil
            let id = capture.map { rows[$0].id } ?? (endpoint.wired ? endpoint.id : endpoint.rowID)
            let item = MirrorDevice(id: active.contains(endpoint.rowID) ? endpoint.rowID : id,
                                    name: name, platform: .ios, connection: endpoint.label + " · " + label,
                                    state: "device", usbScreenID: capture.flatMap { rows[$0].usbScreenID },
                                    coreDeviceID: core?.coreDeviceID, locationEndpoint: endpoint,
                                    builtInEndpoint: endpoint, fallbackCoreID: fallback, offersUSBViewOnly: endpoint.wired)
            if let capture, item.id == rows[capture].id {
                result[capture] = item
            } else {
                result.append(item)
            }
        }
        return result.filter { !replaced.contains($0.id) }
    }
}
