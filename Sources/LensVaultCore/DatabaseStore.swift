import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum DatabaseError: Error, LocalizedError {
    case openFailed(String)
    case executeFailed(String)
    case prepareFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "SQLite open failed: \(msg)"
        case .executeFailed(let msg): return "SQLite execute failed: \(msg)"
        case .prepareFailed(let msg): return "SQLite prepare failed: \(msg)"
        }
    }
}

public final class DatabaseStore {
    private var db: OpaquePointer?
    public let path: String

    private static let baseSelectColumns = """
        id, source_type, ph_asset_local_identifier, file_path, filename,
        file_size, sha256, is_icloud_only, has_faces, is_favorite,
        is_screenshot, is_video, ocr_text, transcript_text, created_at, modified_at,
        is_hidden, latitude, longitude, visual_tags
        """

    public static var defaultDatabaseURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("LensVault/lensvault.db")
    }

    public init(path: String) throws {
        self.path = path
        if path != ":memory:" {
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        if sqlite3_open(path, &db) != SQLITE_OK {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            throw DatabaseError.openFailed(msg)
        }
        try configureAndMigrate()
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private func configureAndMigrate() throws {
        try execute("PRAGMA journal_mode=WAL;")
        try execute("PRAGMA busy_timeout=5000;")
        try execute("PRAGMA foreign_keys=ON;")

        try execute("""
        CREATE TABLE IF NOT EXISTS media_items (
            id TEXT PRIMARY KEY,
            source_type TEXT NOT NULL,
            ph_asset_local_identifier TEXT,
            file_path TEXT,
            filename TEXT NOT NULL,
            file_size INTEGER NOT NULL DEFAULT 0,
            sha256 TEXT,
            is_icloud_only INTEGER NOT NULL DEFAULT 0,
            has_faces INTEGER NOT NULL DEFAULT 0,
            is_favorite INTEGER NOT NULL DEFAULT 0,
            is_screenshot INTEGER NOT NULL DEFAULT 0,
            is_video INTEGER NOT NULL DEFAULT 0,
            ocr_text TEXT NOT NULL DEFAULT '',
            transcript_text TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL,
            modified_at REAL NOT NULL,
            is_hidden INTEGER NOT NULL DEFAULT 0,
            feature_print BLOB,
            latitude REAL,
            longitude REAL,
            visual_tags TEXT NOT NULL DEFAULT ''
        );
        """)

        // Safe in-place migrations for databases created before newer columns existed.
        _ = try? execute("ALTER TABLE media_items ADD COLUMN is_hidden INTEGER NOT NULL DEFAULT 0;")
        _ = try? execute("ALTER TABLE media_items ADD COLUMN feature_print BLOB;")
        _ = try? execute("ALTER TABLE media_items ADD COLUMN latitude REAL;")
        _ = try? execute("ALTER TABLE media_items ADD COLUMN longitude REAL;")
        _ = try? execute("ALTER TABLE media_items ADD COLUMN visual_tags TEXT NOT NULL DEFAULT '';")

        try execute("CREATE INDEX IF NOT EXISTS idx_media_sha256 ON media_items(sha256);")
        try execute("CREATE INDEX IF NOT EXISTS idx_media_created_at ON media_items(created_at DESC);")
        try execute("CREATE INDEX IF NOT EXISTS idx_media_screenshot ON media_items(is_screenshot, created_at DESC);")
        try execute("CREATE INDEX IF NOT EXISTS idx_media_hidden ON media_items(is_hidden, created_at DESC);")
        try execute("CREATE INDEX IF NOT EXISTS idx_media_geo ON media_items(latitude, longitude);")

        // Ensure media_fts includes visual_tags; rebuild cleanly if migrating from an older FTS5 schema.
        let ftsHasVisualTags = ftsTableHasColumn("visual_tags")
        if !ftsHasVisualTags {
            _ = try? execute("DROP TABLE IF EXISTS media_fts;")
        }

        try execute("""
        CREATE VIRTUAL TABLE IF NOT EXISTS media_fts USING fts5(
            id UNINDEXED,
            filename,
            ocr_text,
            transcript_text,
            visual_tags,
            tokenize='unicode61'
        );
        """)

        if !ftsHasVisualTags {
            try execute("""
            INSERT INTO media_fts (id, filename, ocr_text, transcript_text, visual_tags)
            SELECT id, filename, ocr_text, transcript_text, visual_tags FROM media_items;
            """)
        }
    }

    private func ftsTableHasColumn(_ name: String) -> Bool {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(media_fts);", -1, &stmt, nil) == SQLITE_OK else {
            return false
        }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let ptr = sqlite3_column_text(stmt, 1), String(cString: ptr) == name {
                return true
            }
        }
        return false
    }

    public func currentJournalMode() throws -> String {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA journal_mode;", -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }
        if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) {
            return String(cString: ptr)
        }
        return ""
    }

    public func upsert(_ item: MediaItem) throws {
        let sql = """
        INSERT INTO media_items (
            id, source_type, ph_asset_local_identifier, file_path, filename,
            file_size, sha256, is_icloud_only, has_faces, is_favorite,
            is_screenshot, is_video, ocr_text, transcript_text, created_at, modified_at,
            is_hidden, latitude, longitude, visual_tags
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            source_type=excluded.source_type,
            ph_asset_local_identifier=excluded.ph_asset_local_identifier,
            file_path=excluded.file_path,
            filename=excluded.filename,
            file_size=excluded.file_size,
            sha256=excluded.sha256,
            is_icloud_only=excluded.is_icloud_only,
            has_faces=excluded.has_faces,
            is_favorite=excluded.is_favorite,
            is_screenshot=excluded.is_screenshot,
            is_video=excluded.is_video,
            ocr_text=excluded.ocr_text,
            transcript_text=excluded.transcript_text,
            created_at=excluded.created_at,
            modified_at=excluded.modified_at,
            is_hidden=excluded.is_hidden,
            latitude=excluded.latitude,
            longitude=excluded.longitude,
            visual_tags=excluded.visual_tags;
        """

        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }

        bindText(stmt, 1, item.id)
        bindText(stmt, 2, item.sourceType.rawValue)
        bindOptionalText(stmt, 3, item.phAssetLocalIdentifier)
        bindOptionalText(stmt, 4, item.filePath)
        bindText(stmt, 5, item.filename)
        sqlite3_bind_int64(stmt, 6, item.fileSize)
        bindOptionalText(stmt, 7, item.sha256)
        sqlite3_bind_int(stmt, 8, item.isICloudOnly ? 1 : 0)
        sqlite3_bind_int(stmt, 9, item.hasFaces ? 1 : 0)
        sqlite3_bind_int(stmt, 10, item.isFavorite ? 1 : 0)
        sqlite3_bind_int(stmt, 11, item.isScreenshot ? 1 : 0)
        sqlite3_bind_int(stmt, 12, item.isVideo ? 1 : 0)
        bindText(stmt, 13, item.ocrText)
        bindText(stmt, 14, item.transcriptText)
        sqlite3_bind_double(stmt, 15, item.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 16, item.modifiedAt.timeIntervalSince1970)
        sqlite3_bind_int(stmt, 17, item.isHidden ? 1 : 0)
        bindOptionalDouble(stmt, 18, item.latitude)
        bindOptionalDouble(stmt, 19, item.longitude)
        bindText(stmt, 20, item.visualTags)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.executeFailed(lastErrorMessage())
        }

        try deleteFTS(id: item.id)
        try insertFTS(item)
    }

    public func setHidden(id: String, hidden: Bool) throws {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "UPDATE media_items SET is_hidden = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }
        sqlite3_bind_int(stmt, 1, hidden ? 1 : 0)
        bindText(stmt, 2, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.executeFailed(lastErrorMessage())
        }
    }

    public func updateTranscript(id: String, transcript: String) throws {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "UPDATE media_items SET transcript_text = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }
        bindText(stmt, 1, transcript)
        bindText(stmt, 2, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.executeFailed(lastErrorMessage())
        }
        if let updated = try fetchItem(id: id) {
            try deleteFTS(id: id)
            try insertFTS(updated)
        }
    }

    public func upsertFeaturePrint(id: String, data: Data) throws {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "UPDATE media_items SET feature_print = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }
        _ = data.withUnsafeBytes { rawBuffer in
            sqlite3_bind_blob(stmt, 1, rawBuffer.baseAddress, Int32(data.count), SQLITE_TRANSIENT)
        }
        bindText(stmt, 2, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.executeFailed(lastErrorMessage())
        }
    }

    public func hasFeaturePrint(id: String) throws -> Bool {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT feature_print IS NOT NULL FROM media_items WHERE id = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }
        bindText(stmt, 1, id)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return sqlite3_column_int(stmt, 0) != 0
        }
        return false
    }

    public func fetchFeaturePrints(includeHidden: Bool = false) throws -> [(item: MediaItem, featurePrintData: Data)] {
        let hiddenFilter = includeHidden ? "" : "AND is_hidden = 0"
        let sql = """
        SELECT \(Self.baseSelectColumns), feature_print
        FROM media_items
        WHERE feature_print IS NOT NULL AND is_icloud_only = 0 \(hiddenFilter)
        ORDER BY created_at DESC;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }
        var results: [(MediaItem, Data)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let item = parseRow(stmt), let blob = sqlite3_column_blob(stmt, 20) else { continue }
            let byteCount = Int(sqlite3_column_bytes(stmt, 20))
            guard byteCount > 0 else { continue }
            let data = Data(bytes: blob, count: byteCount)
            results.append((item, data))
        }
        return results
    }

    public func findNearDuplicateGroups(maxDistance: Float = 0.35) throws -> [NearDuplicateGroup] {
        let entries = try fetchFeaturePrints(includeHidden: false)
        return DuplicateFinder.findNearDuplicates(items: entries, maxDistance: maxDistance)
    }

    public func fetchItem(id: String) throws -> MediaItem? {
        let sql = "SELECT \(Self.baseSelectColumns) FROM media_items WHERE id = ? LIMIT 1;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }
        bindText(stmt, 1, id)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return parseRow(stmt)
        }
        return nil
    }

    public func fetchAll(limit: Int = 200, includeHidden: Bool = false) throws -> [MediaItem] {
        let whereClause = includeHidden ? "" : "WHERE is_hidden = 0"
        let sql = "SELECT \(Self.baseSelectColumns) FROM media_items \(whereClause) ORDER BY created_at DESC LIMIT ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var results: [MediaItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = parseRow(stmt) {
                results.append(item)
            }
        }
        return results
    }

    public func fetchGeotaggedItems(limit: Int = 500, includeHidden: Bool = false) throws -> [MediaItem] {
        let hiddenFilter = includeHidden ? "" : "AND is_hidden = 0"
        let sql = """
        SELECT \(Self.baseSelectColumns)
        FROM media_items
        WHERE latitude IS NOT NULL AND longitude IS NOT NULL \(hiddenFilter)
        ORDER BY created_at DESC LIMIT ?;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var results: [MediaItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = parseRow(stmt) {
                results.append(item)
            }
        }
        return results
    }

    public func fetchHiddenItems(limit: Int = 200) throws -> [MediaItem] {
        let sql = "SELECT \(Self.baseSelectColumns) FROM media_items WHERE is_hidden = 1 ORDER BY created_at DESC LIMIT ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var results: [MediaItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = parseRow(stmt) {
                results.append(item)
            }
        }
        return results
    }

    public func listRecentScreenshots(limit: Int = 20, includeHidden: Bool = false) throws -> [MediaItem] {
        let hiddenFilter = includeHidden ? "" : "AND is_hidden = 0"
        let sql = "SELECT \(Self.baseSelectColumns) FROM media_items WHERE is_screenshot = 1 \(hiddenFilter) ORDER BY created_at DESC LIMIT ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var results: [MediaItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = parseRow(stmt) {
                results.append(item)
            }
        }
        return results
    }

    public func searchFTS(query: String, limit: Int = 50, includeHidden: Bool = false) throws -> [(id: String, rank: Double)] {
        let sanitized = sanitizeFTSQuery(query)
        guard !sanitized.isEmpty else { return [] }

        let hiddenJoin = includeHidden
            ? ""
            : "JOIN media_items m ON m.id = media_fts.id AND m.is_hidden = 0"

        let sql = """
        SELECT media_fts.id, bm25(media_fts) AS rank
        FROM media_fts
        \(hiddenJoin)
        WHERE media_fts MATCH ?
        ORDER BY rank ASC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }
        bindText(stmt, 1, sanitized)
        sqlite3_bind_int(stmt, 2, Int32(limit))

        var rows: [(String, Double)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let idPtr = sqlite3_column_text(stmt, 0) {
                let id = String(cString: idPtr)
                let rank = sqlite3_column_double(stmt, 1)
                rows.append((id, rank))
            }
        }
        return rows
    }

    public func findDuplicateGroups() throws -> [DuplicateGroup] {
        let sql = """
        SELECT sha256, file_size, id, COALESCE(file_path, ph_asset_local_identifier, '')
        FROM media_items
        WHERE sha256 IS NOT NULL AND sha256 != '' AND is_icloud_only = 0 AND is_hidden = 0
        AND sha256 IN (
            SELECT sha256 FROM media_items
            WHERE sha256 IS NOT NULL AND sha256 != '' AND is_icloud_only = 0 AND is_hidden = 0
            GROUP BY sha256 HAVING COUNT(*) > 1
        )
        ORDER BY file_size DESC, sha256 ASC;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }

        var grouped: [String: (Int64, [String], [String])] = [:]
        var order: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let hashPtr = sqlite3_column_text(stmt, 0),
                  let idPtr = sqlite3_column_text(stmt, 2),
                  let pathPtr = sqlite3_column_text(stmt, 3) else { continue }
            let hash = String(cString: hashPtr)
            let size = sqlite3_column_int64(stmt, 1)
            let id = String(cString: idPtr)
            let path = String(cString: pathPtr)
            if grouped[hash] == nil {
                order.append(hash)
                grouped[hash] = (size, [id], [path])
            } else {
                grouped[hash]?.1.append(id)
                grouped[hash]?.2.append(path)
            }
        }

        return order.compactMap { hash in
            guard let entry = grouped[hash] else { return nil }
            return DuplicateGroup(sha256: hash, fileSize: entry.0, itemIDs: entry.1, filePaths: entry.2)
        }
    }

    private func deleteFTS(id: String) throws {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "DELETE FROM media_fts WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.executeFailed(lastErrorMessage())
        }
    }

    private func insertFTS(_ item: MediaItem) throws {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(
            db,
            "INSERT INTO media_fts (id, filename, ocr_text, transcript_text, visual_tags) VALUES (?, ?, ?, ?, ?);",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(lastErrorMessage())
        }
        bindText(stmt, 1, item.id)
        bindText(stmt, 2, item.filename)
        bindText(stmt, 3, item.ocrText)
        bindText(stmt, 4, item.transcriptText)
        bindText(stmt, 5, item.visualTags)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.executeFailed(lastErrorMessage())
        }
    }

    private func parseRow(_ stmt: OpaquePointer?) -> MediaItem? {
        guard let stmt,
              let idPtr = sqlite3_column_text(stmt, 0),
              let sourcePtr = sqlite3_column_text(stmt, 1),
              let filenamePtr = sqlite3_column_text(stmt, 4) else {
            return nil
        }

        let sourceType = MediaSourceType(rawValue: String(cString: sourcePtr)) ?? .filesystem
        let phID = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
        let filePath = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
        let sha256 = sqlite3_column_text(stmt, 6).map { String(cString: $0) }
        let ocr = sqlite3_column_text(stmt, 12).map { String(cString: $0) } ?? ""
        let transcript = sqlite3_column_text(stmt, 13).map { String(cString: $0) } ?? ""
        let lat: Double? = sqlite3_column_type(stmt, 17) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 17)
        let lon: Double? = sqlite3_column_type(stmt, 18) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 18)
        let visualTags = sqlite3_column_text(stmt, 19).map { String(cString: $0) } ?? ""

        return MediaItem(
            id: String(cString: idPtr),
            sourceType: sourceType,
            phAssetLocalIdentifier: phID,
            filePath: filePath,
            filename: String(cString: filenamePtr),
            fileSize: sqlite3_column_int64(stmt, 5),
            sha256: sha256,
            isICloudOnly: sqlite3_column_int(stmt, 7) != 0,
            hasFaces: sqlite3_column_int(stmt, 8) != 0,
            isFavorite: sqlite3_column_int(stmt, 9) != 0,
            isScreenshot: sqlite3_column_int(stmt, 10) != 0,
            isVideo: sqlite3_column_int(stmt, 11) != 0,
            isHidden: sqlite3_column_int(stmt, 16) != 0,
            ocrText: ocr,
            transcriptText: transcript,
            visualTags: visualTags,
            latitude: lat,
            longitude: lon,
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 14)),
            modifiedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 15))
        )
    }

    private func sanitizeFTSQuery(_ raw: String) -> String {
        let tokens = raw
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        return tokens.map { "\($0)*" }.joined(separator: " ")
    }

    private func execute(_ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? lastErrorMessage()
            sqlite3_free(errMsg)
            throw DatabaseError.executeFailed(msg)
        }
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalDouble(_ stmt: OpaquePointer?, _ index: Int32, _ value: Double?) {
        if let value {
            sqlite3_bind_double(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func lastErrorMessage() -> String {
        db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
    }
}
