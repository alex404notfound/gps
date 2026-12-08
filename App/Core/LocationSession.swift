import Foundation

public protocol LocationTransport: Sendable {
    func connect(configuration: SetupConfiguration) async throws
    func setLocation(_ coordinate: Coordinate) async throws
    func resetLocation() async throws
    func disconnect() async
    func setTerminalFailureHandler(_ handler: @escaping @Sendable (String) -> Void) async
}

public extension LocationTransport {
    func setTerminalFailureHandler(_ handler: @escaping @Sendable (String) -> Void) async {}
}

public struct SessionSnapshot: Equatable, Sendable {
    public var connection: ConnectionState = .notConfigured
    public var operation: OperationState = .idle
    /// Last command accepted during this app session; not a physical location readback.
    public var lastApplied: Coordinate?
    public var notice: String?
}

/// Serializes state changes. Set requires a reply; the reset protocol only confirms sending.
public actor LocationSession {
    static let terminalFailureNotice = "Connection lost. Reconnect to continue. The last accepted location is historical; no reset was confirmed."
    private let transport: any LocationTransport
    private var state = SessionSnapshot()
    private var busy = false
    private var generation: UInt64 = 0

    public init(transport: any LocationTransport) { self.transport = transport }
    public func snapshot() -> SessionSnapshot { state }

    public func connect(configuration: SetupConfiguration) async throws {
        try await connect(configuration: configuration, onTerminalFailure: nil)
    }

    func connect(
        configuration: SetupConfiguration,
        onTerminalFailure: (@Sendable (String) -> Void)?
    ) async throws {
        guard !busy else { throw GPSError.busy }
        let checked = try configuration.validated()
        generation &+= 1
        let currentGeneration = generation
        busy = true
        defer { busy = false }
        state.connection = .connecting
        state.operation = .idle
        state.notice = nil
        await transport.disconnect()
        await transport.setTerminalFailureHandler { [weak self] failure in
            Task { await self?.handleTerminalFailure(failure, generation: currentGeneration, handler: onTerminalFailure) }
        }
        do {
            try await transport.connect(configuration: checked)
            if case .failed(let reason) = state.connection { throw GPSError.transport(reason) }
            state.connection = .connected
            state.notice = "Connected to the developer location service."
        } catch {
            await transport.disconnect()
            state.connection = .failed(error.localizedDescription)
            state.notice = error.localizedDescription
            throw error
        }
    }

    public func apply(_ coordinate: Coordinate) async throws {
        guard !busy else { throw GPSError.busy }
        _ = try coordinate.validated()
        guard state.connection.isConnected else { throw GPSError.notConnected }
        busy = true
        defer { busy = false }
        state.operation = .applying
        state.notice = nil
        do {
            try await transport.setLocation(coordinate)
            state.lastApplied = coordinate
            state.operation = .idle
            if state.connection.isConnected {
                state.notice = "Location command accepted. Check another app to verify its reported location."
            }
        } catch {
            await operationFailed(error)
            throw error
        }
    }

    public func reset() async throws {
        guard !busy else { throw GPSError.busy }
        guard state.connection.isConnected else { throw GPSError.notConnected }
        busy = true
        defer { busy = false }
        state.operation = .resetting
        state.notice = nil
        do {
            try await transport.resetLocation()
            state.lastApplied = nil
            state.operation = .idle
            if state.connection.isConnected {
                state.notice = "Reset command sent. Check Maps to verify your current location."
            }
        } catch {
            await operationFailed(error)
            throw error
        }
    }

    public func disconnect() async throws {
        guard !busy else { throw GPSError.busy }
        busy = true
        generation &+= 1
        defer { busy = false }
        await transport.disconnect()
        state.connection = .disconnected
        state.operation = .idle
        state.notice = "Disconnected. Disconnecting does not reset a previously applied location."
    }

    private func operationFailed(_ error: Error) async {
        guard state.connection.isConnected else { return }
        // A transport error may occur after the device received a request. Its location is unknown.
        state.operation = .failed(error.localizedDescription)
        state.connection = .failed(error.localizedDescription)
        state.notice = "The command was not confirmed. Reconnect and reset to recover. \(error.localizedDescription)"
        await transport.disconnect()
    }

    private func handleTerminalFailure(
        _ failure: String,
        generation callbackGeneration: UInt64,
        handler: (@Sendable (String) -> Void)?
    ) {
        guard callbackGeneration == generation,
              state.connection == .connecting || state.connection.isConnected else { return }
        state.connection = .failed(failure)
        state.operation = .idle
        state.notice = Self.terminalFailureNotice
        handler?(failure)
    }
}
