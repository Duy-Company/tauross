import XCTest
import AppKit
import CoreImage
@testable import Tauross

final class IOSDeviceTests: XCTestCase {
    private func fixture(version: String = "27.2.1", reality: String = "physical", transport: String = "localNetwork",
                         pairing: String = "paired", tunnel: String = "disconnected", mode: String = "enabled") throws -> DeveloperDevice {
        let json = """
        {"result":{"devices":[{"identifier":"core-id",
        "hardwareProperties":{"reality":"\(reality)","deviceType":"iPhone","udid":"usb-id"},
        "deviceProperties":{"name":"Phone","osVersionNumber":"\(version)","developerModeStatus":"\(mode)"},
        "connectionProperties":{"transportType":"\(transport)","tunnelState":"\(tunnel)","pairingState":"\(pairing)"}}]}}
        """
        return try XCTUnwrap(DeviceControl.decode(Data(json.utf8)).devices?.first)
    }

    func testPairedIOS27OnlyAndSeparateUSBFallback() throws {
        let phone = try fixture()
        let usb = MirrorDevice(id: "USB-ID", name: "Phone", platform: .ios, connection: "USB", state: "device")
        let devices = DeveloperDevice.combine([phone], usb: [usb])
        XCTAssertEqual(devices.map(\.usesCoreDevice), [true, false])
        XCTAssertEqual(devices.map(\.coreDeviceID), ["core-id", "core-id"])
        XCTAssertEqual(devices.map(\.id), ["coredevice:core-id", "USB-ID"])
        XCTAssertTrue(devices[0].connection.contains("Wi-Fi"))
        XCTAssertEqual(DeveloperDevice.combine([try fixture(version: "26.7")], usb: [usb]).map(\.id), ["USB-ID"])
        XCTAssertEqual(try fixture(version: "unknown").mirror?.isReady, false)
        XCTAssertNil(try fixture(reality: "simulated").mirror)
        XCTAssertNil(try fixture(pairing: "unpaired").mirror)
        XCTAssertEqual(try fixture(tunnel: "unavailable").mirror?.stateLabel, "Offline")
        XCTAssertEqual(try fixture(mode: "disabled").mirror?.isReady, false)
        XCTAssertEqual(try fixture(version: "28.0", transport: "wired").mirror?.isReady, true)
        let other = MirrorDevice(id: "different", name: "Phone", platform: .ios, connection: "USB", state: "device")
        XCTAssertNil(DeveloperDevice.combine([phone], usb: [other]).last?.coreDeviceID)
    }

    func testXcode27NetworkInventoryWithoutDeprecatedFields() throws {
        let json = """
        {"result":{"devices":[
            {"identifier":"phone","properties":{
                "hardware":{"deviceType":"iPhone","reality":"physical","udid":"usb"},
                "connection":{"transportType":"localNetwork","pairingState":"paired"},
                "software":{"osVersionNumber":{"components":[27,2,0,0,0],"stringValue":"27.2"}},
                "state":{"name":"Wi-Fi phone"}}},
            {"identifier":"sim","properties":{
                "hardware":{"deviceType":"iPhone","reality":"simulated"},
                "connection":{"transportType":"sameMachine","pairingState":"paired"}}}
        ]}}
        """
        let records = try XCTUnwrap(DeviceControl.decode(Data(json.utf8)).devices)
        let devices = DeveloperDevice.combine(records, usb: [])
        XCTAssertEqual(devices.map(\.name), ["Wi-Fi phone"])
        XCTAssertEqual(devices.first?.connection, "Wi-Fi · Control")
        XCTAssertEqual(devices.first?.coreDeviceID, "phone")
        XCTAssertEqual(devices.first?.isReady, true)
    }

    @MainActor
    func testWirelessDiscoveryWithoutUSBBeforeTunnelAndAcrossRefreshes() async throws {
        let model = AppModel()
        let phone = try fixture()
        await model.refreshIOS(usb: []) { [phone] }
        let initial = try XCTUnwrap(model.selectedDevice)
        XCTAssertEqual(initial.connection, "Wi-Fi · Control")
        XCTAssertTrue(initial.isReady)
        XCTAssertEqual(initial.coreDeviceID, phone.identifier)
        await model.refreshIOS(usb: []) { throw TaurossError.message("Xcode timed out") }
        XCTAssertEqual(model.iosDiscoveryIssue, "Xcode timed out")
        XCTAssertEqual(model.devices, [initial])
        await model.refreshIOS(usb: []) { [try self.fixture(tunnel: "connected")] }
        XCTAssertNil(model.iosDiscoveryIssue)
        XCTAssertEqual(model.selectedID, initial.id)
        await model.refreshIOS(usb: []) { [] }
        XCTAssertTrue(model.devices.isEmpty)
    }

