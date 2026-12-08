import Foundation
import Testing
@testable import GPSCore

@Test func resetReadbackRequiresFreshAccurateKnownSource() {
    let sentAt = Date(timeIntervalSince1970: 1_000)
    let observedAt = sentAt.addingTimeInterval(3)
    let fresh = sentAt.addingTimeInterval(1)
    #expect(ResetReadback.isFreshNonSimulated(sampleTime: fresh, horizontalAccuracy: 25,
        sourceIsSimulated: false, resetSentAt: sentAt, observedAt: observedAt))
    for source in [Optional<Bool>.none, .some(true)] {
        #expect(!ResetReadback.isFreshNonSimulated(sampleTime: fresh, horizontalAccuracy: 25,
            sourceIsSimulated: source, resetSentAt: sentAt, observedAt: observedAt))
    }
    for time in [sentAt.addingTimeInterval(-1), sentAt, observedAt.addingTimeInterval(3)] {
        #expect(!ResetReadback.isFreshNonSimulated(sampleTime: time, horizontalAccuracy: 25,
            sourceIsSimulated: false, resetSentAt: sentAt, observedAt: observedAt))
    }
    #expect(!ResetReadback.isFreshNonSimulated(sampleTime: fresh, horizontalAccuracy: 25,
        sourceIsSimulated: false, resetSentAt: sentAt, observedAt: sentAt.addingTimeInterval(10)))
    for accuracy in [-1, .infinity, 1_001] {
        #expect(!ResetReadback.isFreshNonSimulated(sampleTime: fresh, horizontalAccuracy: accuracy,
            sourceIsSimulated: false, resetSentAt: sentAt, observedAt: observedAt))
    }
}

@Test func coordinateBoundsAndNonfiniteValues() throws {
    for coordinate in [Coordinate(latitude: -90, longitude: -180), Coordinate(latitude: 90, longitude: 180),
                       Coordinate(latitude: 0, longitude: 0)] {
        #expect(try coordinate.validated() == coordinate)
    }
    for coordinate in [Coordinate(latitude: 90.001, longitude: 0), Coordinate(latitude: 0, longitude: -180.001),
                       Coordinate(latitude: .nan, longitude: 0), Coordinate(latitude: 0, longitude: .infinity)] {
        #expect(throws: GPSError.invalidCoordinate) { try coordinate.validated() }
    }
}

@Test func setupRejectsMissingPinMalformedIdentityAndRemoteDestination() throws {
    let valid = setupFixture()
    #expect(try SetupConfiguration.decode(valid.encoded()) == valid)
    var noPin = valid
    noPin.pairing.peerPublicKey = ""
    #expect(throws: GPSError.self) { try noPin.validated() }
    var missingPeer = valid
    missingPeer.pairing.peerIdentifier = ""
    #expect(throws: GPSError.self) { try missingPeer.validated() }
    var publicHost = valid
    publicHost.transport.host = "8.8.8.8"
    #expect(throws: GPSError.self) { try publicHost.validated() }
    publicHost.transport.host = "attacker.example"
    #expect(throws: GPSError.self) { try publicHost.validated() }
    #expect(throws: GPSError.self) { try SetupConfiguration.decode(Data(repeating: 32, count: 65_537)) }
    #expect(throws: GPSError.self) { try SetupConfiguration.decode(Data("{}".utf8)) }
    var unsupported = valid
    unsupported.version = 2
    #expect(throws: GPSError.self) { try unsupported.validated() }
}

@Test func disconnectedOrInvalidCommandsNeverReachTransport() async throws {
    let transport = TestTransport()
    let session = LocationSession(transport: transport)
    await #expect(throws: GPSError.notConnected) { try await session.apply(Coordinate(latitude: 1, longitude: 2)) }
    try await session.connect(configuration: setupFixture())
    await #expect(throws: GPSError.invalidCoordinate) { try await session.apply(Coordinate(latitude: 100, longitude: 0)) }
    let count = await transport.setCalls
    #expect(count == 0)
}

