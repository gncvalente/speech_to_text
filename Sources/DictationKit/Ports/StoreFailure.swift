/// Why a persistent store operation failed.
///
/// The core decides nothing about how this reads to a person: the shell turns
/// a case into a sentence. Platform errors (SQLite, GRDB, POSIX) are classified
/// at the adapter boundary into these typed cases.
public enum StoreFailure: Error, Hashable, Sendable {

    /// Database schema migration failed.
    case migrationFailed

    /// A write/insert/update operation to the database failed.
    case writeFailed

    /// A read/query operation against the database failed.
    case readFailed

    /// Directory inspection or orphan cleanup failed.
    case sweepFailed

    /// Audio removal failed; the owning row or committed transcript remains for retry.
    case cleanupFailed
}
