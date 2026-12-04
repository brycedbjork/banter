import Foundation

/// A person from AddressBook, read straight from its Core Data store (see Q9 on the canvas): the
/// supported Contacts API needs a grant an SSH session can't hold.
public struct Contact: Equatable {
    public var id: String            // ZUNIQUEID, e.g. "4F…:ABPerson"
    public var name: String
    public var handles: [String]     // phone numbers and emails as stored
    public var photoHash: String?
    var source: String               // the folder holding its database, for external images
    var pk: Int64
    var dbPath: String
}

public final class ContactBook {
    private let lock = NSLock()
    private var _contacts: [Contact] = []
    public var contacts: [Contact] { lock.lock(); defer { lock.unlock() }; return _contacts }
    private var byID: [String: Int] = [:]
    private var byEmail: [String: Int] = [:]
    private var byDigits: [String: Int] = [:]
    private var byLast10: [String: Int] = [:]
    public let root: String
    public private(set) var fingerprint: String = ""
    public private(set) var loadError: String?

    public init(root: String) {
        self.root = root
        reload()
    }

    /// Every AddressBook-v22.abcddb: the root one and one per account under Sources/.
    public var databasePaths: [String] {
        var out: [String] = []
        let fm = FileManager.default
        let top = root + "/AddressBook-v22.abcddb"
        if fm.fileExists(atPath: top) { out.append(top) }
        if let sources = try? fm.contentsOfDirectory(atPath: root + "/Sources") {
            for s in sources.sorted() {
                let p = root + "/Sources/" + s + "/AddressBook-v22.abcddb"
                if fm.fileExists(atPath: p) { out.append(p) }
            }
        }
        return out
    }

    /// Size and modification time of each database and its WAL: cheap to poll.
    public func currentFingerprint() -> String {
        var parts: [String] = []
        let fm = FileManager.default
        for p in databasePaths {
            for f in [p, p + "-wal"] {
                if let a = try? fm.attributesOfItem(atPath: f) {
                    let size = (a[.size] as? NSNumber)?.int64Value ?? 0
                    let mtime = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                    parts.append("\(f):\(size):\(mtime)")
                }
            }
        }
        return SHA256.hex(parts.joined(separator: "|"))
    }

