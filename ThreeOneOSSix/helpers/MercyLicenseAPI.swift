import Foundation
import CryptoKit
import Security

enum MercyLicenseAPIError: LocalizedError {
    case notConfigured
    case invalidResponse
    case signatureInvalid
    case nonceMismatch
    case revoked(String)
    case server(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "License service is not configured."
        case .invalidResponse:
            return "The license server returned an invalid response."
        case .signatureInvalid:
            return "License response could not be authenticated."
        case .nonceMismatch:
            return "License response challenge did not match."
        case .revoked(let message), .server(let message):
            return message
        }
    }
}

struct MercyLicenseResponse {
    let session: MercyLicenseSession
    let updateRequired: Bool
    let updateURL: URL?
    let updateVersion: String
    let updateName: String
}

/// Transport layer for the new License Key System.
/// Supports TLS public-key pinning when `MercyLicensePinnedKeyHashes` is set.
enum MercyLicenseAPI {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = MercyLicenseConfiguration.requestTimeout
        config.timeoutIntervalForResource = MercyLicenseConfiguration.requestTimeout * 2
        config.urlCache = nil
        return URLSession(configuration: config, delegate: LicensePinningDelegate(), delegateQueue: nil)
    }()

    static func activate(
        key: String,
        deviceID: String,
        fingerprint: String,
        nonce: String
    ) async throws -> MercyLicenseResponse {
        let body: [String: Any] = [
            "key": key,
            "device_id": deviceID,
            "device_fingerprint": fingerprint,
            "product_identifier": MercyLicenseConfiguration.productIdentifier,
            "app_version": appVersion,
            "nonce": nonce
        ]
        let object = try await post(path: MercyLicenseConfiguration.activatePath, body: body)
        return try parse(object, licenseKey: key, expectedNonce: nonce)
    }

    static func verify(
        session licenseSession: MercyLicenseSession,
        deviceID: String,
        fingerprint: String,
        nonce: String
    ) async throws -> MercyLicenseResponse {
        let body: [String: Any] = [
            "session_token": licenseSession.sessionToken,
            "key": licenseSession.key,
            "device_id": deviceID,
            "device_fingerprint": fingerprint,
            "product_identifier": MercyLicenseConfiguration.productIdentifier,
            "app_version": appVersion,
            "nonce": nonce
        ]
        let object = try await post(path: MercyLicenseConfiguration.verifyPath, body: body)
        return try parse(object, licenseKey: licenseSession.key, expectedNonce: nonce)
    }

    static func deactivate(session licenseSession: MercyLicenseSession, fingerprint: String) async {
        // Master key sessions are local-only and have no server record.
        guard !MercyMasterKey.matches(licenseSession.key) else { return }
        let body: [String: Any] = [
            "session_token": licenseSession.sessionToken,
            "device_fingerprint": fingerprint,
            "product_identifier": MercyLicenseConfiguration.productIdentifier
        ]
        _ = try? await post(path: MercyLicenseConfiguration.deactivatePath, body: body)
    }

    // MARK: - Internal

    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    private static func post(path: String, body: [String: Any]) async throws -> [String: Any] {
        guard let base = await MercyLicenseConfiguration.resolveServerBaseURL(),
              let url = URL(string: path, relativeTo: base) else {
            throw MercyLicenseAPIError.notConfigured
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        var result: (data: Data, response: URLResponse)
        do {
            result = try await session.data(for: request)
        } catch {
            // The lookup file can be CDN-cached for a few minutes after the
            // dashboard restarts on a new tunnel URL. Force a fresh lookup
            // (uncached GitHub API) and retry once before giving up.
            guard let freshBase = await MercyLicenseConfiguration.resolveServerBaseURL(fresh: true),
                  freshBase != base,
                  let freshURL = URL(string: path, relativeTo: freshBase) else {
                throw MercyLicenseAPIError.server("Unable to reach the license server.")
            }
            var retry = request
            retry.url = freshURL
            guard let pair = try? await session.data(for: retry) else {
                throw MercyLicenseAPIError.server("Unable to reach the license server.")
            }
            result = pair
        }
        // A dropped tunnel answers 404/502/503/504 (or another non-2xx);
        // re-resolve the lookup (the launcher reconnects automatically on a
        // new URL) and retry once.
        if let http = result.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode),
           let freshBase = await MercyLicenseConfiguration.resolveServerBaseURL(fresh: true),
           freshBase != base,
           let freshURL = URL(string: path, relativeTo: freshBase) {
            var retry = request
            retry.url = freshURL
            if let pair = try? await session.data(for: retry) {
                result = pair
            }
        }
        let data = result.data
        let response = result.response

        guard let http = response as? HTTPURLResponse else {
            throw MercyLicenseAPIError.invalidResponse
        }

        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]

        if http.statusCode == 401 || http.statusCode == 403 || http.statusCode == 410 {
            let code = firstString(object, keys: ["code", "error", "reason"]) ?? ""
            let message = firstString(object, keys: ["message", "detail"]) ?? "License is not active."
            if code.contains("revoke") || code.contains("deactiv") || http.statusCode == 410 {
                throw MercyLicenseAPIError.revoked(message)
            }
            throw MercyLicenseAPIError.server(message)
        }

        guard (200..<300).contains(http.statusCode) else {
            throw MercyLicenseAPIError.server(
                firstString(object, keys: ["message", "error", "detail"]) ?? "License verification failed (HTTP \(http.statusCode))."
            )
        }

        guard !object.isEmpty else { throw MercyLicenseAPIError.invalidResponse }

        let status = firstString(object, keys: ["status"])?.lowercased() ?? ""
        if status == "revoked" || status == "inactive" || status == "expired" {
            throw MercyLicenseAPIError.revoked("License is \(status).")
        }
        if !status.isEmpty && status != "active" && status != "valid" {
            throw MercyLicenseAPIError.server("License is not active.")
        }

        return object
    }

    private static func parse(
        _ object: [String: Any],
        licenseKey: String,
        expectedNonce: String
    ) throws -> MercyLicenseResponse {
        let maskedKey = firstString(object, keys: ["masked_key", "maskedKey"])
            ?? MercyLicenseCrypto.maskLicenseKey(licenseKey)
        let status = firstString(object, keys: ["status"])?.lowercased() ?? "active"
        let expiresAt = firstString(object, keys: ["expires_at", "expiresAt", "expiry"]) ?? ""
        let issuedAt = firstString(object, keys: ["issued_at", "issuedAt"]) ?? ""
        let nonce = firstString(object, keys: ["nonce", "challenge"]) ?? ""
        let sessionToken = firstString(object, keys: ["session_token", "sessionToken"]) ?? ""
        let signature = firstString(object, keys: ["signature", "hmac"]) ?? ""

        // Response must echo the request nonce; stops replay of captured responses.
        guard !nonce.isEmpty, MercyLicenseCrypto.constantTimeEqual(nonce, expectedNonce) else {
            throw MercyLicenseAPIError.nonceMismatch
        }
        guard !expiresAt.isEmpty, !sessionToken.isEmpty, !signature.isEmpty else {
            throw MercyLicenseAPIError.invalidResponse
        }

        let fingerprint = MercyLicenseCrypto.deviceFingerprint()
        let canonical = MercyLicenseCrypto.signaturePayload(
            licenseKey: licenseKey,
            maskedKey: maskedKey,
            status: status,
            expiresAt: expiresAt,
            deviceFingerprint: fingerprint,
            sessionToken: sessionToken,
            issuedAt: issuedAt,
            nonce: nonce
        )
        let expectedSignature = MercyLicenseCrypto.hmacSHA256(
            canonical,
            secret: MercyLicenseConfiguration.signingSecret
        )
        guard MercyLicenseCrypto.constantTimeEqual(signature, expectedSignature) else {
            throw MercyLicenseAPIError.signatureInvalid
        }

        let licenseSession = MercyLicenseSession(
            key: licenseKey,
            maskedKey: maskedKey,
            status: status,
            expiresAt: expiresAt,
            issuedAt: issuedAt,
            nonce: nonce,
            sessionToken: sessionToken,
            signature: signature,
            lastVerifiedAt: Date(),
            integrity: ""
        )
        guard MercyLicenseValidator.isWithinValidityWindow(licenseSession) else {
            throw MercyLicenseAPIError.revoked("License is expired.")
        }

        let updateRequired = firstBool(object, keys: ["update_required", "updateRequired"]) ?? false
        let updateURL = firstString(object, keys: ["update_url", "updateUrl"]).flatMap(URL.init(string:))
        let updateVersion = firstString(object, keys: ["update_version", "updateVersion"]) ?? ""
        let updateName = firstString(object, keys: ["update_name", "updateName"]) ?? ""
        return MercyLicenseResponse(
            session: licenseSession,
            updateRequired: updateRequired,
            updateURL: updateURL,
            updateVersion: updateVersion,
            updateName: updateName
        )
    }

    private static func firstString(_ dictionary: [String: Any], keys: [String]) -> String? {
        for key in keys {
            guard let value = dictionary[key] else { continue }
            if let string = value as? String {
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if let number = value as? NSNumber { return number.stringValue }
        }
        return nil
    }

    private static func firstBool(_ dictionary: [String: Any], keys: [String]) -> Bool? {
        for key in keys {
            guard let value = dictionary[key] else { continue }
            if let bool = value as? Bool { return bool }
            if let number = value as? NSNumber { return number.boolValue }
            if let string = value as? String {
                switch string.lowercased() {
                case "true", "1", "yes": return true
                case "false", "0", "no": return false
                default: break
                }
            }
        }
        return nil
    }
}

// MARK: - TLS Pinning

private final class LicensePinningDelegate: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let pins = MercyLicenseConfiguration.pinnedKeyHashes
        guard !pins.isEmpty else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        var trustError: CFError?
        var keyError: Unmanaged<CFError>?
        guard SecTrustEvaluateWithError(trust, &trustError),
              let key = SecTrustCopyKey(trust),
              let publicKeyData = SecKeyCopyExternalRepresentation(key, &keyError) as Data?,
              pins.contains(MercyLicenseCrypto.sha256Hex(publicKeyData)) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}
