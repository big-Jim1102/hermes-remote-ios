import Foundation
import Security

/// Everything the app needs to reach Hermes. Never bundled in the IPA: it arrives by
/// scanning the pairing QR on the PC (or pasting its JSON) and lives only in the Keychain.
struct Credentials: Codable, Equatable {
    var url: String          // e.g. https://hermes.dttech.ca
    var cfClientId: String   // Cloudflare Access service token ID   (layer 1: device token)
    var cfClientSecret: String
    var apiKey: String       // Hermes API_SERVER_KEY                (layer 2: Hermes checks it)
    var wsToken: String?     // Gateway session token for the live connection (v2 pairing)

    enum CodingKeys: String, CodingKey {
        case url
        case cfClientId = "cf_id"
        case cfClientSecret = "cf_secret"
        case apiKey = "key"
        case wsToken = "ws"
    }

    var hasLiveToken: Bool { !(wsToken ?? "").isEmpty }

    var baseURL: URL? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed),
              u.scheme == "https" else { return nil }  // never send secrets over plain http
        return u
    }

    /// Parses the pairing payload: {"v":1,"url":...,"cf_id":...,"cf_secret":...,"key":...}
    static func fromPairing(_ text: String) throws -> Credentials {
        guard let data = text.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8) else {
            throw PairingError.invalid
        }
        let creds: Credentials
        do { creds = try JSONDecoder().decode(Credentials.self, from: data) } catch { throw PairingError.invalid }
        guard creds.baseURL != nil else { throw PairingError.notHTTPS }
        guard !creds.apiKey.isEmpty, !creds.cfClientId.isEmpty, !creds.cfClientSecret.isEmpty, creds.hasLiveToken else {
            throw PairingError.missingFields
        }
        return creds
    }
}

enum PairingError: LocalizedError {
    case invalid, notHTTPS, missingFields
    var errorDescription: String? {
        switch self {
        case .invalid: return "That isn't a Hermes pairing code."
        case .notHTTPS: return "The server address must start with https://"
        case .missingFields: return "The pairing code is missing a token or key."
        }
    }
}

enum Keychain {
    private static let service = "ca.dttech.HermesRemote"
    private static let account = "credentials"

    static func save(_ creds: Credentials) throws {
        let data = try JSONEncoder().encode(creds)
        delete()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            // Only readable while the phone is unlocked, never synced to iCloud or restored to another device.
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    static func load() -> Credentials? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(Credentials.self, from: data)
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
