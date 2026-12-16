// Local files the app keeps between runs, all under ~/Library/Application Support/PhotoCleaner:
//   cache.sqlite  analysis results, so a photo is only analysed again when it changes
//   deleted.json  a record of every deletion (count, size, tags) and small thumbnails in deleted-thumbs/
// Nothing here leaves the Mac.
import AppKit
import Foundation
import SQLite3
import Vision

enum AppFiles {
    static let dir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("PhotoCleaner", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    static let thumbs: URL = {
        let d = dir.appendingPathComponent("deleted-thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
}

// MARK: - Analysis cache (SQLite, ships with macOS)

final class AnalysisCache {
    /// Bump when the analysis itself changes, so old results are redone.
    static let version: Int32 = 1

    struct Row {
        var id: String
        var mod: Double          // PHAsset.modificationDate
        var part: VisionPart
        var print: VNFeaturePrintObservation?
    }

    struct Entry {
        var mod: Double
        var part: Data
        var print: Data?
    }

    private var db: OpaquePointer?
    private let q = DispatchQueue(label: "photocleaner.cache")
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init() {
        let path = AppFiles.dir.appendingPathComponent("cache.sqlite").path
        if sqlite3_open(path, &db) != SQLITE_OK { db = nil; return }
        exec("PRAGMA journal_mode=WAL")
        exec("PRAGMA synchronous=NORMAL")
        exec("CREATE TABLE IF NOT EXISTS photo (id TEXT PRIMARY KEY, mod REAL, ver INTEGER, part BLOB, print BLOB)")
    }

    deinit { if let db { sqlite3_close(db) } }

    private func exec(_ sql: String) { if let db { sqlite3_exec(db, sql, nil, nil, nil) } }

    /// Every cached photo of the current version. Decoding happens later, per photo, on the scan threads.
    func loadAll() -> [String: Entry] {
        q.sync {
            var out = [String: Entry]()
            guard let db else { return out }
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT id, mod, part, print FROM photo WHERE ver = ?", -1, &st, nil) == SQLITE_OK else { return out }
            defer { sqlite3_finalize(st) }
            sqlite3_bind_int(st, 1, AnalysisCache.version)
            while sqlite3_step(st) == SQLITE_ROW {
                guard let c = sqlite3_column_text(st, 0) else { continue }
                let id = String(cString: c)
                let mod = sqlite3_column_double(st, 1)
                let part = AnalysisCache.blob(st, 2) ?? Data()
                out[id] = Entry(mod: mod, part: part, print: AnalysisCache.blob(st, 3))
            }
            return out
        }
    }

    private static func blob(_ st: OpaquePointer?, _ i: Int32) -> Data? {
        let n = Int(sqlite3_column_bytes(st, i))
        guard n > 0, let p = sqlite3_column_blob(st, i) else { return nil }
        return Data(bytes: p, count: n)
    }

    /// Saves one chunk of results in a single transaction.
    func save(_ rows: [Row]) {
        guard !rows.isEmpty else { return }
        let enc = JSONEncoder()
        let encoded: [(String, Double, Data, Data?)] = rows.compactMap { r in
            guard let part = try? enc.encode(r.part) else { return nil }
            let pr = r.print.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
            return (r.id, r.mod, part, pr)
        }
        q.sync {
            guard let db else { return }
            exec("BEGIN")
            var st: OpaquePointer?
            if sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO photo (id, mod, ver, part, print) VALUES (?, ?, ?, ?, ?)", -1, &st, nil) == SQLITE_OK {
                for (id, mod, part, pr) in encoded {
                    sqlite3_reset(st)
                    sqlite3_bind_text(st, 1, id, -1, AnalysisCache.transient)
                    sqlite3_bind_double(st, 2, mod)
                    sqlite3_bind_int(st, 3, AnalysisCache.version)
                    _ = part.withUnsafeBytes { sqlite3_bind_blob(st, 4, $0.baseAddress, Int32(part.count), AnalysisCache.transient) }
                    if let pr {
                        _ = pr.withUnsafeBytes { sqlite3_bind_blob(st, 5, $0.baseAddress, Int32(pr.count), AnalysisCache.transient) }
                    } else {
                        sqlite3_bind_null(st, 5)
                    }
                    sqlite3_step(st)
                }
                sqlite3_finalize(st)
            }
            exec("COMMIT")
        }
    }

    func remove(_ ids: [String]) {
        q.sync {
            guard let db else { return }
            exec("BEGIN")
            var st: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM photo WHERE id = ?", -1, &st, nil) == SQLITE_OK {
                for id in ids {
                    sqlite3_reset(st)
                    sqlite3_bind_text(st, 1, id, -1, AnalysisCache.transient)
                    sqlite3_step(st)
                }
                sqlite3_finalize(st)
            }
            exec("COMMIT")
        }
    }

    static func decode(_ e: Entry) -> (VisionPart, VNFeaturePrintObservation?)? {
        guard let part = try? JSONDecoder().decode(VisionPart.self, from: e.part) else { return nil }
        let pr = e.print.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: $0) }
        return (part, pr)
    }
}

