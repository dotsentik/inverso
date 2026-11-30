import Foundation
import SQLite3

/// Stores the conversion log in a local SQLite database through the SQLite3 C API.
/// The database connection is opened lazily on a background serial queue and closed when
/// logging is disabled.
@MainActor
final class ConversionLogStore: ObservableObject {

    @Published private(set) var logs: [ConversionLog] = []

    private let backend: DatabaseBackend

    init(databaseURL: URL? = nil) {
        self.backend = DatabaseBackend(databaseURL: databaseURL)
    }

    /// True when the underlying SQLite connection is currently open.
    var isDatabaseOpen: Bool {
        backend.isOpen
    }

    // MARK: - Database Path & Migration

    nonisolated static let databaseFileName = "conversion_log.sqlite"

    /// Where the log lives by default. Creates nothing.
    nonisolated fileprivate static var defaultDatabaseDirectory: URL {
        URL.applicationSupportDirectory.appendingPathComponent("Inverso", isDirectory: true)
    }

    nonisolated fileprivate static func defaultDatabasePath() -> String {
        let dir = defaultDatabaseDirectory
        // Data directory of the app's former name
        let legacyDir = URL.applicationSupportDirectory.appendingPathComponent("LangSwitcher", isDirectory: true)
        migrateLegacyLog(from: legacyDir, to: dir)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // An existing directory keeps its old mode otherwise
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir.appendingPathComponent(databaseFileName).path
    }

