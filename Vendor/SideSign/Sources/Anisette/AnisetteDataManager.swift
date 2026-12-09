//
//  AnisetteDataManager.swift
//  SideSign
//
//  Created by Magesh K on 30/08/26.
//  Copyright © 2026 SideSign. All rights reserved.
//

import Foundation
import AnisetteKit

private final class HTTPSRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(request.url?.scheme?.lowercased() == "https" ? request : nil)
    }
}

public enum AnisetteMode: Sendable, Equatable, Codable, Hashable {
    case remote(server: URL)
}

public struct AnisetteServerItem: Codable, Identifiable, Hashable, Sendable {
    public var id: String { address }
    public var name: String
    public var address: String
    public var isHidden: Bool

    enum CodingKeys: String, CodingKey {
        case name
        case address
        case url
        case isHidden
    }

    public init(name: String, address: String, isHidden: Bool = false) {
        self.name = name
        self.address = address
        self.isHidden = isHidden
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = (try? container.decode(String.self, forKey: .name)) ?? ""
        self.address = (try? container.decode(String.self, forKey: .address))
            ?? (try? container.decode(String.self, forKey: .url)) ?? ""
        self.isHidden = (try? container.decode(Bool.self, forKey: .isHidden)) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(address, forKey: .address)
        try container.encode(isHidden, forKey: .isHidden)
    }
}

public struct AnisetteServerData: Codable, Sendable {
    public let servers: [AnisetteServerItem]

    enum CodingKeys: String, CodingKey {
        case servers
    }

    public init(servers: [AnisetteServerItem]) {
        self.servers = servers
    }

    public init(from decoder: Decoder) throws {
        if let container = try? decoder.container(keyedBy: CodingKeys.self) {
            self.servers = (try? container.decode([AnisetteServerItem].self, forKey: .servers)) ?? []
        } else if let array = try? decoder.singleValueContainer().decode([AnisetteServerItem].self) {
            self.servers = array
        } else {
            self.servers = []
        }
    }
}

public enum AnisetteError: LocalizedError, Sendable {
    case modeNotConfigured
    case invalidServerSourceURL
    case invalidAnisetteData
    case badServerResponse(statusCode: Int, payload: String)
    case noServersConfigured
    case allServersFailed
    case invalidURL
    case outdatedV1Server(server: URL, reason: String? = nil)
    case serverListFetchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .modeNotConfigured:
            return "No Anisette operating mode is configured. Set activeMode or pass a mode parameter."
        case .invalidServerSourceURL:
            return "Invalid Anisette server list source URL."
        case .invalidURL:
            return "Invalid URL provided for Anisette endpoint."
        case .invalidAnisetteData:
            return "Failed to construct valid AnisetteData from local or remote Anisette headers."
        case .badServerResponse(let statusCode, let payload):
            return "Anisette server returned HTTP status \(statusCode): \(payload)"
        case .noServersConfigured:
            return "No working anisette servers configured."
        case .allServersFailed:
            return "All configured Anisette servers failed to respond with valid Anisette data."
        case .outdatedV1Server(let url, let reason):
            if let reason = reason, !reason.isEmpty {
                return "V3 Anisette is unavailable on '\(url.absoluteString)' (\(reason)). Operating in legacy V1 mode (shared device identity)."
            } else {
                return "Anisette server '\(url.absoluteString)' is operating in outdated V1 mode (shared device identity)."
            }
        case .serverListFetchFailed(let reason):
            return "Failed to fetch server list: \(reason)"
        }
    }
}

public final class AnisetteDataManager: @unchecked Sendable {
    public static let shared = AnisetteDataManager()
    private static let httpsOnlySession: URLSession = {
        URLSession(configuration: .ephemeral, delegate: HTTPSRedirectGuard(), delegateQueue: nil)
    }()

    public var activeMode: AnisetteMode?
    public let baseAnisetteDirectory: URL

    private struct RemoteAnisetteCacheEntry {
        let serverURL: URL
        let identifier: UUID
        let data: AnisetteData
        let newAdiBlob: Data?
        let timestamp: Date
    }
    private var remoteCache: RemoteAnisetteCacheEntry?
    
    public func clearCache() {
        remoteCache = nil
    }

