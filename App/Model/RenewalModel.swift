import Foundation
import Observation
import CryptoKit
import SideSign

@MainActor @Observable
final class RenewalModel {
    static let shared = RenewalModel()
    private typealias PreparedProfile = (data: Data, profile: RenewalProfile)

    var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "signingRefresh.enabled")
            if enabled { RenewalScheduler.schedule() }
            else { RenewalScheduler.cancel() }
        }
    }
    var isSignedIn = false
    var isBusy = false
    var status = "Sign in to renew GPS on this iPhone."
    var verifiedExpiration: Date?
    var verifiedAt: Date?
    var hasPreparedProfile = false
    var verificationRequest: TwoFactorRequest?
    var embeddedExpiration: Date? { try? referenceProfile().expiration }
    var expiration: Date? { verifiedExpiration ?? embeddedExpiration }
    var needsAutomaticRefresh: Bool { enabled && isDue }

    @ObservationIgnored private var verificationContinuation: CheckedContinuation<TwoFactorResponse, Never>?
    @ObservationIgnored private let pending = PendingRenewalStore()
    @ObservationIgnored private var reloadRequest: (
        id: UUID, revision: Int, task: Task<(Bool, Bool), Never>
    )?
    @ObservationIgnored private var stateRevision = 0
    @ObservationIgnored private var lastOutcome = "not attempted"
    // A signed bundle cannot replace its embedded profile while this process is
    // running. Cache both success and failure so UI reads never repeat disk I/O.
    @ObservationIgnored private lazy var embeddedReference: Result<Data, Error> = Result {
        try Self.loadReferenceData()
    }
    @ObservationIgnored private lazy var embeddedReferenceProfile: Result<RenewalProfile, Error> = Result {
        try RenewalProfile(cmsData: referenceData())
    }

    @ObservationIgnored private lazy var embeddedReferenceDigest: String? = (try? referenceData()).map { Self.digest($0) }

    private init() {
        enabled = UserDefaults.standard.bool(forKey: "signingRefresh.enabled")
        if let digest = embeddedReferenceDigest,
           UserDefaults.standard.string(forKey: "signingRefresh.referenceHash") == digest {
            verifiedExpiration = UserDefaults.standard.object(forKey: "signingRefresh.expiration") as? Date
            verifiedAt = UserDefaults.standard.object(forKey: "signingRefresh.verifiedAt") as? Date
        }
    }

    func reload() async {
        // Reading also migrates legacy Keychain accessibility. Do this whenever
        // GPS opens, even if renewal is disabled or the profile is not due yet.
        let request: (id: UUID, revision: Int, task: Task<(Bool, Bool), Never>)
        if let existing = reloadRequest, existing.revision == stateRevision {
            request = existing
        } else {
            let store = pending
            let task = Task {
                async let signedIn = RenewalAppleAccount.shared.hasSession
                let prepared = await Task.detached(priority: .utility) {
                    store.containsProfile()
                }.value
                return (await signedIn, prepared)
            }
            request = (UUID(), stateRevision, task)
            reloadRequest = request
        }
        let (signedIn, prepared) = await request.task.value
        guard reloadRequest?.id == request.id else { return }
        reloadRequest = nil
        guard request.revision == stateRevision else { return }
        isSignedIn = signedIn
        hasPreparedProfile = prepared
    }

    func signIn(email: String, password: String) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        status = "Signing in with Apple…"
        defer { isBusy = false; verificationRequest = nil }
        do {
            try await RenewalAppleAccount.shared.signIn(email: email, password: password) { request in
                await self.waitForVerification(request)
            }
            try Task.checkCancellation()
            isSignedIn = true
            stateRevision &+= 1
            clearAutomaticAttempt()
            enabled = true
            status = "Signed in. Tap Refresh now to verify renewal on this iPhone."
            recordOutcome("signed in")
            await RenewalScheduler.requestNotifications()
            return true
        } catch {
            status = error.localizedDescription
            recordOutcome("sign-in failed", error: error)
            return false
        }
    }

    func answerVerification(_ response: TwoFactorResponse) {
        let continuation = verificationContinuation
        verificationContinuation = nil
        verificationRequest = nil
        continuation?.resume(returning: response)
    }

    private func waitForVerification(_ request: TwoFactorRequest) async -> TwoFactorResponse {
        if Task.isCancelled { return .cancel }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                verificationRequest = request
                verificationContinuation = continuation
            }
        } onCancel: {
            Task { @MainActor in self.answerVerification(.cancel) }
        }
    }

    func signOut() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        enabled = false
        answerVerification(.cancel)
        do {
            try await RenewalAppleAccount.shared.signOut()
            try pending.clear()
            hasPreparedProfile = false
            isSignedIn = false
            stateRevision &+= 1
            clearAutomaticAttempt()
            status = "Signed out. The installed GPS profile remains in place."
            recordOutcome("signed out")
        } catch { status = error.localizedDescription }
    }

    func refresh(force: Bool = true) async throws -> String {
        guard !isBusy else { throw RenewalOperationError.busy }
        if !force && !isDue { return "GPS does not need refreshing yet." }
        isBusy = true
        defer { isBusy = false }
        do {
            let configuration = try configuration()
            let candidate = try await prepare(configuration: configuration)
            return try await install(configuration: configuration, validatedCandidate: candidate)
        } catch {
            status = error.localizedDescription
            recordOutcome("refresh failed", error: error)
            throw error
        }
    }

    /// Download while internet is available; installation can then run with cellular off.
    func prepareOnly(force: Bool = true) async throws -> String {
        guard !isBusy else { throw RenewalOperationError.busy }
        if !force && !isDue { return "GPS does not need refreshing yet." }
        isBusy = true
        defer { isBusy = false }
        do {
            _ = try await prepare(configuration: configuration())
            status = "Profile ready. Keep LocalDevVPN on, turn cellular off if needed, then install the prepared refresh."
            return status
        } catch { status = error.localizedDescription; recordOutcome("prepare failed", error: error); throw error }
    }

    func installPrepared() async throws -> String {
        guard !isBusy else { throw RenewalOperationError.busy }
        isBusy = true
        defer { isBusy = false }
        do { return try await install(configuration: configuration()) }
        catch { status = error.localizedDescription; recordOutcome("install failed", error: error); throw error }
    }

    func runAutomatically(throttle: Bool) async -> Bool {
        guard enabled, isDue else { return true }
        guard !isBusy else { return false }
        let configuration: SetupConfiguration
        do { configuration = try self.configuration() }
        catch {
            status = error.localizedDescription
            recordOutcome("refresh failed", error: error)
            return false
        }
        let attemptKey = await automaticAttemptKey(configuration: configuration)
        let persistedAttempt = UserDefaults.standard.object(forKey: "signingRefresh.lastAutomaticAttempt") as? Date
        let persistedKey = UserDefaults.standard.string(forKey: "signingRefresh.automaticAttemptKey")
        if persistedKey != attemptKey { clearAutomaticAttempt() }
        let previousAttempt = persistedKey == attemptKey ? persistedAttempt : nil
        let currentTime = Date.now
        if throttle, let previousAttempt,
           currentTime.timeIntervalSince(previousAttempt) < 6 * 3600 { return true }
        isBusy = true
        defer { isBusy = false }
        do {
            let stored = try pending.load()
            UserDefaults.standard.set(currentTime, forKey: "signingRefresh.lastAutomaticAttempt")
            UserDefaults.standard.set(attemptKey, forKey: "signingRefresh.automaticAttemptKey")
            let candidate = try await automaticCandidate(stored: stored, configuration: configuration, at: currentTime)
            _ = try await install(configuration: configuration, validatedCandidate: candidate)
            return true
        } catch {
            status = error.localizedDescription
            recordOutcome("refresh failed", error: error)
            if let expiration, expiration.timeIntervalSinceNow < 48 * 3600 {
                await RenewalScheduler.notifyFailure()
            }
            return false
        }
    }

    private var isDue: Bool {
        guard let expiration else { return true }
        return expiration.timeIntervalSinceNow <= RenewalSchedule.leadTime
    }

    private func prepare(configuration: SetupConfiguration, minimumExpiration: Date? = nil) async throws -> PreparedProfile {
        status = "Requesting a new GPS profile from Apple…"
        recordOutcome("prepare started")
        let referenceData = try referenceData()
        let reference = try referenceProfile()
        let data = try await RenewalAppleAccount.shared.fetchProfile(
            referenceData: referenceData, deviceID: configuration.device.identifier)
        try Task.checkCancellation()
        let profile = try RenewalProfile(cmsData: data).validatedCandidate(
            reference: reference, deviceID: configuration.device.identifier, now: .now,
            minimumExpiration: minimumExpiration ?? verifiedExpiration)
        try pending.save(data)
        hasPreparedProfile = true
        stateRevision &+= 1
        recordOutcome("profile prepared")
        return (data, profile)
    }

    private func install(
        configuration: SetupConfiguration,
        validatedCandidate: PreparedProfile? = nil
    ) async throws -> String {
        let data: Data
        let profile: RenewalProfile
        if let validatedCandidate {
            (data, profile) = validatedCandidate
            let now = Date.now
            guard profile.creation <= now, now < profile.expiration else {
                throw RenewalProfileError.notCurrentlyValid
            }
        } else {
            guard let storedData = try pending.load() else { throw RenewalOperationError.noPreparedProfile }
            data = storedData
            profile = try RenewalProfile(cmsData: data).validatedCandidate(
                reference: referenceProfile(), deviceID: configuration.device.identifier,
                now: .now, minimumExpiration: verifiedExpiration)
        }
        _ = try referenceData()
        try Task.checkCancellation()
        status = "Installing and checking the GPS profile on this iPhone…"
        recordOutcome("install started")
        try await NativeProfileTransport.shared.install(profile: data, configuration: configuration)
        // Native reports success only after iOS accepts and returns the exact profile.
        verifiedExpiration = profile.expiration
        stateRevision &+= 1
        clearAutomaticAttempt()
        verifiedAt = .now
        if let digest = embeddedReferenceDigest {
            UserDefaults.standard.set(digest, forKey: "signingRefresh.referenceHash")
        }
        UserDefaults.standard.set(profile.expiration, forKey: "signingRefresh.expiration")
        UserDefaults.standard.set(verifiedAt, forKey: "signingRefresh.verifiedAt")
        // An optional Keychain cleanup cannot undo iOS's verified installation.
        do {
            try pending.clear()
            hasPreparedProfile = false
        } catch {
            hasPreparedProfile = pending.containsProfile()
        }
        status = "Refreshed. iOS confirmed the installed profile expires \(profile.expiration.formatted(date: .abbreviated, time: .shortened))."
        recordOutcome("installed and verified")
        RenewalScheduler.schedule(replacingPending: true)
        return status
    }

    private func automaticAttemptKey(configuration: SetupConfiguration) async -> String {
        // Served from the account actor's cache, so no extra Keychain read or JSON decode.
        let account = await RenewalAppleAccount.shared.attemptAccountKey
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let setup = (try? encoder.encode(configuration)) ?? Data()
        let reference = (try? referenceData()) ?? Data()
        var material = Data(account.utf8)
        material.append(setup)
        material.append(reference)
        return Self.digest(material)
    }

    private func clearAutomaticAttempt() {
        UserDefaults.standard.removeObject(forKey: "signingRefresh.lastAutomaticAttempt")
        UserDefaults.standard.removeObject(forKey: "signingRefresh.automaticAttemptKey")
    }

    private func automaticCandidate(stored: Data?, configuration: SetupConfiguration, at date: Date) async throws -> PreparedProfile {
        let minimumExpiration = max(verifiedExpiration ?? .distantPast, date.addingTimeInterval(RenewalSchedule.leadTime))
        if let data = stored {
            let reference = try referenceProfile()
            do {
                let profile = try RenewalProfile(cmsData: data).validatedCandidate(
                    reference: reference, deviceID: configuration.device.identifier,
                    now: date, minimumExpiration: minimumExpiration)
                return (data, profile)
            } catch {
                try? pending.clear()
                hasPreparedProfile = false
                stateRevision &+= 1
            }
        }
        return try await prepare(configuration: configuration, minimumExpiration: minimumExpiration)
    }

    private func referenceData() throws -> Data {
        try embeddedReference.get()
    }

    private static func loadReferenceData() throws -> Data {
        guard Bundle.main.bundleIdentifier == "app.gps.reconstruction",
              let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") else {
            throw RenewalOperationError.noEmbeddedProfile
        }
        let data = try Data(contentsOf: url)
        guard data.count <= RenewalProfile.maximumCMSSize else { throw RenewalOperationError.noEmbeddedProfile }
        return data
    }

    private func referenceProfile() throws -> RenewalProfile {
        try embeddedReferenceProfile.get()
    }

    private func configuration() throws -> SetupConfiguration {
        guard let data = try SetupKeychain().load() else { throw GPSError.setupRequired }
        return try SetupConfiguration.decode(data)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func failureReason(_ error: Error?) -> String? {
        switch error {
        case nil: nil
        case let error as RenewalAccountError: error.rawValue
        case let error as AppleSignInResponseError: error.diagnostic
        case let error?: "\((error as NSError).domain) \((error as NSError).code)"
        }
    }

    private func recordOutcome(_ outcome: String, error: Error? = nil) {
        lastOutcome = outcome
        struct Diagnostic: Encodable {
            let recordedAt: Date
            let outcome: String
            let automaticEnabled: Bool
            let signedIn: Bool
            let prepared: Bool
            let verifiedExpiration: Date?
            let verifiedAt: Date?
            let failureReason: String?
        }
        let diagnostic = Diagnostic(recordedAt: .now, outcome: lastOutcome,
                                    automaticEnabled: enabled, signedIn: isSignedIn,
                                    prepared: hasPreparedProfile,
                                    verifiedExpiration: verifiedExpiration, verifiedAt: verifiedAt,
                                    failureReason: Self.failureReason(error))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(diagnostic) else { return }
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GPSRenewal", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Fixed outcomes, error codes, and dates only; no account, profile,
        // device, or raw server error payloads.
        try? data.write(to: directory.appendingPathComponent("renewal-status.json"),
                        options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

enum RenewalOperationError: LocalizedError {
    case busy, noPreparedProfile, noEmbeddedProfile, keychain, disabled
    var errorDescription: String? {
        switch self {
        case .busy: "A signing operation is already running."
        case .noPreparedProfile: "Prepare a refresh while connected to the internet first."
        case .noEmbeddedProfile: "This build has no usable GPS signing profile. Install a signed device build."
        case .keychain: "The prepared refresh is unavailable. Open GPS once while unlocked after updating, and unlock once after each restart."
        case .disabled: "Enable automatic refresh in GPS → App Access first."
        }
    }
}

private struct PendingRenewalStore: Sendable {
    private let item = BackgroundKeychainItem(
        service: "app.gps.reconstruction.renewal-state", account: "prepared-profile")

    func load() throws -> Data? {
        do { return try item.load() }
        catch { throw RenewalOperationError.keychain }
    }

    func containsProfile() -> Bool {
        // Presence only: avoids reading the secret bytes on every reload.
        // Size is enforced on save and when the profile is actually loaded.
        (try? item.exists()) ?? false
    }

    func save(_ data: Data) throws {
        do { try item.save(data) }
        catch { throw RenewalOperationError.keychain }
    }

    func clear() throws {
        do { try item.delete() }
        catch { throw RenewalOperationError.keychain }
    }
}
