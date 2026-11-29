import CommonCrypto
import Foundation
import Security

/// Stores a single encrypted app-level note in ~/.pterm/note.enc.
final class AppNoteStore {
    private enum Constants {
        static let service = "com.pterm.workspace-notes"
        static let account = "encryption-key"
        static let keyLength = 32
        static let ivLength = kCCBlockSizeAES128
        static let saltLength = 16
        static let magic = "PTN1".data(using: .utf8)!
        static let noteFileName = "note.enc"
    }

    private let rootDirectory: URL
    private let fileManager: FileManager
    private var cachedKey: Data?

    init(rootDirectory: URL = PtermDirectories.base, fileManager: FileManager = .default) {
        self.rootDirectory = rootDirectory
        self.fileManager = fileManager
    }

    func hasStoredNote() -> Bool {
        fileManager.fileExists(atPath: noteURL.path)
    }

    func loadNote() throws -> String? {
        let url = noteURL
        guard fileManager.fileExists(atPath: url.path) else {
            return nil
        }

        let data = try Data(contentsOf: url)
        // A stored note was encrypted with a key that already existed. Creating a key
        // here would only hide that the one the note needs is gone.
        guard let key = try loadExistingKey() else {
            throw AppNoteError.keyMissing
        }
        let plaintext: Data
        do {
            plaintext = try decrypt(data, using: key)
        } catch {
            throw AppNoteError.undecryptable
        }
        guard let note = String(data: plaintext, encoding: .utf8) else {
            throw AppNoteError.undecryptable
        }
        return note
    }

