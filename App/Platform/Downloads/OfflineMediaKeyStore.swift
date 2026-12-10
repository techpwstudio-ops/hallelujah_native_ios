import Foundation
import Security

/// The one AES-256 key that encrypts this install's downloads
/// (`OfflineMediaCrypto`). The Flutter app keeps its key the same way
/// (`lib/services/offline/offline_media_vault.dart`).
///
/// Kept in the Keychain as `AfterFirstUnlockThisDeviceOnly`: readable in the
/// background once the phone has been unlocked once since boot (downloads
/// finish in the background), never copied into a backup or onto another
/// phone. That is the point: a download copied off the phone, or restored
/// onto another one, cannot be played.
///
/// A key is created only when the Keychain says, positively, that there is
/// none (`errSecItemNotFound`). Any other failure (most often the phone has
/// not been unlocked since it booted) answers nil and creates nothing, since
/// a new key over a key we merely failed to read would make every saved
/// download unplayable.
final class OfflineMediaKeyStore: @unchecked Sendable {
    static let shared = OfflineMediaKeyStore()

    private let service: String
    private let account = "offline_media_key_v1"
    private let lock = NSLock()
    private var cached: [UInt8]?

    init(service: String = (Bundle.main.bundleIdentifier ?? "com.hallelujah.user") + ".offline") {
        self.service = service
    }

    /// The key, or nil when the Keychain cannot be read right now.
    /// `create` false only reads: playback never needs to create one,
    /// since a file it could open was encrypted with an existing key.
    func key(create: Bool = true) -> [UInt8]? {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }

        switch read() {
        case .found(let key):
            cached = key
            return key
        case .failed:
            return nil
        case .missing:
            guard create, let key = try? OfflineMediaCrypto.newKey() else { return nil }
            var attributes = baseQuery()
            attributes[kSecValueData as String] = Data(key)
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let status = SecItemAdd(attributes as CFDictionary, nil)
            if status == errSecSuccess {
                cached = key
                return key
            }
            // Another process (an app extension) got there first: use its key.
            if status == errSecDuplicateItem, case .found(let existing) = read() {
                cached = existing
                return existing
            }
            return nil
        }
    }

    private enum ReadResult { case found([UInt8]), missing, failed }

    private func read() -> ReadResult {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, data.count == OfflineMediaCrypto.keyLength else { return .failed }
            return .found([UInt8](data))
        case errSecItemNotFound:
            return .missing
        default:
            return .failed
        }
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}
