import Foundation
import GRDB

/// GRDB for structured data (bible/library tables — Q2 in progress.md; plain
/// files handle downloads instead, see `DiskCache` and T46).
///
/// A single `DatabaseQueue`, not a pool: GRDB serializes writes internally
/// regardless, and a queue is the simpler default until profiling says a
/// pool's concurrent reads are actually needed.
final class Database: Sendable {
    let queue: DatabaseQueue

    init(path: URL, migrator: DatabaseMigrator) throws {
        queue = try DatabaseQueue(path: path.path)
        try migrator.migrate(queue)
    }

    /// In-memory database: same tables, nothing kept after the app quits.
    /// Only `makeResilient` uses it, as the last fallback.
    init(inMemoryWith migrator: DatabaseMigrator) throws {
        queue = try DatabaseQueue()
        try migrator.migrate(queue)
    }

    /// Never fails, so a bad database file can no longer crash every launch
    /// (it used to be `try!` in `AppComposition`, an endless crash loop for
    /// that user until they deleted the app).
    ///
    /// 1. The normal file, as before. Every user whose database opens today
    ///    takes this path and sees no change.
    /// 2. Only when SQLite says the file itself is broken (`SQLITE_CORRUPT`,
    ///    `SQLITE_NOTADB`): rename it aside (kept, not deleted) and start a
    ///    fresh file. The tables are caches (Bible chapters, verse of the
    ///    day, the play-analytics queue), refilled from the server.
    /// 3. Anything else (disk full, a launch before the phone's first unlock,
    ///    a migration error): an in-memory database for this launch only.
    ///    The file is left untouched, so the next launch tries it again and
    ///    nothing is lost to a passing error.
    static func makeResilient(
        migrator: DatabaseMigrator = .empty,
        report: (any Error) -> Void = { _ in }
    ) -> Database {
        do {
            return try makeDefault(migrator: migrator)
        } catch {
            report(error)
            if let dbError = error as? DatabaseError,
               dbError.resultCode == .SQLITE_CORRUPT || dbError.resultCode == .SQLITE_NOTADB,
               let path = try? defaultPath() {
                let aside = path.appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970))")
                try? FileManager.default.moveItem(at: path, to: aside)
                for suffix in ["-wal", "-shm"] {
                    try? FileManager.default.removeItem(at: URL(fileURLWithPath: path.path + suffix))
                }
                do {
                    return try Database(path: path, migrator: migrator)
                } catch {
                    report(error)
                }
            }
            do {
                return try Database(inMemoryWith: migrator)
            } catch {
                // An in-memory SQLite failing means the process itself is
                // broken; nothing left to fall back to.
                fatalError("In-memory database failed: \(error)")
            }
        }
    }

    private static func defaultPath() throws -> URL {
        let directory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return directory.appendingPathComponent("ghallelujah.sqlite")
    }

    static func makeDefault(migrator: DatabaseMigrator = .empty) throws -> Database {
        try Database(path: defaultPath(), migrator: migrator)
    }
}

extension DatabaseMigrator {
    /// No migrations registered yet. Each feature task (T27+) adds its own
    /// `registerMigration("...")` here, in order, as it defines tables —
    /// nothing pre-declared for schemas that don't exist yet.
    static var empty: DatabaseMigrator {
        DatabaseMigrator()
    }
}