@Test func setupAcceptsOnlyWellFormedLocalAddressLiterals() throws {
    for host in ["10.7.1.1", "192.168.0.1", "172.16.0.2", "127.0.0.1", "::1", "fd00::1", "fe80::1"] {
        var setup = setupFixture()
        setup.transport.host = host
        #expect(try setup.validated() == setup)
    }
    for host in ["fd::::1", "fc:1", "fe80:invalid", "2001:4860:4860::8888", "10.7.1.1/32", "10.7.1.1\u{0000}.example", "010.0.0.1", "+10.0.0.1"] {
        var setup = setupFixture()
        setup.transport.host = host
        #expect(throws: GPSError.self) { try setup.validated() }
    }
}

@Test func optionalMinimizedLockdownRecordSurvivesRoundTripAndAddressChange() throws {
    let legacy = setupFixture()
    #expect(legacy.lockdown == nil)
    #expect(try SetupConfiguration.decode(legacy.encoded()).lockdown == nil)

    var setup = legacy
    setup.lockdown = .init(pairingRecord: try lockdownFixture())
    #expect(try SetupConfiguration.decode(setup.encoded()) == setup)
    let originalRecord = setup.lockdown?.pairingRecord
    setup.transport.host = "10.7.1.1"
    let edited = try SetupConfiguration.decode(setup.encoded())
    #expect(edited.transport.host == "10.7.1.1")
    #expect(edited.lockdown?.pairingRecord == originalRecord)
}

@Test func minimizedLockdownRecordRejectsWrongIdentityMissingFieldsAndExtraSecrets() throws {
    var setup = setupFixture()
    let invalidRecords = try [
        lockdownFixture { $0["UDID"] = "other-device" },
        lockdownFixture { $0.removeValue(forKey: "HostPrivateKey") },
        lockdownFixture { $0["DeviceCertificate"] = Data() },
        lockdownFixture { $0["HostID"] = "  " },
        lockdownFixture { $0["SystemBUID"] = "" },
        lockdownFixture { $0["RootPrivateKey"] = Data([1]) },
        lockdownFixture { $0.removeValue(forKey: "RootPrivateKey") },
        lockdownFixture { $0.removeValue(forKey: "WiFiMACAddress") },
        lockdownFixture { $0["EscrowBag"] = Data([1]) }
    ]
    for record in invalidRecords {
        setup.lockdown = .init(pairingRecord: record)
        #expect(throws: GPSError.self) { try setup.validated() }
    }
}

@Test func minimizedLockdownRecordRejectsMalformedAndOversizedData() throws {
    var setup = setupFixture()
    for record in ["not base64", Data([0xAA]).base64EncodedString(),
                   Data(repeating: 0xAA, count: 32_769).base64EncodedString()] {
        setup.lockdown = .init(pairingRecord: record)
        #expect(throws: GPSError.self) { try setup.validated() }
    }
}

@Test func failedApplyIsNeverReportedAsAccepted() async throws {
    let transport = TestTransport()
    let session = LocationSession(transport: transport)
    try await session.connect(configuration: setupFixture())
    await transport.failNextSet()
    await #expect(throws: GPSError.transport("Test connection interrupted")) {
        try await session.apply(Coordinate(latitude: 1, longitude: 2))
    }
    let snapshot = await session.snapshot()
    #expect(snapshot.lastApplied == nil)
    #expect(!snapshot.connection.isConnected)
    #expect(snapshot.notice?.contains("not confirmed") == true)
}

@Test func resetOnlyClearsAcceptedLocationAfterSuccessfulSend() async throws {
    let transport = TestTransport()
    let session = LocationSession(transport: transport)
    let coordinate = Coordinate(latitude: 1, longitude: 2)
    try await session.connect(configuration: setupFixture())
    try await session.apply(coordinate)
    await transport.failNextReset()
    await #expect(throws: GPSError.transport("Test reset interrupted")) { try await session.reset() }
    let failed = await session.snapshot()
    #expect(failed.lastApplied == coordinate)
    #expect(!failed.connection.isConnected)
    try await session.connect(configuration: setupFixture())
    try await session.reset()
    let succeeded = await session.snapshot()
    #expect(succeeded.lastApplied == nil)
    #expect(succeeded.connection.isConnected)
}

