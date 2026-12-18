import SwiftUI
import MapKit

@MainActor
final class LocationWindows: NSObject, NSWindowDelegate {
    static let shared = LocationWindows()
    private var windows: [UUID: (panel: NSWindow, builtIn: BuiltInLocationSession)] = [:]

    func show(for mirror: MirrorSession) {
        guard mirror.isStreaming, !mirror.isWaitingForUnlock else { return }
        if let existing = windows[mirror.id] {
            existing.panel.makeKeyAndOrderFront(nil)
            return
        }
        guard let target = mirror.mirrorLocation else {
            let alert = NSAlert()
            alert.messageText = "Location is unavailable for this screen"
            alert.informativeText = "Tauross could not identify the mirrored device. Unlock it, confirm Trust, and reconnect it by USB."
            alert.runModal()
            return
        }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 510),
                             styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        let session = BuiltInLocationSession(target: target)
        panel.title = "Location · " + mirror.device.name
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: LocationView(mirror: mirror, builtIn: session))
        panel.contentMinSize = NSSize(width: 680, height: 455)
        panel.delegate = self
        panel.center()
        windows[mirror.id] = (panel, session)
        panel.makeKeyAndOrderFront(nil)
    }

    func close(for mirrorID: UUID) {
        windows[mirrorID]?.panel.close()
    }

    func updateEndpoints(_ endpoints: [IOSDeviceEndpoint]) {
        for window in windows.values { window.builtIn.updateEndpoints(endpoints) }
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? NSWindow,
              let key = windows.first(where: { $0.value.panel === panel })?.key else { return }
        windows.removeValue(forKey: key)?.builtIn.close()
    }
}

struct LocationView: View {
    private var target: LocationTarget { builtIn.target }
    @ObservedObject var mirror: MirrorSession
    @ObservedObject var builtIn: BuiltInLocationSession
    @State private var preferBuiltIn = true
    private var usingBuiltIn: Bool { target.endpoint != nil && (target.coreID == nil || preferBuiltIn) }
    private var targetAvailable: Bool {
        guard let current = mirror.mirrorLocation else { return false }
        if usingBuiltIn { return current.endpoint == target.endpoint }
        return current.coreID == target.coreID
    }
    private var working: Bool { usingBuiltIn ? builtIn.busy : busy }
    private var failure: String? { usingBuiltIn ? builtIn.error : error }
    private var detail: String? { usingBuiltIn ? builtIn.message : status }

