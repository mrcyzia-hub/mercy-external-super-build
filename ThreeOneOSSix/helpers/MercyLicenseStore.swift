import Foundation
import Security

/// Keychain-backed, integrity-protected license session storage.
/// Replaces plain `UserDefaults` key/token storage entirely.
struct MercyLicenseSession: Codable {
    let key: String
    let maskedKey: String
    let status: String
    let expiresAt: String
    let issuedAt: String
    let nonce: String
    let sessionToken: String
    let signature: String
    let lastVerifiedAt: Date
    let integrity: String

    func canonicalIntegrityInput() -> String {
        [
            key, maskedKey, status, expiresAt, issuedAt, nonce,
            sessionToken, signature, String(Int(lastVerifiedAt.timeIntervalSince1970))
        ].joined(separator: "|")
    }
}

enum MercyLicenseStore {
    private static let service = MercyObfuscation.decodeString([
        0x37, 0x04, 0x1A, 0x0C, 0x0F, 0x53, 0xE8, 0xE2, 0xF1, 0xFC, 0xCE, 0xD4,
        0xCB, 0x9B, 0xD9, 0xAD, 0xA9, 0xA3, 0xA1, 0xAF, 0x92, 0x88, 0x90, 0xD5,
        0x71, 0x6C, 0x63, 0x64, 0x77, 0x4A, 0x42
    ])
    private static let account = MercyObfuscation.decodeString([
        0x37, 0x04, 0x1A, 0x0C, 0x0F, 0x53, 0xE8, 0xE2, 0xF1, 0xFC, 0xCE, 0xD4,
        0xCB, 0x9B, 0xCF, 0xA6, 0xB9, 0xA2, 0xB1, 0xB0, 0x88
    ])

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    static func save(_ session: MercyLicenseSession) -> Bool {
        let integrity = MercyLicenseCrypto.hmacSHA256(
            session.canonicalIntegrityInput(),
            secret: MercyLicenseConfiguration.signingSecret
        )
        let payload = MercyLicenseSession(
            key: session.key,
            maskedKey: session.maskedKey,
            status: session.status,
            expiresAt: session.expiresAt,
            issuedAt: session.issuedAt,
            nonce: session.nonce,
            sessionToken: session.sessionToken,
            signature: session.signature,
            lastVerifiedAt: session.lastVerifiedAt,
            integrity: integrity
        )

        guard let data = try? JSONEncoder().encode(payload) else { return false }
        clear()

        var query = baseQuery
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    /// Returns nil when the entry is missing, corrupted, or tampered with.
    static func load() -> MercyLicenseSession? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let session = try? JSONDecoder().decode(MercyLicenseSession.self, from: data) else {
            return nil
        }

        let expected = MercyLicenseCrypto.hmacSHA256(
            session.canonicalIntegrityInput(),
            secret: MercyLicenseConfiguration.signingSecret
        )
        guard MercyLicenseCrypto.constantTimeEqual(session.integrity, expected) else {
            clear()
            return nil
        }
        return session
    }

    static func clear() {
        SecItemDelete(baseQuery as CFDictionary)
    }

    static func updateLastVerified(_ session: MercyLicenseSession) -> Bool {
        let updated = MercyLicenseSession(
            key: session.key,
            maskedKey: session.maskedKey,
            status: session.status,
            expiresAt: session.expiresAt,
            issuedAt: session.issuedAt,
            nonce: session.nonce,
            sessionToken: session.sessionToken,
            signature: session.signature,
            lastVerifiedAt: Date(),
            integrity: session.integrity
        )
        return save(updated)
    }
}

/// Validity, signature, device-binding and expiry checks for license sessions.
enum MercyLicenseValidator {
    static func isSignatureValid(_ session: MercyLicenseSession, fingerprint: String = MercyLicenseCrypto.deviceFingerprint()) -> Bool {
        let canonical = MercyLicenseCrypto.signaturePayload(
            licenseKey: session.key,
            maskedKey: session.maskedKey,
            status: session.status,
            expiresAt: session.expiresAt,
            deviceFingerprint: fingerprint,
            sessionToken: session.sessionToken,
            issuedAt: session.issuedAt,
            nonce: session.nonce
        )
        let expected = MercyLicenseCrypto.hmacSHA256(
            canonical,
            secret: MercyLicenseConfiguration.signingSecret
        )
        return MercyLicenseCrypto.constantTimeEqual(session.signature, expected)
    }

    static func expiryDate(for value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) { return date }

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        if let date = standard.date(from: trimmed) { return date }

        let formats = ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"]
        for format in formats {
            let formatter = DateFormatter()
            formatter.dateFormat = format
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            if let date = formatter.date(from: trimmed) { return date }
        }
        return nil
    }

    static func isWithinValidityWindow(_ session: MercyLicenseSession, now: Date = Date()) -> Bool {
        let status = session.status.lowercased()
        guard status.isEmpty || status == "active" || status == "valid" else { return false }
        guard let expires = expiryDate(for: session.expiresAt) else { return false }
        guard expires.timeIntervalSince(now) >= -MercyLicenseConfiguration.clockSkewTolerance else { return false }
        if !session.issuedAt.isEmpty,
           let issued = expiryDate(for: session.issuedAt),
           issued.timeIntervalSince(now) > MercyLicenseConfiguration.clockSkewTolerance {
            return false
        }
        return true
    }

    /// Full local check used before granting access: storage integrity,
    /// cryptographic server signature, status/expiry, and grace window.
    static func isLocallyValid(_ session: MercyLicenseSession, now: Date = Date()) -> Bool {
        guard MercyLicenseStore.load() != nil else { return false }
        guard MercyIntegrityGuard.isLicenseEnvironmentTrusted else { return false }
        guard isSignatureValid(session) else { return false }
        guard isWithinValidityWindow(session, now: now) else { return false }
        let age = now.timeIntervalSince(session.lastVerifiedAt)
        return age <= MercyLicenseConfiguration.graceInterval + MercyLicenseConfiguration.clockSkewTolerance
    }
}
