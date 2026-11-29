import CommonCrypto
import CryptoKit
import Foundation
import Security

struct AuditConfiguration: Equatable {
    var enabled: Bool
    var retentionDays: Int?
    var encryption: Bool

    static let disabled = AuditConfiguration(enabled: false, retentionDays: nil, encryption: false)
}

final class TerminalAuditLogger {
    private enum WriteBuffer {
        static let flushThreshold = 16 * 1024
    }

    private enum EncryptionFrame {
        static let magic = "PTAE1".data(using: .utf8)!
        static let ivLength = kCCBlockSizeAES128
        static let headerLength = magic.count + ivLength + MemoryLayout<UInt32>.size
    }

    private struct Header: Encodable {
        let version: Int
        let width: Int
        let height: Int
        let timestamp: Int64
        let timezone: String
        let env: [String: String]
        let workspace: String
        let terminal: String
        let session_id: String
        let host: String
        let user: String
    }

    private let rootDirectory: URL
    private let sessionID: UUID
    private let timeZoneIdentifier: String
    private let termEnv: String
    private let workspaceNameProvider: () -> String
    private let terminalNameProvider: () -> String
    private let sizeProvider: () -> (cols: Int, rows: Int)
    private let keyProvider: () throws -> SymmetricKey
    private let nowProvider: () -> Date
    private let encryptionEnabled: Bool
    private var startDate: Date
    private var currentDayKey: String?
    private var fileHandle: FileHandle?
    private var pendingWriteBuffer = Data()
    private var headerWritten = false
    private var eventCount = 0
    private var hmacAccumulator = Data()
    private let queue = DispatchQueue(label: "pterm.audit.logger")

    init(rootDirectory: URL = PtermDirectories.audit,
         sessionID: UUID,
         timeZoneIdentifier: String = TimeZone.current.identifier,
         termEnv: String,
         encryptionEnabled: Bool = false,
         workspaceNameProvider: @escaping () -> String,
         terminalNameProvider: @escaping () -> String,
         sizeProvider: @escaping () -> (cols: Int, rows: Int),
         keyProvider: @escaping () throws -> SymmetricKey = { try AuditKeyStore.loadOrCreateKey() },
         nowProvider: @escaping () -> Date = Date.init) {
        self.rootDirectory = rootDirectory
        self.sessionID = sessionID
        self.timeZoneIdentifier = timeZoneIdentifier
        self.termEnv = termEnv
        self.encryptionEnabled = encryptionEnabled
        self.workspaceNameProvider = workspaceNameProvider
        self.terminalNameProvider = terminalNameProvider
        self.sizeProvider = sizeProvider
        self.keyProvider = keyProvider
        self.nowProvider = nowProvider
        self.startDate = nowProvider()
    }

    deinit {
        close()
    }

    func recordInput(_ data: Data) {
        recordEvent(type: "i", data: data)
    }

    func recordOutput(_ data: Data) {
        recordEvent(type: "o", data: data)
    }

    func close() {
        queue.sync {
            try? flushPendingBuffer()
            try? fileHandle?.synchronize()
            try? fileHandle?.close()
            fileHandle = nil
        }
    }

    func flush() {
        queue.sync {
            try? flushPendingBuffer()
            try? fileHandle?.synchronize()
        }
    }

    func cleanupExpiredLogs(retentionDays: Int?) throws {
        guard let retentionDays else { return }
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let calendar = Calendar(identifier: .gregorian)
        let cutoff = calendar.startOfDay(for: nowProvider().addingTimeInterval(TimeInterval(-retentionDays * 24 * 60 * 60)))
        let dayDirs = try FileManager.default.contentsOfDirectory(at: rootDirectory,
                                                                  includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles])
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"

