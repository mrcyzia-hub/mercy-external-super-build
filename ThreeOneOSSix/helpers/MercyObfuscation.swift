import Foundation
import CryptoKit
import Security
import UIKit

/// Lightweight XOR decoder matching the byte obfuscation convention already
/// used in `DisplayIdentity.m` (plaintext ^ (0x5A + index * 7)).
enum MercyObfuscation {
    static func decode(_ bytes: [UInt8]) -> Data {
        Data(bytes.enumerated().map { index, byte in
            byte ^ UInt8((0x5A &+ index &* 7) & 0xFF)
        })
    }

    static func decodeString(_ bytes: [UInt8]) -> String {
        String(decoding: decode(bytes), as: UTF8.self)
    }
}

enum MercyLicenseCrypto {
    static func hmacSHA256(_ message: String, secret: Data) -> String {
        let key = SymmetricKey(data: secret)
        let digest = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    /// Constant-time comparison of two hex strings / signatures.
    static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard left.count == right.count, !left.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<left.count {
            diff |= left[i] ^ right[i]
        }
        return diff == 0
    }

    /// Stable device binding fingerprint. IDFV is stable per vendor on a device
    /// and survives reinstalls of the same vendor's apps.
    static func deviceFingerprint() -> String {
        let vendor = UIDevice.current.identifierForVendor?.uuidString ?? ""
        let model = UIDevice.current.model
        let system = UIDevice.current.systemVersion
        let bundle = Bundle.main.bundleIdentifier ?? ""
        let raw = "\(vendor)|\(model)|\(system)|\(bundle)|\(MercyLicenseConfiguration.productIdentifier)"
        return sha256Hex(raw)
    }

    static func deviceID() -> String {
        UIDevice.current.identifierForVendor?.uuidString ?? ""
    }

    static func randomNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            bytes = Array(UUID().uuidString.utf8)
        }
        return Data(bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// Canonical string signed by the Admin Dashboard server.
    /// The server must sign the exact same field order and separators.
    static func signaturePayload(
        licenseKey: String,
        maskedKey: String,
        status: String,
        expiresAt: String,
        deviceFingerprint: String,
        sessionToken: String,
        issuedAt: String,
        nonce: String
    ) -> String {
        [
            MercyLicenseConfiguration.productIdentifier,
            licenseKey,
            maskedKey,
            status,
            expiresAt,
            deviceFingerprint,
            sessionToken,
            issuedAt,
            nonce
        ].joined(separator: "|")
    }

    static func maskLicenseKey(_ key: String) -> String {
        let parts = key.split(separator: "-").map(String.init)
        guard parts.count >= 2 else {
            return key.count > 8 ? String(key.prefix(4)) + "••••" + String(key.suffix(4)) : key
        }
        return parts.enumerated().map { index, part in
            index == 0 || index == parts.count - 1 ? part : String(repeating: "•", count: part.count)
        }.joined(separator: "-")
    }
}