@Test func concurrentResetCannotOvertakePendingApply() async throws {
    let transport = TestTransport()
    let session = LocationSession(transport: transport)
    try await session.connect(configuration: setupFixture())
    await transport.holdNextSet()
    let coordinate = Coordinate(latitude: 10, longitude: 20)
    let apply = Task { try await session.apply(coordinate) }
    await transport.waitForHeldSet()
    let pending = await session.snapshot()
    #expect(pending.lastApplied == nil)
    #expect(pending.operation == .applying)
    await #expect(throws: GPSError.busy) { try await session.reset() }
    let resets = await transport.resetCalls
    #expect(resets == 0)
    await transport.releaseSet()
    try await apply.value
    let completed = await session.snapshot()
    #expect(completed.lastApplied == coordinate)
}

@Test func disconnectDoesNotPretendToResetDevice() async throws {
    let transport = TestTransport()
    let session = LocationSession(transport: transport)
    let coordinate = Coordinate(latitude: 1, longitude: 2)
    try await session.connect(configuration: setupFixture())
    try await session.apply(coordinate)
    try await session.disconnect()
    let state = await session.snapshot()
    #expect(state.lastApplied == coordinate)
    #expect(state.connection == .disconnected)
    let resets = await transport.resetCalls
    #expect(resets == 0)
}

@Test func terminalFailureIsGenerationScopedAndKeepsLastAcceptedLocation() async throws {
    let transport = TestTransport()
    let session = LocationSession(transport: transport)
    let coordinate = Coordinate(latitude: 1, longitude: 2)
    try await session.connect(configuration: setupFixture())
    try await session.apply(coordinate)
    let oldGeneration = await transport.handlerCount - 1
    try await session.connect(configuration: setupFixture())
    await transport.emitTerminalFailure(at: oldGeneration, message: "old heartbeat")
    for _ in 0..<5 { await Task.yield() }
    let afterOldFailure = await session.snapshot()
    #expect(afterOldFailure.connection.isConnected)

    let currentGeneration = await transport.handlerCount - 1
    await transport.emitTerminalFailure(at: currentGeneration, message: "heartbeat lost")
    for _ in 0..<5 { await Task.yield() }
    let failed = await session.snapshot()
    #expect(failed.connection == .failed("heartbeat lost"))
    #expect(failed.lastApplied == coordinate)
    #expect(failed.notice?.contains("no reset was confirmed") == true)
}

@Test func connectUsesItsAttemptSpecificTerminalFailureHandler() async throws {
    let transport = TestTransport()
    let session = LocationSession(transport: transport)
    let (stream, continuation) = AsyncStream<String>.makeStream()
    try await session.connect(configuration: setupFixture()) { failure in
        continuation.yield(failure)
    }
    let timeout = Task {
        try? await Task.sleep(for: .seconds(2))
        continuation.finish()
    }
    defer { timeout.cancel() }

    await transport.emitTerminalFailure(at: 0, message: "attempt ended")
    var iterator = stream.makeAsyncIterator()
    let event = await iterator.next()
    #expect(event == "attempt ended")
    #expect((await session.snapshot()).connection == .failed("attempt ended"))
}

@Test func terminalFailureWinsOverAnInFlightSetResult() async throws {
    for shouldFail in [false, true] {
        let transport = TestTransport()
        let session = LocationSession(transport: transport)
        let coordinate = Coordinate(latitude: 3, longitude: 4)
        try await session.connect(configuration: setupFixture())
        await transport.holdNextSet(failAfterRelease: shouldFail)
        let apply = Task { try await session.apply(coordinate) }
        await transport.waitForHeldSet()
        await transport.emitTerminalFailure(at: 0, message: "heartbeat lost")
        for _ in 0..<100 {
            if !(await session.snapshot()).connection.isConnected { break }
            await Task.yield()
        }
        await transport.releaseSet()
        if shouldFail {
            await #expect(throws: GPSError.transport("Test connection interrupted")) { try await apply.value }
        } else {
            try await apply.value
        }
        let result = await session.snapshot()
        #expect(result.connection == .failed("heartbeat lost"))
        #expect(result.notice?.contains("Reconnect to continue") == true)
        #expect(result.lastApplied == (shouldFail ? nil : coordinate))
    }
}

