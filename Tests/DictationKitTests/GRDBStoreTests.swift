import Darwin
import Foundation
import Testing
import GRDB

@testable import DictationAdapters
@testable import DictationKit

@Suite("GRDBStore")
struct GRDBStoreTests {

    @Test("Large-directory index and cleanup benchmark",
          .enabled(if: ProcessInfo.processInfo.environment["RUN_STORE_BENCHMARKS"] == "1"))
    func largeDirectoryCleanupBenchmark() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let clips = root.appendingPathComponent("clips", isDirectory: true)
        try FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true)
        for index in 0..<5_000 {
            FileManager.default.createFile(atPath: clips.appendingPathComponent("orphan-\(index).m4a").path,
                                           contents: Data([0]))
        }
        let startOpen = ContinuousClock.now
        let store = try GRDBStore(databaseURL: root.appendingPathComponent("history.sqlite"), clipsDirectoryURL: clips)
        let openElapsed = startOpen.duration(to: .now)
        let startSweep = ContinuousClock.now
        let deleted = try await store.sweepOrphanedClips()
        let sweepElapsed = startSweep.duration(to: .now)
        print("STORE_BENCHMARK files=5000 open_index=\(openElapsed) cleanup=\(sweepElapsed) deleted=\(deleted.count)")
        #expect(deleted.count == 5_000)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("speech_to_text_tests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("Migrator creates the dictation table with correct schema, migrations, and defaults")
    func migratorCreatesDictationTable() throws {
        let dbQueue = try DatabaseQueue()
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try GRDBStore(dbQueue: dbQueue, clipsDirectoryURL: tempDir)
        #expect(FileManager.default.fileExists(atPath: store.clipsDirectoryURL.path))

        try dbQueue.read { db in
            #expect(try db.tableExists("dictation"))
            let columns = try db.columns(in: "dictation")
            let colNames = Set(columns.map { $0.name })
            #expect(colNames.contains("id"))
            #expect(colNames.contains("startedAt"))
            #expect(colNames.contains("state"))
            #expect(colNames.contains("transcript"))
            #expect(colNames.contains("failureReason"))
            #expect(colNames.contains("retryable"))

            let primaryKey = try db.primaryKey("dictation")
            #expect(primaryKey.columns == ["id"])
        }
    }

    @Test("Sweep retains audio for a partial transcript with failure")
    func sweepRetainsPartialFailure() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try GRDBStore.inMemory(clipsDirectoryURL: dir)
        let record = Dictation(id: DictationID(), startedAt: Date(), state: .idle,
                               transcript: "First chunk", failureReason: "Network error")
        try await store.save(record)
        let url = store.clipURL(for: record.id, chunkIndex: 0)
        try Data([1]).write(to: url)
        #expect(try await store.sweepOrphanedClips().isEmpty)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(try await store.dictationIDsWithRetainedAudio().contains(record.id))
    }

    @Test("Failed unlink is reported without rolling back text or deleting the owning row")
    func cleanupFailurePreservesCommittedText() async throws {
        let dir = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = try GRDBStore.inMemory(clipsDirectoryURL: dir)
        var record = Dictation(id: DictationID(), startedAt: Date())
        try await store.save(record)
        let url = store.clipURL(for: record.id)
        try Data([1]).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        record.transcript = "Durable text"
        record.state = .idle
        await #expect(throws: StoreFailure.cleanupFailed) { try await store.save(record) }
        #expect(try await store.fetch(id: record.id)?.transcript == "Durable text")
        #expect(FileManager.default.fileExists(atPath: url.path))
        await #expect(throws: StoreFailure.cleanupFailed) { try await store.delete(id: record.id) }
        #expect(try await store.fetch(id: record.id) != nil)
        await #expect(throws: StoreFailure.sweepFailed) { try await store.sweepOrphanedClips() }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        try await store.save(record)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Concurrent saves and sweeps retain every live capture")
    func sweepAndCaptureOwnershipAreSerialized() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try GRDBStore.inMemory(clipsDirectoryURL: dir)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<32 {
                group.addTask {
                    let record = Dictation(id: DictationID(), startedAt: Date())
                    try await store.save(record)
                    let url = store.clipURL(for: record.id)
                    try Data([1]).write(to: url)
                    try await store.sweepOrphanedClips()
                    #expect(FileManager.default.fileExists(atPath: url.path))
                }
            }
            try await group.waitForAll()
        }
    }

    @Test("Cleanup reloads existing chunk paths once and handles missing chunk indices")
    func chunkIndexSurvivesReopenAndGaps() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = DictationID()
        // Existing files from a previous app launch, including a gap in numbering.
        let first = dir.appendingPathComponent("\(id.stringValue)_chunk_0.m4a")
        let last = dir.appendingPathComponent("\(id.stringValue)_chunk_9.m4a")
        try Data([1]).write(to: first)
        try Data([2]).write(to: last)
        let store = try GRDBStore.inMemory(clipsDirectoryURL: dir)
        try await store.save(Dictation(id: id, startedAt: Date()))
        try await store.delete(id: id)
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(!FileManager.default.fileExists(atPath: last.path))
    }

    @Test("Concurrent successful saves serialize cleanup for the same ID")
    func concurrentSuccessfulSaves() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try GRDBStore.inMemory(clipsDirectoryURL: dir)
        let record = Dictation(id: DictationID(), startedAt: Date(), state: .idle, transcript: "Saved")
        let chunk = store.clipURL(for: record.id, chunkIndex: 2)
        try Data([1]).write(to: chunk)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { try await store.save(record) } }
            try await group.waitForAll()
        }
        #expect(try await store.fetch(id: record.id)?.transcript == "Saved")
        #expect(!FileManager.default.fileExists(atPath: chunk.path))
    }

    @Test("startedAt is stored as UTC ISO-8601 text in the database")
    func startedAtIsStoredAsUTCISO8601() async throws {
        let dbQueue = try DatabaseQueue()
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try GRDBStore(dbQueue: dbQueue, clipsDirectoryURL: tempDir)

        let testDate = Date(timeIntervalSince1970: 1772635200) // 2026-03-04T14:40:00Z
        let dictation = Dictation(id: DictationID(), startedAt: testDate)

        try await store.save(dictation)

        try await dbQueue.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT startedAt, retryable FROM dictation WHERE id = ?", arguments: [dictation.id.stringValue])

            let startedAtRaw: String? = row?["startedAt"]
            let retryableRaw: Int? = row?["retryable"]

            #expect(startedAtRaw != nil)
            #expect(startedAtRaw?.hasSuffix("Z") == true)
            #expect(startedAtRaw == "2026-03-04T14:40:00Z")
            #expect(retryableRaw == 1)
        }

        let fetched = try await store.fetch(id: dictation.id)
        #expect(fetched != nil)
        #expect(fetched?.id == dictation.id)
        #expect(fetched?.state == .recording)
        #expect(abs(fetched!.startedAt.timeIntervalSince(testDate)) < 0.001)
    }

    @Test("CRUD operations: insert, update, fetch, allIDs")
    func crudOperations() async throws {
        let dbQueue = try DatabaseQueue()
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try GRDBStore(dbQueue: dbQueue, clipsDirectoryURL: tempDir)

        let id1 = DictationID()
        let id2 = DictationID()
        let d1 = Dictation(id: id1, startedAt: Date())
        let d2 = Dictation(id: id2, startedAt: Date())

        try await store.save(d1)
        try await store.save(d2)

        let allIDs = try await store.allIDs()
        #expect(allIDs.count == 2)
        #expect(allIDs.contains(id1))
        #expect(allIDs.contains(id2))

        let updatedD1 = Dictation(id: id1, startedAt: d1.startedAt, state: .idle)
        try await store.save(updatedD1)

        let fetchedUpdated = try await store.fetch(id: id1)
        #expect(fetchedUpdated?.state == .idle)

        let notFound = try await store.fetch(id: DictationID())
        #expect(notFound == nil)
    }

    @Test("Saving transcript deletes audio clip in same operation (AR-10, AD-7, FR-14)")
    func savingTranscriptDeletesAudioClip() async throws {
        let dbQueue = try DatabaseQueue()
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try GRDBStore(dbQueue: dbQueue, clipsDirectoryURL: tempDir)

        let id = DictationID()
        var d = Dictation(id: id, startedAt: Date())
        try await store.save(d)

        let clipURL = store.clipURL(for: id)
        FileManager.default.createFile(atPath: clipURL.path, contents: Data([0x01, 0x02, 0x03]))
        #expect(FileManager.default.fileExists(atPath: clipURL.path))

        // Update dictation with transcript
        d.transcript = "Testo trascritto verbatim."
        d.state = .idle
        try await store.save(d)

        // Verify database row contains transcript
        let fetched = try await store.fetch(id: id)
        #expect(fetched?.transcript == "Testo trascritto verbatim.")

        // Verify audio file is deleted on disk
        #expect(!FileManager.default.fileExists(atPath: clipURL.path))
    }

    @Test("Saving failure retains audio clip on disk (AD-8, FR-14)")
    func savingFailureRetainsAudioClip() async throws {
        let dbQueue = try DatabaseQueue()
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try GRDBStore(dbQueue: dbQueue, clipsDirectoryURL: tempDir)

        let id = DictationID()
        var d = Dictation(id: id, startedAt: Date())
        try await store.save(d)

        let clipURL = store.clipURL(for: id)
        FileManager.default.createFile(atPath: clipURL.path, contents: Data([0x01, 0x02, 0x03]))
        #expect(FileManager.default.fileExists(atPath: clipURL.path))

        // Update dictation with failure
        d.failureReason = "Transcription timeout"
        d.retryable = true
        d.state = .idle
        try await store.save(d)

        // Verify database row contains failure metadata
        let fetched = try await store.fetch(id: id)
        #expect(fetched?.transcript == nil)
        #expect(fetched?.failureReason == "Transcription timeout")
        #expect(fetched?.retryable == true)

        // Verify audio file is still present on disk
        #expect(FileManager.default.fileExists(atPath: clipURL.path))
    }

    @Test("Launch orphan sweep removes unmatched files and preserves valid clips")
    func sweepOrphanedClips() async throws {
        let dbQueue = try DatabaseQueue()
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try GRDBStore(dbQueue: dbQueue, clipsDirectoryURL: tempDir)

        let validID = DictationID()
        let dictation = Dictation(id: validID, startedAt: Date())
        try await store.save(dictation)

        let validClipURL = store.clipURL(for: validID)
        let orphanClipURL1 = tempDir.appendingPathComponent("orphaned.m4a")
        let orphanClipURL2 = tempDir.appendingPathComponent("\(UUID().uuidString).m4a")

        FileManager.default.createFile(atPath: validClipURL.path, contents: Data([0x01, 0x02]))
        FileManager.default.createFile(atPath: orphanClipURL1.path, contents: Data([0x03, 0x04]))
        FileManager.default.createFile(atPath: orphanClipURL2.path, contents: Data([0x05, 0x06]))

        #expect(FileManager.default.fileExists(atPath: validClipURL.path))
        #expect(FileManager.default.fileExists(atPath: orphanClipURL1.path))
        #expect(FileManager.default.fileExists(atPath: orphanClipURL2.path))

        let removed = try await store.sweepOrphanedClips()

        #expect(removed.count == 2)
        #expect(removed.contains("orphaned.m4a"))
        #expect(removed.contains(orphanClipURL2.lastPathComponent))

        #expect(FileManager.default.fileExists(atPath: validClipURL.path))
        #expect(!FileManager.default.fileExists(atPath: orphanClipURL1.path))
        #expect(!FileManager.default.fileExists(atPath: orphanClipURL2.path))
    }

    @Test("Launch orphan sweep removes audio clips for dictations that already have non-nil transcript")
    func sweepRemovesClipsForTranscribedDictations() async throws {
        let dbQueue = try DatabaseQueue()
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try GRDBStore(dbQueue: dbQueue, clipsDirectoryURL: tempDir)

        // 1. Dictation with transcript (should NOT have audio clip)
        let transcribedID = DictationID()
        var transcribedDictation = Dictation(id: transcribedID, startedAt: Date())
        transcribedDictation.transcript = "Testo già trascritto"
        transcribedDictation.state = .idle
        try await store.save(transcribedDictation)

        // 2. Dictation without transcript (e.g. failed/recording, should retain audio clip)
        let failedID = DictationID()
        var failedDictation = Dictation(id: failedID, startedAt: Date())
        failedDictation.failureReason = "Timeout"
        failedDictation.state = .idle
        try await store.save(failedDictation)

        let transcribedClip = store.clipURL(for: transcribedID)
        let failedClip = store.clipURL(for: failedID)

        FileManager.default.createFile(atPath: transcribedClip.path, contents: Data([0x01, 0x02]))
        FileManager.default.createFile(atPath: failedClip.path, contents: Data([0x03, 0x04]))

        #expect(FileManager.default.fileExists(atPath: transcribedClip.path))
        #expect(FileManager.default.fileExists(atPath: failedClip.path))

        let removed = try await store.sweepOrphanedClips()

        #expect(removed.contains("\(transcribedID.stringValue).m4a"))
        #expect(!removed.contains("\(failedID.stringValue).m4a"))

        #expect(!FileManager.default.fileExists(atPath: transcribedClip.path))
        #expect(FileManager.default.fileExists(atPath: failedClip.path))
    }

    @Test("save preserves failureReason and retryable on update")
    func savePreservesFailureReasonAndRetryable() async throws {
        let dbQueue = try DatabaseQueue()
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try GRDBStore(dbQueue: dbQueue, clipsDirectoryURL: tempDir)

        let id = DictationID()
        let d = Dictation(id: id, startedAt: Date())
        try await store.save(d)

        let updated = Dictation(id: id, startedAt: d.startedAt, state: .idle, failureReason: "custom error", retryable: false)
        try await store.save(updated)

        // Verify failureReason and retryable are updated
        try await dbQueue.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT state, failureReason, retryable FROM dictation WHERE id = ?", arguments: [id.stringValue])
            #expect(row?["state"] == "idle")
            #expect(row?["failureReason"] == "custom error")
            #expect(row?["retryable"] == 0)
        }

        let fetched = try await store.fetch(id: id)
        #expect(fetched?.failureReason == "custom error")
        #expect(fetched?.retryable == false)
    }

    @Test("Launch orphan sweep ignores subdirectories and non-m4a files")
    func sweepIgnoresNonM4aAndDirectories() async throws {
        let dbQueue = try DatabaseQueue()
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try GRDBStore(dbQueue: dbQueue, clipsDirectoryURL: tempDir)

        let textFileURL = tempDir.appendingPathComponent("notes.txt")
        let subDirURL = tempDir.appendingPathComponent("subfolder", isDirectory: true)
        let orphanM4A = tempDir.appendingPathComponent("orphaned.m4a")

        FileManager.default.createFile(atPath: textFileURL.path, contents: Data([0x01]))
        try FileManager.default.createDirectory(at: subDirURL, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: orphanM4A.path, contents: Data([0x02]))

        let removed = try await store.sweepOrphanedClips()

        #expect(removed == ["orphaned.m4a"])
        #expect(FileManager.default.fileExists(atPath: textFileURL.path))
        #expect(FileManager.default.fileExists(atPath: subDirURL.path))
        #expect(!FileManager.default.fileExists(atPath: orphanM4A.path))
    }

    @Test("First launch creates database file and clips directory on disk")
    func firstLaunchCreatesDatabaseAndClipsDirectory() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("history.sqlite")
        let clipsURL = tempDir.appendingPathComponent("clips", isDirectory: true)

        #expect(!FileManager.default.fileExists(atPath: dbURL.path))
        #expect(!FileManager.default.fileExists(atPath: clipsURL.path))

        _ = try GRDBStore(databaseURL: dbURL, clipsDirectoryURL: clipsURL)

        #expect(FileManager.default.fileExists(atPath: dbURL.path))
        #expect(FileManager.default.fileExists(atPath: clipsURL.path))
    }

    @Test("Delete removes database row and clip file")
    func deleteRemovesDatabaseRowAndClipFile() async throws {
        let dbQueue = try DatabaseQueue()
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try GRDBStore(dbQueue: dbQueue, clipsDirectoryURL: tempDir)

        let id = DictationID()
        let dictation = Dictation(id: id, startedAt: Date())
        try await store.save(dictation)

        let clipURL = store.clipURL(for: id)
        FileManager.default.createFile(atPath: clipURL.path, contents: Data([0xAA, 0xBB]))

        #expect(try await store.fetch(id: id) != nil)
        #expect(FileManager.default.fileExists(atPath: clipURL.path))

        try await store.delete(id: id)

        #expect(try await store.fetch(id: id) == nil)
        #expect(!FileManager.default.fileExists(atPath: clipURL.path))
    }

    @Test("Delete removes multi-chunk files alongside primary clip")
    func deleteRemovesMultiChunkFiles() async throws {
        let dbQueue = try DatabaseQueue()
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try GRDBStore(dbQueue: dbQueue, clipsDirectoryURL: tempDir)

        let id = DictationID()
        let dictation = Dictation(id: id, startedAt: Date())
        try await store.save(dictation)

        let primaryClip = store.clipURL(for: id)
        let chunk0 = store.clipURL(for: id, chunkIndex: 0)
        let chunk1 = store.clipURL(for: id, chunkIndex: 1)

        FileManager.default.createFile(atPath: primaryClip.path, contents: Data([0x01]))
        FileManager.default.createFile(atPath: chunk0.path, contents: Data([0x02]))
        FileManager.default.createFile(atPath: chunk1.path, contents: Data([0x03]))

        #expect(FileManager.default.fileExists(atPath: primaryClip.path))
        #expect(FileManager.default.fileExists(atPath: chunk0.path))
        #expect(FileManager.default.fileExists(atPath: chunk1.path))

        try await store.delete(id: id)

        #expect(!FileManager.default.fileExists(atPath: primaryClip.path))
        #expect(!FileManager.default.fileExists(atPath: chunk0.path))
        #expect(!FileManager.default.fileExists(atPath: chunk1.path))
    }

    @Test("Launch orphan sweep correctly parses chunk filenames and sweeps orphaned chunks while retaining valid ones")
    func sweepOrphanedClipsHandlesChunkFiles() async throws {
        let dbQueue = try DatabaseQueue()
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try GRDBStore(dbQueue: dbQueue, clipsDirectoryURL: tempDir)

        // 1. Retained dictation (no transcript yet)
        let retainedID = DictationID()
        var retainedDictation = Dictation(id: retainedID, startedAt: Date())
        retainedDictation.state = .recording
        try await store.save(retainedDictation)

        // 2. Transcribed dictation (should not have clips)
        let transcribedID = DictationID()
        var transcribedDictation = Dictation(id: transcribedID, startedAt: Date())
        transcribedDictation.transcript = "Already transcribed"
        transcribedDictation.state = .idle
        try await store.save(transcribedDictation)

        // Create chunk files
        let retainedChunk0 = store.clipURL(for: retainedID, chunkIndex: 0)
        let retainedChunk1 = store.clipURL(for: retainedID, chunkIndex: 1)
        let transcribedChunk0 = store.clipURL(for: transcribedID, chunkIndex: 0)
        let unreferencedID = DictationID()
        let unreferencedChunk0 = store.clipURL(for: unreferencedID, chunkIndex: 0)

        FileManager.default.createFile(atPath: retainedChunk0.path, contents: Data([0x01]))
        FileManager.default.createFile(atPath: retainedChunk1.path, contents: Data([0x02]))
        FileManager.default.createFile(atPath: transcribedChunk0.path, contents: Data([0x03]))
        FileManager.default.createFile(atPath: unreferencedChunk0.path, contents: Data([0x04]))

        let swept = try await store.sweepOrphanedClips()

        // Swept should contain transcribed and unreferenced chunks
        #expect(swept.contains(transcribedChunk0.lastPathComponent))
        #expect(swept.contains(unreferencedChunk0.lastPathComponent))
        #expect(!swept.contains(retainedChunk0.lastPathComponent))
        #expect(!swept.contains(retainedChunk1.lastPathComponent))

        #expect(FileManager.default.fileExists(atPath: retainedChunk0.path))
        #expect(FileManager.default.fileExists(atPath: retainedChunk1.path))
        #expect(!FileManager.default.fileExists(atPath: transcribedChunk0.path))
        #expect(!FileManager.default.fileExists(atPath: unreferencedChunk0.path))
    }

    @Test("Fresh and legacy store artifacts are owner-only")
    func storePermissionsAreHardened() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("legacy", isDirectory: true)
        let clips = base.appendingPathComponent("clips", isDirectory: true)
        let database = base.appendingPathComponent("history.sqlite")
        try FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o777])
        FileManager.default.createFile(atPath: database.path, contents: Data(), attributes: [.posixPermissions: 0o666])
        let store = try GRDBStore(databaseURL: database, clipsDirectoryURL: clips)
        try await store.save(Dictation(id: DictationID(), startedAt: Date()))

        func mode(_ url: URL) throws -> Int {
            (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
        }
        #expect(try mode(base) == 0o700)
        #expect(try mode(clips) == 0o700)
        #expect(try mode(database) == 0o600)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: database.path + suffix)
            if FileManager.default.fileExists(atPath: sidecar.path) { #expect(try mode(sidecar) == 0o600) }
        }

        for suffix in ["-wal", "-shm", "-journal"] {
            let sidecar = URL(fileURLWithPath: database.path + suffix)
            FileManager.default.createFile(atPath: sidecar.path, contents: Data(), attributes: [.posixPermissions: 0o666])
        }
        try PrivateFiles.database(database)
        for suffix in ["-wal", "-shm", "-journal"] {
            #expect(try mode(URL(fileURLWithPath: database.path + suffix)) == 0o600)
        }
    }

    @Test("Store rejects linked database and clips paths")
    func storeRejectsLinks() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target", isDirectory: true)
        let linkedClips = root.appendingPathComponent("clips", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkedClips, withDestinationURL: target)
        #expect(throws: StoreFailure.migrationFailed) {
            try GRDBStore(databaseURL: root.appendingPathComponent("one.sqlite"), clipsDirectoryURL: linkedClips)
        }

        let original = root.appendingPathComponent("original.sqlite")
        let linked = root.appendingPathComponent("linked.sqlite")
        FileManager.default.createFile(atPath: original.path, contents: Data())
        #expect(link(original.path, linked.path) == 0)
        #expect(throws: StoreFailure.migrationFailed) {
            try GRDBStore(databaseURL: linked, clipsDirectoryURL: target.appendingPathComponent("safe"))
        }


        let ancestor = root.appendingPathComponent("ancestor", isDirectory: true)
        let ancestorLink = root.appendingPathComponent("ancestor-link", isDirectory: true)
        try FileManager.default.createDirectory(at: ancestor, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: ancestorLink, withDestinationURL: ancestor)
        #expect(throws: StoreFailure.migrationFailed) {
            try GRDBStore(
                databaseURL: ancestorLink.appendingPathComponent("nested/history.sqlite"),
                clipsDirectoryURL: ancestorLink.appendingPathComponent("nested/clips")
            )
        }
    }

    @Test("clearAllHistory synchronously deletes all records and all clip files")
    func clearAllHistoryRemovesDatabaseRowsAndAllClipFiles() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let dbURL = root.appendingPathComponent("history.sqlite")
        let clipsURL = root.appendingPathComponent("clips", isDirectory: true)
        let store = try GRDBStore(databaseURL: dbURL, clipsDirectoryURL: clipsURL)

        // 1. Dictation with transcript
        let id1 = DictationID()
        let d1 = Dictation(id: id1, startedAt: Date(), state: .idle, transcript: "Trascrizione completata")
        try await store.save(d1)

        // 2. Dictation with failure
        let id2 = DictationID()
        let d2 = Dictation(id: id2, startedAt: Date(), state: .idle, failureReason: "Timeout", retryable: true)
        try await store.save(d2)

        // Create clip files for d1, d2, chunks, and an orphan
        let clip1 = store.clipURL(for: id1)
        let clip2 = store.clipURL(for: id2)
        let chunk2 = store.clipURL(for: id2, chunkIndex: 0)
        let orphan = clipsURL.appendingPathComponent("orphan_clip.m4a")

        FileManager.default.createFile(atPath: clip1.path, contents: Data([1, 2]))
        FileManager.default.createFile(atPath: clip2.path, contents: Data([3, 4]))
        FileManager.default.createFile(atPath: chunk2.path, contents: Data([5, 6]))
        FileManager.default.createFile(atPath: orphan.path, contents: Data([7, 8]))

        #expect(FileManager.default.fileExists(atPath: clip1.path))
        #expect(FileManager.default.fileExists(atPath: clip2.path))
        #expect(FileManager.default.fileExists(atPath: chunk2.path))
        #expect(FileManager.default.fileExists(atPath: orphan.path))
        #expect(try await store.allIDs().count == 2)

        // Run purge
        let result = try await store.clearAllHistory()

        #expect(result.deletedRecordsCount == 2)
        #expect(result.deletedClipsCount == 4)
        #expect(try await store.allIDs().isEmpty)
        #expect(try await store.fetch(id: id1) == nil)
        #expect(try await store.fetch(id: id2) == nil)

        #expect(!FileManager.default.fileExists(atPath: clip1.path))
        #expect(!FileManager.default.fileExists(atPath: clip2.path))
        #expect(!FileManager.default.fileExists(atPath: chunk2.path))
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
    }

    @Test("pruneStaleClips removes only failed clips older than threshold")
    func pruneStaleClipsRemovesOnlyExpiredFailedClips() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let dbURL = root.appendingPathComponent("history.sqlite")
        let clipsURL = root.appendingPathComponent("clips", isDirectory: true)
        let store = try GRDBStore(databaseURL: dbURL, clipsDirectoryURL: clipsURL)

        // Old failure from 48h ago
        let oldID = DictationID()
        let oldDate = Date().addingTimeInterval(-172_800)
        let oldDictation = Dictation(id: oldID, startedAt: oldDate, state: .idle, failureReason: "Old failure", retryable: true)
        try await store.save(oldDictation)

        // Recent failure from 1h ago
        let recentID = DictationID()
        let recentDate = Date().addingTimeInterval(-3_600)
        let recentDictation = Dictation(id: recentID, startedAt: recentDate, state: .idle, failureReason: "Recent failure", retryable: true)
        try await store.save(recentDictation)

        let oldClip = store.clipURL(for: oldID)
        let recentClip = store.clipURL(for: recentID)
        FileManager.default.createFile(atPath: oldClip.path, contents: Data([1]))
        FileManager.default.createFile(atPath: recentClip.path, contents: Data([2]))

        // Prune older than 24h
        let pruned = try await store.pruneStaleClips(olderThan: 86_400)

        #expect(pruned.contains(oldClip.lastPathComponent))
        #expect(!pruned.contains(recentClip.lastPathComponent))
        #expect(!FileManager.default.fileExists(atPath: oldClip.path))
        #expect(FileManager.default.fileExists(atPath: recentClip.path))

        let fetchedOld = try await store.fetch(id: oldID)
        #expect(fetchedOld?.retryable == false)
    }

    @Test("clearAllHistory throws cleanupFailed if file deletion is blocked")
    func clearAllHistoryFailsOnLockedFiles() async throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.appendingPathComponent("clips").path)
            try? FileManager.default.removeItem(at: root)
        }

        let dbURL = root.appendingPathComponent("history.sqlite")
        let clipsURL = root.appendingPathComponent("clips", isDirectory: true)
        let store = try GRDBStore(databaseURL: dbURL, clipsDirectoryURL: clipsURL)

        let id = DictationID()
        try await store.save(Dictation(id: id, startedAt: Date()))
        let clip = store.clipURL(for: id)
        try Data([1]).write(to: clip)

        // Restrict write permissions on clips folder to prevent deletion
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: clipsURL.path)

        await #expect(throws: StoreFailure.cleanupFailed) {
            try await store.clearAllHistory()
        }

        // Restore permissions and verify cleanup succeeds
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: clipsURL.path)
        let result = try await store.clearAllHistory()
        #expect(result.deletedClipsCount == 1)
        #expect(!FileManager.default.fileExists(atPath: clip.path))
    }
}
