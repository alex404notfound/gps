import SwiftUI
import UniformTypeIdentifiers

struct AppAccessView: View {
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ConnectionCard()
                    SetupCard()
                    ConnectionHelpCard()
                    RenewalCardHost()
                    DiagnosticsCard()
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("App Access")
            .navigationBarTitleDisplayMode(.large)
        }
    }
}

/// Reads only `model.renewal`, so AppModel changes don't re-render the renewal card.
private struct RenewalCardHost: View {
    @Environment(AppModel.self) private var model
    var body: some View { RenewalCard(model: model.renewal) }
}

private extension ConnectionState {
    var isConnecting: Bool { self == .connecting }
    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

// MARK: - Connection

private struct ConnectionCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader("Connection", systemImage: "network")

            HStack(alignment: .top, spacing: 12) {
                Image(systemName: connectionIcon)
                    .font(.title2)
                    .foregroundStyle(connectionColor)
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.connectionState.title)
                        .font(.headline)
                    Text(connectionDetail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            if model.connectionState.isConnected {
                Button {
                    Task { await model.disconnect() }
                } label: {
                    Label("Disconnect", systemImage: "link.badge.minus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            } else {
                Button {
                    Task { await model.connect() }
                } label: {
                    Label(connectTitle, systemImage: "link")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.connectionState.isConnecting || model.isCheckingCellularConnection)
            }

            if model.needsLocalVPN && !model.connectionState.isConnected {
                Label("Turn on LocalDevVPN, then tap Connect again.", systemImage: "lock.shield")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.orange)
                Text("To turn it on automatically, add a Shortcuts automation: When GPS Rebuilt is opened → Set VPN → Connect LocalDevVPN.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let statusMessage = model.statusMessage, !statusMessage.isEmpty {
                Text(statusMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .card()
    }

    private var connectTitle: String {
        if model.connectionState.isConnecting { return "Connecting…" }
        if model.connectionState.isFailed { return "Try again" }
        return "Connect"
    }

    private var connectionIcon: String {
        switch model.connectionState {
        case .connected: return "checkmark.circle.fill"
        case .connecting: return "arrow.triangle.2.circlepath.circle"
        case .failed: return "exclamationmark.circle.fill"
        case .notConfigured, .disconnected: return "link.circle"
        }
    }

    private var connectionColor: Color {
        switch model.connectionState {
        case .connected: return .green
        case .connecting: return .blue
        case .failed: return .red
        case .notConfigured, .disconnected: return .orange
        }
    }

    private var connectionDetail: String {
        switch model.connectionState {
        case .connected:
            return "Ready to set or reset the reported location."
        case .connecting:
            return "Connecting to the local service. After a restart, preparing developer tools can take a few minutes. Keep this app open."
        case .failed(let reason):
            return reason
        case .notConfigured:
            return "Import the GPS setup file, then connect."
        case .disconnected:
            return "Connect before applying or resetting a location."
        }
    }
}

// MARK: - Setup

private struct SetupCard: View {
    @Environment(AppModel.self) private var model

    @State private var isImporting = false
    @State private var importError: String?
    @State private var deviceIP = ""
    @State private var isSavingAddress = false
    @State private var showsAddressEditor = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader("iPhone access", systemImage: "key.horizontal")

            Text(model.setupSummary ?? "No GPS setup file imported.")
                .font(.subheadline)
                .foregroundStyle(model.setupSummary == nil ? .secondary : .primary)

            if model.setupSummary != nil {
                Text("Setup is saved securely on this iPhone and restored when GPS opens.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Button {
                isImporting = true
            } label: {
                Label(model.setupSummary == nil ? "Import GPS setup file" : "Replace setup from backup", systemImage: "square.and.arrow.down")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            if let importError {
                Label(importError, systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            if let host = model.configuredHost {
                Divider()
                DisclosureGroup(isExpanded: $showsAddressEditor) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Enter the Device IP shown by LocalDevVPN. You can paste an address ending in /32.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        TextField("Connection address", text: $deviceIP)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Device IP address")
                            .disabled(addressEditingDisabled)

                        Button {
                            isSavingAddress = true
                            Task { @MainActor in
                                await model.updateConnectionAddress(deviceIP)
                                isSavingAddress = false
                            }
                        } label: {
                            Label(isSavingAddress ? "Saving…" : "Save connection address", systemImage: "checkmark.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(addressEditingDisabled)
                    }
                    .padding(.top, 10)
                } label: {
                    HStack {
                        Text("Device IP")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(host)
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .card()
        .onChange(of: model.configuredHost, initial: true) { _, host in
            deviceIP = host ?? ""
        }
        .onChange(of: needsAddressAttention, initial: true) { _, needsAttention in
            if needsAttention { showsAddressEditor = true }
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let url):
                importError = nil
                Task { @MainActor in
                    await model.importSetup(from: url)
                }
            case .failure(let error):
                importError = error.localizedDescription
            }
        }
    }

    private var needsAddressAttention: Bool {
        model.needsLocalVPN || model.connectionState.isFailed
    }

    private var addressEditingDisabled: Bool {
        model.connectionState.isConnecting || model.operationState.isBusy || isSavingAddress || model.isCheckingCellularConnection
    }
}

// MARK: - Cellular help

private struct ConnectionHelpCard: View {
    @Environment(AppModel.self) private var model
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 12) {
                Text("The working cellular startup sequence for this iPhone:")
                    .font(.subheadline).foregroundStyle(.secondary)
                instruction(1, "Keep LocalDevVPN on. Choose a saved place or enter coordinates before turning Cellular Data off.")
                instruction(2, "Turn Cellular Data off briefly, return to GPS, and tap Connect.")
                instruction(3, "In Location, tap Set location for your chosen place while data is still off.")
                instruction(4, "Turn Cellular Data back on. Keep the connection open; Set and Reset work in that session.")
                Text("Repeat after a disconnect or a lost session. Place search needs internet; saved places and coordinate entry work offline. On Wi-Fi, keep LocalDevVPN on and connect normally.")
                    .font(.caption).foregroundStyle(.secondary)

                DisclosureGroup("Check a direct cellular connection") {
                    cellularCheck
                        .padding(.top, 8)
                }
                .font(.subheadline)
            }
            .padding(.top, 12)
        } label: {
            SectionHeader("Connect without Wi-Fi", systemImage: "antenna.radiowaves.left.and.right")
                .foregroundStyle(.primary)
        }
        .card()
        .onChange(of: model.connectionState.isFailed, initial: true) { _, failed in
            if failed { isExpanded = true }
        }
    }

    private var cellularCheck: some View {
        let busy = model.isCheckingCellularConnection || model.connectionState.isConnecting
            || model.connectionState.isConnected || model.operationState.isBusy
        return VStack(alignment: .leading, spacing: 10) {
            Text("Unplug USB and disconnect GPS. Leave Wi-Fi off and Cellular Data and LocalDevVPN on. This checks the VPN and direct on-device addresses; allow up to 30 seconds. It does not change location.")
                .font(.caption).foregroundStyle(.secondary)
            Button(model.isCheckingCellularConnection ? "Checking…" : "Check cellular connection") {
                Task { await model.checkCellularConnection() }
            }
            .disabled(busy)
            if let result = model.cellularConnectionCheck {
                ForEach(model.directConnectionCandidates, id: \.self) { host in
                    Button("Try direct connection (\(host))") {
                        Task { await model.connect(directHost: host) }
                    }
                    .disabled(busy)
                }
                if let directResult = model.directConnectionResult {
                    Text(directResult)
                        .font(.callout)
                        .textSelection(.enabled)
                    ShareLink(item: directResult) {
                        Label("Share direct connection result", systemImage: "square.and.arrow.up")
                    }
                }
                Text(result).font(.caption).textSelection(.enabled)
                ShareLink(item: result) {
                    Label("Share check result", systemImage: "square.and.arrow.up")
                }
                .font(.caption)
            }
        }
    }

    private func instruction(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.tint)
                .frame(width: 22, height: 22)
                .background(Color.accentColor.opacity(0.12), in: Circle())
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Diagnostics

private struct DiagnosticsCard: View {
    @Environment(AppModel.self) private var model
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button {
                    withAnimation(.snappy) { isExpanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        SectionHeader("Diagnostics", systemImage: "waveform.path.ecg.rectangle")
                            .foregroundStyle(.primary)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                Spacer()
                if !model.diagnosticText.isEmpty {
                    ShareLink(item: model.diagnosticText) {
                        Label("Share", systemImage: "square.and.arrow.up")
                            .font(.subheadline)
                    }
                }
            }

            // The log can be long and changes on every recorded event, so only
            // lay it out when the user asks to see it.
            if isExpanded {
                if model.diagnosticText.isEmpty {
                    Text("Connection and command details will appear here.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Text(model.diagnosticText)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
        .card()
    }
}