    @MainActor
    func testUnpluggingUSBKeepsSameCoreDeviceAndSelection() async throws {
        let model = AppModel()
        let usb = MirrorDevice(id: "usb-id", name: "Phone", platform: .ios, connection: "USB", state: "device")
        let wired = try fixture(transport: "wired")
        await model.refreshIOS(usb: [usb]) { [wired] }
        model.select(try XCTUnwrap(model.devices.first(where: \.usesCoreDevice)))
        let id = model.selectedID
        await model.refreshIOS(usb: []) { [try self.fixture(transport: "network")] }
        XCTAssertEqual(model.devices.count, 1)
        XCTAssertEqual(model.selectedID, id)
        XCTAssertEqual(model.selectedDevice?.connection, "Wi-Fi · Control")
    }

    func testPairedDeviceWithoutTransportAndOlderNetworkDevicesStayVisible() throws {
        let data = Data(#"{"result":{"devices":[{"identifier":"pad","hardwareProperties":{"reality":"physical","productType":"iPad16,2"},"deviceProperties":{"osVersionNumber":"27.2","name":"Tablet"},"connectionProperties":{"pairingState":"paired","tunnelState":"disconnected"}}]}}"#.utf8)
        let tablet = try XCTUnwrap(DeviceControl.decode(data).devices?.first)
        let devices = DeveloperDevice.combine([try fixture(version: "17.6.1"), tablet], usb: [])
        XCTAssertEqual(devices.map(\.coreDeviceID), ["pad", "core-id"])
        XCTAssertEqual(devices[0].connection, "Paired · Control")
        XCTAssertTrue(devices[0].isReady)
        XCTAssertFalse(devices[1].isReady)
        XCTAssertTrue(devices[1].connection.contains("Wi-Fi"))
        XCTAssertTrue(devices[1].stateLabel.contains("USB"))
    }

    @MainActor
    func testRemoteDoesNotAskForCameraAndNeverEnablesScrcpy() async throws {
        let phone = try XCTUnwrap(fixture().mirror)
        let model = AppModel(sessionFactory: { owner, device, options in
            MirrorSession(owner: owner, device: device, options: options, windowFactory: { _ in StubWindow() },
                          captureStarter: { _, _ in })
        }, requestIOSAccess: { XCTFail("CoreDevice does not require Camera"); return false })
        defer { model.stopAll() }
        model.updateDevices([phone])
        await model.connect()
        let session = try XCTUnwrap(model.sessions[phone.id])
        XCTAssertFalse(session.canControlIOS)
        try publishTestFrame(to: session.surface)
        session.updateMetrics()
        XCTAssertTrue(session.canControlIOS)
        XCTAssertFalse(session.canControl)
        session.setWaitingForUnlock(true)
        session.updateMetrics()
        XCTAssertTrue(session.isWaitingForUnlock)
        XCTAssertFalse(session.canControlIOS)
        XCTAssertNil(session.surface.snapshot(after: -1))
        model.updateDevices([try XCTUnwrap(fixture(tunnel: "unavailable").mirror)])
        XCTAssertTrue(model.sessions[phone.id] === session)
        session.setWaitingForUnlock(false)
        session.updateMetrics()
        XCTAssertTrue(session.isConnecting)
        try publishTestFrame(to: session.surface)
        session.updateMetrics()
        XCTAssertTrue(session.canControlIOS)
        session.setWaitingForUnlock(true)
        session.close()
        XCTAssertNil(model.sessions[phone.id])
        XCTAssertFalse(session.isWaitingForUnlock)
        XCTAssertFalse(session.canControlIOS)
    }

    @MainActor
    func testOpaqueMacScreenAndWiredIOS17ProduceOneMirrorWithLocation() async throws {
        let phone = try fixture(version: "17.6", transport: "wired")
        let cable = IOSDeviceEndpoint(id: "usb-id", transport: "USB")
        let screen = MirrorDevice(id: UUID().uuidString, name: "Phone", platform: .ios, connection: "USB", state: "device")
        let model = AppModel(sessionFactory: { owner, device, options in
            MirrorSession(owner: owner, device: device, options: options, windowFactory: { _ in StubWindow() },
                          captureStarter: { _, _ in })
        }, requestIOSAccess: { true })
        defer { model.stopAll() }
        await model.refreshIOS(usb: [screen], endpoints: [cable]) { [phone] }
        XCTAssertEqual(model.devices.count, 1)
        let row = try XCTUnwrap(model.selectedDevice)
        XCTAssertEqual(row.connection, "USB · View only")
        XCTAssertEqual(row.usbScreenID, screen.id)
        await model.connect()
        let session = try XCTUnwrap(model.sessions[row.id])
        XCTAssertNil(session.mirrorLocation)
        try publishTestFrame(to: session.surface)
        session.updateMetrics()
        XCTAssertEqual(session.mirrorLocation, LocationTarget(coreID: phone.identifier, endpoint: cable))
        let other = MirrorDevice(id: "other", name: "Phone", platform: .ios, connection: "USB", state: "device",
                                 coreDeviceID: "other-core", locationEndpoint: .init(id: "other", transport: "USB"))
        model.updateDevices([row, other])
        model.select(other)
        await model.connect()
        let second = try XCTUnwrap(model.sessions[other.id])
        try publishTestFrame(to: second.surface)
        second.updateMetrics()
        XCTAssertEqual(second.mirrorLocation, other.locationTarget)
        XCTAssertEqual(session.mirrorLocation?.endpoint, cable)
        session.close()
        XCTAssertNil(session.mirrorLocation)
        XCTAssertEqual(second.mirrorLocation, other.locationTarget)
    }

    func testOpaqueUSBSourceIgnoresWirelessPeersAndAmbiguousIDs() throws {
        let screen = MirrorDevice(id: UUID().uuidString, name: "Phone", platform: .ios, connection: "USB", state: "device")
        let wifi = IOSDeviceEndpoint(id: "peer", transport: "Network")
        let cable = IOSDeviceEndpoint(id: "usb-id", transport: "USB")
        let other = IOSDeviceEndpoint(id: "second", transport: "USB")
        let known = BuiltInIOS.bindScreens([screen], endpoints: [wifi, cable], developers: [], previous: [])
        XCTAssertEqual(known.first?.id, cable.id)
        XCTAssertEqual(known.first?.usbScreenID, screen.id)
        XCTAssertEqual(BuiltInIOS.bindScreens([screen], endpoints: [wifi], developers: [], previous: []), [screen])
        XCTAssertEqual(BuiltInIOS.bindScreens([screen], endpoints: [cable, other], developers: [], previous: []), [screen])
        XCTAssertEqual(BuiltInIOS.bindScreens([screen], endpoints: [other, cable], developers: [], previous: known), known)
        XCTAssertEqual(BuiltInIOS.bindScreens([screen], endpoints: [other], developers: [], previous: known), [screen])
        let core = try fixture(version: "17.4", transport: "wired")
        let xcode = BuiltInIOS.bindScreens([screen], endpoints: [], developers: [core], previous: [])
        XCTAssertEqual(xcode.first?.id, cable.id)
        XCTAssertEqual(DeveloperDevice.combine([core], usb: xcode).count, 1)
    }

    @MainActor
    func testTwoUnidentifiedScreensDoNotDuplicateOrGuessLocation() async throws {
        let phone = try fixture(version: "17.6", transport: "wired")
        let json = #"{"identifier":"other","hardwareProperties":{"reality":"physical","deviceType":"iPhone","udid":"other-usb"},"deviceProperties":{"name":"Phone","osVersionNumber":"17.5"},"connectionProperties":{"pairingState":"paired","transportType":"wired"}}"#
        let other = try JSONDecoder().decode(DeveloperDevice.self, from: Data(json.utf8))
        let screens = (0..<2).map { _ in
            MirrorDevice(id: UUID().uuidString, name: "Phone", platform: .ios, connection: "USB", state: "device")
        }
        let cables = ["usb-id", "other-usb"].map { IOSDeviceEndpoint(id: $0, transport: "USB") }
        let model = AppModel()
        await model.refreshIOS(usb: screens, endpoints: cables) { [phone, other] }
        XCTAssertEqual(model.devices.map(\.id), screens.map(\.id))
        XCTAssertTrue(model.devices.allSatisfy { $0.isReady && $0.locationTarget == nil })
    }

    @MainActor
    func testWiredIOS17BeforeCameraAccessAndDelayedScreen() async throws {
        let phone = try fixture(version: "17.6.1", transport: "wired")
        let cable = IOSDeviceEndpoint(id: "usb-id", transport: "USB")
        var cameraRequests = 0
        let model = AppModel(sessionFactory: { owner, device, options in
            MirrorSession(owner: owner, device: device, options: options, windowFactory: { _ in StubWindow() },
                          captureStarter: { _, _ in })
        }, requestIOSAccess: { cameraRequests += 1; return true })
        defer { model.stopAll() }
        await model.refreshIOS(usb: [], endpoints: [cable]) { [phone] }
        let row = try XCTUnwrap(model.selectedDevice)
        XCTAssertEqual(row.connection, "USB · View only")
        XCTAssertTrue(row.isReady)
        XCTAssertFalse(row.usesIOSControl)
        XCTAssertEqual(row.locationTarget, LocationTarget(coreID: "core-id", endpoint: cable))
        await model.connect()
        let session = try XCTUnwrap(model.sessions[row.id])
        XCTAssertEqual(cameraRequests, 1)
        let screen = MirrorDevice(id: "USB-ID", name: "Phone", platform: .ios, connection: "USB", state: "device")
        await model.refreshIOS(usb: [screen], endpoints: [cable]) { [phone] }
        XCTAssertEqual(model.devices.count, 1)
        XCTAssertEqual(model.selectedID, row.id)
        XCTAssertTrue(model.sessions[row.id] === session)
        try publishTestFrame(to: session.surface)
        session.updateMetrics()
        XCTAssertTrue(session.isStreaming)
        XCTAssertFalse(session.canControlIOS)
    }

    func testUSBOnlyWhenWiredAndNoCameraInventory() throws {
        let cable = IOSDeviceEndpoint(id: "usb-id", transport: "USB")
        let network = IOSDeviceEndpoint(id: "usb-id", transport: "Network")
        let phone = try fixture(version: "17.4", transport: "localNetwork")
        let rows = DeveloperDevice.combine([phone], usb: [])
        let wired = BuiltInIOS.combine(rows, endpoints: [network, cable], developers: [phone])
        XCTAssertEqual(wired.count, 1)
        XCTAssertTrue(wired[0].isReady)
        XCTAssertFalse(wired[0].usesIOSControl)
        XCTAssertEqual(wired[0].locationEndpoint, cable)
        let wifi = BuiltInIOS.combine(rows, endpoints: [network], developers: [phone])
        XCTAssertFalse(wifi[0].isReady)
        let standalone = BuiltInIOS.combine([], endpoints: [cable], developers: [])
        XCTAssertTrue(standalone[0].offersUSBViewOnly)
        XCTAssertEqual(standalone[0].id, cable.id)
        let xcode = DeveloperDevice.combine([try fixture(version: "17.4", transport: "wired")], usb: [])
        XCTAssertTrue(xcode[0].isReady)
        XCTAssertFalse(xcode[0].usesIOSControl)
    }

    @MainActor
    func testLocationArrivesAfterIOS17USBMirrorStarts() async throws {
        let usb = MirrorDevice(id: "USB-ID", name: "Phone", platform: .ios, connection: "USB", state: "device")
        let model = AppModel(sessionFactory: { owner, device, options in
            MirrorSession(owner: owner, device: device, options: options, windowFactory: { _ in StubWindow() },
                          captureStarter: { _, _ in })
        }, requestIOSAccess: { true })
        defer { model.stopAll() }
        await model.refreshIOS(usb: [usb]) { [] }
        await model.connect()
        let session = try XCTUnwrap(model.sessions[usb.id])
        try publishTestFrame(to: session.surface)
        session.updateMetrics()
        XCTAssertNil(session.device.locationTarget)
        await model.refreshIOS(usb: [usb]) { [try self.fixture(version: "17.2", transport: "wired")] }
        XCTAssertEqual(session.device.locationTarget, LocationTarget(coreID: "core-id", endpoint: nil))
        let cable = IOSDeviceEndpoint(id: "usb-id", transport: "USB")
        await model.refreshIOS(usb: [usb], endpoints: [cable]) { [] }
        XCTAssertEqual(session.device.locationTarget, LocationTarget(coreID: nil, endpoint: cable))
        XCTAssertTrue(model.sessions[usb.id] === session)
        XCTAssertTrue(session.isStreaming)
        XCTAssertFalse(session.canControlIOS)
    }

    func testModernAndLegacyIDsDoNotMatchByName() throws {
        let json = """
        {"identifier":"core-id","properties":{"hardware":{"reality":"physical","deviceType":"iPhone"}},
         "hardwareProperties":{"udid":"00008110-00123456ABCDEF01"},"deviceProperties":{"name":"Phone","osVersionNumber":"17.6"},
         "connectionProperties":{"pairingState":"paired","transportType":"wired"}}
        """
        let phone = try JSONDecoder().decode(DeveloperDevice.self, from: Data(json.utf8))
        let usb = ["0000811000123456abcdef01", "unrelated"].map {
            MirrorDevice(id: $0, name: "Phone", platform: .ios, connection: "USB", state: "device")
        }
        let rows = DeveloperDevice.combine([phone], usb: usb)
        XCTAssertEqual(rows.map(\.coreDeviceID), ["core-id", nil])
        XCTAssertFalse(IOSIdentifier.matches("usb-id", "usbid"))
        let merged = BuiltInIOS.combine(rows, endpoints: [.init(id: "00008110-00123456ABCDEF01", transport: "USB")],
                                        developers: [phone])
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged.compactMap(\.locationTarget).count, 1)
        XCTAssertNil(merged[1].locationTarget)
    }

