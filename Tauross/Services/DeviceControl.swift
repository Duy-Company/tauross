import Foundation
import CoreLocation

// AVFoundation, usbmuxd and CoreDevice can format the same hardware UDID
// differently. Only normalize the separator of a modern 8+16 hex UDID.
enum IOSIdentifier {
    static func canonical(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count == 2, parts[0].count == 8, parts[1].count == 16,
           parts.joined().allSatisfy(\.isHexDigit) { return parts.joined() }
        return value
    }

    static func matches(_ first: String?, _ second: String) -> Bool {
        guard let first, !canonical(first).isEmpty else { return false }
        return canonical(first) == canonical(second)
    }
}

struct DeveloperDevice: Decodable {
    struct Hardware: Decodable {
        let reality, deviceType, productType, udid: String?
    }
    struct Properties: Decodable {
        let name, osVersionNumber, developerModeStatus: String?
    }
    struct Connection: Decodable {
        let pairingState, transportType, tunnelState, tunnelIPAddress: String?
    }
    // Xcode 27 JSON v5 groups properties by category. Its OS version is
    // an object, whereas the older deviceProperties uses a string.
    private struct Inventory: Decodable {
        struct Software: Decodable {
            struct Version: Decodable { let stringValue: String? }
            let osVersionNumber: Version?
        }
        let hardware: Hardware?
        let connection: Connection?
        let software: Software?
        let state: Properties?
    }
    private enum CodingKeys: String, CodingKey {
        case identifier, properties, hardwareProperties, deviceProperties, connectionProperties
    }
    let identifier: String
    let hardwareProperties: Hardware?
    let deviceProperties: Properties?
    let connectionProperties: Connection?

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        identifier = try fields.decode(String.self, forKey: .identifier)
        let inventory = try? fields.decode(Inventory.self, forKey: .properties)
        let legacyHardware = try? fields.decode(Hardware.self, forKey: .hardwareProperties)
        let hardware = inventory?.hardware
        hardwareProperties = Hardware(reality: hardware?.reality ?? legacyHardware?.reality,
                                      deviceType: hardware?.deviceType ?? legacyHardware?.deviceType,
                                      productType: hardware?.productType ?? legacyHardware?.productType,
                                      udid: hardware?.udid ?? legacyHardware?.udid)
        let legacy = try? fields.decode(Properties.self, forKey: .deviceProperties)
        deviceProperties = Properties(
            name: inventory?.state?.name ?? legacy?.name,
            osVersionNumber: inventory?.software?.osVersionNumber?.stringValue ?? legacy?.osVersionNumber,
            developerModeStatus: inventory?.state?.developerModeStatus ?? legacy?.developerModeStatus
        )
        let connection = try? fields.decode(Connection.self, forKey: .connectionProperties)
        connectionProperties = Connection(
            pairingState: inventory?.connection?.pairingState ?? connection?.pairingState,
            transportType: inventory?.connection?.transportType ?? connection?.transportType,
            tunnelState: inventory?.connection?.tunnelState ?? connection?.tunnelState,
            tunnelIPAddress: inventory?.connection?.tunnelIPAddress ?? connection?.tunnelIPAddress
        )
    }

    var isPairedPhoneOrTablet: Bool {
        guard let hardware = hardwareProperties, hardware.reality == "physical",
              connectionProperties?.pairingState == "paired" else { return false }
        let type = hardware.deviceType ?? hardware.productType ?? ""
        return type.hasPrefix("iPhone") || type.hasPrefix("iPad")
    }

    // Pairing determines visibility. A wireless phone can be listed long before
    // opening a developer tunnel, and older phones can only mirror over USB.
    var mirror: MirrorDevice? {
        guard isPairedPhoneOrTablet, let connection = connectionProperties else { return nil }
        let major = deviceProperties?.osVersionNumber?.split(separator: ".").first.flatMap { Int($0) }
        let source: String
        switch connection.transportType {
        case "wired": source = "USB"
        case "localNetwork", "network", "wifi", "wireless": source = "Wi-Fi"
        default: source = "Paired"
        }

        // The USB connection can appear before Camera access exposes its muxed screen.
        // Let Mirror request access and resolve this exact device when the user clicks.
        if let major, major < 27, connection.transportType == "wired",
           connection.tunnelState != "unavailable", let udid = hardwareProperties?.udid, !udid.isEmpty {
            return MirrorDevice(id: udid, name: deviceProperties?.name ?? "iOS device", platform: .ios,
                                connection: "USB · View only", state: "device", coreDeviceID: identifier)
        }

        let state: String
        if connection.tunnelState == "unavailable" {
            state = "Offline"
        } else if let major, major < 27 {
            state = "Use USB to mirror iOS \(major)"
        } else if major == nil {
            state = "Check iOS version in Device Hub"
        } else if deviceProperties?.developerModeStatus == "disabled" {
            state = "Enable Developer Mode"
        } else {
            // devicectl opens the tunnel on demand using the CoreDevice UUID.
            state = "device"
        }
        return MirrorDevice(id: "coredevice:" + identifier,
                            name: deviceProperties?.name ?? hardwareProperties?.deviceType ?? "iOS device",
                            platform: .ios, connection: source + " · " + (state == "device" ? "Control" : state),
                            state: state, coreDeviceID: identifier, usesCoreDevice: true)
    }

    static func combine(_ developers: [Self], usb: [MirrorDevice]) -> [MirrorDevice] {
        // Keep a separate, explicitly view-only USB choice if the private stream is unavailable.
        let legacy = usb.map { source in
            let matched = developers.first {
                $0.isPairedPhoneOrTablet && IOSIdentifier.matches($0.hardwareProperties?.udid, source.id)
            }
            return MirrorDevice(id: source.id, name: source.name, platform: .ios,
                                connection: "USB · View only", state: source.state,
                                usbScreenID: source.usbScreenID, coreDeviceID: matched?.identifier)
        }
        let paired = developers.compactMap(\.mirror).filter { row in
            // An older wired phone already has its single usable AVFoundation row.
            (row.usesCoreDevice && row.isReady) || !legacy.contains { $0.coreDeviceID == row.coreDeviceID }
        }
        return paired.filter(\.isReady) + legacy + paired.filter { !$0.isReady }
    }
}

