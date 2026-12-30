import Foundation

/// Configuration for the server-backed License Key System managed by the
/// web Admin Dashboard.
///
/// Nothing in the visible UI depends on this file: the same activation screen,
/// verification gate, and account banner are kept unchanged in layout and
/// styling. Only the backend behind them is replaced.
enum MercyLicenseConfiguration {
    static let productIdentifier = "mercy_external"
    /// Signed offline grace window. The dashboard can be hosted on a home PC
    /// or a free host that sleeps, so a temporary outage must not lock users
    /// out; a revoked/expired/tampered session still fails closed immediately.
    static let graceInterval: TimeInterval = 7 * 24 * 60 * 60
    static let clockSkewTolerance: TimeInterval = 120  // seconds allowed for clock drift
    static let requestTimeout: TimeInterval = 15

    /// Stable lookup file published by the dashboard launcher. When the
    /// dashboard is started it writes its current public URL into this JSON
    /// file, so the app always finds the live dashboard even when a tunnel
    /// URL changes: `{ "license_server_url": "https://..." }`.
    static let serverLookupURL = URL(
        string: "https://raw.githubusercontent.com/mrcyziakhan/mrcy-official/main/server.json"
    )!
    /// Uncached GitHub API view of the same lookup file (used as a fallback
    /// when the raw CDN still serves a stale URL right after a restart).
    static let serverLookupApiURL = URL(
        string: "https://api.github.com/repos/mrcyziakhan/mrcy-official/contents/server.json"
    )!
    private static let serverCacheKey = "mercy.license.server.url.v2"

    /// HTTPS base URL of the web Admin Dashboard API, pinned in Info.plist
    /// (`MercyLicenseServerURL`). When empty, the app resolves the URL from
    /// `serverLookupURL` and caches the last working value.
    static var serverBaseURL: URL? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "MercyLicenseServerURL") as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https" else {
            return nil
        }
        return url
    }

    static var cachedServerBaseURL: URL? {
        guard let raw = UserDefaults.standard.string(forKey: serverCacheKey),
              let url = URL(string: raw),
              url.scheme?.lowercased() == "https" else {
            return nil
        }
        return url
    }

    /// Resolves the dashboard base URL: pinned Info.plist value first, then the
    /// live lookup file, then the last cached working URL.
    /// - Parameter fresh: skips the CDN-cached raw file and asks the GitHub API
    ///   first, which is only needed right after the dashboard moved to a new
    ///   tunnel URL.
    static func resolveServerBaseURL(fresh: Bool = false) async -> URL? {
        if let pinned = serverBaseURL { return pinned }

        // Remember the live URL: without this every feature-list load, download
        // and license call re-fetched the lookup file over the network and
        // waited on its timeout whenever raw.githubusercontent was slow.
        if !fresh {
            resolveLock.lock()
            if let cached = resolvedBaseCache, Date().timeIntervalSince(cached.at) < resolvedBaseCacheTTL {
                let url = cached.url
                resolveLock.unlock()
                return url
            }
            resolveLock.unlock()

            // Persisted resolved URL from an earlier session (6h): skips the
            // lookup fetch entirely on app start. If the tunnel moved, the
            // request fails and the retry path below fetches a fresh lookup.
            if let stored = UserDefaults.standard.string(forKey: resolvedURLKey),
               let storedAt = UserDefaults.standard.object(forKey: resolvedAtKey) as? Date,
               Date().timeIntervalSince(storedAt) < persistedResolvedTTL,
               let storedURL = URL(string: stored),
               storedURL.scheme?.lowercased() == "https" {
                rememberResolvedBase(storedURL)
                return storedURL
            }
        }

        if fresh, let url = await fetchLookupURL(api: true) {
            rememberResolvedBase(url)
            return url
        }
        if let url = await fetchLookupURL(api: false) {
            rememberResolvedBase(url)
            return url
        }
        if fresh { return cachedServerBaseURL }
        return cachedServerBaseURL
    }

    private static let resolveLock = NSLock()
    private static var resolvedBaseCache: (url: URL, at: Date)?
    private static let resolvedBaseCacheTTL: TimeInterval = 120
    private static let persistedResolvedTTL: TimeInterval = 6 * 60 * 60
    private static let resolvedURLKey = "mercy.license.resolved.url.v2"
    private static let resolvedAtKey = "mercy.license.resolved.at.v2"

    private static func rememberResolvedBase(_ url: URL) {
        resolveLock.lock()
        resolvedBaseCache = (url, Date())
        resolveLock.unlock()
        UserDefaults.standard.set(url.absoluteString, forKey: resolvedURLKey)
        UserDefaults.standard.set(Date(), forKey: resolvedAtKey)
    }

    private static func fetchLookupURL(api: Bool) async -> URL? {
        var request = URLRequest(url: api ? serverLookupApiURL : serverLookupURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 8
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }

        var payload = data
        if api {
            // Contents API wraps the file: { "content": "<base64>", "encoding": "base64" }
            guard let wrapper = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let encoded = wrapper["content"] as? String,
                  let decoded = Data(base64Encoded: encoded.filter { !$0.isWhitespace }) else {
                return nil
            }
            payload = decoded
        }

        guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let raw = json["license_server_url"] as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme?.lowercased() == "https" else { return nil }
        UserDefaults.standard.set(url.absoluteString, forKey: serverCacheKey)
        return url
    }

    /// Shared HMAC secret used to verify server-signed license responses.
    /// Stored XOR-obfuscated so the literal never appears in the binary strings.
    /// Must match `LICENSE_HMAC_SECRET` on the Admin Dashboard server.
    static var signingSecret: Data {
        MercyObfuscation.decode([
            0x17, 0x24, 0x3A, 0x2C, 0x2F, 0x50, 0xC8, 0xC2, 0xD1, 0xDC, 0xEE, 0xF4,
            0xEB, 0x98, 0xEF, 0x8A, 0x8D, 0x9F, 0x91, 0x91, 0xA1, 0xC0, 0xA7, 0xBE,
            0x41, 0x5B, 0x55, 0x43, 0x33, 0x66, 0x64, 0x72, 0x74, 0x06, 0x0D, 0x62,
            0x1B, 0x18
        ])
    }

    static var activatePath: String {
        MercyObfuscation.decodeString([
            0x75, 0x00, 0x18, 0x06, 0x59, 0x0B, 0xB5, 0xA4, 0xFE, 0xF0, 0xC3, 0xC2,
            0xC0, 0xC6, 0xD9, 0xB0, 0xE5, 0xB0, 0xBB, 0xAB, 0x8F, 0x9B, 0x95, 0x8F,
            0x67
        ])
    }

    static var verifyPath: String {
        MercyObfuscation.decodeString([
            0x75, 0x00, 0x18, 0x06, 0x59, 0x0B, 0xB5, 0xA4, 0xFE, 0xF0, 0xC3, 0xC2,
            0xC0, 0xC6, 0xD9, 0xB0, 0xE5, 0xA7, 0xBD, 0xAD, 0x8F, 0x8B, 0x8D
        ])
    }

    static var deactivatePath: String {
        MercyObfuscation.decodeString([
            0x75, 0x00, 0x18, 0x06, 0x59, 0x0B, 0xB5, 0xA4, 0xFE, 0xF0, 0xC3, 0xC2,
            0xC0, 0xC6, 0xD9, 0xB0, 0xE5, 0xB5, 0xBD, 0xBE, 0x85, 0x99, 0x9D, 0x8D,
            0x63, 0x7D, 0x75
        ])
    }

    /// Optional SHA-256 hashes of pinned server certificate public keys,
    /// configured through Info.plist (`MercyLicensePinnedKeyHashes`).
    static var pinnedKeyHashes: Set<String> {
        guard let list = Bundle.main.object(forInfoDictionaryKey: "MercyLicensePinnedKeyHashes") as? [String] else {
            return []
        }
        return Set(list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
    }

    static var enforceAntiHook: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "MercyEnforceAntiHook") as? Bool) == true
    }
}

