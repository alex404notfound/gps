//
//  Certificates.swift
//  SideSign
//
//  Created by Magesh K on 30/08/26.
//  Copyright © 2026 SideSign. All rights reserved.
//

import Foundation
import CodeSignKit

public extension DeveloperPortal {

    func fetchCertificates(for team: Team, session: Session) async throws -> [X509Certificate] {
        debugLog("[SideSign] fetchCertificates starting...")
        verboseLog("[SideSign] Team: \(team.name) (\(team.identifier)), Type: \(team.type)")

        let endpoint: X509Certificate.CertificateEndpoint = (team.type != .free) ? .developerPortal : .developerServices2

        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "GET"

        let certificates: [X509Certificate]
        switch endpoint {
        case .developerPortal:
            let response: CertificatesResponseDeveloperPortal = try await sendServicesRequest(request, session: session, team: team)
            certificates = response.data?.compactMap { $0.toCertificate() } ?? []
        case .developerServices2:
            let response: CertificatesResponseDeveloperServices2 = try await sendServicesRequest(request, session: session, team: team)
            certificates = response.data?.compactMap { $0.toCertificate() } ?? []
        }

        debugLog("[SideSign] fetchCertificates completed with \(certificates.count) certificate(s)")
        if !certificates.isEmpty {
            let list = certificates.enumerated().map { "  \($0.offset + 1). \($0.element.name) (\($0.element.serialNumber))" }.joined(separator: "\n")
            verboseLog("[SideSign] Certificates (\(certificates.count)):\n\(list)")
        } else {
            verboseLog("[SideSign] Certificates: []")
        }
        return certificates
    }

    func revokeCertificate(_ certificate: X509Certificate, for team: Team, session: Session) async throws -> Bool {
        let certIdentifier = certificate.identifier ?? certificate.serialNumber
        debugLog("[SideSign] revokeCertificate starting...")
        verboseLog("[SideSign] Name: '\(certificate.name)', ID: '\(certIdentifier)', SN: \(certificate.serialNumber), Team: \(team.name)")

        let endpoint: X509Certificate.CertificateEndpoint
        if let source = certificate.sourceEndpoint {
            endpoint = source
        } else {
            endpoint = (team.type != .free) ? .developerPortal : .developerServices2
        }

        let url = endpoint.url.appendingPathComponent(certIdentifier)
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"

        let _: EmptyResponse = try await sendServicesRequest(request, additionalParameters: nil, session: session, team: team)
        debugLog("[SideSign] revokeCertificate succeeded")
        verboseLog("[SideSign] Revoked Certificate: \(certIdentifier)")
        return true
    }
}
