import Foundation
import GRDB
import OSLog

import DictationKit

/// GRDB SQLite implementation of `StorePort`.
///
/// SQLite is the single source of truth for history (AD-6). Audio files live in
/// the store-owned clips directory and are named `{DictationID}.m4a` (AD-7).
/// This store adapter is the ONLY component permitted to unlink audio files.
public final class GRDBStore: StorePort, Sendable {

    private static let log = Logger(subsystem: AdapterLog.subsystem, category: "store")

    private let dbQueue: DatabaseQueue
    // Rebuilt once at open and populated before capture creates each chunk.
    private let chunkFiles = OSAllocatedUnfairLock(initialState: [DictationID: Set<URL>]())
    public let clipsDirectoryURL: URL

    /// Creates the standard database migrator.
    public static func migrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_create_dictation") { db in
            try db.create(table: "dictation") { t in
                t.column("id", .text).primaryKey().notNull()
                t.column("startedAt", .text).notNull()
                t.column("state", .text).notNull()
                t.column("failureReason", .text)
                t.column("retryable", .boolean).notNull().defaults(to: true)
            }
        }
        migrator.registerMigration("v2_add_transcript") { db in
            try db.alter(table: "dictation") { t in
                t.add(column: "transcript", .text)
            }
        }
        return migrator
    }

    /// Initializes a store with an existing `DatabaseQueue` and clips directory.
    public init(dbQueue: DatabaseQueue, clipsDirectoryURL: URL) throws(StoreFailure) {
        self.dbQueue = dbQueue
        self.clipsDirectoryURL = clipsDirectoryURL

        do {
            try PrivateFiles.directory(clipsDirectoryURL)
            if dbQueue.path != ":memory:" { try PrivateFiles.database(URL(fileURLWithPath: dbQueue.path)) }
            let migrator = Self.migrator()
            try migrator.migrate(dbQueue)
            if dbQueue.path != ":memory:" { try PrivateFiles.database(URL(fileURLWithPath: dbQueue.path)) }
            try indexExistingChunks()
        } catch {
            Self.log.error("Store initialization or migration failed: \(String(describing: error), privacy: .public)")
            throw StoreFailure.migrationFailed
        }
    }

    /// Initializes a store at specific filesystem URLs with WAL mode.
    public init(databaseURL: URL, clipsDirectoryURL: URL) throws(StoreFailure) {
        self.clipsDirectoryURL = clipsDirectoryURL

        do {
            try PrivateFiles.database(databaseURL)
            try PrivateFiles.directory(clipsDirectoryURL)

            var config = Configuration()
            config.qos = .userInitiated

            let queue = try DatabaseQueue(path: databaseURL.path, configuration: config)
            try queue.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA journal_mode = WAL")
            }
            self.dbQueue = queue

            let migrator = Self.migrator()
            try migrator.migrate(dbQueue)
            try PrivateFiles.database(databaseURL)
            try indexExistingChunks()
        } catch {
            Self.log.error("Store database setup or migration failed: \(String(describing: error), privacy: .public)")
            throw StoreFailure.migrationFailed
        }
    }

    /// Initializes a store with standard macOS Application Support paths.
    public convenience init() throws(StoreFailure) {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            Self.log.error("Could not locate Application Support directory")
            throw StoreFailure.migrationFailed
        }
        let baseDir = appSupport.appendingPathComponent("SpeechToText", isDirectory: true)
        let dbURL = baseDir.appendingPathComponent("history.sqlite")
        let clipsDir = baseDir.appendingPathComponent("clips", isDirectory: true)

        try self.init(databaseURL: dbURL, clipsDirectoryURL: clipsDir)
    }

    /// Creates an in-memory database store with an optional custom clips directory.
    public static func inMemory(clipsDirectoryURL: URL? = nil) throws(StoreFailure) -> GRDBStore {
        let clipsDir = clipsDirectoryURL ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let dbQueue: DatabaseQueue
        do {
            dbQueue = try DatabaseQueue()
        } catch {
            throw StoreFailure.migrationFailed
        }
        return try GRDBStore(dbQueue: dbQueue, clipsDirectoryURL: clipsDir)
    }

    /// Formats a `Date` as an ISO-8601 UTC string.
    public static func formatISO8601UTC(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// Parses an ISO-8601 UTC string into a `Date`.
    public static func parseISO8601UTC(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: string) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: string)
    }

    /// Returns the file URL for a dictation's audio clip.
    public func clipURL(for id: DictationID) -> URL {
        clipsDirectoryURL.appendingPathComponent("\(id.stringValue).m4a")
    }

    public func clipURL(for id: DictationID, chunkIndex: Int) -> URL {
        precondition(chunkIndex >= 0)
        let url = clipsDirectoryURL.appendingPathComponent("\(id.stringValue)_chunk_\(chunkIndex).m4a")
        _ = chunkFiles.withLock { $0[id, default: []].insert(url) }
        return url
    }

    private func indexExistingChunks() throws {
        let files = try FileManager.default.contentsOfDirectory(at: clipsDirectoryURL, includingPropertiesForKeys: nil)
        var index: [DictationID: Set<URL>] = [:]
        for file in files where file.pathExtension.lowercased() == "m4a" {
            try PrivateFiles.file(file)
            let parts = file.deletingPathExtension().lastPathComponent.components(separatedBy: "_chunk_")
            if parts.count == 2, let id = DictationID(string: parts[0]),
               let number = Int(parts[1]), number >= 0 {
                index[id, default: []].insert(file)
            }
        }
        chunkFiles.withLock { [index] in $0 = index }
    }

    /// Deletes a dictation database row and unlinks its audio clip file if it exists.
    public func delete(id: DictationID) async throws(StoreFailure) {
        let idString = id.stringValue

        do {
            try await dbQueue.write { [self] db in
                // Keep the owning row if unlink fails. Serialize cleanup with saves and sweep.
                try removeAudio(for: id)
                try db.execute(sql: "DELETE FROM dictation WHERE id = :id", arguments: ["id": idString])
            }
        } catch let failure as StoreFailure {
            throw failure
        } catch {
            Self.log.error("Failed to delete dictation \(id.stringValue, privacy: .public): \(String(describing: error), privacy: .public)")
            throw StoreFailure.writeFailed
        }
    }

    public func save(_ dictation: Dictation) async throws(StoreFailure) {
        let idString = dictation.id.stringValue
        let startedAtString = Self.formatISO8601UTC(dictation.startedAt)
        let stateString = dictation.state.rawValue

        do {
            // Autocommit the transcript before cleanup, while retaining the serial
            // database executor through unlink. A cleanup error cannot roll back text.
            try await dbQueue.writeWithoutTransaction { [self] db in
                try db.execute(sql: """
                    INSERT INTO dictation (id, startedAt, state, transcript, failureReason, retryable)
                    VALUES (:id, :startedAt, :state, :transcript, :failureReason, :retryable)
                    ON CONFLICT(id) DO UPDATE SET
                        startedAt = :startedAt,
                        state = :state,
                        transcript = :transcript,
                        failureReason = :failureReason,
                        retryable = :retryable
                """, arguments: [
                    "id": idString,
                    "startedAt": startedAtString,
                    "state": stateString,
                    "transcript": dictation.transcript,
                    "failureReason": dictation.failureReason,
                    "retryable": dictation.retryable
                ])
                if dictation.transcript != nil && dictation.failureReason == nil {
                    try removeAudio(for: dictation.id)
                }
            }
        } catch let failure as StoreFailure {
            throw failure
        } catch {
            Self.log.error("Failed to save dictation \(dictation.id.stringValue, privacy: .public): \(String(describing: error), privacy: .public)")
            throw StoreFailure.writeFailed
        }
    }

    /// Called only on the database executor, never concurrently with another cleanup.
    private func removeAudio(for id: DictationID) throws(StoreFailure) {
        do {
            let chunks = chunkFiles.withLock { $0[id] ?? [] }
            for file in chunks.union([clipURL(for: id)]) {
                do {
                    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                    guard attributes[.type] as? FileAttributeType != .typeDirectory else {
                        throw StoreFailure.cleanupFailed
                    }
                    try FileManager.default.removeItem(at: file)
                } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                    continue
                }
                Self.log.info("Deleted audio file \(file.lastPathComponent, privacy: .public)")
            }
            _ = chunkFiles.withLock { $0.removeValue(forKey: id) }
        } catch {
            Self.log.error("Audio cleanup failed for \(id.stringValue, privacy: .public)")
            throw .cleanupFailed
        }
    }

    public func fetch(id: DictationID) async throws(StoreFailure) -> Dictation? {
        do {
            return try await dbQueue.read { db in
                guard let record = try DictationRecord.fetchOne(db, key: id.stringValue) else {
                    return nil
                }
                guard let date = Self.parseISO8601UTC(record.startedAt),
                      let state = DictationState(rawValue: record.state) else {
                    return nil
                }
                return Dictation(
                    id: id,
                    startedAt: date,
                    state: state,
                    transcript: record.transcript,
                    failureReason: record.failureReason,
                    retryable: record.retryable
                )
            }
        } catch {
            Self.log.error("Failed to fetch dictation \(id.stringValue, privacy: .public): \(String(describing: error), privacy: .public)")
            throw StoreFailure.readFailed
        }
    }

    public func allIDs() async throws(StoreFailure) -> Set<DictationID> {
        do {
            return try await dbQueue.read { db in
                let rows = try Row.fetchAll(db, sql: "SELECT id FROM dictation")
                var ids = Set<DictationID>()
                for row in rows {
                    if let idString: String = row["id"], let id = DictationID(string: idString) {
                        ids.insert(id)
                    }
                }
                return ids
            }
        } catch {
            Self.log.error("Failed to fetch all IDs: \(String(describing: error), privacy: .public)")
            throw StoreFailure.readFailed
        }
    }

    /// Partial transcripts with a failure still own their retry audio.
    public func dictationIDsWithRetainedAudio() async throws(StoreFailure) -> Set<DictationID> {
        do {
            return try await dbQueue.read { db in
                let rows = try Row.fetchAll(db, sql: "SELECT id FROM dictation WHERE transcript IS NULL OR failureReason IS NOT NULL")
                var ids = Set<DictationID>()
                for row in rows {
                    if let idString: String = row["id"], let id = DictationID(string: idString) {
                        ids.insert(id)
                    }
                }
                return ids
            }
        } catch {
            Self.log.error("Failed to fetch dictations with retained audio: \(String(describing: error), privacy: .public)")
            throw StoreFailure.readFailed
        }
    }

    @discardableResult
    public func sweepOrphanedClips() async throws(StoreFailure) -> [String] {
        do {
            return try await dbQueue.writeWithoutTransaction { [self] db in
                // Read ownership and unlink in one serial operation. A concurrent
                // start cannot commit a new row against an obsolete sweep snapshot.
                let retainedIDs = try String.fetchAll(db, sql: "SELECT id FROM dictation WHERE transcript IS NULL OR failureReason IS NOT NULL")
                return try sweep(retainedIDStrings: Set(retainedIDs.map { $0.lowercased() }))
            }
        } catch {
            throw .sweepFailed
        }
    }

    private func sweep(retainedIDStrings: Set<String>) throws -> [String] {

        let fileManager = FileManager.default
        let fileURLs: [URL]
        do {
            if !fileManager.fileExists(atPath: clipsDirectoryURL.path) {
                return []
            }
            fileURLs = try fileManager.contentsOfDirectory(
                at: clipsDirectoryURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            Self.log.error("Failed to enumerate clips directory for sweep: \(String(describing: error), privacy: .public)")
            throw StoreFailure.sweepFailed
        }

        var deletedFiles: [String] = []

        for fileURL in fileURLs {
            let resourceValues = try? fileURL.resourceValues(forKeys: [.isDirectoryKey])
            if resourceValues?.isDirectory == true {
                continue
            }

            guard fileURL.pathExtension.caseInsensitiveCompare("m4a") == .orderedSame else {
                continue
            }

            let filename = fileURL.lastPathComponent
            let stem = fileURL.deletingPathExtension().lastPathComponent.lowercased()

            let baseIDString: String
            if let chunkRange = stem.range(of: "_chunk_") {
                baseIDString = String(stem[..<chunkRange.lowerBound])
            } else {
                baseIDString = stem
            }

            let shouldRetain = retainedIDStrings.contains(baseIDString)
            if !shouldRetain {
                do {
                    try fileManager.removeItem(at: fileURL)
                    deletedFiles.append(filename)
                    if let id = DictationID(string: baseIDString) {
                        chunkFiles.withLock { index in
                            index[id]?.remove(fileURL)
                            if index[id]?.isEmpty == true { index.removeValue(forKey: id) }
                        }
                    }
                    Self.log.info("Deleted orphaned clip: \(filename, privacy: .public)")
                } catch {
                    Self.log.warning("Could not remove orphaned clip \(filename, privacy: .public): \(String(describing: error), privacy: .public)")
                    throw StoreFailure.sweepFailed
                }
            }
        }

        return deletedFiles
    }

    /// Purges all records from the SQLite database and deletes all audio clip files from disk.
    ///
    /// The database delete, file unlinking, and WAL truncation are serialized on the database executor.
    @discardableResult
    public func clearAllHistory() async throws(StoreFailure) -> PurgeResult {
        do {
            return try await dbQueue.writeWithoutTransaction { [self] db in
                let recordCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM dictation") ?? 0
                try db.execute(sql: "DELETE FROM dictation")

                let deletedClipsCount = try deleteAllClips()
                chunkFiles.withLock { $0.removeAll() }

                if dbQueue.path != ":memory:" && !dbQueue.path.isEmpty {
                    try? db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
                }

                Self.log.info("Cleared all history: \(recordCount, privacy: .public) record(s) and \(deletedClipsCount, privacy: .public) clip(s) removed")
                return PurgeResult(deletedRecordsCount: recordCount, deletedClipsCount: deletedClipsCount)
            }
        } catch let failure as StoreFailure {
            throw failure
        } catch {
            Self.log.error("Failed to clear history: \(String(describing: error), privacy: .public)")
            throw StoreFailure.cleanupFailed
        }
    }

    /// Prunes audio files for failed or abandoned dictations older than `maxAge` seconds.
    @discardableResult
    public func pruneStaleClips(olderThan maxAge: TimeInterval) async throws(StoreFailure) -> [String] {
        let cutoffDate = Date().addingTimeInterval(-maxAge)
        let cutoffString = Self.formatISO8601UTC(cutoffDate)

        do {
            return try await dbQueue.writeWithoutTransaction { [self] db in
                let staleRows = try Row.fetchAll(db, sql: """
                    SELECT id FROM dictation
                    WHERE (failureReason IS NOT NULL OR transcript IS NULL)
                      AND startedAt < :cutoff
                """, arguments: ["cutoff": cutoffString])

                var prunedFiles: [String] = []
                for row in staleRows {
                    guard let idString: String = row["id"], let id = DictationID(string: idString) else { continue }
                    let chunks = chunkFiles.withLock { $0[id] ?? [] }
                    for file in chunks.union([clipURL(for: id)]) {
                        do {
                            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                            guard attributes[.type] as? FileAttributeType != .typeDirectory else { continue }
                            try FileManager.default.removeItem(at: file)
                            prunedFiles.append(file.lastPathComponent)
                            Self.log.info("Pruned stale audio clip: \(file.lastPathComponent, privacy: .public)")
                        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                            continue
                        } catch {
                            Self.log.warning("Failed to prune stale clip \(file.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
                        }
                    }
                    _ = chunkFiles.withLock { $0.removeValue(forKey: id) }
                    try db.execute(sql: "UPDATE dictation SET retryable = 0 WHERE id = :id", arguments: ["id": idString])
                }
                return prunedFiles
            }
        } catch {
            Self.log.error("Failed to prune stale clips: \(String(describing: error), privacy: .public)")
            throw StoreFailure.sweepFailed
        }
    }

    private func deleteAllClips() throws(StoreFailure) -> Int {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: clipsDirectoryURL.path) else {
            return 0
        }

        let fileURLs: [URL]
        do {
            fileURLs = try fileManager.contentsOfDirectory(
                at: clipsDirectoryURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            Self.log.error("Failed to enumerate clips directory for purge: \(String(describing: error), privacy: .public)")
            throw StoreFailure.sweepFailed
        }

        var count = 0
        for fileURL in fileURLs {
            let resourceValues = try? fileURL.resourceValues(forKeys: [.isDirectoryKey])
            if resourceValues?.isDirectory == true {
                continue
            }
            do {
                let attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
                guard attributes[.type] as? FileAttributeType != .typeDirectory else {
                    continue
                }
                try fileManager.removeItem(at: fileURL)
                count += 1
                Self.log.info("Deleted audio clip during purge: \(fileURL.lastPathComponent, privacy: .public)")
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                continue
            } catch {
                Self.log.error("Failed to remove clip during purge: \(fileURL.lastPathComponent, privacy: .public)")
                throw StoreFailure.cleanupFailed
            }
        }
        return count
    }
}

private struct DictationRecord: Codable, FetchableRecord, PersistableRecord, TableRecord, Identifiable {
    static let databaseTableName = "dictation"

    var id: String
    var startedAt: String
    var state: String
    var transcript: String?
    var failureReason: String?
    var retryable: Bool
}