        for dir in dayDirs {
            guard let date = formatter.date(from: dir.lastPathComponent), date < cutoff else {
                continue
            }
            try FileManager.default.removeItem(at: dir)
        }
    }

    private func recordEvent(type: String, data: Data) {
        queue.async {
            do {
                try self.rotateIfNeeded()
                try self.writeHeaderIfNeeded()
                let elapsed = self.nowProvider().timeIntervalSince(self.startDate)
                let payload = [AuditJSON.number(elapsed), .string(type), .string(Self.rawJSONString(from: data))]
                let line = try AuditJSON.encodeArray(payload)
                try self.append(line)
                self.hmacAccumulator.append(line)
                self.eventCount += 1
                if self.eventCount.isMultiple(of: 100) {
                    try self.appendHMACLine(elapsed: elapsed)
                }
            } catch {
                fatalError("Audit logging failed: \(error)")
            }
        }
    }

    private static func rawJSONString(from data: Data) -> String {
        String(data: data, encoding: .isoLatin1) ?? ""
    }

    private func rotateIfNeeded() throws {
        let dayKey = AuditPathBuilder.dayString(for: nowProvider(), timeZoneIdentifier: timeZoneIdentifier)
        if currentDayKey == dayKey {
            return
        }

        try flushPendingBuffer()
        try fileHandle?.synchronize()
        try fileHandle?.close()
        fileHandle = nil
        pendingWriteBuffer.removeAll(keepingCapacity: true)
        headerWritten = false
        eventCount = 0
        hmacAccumulator.removeAll(keepingCapacity: true)
        startDate = nowProvider()
        currentDayKey = dayKey

        let workspace = FileNameSanitizer.sanitize(workspaceNameProvider(), fallback: "Uncategorized")
        let terminal = FileNameSanitizer.sanitize(terminalNameProvider(), fallback: "terminal")
        let fileName = "\(terminal)_\(sessionID.uuidString.prefix(6)).cast"
        let directory = rootDirectory
            .appendingPathComponent(dayKey)
            .appendingPathComponent(workspace)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fileURL = directory.appendingPathComponent(fileName)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil,
                                           attributes: [.posixPermissions: 0o600])
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        fileHandle = try FileHandle(forWritingTo: fileURL)
        try fileHandle?.seekToEnd()
    }

    private func writeHeaderIfNeeded() throws {
        guard !headerWritten else { return }
        let size = sizeProvider()
        let header = Header(
            version: 2,
            width: size.cols,
            height: size.rows,
            timestamp: Int64(startDate.timeIntervalSince1970),
            timezone: timeZoneIdentifier,
            env: ["TERM": termEnv],
            workspace: workspaceNameProvider(),
            terminal: terminalNameProvider(),
            session_id: sessionID.uuidString,
            host: ProcessInfo.processInfo.hostName,
            user: NSUserName()
        )
        let headerData = try JSONEncoder().encode(header) + Data([0x0A])
        try append(headerData)
        headerWritten = true
    }

    private func appendHMACLine(elapsed: TimeInterval) throws {
        let key = try keyProvider()
        let digest = HMAC<SHA256>.authenticationCode(for: hmacAccumulator, using: key)
        let hash = digest.map { String(format: "%02x", $0) }.joined()
        let line = try AuditJSON.encodeArray([.number(elapsed), .string("h"), .string("hmac-sha256:\(hash)")])
        try append(line)
        hmacAccumulator.removeAll(keepingCapacity: true)
    }

    private func append(_ data: Data) throws {
        let payload = encryptionEnabled ? try encryptFrame(data) : data
        pendingWriteBuffer.append(payload)
        if pendingWriteBuffer.count >= WriteBuffer.flushThreshold {
            try flushPendingBuffer()
        }
    }

    private func flushPendingBuffer() throws {
        guard !pendingWriteBuffer.isEmpty else { return }
        try fileHandle?.write(contentsOf: pendingWriteBuffer)
        pendingWriteBuffer.removeAll(keepingCapacity: true)
    }

    private func encryptFrame(_ plaintext: Data) throws -> Data {
        let key = try keyProvider()
        let keyData = key.withUnsafeBytes { Data($0) }
        var iv = Data(count: EncryptionFrame.ivLength)
        let randomStatus = iv.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, EncryptionFrame.ivLength, bytes.baseAddress!)
        }
        guard randomStatus == errSecSuccess else {
            throw CocoaError(.fileWriteUnknown)
        }

        let ciphertext = try crypt(
            operation: CCOperation(kCCEncrypt),
            input: plaintext,
            key: keyData,
            iv: iv
        )
        var frame = Data()
        frame.reserveCapacity(EncryptionFrame.headerLength + ciphertext.count)
        frame.append(EncryptionFrame.magic)
        frame.append(iv)
        var bodyLength = UInt32(ciphertext.count).bigEndian
        withUnsafeBytes(of: &bodyLength) { frame.append(contentsOf: $0) }
        frame.append(ciphertext)
        return frame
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
            throw CocoaError(.fileWriteUnknown)
        }
        output.removeSubrange(outLength..<output.count)
        return output
    }

    static func decryptFile(_ data: Data, key: SymmetricKey) throws -> Data {
        var offset = 0
        var plaintext = Data()
        let keyData = key.withUnsafeBytes { Data($0) }

        while offset < data.count {
            let remaining = data.count - offset
            guard remaining >= EncryptionFrame.headerLength else {
                throw CocoaError(.fileReadCorruptFile)
            }

            let magicRange = offset..<(offset + EncryptionFrame.magic.count)
            guard data.subdata(in: magicRange) == EncryptionFrame.magic else {
                throw CocoaError(.fileReadCorruptFile)
            }
            offset += EncryptionFrame.magic.count

            let ivRange = offset..<(offset + EncryptionFrame.ivLength)
            let iv = data.subdata(in: ivRange)
            offset += EncryptionFrame.ivLength

            let lengthRange = offset..<(offset + MemoryLayout<UInt32>.size)
            let bodyLength = data.subdata(in: lengthRange).withUnsafeBytes {
                $0.load(as: UInt32.self).bigEndian
            }
            offset += MemoryLayout<UInt32>.size

            let bodySize = Int(bodyLength)
            guard bodySize >= 0, offset + bodySize <= data.count else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let bodyRange = offset..<(offset + bodySize)
            let body = data.subdata(in: bodyRange)
            offset += bodySize

            let chunk = try decryptChunk(body, key: keyData, iv: iv)
            plaintext.append(chunk)
        }

        return plaintext
    }

    private static func decryptChunk(_ input: Data, key: Data, iv: Data) throws -> Data {
        var output = Data(count: input.count + kCCBlockSizeAES128)
        let outputCapacity = output.count
        var outLength = 0

        let status = output.withUnsafeMutableBytes { outputBytes in
            input.withUnsafeBytes { inputBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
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
            throw CocoaError(.fileReadCorruptFile)
        }
        output.removeSubrange(outLength..<output.count)
        return output
    }
}

