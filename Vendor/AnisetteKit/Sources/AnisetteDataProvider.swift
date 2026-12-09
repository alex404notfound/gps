//
//  AnisetteDataProvider.swift
//  AnisetteKit
//
//  Created by Magesh K on 07/09/26.
//  Copyright © 2026 Magesh K. All rights reserved.
//

import Foundation

public protocol AnisetteDataProvider: Sendable {
    func getAnisetteHeaders(provisioningDir: String, identifier: [UInt8], adiPb: [UInt8]) async throws -> AnisetteDataResponse
    func startProvision(provisioningDir: String, identifier: [UInt8], spim: [UInt8]) async throws -> (cpim: Data, session: UInt32)
    func endProvision(provisioningDir: String, identifier: [UInt8], session: UInt32, ptm: [UInt8], tk: [UInt8]) async throws -> Data
    /// Releases resources parked by `startProvision` when the provisioning sequence fails before `endProvision` completes.
    /// Must be harmless if the session was already consumed.
    func cancelProvision(session: UInt32) async
}

public extension AnisetteDataProvider {
    func cancelProvision(session: UInt32) async {}
}
