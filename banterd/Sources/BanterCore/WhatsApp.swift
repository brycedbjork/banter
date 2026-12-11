import Foundation

/// WhatsApp for Mac's own store, read strictly read-only: ChatStorage.sqlite (chats, messages,
/// group members, media, reactions and quotes), ContactsV2.sqlite (WhatsApp's names and the phone
/// numbers behind @lid ids) and the profile pictures WhatsApp keeps. Nothing here ever writes to
/// WhatsApp's files: the databases are opened SQLITE_OPEN_READONLY (a read-only connection can't
/// checkpoint the WAL), and when that open fails, as an immutable snapshot.
///
/// Identifiers are namespaced so they never collide with Messages': chats are `whatsapp:<jid>`,
/// messages `whatsapp:<stanza id>`, attachments `whatsapp:att:<stanza id>`, people without a
/// Contacts card `whatsapp:<jid>`. A message's `rowid` is 1 000 000 000 + its ZSORT, WhatsApp's own
/// order within the chat (history it backfills gets negative sorts; Z_PK isn't in date order).
public enum WhatsAppID {
    public static let prefix = "whatsapp:"
    public static let attachmentPrefix = "whatsapp:att:"
    public static let rowidBase: Int64 = 1_000_000_000

    public static func isWhatsApp(_ id: String) -> Bool { id.hasPrefix(prefix) }
    public static func chat(_ jid: String) -> String { prefix + jid }
    public static func message(_ stanza: String) -> String { prefix + stanza }
    public static func attachment(_ stanza: String) -> String { attachmentPrefix + stanza }

    /// The jid of a chat id, or nil when it isn't one.
    public static func jid(chat id: String) -> String? {
        guard id.hasPrefix(prefix), !id.hasPrefix(attachmentPrefix) else { return nil }
        let j = String(id.dropFirst(prefix.count))
        return j.contains("@") ? j : nil
    }

    public static func stanza(message id: String) -> String? {
        guard id.hasPrefix(prefix), !id.hasPrefix(attachmentPrefix) else { return nil }
        let s = String(id.dropFirst(prefix.count))
        return s.contains("@") || s.isEmpty ? nil : s
    }

    public static func stanza(attachment id: String) -> String? {
        guard id.hasPrefix(attachmentPrefix) else { return nil }
        let s = String(id.dropFirst(attachmentPrefix.count))
        return s.isEmpty ? nil : s
    }
}

/// The few protobuf messages banterd reads out of WhatsApp's blobs, by field number.
enum Proto {
    enum Value {
        case varint(UInt64)
        case bytes(Data)
        case fixed
    }

    /// Top-level fields, or nil when the bytes aren't a protobuf message.
    static func fields(_ d: Data) -> [(Int, Value)]? {
        let b = [UInt8](d)
        var i = 0
        var out: [(Int, Value)] = []
        func varint() -> UInt64? {
            var r: UInt64 = 0
            var shift: UInt64 = 0
            while i < b.count {
                let c = b[i]; i += 1
                if shift < 64 { r |= UInt64(c & 0x7F) << shift }
                if c < 0x80 { return r }
                shift += 7
            }
            return nil
        }
        while i < b.count {
            guard let key = varint() else { return nil }
            let field = Int(key >> 3)
            guard field > 0 else { return nil }
            switch key & 7 {
            case 0:
                guard let v = varint() else { return nil }
                out.append((field, .varint(v)))
            case 1:
                guard i + 8 <= b.count else { return nil }
                i += 8; out.append((field, .fixed))
            case 5:
                guard i + 4 <= b.count else { return nil }
                i += 4; out.append((field, .fixed))
            case 2:
                guard let n = varint(), n <= UInt64(b.count - i) else { return nil }
                out.append((field, .bytes(Data(b[i..<(i + Int(n))]))))
                i += Int(n)
            default:
                return nil
            }
        }
        return out
    }

    static func string(_ v: Value?) -> String? {
        if case .bytes(let d)? = v { return String(data: d, encoding: .utf8) }
        return nil
    }

    static func data(_ v: Value?) -> Data? {
        if case .bytes(let d)? = v { return d }
        return nil
    }

    static func int(_ v: Value?) -> UInt64? {
        if case .varint(let x)? = v { return x }
        return nil
    }

    static func first(_ fs: [(Int, Value)], _ n: Int) -> Value? { fs.first { $0.0 == n }?.1 }
    static func all(_ fs: [(Int, Value)], _ n: Int) -> [Value] { fs.filter { $0.0 == n }.map { $0.1 } }
}

public final class WhatsAppStore {
    public let root: String
    let db: SQLiteDB
    let contacts: ContactBook
    let variants: VariantCache
    public let dbID: String
    /// Our own jids: the phone one and the @lid one.
    public private(set) var ownJIDs: Set<String> = []
    public private(set) var ownPhone: String?
    var messageColumns: Set<String> = []
    var mediaColumns: Set<String> = []
    var sessionColumns: Set<String> = []
    /// From ContactsV2: a jid (@lid or phone) → WhatsApp's name for them and their phone number.
    var people: [String: (name: String?, phone: String?)] = [:]
    var pushNames: [String: String] = [:]
    var memberNames: [String: String] = [:]
    var pictures: [String: String] = [:]   // jid → picture file
    var namesVersion: Int64 = -1
    var contactsDB: SQLiteDB?
    /// LID.sqlite: WhatsApp's accounts, an @lid id → its phone number.
    var lidDB: SQLiteDB?
    var lidPhones: [String: String] = [:]