    @MainActor
    func testAutomaticUsesBuiltInAndKeepsUSBViewing() async throws {
        let phone = try fixture(transport: "wired")
        let usb = MirrorDevice(id: "USB-ID", name: "Phone", platform: .ios, connection: "USB", state: "device")
        let cable = IOSDeviceEndpoint(id: "usb-id", transport: "USB")
        var requests = 0
        let model = AppModel(sessionFactory: { owner, device, options in
            MirrorSession(owner: owner, device: device, options: options, windowFactory: { _ in StubWindow() },
                          captureStarter: { _, _ in })
        }, requestIOSAccess: { requests += 1; return true })
        defer { model.stopAll() }
        await model.refreshIOS(usb: [usb], endpoints: [cable]) { [phone] }
        XCTAssertEqual(model.devices.count, 1)
        XCTAssertEqual(model.selectedDevice?.builtInEndpoint, cable)
        XCTAssertEqual(model.selectedDevice?.fallbackCoreID, phone.identifier)
        await model.connect()
        let session = try XCTUnwrap(model.sessions[usb.id])
        XCTAssertTrue(session.device.usesIOSControl)
        XCTAssertEqual(requests, 0)
        let prepared = await session.prepareUSBViewing()
        XCTAssertTrue(prepared)
        XCTAssertFalse(session.device.usesIOSControl)
        XCTAssertEqual(session.device.locationEndpoint, cable)
        XCTAssertEqual(requests, 1)
        model.stopAll()
        await model.connect(viewOnly: true)
        XCTAssertFalse(try XCTUnwrap(model.sessions[usb.id]).device.usesIOSControl)
        XCTAssertEqual(requests, 2)
    }