/// Tells whether a log was written with a given key, from the log alone.
enum AuditLogVerifier {
    enum Verdict: Equatable {
        case sameKey
        case differentKey
        /// The log holds nothing a key could be checked against yet: it is empty, cut
        /// short, or unencrypted with fewer events than one authentication interval.
        case undetermined
    }

    static func check(_ url: URL, key: SymmetricKey) throws -> Verdict {
        try TerminalAuditLogger.keyVerdict(forLogAt: url, key: key)
    }
}

extension TerminalAuditLogger {
    private static let authenticationMarker = Data(#""h","hmac-sha256:"#.utf8)

    fileprivate static func keyVerdict(forLogAt url: URL, key: SymmetricKey) throws -> AuditLogVerifier.Verdict {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let head = try handle.read(upToCount: EncryptionFrame.headerLength) ?? Data()
        if head.count >= EncryptionFrame.magic.count, head.prefix(EncryptionFrame.magic.count) == EncryptionFrame.magic {
            return try encryptedKeyVerdict(head: head, rest: handle, key: key)
        }
        return try plaintextKeyVerdict(head: head, rest: handle, key: key)
    }

    /// An encrypted log starts with the frame of its header line, which decrypts to a
    /// JSON object under the right key and to padding errors or noise under any other.
    private static func encryptedKeyVerdict(head: Data, rest handle: FileHandle, key: SymmetricKey) throws -> AuditLogVerifier.Verdict {
        guard head.count == EncryptionFrame.headerLength else { return .undetermined }
        let ivStart = head.startIndex + EncryptionFrame.magic.count
        let iv = head.subdata(in: ivStart..<(ivStart + EncryptionFrame.ivLength))
        let bodyLength = head.suffix(MemoryLayout<UInt32>.size).reduce(0) { ($0 << 8) | Int($1) }
        guard bodyLength > 0 else { return .differentKey }
        let body = try handle.read(upToCount: bodyLength) ?? Data()
        guard body.count == bodyLength else { return .undetermined }
        let keyData = key.withUnsafeBytes { Data($0) }
        guard let plaintext = try? decryptChunk(body, key: keyData, iv: iv),
              plaintext.first == UInt8(ascii: "{"), plaintext.last == 0x0A else {
            return .differentKey
        }
        return .sameKey
    }

    /// An unencrypted log carries an HMAC line over the event lines written since the
    /// header or the previous HMAC line. The first one settles the question.
    private static func plaintextKeyVerdict(head: Data, rest handle: FileHandle, key: SymmetricKey) throws -> AuditLogVerifier.Verdict {
        var pending = head
        var authenticated = Data()
        while true {
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = pending.subdata(in: pending.startIndex..<(newline + 1))
                pending.removeSubrange(pending.startIndex...newline)
                if line.first == UInt8(ascii: "{") {
                    authenticated.removeAll(keepingCapacity: true)
                } else if let recorded = recordedAuthenticationCode(in: line) {
                    let expected = HMAC<SHA256>.authenticationCode(for: authenticated, using: key)
                        .map { String(format: "%02x", $0) }.joined()
                    return recorded == expected ? .sameKey : .differentKey
                } else {
                    authenticated.append(line)
                }
            }
            guard let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty else {
                return .undetermined
            }
            pending.append(chunk)
        }
    }

