import Foundation
import SideSign
import AnisetteKit

enum RenewalAccountError: String, Error, LocalizedError, Sendable {
    case signInRequired
    case authenticationFailed
    case incorrectCredentials
    case signInConnectionFailed
    case signInRateLimited
    case developerAccountActionRequired
    case verificationFailed
    case secureStorageUnavailable
    case localAnisetteUnavailable
    case portalUnavailable
    case wrongApp
    case wrongTeam
    case missingAppID
    case appIDLimitReached
    case signingCertificateUnavailable
    case deviceNotProvisioned
    case profileUnchanged

    var errorDescription: String? {
        switch self {
        case .signInRequired:
            return "Sign in to the matching Apple development account to renew this app."
        case .authenticationFailed:
            return "GPS could not finish signing in with Apple. Check developer.apple.com/account in Safari, then try again in GPS."
        case .incorrectCredentials:
            return "Apple did not accept this email or password. Use the Apple Account that signed GPS."
        case .signInConnectionFailed:
            return "GPS could not reach Apple's sign-in service. Check your connection and try again."
        case .signInRateLimited:
            return "Apple is temporarily limiting sign-in or verification attempts. Wait before trying again."
        case .developerAccountActionRequired:
            return "Apple needs you to review your account. Open developer.apple.com/account in Safari, then return to GPS."
        case .verificationFailed:
            return "Apple's verification step could not be completed. Start sign-in again and enter a code when GPS asks for one."
        case .secureStorageUnavailable:
            return "The saved renewal account is unavailable. Open GPS once while unlocked after updating, and unlock once after each restart."
        case .localAnisetteUnavailable:
            return "GPS could not set up this iPhone with Apple's sign-in service. Check your connection and try again."
        case .portalUnavailable:
            return "Apple's developer service did not complete the renewal. Try again later."
        case .wrongApp:
            return "The embedded profile does not belong to GPS Rebuilt."
        case .wrongTeam:
            return "The signed-in Apple account does not own this app's development team."
        case .missingAppID:
            return "Apple did not return GPS's App ID after a registration attempt. Try again or sign in again in GPS."
        case .appIDLimitReached:
            return "Apple's App ID registration limit is full. Wait for an existing registration to expire, then retry GPS refresh."
        case .signingCertificateUnavailable:
            return "The certificate that signed this app is unavailable for renewal."
        case .deviceNotProvisioned:
            return "Apple did not include this iPhone in the renewed profile."
        case .profileUnchanged:
            return "Apple returned a profile without a later expiration date."
        }
    }
}

struct AppleSignInResponseError: LocalizedError {
    let step: DeveloperSignInFailure.Step?
    let detail: String

    /// Fixed step names and numeric codes only, safe for the local status file.
    var diagnostic: String { "\(step?.rawValue ?? "exchange"): \(detail)" }

    var errorDescription: String? {
        let action = switch step {
        case .start: "starting sign-in"
        case .passwordCheck: "checking sign-in with Apple"
        case .verification: "requesting or verifying a code"
        case .session: "opening the Apple session"
        case .developerAccount: "loading the Apple Developer account"
        case nil: "completing the sign-in exchange"
        }
        return "GPS stopped while \(action) (\(detail))."
    }
}

private func renewalSignInError(_ error: any Error) -> any Error {
    let failure = error as? DeveloperSignInFailure
    let underlying = failure?.underlyingError ?? error
    // Report fixed descriptions, protocol field names, and numeric codes.
    // Never display Apple's raw responses or account data.
    let detail: String
    switch underlying {
    case is CancellationError, DeveloperPortalError.userCancelled:
        return CancellationError()
    case DeveloperPortalError.incorrectCredentials:
        return RenewalAccountError.incorrectCredentials
    case DeveloperPortalError.accountRepairRequired, DeveloperPortalError.appSpecificPasswordRequired:
        return RenewalAccountError.developerAccountActionRequired
    case DeveloperPortalError.tooManyAttempts:
        return RenewalAccountError.signInRateLimited
    case DeveloperPortalError.requiresTwoFactorAuthentication, DeveloperPortalError.incorrectVerificationCode,
         DeveloperPortalError.invalid2FAResponse:
        return RenewalAccountError.verificationFailed
    case let error as URLError:
        return error.code == .cancelled ? CancellationError() : RenewalAccountError.signInConnectionFailed
    case ServerError.underlyingError(let code, _):
        switch code {
        case GrandSlamAuthErrorCodes.tooManyCodesRequested, GrandSlamAuthErrorCodes.tooManyAttempts,
             GrandSlamAuthErrorCodes.rateLimited:
            return RenewalAccountError.signInRateLimited
        default:
            detail = "Apple code \(code)"
        }
    case ServerError.missingKey(let key, _):
        let publicFields = ["spd", "M2", "adsid", "GsIdmsToken", "sk", "c", "Status", "et"]
        detail = publicFields.contains(key) ? "missing Apple response field \(key)" : "incomplete Apple response"
    case ServerError.badServerResponse(let reason, _):
        switch reason {
        case "Auth init response missing c/s/i/B parameters":
            detail = "incomplete initial Apple sign-in response"
        case "Missing developer account information":
            detail = "Apple response had no developer account information"
        default:
            detail = "unexpected Apple response"
        }
    case ServerError.invalidResponseFormat:
        detail = "unreadable Apple response"
    case DeveloperPortalError.authenticationHandshakeFailed(let reason):
        detail = reason == "Server verification proof (M2) mismatch"
            ? "Apple's sign-in proof did not match"
            : "sign-in exchange failed"
    default:
        detail = "error \((underlying as NSError).code)"
    }
    return AppleSignInResponseError(step: failure?.step, detail: detail)
}