    @MainActor
    func testProviderIsolationAndMirrorRetryRules() async throws {
        let wifi = IOSDeviceEndpoint(id: "USB-ID", transport: "Network")
        let phone = try fixture()
        let model = AppModel()
        await model.refreshIOS(usb: [], endpoints: [wifi], provider: .builtIn) { XCTFail("Called Xcode"); return [] }
        XCTAssertEqual(model.selectedDevice?.builtInEndpoint, wifi)
        XCTAssertNil(model.selectedDevice?.coreDeviceID)
        await model.refreshIOS(usb: [], endpoints: [wifi], provider: .xcode) { [phone] }
        XCTAssertEqual(model.devices.count, 1)
        XCTAssertTrue(try XCTUnwrap(model.selectedDevice).usesCoreDevice)
        XCTAssertNil(model.selectedDevice?.locationEndpoint)
        XCTAssertTrue(IOSRemoteSession.canRetrySetup(TaurossError.message("setup failed"), receivedVideo: false))
        XCTAssertFalse(IOSRemoteSession.canRetrySetup(TaurossError.message("stream lost"), receivedVideo: true))
        XCTAssertFalse(IOSRemoteSession.canRetrySetup(DeviceControl.DeviceLocked(), receivedVideo: false))
        XCTAssertFalse(IOSRemoteSession.canRetrySetup(CancellationError(), receivedVideo: false))
    }