    private static func recordedAuthenticationCode(in line: Data) -> String? {
        guard let comma = line.firstIndex(of: UInt8(ascii: ",")) else { return nil }
        let afterComma = line[(comma + 1)...]
        guard afterComma.starts(with: authenticationMarker) else { return nil }
        let code = afterComma.dropFirst(authenticationMarker.count).prefix { $0 != UInt8(ascii: "\"") }
        return String(decoding: code, as: UTF8.self)
    }
}

/// Why the audit key cannot be used as it is.
enum AuditKeyError: Error, Equatable {
    /// Earlier logs exist but the key that protects them is not in the key store.
    case keyMissing(earlierLogs: [URL])
    /// The key in the key store is not the one earlier logs were written with.
    case keyMismatch(earlierLogs: [URL])
}

extension AuditKeyError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .keyMissing(let logs):
            return "The audit log key is no longer in the Keychain. \(logs.count) earlier log file(s) can no longer be decrypted or verified."
        case .keyMismatch(let logs):
            return "The audit log key in the Keychain is not the one \(logs.count) earlier log file(s) were written with. They can no longer be decrypted or verified."
        }
    }
}

/// Owns the key that encrypts and authenticates a profile's audit logs.
///
/// The key lives in the profile's key store, apart from the logs. A record of which key
/// the logs belong to lives with the logs, so that losing or replacing the key is noticed
/// instead of being papered over by a freshly generated one: logs that silently stop
/// being verifiable are worth nothing as an audit trail.
enum AuditKeyStore {
    private static let keychainService = "com.pterm.audit"
    private static let keychainAccount = "encryption-key"
    private static let keyLength = 32
    private static let keyIdentityFileName = ".key-id"
    private static let keyIdentityMessage = Data("pterm.audit.key-id".utf8)
    private static let logExtension = "cast"
    /// Marks a log whose key is gone. Such a file is never appended to or verified again.
    static let unverifiableSuffix = ".unverifiable.cast"

    private static let cacheLock = NSLock()
    private static var cachedKeys: [String: SymmetricKey] = [:]

    /// The key for the profile in use. Creates one only for a profile that has no audit
    /// history; throws `AuditKeyError` when earlier logs depend on a key that is not there.
    static func loadOrCreateKey() throws -> SymmetricKey {
        let profile = PtermDirectories.base.path
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached = cachedKeys[profile] {
            return cached
        }
        let key = try resolveKey()
        cachedKeys[profile] = key
        return key
    }

    /// Accepts that the logs named by `error` are lost to verification: marks them as
    /// unverifiable, and makes the key in the key store (a new one if there is none) the
    /// key of every log written from now on.
    static func startOver(after error: AuditKeyError) throws {
        let logs: [URL]
        switch error {
        case .keyMissing(let earlier), .keyMismatch(let earlier):
            logs = earlier
        }
        for log in logs {
            let marked = log.deletingLastPathComponent().appendingPathComponent(
                String(log.lastPathComponent.dropLast(logExtension.count + 1)) + unverifiableSuffix
            )
            try FileManager.default.moveItem(at: log, to: marked)
        }
        let key: SymmetricKey
        if let existing = try loadKeyFromKeychain() {
            key = existing
        } else {
            key = try createKey()
        }
        try writeKeyIdentity(of: key)
    }

