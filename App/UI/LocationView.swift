import MapKit
import SwiftUI

// Each card is its own view that reads only the AppModel properties it shows,
// so Observation re-renders just that card (status text updates no longer
// redraw the map, for example).

struct LocationView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    LocationStatusRow()
                    SearchResultsCard()
                    LocationMapCard()
                    CoordinateEntryCard()
                    SavedPlacesCard()
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Location")
            .navigationBarTitleDisplayMode(.large)
            .searchable(
                text: $model.searchQuery,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "City, address, or landmark"
            )
            .textInputAutocapitalization(.words)
            .autocorrectionDisabled()
            .onSubmit(of: .search) {
                guard !model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                Task { await model.search() }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                LocationActionBar()
            }
        }
    }
}

// MARK: - Status

private struct LocationStatusRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let connected = model.connectionState.isConnected
        HStack(spacing: 12) {
            Image(systemName: connected ? "link.circle.fill" : "link.circle")
                .font(.title2)
                .foregroundStyle(connected ? .green : .orange)

            VStack(alignment: .leading, spacing: 2) {
                Text(model.connectionState.title)
                    .font(.headline)
                if let applied = model.lastAppliedCoordinate {
                    Text("Last accepted: \(applied.formatted)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text(connected
                         ? "Ready to change the reported location."
                         : "Connect in App Access to set a location.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Search results

private struct SearchResultsCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.isSearching {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Searching…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .card()
            .accessibilityElement(children: .combine)
        } else if !model.searchResults.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                SectionHeader("Results", systemImage: "magnifyingglass")
                    .padding(.bottom, 6)
                ForEach(model.searchResults) { result in
                    Button {
                        model.select(result)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "mappin.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(result.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                if !result.subtitle.isEmpty {
                                    Text(result.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .card()
        }
    }
}

// MARK: - Map + selection

private struct LocationMapCard: View {
    @Environment(AppModel.self) private var model
    @State private var mapPosition: MapCameraPosition = .automatic

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionHeader("Choose on the map", systemImage: "map")
                Spacer()
                Text("Tap to drop a pin")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            MapReader { proxy in
                Map(position: $mapPosition) {
                    if let selected = model.selectedCoordinate {
                        Marker(model.selectedName, coordinate: selected.clLocation)
                            .tint(.blue)
                    }
                    if let applied = model.lastAppliedCoordinate,
                       applied != model.selectedCoordinate {
                        Marker("Last accepted location", systemImage: "checkmark.circle.fill",
                               coordinate: applied.clLocation)
                            .tint(.green)
                    }
                }
                .mapControls {
                    MapCompass()
                    MapScaleView()
                }
                .onTapGesture(coordinateSpace: .local) { point in
                    guard let mapCoordinate = proxy.convert(point, from: .local) else { return }
                    let coordinate = Coordinate(latitude: mapCoordinate.latitude, longitude: mapCoordinate.longitude)
                    guard coordinate.isValid else { return }
                    model.select(coordinate, name: "Map pin")
                }
            }
            .frame(height: 320)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .accessibilityLabel("Map. Tap a location to select it.")
            .accessibilityHint("You can also search or enter coordinates below.")

            if let selected = model.selectedCoordinate {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "mappin.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.selectedName)
                            .font(.headline)
                            .lineLimit(2)
                        Text(selected.formatted)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 0)
                    if isFavorite(selected) {
                        Image(systemName: "star.fill")
                            .font(.title3)
                            .foregroundStyle(.yellow)
                            .frame(width: 44, height: 44)
                            .accessibilityLabel("Saved to favorites")
                    } else {
                        Button {
                            Task { await model.saveFavorite() }
                        } label: {
                            Image(systemName: "star")
                                .font(.title3)
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Save to favorites")
                    }
                }
            }
        }
        .card()
        .onChange(of: model.selectedCoordinate, initial: true) { _, coordinate in
            guard let coordinate else { return }
            withAnimation(.easeInOut(duration: 0.35)) {
                mapPosition = .region(MKCoordinateRegion(
                    center: coordinate.clLocation,
                    span: MKCoordinateSpan(latitudeDelta: 0.025, longitudeDelta: 0.025)
                ))
            }
        }
    }

    private func isFavorite(_ coordinate: Coordinate) -> Bool {
        model.favorites.contains { $0.coordinate == coordinate }
    }
}

// MARK: - Coordinate entry

private struct CoordinateEntryCard: View {
    @Environment(AppModel.self) private var model
    @State private var isExpanded = false
    @State private var latitudeText = ""
    @State private var longitudeText = ""
    @State private var coordinateError: String?

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 12) {
                AdaptiveStack {
                    coordinateField("Latitude", text: $latitudeText)
                    coordinateField("Longitude", text: $longitudeText)
                }

                if let coordinateError {
                    Label(coordinateError, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Button(action: selectEnteredCoordinate) {
                    Label("Use these coordinates", systemImage: "mappin.and.ellipse")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 12)
        } label: {
            SectionHeader("Enter coordinates", systemImage: "location.north.line")
                .foregroundStyle(.primary)
        }
        .card()
        .onChange(of: model.selectedCoordinate, initial: true) { _, coordinate in
            guard let coordinate else { return }
            // Six decimals is about 0.1 m, which keeps the fields readable.
            latitudeText = String((coordinate.latitude * 1e6).rounded() / 1e6)
            longitudeText = String((coordinate.longitude * 1e6).rounded() / 1e6)
            coordinateError = nil
        }
    }

    private func coordinateField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            TextField("0.0", text: text)
                .keyboardType(.numbersAndPunctuation)
                .textContentType(.none)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(10)
                .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityLabel(title)
        }
        .frame(maxWidth: .infinity)
    }

    private func selectEnteredCoordinate() {
        let latitude = Double(latitudeText.trimmingCharacters(in: .whitespacesAndNewlines))
        let longitude = Double(longitudeText.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let latitude, let longitude else {
            coordinateError = "Enter a number for both latitude and longitude."
            return
        }
        let coordinate = Coordinate(latitude: latitude, longitude: longitude)
        guard coordinate.isValid else {
            coordinateError = "Latitude must be −90…90 and longitude −180…180."
            return
        }
        coordinateError = nil
        model.select(coordinate, name: "Custom coordinates")
    }
}