    @MainActor
    func testBuiltInWirelessAndOlderLocationSupport() async throws {
        let wifi = IOSDeviceEndpoint(id: "USB-ID", transport: "Network")
        func routes(_ phone: DeveloperDevice) -> [MirrorDevice] {
            BuiltInIOS.combine(DeveloperDevice.combine([phone], usb: []), endpoints: [wifi, wifi], developers: [phone])
        }
        let automatic = try routes(fixture())
        XCTAssertEqual(automatic.map(\.builtInEndpoint), [wifi])
        XCTAssertEqual(automatic.first?.fallbackCoreID, "core-id")
        let older = try routes(fixture(version: "17.6"))
        XCTAssertFalse(older.contains { $0.builtInEndpoint != nil })
        XCTAssertEqual(older.first?.locationTarget, LocationTarget(coreID: "core-id", endpoint: wifi))
        XCTAssertEqual(try routes(fixture(version: "17.3")).first?.locationTarget, LocationTarget(coreID: "core-id", endpoint: nil))
        XCTAssertEqual(try routes(fixture(version: "17.4")).first?.locationEndpoint, wifi)
        let model = AppModel(sessionFactory: { owner, device, options in
            MirrorSession(owner: owner, device: device, options: options, windowFactory: { _ in StubWindow() },
                          captureStarter: { _, _ in })
        }, requestIOSAccess: { XCTFail("Network control needs no camera permission"); return false })
        defer { model.stopAll() }
        await model.refreshIOS(usb: [], endpoints: [wifi]) { [] }
        await model.connect()
        let session = try XCTUnwrap(model.sessions[wifi.rowID])
        XCTAssertEqual(session.device.builtInEndpoint, wifi)
        XCTAssertNil(session.device.coreDeviceID)
        try publishTestFrame(to: session.surface)
        session.updateMetrics()
        XCTAssertTrue(session.canControlIOS)
    }

