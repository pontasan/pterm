import AppKit
import CryptoKit
@testable import PtermApp
import XCTest

/// What happens when a key that protects stored data is gone or was replaced: the notes
/// key and the audit log key. Nothing may be papered over with a freshly generated key,
/// and the user decides what happens to the data that can no longer be read.
@MainActor
final class KeyLossRecoveryTests: XCTestCase {
    typealias Harness = OperationMatrixTests.Harness

    private static let noteKey = ProfileSecretStore.Item(service: "com.pterm.workspace-notes", account: "encryption-key")
    private static let auditKey = ProfileSecretStore.Item(service: "com.pterm.audit", account: "encryption-key")

    private func spin(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func allViews(_ view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return [view] + view.subviews.flatMap { allViews($0) }
    }

    private var noteURL: URL { PtermDirectories.base.appendingPathComponent("note.enc") }

    private func setAsideNotes() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: PtermDirectories.base, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("note.unreadable-") }
    }

    /// Stores a note and then loses its key, as a reset Keychain does.
    private func storeNoteAndLoseItsKey(_ text: String = "secret plans") throws -> Data {
        try AppNoteStore().saveNote(text)
        let ciphertext = try Data(contentsOf: noteURL)
        try ProfileSecretStore.delete(Self.noteKey)
        return ciphertext
    }

    // MARK: - Notes store

    func testStoredNoteWithoutItsKeyIsReportedAndNoKeyIsCreated() throws {
        try withTemporaryPtermProfile { _ in
            let ciphertext = try storeNoteAndLoseItsKey()
            let store = AppNoteStore()

            XCTAssertThrowsError(try store.loadNote()) { XCTAssertEqual($0 as? AppNoteError, .keyMissing) }
            XCTAssertNil(try ProfileSecretStore.load(Self.noteKey), "Reading must not create a key that hides the loss")

            XCTAssertThrowsError(try store.saveNote("overwrite")) { XCTAssertEqual($0 as? AppNoteError, .keyMissing) }
            XCTAssertNil(try ProfileSecretStore.load(Self.noteKey), "Saving must not create a key over an unreadable note")
            XCTAssertEqual(try Data(contentsOf: noteURL), ciphertext, "The unreadable note is left exactly as it was")
            XCTAssertNotNil(AppNoteError.keyMissing.errorDescription)
        }
    }

    func testStoredNoteWithAReplacedKeyIsReportedAsUndecryptable() throws {
        try withTemporaryPtermProfile { _ in
            let ciphertext = try storeNoteAndLoseItsKey()
            try ProfileSecretStore.add(Self.noteKey, Data(repeating: 0x5A, count: 32))
            let store = AppNoteStore()

            XCTAssertThrowsError(try store.loadNote()) { XCTAssertEqual($0 as? AppNoteError, .undecryptable) }
            XCTAssertEqual(try Data(contentsOf: noteURL), ciphertext)
            XCTAssertEqual(try ProfileSecretStore.load(Self.noteKey), Data(repeating: 0x5A, count: 32))
        }
    }

    func testDamagedNoteFileIsReportedAsUndecryptable() throws {
        try withTemporaryPtermProfile { _ in
            try AppNoteStore().saveNote("intact")
            try Data("not-an-encrypted-note".utf8).write(to: noteURL)
            XCTAssertThrowsError(try AppNoteStore().loadNote()) { XCTAssertEqual($0 as? AppNoteError, .undecryptable) }
        }
    }

    func testSettingAsideKeepsTheUnreadableNoteAndLetsNotesStartAgain() throws {
        try withTemporaryPtermProfile { _ in
            let ciphertext = try storeNoteAndLoseItsKey()
            let store = AppNoteStore()

            let kept = try store.setAsideUnreadableNote()
            XCTAssertEqual(try Data(contentsOf: kept), ciphertext, "Nothing of the unreadable note is destroyed")
            XCTAssertEqual(kept.deletingLastPathComponent().standardizedFileURL, PtermDirectories.base)
            XCTAssertFalse(store.hasStoredNote())
            XCTAssertNil(try store.loadNote())

            try store.saveNote("fresh start")
            XCTAssertEqual(try AppNoteStore().loadNote(), "fresh start")
            XCTAssertEqual(try Data(contentsOf: kept), ciphertext)
        }
    }

    func testImportingANoteOverALostKeyKeepsTheUnreadableOne() throws {
        try withTemporaryPtermProfile { _ in
            let ciphertext = try storeNoteAndLoseItsKey()

            try AppNoteStore().importTransferredNote("from the backup")

            XCTAssertEqual(try AppNoteStore().loadNote(), "from the backup")
            let kept = try setAsideNotes()
            XCTAssertEqual(kept.count, 1)
            XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(kept.first)), ciphertext)
        }
    }

    func testImportingOverAReadableNoteReplacesItWithoutKeepingACopy() throws {
        try withTemporaryPtermProfile { _ in
            try AppNoteStore().saveNote("old")
            try AppNoteStore().importTransferredNote("new")
            XCTAssertEqual(try AppNoteStore().loadNote(), "new")
            XCTAssertEqual(try setAsideNotes(), [])
        }
    }

    // MARK: - Notes in the application

    private func withApplication(_ body: (Harness, ModalScript) throws -> Void) throws {
        let modals = ModalScript()
        defer { modals.restore() }
        let harness = try Harness(presentation: .focused, state: .plainShell, terminalCount: 1)
        defer { harness.tearDown() }
        let windowsBefore = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer {
            for window in NSApp.windows where !windowsBefore.contains(ObjectIdentifier(window)) {
                window.delegate = nil
                window.close()
            }
        }
        try body(harness, modals)
        XCTAssertFalse(modals.hasUnusedAnswers, "A scripted dialog never appeared")
    }

    private func noteEditors(openedSince before: Set<ObjectIdentifier>) -> [NSTextView] {
        NSApp.windows
            .filter { !before.contains(ObjectIdentifier($0)) && $0.isVisible }
            .flatMap { allViews($0.contentView).compactMap { $0 as? NSTextView } }
    }

    func testOpeningNotesWithALostKeyAsksAndStartingNewKeepsTheOldFile() throws {
        for lostBy in ["missing", "replaced"] {
            try withTemporaryPtermConfig { _ in
                let ciphertext = try storeNoteAndLoseItsKey()
                if lostBy == "replaced" {
                    try ProfileSecretStore.add(Self.noteKey, Data(repeating: 0x33, count: 32))
                }
                try withApplication { h, modals in
                    var dialog: (text: String, buttons: [String]) = ("", [])
                    modals.answerNextAlert(pressing: "Start New Notes") { alert in
                        dialog = (alert.informativeText, alert.buttons.map(\.title))
                    }
                    let before = Set(NSApp.windows.map(ObjectIdentifier.init))
                    XCTAssertTrue(NSApp.sendAction(Selector(("editAppNote:")), to: h.delegate, from: nil))
                    spin()

                    XCTAssertEqual(modals.presentedAlerts, ["Notes Cannot Be Opened"], lostBy)
                    XCTAssertEqual(dialog.buttons, ["Import Backup…", "Start New Notes", "Cancel"], lostBy)
                    XCTAssertTrue(dialog.text.contains("Keychain"), dialog.text)
                    XCTAssertTrue(dialog.text.contains("cannot be recovered"), dialog.text)
                    XCTAssertTrue(dialog.text.contains(lostBy == "missing" ? "no longer in the Keychain" : "was replaced"), dialog.text)

                    let editor = try XCTUnwrap(noteEditors(openedSince: before).first, lostBy)
                    XCTAssertEqual(editor.string, "", "The editor starts empty: \(lostBy)")
                    let kept = try setAsideNotes()
                    XCTAssertEqual(kept.count, 1, lostBy)
                    XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(kept.first)), ciphertext, lostBy)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: noteURL.path), lostBy)

                    // Notes work again from here on.
                    try AppNoteStore().saveNote("after the loss")
                    XCTAssertEqual(try AppNoteStore().loadNote(), "after the loss", lostBy)
                }
            }
        }
    }

    func testCancellingTheLostKeyDialogChangesNothing() throws {
        try withTemporaryPtermConfig { _ in
            let ciphertext = try storeNoteAndLoseItsKey()
            try withApplication { h, modals in
                modals.answerNextAlert(pressing: "Cancel")
                let before = Set(NSApp.windows.map(ObjectIdentifier.init))
                XCTAssertTrue(NSApp.sendAction(Selector(("editAppNote:")), to: h.delegate, from: nil))
                spin()

                XCTAssertEqual(modals.presentedAlerts, ["Notes Cannot Be Opened"])
                XCTAssertEqual(noteEditors(openedSince: before).count, 0, "No editor opens")
                XCTAssertEqual(try Data(contentsOf: noteURL), ciphertext)
                XCTAssertEqual(try setAsideNotes(), [])
                XCTAssertNil(try ProfileSecretStore.load(Self.noteKey))
            }
        }
    }

    func testImportingABackupFromTheLostKeyDialogRestoresTheNotes() throws {
        try withTemporaryPtermConfig { _ in
            // The backup is made while the notes can still be read.
            try AppNoteStore().saveNote("backed up notes")
            let archive = PtermDirectories.base.deletingLastPathComponent().appendingPathComponent("backup.zip")
            try PtermExportImportManager(noteStore: AppNoteStore()).exportArchive(to: archive)
            try AppNoteStore().saveNote("written after the backup")
            let lostCiphertext = try Data(contentsOf: noteURL)
            try ProfileSecretStore.delete(Self.noteKey)

            try withApplication { h, modals in
                modals.answerNextAlert(pressing: "Import Backup…")
                modals.answerNextPanel { _ in archive }
                modals.answerNextAlert(pressing: "Import")
                let before = Set(NSApp.windows.map(ObjectIdentifier.init))
                XCTAssertTrue(NSApp.sendAction(Selector(("editAppNote:")), to: h.delegate, from: nil))
                spin()

                XCTAssertEqual(modals.presentedAlerts, ["Notes Cannot Be Opened", "Proceed with import?"])
                XCTAssertEqual(modals.relaunchRequests, 1, "An import restarts the application")
                XCTAssertEqual(noteEditors(openedSince: before).count, 0)
                XCTAssertEqual(try AppNoteStore().loadNote(), "backed up notes")
                let kept = try setAsideNotes()
                XCTAssertEqual(kept.count, 1, "What could not be read is kept, not overwritten")
                XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(kept.first)), lostCiphertext)
            }
        }
    }

    // MARK: - Audit key store

    private var auditKeyIdentityURL: URL { PtermDirectories.audit.appendingPathComponent(".key-id") }

    private func keyData(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

    /// Makes the key store read the profile again, as the next launch does.
    private func forgetCachedAuditKey() throws {
        let stored = try ProfileSecretStore.load(Self.auditKey)
        try AuditKeyStore.deleteKey()
        if let stored { try ProfileSecretStore.add(Self.auditKey, stored) }
    }

    /// Writes one log with `events` events and returns its file.
    @discardableResult
    private func writeLog(named name: String, events: Int, encrypted: Bool, key: SymmetricKey? = nil) throws -> URL {
        let existing = Set(try logFiles())
        let logger: TerminalAuditLogger
        if let key {
            logger = TerminalAuditLogger(sessionID: UUID(), termEnv: "xterm-256color", encryptionEnabled: encrypted,
                                         workspaceNameProvider: { "Work" }, terminalNameProvider: { name },
                                         sizeProvider: { (80, 24) }, keyProvider: { key })
        } else {
            logger = TerminalAuditLogger(sessionID: UUID(), termEnv: "xterm-256color", encryptionEnabled: encrypted,
                                         workspaceNameProvider: { "Work" }, terminalNameProvider: { name },
                                         sizeProvider: { (80, 24) })
        }
        for index in 0..<events {
            logger.recordOutput(Data("line \(index)\n".utf8))
        }
        logger.close()
        return try XCTUnwrap(try logFiles().first { !existing.contains($0) }, "No log was written for \(name)")
    }

    private func logFiles() throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(at: PtermDirectories.audit, includingPropertiesForKeys: nil) else { return [] }
        return enumerator.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "cast" }
            .map(\.standardizedFileURL)
            .sorted { $0.path < $1.path }
    }

    private func names(_ urls: [URL]) -> [String] { urls.map(\.lastPathComponent).sorted() }

    func testAuditKeyIsCreatedOnceForAProfileWithoutHistoryAndItsIdentityIsRecorded() throws {
        try withTemporaryPtermProfile { _ in
            let first = try AuditKeyStore.loadOrCreateKey()
            XCTAssertEqual(keyData(first).count, 32)
            XCTAssertEqual(try ProfileSecretStore.load(Self.auditKey), keyData(first))
            let identity = try String(contentsOf: auditKeyIdentityURL, encoding: .utf8)
            XCTAssertEqual(identity.count, 64, "The identity is a digest, not the key")
            XCTAssertNil(Data(identity.utf8).range(of: keyData(first)))
            XCTAssertEqual(try posixPermissions(of: auditKeyIdentityURL), 0o600)

            try forgetCachedAuditKey()
            XCTAssertEqual(keyData(try AuditKeyStore.loadOrCreateKey()), keyData(first), "The next launch finds the same key")
        }
    }

    func testLostAuditKeyIsReportedWithTheLogsItProtectedAndNoKeyIsCreated() throws {
        for encrypted in [true, false] {
            try withTemporaryPtermProfile { _ in
                _ = try AuditKeyStore.loadOrCreateKey()
                let log = try writeLog(named: "shell", events: 3, encrypted: encrypted)
                try AuditKeyStore.deleteKey()

                XCTAssertThrowsError(try AuditKeyStore.loadOrCreateKey()) { error in
                    guard case .keyMissing(let logs)? = error as? AuditKeyError else { return XCTFail("\(error)") }
                    XCTAssertEqual(logs.map(\.standardizedFileURL), [log], "encrypted=\(encrypted)")
                    XCTAssertTrue((error as? AuditKeyError)?.errorDescription?.contains("1 earlier log file") ?? false)
                }
                XCTAssertNil(try ProfileSecretStore.load(Self.auditKey), "A new key would hide that the logs lost theirs")
                XCTAssertEqual(try logFiles(), [log])
            }
        }
    }

    func testLostAuditKeyIsReportedEvenWhenNoLogIsLeft() throws {
        try withTemporaryPtermProfile { _ in
            _ = try AuditKeyStore.loadOrCreateKey()
            try AuditKeyStore.deleteKey()
            XCTAssertThrowsError(try AuditKeyStore.loadOrCreateKey()) {
                XCTAssertEqual($0 as? AuditKeyError, .keyMissing(earlierLogs: []))
            }
        }
    }

    func testReplacedAuditKeyIsReported() throws {
        try withTemporaryPtermProfile { _ in
            _ = try AuditKeyStore.loadOrCreateKey()
            let log = try writeLog(named: "shell", events: 3, encrypted: true)
            try AuditKeyStore.deleteKey()
            try ProfileSecretStore.add(Self.auditKey, Data(repeating: 0x21, count: 32))

            XCTAssertThrowsError(try AuditKeyStore.loadOrCreateKey()) { error in
                guard case .keyMismatch(let logs)? = error as? AuditKeyError else { return XCTFail("\(error)") }
                XCTAssertEqual(logs.map(\.standardizedFileURL), [log])
            }
            XCTAssertEqual(try ProfileSecretStore.load(Self.auditKey), Data(repeating: 0x21, count: 32))
        }
    }

    /// Profiles written before key identities were recorded: the logs themselves say
    /// whether the key in the key store is theirs.
    func testLogsWithoutARecordedKeyIdentityAreCheckedAgainstTheKey() throws {
        let foreign = SymmetricKey(data: Data(repeating: 0x7E, count: 32))
        try withTemporaryPtermProfile { _ in
            let key = try AuditKeyStore.loadOrCreateKey()
            let ownEncrypted = try writeLog(named: "own-encrypted", events: 3, encrypted: true)
            let ownPlain = try writeLog(named: "own-plain", events: 250, encrypted: false)
            let shortPlain = try writeLog(named: "short-plain", events: 5, encrypted: false)
            let empty = PtermDirectories.audit.appendingPathComponent("empty.cast")
            try Data().write(to: empty)

            XCTAssertEqual(try AuditLogVerifier.check(ownEncrypted, key: key), .sameKey)
            XCTAssertEqual(try AuditLogVerifier.check(ownEncrypted, key: foreign), .differentKey)
            XCTAssertEqual(try AuditLogVerifier.check(ownPlain, key: key), .sameKey)
            XCTAssertEqual(try AuditLogVerifier.check(ownPlain, key: foreign), .differentKey)
            XCTAssertEqual(try AuditLogVerifier.check(shortPlain, key: foreign), .undetermined,
                           "Fewer events than one authentication interval carry nothing to check")
            XCTAssertEqual(try AuditLogVerifier.check(empty, key: foreign), .undetermined)

            // All logs belong to the key: the profile is adopted and its identity recorded.
            try FileManager.default.removeItem(at: auditKeyIdentityURL)
            try forgetCachedAuditKey()
            XCTAssertEqual(keyData(try AuditKeyStore.loadOrCreateKey()), keyData(key))
            XCTAssertTrue(FileManager.default.fileExists(atPath: auditKeyIdentityURL.path))

            // Logs of another key among them: exactly those are reported.
            let foreignEncrypted = try writeLog(named: "foreign-encrypted", events: 3, encrypted: true, key: foreign)
            let foreignPlain = try writeLog(named: "foreign-plain", events: 250, encrypted: false, key: foreign)
            try FileManager.default.removeItem(at: auditKeyIdentityURL)
            try forgetCachedAuditKey()
            XCTAssertThrowsError(try AuditKeyStore.loadOrCreateKey()) { error in
                guard case .keyMismatch(let logs)? = error as? AuditKeyError else { return XCTFail("\(error)") }
                XCTAssertEqual(names(logs), names([foreignEncrypted, foreignPlain]))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: auditKeyIdentityURL.path),
                           "Nothing is recorded as settled while logs of another key are unresolved")
        }
    }

    func testStartingOverMarksTheLostLogsAndProtectsNewOnesWithANewKey() throws {
        try withTemporaryPtermProfile { _ in
            let lostKey = try AuditKeyStore.loadOrCreateKey()
            let lostLog = try writeLog(named: "before", events: 3, encrypted: true)
            let lostBytes = try Data(contentsOf: lostLog)
            try AuditKeyStore.deleteKey()

            var reported: AuditKeyError?
            XCTAssertThrowsError(try AuditKeyStore.loadOrCreateKey()) { reported = $0 as? AuditKeyError }
            try AuditKeyStore.startOver(after: try XCTUnwrap(reported))

            let newKey = try AuditKeyStore.loadOrCreateKey()
            XCTAssertNotEqual(keyData(newKey), keyData(lostKey))
            let marked = lostLog.deletingLastPathComponent()
                .appendingPathComponent(lostLog.deletingPathExtension().lastPathComponent + ".unverifiable.cast")
            XCTAssertFalse(FileManager.default.fileExists(atPath: lostLog.path))
            XCTAssertEqual(try Data(contentsOf: marked), lostBytes, "The lost log is kept, byte for byte, in its day folder")

            let newLog = try writeLog(named: "after", events: 3, encrypted: true)
            XCTAssertEqual(try AuditLogVerifier.check(newLog, key: newKey), .sameKey)
            XCTAssertNoThrow(try TerminalAuditLogger.decryptFile(try Data(contentsOf: newLog), key: newKey))

            // The next launch has nothing left to ask.
            try forgetCachedAuditKey()
            XCTAssertEqual(keyData(try AuditKeyStore.loadOrCreateKey()), keyData(newKey))
            XCTAssertEqual(try Data(contentsOf: marked), lostBytes)
        }
    }

    // MARK: - Audit key in the application

    /// A profile with audit logging turned on whose key was lost after a log was written.
    private func withLostAuditKey(_ body: (URL, Harness, ModalScript) throws -> Void) throws {
        try withTemporaryPtermConfig { configURL in
            try #"{"audit": {"enabled": true, "encryption": true}}"#.write(to: configURL, atomically: true, encoding: .utf8)
            _ = try AuditKeyStore.loadOrCreateKey()
            let log = try writeLog(named: "before", events: 3, encrypted: true)
            try AuditKeyStore.deleteKey()
            try withApplication { h, modals in
                h.delegate.debugReloadConfigurationForTesting()
                try body(log, h, modals)
            }
        }
    }

    private func addTerminal(_ h: Harness) throws -> TerminalController {
        let before = Set(h.manager.terminals.map(\.id))
        XCTAssertTrue(NSApp.sendAction(Selector(("newTerminal:")), to: h.delegate, from: nil))
        spin()
        return try XCTUnwrap(h.manager.terminals.first { !before.contains($0.id) }, "No terminal was added")
    }

    func testRecordingATerminalWithALostAuditKeyAsksOnceAndContinuingMarksTheOldLogs() throws {
        try withLostAuditKey { log, h, modals in
            var dialog: (text: String, buttons: [String]) = ("", [])
            modals.answerNextAlert(pressing: "Mark as Unverifiable and Continue") { alert in
                dialog = (alert.informativeText, alert.buttons.map(\.title))
            }
            let first = try addTerminal(h)

            XCTAssertEqual(modals.presentedAlerts, ["Audit Log Key Unavailable"])
            XCTAssertEqual(dialog.buttons, ["Mark as Unverifiable and Continue", "Quit pterm"])
            XCTAssertTrue(dialog.text.contains("1 earlier log file"), dialog.text)
            XCTAssertTrue(dialog.text.contains("cannot be recovered"), dialog.text)
            XCTAssertEqual(modals.terminationRequests, 0)
            XCTAssertNotNil(first.auditLogger, "The terminal is recorded with the new key")
            XCTAssertNotNil(try ProfileSecretStore.load(Self.auditKey))
            XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
            XCTAssertTrue(try logFiles().contains { $0.lastPathComponent.hasSuffix(".unverifiable.cast") })

            let second = try addTerminal(h)
            XCTAssertNotNil(second.auditLogger)
            XCTAssertEqual(modals.presentedAlerts, ["Audit Log Key Unavailable"], "Asked once, not per terminal")
        }
    }

    func testDecliningToContinueWithALostAuditKeyQuitsAndTouchesNothing() throws {
        try withLostAuditKey { log, h, modals in
            let bytes = try Data(contentsOf: log)
            modals.answerNextAlert(pressing: "Quit pterm")
            let terminal = try addTerminal(h)

            XCTAssertEqual(modals.presentedAlerts, ["Audit Log Key Unavailable"])
            XCTAssertEqual(modals.terminationRequests, 1)
            XCTAssertNil(terminal.auditLogger, "Nothing is recorded under a key the user did not accept")
            XCTAssertNil(try ProfileSecretStore.load(Self.auditKey))
            XCTAssertEqual(try Data(contentsOf: log), bytes)
            XCTAssertEqual(try logFiles(), [log])
        }
    }

    func testAuditLoggingWithAnIntactKeyAsksNothing() throws {
        try withTemporaryPtermConfig { configURL in
            try #"{"audit": {"enabled": true, "encryption": true}}"#.write(to: configURL, atomically: true, encoding: .utf8)
            try withApplication { h, modals in
                h.delegate.debugReloadConfigurationForTesting()
                let terminal = try addTerminal(h)
                XCTAssertEqual(modals.presentedAlerts, [])
                XCTAssertNotNil(terminal.auditLogger)
            }
        }
    }
}