    private static func resolveKey() throws -> SymmetricKey {
        // Migration: if the old .key file exists, import it into Keychain and securely delete the file
        let legacyURL = PtermDirectories.audit.appendingPathComponent(".key")
        if FileManager.default.fileExists(atPath: legacyURL.path) {
            try migrateLegacyKeyFile(at: legacyURL)
        }

        let recordedIdentity = try readKeyIdentity()
        let logs = try verifiableLogFiles()

        guard let key = try loadKeyFromKeychain() else {
            guard recordedIdentity == nil, logs.isEmpty else {
                throw AuditKeyError.keyMissing(earlierLogs: logs)
            }
            let key = try createKey()
            try writeKeyIdentity(of: key)
            return key
        }

        if let recordedIdentity {
            guard recordedIdentity == identity(of: key) else {
                throw AuditKeyError.keyMismatch(earlierLogs: logs)
            }
            return key
        }

        // Logs from before key identities were recorded: the logs themselves say whether
        // this is their key.
        let foreign = try logs.filter { try AuditLogVerifier.check($0, key: key) == .differentKey }
        guard foreign.isEmpty else {
            throw AuditKeyError.keyMismatch(earlierLogs: foreign)
        }
        try writeKeyIdentity(of: key)
        return key
    }

    private static func createKey() throws -> SymmetricKey {
        var bytes = [UInt8](repeating: 0, count: keyLength)
        let result = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard result == errSecSuccess else {
            throw CocoaError(.fileWriteUnknown)
        }
        let keyData = Data(bytes)
        try storeKeyInKeychain(keyData)
        return SymmetricKey(data: keyData)
    }

    private static func identity(of key: SymmetricKey) -> String {
        HMAC<SHA256>.authenticationCode(for: keyIdentityMessage, using: key)
            .map { String(format: "%02x", $0) }.joined()
    }

    private static var keyIdentityURL: URL {
        PtermDirectories.audit.appendingPathComponent(keyIdentityFileName)
    }

    private static func readKeyIdentity() throws -> String? {
        let url = keyIdentityURL
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return String(decoding: try Data(contentsOf: url), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func writeKeyIdentity(of key: SymmetricKey) throws {
        try FileManager.default.createDirectory(at: PtermDirectories.audit, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try AtomicFileWriter.write(Data(identity(of: key).utf8), to: keyIdentityURL, permissions: 0o600)
    }

    /// Every log of the profile that has not been marked as unverifiable, oldest path first.
    private static func verifiableLogFiles() throws -> [URL] {
        let root = PtermDirectories.audit
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ) else {
            throw CocoaError(.fileReadUnknown)
        }
        var logs: [URL] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == logExtension,
                  !url.lastPathComponent.hasSuffix(unverifiableSuffix),
                  try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                continue
            }
            logs.append(url)
        }
        return logs.sorted { $0.path < $1.path }
    }

    private static let keyItem = ProfileSecretStore.Item(service: keychainService, account: keychainAccount)

    private static func loadKeyFromKeychain() throws -> SymmetricKey? {
        guard let data = try ProfileSecretStore.load(keyItem) else { return nil }
        guard data.count == keyLength else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return SymmetricKey(data: data)
    }

    private static func storeKeyInKeychain(_ keyData: Data) throws {
        try ProfileSecretStore.add(keyItem, keyData)
    }

    private static func migrateLegacyKeyFile(at url: URL) throws {
        let fm = FileManager.default
        try? fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: url.path)
        let data = try Data(contentsOf: url)
        guard data.count == keyLength else {
            // Corrupt legacy file — remove it and let a new key be generated
            try? fm.removeItem(at: url)
            return
        }

        // Store in Keychain (skip if already present from a prior partial migration)
        if try loadKeyFromKeychain() == nil {
            try storeKeyInKeychain(data)
        }

        // Securely delete the legacy file: overwrite with random bytes, then remove
        var overwrite = [UInt8](repeating: 0, count: keyLength)
        _ = SecRandomCopyBytes(kSecRandomDefault, overwrite.count, &overwrite)
        try? Data(overwrite).write(to: url)
        try? fm.removeItem(at: url)
    }

    /// Deletes the key of the profile in use.
    static func deleteKey() throws {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        cachedKeys[PtermDirectories.base.path] = nil
        try ProfileSecretStore.delete(keyItem)
    }
}

enum AuditPathBuilder {
    static func dayString(for date: Date, timeZoneIdentifier: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

private enum AuditJSON {
    case string(String)
    case number(Double)

    static func encodeArray(_ values: [AuditJSON]) throws -> Data {
        var encoded = "["
        for (index, value) in values.enumerated() {
            if index > 0 {
                encoded.append(",")
            }
            switch value {
            case .string(let string):
                let data = try JSONEncoder().encode(string)
                encoded.append(String(decoding: data, as: UTF8.self))
            case .number(let number):
                encoded.append(String(format: "%.6f", number))
            }
        }
        encoded.append("]\n")
        return Data(encoded.utf8)
    }
}