/// Built-in master key that unlocks the app without contacting the license
/// server. The session it creates is still HMAC-signed with the app secret and
/// stored through the normal integrity-protected Keychain layer, so every
/// local validity check (`MercyLicenseValidator`) passes unchanged.
enum MercyMasterKey {
    static let key = "TABIPAPA"
    private static let maskedKey = "TABI••••"
    private static let expiresAt = "2099-12-31T23:59:59Z"

    /// Case-insensitive, whitespace-tolerant match against the master key.
    static func matches(_ input: String) -> Bool {
        input.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == key
    }

    static func makeSession(now: Date = Date()) -> MercyLicenseSession {
        let nonce = MercyLicenseCrypto.randomNonce()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let issuedAt = formatter.string(from: now)
        let sessionToken = "mercy-master-" + String(nonce.prefix(8))
        let canonical = MercyLicenseCrypto.signaturePayload(
            licenseKey: key,
            maskedKey: maskedKey,
            status: "active",
            expiresAt: expiresAt,
            deviceFingerprint: MercyLicenseCrypto.deviceFingerprint(),
            sessionToken: sessionToken,
            issuedAt: issuedAt,
            nonce: nonce
        )
        let signature = MercyLicenseCrypto.hmacSHA256(
            canonical,
            secret: MercyLicenseConfiguration.signingSecret
        )
        return MercyLicenseSession(
            key: key,
            maskedKey: maskedKey,
            status: "active",
            expiresAt: expiresAt,
            issuedAt: issuedAt,
            nonce: nonce,
            sessionToken: sessionToken,
            signature: signature,
            lastVerifiedAt: now,
            integrity: ""
        )
    }
}