    /// Moves a stored note that can no longer be decrypted out of the way and returns
    /// where it was kept, so that notes can start again without destroying it.
    @discardableResult
    func setAsideUnreadableNote() throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "note.unreadable-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(8)).enc"
        let destination = rootDirectory.appendingPathComponent(name)
        try fileManager.moveItem(at: noteURL, to: destination)
        return destination
    }

    func saveNote(_ note: String) throws {
        try fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        let key = try keyForWriting()
        let ciphertext = try encrypt(Data(note.utf8), using: key)
        try AtomicFileWriter.write(ciphertext, to: noteURL, permissions: 0o600)
    }

    func exportNoteForTransfer() throws -> String? {
        try loadNote()
    }

    /// Replaces the stored note with one taken from an export. A stored note that cannot
    /// be decrypted is kept aside rather than overwritten, because the import is then the
    /// way out of losing its key.
    func importTransferredNote(_ note: String) throws {
        do {
            _ = try loadNote()
        } catch AppNoteError.keyMissing, AppNoteError.undecryptable {
            try setAsideUnreadableNote()
        }
        try saveNote(note)
    }

    func exportEncryptionKey() throws -> Data {
        try keyForWriting()
    }

    func importEncryptionKey(_ key: Data) throws {
        guard key.count == Constants.keyLength else {
            throw AppNoteError.invalidKeyLength
        }
        do {
            try ProfileSecretStore.delete(Self.keyItem)
            try ProfileSecretStore.add(Self.keyItem, key)
        } catch {
            throw Self.noteError(for: error)
        }
        cachedKey = key
    }

    private static let keyItem = ProfileSecretStore.Item(service: Constants.service, account: Constants.account)

    private static func noteError(for error: Error) -> Error {
        if case ProfileSecretStore.Failure.keychain(let status) = error {
            return AppNoteError.keychain(status)
        }
        return error
    }

    private var noteURL: URL {
        rootDirectory.appendingPathComponent(Constants.noteFileName)
    }

    private func loadExistingKey() throws -> Data? {
        if let cachedKey {
            return cachedKey
        }
        let stored: Data?
        do {
            stored = try ProfileSecretStore.load(Self.keyItem)
        } catch {
            throw Self.noteError(for: error)
        }
        guard let stored else { return nil }
        guard stored.count == Constants.keyLength else {
            throw AppNoteError.invalidKeyLength
        }
        cachedKey = stored
        return stored
    }

    /// The key to encrypt with. A key is created only when there is no stored note: a
    /// stored note without its key has to be resolved by the user, not overwritten.
    private func keyForWriting() throws -> Data {
        if let existing = try loadExistingKey() {
            return existing
        }
        guard !hasStoredNote() else {
            throw AppNoteError.keyMissing
        }

        var key = Data(count: Constants.keyLength)
        let result = key.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, Constants.keyLength, bytes.baseAddress!)
        }
        guard result == errSecSuccess else {
            throw AppNoteError.randomFailure
        }

        do {
            try ProfileSecretStore.add(Self.keyItem, key)
        } catch {
            throw Self.noteError(for: error)
        }
        cachedKey = key
        return key
    }

    private func encrypt(_ plaintext: Data, using key: Data) throws -> Data {
        var salt = Data(count: Constants.saltLength)
        var iv = Data(count: Constants.ivLength)
        let saltStatus = salt.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, Constants.saltLength, bytes.baseAddress!)
        }
        let ivStatus = iv.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, Constants.ivLength, bytes.baseAddress!)
        }
        guard saltStatus == errSecSuccess, ivStatus == errSecSuccess else {
            throw AppNoteError.randomFailure
        }

        let crypt = try crypt(operation: CCOperation(kCCEncrypt),
                              input: plaintext, key: key, iv: iv)
        return Constants.magic + salt + iv + crypt
    }

    private func decrypt(_ ciphertext: Data, using key: Data) throws -> Data {
        let prefixLength = Constants.magic.count + Constants.saltLength + Constants.ivLength
        guard ciphertext.count >= prefixLength,
              ciphertext.prefix(Constants.magic.count) == Constants.magic else {
            throw AppNoteError.invalidFormat
        }
        let ivRange = (Constants.magic.count + Constants.saltLength)..<(Constants.magic.count + Constants.saltLength + Constants.ivLength)
        let bodyRange = (Constants.magic.count + Constants.saltLength + Constants.ivLength)..<ciphertext.count
        let iv = ciphertext.subdata(in: ivRange)
        let body = ciphertext.subdata(in: bodyRange)
        return try crypt(operation: CCOperation(kCCDecrypt),
                         input: body, key: key, iv: iv)
    }

    private func crypt(operation: CCOperation, input: Data, key: Data, iv: Data) throws -> Data {
        var output = Data(count: input.count + kCCBlockSizeAES128)
        let outputCapacity = output.count
        var outLength = 0

        let status = output.withUnsafeMutableBytes { outputBytes in
            input.withUnsafeBytes { inputBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            operation,
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, key.count,
                            ivBytes.baseAddress,
                            inputBytes.baseAddress, input.count,
                            outputBytes.baseAddress, outputCapacity,
                            &outLength
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else {
            throw AppNoteError.crypto(status)
        }
        output.removeSubrange(outLength..<output.count)
        return output
    }
}

enum AppNoteError: Error, Equatable {
    case keychain(OSStatus)
    case crypto(CCCryptorStatus)
    case invalidFormat
    case invalidKeyLength
    case randomFailure
    /// A note is stored but the key it was encrypted with is not in the key store.
    case keyMissing
    /// A note is stored but the key in the key store does not decrypt it.
    case undecryptable
}

extension AppNoteError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .keychain(let status):
            let detail = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
            return "The Keychain could not be used for the notes key: \(detail)"
        case .crypto(let status):
            return "The notes could not be encrypted (CommonCrypto status \(status))."
        case .invalidFormat:
            return "The stored notes file is not in the pterm notes format."
        case .invalidKeyLength:
            return "The notes key in the Keychain has an unexpected length."
        case .randomFailure:
            return "Secure random data for the notes could not be generated."
        case .keyMissing:
            return "The encryption key for the stored notes is no longer in the Keychain."
        case .undecryptable:
            return "The stored notes cannot be decrypted with the key in the Keychain."
        }
    }
}