private final class AppleRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              host == "apple.com" || host.hasSuffix(".apple.com") else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

extension AppID: RenewalAppIDRecord {}

/// Renews this installed app, restoring its exact App ID if the portal no longer
/// lists it. The embedded profile pins the team, device, and signing certificate.
actor RenewalAppleAccount {
    static let shared = RenewalAppleAccount()

    private static let xcodeVersion = "27.0 (27A266a)"

    // Apple stopped completing device provisioning for the Android ADI libraries
    // GPS ran on the iPhone (HTTP 401 at finishMachineProvisioning, December 2026).
    // SideStore's Mac-backed anisette v3 server runs ADI on a real Mac instead. The
    // iPhone still exchanges provisioning messages and signs in with Apple directly;
    // the server receives the device identifier and provisioning data, never the
    // Apple Account password or session.
    private static let anisetteServer = URL(string: "https://new.ani.sidestore.io")!
    // Apple's sign-in edge returns HTTP 503 for "macOS;" since November 2026, and
    // the server's default 10.12.6 identity gets -22410. SideStore users confirmed
    // this identity with Mac-backed servers.
    private static let clientInfo = "<MacBookPro13,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    private static let userAgent = "akd/1.0 CFNetwork/811.5.4 Darwin/16.7.0"
    /// Provisioning is bound to the server and identity it was created with.
    private static let anisetteIdentity = "\(anisetteServer.absoluteString) \(clientInfo)"

    private let portal: DeveloperPortal
    private var sessionGeneration = 0

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        let session = URLSession(configuration: configuration,
                                 delegate: AppleRedirectGuard(),
                                 delegateQueue: nil)
        portal = DeveloperPortal(session: session)
    }

    /// Result of the last successful Keychain read. A failed read is never
    /// stored, and every credential save or delete clears it. Session expiry is
    /// re-evaluated against the clock on each call.
    private var cachedSession: (expiration: Date?, present: Bool, email: String?)?

    /// The first read per process also migrates legacy Keychain accessibility.
    private func cachedOrLoad() -> (expiration: Date?, present: Bool, email: String?)? {
        if let cachedSession { return cachedSession }
        let loaded: RenewalCredentialState?
        do { loaded = try RenewalCredentials.load() } catch { return nil }
        let session = loaded?.authSession?.session
        let entry = (expiration: session?.expirationDate, present: session != nil, email: loaded?.email)
        cachedSession = entry
        return entry
    }

    var hasSession: Bool {
        guard let entry = cachedOrLoad(), entry.present else { return false }
        guard let expiration = entry.expiration else { return true }
        return Date() < expiration
    }

    /// Lowercased account email (or a fixed placeholder) for the automatic-attempt key.
    var attemptAccountKey: String {
        guard let entry = cachedOrLoad() else { return "account-unavailable" }
        return entry.email?.lowercased() ?? "no-account"
    }

    func signOut() throws {
        sessionGeneration += 1
        cachedSession = nil
        try RenewalCredentials.delete()
    }

    func signIn(
        email: String,
        password: String,
        verification: @escaping @Sendable (TwoFactorRequest) async throws -> TwoFactorResponse
    ) async throws {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, !password.isEmpty else {
            throw RenewalAccountError.authenticationFailed
        }
        sessionGeneration += 1
        let generation = sessionGeneration

        var state = try RenewalCredentials.load() ?? RenewalCredentialState()

        let anisette: AnisetteData
        do {
            let (data, updatedState) = try await freshAnisette(for: state)
            try checkGeneration(generation)
            state = updatedState
            cachedSession = nil // no suspension point until the save returns
            try RenewalCredentials.save(state)
            anisette = data
        } catch let error as AnisetteSetupError {
            throw AppleSignInResponseError(step: .start, detail: "device setup: \(error.detail)")
        }

        let authenticated: AuthSession
        do {
            authenticated = try await portal.authenticate(
                appleID: trimmedEmail,
                password: password,
                anisetteData: anisette,
                xcodeVersion: Self.xcodeVersion,
                accountRepairHandler: { _, _ in .cancel },
                verificationHandler: verification
            )
        } catch {
            throw renewalSignInError(error)
        }

        guard generation == sessionGeneration else { throw CancellationError() }
        try Task.checkCancellation()
        state.email = trimmedEmail
        state.authSession = authenticated
        cachedSession = nil // no suspension point until the save returns
        try RenewalCredentials.save(state)
    }

    /// Returns raw profile bytes. The caller validates them again before device installation.
    func fetchProfile(referenceData: Data, deviceID: String) async throws -> Data {
        let generation = sessionGeneration
        let reference: ProvisioningProfile
        do {
            reference = try ProvisioningProfile(data: referenceData)
        } catch {
            throw RenewalAccountError.wrongApp
        }
        guard reference.bundleIdentifier == RenewalProfile.rebuiltBundleIdentifier,
              reference.bundleIdentifier == Bundle.main.bundleIdentifier else {
            throw RenewalAccountError.wrongApp
        }
        guard !deviceID.isEmpty, reference.deviceIDs.contains(deviceID) else {
            throw RenewalAccountError.deviceNotProvisioned
        }

        var state = try RenewalCredentials.load() ?? RenewalCredentialState()
        guard let saved = state.authSession, saved.session.isValid else {
            throw RenewalAccountError.signInRequired
        }
        let anisette: AnisetteData
        do {
            let (data, updatedState) = try await freshAnisette(for: state)
            anisette = data
            state = updatedState
        } catch is AnisetteSetupError {
            throw RenewalAccountError.localAnisetteUnavailable
        }
        guard generation == sessionGeneration else { throw CancellationError() }
        try Task.checkCancellation()

        let old = saved.session
        let session = Session(
            dsid: old.dsid,
            authToken: old.authToken,
            anisetteData: anisette,
            xcodeVersion: old.xcodeVersion,
            machinePassword: old.machinePassword,
            creationDate: old.creationDate,
            expirationDate: old.expirationDate,
            timeToLive: old.timeToLive
        )
        state.authSession = AuthSession(account: saved.account, session: session)
        cachedSession = nil // no suspension point until the save returns
        try RenewalCredentials.save(state)

        let account: Account
        do {
            account = try await portal.fetchAccount(session: session)
        } catch DeveloperPortalError.incorrectCredentials {
            throw RenewalAccountError.signInRequired
        } catch {
            throw RenewalAccountError.portalUnavailable
        }
        guard account.identifier == saved.account.identifier else {
            throw RenewalAccountError.signInRequired
        }

        let team: Team
        do {
            let teams = try await portal.fetchTeams(for: account, session: session)
            guard let matched = teams.first(where: { $0.identifier == reference.teamIdentifier }) else {
                throw RenewalAccountError.wrongTeam
            }
            team = matched
        } catch let error as RenewalAccountError {
            throw error
        } catch {
            throw RenewalAccountError.portalUnavailable
        }

        let referenceCertificates = Set(reference.certificates.compactMap(\.data))
        guard !referenceCertificates.isEmpty else {
            throw RenewalAccountError.signingCertificateUnavailable
        }
        // The read-only App ID listing overlaps the certificate check. Both are
        // structured children: if the check throws, the listing is cancelled
        // and awaited before this function exits. Registration happens only
        // inside the resolver, after the certificate check below has passed.
        async let prefetchedAppIDs: Result<[AppID], Error> = {
            do {
                try await self.checkGeneration(generation)
                return .success(try await self.portal.fetchAppIDs(for: team, session: session))
            } catch {
                return .failure(error)
            }
        }()
        do {
            let activeCertificates = try await portal.fetchCertificates(for: team, session: session)
            guard activeCertificates.contains(where: { cert in
                cert.data.map { referenceCertificates.contains($0) } ?? false
            }) else {
                throw RenewalAccountError.signingCertificateUnavailable
            }
        } catch let error as RenewalAccountError {
            throw error
        } catch {
            throw RenewalAccountError.portalUnavailable
        }

        let prefetched = await prefetchedAppIDs

        let appID: AppID
        do {
            appID = try await RenewalAppIDResolver.resolve(
                bundleIdentifier: reference.bundleIdentifier,
                prefetched: prefetched,
                fetch: { [portal] in
                    try await self.checkGeneration(generation)
                    return try await portal.fetchAppIDs(for: team, session: session)
                },
                register: { [portal] bundleIdentifier in
                    // Only restore the app already proven to belong to this
                    // account, team, device, and existing signing certificate.
                    try await self.checkGeneration(generation)
                    do {
                        return try await portal.addAppID(
                            withName: "GPS Rebuilt", bundleIdentifier: bundleIdentifier,
                            team: team, session: session)
                    } catch DeveloperPortalError.bundleIdentifierUnavailable {
                        throw RenewalAppIDError.alreadyRegistered
                    } catch DeveloperPortalError.maximumAppIDLimitReached {
                        throw RenewalAccountError.appIDLimitReached
                    }
                })
            try checkGeneration(generation)
        } catch is CancellationError {
            throw CancellationError()
        } catch RenewalAppIDError.registrationUnavailable {
            throw RenewalAccountError.missingAppID
        } catch let error as RenewalAccountError {
            throw error
        } catch {
            throw RenewalAccountError.portalUnavailable
        }

        let renewed: ProvisioningProfile
        do {
            renewed = try await portal.downloadProvisioningProfile(
                for: appID, isTeamProfile: true, deviceType: .iPhone,
                team: team, session: session
            )
        } catch {
            throw RenewalAccountError.portalUnavailable
        }
        guard renewed.teamIdentifier == reference.teamIdentifier,
              renewed.bundleIdentifier == reference.bundleIdentifier else {
            throw RenewalAccountError.wrongApp
        }
        guard renewed.deviceIDs.contains(deviceID) else {
            throw RenewalAccountError.deviceNotProvisioned
        }
        guard renewed.certificates.contains(where: { cert in
            cert.data.map { referenceCertificates.contains($0) } ?? false
        }) else {
            throw RenewalAccountError.signingCertificateUnavailable
        }
        guard renewed.expirationDate > reference.expirationDate else {
            throw RenewalAccountError.profileUnchanged
        }
        guard generation == sessionGeneration else { throw CancellationError() }
        try Task.checkCancellation()
        return renewed.data
    }

    private func checkGeneration(_ generation: Int) throws {
        guard generation == sessionGeneration else { throw CancellationError() }
        try Task.checkCancellation()
    }

    private func freshAnisette(
        for state: RenewalCredentialState
    ) async throws -> (AnisetteData, RenewalCredentialState) {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                      in: .userDomainMask).first else {
            throw RenewalAccountError.localAnisetteUnavailable
        }
        let base = support.appendingPathComponent("GPSRenewal", isDirectory: true)
        let manager = AnisetteDataManager(mode: .remote(server: Self.anisetteServer), baseDirectory: base)
        // Apple ties provisioning to the ADI host and client identity that created
        // it, so provisioning from an earlier setup cannot be reused.
        var current = state
        if current.anisetteIdentity != Self.anisetteIdentity {
            current.anisetteIdentifier = UUID()
            current.anisetteProvisioning = nil
        }
        do {
            var headers = AnisetteRequestHeaders()
            headers.clientInfo = Self.clientInfo
            headers.userAgent = Self.userAgent
            let result = try await manager.fetchAnisetteData(
                identifier: current.anisetteIdentifier,
                existingAdiBlob: current.anisetteProvisioning,
                headers: headers
            )
            var updated = current
            if let newProvisioning = result.newAdiBlob {
                updated.anisetteProvisioning = newProvisioning
            }
            if updated.anisetteProvisioning != nil {
                updated.anisetteIdentity = Self.anisetteIdentity
            }
            return (result.data, updated)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AnisetteSetupError(error)
        }
    }
}

/// A provisioning failure, described with fixed text and numeric codes only.
private struct AnisetteSetupError: Error {
    let detail: String

    init(_ error: any Error) {
        detail = switch error {
        case AnisetteKit.AnisetteError.httpError(_, let message): message
        case AnisetteKit.AnisetteError.adiError(let code, _): "ADI code \(code)"
        case AnisetteKit.AnisetteError.invalidResponse(let reason): reason
        case AnisetteKit.AnisetteError.readFailure: "provisioning data unreadable"
        case AnisetteKit.AnisetteError.loaderFailed: "library loader failed"
        case AnisetteKit.AnisetteError.symbolMissing: "library symbol missing"
        case AnisetteKit.AnisetteError.librariesNotFound: "libraries missing"
        case AnisetteKit.AnisetteError.invalidArgument: "invalid argument"
        case SideSign.AnisetteError.badServerResponse(let status, _): "anisette server status \(status)"
        case SideSign.AnisetteError.invalidAnisetteData: "anisette server data invalid"
        case SideSign.AnisetteError.invalidURL: "anisette server URL invalid"
        case let error as URLError: "network \(error.code.rawValue)"
        default: "\((error as NSError).domain) \((error as NSError).code)"
        }
    }
}
