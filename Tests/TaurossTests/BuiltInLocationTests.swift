import XCTest
@testable import Tauross

final class BuiltInLocationTests: XCTestCase {
    private func cable(_ id: String) -> IOSDeviceEndpoint { .init(id: id, transport: "USB") }

    @MainActor
    func testLocationWithoutCaptureOrXcode() async throws {
        let model = AppModel()
        await model.refreshIOS(usb: [], endpoints: ["aaa", "AAA", "", "bbb"].map(cable)) { [] }
        XCTAssertEqual(model.devices.map { $0.locationEndpoint?.id }, ["aaa", "bbb"])
        let device = try XCTUnwrap(model.selectedDevice)
        XCTAssertEqual(device.locationTarget, LocationTarget(coreID: nil, endpoint: cable("aaa")))
        XCTAssertFalse(model.hasSessions)
        await model.refreshIOS(usb: [], endpoints: []) { [] }
        XCTAssertTrue(model.devices.isEmpty)
    }

    func testMergeCaptureAndControlByUDID() throws {
        let json = #"{"identifier":"paired","hardwareProperties":{"reality":"physical","deviceType":"iPad","udid":"usb-1"},"deviceProperties":{"osVersionNumber":"27"},"connectionProperties":{"pairingState":"paired","transportType":"wired"}}"#
        let dev = try JSONDecoder().decode(DeveloperDevice.self, from: Data(json.utf8))
        let capture = MirrorDevice(id: "USB-1", name: "iPad", platform: .ios, connection: "USB", state: "device")
        let rows = DeveloperDevice.combine([dev], usb: [capture])
        let merged = BuiltInIOS.combine(rows, endpoints: ["usb-1", "usb-2"].map(cable), developers: [dev])
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].locationTarget?.coreID, "paired")
        XCTAssertEqual(merged[0].builtInEndpoint, cable("usb-1"))
        XCTAssertEqual(merged[0].fallbackCoreID, "paired")
        XCTAssertTrue(merged[0].offersUSBViewOnly)
        XCTAssertEqual(merged[0].locationTarget?.endpoint?.id, "usb-1")
        XCTAssertEqual(merged[1].locationTarget, LocationTarget(coreID: nil, endpoint: cable("usb-2")))
        XCTAssertNil(BuiltInIOS.combine([capture], endpoints: [cable("unrelated")], developers: [])[0].locationTarget)
    }

    @MainActor
    func testLocationRejectsAnotherMirrorsDevice() {
        let target = LocationTarget(coreID: "phone", endpoint: cable("first"))
        let session = BuiltInLocationSession(target: target, executable: URL(fileURLWithPath: "/nonexistent"))
        session.apply(.coordinate(1, 2), endpoint: cable("other"))
        XCTAssertFalse(session.running)
        XCTAssertFalse(session.busy)
        XCTAssertNil(session.error)
        XCTAssertEqual(session.target, target)
    }

    func testBuiltInRequests() throws {
        let points = [LocationPoint(latitude: -1, longitude: 2), LocationPoint(latitude: 3, longitude: -4)]
        let route = try BuiltInLocation.Request(.route(points, speed: 5), download: false)
        XCTAssertEqual(route.points, points)
        XCTAssertEqual(route.speed, 5)
        XCTAssertFalse(route.download)
        XCTAssertTrue(try BuiltInLocation.Request(.clear, download: false).clear)
        XCTAssertThrowsError(try BuiltInLocation.Request(.route([], speed: 1), download: false))
        XCTAssertThrowsError(try BuiltInLocation.Request(.scenario("Walk"), download: false))
    }

    @MainActor
    func testOnlyRetryLocationBeforeSendingCommand() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = dir.appendingPathComponent("mock")
        let script = #"""
        #!/bin/sh
        read -r first
        if [ "$2" = connected ]; then echo '{"state":"connected","message":"connected"}'; fi
        echo '{"state":"error","message":"connection failed"}'
        """#
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        for id in ["unavailable", "connected", "builtin", "stop"] {
            let endpoint = cable(id)
            let target = LocationTarget(coreID: id == "builtin" ? nil : "core", endpoint: endpoint)
            let session = BuiltInLocationSession(target: target, executable: tool)
            session.apply(id == "stop" ? .clear : .coordinate(1, 2), endpoint: endpoint)
            for _ in 0..<100 where session.busy { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(session.error, "connection failed")
            XCTAssertEqual(session.fallbackCommand, id == "unavailable" ? .coordinate(1, 2) : nil)
        }
    }

    @MainActor
    func testInteractiveHelperAndDownloadConsent() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = dir.appendingPathComponent("mock")
        let script = #"""
        #!/bin/sh
        [ "$1" = run ] && [ "$2" = fake ] && [ "$3" = Network ] || exit 1
        read -r first
        case "$first" in
            *'"download":true'*) echo '{"state":"active","message":"running"}' ;;
            *) echo '{"state":"download","message":"download"}'; exit 0 ;;
        esac
        read -r last
        case "$last" in
            *'"clear":true'*) echo '{"state":"stopped","message":"done"}' ;;
            *) exit 1 ;;
        esac
        """#
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let wifi = IOSDeviceEndpoint(id: "fake", transport: "Network")
        let session = BuiltInLocationSession(target: .init(coreID: nil, endpoint: wifi), executable: tool)
        defer { session.close() }
        func waitUntilIdle() async throws {
            for _ in 0..<150 where session.busy { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(session.busy)
            XCTAssertNil(session.error)
        }
        session.apply(.coordinate(1, 2), endpoint: wifi)
        try await waitUntilIdle()
        XCTAssertTrue(session.needsDownload)
        session.retryWithDownload(endpoint: wifi)
        try await waitUntilIdle()
        XCTAssertTrue(session.running)
        XCTAssertEqual(session.message, "running")
        session.apply(.clear, endpoint: wifi)
        try await waitUntilIdle()
        XCTAssertFalse(session.running)
        XCTAssertEqual(session.message, "done")
    }
}
