import Foundation
import Security

/// Keeps the keys that encrypt a profile's data.
///
/// The user's own profile (~/.pterm) keeps them in the login Keychain. Every other profile
/// root — one given at launch, or the one a test injects — keeps them inside itself, so
/// that nothing running against another profile can read, replace or delete the user's
/// keys. Such a profile is as private as its directory, which is created 0700.
enum ProfileSecretStore {
    struct Item {
        let service: String
        let account: String
    }

    enum Failure: Error, Equatable {
        case keychain(OSStatus)
        case alreadyExists
    }

    static func load(_ item: Item) throws -> Data? {
        guard PtermDirectories.isUserProfile else {
            let url = fileURL(for: item)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try Data(contentsOf: url)
        }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: item.service,
            kSecAttrAccount: item.account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw Failure.keychain(status)
        }
        return data
    }

    /// Stores a key that does not exist yet.
    static func add(_ item: Item, _ data: Data) throws {
        guard PtermDirectories.isUserProfile else {
            let url = fileURL(for: item)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            // Exclusive creation: an existing key is never replaced by adding.
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else {
                if errno == EEXIST { throw Failure.alreadyExists }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { close(fd) }
            let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard written == data.count else { throw CocoaError(.fileWriteUnknown) }
            return
        }
        let attributes: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: item.service,
            kSecAttrAccount: item.account,
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData: data
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure.keychain(status) }
    }

    /// Removes a key. A key that does not exist is already removed.
    static func delete(_ item: Item) throws {
        guard PtermDirectories.isUserProfile else {
            let url = fileURL(for: item)
            guard FileManager.default.fileExists(atPath: url.path) else { return }
            try FileManager.default.removeItem(at: url)
            return
        }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: item.service,
            kSecAttrAccount: item.account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Failure.keychain(status)
        }
    }

    private static func fileURL(for item: Item) -> URL {
        PtermDirectories.base
            .appendingPathComponent("keys", isDirectory: true)
            .appendingPathComponent(item.service, isDirectory: true)
            .appendingPathComponent(item.account)
    }
}