    public static var defaultBaseDirectory: URL {
        #if os(tvOS)
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            return caches.appendingPathComponent(Constants.Anisette.defaultBaseDirName, isDirectory: true)
        }
        #elseif os(iOS) || os(watchOS) || os(visionOS)
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return appSupport.appendingPathComponent(Constants.Anisette.defaultBaseDirName, isDirectory: true)
        }
        #endif

        let env = ProcessInfo.processInfo.environment
        if let xdgConfig = env[Constants.Session.envXDGConfig], !xdgConfig.isEmpty {
            return URL(fileURLWithPath: xdgConfig).appendingPathComponent(Constants.Anisette.defaultBaseDirName, isDirectory: true)
        }
        if let appData = env[Constants.Session.envAppData], !appData.isEmpty {
            return URL(fileURLWithPath: appData).appendingPathComponent(Constants.Session.defaultDirName, isDirectory: true)
        }
        let home = env[Constants.Session.envHome] ?? NSHomeDirectory()
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(Constants.Anisette.defaultBaseDirName, isDirectory: true)
    }

    public init(mode: AnisetteMode? = nil, baseDirectory: URL? = nil) {
        self.activeMode = mode
        self.baseAnisetteDirectory = baseDirectory ?? Self.defaultBaseDirectory
    }

    public func setMode(_ mode: AnisetteMode) {
        self.activeMode = mode
    }

    public var provisioningDir: URL {
        baseAnisetteDirectory.appendingPathComponent(Constants.Anisette.provisioningSubdirectory, isDirectory: true)
    }

    public static func validateServer(url: URL, strict: Bool = false) async -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        let v3URL = url.appendingPathComponent("v3").appendingPathComponent("client_info")
        var v3Req = URLRequest(url: v3URL)
        v3Req.timeoutInterval = Constants.Anisette.serverValidationTimeout
        v3Req.httpMethod = "GET"
        #if canImport(Darwin)
        v3Req.cachePolicy = .reloadIgnoringLocalCacheData
        #endif

        if let (data, response) = try? await Self.httpsOnlySession.data(for: v3Req),
           let httpResp = response as? HTTPURLResponse, httpResp.isSuccess {
            if !strict { return true }
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               json["client_info"] != nil || json["user_agent"] != nil {
                return true
            }
        }

        var rootReq = URLRequest(url: url)
        rootReq.timeoutInterval = Constants.Anisette.serverValidationTimeout
        rootReq.httpMethod = "GET"
        #if canImport(Darwin)
        rootReq.cachePolicy = .reloadIgnoringLocalCacheData
        #endif

        if let (data, response) = try? await Self.httpsOnlySession.data(for: rootReq),
           let httpResp = response as? HTTPURLResponse, httpResp.isSuccess {
            if !strict { return true }
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: String],
               (try? parseAnisetteData(from: json)) != nil {
                return true
            }
        }

        return false
    }

    public static func validateAndCreateAnisetteData(from headers: AnisetteRequestHeaders) throws -> AnisetteData {
        let dict = AnisetteHeadersDTO.toDictionary(from: headers)
        return try validateAndCreateAnisetteData(from: dict)
    }

    public static func validateAndCreateAnisetteData(from dictionary: [String: String]) throws -> AnisetteData {
        let requiredKeys: [String] = [
            Constants.Anisette.Headers.machineID,
            Constants.Anisette.Headers.oneTimePassword,
            Constants.Anisette.Headers.localUserID,
            Constants.Anisette.Headers.routingInfo,
            Constants.Anisette.Headers.deviceID,
            Constants.Anisette.Headers.serialNumber,
            Constants.Anisette.Headers.clientInfo,
            Constants.Anisette.Headers.userAgent,
            Constants.Anisette.Headers.clientTime,
            Constants.Anisette.Headers.locale,
            Constants.Anisette.Headers.timeZone
        ]

        var missingKeys: [String] = []
        for key in requiredKeys {
            if let value = dictionary[key], !value.isEmpty {
                continue
            }
            missingKeys.append(key)
        }

        guard missingKeys.isEmpty else {
            throw DeveloperPortalError.invalidAnisetteData(
                cause: "Missing required Anisette keys: \(missingKeys.joined(separator: ", "))"
            )
        }

        return AnisetteData(
            machineID: dictionary[Constants.Anisette.Headers.machineID]!,
            oneTimePassword: dictionary[Constants.Anisette.Headers.oneTimePassword]!,
            localUserID: dictionary[Constants.Anisette.Headers.localUserID]!,
            routingInfo: dictionary[Constants.Anisette.Headers.routingInfo]!,
            deviceID: dictionary[Constants.Anisette.Headers.deviceID]!,
            serialNumber: dictionary[Constants.Anisette.Headers.serialNumber]!,
            clientInfo: dictionary[Constants.Anisette.Headers.clientInfo]!,
            userAgent: dictionary[Constants.Anisette.Headers.userAgent]!,
            clientTime: dictionary[Constants.Anisette.Headers.clientTime]!,
            locale: dictionary[Constants.Anisette.Headers.locale]!,
            timeZone: dictionary[Constants.Anisette.Headers.timeZone]!
        )
    }

    public static func parseAnisetteData(
        from dictionary: [String: String]
    ) throws -> AnisetteData {
        try validateAndCreateAnisetteData(from: dictionary)
    }

    public static func safeTimeZoneAbbreviation(for timeZone: TimeZone, date: Date = Date()) -> String {
        AnisetteKit.safeTimeZoneAbbreviation(for: timeZone, date: date)
    }

    public static func toHTTPHeaders(data: AnisetteData) -> [String: String] {
        AnisetteHeadersDTO.toDictionary(from: data.toRequestHeaders())
    }

    public func fetchAnisetteData(
        mode: AnisetteMode? = nil,
        identifier: UUID,
        existingAdiBlob: Data? = nil,
        headers: AnisetteRequestHeaders? = nil,
        onError: (@Sendable (Error) async throws -> Bool)? = nil
    ) async throws -> (data: AnisetteData, newAdiBlob: Data?) {
        guard let resolvedMode = mode ?? self.activeMode else {
            throw AnisetteError.modeNotConfigured
        }

        if case .remote(let serverURL) = resolvedMode {
            if let cache = remoteCache,
               cache.serverURL == serverURL,
               cache.identifier == identifier,
               Date().timeIntervalSince(cache.timestamp) < Constants.Anisette.remoteCacheDuration 
            {
                debugLog("[AnisetteDataManager] Reusing cached remote Anisette data for \(serverURL.absoluteString) (age: \(String(format: "%.1fs", Date().timeIntervalSince(cache.timestamp))))")
                return (cache.data, cache.newAdiBlob)
            }
        }

        let clientInfo = headers?.clientInfo ?? Constants.Anisette.defaultClientInfo
        let client = try await getClient(for: resolvedMode, clientInfo: clientInfo)

        do {
            let (rawHeaders, newBlob) = try await client.getAnisetteData(
                identifier: identifier,
                storage: .memory(existingBlob: existingAdiBlob),
                headers: headers
            )

            let anisetteData = try Self.validateAndCreateAnisetteData(from: rawHeaders)

            if case .remote(let serverURL) = resolvedMode {
                remoteCache = RemoteAnisetteCacheEntry(
                    serverURL: serverURL,
                    identifier: identifier,
                    data: anisetteData,
                    newAdiBlob: newBlob,
                    timestamp: Date()
                )
            }

            return (anisetteData, newBlob)
        } catch {
            if case .remote(let serverURL) = resolvedMode, remoteCache?.serverURL == serverURL {
                remoteCache = nil
            }
            if let errorHandler = onError {
                let shouldContinue = try await errorHandler(error)
                guard shouldContinue else {
                    throw error
                }
            }
            throw error
        }
    }

    private func getClient(for mode: AnisetteMode, clientInfo: String) async throws -> AnisetteClient {
        switch mode {
        case .remote(let server):
            try FileManager.default.createDirectory(at: provisioningDir, withIntermediateDirectories: true)
            return AnisetteClient(
                provisioningDir: provisioningDir,
                clientInfo: clientInfo,
                userAgent: Constants.Anisette.defaultUserAgent,
                lookupURL: Constants.Anisette.URLs.grandSlamLookup,
                provider: RemoteAnisetteDataProvider(serverURL: server)
            )
        }
    }

    public func fetchAnisetteDataWithFailover(
        servers: [URL],
        startIndex: Int = 0,
        identifier: UUID,
        existingAdiBlob: Data? = nil,
        headers: AnisetteRequestHeaders? = nil,
        onError: (@Sendable (Error) async throws -> Bool)? = nil,
        onSuccess: (@Sendable (URL) -> Void)? = nil
    ) async throws -> (data: AnisetteData, newAdiBlob: Data?) {
        guard !servers.isEmpty else {
            debugLog("[Anisette Failover] Failed: No servers configured.")
            throw AnisetteError.noServersConfigured
        }

        let start = (startIndex >= 0 && startIndex < servers.count) ? startIndex : 0
        var lastError: Error?

        debugLog("[Anisette Failover] Starting failover across \(servers.count) servers (start index: \(start))...")

        for triedCount in 0..<servers.count {
            let currentIndex = (start + triedCount) % servers.count
            let serverURL = servers[currentIndex]
            debugLog("[Anisette Failover] Attempting server [\(triedCount + 1)/\(servers.count)]: \(serverURL.absoluteString)...")
            do {
                let result = try await fetchAnisetteData(
                    mode: .remote(server: serverURL),
                    identifier: identifier,
                    existingAdiBlob: existingAdiBlob,
                    headers: headers,
                    onError: onError
                )
                debugLog("[Anisette Failover] Successfully acquired Anisette data from \(serverURL.absoluteString)")
                onSuccess?(serverURL)
                return result
            } catch {
                lastError = error
                debugLog("[Anisette Failover] Server [\(triedCount + 1)/\(servers.count)] '\(serverURL.absoluteString)' failed: \(error.localizedDescription)")
            }
        }

        debugLog("[Anisette Failover] All \(servers.count) servers failed. Last error: \(lastError?.localizedDescription ?? "unknown")")
        throw lastError ?? AnisetteError.allServersFailed
    }

    public func fetchServerList(from sourceURL: URL) async throws -> AnisetteServerData {
        guard sourceURL.scheme?.lowercased() == "https" else { throw AnisetteError.invalidURL }
        var request = URLRequest(url: sourceURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let (data, response) = try await Self.httpsOnlySession.data(for: request)
        guard let httpResp = response as? HTTPURLResponse, httpResp.isSuccess else {
            let status = (response as? HTTPURLResponse)?.safeStatusCode ?? -1
            throw AnisetteError.serverListFetchFailed("Server returned HTTP \(status)")
        }

        let decoder = JSONDecoder()
        return try decoder.decode(AnisetteServerData.self, from: data)
    }
}
