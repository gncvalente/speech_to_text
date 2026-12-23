import Foundation
import DictationKit

/// An in-memory persistent store for dictations and audio clips.
///
/// Stores records in memory and tracks operations for assertions in tests,
/// enabling unit tests to run completely offline, unpermitted and silent (AD-13).
public actor FakeStore: StorePort {

    private var records: [DictationID: Dictation] = [:]
    private var clipFiles: Set<String> = []

    /// How many times save was called.
    public private(set) var saveCount = 0

    /// How many times fetch was called.
    public private(set) var fetchCount = 0

    /// How many times sweep was called.
    public private(set) var sweepCount = 0

    /// How many times delete was called.
    public private(set) var deleteCount = 0

    /// How many times clearAllHistory was called.
    public private(set) var clearAllHistoryCount = 0

    /// How many times pruneStaleClips was called.
    public private(set) var pruneStaleClipsCount = 0

    /// Set to inject a failure on the next store operation.
    public var nextFailure: StoreFailure?

    public init(initialRecords: [Dictation] = [], initialClipFiles: [String] = []) {
        for record in initialRecords {
            self.records[record.id] = record
        }
        self.clipFiles = Set(initialClipFiles)
    }

    public nonisolated func clipURL(for id: DictationID) -> URL {
        URL(fileURLWithPath: "/tmp/fake-clips/\(id.stringValue).m4a")
    }

    public func delete(id: DictationID) async throws(StoreFailure) {
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }

        deleteCount += 1
        records.removeValue(forKey: id)
        let prefix = "\(id.stringValue)_chunk_"
        clipFiles = clipFiles.filter { file in
            file != "\(id.stringValue).m4a" && !file.hasPrefix(prefix)
        }
    }

    public func save(_ dictation: Dictation) async throws(StoreFailure) {
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }

        records[dictation.id] = dictation
        saveCount += 1

        // Audio cleanup rule (AR-10, AD-7, FR-14):
        // On successful transcription (transcript != nil && failureReason == nil), delete audio clip file.
        if dictation.transcript != nil && dictation.failureReason == nil {
            let prefix = "\(dictation.id.stringValue)_chunk_"
            clipFiles = clipFiles.filter { file in
                file != "\(dictation.id.stringValue).m4a" && !file.hasPrefix(prefix)
            }
        }
    }

    public func fetch(id: DictationID) async throws(StoreFailure) -> Dictation? {
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }

        fetchCount += 1
        return records[id]
    }

    public func allIDs() async throws(StoreFailure) -> Set<DictationID> {
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }

        return Set(records.keys)
    }

    @discardableResult
    public func sweepOrphanedClips() async throws(StoreFailure) -> [String] {
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }

        sweepCount += 1

        let retainedIDs = Set(records.values.filter { $0.transcript == nil || $0.failureReason != nil }.map { $0.id.stringValue.lowercased() })
        var removed: [String] = []

        for file in clipFiles {
            let ext = (file as NSString).pathExtension
            guard ext.caseInsensitiveCompare("m4a") == .orderedSame else {
                continue
            }
            let nameWithoutExtension = (file as NSString).deletingPathExtension.lowercased()
            let baseID: String
            if let chunkRange = nameWithoutExtension.range(of: "_chunk_") {
                baseID = String(nameWithoutExtension[..<chunkRange.lowerBound])
            } else {
                baseID = nameWithoutExtension
            }
            if !retainedIDs.contains(baseID) {
                removed.append(file)
            }
        }

        for file in removed {
            clipFiles.remove(file)
        }

        return removed
    }

    @discardableResult
    public func clearAllHistory() async throws(StoreFailure) -> PurgeResult {
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }

        clearAllHistoryCount += 1
        let recordsCount = records.count
        let clipsCount = clipFiles.count
        records.removeAll()
        clipFiles.removeAll()
        return PurgeResult(deletedRecordsCount: recordsCount, deletedClipsCount: clipsCount)
    }

    @discardableResult
    public func pruneStaleClips(olderThan maxAge: TimeInterval) async throws(StoreFailure) -> [String] {
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }

        pruneStaleClipsCount += 1
        let cutoff = Date().addingTimeInterval(-maxAge)
        var removed: [String] = []

        for (id, dictation) in records {
            if (dictation.failureReason != nil || dictation.transcript == nil) && dictation.startedAt < cutoff {
                let idString = id.stringValue.lowercased()
                let prefix = "\(idString)_chunk_"
                let matching = clipFiles.filter {
                    let lower = $0.lowercased()
                    return lower == "\(idString).m4a" || lower.hasPrefix(prefix)
                }
                for file in matching {
                    removed.append(file)
                    clipFiles.remove(file)
                }
            }
        }
        return removed
    }

    /// Helper for tests to add a clip file name.
    public func addClipFile(_ filename: String) {
        clipFiles.insert(filename)
    }

    public func failNextOperation(with failure: StoreFailure) {
        nextFailure = failure
    }

    /// Helper for tests to inspect current clip files.
    public func existingClipFiles() -> Set<String> {
        clipFiles
    }

    /// Helper for tests to inspect saved records.
    public func savedRecords() -> [Dictation] {
        Array(records.values)
    }
}