// MARK: - Deletion record

struct DeletedItem: Codable, Identifiable {
    var id: String               // PHAsset.localIdentifier of the deleted photo
    var takenAt: Date?
    var bytes: Int64
    var tags: [String]
    var thumb: String?           // file name in deleted-thumbs/, nil once pruned
}

struct DeletionBatch: Codable, Identifiable {
    var id: UUID
    var at: Date
    var items: [DeletedItem]
    var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
}

final class DeletionLog: ObservableObject {
    @Published private(set) var batches: [DeletionBatch] = []
    /// Keep thumbnails for the most recent photos only; counts and sizes are kept forever.
    static let maxThumbs = 3000
    private let file = AppFiles.dir.appendingPathComponent("deleted.json")

    init() {
        if let d = try? Data(contentsOf: file),
           let b = try? JSONDecoder.iso.decode([DeletionBatch].self, from: d) {
            batches = b.sorted { $0.at > $1.at }
        }
    }

    var totalCount: Int { batches.reduce(0) { $0 + $1.items.count } }
    var totalBytes: Int64 { batches.reduce(0) { $0 + $1.bytes } }
    var firstDate: Date? { batches.last?.at }

    /// Records one finished deletion. thumbs: photo id -> small JPEG made before the photo was deleted.
    func record(_ items: [DeletedItem], thumbs: [String: Data]) {
        guard !items.isEmpty else { return }
        var list = items
        for i in list.indices {
            guard let jpg = thumbs[list[i].id] else { continue }
            let name = UUID().uuidString + ".jpg"
            if (try? jpg.write(to: AppFiles.thumbs.appendingPathComponent(name))) != nil { list[i].thumb = name }
        }
        batches.insert(DeletionBatch(id: UUID(), at: Date(), items: list), at: 0)
        pruneThumbs()
        save()
    }

    /// Clears the record and its thumbnails. Your photos are not touched.
    func clear() {
        for b in batches { for it in b.items { if let t = it.thumb { try? FileManager.default.removeItem(at: AppFiles.thumbs.appendingPathComponent(t)) } } }
        batches = []
        save()
    }

    private func pruneThumbs() {
        var kept = 0
        for bi in batches.indices {
            for ii in batches[bi].items.indices {
                guard let t = batches[bi].items[ii].thumb else { continue }
                kept += 1
                if kept > DeletionLog.maxThumbs {
                    try? FileManager.default.removeItem(at: AppFiles.thumbs.appendingPathComponent(t))
                    batches[bi].items[ii].thumb = nil
                }
            }
        }
    }

    private func save() {
        if let d = try? JSONEncoder.iso.encode(batches) { try? d.write(to: file, options: .atomic) }
    }
}

extension JSONEncoder {
    static var iso: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }
}

extension JSONDecoder {
    static var iso: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}

/// A small JPEG for the deletion record.
enum ThumbJPEG {
    static func make(_ cg: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }
}
