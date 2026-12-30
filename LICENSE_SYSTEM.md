# Mercy External — License Key System

The old licensing backend (`shafaykeyauthadmin.lovable.app` verify-license, plain
`UserDefaults` key/token storage) has been completely removed from the app.
The visible UI, layout, colors, buttons, and all existing features are unchanged.

The app now uses a server-backed License Key System intended to be managed by
the web **Admin Dashboard** you will create (generate keys, activate/deactivate/
revoke, expiry dates & durations, users, device activations, activity log).

## 1. Configure the app before shipping

The Admin Dashboard lives in `dashboard/` (see `dashboard/README.md`). Start it
with `node dashboard/launch.js` (or `start-dashboard.bat`): it serves the web
dashboard on `http://localhost:8787`, opens a public HTTPS tunnel, and
publishes that URL to the app's lookup file
(`https://raw.githubusercontent.com/mansoka3rd-cloud/mercy-external-connect/main/server.json`).

In `ThreeOneOSSix/Info.plist`:

| Key | Value |
|---|---|
| `MercyLicenseServerURL` | Optional pinned dashboard URL (HTTPS only). Leave empty to let the app resolve the live URL from the lookup file above. |
| `MercyLicensePinnedKeyHashes` | Array of lowercase hex SHA-256 hashes of the server's public-key bytes (`SecKeyCopyExternalRepresentation`, optional but recommended) |
| `MercyEnforceAntiHook` | `true` to also block Frida/Cycript-style instrumentation (optional) |

On the server set `LICENSE_HMAC_SECRET` to the same secret compiled into
`ThreeOneOSSix/helpers/MercyLicenseConfiguration.swift` (`signingSecret`,
XOR-obfuscated; decoded value is `MERCY-LICENSE-SIGNING-SECRET-CHANGE-ME`).
**Replace this secret with your own long random value before release.**

The signed offline grace window is 7 days so a home-hosted dashboard or a
sleeping free host does not lock users out; revoked, expired, tampered or
signature-invalid sessions still fail closed immediately.

## 2. API contract

All three endpoints are `POST` with `Content-Type: application/json` at the
configured `MercyLicenseServerURL`:

### `POST /api/v1/licenses/activate`
Request:
```json
{
  "key": "XXXX-XXXX-XXXX-XXXX",
  "device_id": "<IDFV UUID>",
  "device_fingerprint": "<SHA-256 sent by app>",
  "product_identifier": "mercy_external",
  "app_version": "3.2.10",
  "nonce": "<random 32-hex challenge>"
}
```

### `POST /api/v1/licenses/verify`
Same body plus `"session_token": "<token from activation>"`.

### `POST /api/v1/licenses/deactivate`
`"session_token"`, `"device_fingerprint"`, `"product_identifier"`.

### Success response (activate / verify)
```json
{
  "status": "active",
  "masked_key": "XXXX-••••-••••-XXXX",
  "expires_at": "2027-01-31T23:59:59Z",
  "issued_at": "2026-12-28T00:00:00Z",
  "session_token": "<opaque session token>",
  "nonce": "<exact nonce from the request>",
  "signature": "<hex HMAC-SHA256>",
  "update_required": false,
  "update_url": null
}
```
`status` must be `active` or `valid`. Revoked / inactive / expired statuses or
HTTP 401/403/410 immediately terminate access.

### HMAC signature
The server signs this exact canonical string with `LICENSE_HMAC_SECRET`
(HMAC-SHA256, lowercase hex):

```
mercy_external|<key>|<masked_key>|<status>|<expires_at>|<device_fingerprint>|<session_token>|<issued_at>|<nonce>
```

`|` separates fields in that exact order. `device_fingerprint` is the value the
app sent in the request (binds the license to this device). The response `nonce`
must equal the request `nonce` (replay protection).

## 3. Validity & security behavior

- **Activation:** nonce + HMAC signature verification, expiry-window check,
  device binding, integrity guard, then Keychain storage.
- **Launch verification:** signed offline check (Keychain integrity HMAC,
  server HMAC signature, status/expiry, 15-minute signed grace window) followed
  by online `/verify`. Revocation, expiry, tampering, or signature/replay
  failures fail closed.
- **Storage:** Keychain (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`), no
  plain `UserDefaults` key or token storage.
- **Transport:** ephemeral `URLSession` without cache, optional TLS public-key
  pinning, HTTPS-only configuration.
- **Code hardening:** XOR-obfuscated secret, endpoint paths and Keychain
  identifiers; debugger and dynamic-instrumentation checks that do not disturb
  the existing sandbox/kernel backend.

## 4. Master key

`MercyMasterKey` (in `helpers/MercyLicenseConfiguration.swift`) embeds the
offline master key `TABIPAPA`. Entering it on the activation screen creates a
locally HMAC-signed session (status `active`, expiry `2099-12-31T23:59:59Z`)
that is saved through the normal Keychain/integrity layer and skips all license
server calls on launch. Matching is case-insensitive and whitespace-tolerant.
Remove `MercyMasterKey` before a public release if the master key should not
ship in the binary.

## 5. Rebrand

All legacy branding identifiers and user-facing strings in the project were
replaced with `Mercy External` / `Mercy` / `mercy`, including UI labels, source
symbols, UserDefaults keys, and developer credit text (`Developer`).
