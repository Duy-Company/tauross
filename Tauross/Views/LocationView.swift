import SwiftUI
import MapKit

struct LocationView: View {
    let device: String
    private static let places: [(String, LocationPoint)] = [
        ("Ho Chi Minh City", .init(latitude: 10.7769, longitude: 106.7009)),
        ("Hanoi", .init(latitude: 21.0285, longitude: 105.8542)),
        ("New York", .init(latitude: 40.7580, longitude: -73.9855)),
        ("San Francisco", .init(latitude: 37.7749, longitude: -122.4194)),
        ("London", .init(latitude: 51.5072, longitude: -0.1276)),
        ("Tokyo", .init(latitude: 35.6812, longitude: 139.7671))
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
                if busy { ProgressView().controlSize(.small) }
                VStack(alignment: .leading, spacing: 3) {
                    Text(error ?? status ?? "Choose a preset or click the map.")
                        .foregroundStyle(error == nil ? Moss.text : Color.red).lineLimit(2)
                    Text("Use Stop to restore the device’s real location, even after reopening this window.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Stop") { apply(.clear, label: "Simulation stopped") }
                    .buttonStyle(MossButton()).disabled(busy)
                Button(route ? "Start Route" : "Set Location") {
                    guard let last = points.last else { return }
                    if route {
                        apply(.route(points, speed: speed), label: "Route started · \(points.count) points")
                    } else {
                        apply(.coordinate(last.latitude, last.longitude), label: "Simulating \(last.label)")
                    }
                }
                .buttonStyle(MossButton(primary: true))
                .disabled(busy || points.count < (route ? 2 : 1))
            }.padding(14)
        }
        .background(Moss.background).tint(Moss.accent)
        .preferredColorScheme(.light)
        .task { await loadScenarios() }
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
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
        busy = true
        defer { busy = false }
        do {
            scenarios = try await LocationCommand.list.run(device: device).availableScenarios ?? []
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func apply(_ command: LocationCommand, label: String) {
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