    public func reload() {
        var list: [Contact] = []
        loadError = nil
        for path in databasePaths {
            do {
                let db = try SQLiteDB(readOnlyPath: path)
                let source = (path as NSString).deletingLastPathComponent
                let cols = db.tableColumns("ZABCDRECORD")
                func col(_ c: String) -> String { cols.contains(c) ? c : "NULL AS \(c)" }
                let records = try db.query("""
                    SELECT Z_PK, ZUNIQUEID, \(col("ZFIRSTNAME")), \(col("ZLASTNAME")), \(col("ZORGANIZATION")),
                           \(col("ZNICKNAME")), \(col("ZIMAGEHASH")), substr(\(cols.contains("ZTHUMBNAILIMAGEDATA") ? "ZTHUMBNAILIMAGEDATA" : "NULL"), 1, 64) AS THUMBHEAD,
                           length(\(cols.contains("ZTHUMBNAILIMAGEDATA") ? "ZTHUMBNAILIMAGEDATA" : "NULL")) AS THUMBLEN,
                           length(\(cols.contains("ZIMAGEDATA") ? "ZIMAGEDATA" : "NULL")) AS IMAGELEN
                    FROM ZABCDRECORD WHERE ZUNIQUEID LIKE '%:ABPerson'
                    """)
                var handles: [Int64: [String]] = [:]
                for r in (try? db.query("SELECT ZOWNER, ZFULLNUMBER FROM ZABCDPHONENUMBER WHERE ZFULLNUMBER IS NOT NULL ORDER BY ZORDERINGINDEX")) ?? [] {
                    if let o = r.int("ZOWNER"), let v = r.string("ZFULLNUMBER") { handles[o, default: []].append(v) }
                }
                for r in (try? db.query("SELECT ZOWNER, ZADDRESS FROM ZABCDEMAILADDRESS WHERE ZADDRESS IS NOT NULL ORDER BY ZORDERINGINDEX")) ?? [] {
                    if let o = r.int("ZOWNER"), let v = r.string("ZADDRESS") { handles[o, default: []].append(v) }
                }
                for r in records {
                    guard let pk = r.int("Z_PK"), let uid = r.string("ZUNIQUEID") else { continue }
                    let first = r.string("ZFIRSTNAME") ?? ""
                    let last = r.string("ZLASTNAME") ?? ""
                    var name = [first, last].filter { !$0.isEmpty }.joined(separator: " ")
                    if name.isEmpty { name = r.string("ZORGANIZATION") ?? "" }
                    if name.isEmpty { name = r.string("ZNICKNAME") ?? "" }
                    var hash: String?
                    if let h = r.data("ZIMAGEHASH"), !h.isEmpty {
                        hash = h.hexString
                    } else if (r.int("THUMBLEN") ?? 0) > 0 || (r.int("IMAGELEN") ?? 0) > 0 {
                        let head = r.data("THUMBHEAD") ?? Data()
                        hash = String(SHA256.hex(head + Data("\(r.int("THUMBLEN") ?? 0):\(r.int("IMAGELEN") ?? 0)".utf8)).prefix(32))
                    }
                    list.append(Contact(id: uid, name: name, handles: handles[pk] ?? [], photoHash: hash.map(photoHashVersion), source: source, pk: pk, dbPath: path))
                }
            } catch {
                loadError = "\(error)"
            }
        }
        var byID: [String: Int] = [:], byEmail: [String: Int] = [:], byDigits: [String: Int] = [:], byLast10: [String: Int] = [:]
        for (i, c) in list.enumerated() {
            byID[c.id] = i
            for h in c.handles {
                if h.contains("@") {
                    byEmail[h.lowercased().trimmingCharacters(in: .whitespaces)] = i
                } else {
                    let d = Self.digits(h)
                    guard !d.isEmpty else { continue }
                    byDigits[d] = byDigits[d] ?? i
                    if d.count >= 10 { byLast10[String(d.suffix(10))] = byLast10[String(d.suffix(10))] ?? i }
                }
            }
        }
        let fp = currentFingerprint()
        lock.lock()
        _contacts = list
        self.byID = byID; self.byEmail = byEmail; self.byDigits = byDigits; self.byLast10 = byLast10
        fingerprint = fp
        lock.unlock()
    }

    static func digits(_ s: String) -> String { String(s.unicodeScalars.filter { $0.value >= 48 && $0.value <= 57 }.map(Character.init)) }

    public func contact(id: String) -> Contact? {
        lock.lock(); defer { lock.unlock() }
        return byID[id].map { _contacts[$0] }
    }

    public func contact(forHandle handle: String) -> Contact? {
        lock.lock(); defer { lock.unlock() }
        if handle.contains("@") {
            return byEmail[handle.lowercased()].map { _contacts[$0] }
        }
        let d = Self.digits(handle)
        guard !d.isEmpty else { return nil }
        if let i = byDigits[d] { return _contacts[i] }
        if d.count >= 10, let i = byLast10[String(d.suffix(10))] { return _contacts[i] }
        return nil
    }

    /// Case- and accent-insensitive match on name or any handle.
    public func search(_ query: String, limit: Int = 20) -> [Contact] {
        let q = fold(query)
        let qd = Self.digits(query)
        var out: [Contact] = []
        for c in contacts {
            if fold(c.name).contains(q) || c.handles.contains(where: { fold($0).contains(q) || (qd.count >= 4 && Self.digits($0).contains(qd)) }) {
                out.append(c)
                if out.count >= limit { break }
            }
        }
        return out
    }

    public enum PhotoSize { case thumb, full }