    private static let places: [(String, LocationPoint)] = [
        ("Ho Chi Minh City", .init(latitude: 10.7769, longitude: 106.7009)),
        ("Hanoi", .init(latitude: 21.0285, longitude: 105.8542)),
        ("New York", .init(latitude: 40.7580, longitude: -73.9855)),
        ("San Francisco", .init(latitude: 37.7749, longitude: -122.4194)),
        ("London", .init(latitude: 51.5072, longitude: -0.1276)),
        ("Tokyo", .init(latitude: 35.6812, longitude: 139.7671))
    ]
    private static let walks: [(String, [LocationPoint])] = [
        ("Nguyen Hue", [.init(latitude: 10.7755, longitude: 106.7010),
                        .init(latitude: 10.7744, longitude: 106.7026),
                        .init(latitude: 10.7730, longitude: 106.7046),
                        .init(latitude: 10.7717, longitude: 106.7064)]),
        ("The Mall, Central Park", [.init(latitude: 40.7698, longitude: -73.9734),
                                    .init(latitude: 40.7713, longitude: -73.9723),
                                    .init(latitude: 40.7726, longitude: -73.9713)])
    ]
    @State private var scenarios: [LocationScenario] = []
    @State private var position: MapCameraPosition = .region(MKCoordinateRegion(
        center: places[0].1.coordinate, latitudinalMeters: 6000, longitudinalMeters: 6000))
    @State private var region: MKCoordinateRegion?
    @State private var query = ""
    @State private var results: [MKMapItem] = []
    @State private var search: MKLocalSearch?
    @State private var searchError: String?
    @State private var points: [LocationPoint] = []
    @State private var route = false
    @State private var speed = 1.4
    @State private var busy = false
    @State private var status: String?
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebar.frame(width: 218)
                Divider()
                map
            }
            Divider()
            HStack(spacing: 12) {
                if working { ProgressView().controlSize(.small) }
                VStack(alignment: .leading, spacing: 3) {
                    Text(targetAvailable ? (failure ?? detail ?? "Choose a preset or click the map.") : "Waiting for this mirror’s location connection…")
                        .foregroundStyle(failure == nil ? Moss.text : Color.red).lineLimit(2)
                    Text(usingBuiltIn ? "Stay connected. Stop or close this window to end simulation." :
                         "Use Stop to restore the device’s real location, even after reopening this window.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Stop") { apply(.clear, label: "Simulation stopped") }
                    .buttonStyle(MossButton()).disabled(working)
                Button(route ? "Start Route" : "Set Location") {
                    guard let last = points.last else { return }
                    if route {
                        apply(.route(points, speed: speed), label: "Route started · \(points.count) points")
                    } else {
                        apply(.coordinate(last.latitude, last.longitude), label: "Simulating \(last.label)")
                    }
                }
                .buttonStyle(MossButton(primary: true))
                .disabled(working || points.count < (route ? 2 : 1))
            }.padding(14)
        }
        .disabled(!targetAvailable)
        .background(Moss.background).tint(Moss.accent)
        .preferredColorScheme(.light)
        .task(id: usingBuiltIn ? nil : target.coreID) {
            if !usingBuiltIn && !busy { await loadScenarios() }
        }
        .onChange(of: builtIn.fallbackCommand) { _, command in
            guard let command, let device = target.coreID, mirror.mirrorLocation?.coreID == device else { return }
            builtIn.fallbackCommand = nil
            preferBuiltIn = false
            applyXcode(command, device: device, label: "Built-in unavailable. Simulating with Xcode.")
        }
        .alert("Download iOS device support?", isPresented: $builtIn.needsDownload) {
            Button("Cancel", role: .cancel) {}
            Button("Download & Continue") {
                if targetAvailable, let endpoint = target.endpoint { builtIn.retryWithDownload(endpoint: endpoint) }
            }
        } message: {
            Text("Tauross will download about 17 MB from the doronz88/DeveloperDiskImage mirror on GitHub, verify the files and request a device-specific signature from Apple. No separate installation is needed.")
        }
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if target.coreID != nil && target.endpoint != nil {
                    Picker("Connection", selection: $preferBuiltIn) {
                        Text("Built-in " + (target.endpoint?.label ?? "")).tag(true)
                        Text("Xcode").tag(false)
                    }.pickerStyle(.segmented).labelsHidden().disabled(builtIn.running || busy)
                }
                if usingBuiltIn {
                    Text("Built-in " + (target.endpoint?.label ?? "")).font(.headline)
                    Text("Requires iOS 17.4 or later. Unlock the device, tap Trust if asked and enable Developer Mode in Privacy & Security.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text("Sample walks").font(.headline)
                    ForEach(Self.walks, id: \.0) { name, path in
                        Button {
                            results = []
                            route = true
                            points = path
                            speed = 1.4
                            position = .region(MKCoordinateRegion(center: path[path.count / 2].coordinate,
                                                                 latitudinalMeters: 1600, longitudinalMeters: 1600))
                        } label: {
                            Label(name, systemImage: "figure.walk").frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain)
                    }
                } else {
                    Text("Device scenarios").font(.headline)
                    ForEach(scenarios) { scenario in
                        Button {
                            apply(.scenario(scenario.name), label: "Started \(scenario.title)")
                        } label: {
                            Label(scenario.title, systemImage: "play.circle").frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain).disabled(busy)
                    }
                    if scenarios.isEmpty {
                        Button("Reload scenarios") { Task { await loadScenarios() } }.disabled(busy)
                    }
                }
                Divider()
                Text("Places").font(.headline)
                ForEach(Self.places, id: \.0) { name, point in
                    Button { select(point, recenter: true) } label: {
                        Label(name, systemImage: "mappin").frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain)
                }
                Divider()
                Picker("Mode", selection: $route) {
                    Text("Pin").tag(false)
                    Text("Route").tag(true)
                }.pickerStyle(.segmented).labelsHidden()
                    .onChange(of: route) { _, active in
                        if !active { points = Array(points.suffix(1)) }
                    }
                if route {
                    Text("Click two or more points in order. Movement follows straight lines.").font(.caption)
                    Picker("Speed", selection: $speed) {
                        Text("Walk · 1.4 m/s").tag(1.4)
                        Text("Bike · 5 m/s").tag(5.0)
                        Text("Drive · 15 m/s").tag(15.0)
                    }.labelsHidden()
                    HStack {
                        Text("\(points.count) points")
                        Spacer()
                        Button("Undo") { points.removeLast() }.disabled(points.isEmpty)
                        Button("Reset") { points = [] }.disabled(points.isEmpty)
                    }
                }
                if let last = points.last { Text(last.label).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
            }.padding(16).foregroundStyle(Moss.text)
        }.background(Moss.panel)
    }

    private var map: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search Apple Maps", text: $query).textFieldStyle(.plain)
                    .onSubmit { findPlaces() }
                    .onChange(of: query) { _, _ in
                        search?.cancel()
                        search = nil
                        results = []
                        searchError = nil
                    }
                if search != nil { ProgressView().controlSize(.small) }
                Button("Search", action: findPlaces).disabled(query.trimmingCharacters(in: .whitespaces).isEmpty)
            }.padding(12)
            Divider()
            MapReader { proxy in
                Map(position: $position, interactionModes: [.pan, .zoom]) {
                    if points.count > 1 {
                        MapPolyline(coordinates: points.map(\.coordinate)).stroke(Moss.accent, lineWidth: 4)
                    }
                    ForEach(points.indices, id: \.self) { index in
                        Marker(route ? "\(index + 1)" : "Selected", coordinate: points[index].coordinate)
                            .tint(Moss.accent)
                    }
                }
                .mapControls { MapZoomStepper() }
                .onMapCameraChange { region = $0.region }
                .onTapGesture { location in
                    results = []
                    if let c = proxy.convert(location, from: .local), CLLocationCoordinate2DIsValid(c) {
                        select(.init(latitude: c.latitude, longitude: c.longitude), recenter: false)
                    }
                }
            }
            .overlay(alignment: .top) {
                if !results.isEmpty || searchError != nil {
                    VStack(alignment: .leading, spacing: 0) {
                        if let searchError { Text(searchError).padding(10) }
                        ForEach(results.indices, id: \.self) { index in
                            let item = results[index]
                            Button {
                                let c = item.placemark.coordinate
                                select(.init(latitude: c.latitude, longitude: c.longitude), recenter: true)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name ?? "Place").fontWeight(.medium)
                                    Text(item.placemark.title ?? "").font(.caption).foregroundStyle(.secondary)
                                }.lineLimit(1).padding(9).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                        .shadow(radius: 3).padding(8)
                }
            }
        }
    }

    private func select(_ point: LocationPoint, recenter: Bool) {
        results = []
        searchError = nil
        if route { points.append(point) } else { points = [point] }
        if recenter {
            position = .region(MKCoordinateRegion(center: point.coordinate, latitudinalMeters: 1500, longitudinalMeters: 1500))
        }
    }

    private func findPlaces() {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        search?.cancel()
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        if let region { request.region = region }
        let job = MKLocalSearch(request: request)
        search = job
        searchError = nil
        results = []
        Task { @MainActor in
            do {
                let response = try await job.start()
                guard search === job else { return }
                results = Array(response.mapItems.prefix(5))
                if results.isEmpty { searchError = "No matches found." }
            } catch {
                guard search === job else { return }
                searchError = error.localizedDescription
            }
            search = nil
        }
    }

    private func loadScenarios() async {
        guard let device = target.coreID, mirror.mirrorLocation?.coreID == device else { return }
        busy = true
        defer { busy = false }
        do {
            scenarios = try await LocationCommand.list.run(device: device).availableScenarios ?? []
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func apply(_ command: LocationCommand, label: String) {
        guard targetAvailable else { return }
        if usingBuiltIn, let endpoint = target.endpoint {
            builtIn.apply(command, endpoint: endpoint)
            return
        }
        guard let device = target.coreID else { return }
        applyXcode(command, device: device, label: label)
    }

    private func applyXcode(_ command: LocationCommand, device: String, label: String) {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                _ = try await command.run(device: device)
                status = label
            } catch { self.error = error.localizedDescription }
        }
    }
}