    /// The log holds the user's text: only the owner may read the database or its -wal / -shm
    /// files. SQLite gives new -wal / -shm files the mode of the database file.
    nonisolated static func restrictPermissions(
        ofDatabaseAt path: String, fileManager: FileManager = .default
    ) {
        // setAttributes follows symbolic links: never change the mode of a file they point to
        for suffix in ["", "-wal", "-shm"]
        where fileManager.fileExists(atPath: path + suffix) && !isNonRegularItem(atPath: path + suffix) {
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path + suffix)
        }
    }

    /// True if something other than a regular file (a symbolic link, a directory) is at `path`.
    /// The last path component is not resolved.
    nonisolated static func isNonRegularItem(atPath path: String, fileManager: FileManager = .default) -> Bool {
        guard let attributes = try? fileManager.attributesOfItem(atPath: path) else { return false }
        return attributes[.type] as? FileAttributeType != .typeRegular
    }

    /// Copies the log from `legacyDir` on the first launch: only when `legacyDir` exists and
    /// `dir` does not. `legacyDir` is left untouched. Returns true if the log was copied.
    /// Symbolic links are not followed: only a real directory with a regular file is copied.
    @discardableResult
    nonisolated static func migrateLegacyLog(
        from legacyDir: URL, to dir: URL, fileManager: FileManager = .default
    ) -> Bool {
        func type(at url: URL) -> FileAttributeType? {
            // attributesOfItem does not resolve a symbolic link at the end of the path
            (try? fileManager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
        }
        guard type(at: legacyDir) == .typeDirectory, !fileManager.fileExists(atPath: dir.path) else {
            return false
        }
        let legacyLog = legacyDir.appendingPathComponent(databaseFileName)
        guard type(at: legacyLog) == .typeRegular else { return false }
        do {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            try fileManager.copyItem(at: legacyLog, to: dir.appendingPathComponent(databaseFileName))
            return true
        } catch {
            Log.logStore.error(
                "Failed to copy the old log: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public)"
            )
            return false
        }
    }

    // MARK: - Lifecycle

    /// Number of the latest database operation issued from the main actor and of the latest one
    /// whose snapshot was applied. Every operation ends with a fresh snapshot; only the snapshot
    /// of the newest operation is applied, so a stale one never overwrites newer (optimistic) edits.
    private var issuedOperation = 0
    private var appliedOperation = 0

    private func beginOperation() -> Int {
        issuedOperation += 1
        return issuedOperation
    }

    /// Publishes the row an insert added, without re-reading the table. Skipped when a snapshot
    /// operation was issued after the insert (`generation` is the count at that time): that
    /// snapshot is queued behind the insert, so it already contains the row, and applying the
    /// row as well could resurrect it after a clear or delete.
    private func applyInsert(_ result: DatabaseBackend.InsertResult, generation: Int, maxEntries: Int) {
        guard generation == issuedOperation, let row = result.row else { return }
        let index = logs.firstIndex { $0.timestamp <= row.timestamp } ?? logs.endIndex
        logs.insert(row, at: index)
        if maxEntries > 0, logs.count > maxEntries {
            logs.removeLast(logs.count - maxEntries)
        }
    }

    private func applySnapshot(_ entries: [ConversionLog], operation: Int) {
        guard operation >= appliedOperation, operation == issuedOperation else { return }
        appliedOperation = operation
        logs = entries
    }

    /// Lazily opens the database and loads existing entries on the background queue.
    func loadIfNeeded() {
        let operation = beginOperation()
        backend.load { [weak self] entries in
            self?.applySnapshot(entries, operation: operation)
        }
    }

    /// Closes the SQLite connection on the background queue and clears in-memory entries.
    func close() {
        let operation = beginOperation()
        backend.close { [weak self] in
            self?.applySnapshot([], operation: operation)
        }
    }

    /// Opens and loads the database when logging is enabled, or closes it when disabled.
    func setLoggingEnabled(_ enabled: Bool) {
        if enabled {
            loadIfNeeded()
        } else {
            close()
        }
    }

    /// True when a log database file exists on disk, whether or not logging is on.
    var databaseFileExists: Bool {
        FileManager.default.fileExists(atPath: backend.databasePath)
    }

    /// Waits for all queued database operations and their `@MainActor` state updates to finish.
    func flush() async {
        await backend.flush()
    }

    // MARK: - Entries

    /// Adds an entry. When `maxEntries` > 0, the oldest entries beyond that limit are deleted
    /// in the same database operation.
    func log(
        inputText: String,
        outputText: String,
        sourceLayout: String,
        targetLayout: String,
        conversionMode: String,
        trimTo maxEntries: Int = 0
    ) {
        let timestamp = Date().timeIntervalSince1970
        let generation = issuedOperation
        backend.insert(
            timestamp: timestamp,
            inputText: inputText,
            outputText: outputText,
            sourceLayout: sourceLayout,
            targetLayout: targetLayout,
            conversionMode: conversionMode,
            trimTo: maxEntries
        ) { [weak self] result in
            self?.applyInsert(result, generation: generation, maxEntries: maxEntries)
        }
    }

    /// Sets the is_correct rating for a log entry. Pass nil to clear the rating.
    func updateRating(id: Int64, isCorrect: Bool?) {
        if let index = logs.firstIndex(where: { $0.id == id }) {
            logs[index].isCorrect = isCorrect
        }
        let operation = beginOperation()
        backend.updateRating(id: id, isCorrect: isCorrect) { [weak self] entries in
            self?.applySnapshot(entries, operation: operation)
        }
    }

    func delete(id: Int64) {
        logs.removeAll { $0.id == id }
        let operation = beginOperation()
        backend.delete(id: id) { [weak self] entries in
            self?.applySnapshot(entries, operation: operation)
        }
    }

    /// Deletes the oldest entries so that at most `max` remain. 0 = unlimited, nothing is deleted.
    func trim(toMaxEntries max: Int) {
        guard max > 0 else { return }
        let operation = beginOperation()
        backend.trim(toMaxEntries: max) { [weak self] entries in
            self?.applySnapshot(entries, operation: operation)
        }
    }

    func clearAll() {
        logs.removeAll()
        let operation = beginOperation()
        backend.clearAll { [weak self] entries in
            self?.applySnapshot(entries, operation: operation)
        }
    }

    // MARK: - Export

    /// All entries as a pretty-printed JSON array.
    func exportJSON() -> String {
        struct ExportEntry: Codable {
            let id: Int64
            let timestamp: String
            let inputText: String
            let outputText: String
            let sourceLayout: String
            let targetLayout: String
            let conversionMode: String
            let isCorrect: Bool?
        }

        let formatter = ISO8601DateFormatter()
        let entries = logs.map { log in
            ExportEntry(
                id: log.id,
                timestamp: formatter.string(from: log.timestamp),
                inputText: log.inputText,
                outputText: log.outputText,
                sourceLayout: log.sourceLayout,
                targetLayout: log.targetLayout,
                conversionMode: log.conversionMode,
                isCorrect: log.isCorrect
            )
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(entries),
            let json = String(data: data, encoding: .utf8)
        {
            return json
        }
        return "[]"
    }
}

// MARK: - Background SQLite Worker

/// Tells SQLite to copy bound text right away, so it does not depend on the lifetime of the Swift string.
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// `@unchecked Sendable` because the compiler cannot see the confinement rules below.
/// - `queue`, `customDatabaseURL`: immutable, safe from anywhere.
/// - `db`: touched only on `queue` (every open, query and close runs inside `queue.async`),
///   except in `deinit`, where no other reference exists.
/// - `hasDispatchedWork`, `openOnMain`: touched only on the main thread. `openOnMain` mirrors
///   `db != nil` as of the last completion delivered to the main actor.
/// Results travel from `queue` to the main actor only as value copies in completions.
private final class DatabaseBackend: @unchecked Sendable {

    /// What an insert reports back: the stored row (nil when the INSERT failed).
    struct InsertResult: Sendable {
        let row: ConversionLog?
    }

    private let queue = DispatchQueue(label: "com.inverso.conversionLogStore", qos: .utility)
    private let customDatabaseURL: URL?
    private var db: OpaquePointer?
    private var hasDispatchedWork = false
    private var openOnMain = false

    /// Path of the database file, without creating anything.
    var databasePath: String {
        if let customDatabaseURL { return customDatabaseURL.path }
        return ConversionLogStore.defaultDatabaseDirectory
            .appendingPathComponent(ConversionLogStore.databaseFileName).path
    }

    init(databaseURL: URL?) {
        self.customDatabaseURL = databaseURL
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    /// True once a completion delivered to the main actor saw the connection open. Never blocks.
    var isOpen: Bool { openOnMain }

    /// Delivers `completion` on the main actor and records whether the connection is open.
    private func deliver(isOpen: Bool, _ completion: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.openOnMain = isOpen
                completion()
            }
        }
    }

    func load(completion: @escaping @MainActor @Sendable ([ConversionLog]) -> Void) {
        hasDispatchedWork = true
        queue.async {
            guard let db = self.openIfNeeded() else {
                self.deliver(isOpen: false) { completion([]) }
                return
            }
            let entries = self.fetchAll(db: db)
            self.deliver(isOpen: true) { completion(entries) }
        }
    }

    func close(completion: @escaping @MainActor @Sendable () -> Void) {
        guard hasDispatchedWork else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    completion()
                }
            }
            return
        }
        queue.async {
            if let currentDB = self.db {
                sqlite3_close(currentDB)
                self.db = nil
                Log.logStore.debug("Closed database")
            }
            self.deliver(isOpen: false, completion)
        }
    }

    func flush() async {
        guard hasDispatchedWork else { return }
        await withCheckedContinuation { continuation in
            queue.async {
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }
        }
    }

    /// Runs `work` on the queue, then delivers a fresh snapshot of all entries to the main actor.
    private func enqueue(
        _ work: @escaping @Sendable (OpaquePointer) -> Void,
        completion: @escaping @MainActor @Sendable ([ConversionLog]) -> Void
    ) {
        hasDispatchedWork = true
        queue.async {
            // Without a database nothing is stored: drop the optimistic edits on the main actor
            guard let db = self.openIfNeeded() else {
                self.deliver(isOpen: false) { completion([]) }
                return
            }
            work(db)
            let entries = self.fetchAll(db: db)
            self.deliver(isOpen: true) { completion(entries) }
        }
    }

    func insert(
        timestamp: Double,
        inputText: String,
        outputText: String,
        sourceLayout: String,
        targetLayout: String,
        conversionMode: String,
        trimTo maxEntries: Int,
        completion: @escaping @MainActor @Sendable (InsertResult) -> Void
    ) {
        hasDispatchedWork = true
        queue.async {
            guard let db = self.openIfNeeded() else {
                self.deliver(isOpen: false) { completion(InsertResult(row: nil)) }
                return
            }
            let row = self.insertRow(
                db: db, timestamp: timestamp, inputText: inputText, outputText: outputText,
                sourceLayout: sourceLayout, targetLayout: targetLayout, conversionMode: conversionMode)
            if maxEntries > 0 {
                self.trimRows(db: db, toMaxEntries: maxEntries)
            }
            self.deliver(isOpen: true) { completion(InsertResult(row: row)) }
        }
    }

    private func insertRow(
        db: OpaquePointer, timestamp: Double, inputText: String, outputText: String,
        sourceLayout: String, targetLayout: String, conversionMode: String
    ) -> ConversionLog? {
        let sql = """
            INSERT INTO conversion_log (timestamp, input_text, output_text, source_layout, target_layout, conversion_mode, is_correct)
            VALUES (?, ?, ?, ?, ?, ?, NULL);
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            Log.logStore.error("Failed to prepare INSERT")
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_double(stmt, 1, timestamp)
        sqlite3_bind_text(stmt, 2, inputText, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 3, outputText, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 4, sourceLayout, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 5, targetLayout, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 6, conversionMode, -1, sqliteTransient)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            Log.logStore.error("INSERT failed")
            return nil
        }
        Log.logStore.debug("Logged conversion '\(inputText, privacy: .private)' -> '\(outputText, privacy: .private)'")
        return ConversionLog(
            id: sqlite3_last_insert_rowid(db),
            timestamp: Date(timeIntervalSince1970: timestamp),
            inputText: inputText,
            outputText: outputText,
            sourceLayout: sourceLayout,
            targetLayout: targetLayout,
            conversionMode: conversionMode,
            isCorrect: nil
        )
    }

    func updateRating(
        id: Int64, isCorrect: Bool?, completion: @escaping @MainActor @Sendable ([ConversionLog]) -> Void
    ) {
        enqueue(
            { db in
                let sql = "UPDATE conversion_log SET is_correct = ? WHERE id = ?;"

                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    Log.logStore.error("Failed to prepare UPDATE")
                    return
                }
                defer { sqlite3_finalize(stmt) }

                if let isCorrect {
                    sqlite3_bind_int(stmt, 1, isCorrect ? 1 : 0)
                } else {
                    sqlite3_bind_null(stmt, 1)
                }
                sqlite3_bind_int64(stmt, 2, id)

                _ = sqlite3_step(stmt)
            }, completion: completion)
    }

    func delete(id: Int64, completion: @escaping @MainActor @Sendable ([ConversionLog]) -> Void) {
        enqueue(
            { db in
                let sql = "DELETE FROM conversion_log WHERE id = ?;"

                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
                defer { sqlite3_finalize(stmt) }

                sqlite3_bind_int64(stmt, 1, id)
                _ = sqlite3_step(stmt)
            }, completion: completion)
    }

    func trim(toMaxEntries max: Int, completion: @escaping @MainActor @Sendable ([ConversionLog]) -> Void) {
        enqueue({ db in self.trimRows(db: db, toMaxEntries: max) }, completion: completion)
    }

    func clearAll(completion: @escaping @MainActor @Sendable ([ConversionLog]) -> Void) {
        enqueue(
            { db in
                let sql = "DELETE FROM conversion_log;"
                var errMsg: UnsafeMutablePointer<CChar>?
                if sqlite3_exec(db, sql, nil, nil, &errMsg) == SQLITE_OK {
                    Log.logStore.info("Cleared all logs")
                }
                sqlite3_free(errMsg)
                // Give the freed pages back to the file system
                var vacuumError: UnsafeMutablePointer<CChar>?
                if sqlite3_exec(db, "VACUUM;", nil, nil, &vacuumError) != SQLITE_OK {
                    Log.logStore.error("VACUUM failed")
                }
                sqlite3_free(vacuumError)
            }, completion: completion)
    }

    // MARK: - Private Queue-Isolated Helpers

    private func trimRows(db: OpaquePointer, toMaxEntries max: Int) {
        let sql = """
            DELETE FROM conversion_log WHERE id NOT IN (
                SELECT id FROM conversion_log ORDER BY timestamp DESC LIMIT ?
            );
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            Log.logStore.error("Failed to prepare TRIM")
            return
        }
        defer { sqlite3_finalize(stmt) }

        // 64-bit: Int32(max) traps on a large limit written to defaults by hand
        sqlite3_bind_int64(stmt, 1, Int64(max))

        if sqlite3_step(stmt) == SQLITE_DONE {
            let deleted = sqlite3_changes(db)
            if deleted > 0 {
                Log.logStore.info("Trimmed \(deleted) old entries (max: \(max))")
            }
        } else {
            Log.logStore.error("TRIM failed")
        }
    }

    private func openIfNeeded() -> OpaquePointer? {
        if let db {
            return db
        }

        let path: String
        if let customDatabaseURL {
            let dir = customDatabaseURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            path = customDatabaseURL.path
        } else {
            path = ConversionLogStore.defaultDatabasePath()
        }

        Log.logStore.debug("Opening database at \(path, privacy: .private)")

        // A symbolic link in place of the database would make us write to (and chmod) whatever
        // it points to. Not SQLITE_OPEN_NOFOLLOW: it also rejects links higher up the path
        // (/var, a relocated Application Support).
        guard !ConversionLogStore.isNonRegularItem(atPath: path) else {
            Log.logStore.error("Database path is not a regular file, not opening it")
            return nil
        }

        var handle: OpaquePointer?
        if sqlite3_open(path, &handle) != SQLITE_OK {
            let err = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            Log.logStore.error("Failed to open database: \(err, privacy: .public)")
            if let handle {
                sqlite3_close(handle)
            }
            return nil
        }

        guard let handle else { return nil }
        db = handle
        // Deleted and cleared entries are overwritten on disk, not just unlinked from the
        // b-tree (the macOS build has this on by default; don't rely on it).
        sqlite3_exec(handle, "PRAGMA secure_delete = ON;", nil, nil, nil)
        createTableIfNeeded(db: handle)
        ConversionLogStore.restrictPermissions(ofDatabaseAt: path)
        return handle
    }

    private func createTableIfNeeded(db: OpaquePointer) {
        let sql = """
            CREATE TABLE IF NOT EXISTS conversion_log (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                timestamp REAL NOT NULL,
                input_text TEXT NOT NULL,
                output_text TEXT NOT NULL,
                source_layout TEXT NOT NULL,
                target_layout TEXT NOT NULL,
                conversion_mode TEXT NOT NULL,
                is_correct INTEGER
            );
            -- Reading the log and trimming it after every insert both sort by time
            CREATE INDEX IF NOT EXISTS idx_conversion_log_timestamp ON conversion_log(timestamp);
            """

        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let err = errMsg.map { String(cString: $0) } ?? "unknown"
            Log.logStore.error("Failed to create table: \(err, privacy: .public)")
            sqlite3_free(errMsg)
        } else {
            Log.logStore.debug("Table ready")
        }
    }

    private func fetchAll(db: OpaquePointer) -> [ConversionLog] {
        let sql =
            "SELECT id, timestamp, input_text, output_text, source_layout, target_layout, conversion_mode, is_correct FROM conversion_log ORDER BY timestamp DESC;"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            Log.logStore.error("Failed to prepare SELECT")
            return []
        }
        defer { sqlite3_finalize(stmt) }

        // NULL comes back as a nil pointer: a database copied from an older version may have one
        func text(_ column: Int32) -> String {
            sqlite3_column_text(stmt, column).map { String(cString: $0) } ?? ""
        }

        var results: [ConversionLog] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let timestamp = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
            let inputText = text(2)
            let outputText = text(3)
            let sourceLayout = text(4)
            let targetLayout = text(5)
            let conversionMode = text(6)

            let isCorrect: Bool?
            if sqlite3_column_type(stmt, 7) == SQLITE_NULL {
                isCorrect = nil
            } else {
                isCorrect = sqlite3_column_int(stmt, 7) != 0
            }

            results.append(
                ConversionLog(
                    id: id,
                    timestamp: timestamp,
                    inputText: inputText,
                    outputText: outputText,
                    sourceLayout: sourceLayout,
                    targetLayout: targetLayout,
                    conversionMode: conversionMode,
                    isCorrect: isCorrect
                ))
        }
        return results
    }
}