    func testBuiltInVideoDecodesAVCAndHEVC() throws {
        // One synthetic green 64x64 frame encoded with libx264 and libx265.
        let samples = [
            "AAAAAWdkAAqs2UQmwEQAAAMABAAAAwDIPEiWWAAAAAFo6+PLIsAAAAFliIQAK//+2OfzLJOXereQdLvGqqXDqy9r4GQm3R0JYLgNYPaJ",
            "AAAAAUABDAH//wFgAAADAJAAAAMAAAMAHpWYCQAAAAFCAQEBYAAAAwCQAAADAAADAB6gIIEFllZpJMrwFoCAAAADAIAAAAyEAAAAAUQBwXK0IkAAAAEoAa8dgPfPgP/xzB/JhH34trx8"
        ]
        for (index, sample) in samples.enumerated() {
            let nals = H264AnnexB.units(try XCTUnwrap(Data(base64Encoded: sample)))
            XCTAssertEqual(nals.count, 3 + index)
            let pipe = Pipe(), surface = VideoSurface()
            for (part, group) in [nals.dropLast(), nals.suffix(1)].enumerated() {
                var packet = Data([UInt8(index * 2 + 1 - part)])
                for unit in group { packet.append(contentsOf: [0, 0, 0, 1]); packet.append(unit) }
                var header = Data()
                header.appendBE(UInt32(packet.count))
                try pipe.fileHandleForWriting.write(contentsOf: header + packet)
            }
            try pipe.fileHandleForWriting.close()
            try IOSFrameReader.builtInStream(pipe.fileHandleForReading, to: surface)
            XCTAssertEqual(surface.metrics().0, CGSize(width: 64, height: 64))
            XCTAssertEqual(surface.metrics().1, 1)
        }
    }