@Test func workerExitDuringConnectCannotPublishAConnectedSession() async throws {
    let (reported, report) = AsyncStream<Void>.makeStream()
    let (release, resumeConnect) = AsyncStream<Void>.makeStream()
    let transport = TestTransport(duringConnect: { handler in
        handler("worker exited during connect")
        report.finish()
        for await _ in release {}
    })
    let session = LocationSession(transport: transport)
    let connect = Task { try await session.connect(configuration: setupFixture()) }
    for await _ in reported {}
    let deadline = ContinuousClock.now + .seconds(2)
    while await session.snapshot().connection == .connecting, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(1))
    }
    resumeConnect.finish()
    await #expect(throws: GPSError.transport("worker exited during connect")) { try await connect.value }
    #expect(await session.snapshot().connection == .failed("worker exited during connect"))
}

private func setupFixture() -> SetupConfiguration {
    SetupConfiguration(createdAt: "2026-09-25T00:00:00Z",
        device: .init(identifier: "test-device", name: "Test iPhone"),
        transport: .init(host: "10.7.0.1", port: 49_152),
        pairing: .init(identifier: "test-host", privateKey: Data(repeating: 1, count: 32).base64EncodedString(),
                       publicKey: Data(repeating: 2, count: 32).base64EncodedString(),
                       peerIdentifier: "test-peer-account", peerPublicKey: Data(repeating: 3, count: 32).base64EncodedString()))
}

private func lockdownFixture(_ edit: (inout [String: Any]) -> Void = { _ in }) throws -> String {
    var record: [String: Any] = [
        "UDID": "test-device",
        "DeviceCertificate": Data([1]),
        "HostCertificate": Data([2]),
        "HostPrivateKey": Data([3]),
        "RootCertificate": Data([4]),
        "HostID": "test-host",
        "SystemBUID": "test-system",
        "RootPrivateKey": Data(),
        "WiFiMACAddress": ""
    ]
    edit(&record)
    return try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
        .base64EncodedString()
}

private actor TestTransport: LocationTransport {
    private let duringConnect: (@Sendable (@Sendable (String) -> Void) async -> Void)?
    var setCalls = 0
    var resetCalls = 0
    private var rejectSet = false
    private var rejectHeldSet = false
    private var rejectReset = false
    private var shouldHold = false
    private var setContinuation: CheckedContinuation<Void, Never>?
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var terminalFailureHandlers: [@Sendable (String) -> Void] = []

    init(duringConnect: (@Sendable (@Sendable (String) -> Void) async -> Void)? = nil) {
        self.duringConnect = duringConnect
    }

    func connect(configuration: SetupConfiguration) async throws {
        if let duringConnect, let handler = terminalFailureHandlers.last { await duringConnect(handler) }
    }
    func disconnect() async { }
    func setTerminalFailureHandler(_ handler: @escaping @Sendable (String) -> Void) async {
        terminalFailureHandlers.append(handler)
    }
    var handlerCount: Int { terminalFailureHandlers.count }
    func emitTerminalFailure(at index: Int, message: String) {
        terminalFailureHandlers[index](message)
    }
    func failNextSet() { rejectSet = true }
    func failNextReset() { rejectReset = true }
    func holdNextSet(failAfterRelease: Bool = false) {
        shouldHold = true
        rejectHeldSet = failAfterRelease
    }

    func setLocation(_ coordinate: Coordinate) async throws {
        setCalls += 1
        if rejectSet { rejectSet = false; throw GPSError.transport("Test connection interrupted") }
        if shouldHold {
            shouldHold = false
            await withCheckedContinuation { continuation in
                setContinuation = continuation
                enteredContinuation?.resume()
                enteredContinuation = nil
            }
            if rejectHeldSet {
                rejectHeldSet = false
                throw GPSError.transport("Test connection interrupted")
            }
        }
    }

    func resetLocation() async throws {
        resetCalls += 1
        if rejectReset { rejectReset = false; throw GPSError.transport("Test reset interrupted") }
    }

    func waitForHeldSet() async {
        if setContinuation != nil { return }
        await withCheckedContinuation { enteredContinuation = $0 }
    }

    func releaseSet() {
        setContinuation?.resume()
        setContinuation = nil
    }
}