    /// The photo's bytes. Each image column holds 0x01 + the image inline, or 0x02 + a UUID
    /// naming a file in .AddressBook-v22_SUPPORT/_EXTERNAL_DATA.
    public func photo(id: String, size: PhotoSize) -> Data? {
        guard let c = contact(id: id), let db = try? SQLiteDB(readOnlyPath: c.dbPath) else { return nil }
        let cols = db.tableColumns("ZABCDRECORD")
        let order = size == .thumb ? ["ZTHUMBNAILIMAGEDATA", "ZIMAGEDATA"] : ["ZIMAGEDATA", "ZTHUMBNAILIMAGEDATA"]
        for column in order where cols.contains(column) {
            guard let row = try? db.query("SELECT \(column) AS IMG FROM ZABCDRECORD WHERE Z_PK = ?", [.int(c.pk)]).first,
                  let blob = row.data("IMG"), !blob.isEmpty else { continue }
            if let d = Self.resolveImage(blob, source: c.source) { return d }
        }
        return nil
    }

    /// Every image AddressBook holds for the person, best first: the thumbnail (already cropped
    /// square), then the original with its crop rect. Media.squarePhoto picks among them.
    public func photoSources(id: String) -> [PhotoSource] {
        guard let c = contact(id: id), let db = try? SQLiteDB(readOnlyPath: c.dbPath) else { return [] }
        let cols = db.tableColumns("ZABCDRECORD")
        let crop = cols.contains("ZCROPRECT") ? "ZCROPRECT" : "NULL AS ZCROPRECT"
        var out: [PhotoSource] = []
        for column in ["ZTHUMBNAILIMAGEDATA", "ZIMAGEDATA"] where cols.contains(column) {
            guard let row = try? db.query("SELECT \(column) AS IMG, \(crop) FROM ZABCDRECORD WHERE Z_PK = ?", [.int(c.pk)]).first,
                  let blob = row.data("IMG"), !blob.isEmpty, let d = Self.resolveImage(blob, source: c.source) else { continue }
            out.append(PhotoSource(data: d, crop: column == "ZIMAGEDATA" ? PhotoSource.parseCrop(row.string("ZCROPRECT")) : nil))
        }
        return out
    }

    static func resolveImage(_ blob: Data, source: String) -> Data? {
        let bytes = [UInt8](blob)
        switch bytes.first {
        case 0x01:
            return bytes.count > 1 ? Data(bytes[1...]) : nil
        case 0x02:
            let ref = String(decoding: bytes[1...].prefix(while: { $0 != 0 }), as: UTF8.self)
            guard !ref.isEmpty, !ref.contains("/"), !ref.contains("..") else { return nil }
            return FileManager.default.contents(atPath: source + "/.AddressBook-v22_SUPPORT/_EXTERNAL_DATA/" + ref)
        case 0xFF, 0x89:
            return blob // a bare JPEG or PNG
        default:
            return nil
        }
    }
}

/// A photo hash names the picture banterd serves, so it changes when the way banterd draws photos
/// does: apps then fetch them again instead of keeping the old ones (v2: circles squared).
func photoHashVersion(_ h: String) -> String { String(SHA256.hex("photo-v2|" + h).prefix(32)) }

func fold(_ s: String) -> String {
    s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
}

/// "+14155550142" → "+1 (415) 555-0142"; anything else unchanged.
public func formatHandle(_ h: String) -> String {
    if h.contains("@") { return h }
    let d = ContactBook.digits(h)
    if h.hasPrefix("+1"), d.count == 11 {
        let a = Array(d)
        return "+1 (\(String(a[1...3]))) \(String(a[4...6]))-\(String(a[7...10]))"
    }
    return h
}

/// Sniffs an image's type from its first bytes.
public func imageMime(_ d: Data) -> String {
    let b = [UInt8](d.prefix(12))
    if b.starts(with: [0xFF, 0xD8]) { return "image/jpeg" }
    if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
    if b.starts(with: [0x47, 0x49, 0x46]) { return "image/gif" }
    if b.count >= 12, String(decoding: b[4..<8], as: UTF8.self) == "ftyp" {
        let brand = String(decoding: b[8..<12], as: UTF8.self)
        if ["heic", "heix", "mif1", "msf1", "heim", "heis"].contains(brand) { return "image/heic" }
    }
    return "application/octet-stream"
}
