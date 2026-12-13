import Foundation
import Security
import SyncKit

/// Where the sync key is kept. The app uses the iCloud Keychain; tests use memory.
protocol SyncKeyStore: Sendable {
    /// Every sync key this device holds, `preferred` first when it is among them, then the
    /// most recently stored.
    func keys(preferring preferred: SyncKeyID?) throws -> [SyncKey]
    func save(_ key: SyncKey) throws
}

enum SyncKeyStoreError: Error, Equatable {
    case keychain(OSStatus)
}

/// The sync key in the iCloud Keychain (docs/PLAN.md §7): a generic password item that
/// syncs end-to-end encrypted to the person's other devices (`kSecAttrSynchronizable`),
/// readable after the first unlock so background sync can use it. One item per key, under a
/// fixed service with the key ID as the account, so a key that lost a race (or an older
/// one) never overwrites another. The key's bytes are never logged.
struct KeychainSyncKeyStore: SyncKeyStore {
    static let service = "app.madegood.sync-key"

    var service = Self.service

    func keys(preferring preferred: SyncKeyID?) throws -> [SyncKey] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanTrue!,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            throw SyncKeyStoreError.keychain(status)
        }
        let dated: [(key: SyncKey, date: Date)] = items.compactMap { item in
            // An item whose data isn't a valid key (or whose account isn't its ID) is ignored.
            guard let data = item[kSecValueData as String] as? Data, let key = try? SyncKey(rawRepresentation: data),
                (item[kSecAttrAccount as String] as? String) == key.id.hex
            else { return nil }
            return (key, item[kSecAttrModificationDate as String] as? Date ?? .distantPast)
        }
        return Self.ordered(dated, preferring: preferred)
    }

    func save(_ key: SyncKey) throws {
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.id.hex,
            kSecAttrSynchronizable as String: kCFBooleanTrue!,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecAttrLabel as String: "MadeGood sync key",
            kSecValueData as String: key.rawRepresentation,
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        // The same key is already there (its ID names it): nothing to do.
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            throw SyncKeyStoreError.keychain(status)
        }
    }

    /// Removes every key this store holds. Tests only: the app never deletes a sync key.
    func removeAll() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func ordered(_ keys: [(key: SyncKey, date: Date)], preferring preferred: SyncKeyID?) -> [SyncKey] {
        keys.sorted { a, b in
            if (a.key.id == preferred) != (b.key.id == preferred) { return a.key.id == preferred }
            if a.date != b.date { return a.date > b.date }
            return a.key.id.hex < b.key.id.hex
        }
        .map(\.key)
    }
}

/// Keys in memory, for tests and for simulating the iCloud Keychain between two devices.
final class MemorySyncKeyStore: SyncKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(key: SyncKey, date: Date)] = []
    private var counter = 0.0

    init(_ keys: [SyncKey] = []) {
        for key in keys { try? save(key) }
    }

    func keys(preferring preferred: SyncKeyID?) throws -> [SyncKey] {
        lock.withLock { KeychainSyncKeyStore.ordered(stored, preferring: preferred) }
    }

    func save(_ key: SyncKey) throws {
        lock.withLock {
            guard !stored.contains(where: { $0.key == key }) else { return }
            counter += 1
            stored.append((key, Date(timeIntervalSince1970: counter)))
        }
    }
}