struct LocationPoint: Equatable, Encodable {
    let latitude, longitude: Double
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    var label: String { String(format: "%.5f, %.5f", latitude, longitude) }
}

struct LocationScenario: Decodable, Identifiable, Equatable {
    let name: String
    let localizedName: String?
    var id: String { name }
    var title: String { localizedName ?? name }
}

enum LocationCommand: Equatable {
    case list, clear, scenario(String), coordinate(Double, Double), route([LocationPoint], speed: Double)

    struct Route: Encodable {
        let mode = "interval"
        let interval = 1
        let speed: Double
        let waypoints: [LocationPoint]
    }

    // devicectl treats a space-joined argument as one waypoint. A route file
    // also handles negative latitudes without ambiguity with CLI options.
    func run(device: String) async throws -> DeviceControl.Response.Result {
        var temporary: URL?
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        let args = try arguments(device: device) { route in
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("tauross-\(UUID()).json")
            try JSONEncoder().encode(route).write(to: file, options: .withoutOverwriting)
            temporary = file
            return file.path
        }
        return try await DeviceControl.run(args)
    }

    func arguments(device: String, writeRoute: (Route) throws -> String) rethrows -> [String] {
        let base = ["device", "simulate", "location"]
        let target = ["--device", device]
        switch self {
        case .list: return base + ["list"] + target
        case .clear: return base + ["clear"] + target
        case .scenario(let name): return base + ["scenario"] + target + [name]
        case .coordinate(let latitude, let longitude):
            return base + ["coordinate"] + target + ["--latitude=\(latitude)", "--longitude=\(longitude)"]
        case .route(let points, let speed):
            let path = try writeRoute(Route(speed: speed, waypoints: points))
            return base + ["route"] + target + ["--route-file", path]
        }
    }
}

enum DeviceControl {
    struct DeviceLocked: LocalizedError {
        var errorDescription: String? { "Unlock the device to continue." }
    }

    struct Response: Decodable {
        struct Result: Decodable {
            struct Display: Decodable {
                let primary: Bool?
                let nativeSize: [Int]?
            }
            let devices: [DeveloperDevice]?
            let availableScenarios: [LocationScenario]?
            let displays: [Display]?
            let passcodeRequired: Bool?
        }
        struct Failure: Decodable {
            struct Description: Decodable { let string: String? }
            struct Details: Decodable { let NSLocalizedDescription: Description? }
            let userInfo: Details?
            let domain: String?
            let code: Int?

            var requiresUnlock: Bool {
                (domain == "com.apple.dt.CoreDeviceError" && code == 10003) ||
                (domain == "com.apple.dt.RemotePairingError" && code == 1016)
            }
        }
        let result: Result?
        let error: Failure?
    }

    // The CoreDevice tool installed by Xcode. Avoid triggering a command-line tools
    // installation prompt on Macs that only use Android or USB capture.
    static let executable = URL(fileURLWithPath: "/Library/Developer/PrivateFrameworks/CoreDevice.framework/Resources/bin/devicectl")
    static var installed: Bool { FileManager.default.isExecutableFile(atPath: executable.path) }

    static func decode(_ data: Data) throws -> Response.Result {
        let response = try JSONDecoder().decode(Response.self, from: data)
        if response.error?.requiresUnlock == true { throw DeviceLocked() }
        guard let result = response.result, response.error == nil else {
            throw TaurossError.message(response.error?.userInfo?.NSLocalizedDescription?.string ??
                "CoreDevice failed. Unlock the device and check pairing in Device Hub.")
        }
        return result
    }

    static func run(_ arguments: [String], timeout: Int = 12, useSelectedXcode: Bool = false) async throws -> Response.Result {
        guard installed else { throw TaurossError.message("Install Xcode 27.2 and pair the device in Device Hub.") }
        return try await Task.detached {
            let process = Process(), pipe = Pipe()
            // Use the selected Xcode for discovery, including its DEVELOPER_DIR setup.
            process.executableURL = useSelectedXcode ? URL(fileURLWithPath: "/usr/bin/xcrun") : executable
            let prefix = useSelectedXcode ? ["devicectl"] : []
            process.arguments = prefix + arguments + ["--timeout", String(timeout), "--quiet", "--json-output", "-"]
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeout + 2), execute: deadline)
            defer { deadline.cancel() }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard !data.isEmpty else {
                throw TaurossError.message("No response from devicectl. Check Xcode 27.2, Developer Mode and pairing.")
            }
            let result = try decode(data)
            guard process.terminationStatus == 0 else { throw TaurossError.message("devicectl failed.") }
            return result
        }.value
    }

    static func isLocked(_ device: String) async -> Bool? {
        do {
            return try await run(["device", "info", "lockState", "--device", device], timeout: 5).passcodeRequired
        } catch is DeviceLocked {
            return true
        } catch {
            // Some devices only report a lock when a service is opened.
            return nil
        }
    }

    static func devices() async throws -> [DeveloperDevice] {
        guard let devices = try await run(["list", "devices"], timeout: 10, useSelectedXcode: true).devices else {
            throw TaurossError.message("Unexpected device list from Xcode.")
        }
        return devices
    }
}