// MARK: - Saved places

private struct SavedPlacesCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.needsPlaceRecovery {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Saved places need recovery", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                    Text("The current file is protected. Move it aside as a backup and start a new saved places list to enable saving again.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Keep a backup and start fresh") {
                        Task { await model.recoverSavedPlaces() }
                    }
                    .buttonStyle(.bordered)
                }
                .padding(14)
                .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
            }
            if let recoveryURL = model.placeRecoveryURL {
                ShareLink(item: recoveryURL) {
                    Label("Share saved places backup", systemImage: "square.and.arrow.up")
                }
                .font(.subheadline)
            }

            SectionHeader("Favorites", systemImage: "star.fill")
            if model.isLoadingPlaces {
                ProgressView("Loading saved places…")
            } else if model.favorites.isEmpty {
                Text("Tap the star on a selected place to save it here.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.favorites) { place in
                    HStack(spacing: 6) {
                        SavedPlaceRow(place: place)
                        Button {
                            Task { await model.deleteFavorite(place.id) }
                        } label: {
                            Image(systemName: "trash")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(place.name) from favorites")
                    }
                    .contextMenu {
                        Button(role: .destructive) {
                            Task { await model.deleteFavorite(place.id) }
                        } label: {
                            Label("Remove from favorites", systemImage: "trash")
                        }
                    }
                }
            }

            if !model.recentPlaces.isEmpty {
                Divider().padding(.vertical, 4)
                SectionHeader("Recent", systemImage: "clock.arrow.circlepath")
                ForEach(model.recentPlaces.prefix(5)) { place in
                    SavedPlaceRow(place: place)
                }
            }
        }
        .card()
    }
}

private struct SavedPlaceRow: View {
    @Environment(AppModel.self) private var model
    let place: SavedPlace

    var body: some View {
        Button {
            model.select(place)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "mappin")
                    .foregroundStyle(.tint)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(place.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(place.coordinate.formatted)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Bottom action bar

private struct LocationActionBar: View {
    @Environment(AppModel.self) private var model
    @State private var showsDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let message = operationMessage {
                Label(message, systemImage: operationFailed ? "exclamationmark.triangle" : "info.circle")
                    .font(.footnote)
                    .foregroundStyle(operationFailed ? .red : .secondary)
            }
            if let readback = model.resetReadbackStatus {
                Text(readback)
                    .font(.caption.weight(.medium))
            }
            if let notice = model.monitorAccessNotice {
                Label(notice, systemImage: "location.slash")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Button {
                withAnimation(.snappy) { showsDetails.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text(model.monitorStatus)
                        .lineLimit(showsDetails ? nil : 1)
                    Spacer(minLength: 0)
                    if hasDetails {
                        Image(systemName: "chevron.up")
                            .rotationEffect(.degrees(showsDetails ? 180 : 0))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(hasDetails ? "Shows location details" : "")

            if showsDetails, let source = model.reportedSourceStatus {
                Text(source)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            AdaptiveStack {
                Button {
                    Task { await model.apply() }
                } label: {
                    Label(applyTitle, systemImage: "location.fill")
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.selectedCoordinate == nil || !model.connectionState.isConnected || model.operationState.isBusy)

                Button {
                    Task { await model.reset() }
                } label: {
                    Label(resetTitle, systemImage: "arrow.counterclockwise")
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(!model.connectionState.isConnected || model.operationState.isBusy)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var hasDetails: Bool { model.reportedSourceStatus != nil }

    private var applyTitle: String {
        if case .applying = model.operationState { return "Setting…" }
        return "Set location"
    }

    private var resetTitle: String {
        if case .resetting = model.operationState { return "Resetting…" }
        return "Reset location"
    }

    private var operationFailed: Bool {
        if case .failed = model.operationState { return true }
        return false
    }

    private var operationMessage: String? {
        if case .failed(let message) = model.operationState {
            return model.statusMessage ?? message
        }
        guard let message = model.statusMessage else { return nil }
        if message.contains("command accepted") {
            // iOS only confirms the command was accepted; ask for a check either way.
            return "Check another app to confirm the change."
        }
        return message
    }
}

private extension Coordinate {
    var clLocation: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}
