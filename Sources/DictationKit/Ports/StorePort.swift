import Foundation

/// Persistent storage for dictation records and their audio clips.
///
/// SQLite is the single source of truth for history (AD-6), and the database
/// row owns the audio file (AD-7). The core interacts with storage exclusively
/// through this port; no SQLite or filesystem types cross this boundary (AD-1).
public protocol StorePort: Sendable {

    /// Persists a dictation record, inserting if new or updating if existing.
    ///
    /// - Parameter dictation: The dictation entity to persist.
    /// - Throws: `StoreFailure.writeFailed` if saving fails, or `.cleanupFailed`
    ///   if the transcript is committed but its audio could not be removed.
    func save(_ dictation: Dictation) async throws(StoreFailure)

    /// Retrieves a stored dictation by its identity.
    ///
    /// - Parameter id: The stable identity of the dictation to fetch.
    /// - Returns: The matching `Dictation`, or `nil` if not found.
    /// - Throws: `StoreFailure.readFailed` if the query fails.
    func fetch(id: DictationID) async throws(StoreFailure) -> Dictation?

    /// Returns the set of all dictation identities currently in the store.
    ///
    /// - Returns: A set of `DictationID`s.
    /// - Throws: `StoreFailure.readFailed` if querying fails.
    func allIDs() async throws(StoreFailure) -> Set<DictationID>

    /// Returns the file URL for a dictation's audio clip.
    ///
    /// - Parameter id: The stable identity of the dictation.
    /// - Returns: The file URL inside the store-managed clips directory.
    func clipURL(for id: DictationID) -> URL

    /// Returns the file URL for a continuous dictation chunk audio clip.
    ///
    /// - Parameters:
    ///   - id: The stable identity of the dictation.
    ///   - chunkIndex: The zero-based index of the chunk.
    /// - Returns: The file URL inside the store-managed clips directory.
    func clipURL(for id: DictationID, chunkIndex: Int) -> URL

    /// Deletes a dictation record and removes its associated audio clip from disk (AD-7).
    ///
    /// - Parameter id: The identity of the dictation to delete.
    /// - Throws: `StoreFailure.writeFailed` if the database delete fails, or
    ///   `.cleanupFailed` if audio removal fails and the owning row is retained.
    func delete(id: DictationID) async throws(StoreFailure)

    /// Sweeps the clips directory, unlinking files with no matching database row.
    ///
    /// - Returns: The list of deleted file names.
    /// - Throws: `StoreFailure.sweepFailed` if directory access fails.
    @discardableResult
    func sweepOrphanedClips() async throws(StoreFailure) -> [String]

    /// Deletes all dictation records from the database and removes all audio clips and chunk files from disk.
    ///
    /// - Returns: A `PurgeResult` containing the number of deleted database records and audio files.
    /// - Throws: `StoreFailure.writeFailed` or `StoreFailure.cleanupFailed`.
    @discardableResult
    func clearAllHistory() async throws(StoreFailure) -> PurgeResult

    /// Prunes retained audio clips for failed or abandoned dictations older than the specified time interval.
    ///
    /// - Parameter maxAge: Maximum age in seconds before a failed dictation's audio is purged.
    /// - Returns: The list of unlinked clip file names.
    /// - Throws: `StoreFailure.sweepFailed` or `StoreFailure.cleanupFailed`.
    @discardableResult
    func pruneStaleClips(olderThan maxAge: TimeInterval) async throws(StoreFailure) -> [String]
}

/// The result summary of a purge operation.
public struct PurgeResult: Sendable, Equatable {
    public let deletedRecordsCount: Int
    public let deletedClipsCount: Int

    public init(deletedRecordsCount: Int, deletedClipsCount: Int) {
        self.deletedRecordsCount = deletedRecordsCount
        self.deletedClipsCount = deletedClipsCount
    }
}

extension StorePort {

    /// Default implementation deriving chunk URL from `clipURL(for:)`.
    public func clipURL(for id: DictationID, chunkIndex: Int) -> URL {
        let baseURL = clipURL(for: id)
        let parentDir = baseURL.deletingLastPathComponent()
        return parentDir.appendingPathComponent("\(id.stringValue)_chunk_\(chunkIndex).m4a")
    }

    /// Prunes stale retained audio clips older than 24 hours (86,400 seconds) by default.
    @discardableResult
    public func pruneStaleClips() async throws(StoreFailure) -> [String] {
        try await pruneStaleClips(olderThan: 86_400)
    }
}