    /// Message types banter shows. Others (call and security notices, poll updates, …) are
    /// WhatsApp's bookkeeping.
    static let visibleTypes: [Int64] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 11, 14, 15, 23, 41, 43, 46]
    static var visibleSQL: String { "m.ZMESSAGETYPE IN (\(visibleTypes.map(String.init).joined(separator: ",")))" }

    public static func defaultRoot(home: String) -> String {
        home + "/Library/Group Containers/group.net.whatsapp.WhatsApp.shared"
    }

    /// Opens WhatsApp's store at `root`, or nil when there is none (WhatsApp isn't installed or
    /// never signed in).
    public init?(root: String, contacts: ContactBook, caches: String) throws {
        let path = root + "/ChatStorage.sqlite"
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        self.root = root
        self.contacts = contacts
        variants = VariantCache(dir: caches + "/whatsapp-variants")
        func open(_ make: () throws -> SQLiteDB) throws -> SQLiteDB {
            let d = try make()
            _ = try d.scalarInt("SELECT count(*) FROM ZWAMESSAGE")
            return d
        }
        do {
            db = try open { try SQLiteDB(readOnlyPath: path) }
        } catch {
            // A read-only open of a WAL database needs its -shm; without one (WhatsApp quit and
            // cleaned up), read the main file as an immutable snapshot.
            do {
                db = try open { try SQLiteDB(immutablePath: path) }
            } catch {
                throw BanterError("no_db_access", "can't read WhatsApp's store: \(error)")
            }
        }
        messageColumns = db.tableColumns("ZWAMESSAGE")
        mediaColumns = db.tableColumns("ZWAMEDIAITEM")
        sessionColumns = db.tableColumns("ZWACHATSESSION")
        let uuid = (try? db.query("SELECT Z_UUID FROM Z_METADATA LIMIT 1").first?.string("Z_UUID")) ?? nil
        dbID = String(SHA256.hex("banter-wa|\(uuid ?? root)").prefix(16))
        if FileManager.default.fileExists(atPath: root + "/ContactsV2.sqlite") {
            contactsDB = Self.openSide(root + "/ContactsV2.sqlite", probe: "SELECT count(*) FROM ZWAADDRESSBOOKCONTACT")
        }
        if FileManager.default.fileExists(atPath: root + "/LID.sqlite") {
            lidDB = Self.openSide(root + "/LID.sqlite", probe: "SELECT count(*) FROM ZWAZACCOUNT")
        }
        loadOwn()
        reloadNames(force: true)
    }

    /// One of WhatsApp's other stores, read-only like the main one.
    static func openSide(_ path: String, probe: String) -> SQLiteDB? {
        if let d = try? SQLiteDB(readOnlyPath: path), (try? d.scalarInt(probe)) != nil { return d }
        if let d = try? SQLiteDB(immutablePath: path), (try? d.scalarInt(probe)) != nil { return d }
        return nil
    }

    func mcol(_ c: String) -> String { messageColumns.contains(c) ? "m.\(c)" : "NULL" }
    func icol(_ c: String) -> String { mediaColumns.contains(c) ? "i.\(c)" : "NULL" }
    func scol(_ c: String) -> String { sessionColumns.contains(c) ? "s.\(c)" : "NULL" }

    func loadOwn() {
        let plist = root + "/Library/Preferences/group.net.whatsapp.WhatsApp.shared.plist"
        guard let data = FileManager.default.contents(atPath: plist),
              let p = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else { return }
        var own = Set<String>()
        for k in ["OwnJabberID", "LastOwnJabberID", "lid"] {
            if let v = p[k] as? String, v.contains("@") { own.insert(v) }
        }
        ownJIDs = own
        if let j = (p["OwnJabberID"] as? String) ?? (p["LastOwnJabberID"] as? String), j.hasSuffix("@s.whatsapp.net") {
            ownPhone = "+" + ContactBook.digits(String(j.split(separator: "@")[0]))
        }
    }

    /// WhatsApp's names (its contacts, push names, group members' names) and profile pictures.
    /// Cheap; reread when ChatStorage or ContactsV2 changes.
    public func reloadNames(force: Bool = false) {
        let v1: Int64 = (try? db.dataVersion()) ?? 0
        let v2: Int64 = contactsDB.flatMap { try? $0.dataVersion() } ?? 0
        let v3: Int64 = lidDB.flatMap { try? $0.dataVersion() } ?? 0
        let v = v1 &* 1_000_003 &+ v2 &* 1009 &+ v3
        if !force && v == namesVersion { return }
        namesVersion = v
        var ppl: [String: (name: String?, phone: String?)] = [:]
        if let c = contactsDB {
            let cols = c.tableColumns("ZWAADDRESSBOOKCONTACT")
            func col(_ n: String) -> String { cols.contains(n) ? n : "NULL AS \(n)" }
            for r in (try? c.query("SELECT \(col("ZLID")), \(col("ZWHATSAPPID")), \(col("ZPHONENUMBER")), \(col("ZFULLNAME")), \(col("ZBUSINESSNAME")) FROM ZWAADDRESSBOOKCONTACT")) ?? [] {
                let phone = r.string("ZPHONENUMBER").flatMap { $0.isEmpty ? nil : "+" + ContactBook.digits($0) }
                let name = r.string("ZFULLNAME").flatMap { $0.isEmpty ? nil : $0 } ?? r.string("ZBUSINESSNAME").flatMap { $0.isEmpty ? nil : $0 }
                for j in [r.string("ZLID"), r.string("ZWHATSAPPID")].compactMap({ $0 }) where j.contains("@") {
                    ppl[j] = (name, phone ?? Self.phone(ofJID: j))
                }
            }
        }
        people = ppl
        var lids: [String: String] = [:]
        if let l = lidDB {
            for r in (try? l.query("SELECT ZIDENTIFIER, ZPHONENUMBER FROM ZWAZACCOUNT WHERE ZIDENTIFIER IS NOT NULL AND ZPHONENUMBER IS NOT NULL")) ?? [] {
                guard let id = r.string("ZIDENTIFIER"), let p = r.string("ZPHONENUMBER") else { continue }
                let d = ContactBook.digits(p)
                if !d.isEmpty { lids[id.contains("@") ? id : id + "@lid"] = "+" + d }
            }
        }
        lidPhones = lids
        var push: [String: String] = [:]
        for r in (try? db.query("SELECT ZJID, ZPUSHNAME FROM ZWAPROFILEPUSHNAME")) ?? [] {
            if let j = r.string("ZJID"), let n = r.string("ZPUSHNAME"), !n.isEmpty { push[j] = n }
        }
        pushNames = push
        var members: [String: String] = [:]
        for r in (try? db.query("SELECT ZMEMBERJID, ZCONTACTNAME, ZFIRSTNAME FROM ZWAGROUPMEMBER")) ?? [] {
            guard let j = r.string("ZMEMBERJID") else { continue }
            if let n = r.string("ZCONTACTNAME"), !n.isEmpty { members[j] = n }
            else if let n = r.string("ZFIRSTNAME"), !n.isEmpty, members[j] == nil { members[j] = n }
        }
        memberNames = members
        var pics: [String: String] = [:]
        for r in (try? db.query("SELECT ZJID, ZPATH FROM ZWAPROFILEPICTUREITEM WHERE ZPATH IS NOT NULL")) ?? [] {
            guard let j = r.string("ZJID"), let p = r.string("ZPATH"), p.hasPrefix("Media/") else { continue }
            for ext in [".thumb", ".jpg", ""] {
                let file = root + "/" + p + ext
                var dir: ObjCBool = false
                if FileManager.default.fileExists(atPath: file, isDirectory: &dir), !dir.boolValue { pics[j] = file; break }
            }
        }
        pictures = pics
    }

    static func phone(ofJID jid: String) -> String? {
        guard jid.hasSuffix("@s.whatsapp.net") else { return nil }
        let d = ContactBook.digits(String(jid.split(separator: "@")[0]))
        return d.isEmpty ? nil : "+" + d
    }

    /// The phone number behind a jid, when WhatsApp knows it.
    public func phone(of jid: String) -> String? {
        if ownJIDs.contains(jid) { return ownPhone }
        return Self.phone(ofJID: jid) ?? people[jid]?.phone ?? lidPhones[jid]
    }

    // MARK: people

    func pictureHash(_ jid: String) -> String? {
        guard let f = pictures[jid] else { return nil }
        let a = try? FileManager.default.attributesOfItem(atPath: f)
        let size = (a?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return photoHashVersion(String(SHA256.hex("wa|\(f)|\(size)|\(mtime)").prefix(32)))
    }

    /// A WhatsApp user as the protocol's person: their Contacts card when their number is in
    /// Contacts, else WhatsApp's own name for them.
    public func person(_ jid: String) -> JSON {
        let phone = phone(of: jid)
        let card = phone.flatMap { contacts.contact(forHandle: $0) }
        let name = displayName(jid, card: card, phone: phone)
        let photo = card?.photoHash ?? pictureHash(jid) ?? phone.flatMap { p in people.first { $0.value.phone == p && $0.key != jid }.flatMap { pictureHash($0.key) } }
        return .object([
            ("handle", .string(phone ?? jid)),
            ("contact_id", .string(card?.id ?? WhatsAppID.prefix + jid)),
            ("name", .string(name)),
            ("photo_hash", .str(photo)),
        ])
    }

    func displayName(_ jid: String, card: Contact? = nil, phone: String? = nil) -> String {
        if let c = card, !c.name.isEmpty { return c.name }
        if let n = people[jid]?.name { return n }
        if let n = memberNames[jid] { return n }
        if let p = phone { return formatHandle(p) }
        if let n = pushNames[jid] { return "~" + n }
        return "WhatsApp user"
    }

    func name(_ jid: String) -> String {
        let p = phone(of: jid)
        return displayName(jid, card: p.flatMap { contacts.contact(forHandle: $0) }, phone: p)
    }

    // MARK: messages

    var messageSelect: String {
        """
        SELECT m.Z_PK AS pk, m.ZSTANZAID AS stanza, m.ZISFROMME AS from_me, m.ZMESSAGETYPE AS type,
               \(mcol("ZGROUPEVENTTYPE")) AS ge, m.ZMESSAGESTATUS AS status, m.ZMESSAGEDATE AS date, m.ZTEXT AS text,
               m.ZFROMJID AS fromjid, m.ZSORT AS sort, gm.ZMEMBERJID AS member, s.ZCONTACTJID AS chatjid, s.ZSESSIONTYPE AS stype, s.Z_PK AS session,
               i.Z_PK AS media, \(icol("ZMEDIALOCALPATH")) AS mpath, \(icol("ZXMPPTHUMBPATH")) AS tpath, \(icol("ZTHUMBNAILLOCALPATH")) AS tpath2,
               \(icol("ZTITLE")) AS title, \(icol("ZMEDIAURL")) AS murl, \(icol("ZVCARDSTRING")) AS vcard, \(icol("ZVCARDNAME")) AS vname, \(icol("ZFILESIZE")) AS size,
               \(icol("ZMOVIEDURATION")) AS duration, \(icol("ZLATITUDE")) AS lat, \(icol("ZLONGITUDE")) AS lon, \(icol("ZMETADATA")) AS meta,
               inf.ZRECEIPTINFO AS receipt
        FROM ZWAMESSAGE m JOIN ZWACHATSESSION s ON s.Z_PK = m.ZCHATSESSION
        LEFT JOIN ZWAGROUPMEMBER gm ON gm.Z_PK = m.ZGROUPMEMBER
        LEFT JOIN ZWAMEDIAITEM i ON i.Z_PK = m.ZMEDIAITEM
        LEFT JOIN ZWAMESSAGEINFO inf ON inf.Z_PK = m.ZMESSAGEINFO
        """
    }

    public func maxPK() throws -> Int64 { try db.scalarInt("SELECT IFNULL(MAX(Z_PK), 0) FROM ZWAMESSAGE") ?? 0 }

    public func messages(pks: [Int64]) throws -> [JSON] {
        guard !pks.isEmpty else { return [] }
        var rows: [Row] = []
        for chunk in pks.chunked(400) {
            rows += try db.query(messageSelect + " WHERE m.Z_PK IN (\(chunk.map { _ in "?" }.joined(separator: ",")))", chunk.map { .int($0) })
        }
        let order = Dictionary(uniqueKeysWithValues: pks.enumerated().map { ($1, $0) })
        rows.sort { (order[$0.int("pk") ?? 0] ?? 0) < (order[$1.int("pk") ?? 0] ?? 0) }
        return rows.map(build)
    }

    public func message(guid: String) throws -> JSON? {
        guard let s = WhatsAppID.stanza(message: guid) else { return nil }
        return try db.query(messageSelect + " WHERE m.ZSTANZAID = ?", [.text(s)]).first.map(build)
    }

    static func date(_ v: Double?) -> Date? {
        guard let v, v != 0 else { return nil }
        return Date(timeIntervalSince1970: v + AppleTime.referenceOffset)
    }

    static func double(_ r: Row, _ k: String) -> Double? {
        switch r[k] {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    public static let mediaTypes: Set<Int64> = [1, 2, 3, 8, 11, 15, 23, 43]

    func mime(_ r: Row, type: Int64) -> String {
        if let v = r.string("vcard"), v.contains("/"), !v.contains("\n"), v.count < 80 { return v }
        switch type {
        case 1: return "image/jpeg"
        case 2, 11, 23, 43: return "video/mp4"
        case 3: return "audio/ogg"
        case 15: return "image/webp"
        default: return "application/octet-stream"
        }
    }

    /// WhatsApp keeps media paths relative to its group container, under Message/ (newer) or
    /// at its top.
    func resolve(_ rel: String?) -> String? {
        guard let rel, !rel.isEmpty else { return nil }
        if rel.hasPrefix("/") { return rel }
        for base in [root + "/Message/", root + "/"] {
            let p = base + rel
            if FileManager.default.isReadableFile(atPath: p) { return p }
        }
        return nil
    }

    func attachmentName(_ r: Row, type: Int64, mime: String) -> String {
        if type == 8 {
            if let t = r.string("text"), !t.isEmpty { return t }
            if let t = r.string("title"), !t.isEmpty { return t }
        }
        if let p = r.string("mpath"), !p.isEmpty { return (p as NSString).lastPathComponent }
        let ext: String
        switch mime {
        case "image/jpeg": ext = "jpg"
        case "image/webp": ext = "webp"
        case "image/png": ext = "png"
        case "video/mp4": ext = "mp4"
        case "application/pdf": ext = "pdf"
        default: ext = mime.hasPrefix("audio/") ? "opus" : "bin"
        }
        switch type {
        case 1: return "WhatsApp Image.\(ext)"
        case 2, 23, 43: return "WhatsApp Video.\(ext)"
        case 3: return "WhatsApp Audio.\(ext)"
        case 11: return "WhatsApp GIF.\(ext)"
        case 15: return "WhatsApp Sticker.\(ext)"
        default: return "WhatsApp File.\(ext)"
        }
    }

    /// WhatsApp's own small preview of a photo, video, document or link: a JPEG of about 72 px,
    /// a centre crop of the original (a document's: its first page).
    func previewPath(_ r: Row) -> String? { resolve(r.string("tpath2")) ?? resolve(r.string("tpath")) }

    static let visualTypes: Set<Int64> = [1, 2, 11, 15, 23, 43]

    func attachmentJSON(_ r: Row, type: Int64) -> JSON {
        let stanza = r.string("stanza") ?? ""
        let mime = mime(r, type: type)
        let isVisual = Self.visualTypes.contains(type)
        // ZLATITUDE is the height and ZLONGITUDE the width (checked against downloaded originals).
        let w = Self.double(r, "lon").map { Int64($0) } ?? 0
        let h = Self.double(r, "lat").map { Int64($0) } ?? 0
        let dur = Self.double(r, "duration") ?? 0
        let local = resolve(r.string("mpath")) != nil
        return .object([
            ("guid", .string(WhatsAppID.attachment(stanza))),
            ("name", .string(attachmentName(r, type: type, mime: mime))),
            ("mime", .string(mime)),
            ("uti", .null),
            ("size", .int(r.int("size") ?? 0)),
            ("width", isVisual && w > 0 ? .int(w) : .null),
            ("height", isVisual && h > 0 ? .int(h) : .null),
            ("duration", dur > 0 ? .double(dur) : .null),
            ("is_sticker", .bool(type == 15)),
            ("is_voice", .bool(type == 3 && mime.hasPrefix("audio/ogg"))),
            ("available", .bool(local)),
            // attachment.get thumb answers: from the original, or WhatsApp's own preview.
            ("thumb", .bool((isVisual && local) || previewPath(r) != nil)),
        ])
    }

    static func site(_ url: String) -> String? {
        guard let host = URL(string: url)?.host, !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// A link's preview. A link message (type 7) carries what WhatsApp fetched: its title, its
    /// description (field 3 of the media item's metadata, field 1 being the URL) and sometimes a
    /// preview image, served as the message's attachment. A text message with a link that
    /// WhatsApp made no preview for still gets a card, with the link's site and no title.
    func linkPreview(_ r: Row, type: Int64, text: String?) -> JSON {
        var url = text.flatMap(Self.firstURL)
        var summary: String?
        var title: String?
        var image: JSON = .null
        if type == 7 {
            let meta = r.data("meta").flatMap(Proto.fields)
            if url == nil {
                url = r.string("murl").flatMap { $0.hasPrefix("http") ? $0 : nil } ?? meta.flatMap { Proto.string(Proto.first($0, 1)) }
            }
            title = r.string("title")?.trimmingCharacters(in: .whitespacesAndNewlines)
            summary = meta.flatMap { Proto.string(Proto.first($0, 3)) }?.trimmingCharacters(in: .whitespacesAndNewlines)
            if previewPath(r) != nil { image = .string(WhatsAppID.attachment(r.string("stanza") ?? "")) }
        }
        guard let url, url.hasPrefix("http") else { return .null }
        return .object([("url", .string(url)), ("title", .str(title.flatMap { $0.isEmpty ? nil : $0 })), ("site", .str(Self.site(url))),
                        ("summary", .str(summary.flatMap { $0.isEmpty ? nil : $0 })), ("image", image), ("icon", .null)])
    }

    /// Reactions WhatsApp keeps in the message's receipt info (field 7): who, which emoji, when.
    /// Field 7.1 holds reactions as the server relayed them (field 6 set on your own); field 7.2
    /// holds the one sent from this Mac ({1: its stanza id, 2: the emoji, 3: ms}), with no emoji
    /// once taken back. WhatsApp allows one reaction per person, so your newest one wins.
    func reactions(_ receipt: Data?) -> [JSON] {
        guard let receipt, let top = Proto.fields(receipt) else { return [] }
        var out: [(Date?, JSON)] = []
        var mine: [(Date?, String?)] = []
        func item(_ emoji: String, fromMe: Bool, sender: String?, at: Date?) -> JSON {
            .object([("kind", .string("emoji")), ("emoji", .string(emoji)), ("part", .int(0)), ("from_me", .bool(fromMe)),
                     ("sender", fromMe ? .null : person(sender ?? "")), ("at", .str(AppleTime.iso(at)))])
        }
        for container in Proto.all(top, 7) {
            guard let d = Proto.data(container), let list = Proto.fields(d) else { continue }
            for entry in Proto.all(list, 1) {
                guard let id = Proto.data(entry), let f = Proto.fields(id) else { continue }
                let emoji = Proto.string(Proto.first(f, 3)).flatMap { $0.isEmpty ? nil : $0 } // empty: taken back
                let sender = Proto.string(Proto.first(f, 2))
                let fromMe = Proto.int(Proto.first(f, 6)) == 1 || sender == nil || sender.map(ownJIDs.contains) == true
                let at = Proto.int(Proto.first(f, 4)).map { Date(timeIntervalSince1970: Double($0) / 1000) }
                if fromMe { mine.append((at, emoji)); continue }
                if let emoji { out.append((at, item(emoji, fromMe: false, sender: sender, at: at))) }
            }
            for entry in Proto.all(list, 2) {
                guard let id = Proto.data(entry), let f = Proto.fields(id) else { continue }
                let at = Proto.int(Proto.first(f, 3)).map { Date(timeIntervalSince1970: Double($0) / 1000) }
                mine.append((at, Proto.string(Proto.first(f, 2)).flatMap { $0.isEmpty ? nil : $0 }))
            }
        }
        if let newest = mine.max(by: { ($0.0 ?? .distantPast) < ($1.0 ?? .distantPast) }), let emoji = newest.1 {
            out.append((newest.0, item(emoji, fromMe: true, sender: nil, at: newest.0)))
        }
        return out.sorted { ($0.0 ?? .distantPast) < ($1.0 ?? .distantPast) }.map { $0.1 }
    }

    /// The message a reply quotes: its stanza id is field 5 of the media item's metadata.
    func quotedStanza(_ meta: Data?) -> String? {
        guard let meta, let f = Proto.fields(meta), let s = Proto.string(Proto.first(f, 5)), !s.isEmpty else { return nil }
        return s
    }

    static func firstURL(_ text: String) -> String? {
        guard let r = text.range(of: #"https?://[^\s<>"]+"#, options: .regularExpression) else { return nil }
        var url = String(text[r])
        while let last = url.last, ".,;:!?)".contains(last) { url.removeLast() }
        return url
    }

    func groupEvent(_ r: Row) -> JSON {
        let ge = r.int("ge") ?? 0
        let jids = (r.string("text") ?? "").split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init).filter { $0.contains("@") }
        let names = jids.map(name)
        let joined = names.prefix(3).joined(separator: ", ") + (names.count > 3 ? " and \(names.count - 3) others" : "")
        if [2, 7, 50].contains(ge), !names.isEmpty {
            return .object([("type", .string("added")), ("text", .string("\(joined) joined"))])
        }
        return .object([("type", .string("changed")), ("text", .string("The group's details changed"))])
    }

    func build(_ r: Row) -> JSON {
        let type = r.int("type") ?? 0
        let stanza = r.string("stanza") ?? ""
        let fromMe = r.bool("from_me")
        let chatJID = r.string("chatjid") ?? ""
        let isGroup = (r.int("stype") ?? 0) == 1
        var parts: [JSON] = []
        var kind = "message"
        var groupEvent: JSON = .null
        var linkPreview: JSON = .null
        var unsent: [JSON] = []
        let text = r.string("text").flatMap { $0.isEmpty ? nil : $0 }
        func textPart(_ i: Int, _ t: String) -> JSON {
            .object([("index", .int(Int64(i))), ("kind", .string("text")), ("text", .string(t)), ("mentions", .array([])), ("links", .array([]))])
        }
        switch type {
        case 6:
            kind = "group_event"
            groupEvent = self.groupEvent(r)
        case 14:
            kind = "unsent_notice"
            unsent = [.int(0)]
        case 4:
            parts.append(textPart(0, "👤 " + (r.string("vname") ?? r.string("title") ?? "Contact card")))
        case 5:
            parts.append(textPart(0, "📍 " + (r.string("title").flatMap { $0.isEmpty ? nil : $0 } ?? "Location")))
        case 46:
            parts.append(textPart(0, "📊 " + (text ?? "Poll")))
        case let t where Self.mediaTypes.contains(t):
            parts.append(.object([("index", .int(0)), ("kind", .string("attachment")), ("attachment", attachmentJSON(r, type: t))]))
            let caption = t == 8 ? nil : (text ?? ((t == 1 || t == 2 || t == 11) ? r.string("title").flatMap { $0.isEmpty ? nil : $0 } : nil))
            if let c = caption { parts.append(textPart(1, c)) }
        default:
            if let t = text { parts.append(textPart(0, t)) }
            if type == 0 || type == 7 { linkPreview = self.linkPreview(r, type: type, text: text) }
        }
        var sender: JSON = .null
        if !fromMe {
            let jid = isGroup ? (r.string("member") ?? r.string("fromjid").flatMap { $0 == chatJID ? nil : $0 }) : chatJID
            sender = jid.map(person) ?? .object([("handle", .string(chatJID)), ("contact_id", .string(WhatsAppID.prefix + chatJID)),
                                                ("name", .string("Someone")), ("photo_hash", .null)])
        }
        let sent = Self.date(Self.double(r, "date"))
        let status = r.int("status") ?? 0
        // WhatsApp keeps a state, not receipt times: delivered (6) and read or played (8+) carry
        // the send time.
        let delivered = fromMe && status >= 6 ? AppleTime.iso(sent) : nil
        let read = fromMe && status >= 8 ? AppleTime.iso(sent) : nil
        var replyTo: JSON = .null
        if let q = quotedStanza(r.data("meta")) { replyTo = .object([("guid", .string(WhatsAppID.message(q))), ("part", .int(0))]) }
        return .object([
            ("guid", .string(WhatsAppID.message(stanza))),
            ("chat", .string(WhatsAppID.chat(chatJID))),
            ("rowid", .int(WhatsAppID.rowidBase + (r.int("sort") ?? 0))),
            ("from_me", .bool(fromMe)),
            ("sender", sender),
            ("service", .string("WhatsApp")),
            ("sent", .str(AppleTime.iso(sent))),
            ("delivered", .str(delivered)),
            ("read", .str(read)),
            ("parts", .array(parts)),
            ("edits", .array([])),
            ("unsent_parts", .array(unsent)),
            ("reply_to", replyTo),
            ("thread_reply_count", .int(0)),
            ("reactions", .array(reactions(r.data("receipt")))),
            ("kind", .string(kind)),
            ("group_event", groupEvent),
            ("link_preview", linkPreview),
        ])
    }

    // MARK: chats

    struct SessionRow {
        var pk: Int64
        var jid: String
        var isGroup: Bool
        var name: String?
        var unread: Int64
        var last: Date?
        var archived: Bool
    }

    var sessionSelect: String {
        """
        SELECT s.Z_PK AS pk, s.ZCONTACTJID AS jid, s.ZSESSIONTYPE AS stype, s.ZPARTNERNAME AS name, IFNULL(s.ZUNREADCOUNT, 0) AS unread,
               s.ZLASTMESSAGEDATE AS last, IFNULL(\(scol("ZARCHIVED")), 0) AS archived
        FROM ZWACHATSESSION s
        """
    }

    /// One-to-one chats and groups; not the status broadcast, and not chats WhatsApp removed or hid.
    var sessionFilter: String {
        "s.ZSESSIONTYPE IN (0, 1) AND IFNULL(\(scol("ZREMOVED")), 0) = 0 AND IFNULL(\(scol("ZHIDDEN")), 0) = 0 AND s.ZCONTACTJID IS NOT NULL"
    }

    func sessionRow(_ r: Row) -> SessionRow {
        SessionRow(pk: r.int("pk") ?? 0, jid: r.string("jid") ?? "", isGroup: (r.int("stype") ?? 0) == 1,
                   name: r.string("name").flatMap { $0.isEmpty ? nil : $0 }, unread: r.int("unread") ?? 0,
                   last: Self.date(Self.double(r, "last")), archived: r.bool("archived"))
    }

    func session(jid: String) throws -> SessionRow? {
        try db.query(sessionSelect + " WHERE s.ZCONTACTJID = ? AND \(sessionFilter)", [.text(jid)]).first.map(sessionRow)
    }

    public func chatExists(_ id: String) throws -> Bool {
        guard let j = WhatsAppID.jid(chat: id) else { return false }
        return try session(jid: j) != nil
    }

    /// Chats with their last activity, newest first: what chats.list merges with Messages'.
    public func chatsDated(limit: Int, before: Date?) throws -> ([(JSON, Date)], Bool) {
        let lim = max(1, min(limit, 500))
        var params: [SQLValue] = []
        var cond = ""
        if let before {
            cond = "AND s.ZLASTMESSAGEDATE < ?"
            params.append(.double(before.timeIntervalSince1970 - AppleTime.referenceOffset))
        }
        params.append(.int(Int64(lim + 1)))
        let rows = try db.query(sessionSelect + " WHERE \(sessionFilter) AND s.ZLASTMESSAGEDATE IS NOT NULL \(cond) ORDER BY s.ZLASTMESSAGEDATE DESC LIMIT ?", params)
        let list = try rows.prefix(lim).map { r -> (JSON, Date) in
            let s = sessionRow(r)
            let c = try chatJSON(s)
            let activity = c["last_activity"]?.string.flatMap(AppleTime.parseISO)
            return (c, max(s.last ?? .distantPast, activity ?? .distantPast))
        }
        return (list, rows.count > lim)
    }

    public func chat(id: String) throws -> JSON? {
        guard let j = WhatsAppID.jid(chat: id), let s = try session(jid: j) else { return nil }
        return try chatJSON(s)
    }

    public func isSelf(chat id: String) -> Bool {
        guard let j = WhatsAppID.jid(chat: id) else { return false }
        return ownJIDs.contains(j)
    }

    func members(_ session: Int64) throws -> [String] {
        try db.query("SELECT ZMEMBERJID FROM ZWAGROUPMEMBER WHERE ZCHATSESSION = ? AND IFNULL(ZISACTIVE, 1) = 1 ORDER BY Z_PK", [.int(session)])
            .compactMap { $0.string("ZMEMBERJID") }.filter { !ownJIDs.contains($0) }
    }

    /// The newest chats with the names WhatsApp's chat list may show for them: WhatsApp's own
    /// (its partner name) and banter's (a Contacts card's, or members' first names).
    public func typingCandidates(limit: Int = 120) throws -> [ChatListTyping.Candidate] {
        let rows = try db.query(sessionSelect + " WHERE \(sessionFilter) AND s.ZLASTMESSAGEDATE IS NOT NULL ORDER BY s.ZLASTMESSAGEDATE DESC LIMIT ?", [.int(Int64(limit))])
        var out: [ChatListTyping.Candidate] = []
        for r in rows {
            let s = sessionRow(r)
            let chat = WhatsAppID.chat(s.jid)
            var names: [String] = []
            if let n = s.name { names.append(n) }
            if s.isGroup {
                if s.name == nil {
                    let firsts = try members(s.pk).map { self.name($0).split(separator: " ").first.map(String.init) ?? "" }.filter { !$0.isEmpty }
                    names.append(firsts.count <= 3 ? firsts.joined(separator: ", ") : firsts.prefix(2).joined(separator: ", ") + " & \(firsts.count - 2) others")
                    if firsts.count >= 2 { names.append(firsts.dropLast().joined(separator: ", ") + " & " + firsts.last!) }
                }
            } else {
                names.append(name(s.jid))
                if let p = phone(of: s.jid) { names.append(formatHandle(p)) }
                if ownJIDs.contains(s.jid) { names = names.map { $0.hasSuffix("(You)") ? $0 : $0 + " (You)" } + ["Message yourself"] }
            }
            for n in Set(names) where !n.isEmpty { out.append(.init(chat: chat, name: n, people: [s.jid])) }
        }
        return out
    }

    func chatJSON(_ s: SessionRow) throws -> JSON {
        let isSelf = ownJIDs.contains(s.jid)
        let participants: [JSON]
        var name = s.name ?? ""
        var photo: JSON = .object([("kind", .string("none")), ("hash", .null)])
        if s.isGroup {
            let m = try members(s.pk)
            participants = m.map(person)
            if name.isEmpty {
                let firsts = m.map { self.name($0).split(separator: " ").first.map(String.init) ?? "" }.filter { !$0.isEmpty }
                name = firsts.count <= 3 ? firsts.joined(separator: ", ") : firsts.prefix(2).joined(separator: ", ") + " & \(firsts.count - 2) others"
            }
            if let h = pictureHash(s.jid) { photo = .object([("kind", .string("group")), ("hash", .string(h))]) }
        } else {
            let p = person(s.jid)
            participants = [p]
            if name.isEmpty || p["contact_id"]?.string?.hasPrefix(WhatsAppID.prefix) == false { name = p["name"]?.string ?? name }
            if isSelf, !name.hasSuffix("(You)") { name += " (You)" }
            if let h = p["photo_hash"]?.string { photo = .object([("kind", .string("contact")), ("hash", .string(h))]) }
        }
        let last = try db.query("SELECT m.Z_PK AS pk FROM ZWAMESSAGE m WHERE m.ZCHATSESSION = ? AND \(Self.visibleSQL) ORDER BY m.ZSORT DESC LIMIT 1", [.int(s.pk)])
            .first?.int("pk")
        let lastMessage = try last.flatMap { try messages(pks: [$0]).first } ?? .null
        let reaction = try lastReaction(session: s.pk)
        return .object([
            ("chat", .string(WhatsAppID.chat(s.jid))),
            ("service", .string("WhatsApp")),
            ("is_group", .bool(s.isGroup)),
            ("name", .string(name.isEmpty ? formatHandle(phone(of: s.jid) ?? s.jid) : name)),
            ("participants", .array(participants)),
            ("photo", photo),
            ("last_message", lastMessage),
            ("last_reaction", reaction ?? .null),
            ("last_activity", .str(Reactions.lastActivity(lastMessage, reaction))),
            ("unread", .int(s.unread < 0 ? 1 : s.unread)), // -1: marked unread
            ("last_read", .null),
            ("pinned", .bool(false)),
        ])
    }

    /// The newest reaction on the chat's recent messages. WhatsApp keeps reactions in each
    /// message's receipt info, and doesn't always move the chat's date for them.
    func lastReaction(session: Int64) throws -> JSON? {
        var best: (pk: Int64, reaction: JSON, at: String)?
        for r in try db.query("""
            SELECT m.Z_PK AS pk, inf.ZRECEIPTINFO AS receipt FROM ZWAMESSAGE m JOIN ZWAMESSAGEINFO inf ON inf.Z_PK = m.ZMESSAGEINFO
            WHERE m.ZCHATSESSION = ? AND inf.ZRECEIPTINFO IS NOT NULL AND \(Self.visibleSQL) ORDER BY m.ZSORT DESC LIMIT 40
            """, [.int(session)]) {
            guard let pk = r.int("pk") else { continue }
            for x in reactions(r.data("receipt")) {
                if let at = x["at"]?.string, at > (best?.at ?? "") { best = (pk, x, at) }
            }
        }
        guard let best, let m = try messages(pks: [best.pk]).first else { return nil }
        return Reactions.lastReaction(best.reaction, on: m)
    }

    // MARK: pages and search

    public func messagesPage(chat: String, beforeRowID: Int64?, limit: Int) throws -> ([JSON], Bool) {
        guard let j = WhatsAppID.jid(chat: chat), let s = try session(jid: j) else { throw BanterError.notFound("no chat \(chat)") }
        let lim = max(1, min(limit, 500))
        var params: [SQLValue] = [.int(s.pk)]
        var cond = ""
        if let b = beforeRowID { cond = "AND m.ZSORT < ?"; params.append(.int(b - WhatsAppID.rowidBase)) }
        params.append(.int(Int64(lim + 1)))
        let pks = try db.query("SELECT m.Z_PK AS pk FROM ZWAMESSAGE m WHERE m.ZCHATSESSION = ? \(cond) AND \(Self.visibleSQL) ORDER BY m.ZSORT DESC LIMIT ?", params)
            .compactMap { $0.int("pk") }
        return (try messages(pks: Array(pks.prefix(lim).reversed())), pks.count > lim)
    }

    /// Text and captions, case- and accent-insensitive, newest first, as (message, sent).
    public func searchDated(query: String, chat: String?, limit: Int) throws -> [(JSON, Date)] {
        guard !fold(query.trimmingCharacters(in: .whitespacesAndNewlines)).isEmpty else { throw BanterError.bad("empty query") }
        return try find(MessageQuery(text: query, chat: chat), limit: limit)
    }

    /// Messages matching every part of a query, newest first, as (message, sent).
    public func find(_ q: MessageQuery, limit: Int) throws -> [(JSON, Date)] {
        let needle = q.text.map { fold($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0.isEmpty ? nil : $0 }
        var params: [SQLValue] = []
        var cond = ""
        if let chat = q.chat {
            guard let j = WhatsAppID.jid(chat: chat), let s = try session(jid: j) else { throw BanterError.notFound("no chat \(chat)") }
            cond += " AND m.ZCHATSESSION = ?"; params.append(.int(s.pk))
        }
        if needle != nil { cond += " AND (m.ZTEXT IS NOT NULL OR \(icol("ZTITLE")) IS NOT NULL)" }
        if let a = q.after { cond += " AND m.ZMESSAGEDATE >= ?"; params.append(.double(a.timeIntervalSince1970 - AppleTime.referenceOffset)) }
        if let b = q.before { cond += " AND m.ZMESSAGEDATE < ?"; params.append(.double(b.timeIntervalSince1970 - AppleTime.referenceOffset)) }
        if let me = q.fromMe { cond += " AND IFNULL(m.ZISFROMME, 0) = ?"; params.append(.int(me ? 1 : 0)) }
        let senders = Set(q.senders.map(Handles.key))
        if !senders.isEmpty { cond += " AND IFNULL(m.ZISFROMME, 0) = 0" }
        let lim = max(1, min(limit, 5000))
        var hits: [(Int64, Date)] = []
        try db.each("""
            SELECT m.Z_PK AS pk, m.ZTEXT AS text, \(icol("ZTITLE")) AS title, m.ZMESSAGEDATE AS date, m.ZMESSAGETYPE AS type,
                   m.ZFROMJID AS fromjid, gm.ZMEMBERJID AS member, s.ZCONTACTJID AS chatjid, s.ZSESSIONTYPE AS stype
            FROM ZWAMESSAGE m LEFT JOIN ZWAMEDIAITEM i ON i.Z_PK = m.ZMEDIAITEM JOIN ZWACHATSESSION s ON s.Z_PK = m.ZCHATSESSION
            LEFT JOIN ZWAGROUPMEMBER gm ON gm.Z_PK = m.ZGROUPMEMBER
            WHERE \(Self.visibleSQL) AND m.ZMESSAGETYPE != 6 AND \(sessionFilter) \(cond)
            ORDER BY m.ZMESSAGEDATE DESC
            """, params) { r in
            guard let pk = r.int("pk") else { return true }
            if !senders.isEmpty {
                let chatJID = r.string("chatjid") ?? ""
                let jid = r.int("stype") == 1 ? (r.string("member") ?? r.string("fromjid").flatMap { $0 == chatJID ? nil : $0 }) : chatJID
                guard let jid, let p = phone(of: jid), senders.contains(Handles.key(p)) else { return true }
            }
            if let needle {
                let hay = [r.string("text"), r.string("title")].compactMap { $0 }.joined(separator: " ")
                if !fold(hay).contains(needle) { return true }
            }
            hits.append((pk, Self.date(Self.double(r, "date")) ?? .distantPast))
            return hits.count < lim
        }
        let msgs = try messages(pks: hits.map { $0.0 })
        return zip(msgs, hits.map { $0.1 }).map { ($0, $1) }
    }

    /// The messages just after one in its chat, oldest first.
    public func messagesAfter(chat: String, afterRowID: Int64, limit: Int) throws -> [JSON] {
        guard let j = WhatsAppID.jid(chat: chat), let s = try session(jid: j) else { throw BanterError.notFound("no chat \(chat)") }
        let pks = try db.query("SELECT m.Z_PK AS pk FROM ZWAMESSAGE m WHERE m.ZCHATSESSION = ? AND m.ZSORT > ? AND \(Self.visibleSQL) ORDER BY m.ZSORT ASC LIMIT ?",
                               [.int(s.pk), .int(afterRowID - WhatsAppID.rowidBase), .int(Int64(max(1, min(limit, 200))))])
            .compactMap { $0.int("pk") }
        return try messages(pks: pks)
    }

    /// One-to-one chats with a person: by their phone number, or by a name WhatsApp or Contacts
    /// gives them. Newest first, as (chat id, name, phone).
    public func findPeople(_ query: String, limit: Int = 10) throws -> [(chat: String, name: String, phone: String?)] {
        let q = fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let qd = ContactBook.digits(query)
        guard !q.isEmpty else { return [] }
        var out: [(chat: String, name: String, phone: String?)] = []
        let rows = try db.query(sessionSelect + " WHERE \(sessionFilter) AND s.ZSESSIONTYPE = 0 ORDER BY s.ZLASTMESSAGEDATE DESC")
        for r in rows {
            let s = sessionRow(r)
            let phone = phone(of: s.jid)
            let names = [name(s.jid), s.name, people[s.jid]?.name, pushNames[s.jid]].compactMap { $0 }
            let byPhone = qd.count >= 4 && phone.map { ContactBook.digits($0).contains(qd) } == true
            guard byPhone || names.contains(where: { fold($0).contains(q) }) else { continue }
            out.append((WhatsAppID.chat(s.jid), name(s.jid), phone))
            if out.count >= limit { break }
        }
        return out
    }

    /// One-to-one chats with whoever has this phone number, newest first.
    public func chats(withPhone handle: String) throws -> [String] {
        let key = Handles.key(handle)
        guard !key.isEmpty, !handle.contains("@") else { return [] }
        return try db.query(sessionSelect + " WHERE \(sessionFilter) AND s.ZSESSIONTYPE = 0 ORDER BY s.ZLASTMESSAGEDATE DESC")
            .map(sessionRow).filter { r in phone(of: r.jid).map(Handles.key) == key }.map { WhatsAppID.chat($0.jid) }
    }

    // MARK: attachments and photos

    public func attachmentFile(guid: String, variant: String) throws -> ServedFile {
        guard let s = WhatsAppID.stanza(attachment: guid),
              let r = try db.query(messageSelect + " WHERE m.ZSTANZAID = ?", [.text(s)]).first,
              let type = r.int("type"), Self.mediaTypes.contains(type) || type == 7 else {
            throw BanterError.notFound("no attachment \(guid)")
        }
        let mime = mime(r, type: type)
        // A link message's attachment is its preview image alone.
        let source = type == 7 ? nil : resolve(r.string("mpath"))
        var failure: MediaError?
        if let source, variant != "thumb" || Self.visualTypes.contains(type) {
            do {
                return try variants.file(guid: guid, source: source, mime: mime, variant: variant)
            } catch let e as MediaError {
                failure = e
            }
        }
        // WhatsApp's own small preview is the thumb of a document or link, and of a photo or video
        // that isn't downloaded on the Mac (or that banterd can't read).
        if variant == "thumb", let t = previewPath(r), let h = variants.sha256(of: t) {
            let size = ((try? FileManager.default.attributesOfItem(atPath: t))?[.size] as? NSNumber)?.int64Value ?? 0
            return ServedFile(path: t, size: size, sha256: h, mime: "image/jpeg")
        }
        switch failure {
        case .unreadable?: throw BanterError("not_found", "attachment \(guid): \(failure!)")
        case .unsupported?: throw BanterError("bad_request", "attachment \(guid): \(failure!)")
        case nil: break
        }
        if source != nil || type == 7 { throw BanterError("not_found", "attachment \(guid) has no preview") }
        throw BanterError("not_found", "attachment \(guid) isn't downloaded to the Mac")
    }

    /// A WhatsApp profile picture by person (`whatsapp:<jid>`) or chat: (bytes, hash).
    public func picture(jid: String) -> (Data, String)? {
        guard let f = pictures[jid], let d = FileManager.default.contents(atPath: f), let h = pictureHash(jid) else { return nil }
        return (d, h)
    }

    // MARK: freshness

    /// When WhatsApp last wrote its store (the database or its WAL).
    public func lastWrite() -> Date? {
        [root + "/ChatStorage.sqlite", root + "/ChatStorage.sqlite-wal"].compactMap {
            (try? FileManager.default.attributesOfItem(atPath: $0))?[.modificationDate] as? Date
        }.max()
    }

    // MARK: sending

    /// What agent needs to open a chat in WhatsApp and check it opened the right one. WhatsApp
    /// opens a one-to-one chat by phone number (its own send link), so banterd sends to those
    /// whose number it knows, and to your own "Message yourself" chat. A group has no link: agent
    /// finds it by name in WhatsApp's chat list, so its name must be its own (no other chat has
    /// it) and the group must be in the list (not archived).
    public func sendTarget(chat id: String) throws -> WhatsAppTarget {
        guard let j = WhatsAppID.jid(chat: id), let s = try session(jid: j) else { throw BanterError.notFound("no chat \(id)") }
        if s.isGroup {
            guard let name = s.name.map({ AXName.clean($0) }), !name.isEmpty else {
                throw BanterError("unavailable", "this WhatsApp group has no name, so banterd can't find it in WhatsApp's chat list", reason: "not_built")
            }
            let same = try db.query("SELECT ZPARTNERNAME AS n FROM ZWACHATSESSION s WHERE s.Z_PK != ? AND \(sessionFilter)", [.int(s.pk)])
                .filter { AXName.clean($0.string("n")) == name }.count
            guard same == 0 else {
                throw BanterError("unavailable", "another WhatsApp chat has this group's name, so banterd can't tell them apart in WhatsApp's chat list", reason: "ambiguous")
            }
            guard !s.archived else {
                throw BanterError("unavailable", "this WhatsApp group is archived; banterd opens only chats in WhatsApp's main list", reason: "archived")
            }
            return WhatsAppTarget(group: name)
        }
        guard let phone = phone(of: j) else {
            throw BanterError("unavailable", "WhatsApp doesn't say this chat's phone number, so banterd can't open it", reason: "not_built")
        }
        var names = [s.name, people[j]?.name].compactMap { $0 }
        if let card = contacts.contact(forHandle: phone), !card.name.isEmpty { names.append(card.name) }
        return WhatsAppTarget(phone: phone, isSelf: ownJIDs.contains(j), names: Array(Set(names)).sorted())
    }

    /// A message a write acts on: where it is and what agent needs to find its bubble.
    public struct MessageRef {
        public var pk: Int64
        public var stanza: String
        public var chat: String
        public var fromMe: Bool
        public var type: Int64
        public var date: Date?
        public var hint: WhatsAppHint
    }

    /// The text WhatsApp shows in a message's bubble: its text, or a photo's or video's caption.
    func bubbleText(_ r: Row) -> String? {
        let type = r.int("type") ?? 0
        let text = r.string("text").flatMap { $0.isEmpty ? nil : $0 }
        switch type {
        case 0, 7: return text
        case 1, 2, 11: return text ?? r.string("title").flatMap { $0.isEmpty ? nil : $0 }
        default: return nil
        }
    }

    public func messageRef(guid: String) throws -> MessageRef {
        guard let stanza = WhatsAppID.stanza(message: guid),
              let r = try db.query(messageSelect + " WHERE m.ZSTANZAID = ?", [.text(stanza)]).first,
              let pk = r.int("pk"), let jid = r.string("chatjid") else { throw BanterError.notFound("no message \(guid)") }
        let fromMe = r.bool("from_me")
        let type = r.int("type") ?? 0
        let text = bubbleText(r)
        // Which of the bubbles with this text (and side) it is, counted from the newest: agent
        // finds bubbles from the bottom of the chat up.
        var fromEnd = 0
        if let text, let session = r.int("session") {
            for later in try db.query(messageSelect + " WHERE m.ZCHATSESSION = ? AND m.ZSORT > ? AND m.ZISFROMME = ? AND \(Self.visibleSQL)",
                                      [.int(session), .int(r.int("sort") ?? 0), .int(fromMe ? 1 : 0)]) where bubbleText(later) == text {
                fromEnd += 1
            }
        }
        let kind: String
        switch type {
        case 0, 7: kind = "text"
        case 1: kind = "image"
        case 2, 11, 23, 43: kind = "video"
        case 3: kind = "voice"
        case 8: kind = "document"
        case 15: kind = "sticker"
        default: kind = "other"
        }
        return MessageRef(pk: pk, stanza: stanza, chat: WhatsAppID.chat(jid), fromMe: fromMe, type: type,
                          date: Self.date(Self.double(r, "date")),
                          hint: WhatsAppHint(fromMe: fromMe, text: text, kind: kind, fromEnd: fromEnd))
    }

    /// Your own reaction on a message (nil: none).
    public func myReaction(guid: String) throws -> String? {
        guard let m = try message(guid: guid) else { return nil }
        return m["reactions"]?.array?.first { $0["from_me"]?.bool == true }?["emoji"]?.string
    }

    /// A from-me reply in that chat quoting `quoted` with that text, newer than `since`.
    public func replyRow(chat id: String, quoted: String, text: String, since: Int64) throws -> JSON? {
        guard let j = WhatsAppID.jid(chat: id), let q = WhatsAppID.stanza(message: quoted) else { return nil }
        let want = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for r in try db.query(messageSelect + " WHERE s.ZCONTACTJID = ? AND m.Z_PK > ? AND m.ZISFROMME = 1 ORDER BY m.Z_PK", [.text(j), .int(since)]) {
            guard quotedStanza(r.data("meta")) == q, (bubbleText(r) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == want else { continue }
            return build(r)
        }
        return nil
    }

    /// The chat's unread count as WhatsApp keeps it (-1: marked unread by hand).
    public func unread(chat id: String) throws -> Int64? {
        guard let j = WhatsAppID.jid(chat: id) else { return nil }
        return try session(jid: j)?.unread
    }

    /// A from-me row in that chat with that text, newer than `since`.
    /// A from-me photo, video or document sent to the chat after `since`; a document's size
    /// must be the file's (WhatsApp re-encodes photos and videos, so theirs differ).
    public func sentMediaRow(chat id: String, since: Int64, document: Bool, size: Int64) throws -> JSON? {
        guard let j = WhatsAppID.jid(chat: id) else { return nil }
        for r in try db.query("""
            SELECT m.Z_PK AS pk, m.ZMESSAGETYPE AS type, \(icol("ZFILESIZE")) AS size FROM ZWAMESSAGE m
            JOIN ZWACHATSESSION s ON s.Z_PK = m.ZCHATSESSION LEFT JOIN ZWAMEDIAITEM i ON i.Z_PK = m.ZMEDIAITEM
            WHERE s.ZCONTACTJID = ? AND m.Z_PK > ? AND m.ZISFROMME = 1 AND m.ZMEDIAITEM IS NOT NULL ORDER BY m.Z_PK
            """, [.text(j), .int(since)]) {
            let type = r.int("type") ?? 0
            if document {
                guard type == 8, r.int("size").map({ $0 == size || $0 == 0 }) ?? true else { continue }
            } else {
                guard [1, 2, 8, 11, 13, 23, 43].contains(type) else { continue }
            }
            if let pk = r.int("pk") { return try messages(pks: [pk]).first }
        }
        return nil
    }

    public func sentRow(chat id: String, text: String, since: Int64) throws -> JSON? {
        guard let j = WhatsAppID.jid(chat: id) else { return nil }
        let want = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for r in try db.query("""
            SELECT m.Z_PK AS pk, m.ZTEXT AS text FROM ZWAMESSAGE m JOIN ZWACHATSESSION s ON s.Z_PK = m.ZCHATSESSION
            WHERE s.ZCONTACTJID = ? AND m.Z_PK > ? AND m.ZISFROMME = 1 ORDER BY m.Z_PK
            """, [.text(j), .int(since)]) where (r.string("text") ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == want {
            if let pk = r.int("pk") { return try messages(pks: [pk]).first }
        }
        return nil
    }
}

/// What changed in WhatsApp's store. Core Data bumps a row's Z_OPT on every update, so a
/// message's fingerprint is its own Z_OPT with its receipt info's and media item's.
public final class WhatsAppFeed {
    public let store: WhatsAppStore
    public private(set) var maxPK: Int64
    var fingerprints: [Int64: String] = [:]
    var sessions: [String: String] = [:]
    var lastDataVersion: Int64 = -1
    public static let window: Int64 = 3000

    public init(store: WhatsAppStore) throws {
        self.store = store
        maxPK = try store.maxPK()
        try snapshot()
        lastDataVersion = (try? store.db.dataVersion()) ?? -1
    }

    var fingerprintSQL: String {
        """
        SELECT m.Z_PK AS pk, m.ZSTANZAID AS stanza, m.ZMESSAGETYPE AS type, s.ZCONTACTJID AS jid,
               m.Z_OPT || ':' || IFNULL(m.ZMESSAGESTATUS, 0) || ':' || m.ZMESSAGETYPE || ':' || IFNULL(inf.Z_OPT, 0) || ':' ||
               IFNULL(i.Z_OPT, 0) || ':' || IFNULL(\(store.icol("ZMEDIALOCALPATH")), '') AS fp
        FROM ZWAMESSAGE m JOIN ZWACHATSESSION s ON s.Z_PK = m.ZCHATSESSION
        LEFT JOIN ZWAMEDIAITEM i ON i.Z_PK = m.ZMEDIAITEM LEFT JOIN ZWAMESSAGEINFO inf ON inf.Z_PK = m.ZMESSAGEINFO
        """
    }

    func sessionPrints() throws -> [String: String] {
        var out: [String: String] = [:]
        for r in try store.db.query("SELECT s.ZCONTACTJID AS jid, s.Z_OPT || ':' || IFNULL(s.ZUNREADCOUNT, 0) AS fp FROM ZWACHATSESSION s WHERE \(store.sessionFilter)") {
            if let j = r.string("jid"), let f = r.string("fp") { out[j] = f }
        }
        return out
    }

    func snapshot() throws {
        fingerprints = [:]
        for r in try store.db.query(fingerprintSQL + " WHERE m.Z_PK > ?", [.int(maxPK - Self.window)]) {
            if let pk = r.int("pk"), let fp = r.string("fp") { fingerprints[pk] = fp }
        }
        sessions = try sessionPrints()
    }

    public func dataChanged() -> Bool {
        guard let v = try? store.db.dataVersion() else { return false }
        if v != lastDataVersion { lastDataVersion = v; return true }
        return false
    }

    static func classify(old: String, new: String) -> String {
        let a = old.split(separator: ":", omittingEmptySubsequences: false)
        let b = new.split(separator: ":", omittingEmptySubsequences: false)
        guard a.count >= 6, b.count >= 6 else { return "receipt" }
        if a[2] != b[2] { return b[2] == "14" ? "unsend" : "edit" }
        if a[3] != b[3] { return "reactions" }
        if a[5] != b[5] { return "attachment" }
        if a[1] != b[1] { return "receipt" }
        return a[4] != b[4] ? "attachment" : "edit"
    }

    func visible(_ r: Row) -> Bool { WhatsAppStore.visibleTypes.contains(r.int("type") ?? -1) }

    /// Everything since the last scan.
    public func scan() throws -> [ChangeEvent] {
        store.reloadNames()
        var events: [ChangeEvent] = []
        var chats: [String] = []
        for r in try store.db.query(fingerprintSQL + " WHERE m.Z_PK > ? AND m.Z_PK <= ?", [.int(maxPK - Self.window), .int(maxPK)]) {
            guard let pk = r.int("pk"), let fp = r.string("fp") else { continue }
            let old = fingerprints[pk]
            fingerprints[pk] = fp
            guard let old, old != fp, visible(r), let jid = r.string("jid"), let stanza = r.string("stanza") else { continue }
            let chat = WhatsAppID.chat(jid)
            events.append(.changed(chat: chat, guid: WhatsAppID.message(stanza), rowid: pk, what: Self.classify(old: old, new: fp)))
            chats.append(chat)
        }
        var newMax = maxPK
        for r in try store.db.query(fingerprintSQL + " WHERE m.Z_PK > ? ORDER BY m.Z_PK", [.int(maxPK)]) {
            guard let pk = r.int("pk") else { continue }
            newMax = max(newMax, pk)
            if let fp = r.string("fp") { fingerprints[pk] = fp }
            guard visible(r), let jid = r.string("jid") else { continue }
            let chat = WhatsAppID.chat(jid)
            events.append(.added(chat: chat, rowid: pk))
            chats.append(chat)
        }
        maxPK = newMax
        if fingerprints.count > Int(Self.window) * 2 { fingerprints = fingerprints.filter { $0.key > newMax - Self.window } }
        let now = try sessionPrints()
        for (jid, fp) in now where sessions[jid] != fp { chats.append(WhatsAppID.chat(jid)) }
        sessions = now
        var seen = Set<String>()
        for c in chats where seen.insert(c).inserted { events.append(.chatChanged(chat: c)) }
        return events
    }

    /// After a reconnect: rows newer than the cursor's, and the last two days of older ones as
    /// changed (WhatsApp keeps no change times, so reactions and receipts that moved while the
    /// app was away can't be told apart from ones that didn't).
    public func replay(fromPK pk: Int64, since: Date) throws -> [ChangeEvent] {
        var events: [ChangeEvent] = []
        var chats: [String] = []
        let cutoff = since.addingTimeInterval(-2 * 86_400).timeIntervalSince1970 - AppleTime.referenceOffset
        for r in try store.db.query(fingerprintSQL + " WHERE m.Z_PK <= ? AND m.ZMESSAGEDATE > ? ORDER BY m.Z_PK DESC LIMIT 500", [.int(pk), .double(cutoff)]).reversed() {
            guard visible(r), let p = r.int("pk"), let jid = r.string("jid"), let stanza = r.string("stanza") else { continue }
            events.append(.changed(chat: WhatsAppID.chat(jid), guid: WhatsAppID.message(stanza), rowid: p, what: "receipt"))
        }
        for r in try store.db.query(fingerprintSQL + " WHERE m.Z_PK > ? ORDER BY m.Z_PK", [.int(pk)]) {
            guard visible(r), let p = r.int("pk"), let jid = r.string("jid") else { continue }
            let chat = WhatsAppID.chat(jid)
            events.append(.added(chat: chat, rowid: p))
            chats.append(chat)
        }
        maxPK = try store.maxPK()
        try snapshot()
        var seen = Set<String>()
        for c in chats where seen.insert(c).inserted { events.append(.chatChanged(chat: c)) }
        return events
    }
}

/// Names as WhatsApp's window shows them: without the direction marks it puts around them.
public enum AXName {
    public static func clean(_ s: String?) -> String {
        (s ?? "").replacingOccurrences(of: "\u{200E}", with: "").replacingOccurrences(of: "\u{200F}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