    func testCoreDeviceLockSignals() throws {
        for json in [#"{"error":{"code":10003,"domain":"com.apple.dt.CoreDeviceError"}}"#,
                     #"{"error":{"code":1016,"domain":"com.apple.dt.RemotePairingError"}}"#] {
            XCTAssertThrowsError(try DeviceControl.decode(Data(json.utf8))) { XCTAssertTrue($0 is DeviceControl.DeviceLocked) }
        }
        let unrelated = Data(#"{"error":{"code":10003,"domain":"other"}}"#.utf8)
        XCTAssertThrowsError(try DeviceControl.decode(unrelated)) { XCTAssertFalse($0 is DeviceControl.DeviceLocked) }
        let locked = Data(#"{"result":{"passcodeRequired":true,"unlockedSinceBoot":true}}"#.utf8)
        XCTAssertEqual(try DeviceControl.decode(locked).passcodeRequired, true)
    }

    @MainActor
    func testUnlockWaitAndLockDuringStreamStartup() async throws {
        var checks: [Bool?] = [true, true, nil, false, true, false]
        var waits = [Bool]()
        var starts = 0
        try await IOSRemoteSession.mirror(isLocked: { checks.removeFirst() },
                                           onWaiting: { waits.append($0) }, pause: {}) { ready in
            starts += 1
            if starts == 1 { throw DeviceControl.DeviceLocked() }
            ready()
            if starts == 2 { throw DeviceControl.DeviceLocked() }
        }
        XCTAssertEqual(waits, [true, false, true, false])
        XCTAssertEqual(starts, 3)
        XCTAssertTrue(checks.isEmpty)
    }

    @MainActor
    func testCancelDuringUnlockNeverStartsStream() async {
        let waiting = expectation(description: "Waiting for unlock")
        let task = Task {
            try await IOSRemoteSession.mirror(isLocked: { true }, onWaiting: { _ in waiting.fulfill() }) { _ in
                XCTFail("A cancelled wait must never open the bridge")
            }
        }
        await fulfillment(of: [waiting], timeout: 1)
        task.cancel()
        do { try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    @MainActor
    func testUnknownLockStateDoesNotMaskConnectionErrors() async {
        do {
            try await IOSRemoteSession.mirror(isLocked: { nil }, onWaiting: { _ in XCTFail("Unexpected lock") }) { _ in
                throw TaurossError.message("Pairing failed")
            }
            XCTFail("Expected pairing error")
        } catch { XCTAssertEqual(error.localizedDescription, "Pairing failed") }
    }

    func testHoverReportUsesAbsolutePointerAndNoButtons() {
        let report = IOSInput.hoverReport(CGPoint(x: 0.5, y: 0.25), timestamp: 0x0807060504030201)
        XCTAssertEqual(Array(report), [19, 0, 128, 0, 0, 0, 64, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(Array(IOSInput.hoverReport(CGPoint(x: -1, y: 2)).prefix(9)), [19, 0, 0, 0, 0, 0, 0, 1, 0])
    }

    @MainActor
    func testHoverToggleWithStaticFrameAndLetterboxing() async throws {
        let surface = VideoSurface()
        try publishTestFrame(to: surface)
        let view = VideoNSView(surface: surface) { _ in XCTFail("Unexpected Android input") }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 160, height: 144),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        var points = [CGPoint]()
        view.iosInput = { event in
            guard case .hover(let point) = event else { XCTFail("Unexpected tap"); return }
            points.append(point)
        }
        let center = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: CGPoint(x: 80, y: 72),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 0, pressure: 0))
        let bar = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: CGPoint(x: 2, y: 72),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 2, clickCount: 0, pressure: 0))
        try await Task.sleep(for: .milliseconds(80))
        view.hoverEnabled = true
        view.mouseMoved(with: center)
        view.mouseMoved(with: center)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(points.count, 1)
        XCTAssertEqual(try XCTUnwrap(points.first).x, 0.5, accuracy: 0.02)
        view.mouseMoved(with: bar)
        try await Task.sleep(for: .milliseconds(50))
        view.mouseMoved(with: center)
        view.hoverEnabled = false
        view.mouseMoved(with: center)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(points.count, 1)
    }

    func testFrameStreamAndTruncation() throws {
        let surface = VideoSurface()
        try publishTestFrame(to: surface)
        let frame = try XCTUnwrap(surface.snapshot(after: 0))
        XCTAssertEqual(CVPixelBufferGetWidth(frame.image), 32)
        XCTAssertEqual(CVPixelBufferGetHeight(frame.image), 48)
        for packet in [[0, 0], [0, 0, 0, 3, 1], [255, 255, 255, 255], [0, 0, 0, 0]] as [[UInt8]] {
            let pipe = Pipe()
            try pipe.fileHandleForWriting.write(contentsOf: Data(packet))
            try pipe.fileHandleForWriting.close()
            XCTAssertThrowsError(try IOSFrameReader.read(pipe.fileHandleForReading))
        }
    }

    private func publishTestFrame(to surface: VideoSurface) throws {
        let image = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 48))
        let jpeg = try XCTUnwrap(CIContext().jpegRepresentation(of: image, colorSpace: CGColorSpaceCreateDeviceRGB()))
        var size = UInt32(jpeg.count).bigEndian
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: withUnsafeBytes(of: &size) { Data($0) } + jpeg)
        try pipe.fileHandleForWriting.close()
        try IOSFrameReader.stream(pipe.fileHandleForReading, to: surface)
    }

    func testTouchAndKeyboardReports() {
        let touch = IOSInput.touchReport(CGPoint(x: -1, y: 3), down: true)
        XCTAssertEqual(touch.count, 58)
        XCTAssertEqual(Array(touch.prefix(8)), [9, 1, 5, 0xC2, 0, 0, 255, 255])
        XCTAssertEqual(Array(IOSInput.touchReport(CGPoint(x: 0.5, y: 0), down: false).prefix(6)), [9, 1, 5, 2, 0, 128])
        let keyboard = IOSInput.keyboardReport([4, 225])
        XCTAssertEqual(keyboard.count, 39)
        XCTAssertEqual(keyboard[1], 16)
        XCTAssertEqual(keyboard[29], 2)
        XCTAssertTrue(IOSInput.keyboardReport([])[1...30].allSatisfy { $0 == 0 })
    }

    func testLocationsAreScopedToSelectedDevice() throws {
        func noFile(_: LocationCommand.Route) -> String { XCTFail("Unexpected route file"); return "" }
        let result = try DeviceControl.decode(Data(#"{"result":{"availableScenarios":[{"name":"City Run","localizedName":"Run"}]}}"#.utf8))
        let scenario = try XCTUnwrap(result.availableScenarios?.first)
        XCTAssertEqual(scenario.title, "Run")
        XCTAssertEqual(LocationCommand.scenario(scenario.name).arguments(device: "A", writeRoute: noFile),
                       ["device", "simulate", "location", "scenario", "--device", "A", "City Run"])
        XCTAssertEqual(LocationCommand.clear.arguments(device: "B", writeRoute: noFile), ["device", "simulate", "location", "clear", "--device", "B"])
        XCTAssertEqual(LocationCommand.coordinate(-12, 34).arguments(device: "B", writeRoute: noFile).suffix(2), ["--latitude=-12.0", "--longitude=34.0"])
        let route = LocationCommand.route([.init(latitude: 37.77, longitude: -122.42), .init(latitude: 37.78, longitude: -122.43)], speed: 1.4)
        let args = try route.arguments(device: "B") { configuration in
            let data = try JSONEncoder().encode(configuration)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["mode"] as? String, "interval")
            XCTAssertEqual(json["interval"] as? Int, 1)
            XCTAssertEqual(json["speed"] as? Double, 1.4)
            XCTAssertEqual(json["waypoints"] as? [[String: Double]], [
                ["latitude": 37.77, "longitude": -122.42], ["latitude": 37.78, "longitude": -122.43]
            ])
            return "route.json"
        }
        XCTAssertEqual(args, ["device", "simulate", "location", "route", "--device", "B", "--route-file", "route.json"])
        let failure = Data(#"{"error":{"userInfo":{"NSLocalizedDescription":{"string":"Device locked"}}}}"#.utf8)
        XCTAssertThrowsError(try DeviceControl.decode(failure)) { XCTAssertEqual($0.localizedDescription, "Device locked") }
    }
}

@MainActor
private final class StubWindow: MirrorWindowPresenting {
    func showMirror() {}
    func dismissMirror() {}
}
