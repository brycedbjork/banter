import Foundation
@testable import BanterCore

/// A synthetic Mac home: a chat.db and an AddressBook with the columns banterd reads, an
/// Attachments folder and a support folder. Every name, number and message here is made up
/// (555-01xx numbers are reserved for fiction).
final class Fixture {
    let root: String
    let paths: BanterPaths
    let db: SQLiteDB
    let ab: SQLiteDB
    let abSource: String
    var nextDate: Date = Date(timeIntervalSince1970: 1_790_000_000)

    init() throws {
        root = "/tmp/bt-" + String(UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(atPath: root + "/Library/Messages/Attachments", withIntermediateDirectories: true)
        abSource = root + "/Library/Application Support/AddressBook/Sources/0F1E2D3C-SYNTH"
        try FileManager.default.createDirectory(atPath: abSource + "/.AddressBook-v22_SUPPORT/_EXTERNAL_DATA", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/Library/Preferences", withIntermediateDirectories: true)
        paths = BanterPaths(home: root)
        db = try SQLiteDB(createAt: paths.chatDB)
        try db.execute("PRAGMA journal_mode=WAL")
        try db.execute("""
            CREATE TABLE message (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, guid TEXT UNIQUE NOT NULL, text TEXT, handle_id INTEGER DEFAULT 0,
              attributedBody BLOB, service TEXT, date INTEGER, date_read INTEGER, date_delivered INTEGER, is_delivered INTEGER DEFAULT 0,
              is_finished INTEGER DEFAULT 1, is_from_me INTEGER DEFAULT 0, is_read INTEGER DEFAULT 0, is_sent INTEGER DEFAULT 0, error INTEGER DEFAULT 0,
              cache_has_attachments INTEGER DEFAULT 0, is_audio_message INTEGER DEFAULT 0, item_type INTEGER DEFAULT 0, other_handle INTEGER DEFAULT 0,
              group_title TEXT, group_action_type INTEGER DEFAULT 0, associated_message_guid TEXT, associated_message_type INTEGER DEFAULT 0,
              associated_message_emoji TEXT, message_summary_info BLOB, thread_originator_guid TEXT, thread_originator_part TEXT,
              date_retracted INTEGER, date_edited INTEGER, part_count INTEGER, balloon_bundle_id TEXT, payload_data BLOB);
            CREATE TABLE chat (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, guid TEXT UNIQUE NOT NULL, style INTEGER, state INTEGER, properties BLOB,
              chat_identifier TEXT, service_name TEXT, room_name TEXT, display_name TEXT, group_id TEXT, last_read_message_timestamp INTEGER DEFAULT 0);
            CREATE TABLE handle (ROWID INTEGER PRIMARY KEY AUTOINCREMENT UNIQUE, id TEXT NOT NULL, service TEXT NOT NULL, UNIQUE (id, service));
            CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER, UNIQUE(chat_id, handle_id));
            CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, message_date INTEGER DEFAULT 0, PRIMARY KEY (chat_id, message_id));
            CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, guid TEXT UNIQUE NOT NULL, filename TEXT, uti TEXT, mime_type TEXT,
              transfer_state INTEGER DEFAULT 0, is_outgoing INTEGER DEFAULT 0, transfer_name TEXT, total_bytes INTEGER DEFAULT 0, is_sticker INTEGER DEFAULT 0);
            CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER, UNIQUE(message_id, attachment_id));
            CREATE INDEX message_idx_associated_message2 ON message(associated_message_guid);
            CREATE INDEX message_idx_thread_originator_guid ON message(thread_originator_guid);
            """)
        ab = try SQLiteDB(createAt: abSource + "/AddressBook-v22.abcddb")
        try ab.execute("""
            CREATE TABLE ZABCDRECORD (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZUNIQUEID VARCHAR, ZFIRSTNAME VARCHAR, ZLASTNAME VARCHAR,
              ZORGANIZATION VARCHAR, ZNICKNAME VARCHAR, ZIMAGEHASH BLOB, ZTHUMBNAILIMAGEDATA BLOB, ZIMAGEDATA BLOB);
            CREATE TABLE ZABCDPHONENUMBER (Z_PK INTEGER PRIMARY KEY, ZOWNER INTEGER, ZFULLNUMBER VARCHAR, ZORDERINGINDEX INTEGER);
            CREATE TABLE ZABCDEMAILADDRESS (Z_PK INTEGER PRIMARY KEY, ZOWNER INTEGER, ZADDRESS VARCHAR, ZORDERINGINDEX INTEGER);
            """)
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    // MARK: AddressBook

    @discardableResult
    func addContact(first: String, last: String, phones: [String] = [], emails: [String] = [], thumb: Data? = nil, image: Data? = nil, hash: Data? = nil) throws -> String {
        let pk = (try ab.scalarInt("SELECT IFNULL(MAX(Z_PK), 0) + 1 FROM ZABCDRECORD")) ?? 1
        let uid = "SYNTH-\(pk)-0000-0000-000000000000:ABPerson"
        _ = try ab.query("INSERT INTO ZABCDRECORD (Z_PK, Z_ENT, ZUNIQUEID, ZFIRSTNAME, ZLASTNAME, ZIMAGEHASH, ZTHUMBNAILIMAGEDATA, ZIMAGEDATA) VALUES (?, 22, ?, ?, ?, ?, ?, ?)",
                     [.int(pk), .text(uid), .text(first), .text(last), hash.map { .blob($0) } ?? .null, thumb.map { .blob($0) } ?? .null, image.map { .blob($0) } ?? .null])
        for (i, p) in phones.enumerated() { _ = try ab.query("INSERT INTO ZABCDPHONENUMBER (ZOWNER, ZFULLNUMBER, ZORDERINGINDEX) VALUES (?, ?, ?)", [.int(pk), .text(p), .int(Int64(i))]) }
        for (i, e) in emails.enumerated() { _ = try ab.query("INSERT INTO ZABCDEMAILADDRESS (ZOWNER, ZADDRESS, ZORDERINGINDEX) VALUES (?, ?, ?)", [.int(pk), .text(e), .int(Int64(i))]) }
        return uid
    }

    func writeExternalImage(_ name: String, _ data: Data) throws {
        try data.write(to: URL(fileURLWithPath: abSource + "/.AddressBook-v22_SUPPORT/_EXTERNAL_DATA/" + name))
    }

    // MARK: chat.db

    @discardableResult
    func handle(_ id: String, service: String = "iMessage") throws -> Int64 {
        if let r = try db.scalarInt("SELECT ROWID FROM handle WHERE id = ? AND service = ?", [.text(id), .text(service)]) { return r }
        _ = try db.query("INSERT INTO handle (id, service) VALUES (?, ?)", [.text(id), .text(service)])
        return try db.scalarInt("SELECT last_insert_rowid()")!
    }

    @discardableResult
    func chat(_ guid: String, identifier: String, group: Bool = false, name: String? = nil, service: String = "iMessage", handles: [String], properties: Data? = nil) throws -> Int64 {
        _ = try db.query("INSERT INTO chat (guid, style, chat_identifier, service_name, display_name, group_id, properties) VALUES (?, ?, ?, ?, ?, ?, ?)",
                         [.text(guid), .int(group ? 43 : 45), .text(identifier), .text(service), name.map { .text($0) } ?? .null,
                          .text("GROUP-" + identifier), properties.map { .blob($0) } ?? .null])
        let cid = try db.scalarInt("SELECT last_insert_rowid()")!
        for h in handles { _ = try db.query("INSERT INTO chat_handle_join VALUES (?, ?)", [.int(cid), .int(try handle(h, service: service))]) }
        return cid
    }

    func tick() -> Int64 {
        nextDate = nextDate.addingTimeInterval(60)
        return AppleTime.chatDBValue(from: nextDate)
    }

    struct Msg {
        var text: String? = nil
        var body: Data? = nil
        var fromMe = false
        var sender: String? = nil
        var service = "iMessage"
        var date: Int64? = nil
        var dateRead: Int64? = nil
        var dateDelivered: Int64? = nil
        var isRead = false
        var itemType: Int64 = 0
        var groupActionType: Int64 = 0
        var groupTitle: String? = nil
        var otherHandle: String? = nil
        var assocGUID: String? = nil
        var assocType: Int64 = 0
        var assocEmoji: String? = nil
        var summary: Data? = nil
        var threadGUID: String? = nil
        var threadPart: String? = nil
        var dateEdited: Int64? = nil
        var guid: String? = nil
        var balloon: String? = nil
        var payload: Data? = nil
    }

    @discardableResult
    func message(_ chatGUID: String, _ m: Msg) throws -> (rowid: Int64, guid: String) {
        let guid = m.guid ?? "MSG-" + UUID().uuidString
        let date = m.date ?? tick()
        let h = try m.sender.map { try handle($0, service: m.service) } ?? 0
        let oh = try m.otherHandle.map { try handle($0, service: m.service) } ?? 0
        let body = m.body ?? m.text.map { AttributedBodyBuilder.plain($0) }
        _ = try db.query("""
            INSERT INTO message (guid, text, handle_id, attributedBody, service, date, date_read, date_delivered, is_from_me, is_read, is_finished,
              item_type, group_action_type, group_title, other_handle, associated_message_guid, associated_message_type, associated_message_emoji,
              message_summary_info, thread_originator_guid, thread_originator_part, date_edited, balloon_bundle_id, payload_data)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.text(guid), m.text.map { .text($0) } ?? .null, .int(h), body.map { .blob($0) } ?? .null, .text(m.service), .int(date),
                  .int(m.dateRead ?? 0), .int(m.dateDelivered ?? 0), .int(m.fromMe ? 1 : 0), .int(m.isRead || m.fromMe ? 1 : 0),
                  .int(m.itemType), .int(m.groupActionType), m.groupTitle.map { .text($0) } ?? .null, .int(oh),
                  m.assocGUID.map { .text($0) } ?? .null, .int(m.assocType), m.assocEmoji.map { .text($0) } ?? .null,
                  m.summary.map { .blob($0) } ?? .null, m.threadGUID.map { .text($0) } ?? .null, m.threadPart.map { .text($0) } ?? .null,
                  .int(m.dateEdited ?? 0), m.balloon.map { .text($0) } ?? .null, m.payload.map { .blob($0) } ?? .null])
        let rowid = try db.scalarInt("SELECT last_insert_rowid()")!
        let cid = try db.scalarInt("SELECT ROWID FROM chat WHERE guid = ?", [.text(chatGUID)])!
        _ = try db.query("INSERT INTO chat_message_join VALUES (?, ?, ?)", [.int(cid), .int(rowid), .int(date)])
        return (rowid, guid)
    }

    @discardableResult
    func attach(_ rowid: Int64, guid: String, name: String, mime: String?, uti: String?, data: Data?, transferState: Int64 = 5) throws -> String {
        var filename: String?
        if let data {
            let dir = root + "/Library/Messages/Attachments/ab/\(guid)"
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: dir + "/" + name))
            filename = "~/Library/Messages/Attachments/ab/\(guid)/\(name)"
        }
        _ = try db.query("INSERT INTO attachment (guid, filename, uti, mime_type, transfer_state, transfer_name, total_bytes) VALUES (?, ?, ?, ?, ?, ?, ?)",
                         [.text(guid), filename.map { .text($0) } ?? .null, uti.map { .text($0) } ?? .null, mime.map { .text($0) } ?? .null,
                          .int(transferState), .text(name), .int(Int64(data?.count ?? 0))])
        let aid = try db.scalarInt("SELECT last_insert_rowid()")!
        _ = try db.query("INSERT INTO message_attachment_join VALUES (?, ?)", [.int(rowid), .int(aid)])
        _ = try db.query("UPDATE message SET cache_has_attachments = 1 WHERE ROWID = ?", [.int(rowid)])
        return guid
    }

    func store() throws -> MessageStore {
        try MessageStore(paths: paths, contacts: ContactBook(root: paths.addressBookRoot))
    }

    /// A small JPEG (SOI, a comment, EOI): enough for mime sniffing and hashing.
    static func fakeJPEG(_ tag: String) -> Data {
        var d = Data([0xFF, 0xD8, 0xFF, 0xFE])
        let c = Array(tag.utf8)
        d += Data([UInt8((c.count + 2) >> 8), UInt8((c.count + 2) & 0xff)]) + Data(c)
        d += Data([0xFF, 0xD9])
        return d
    }

    /// The standard cast: two 1:1 chats, a group, contacts with photos.
    struct Cast {
        var ada = "+14155550101"
        var ben = "ben@example.com"
        var cleo = "+14155550103"
        var adaChat = "any;-;+14155550101"
        var benChat = "any;-;ben@example.com"
        var group = "any;+;chat900000000000000001"
    }

    @discardableResult
    func standardCast() throws -> Cast {
        let c = Cast()
        try addContact(first: "Ada", last: "Example", phones: ["(415) 555-0101"], thumb: Data([0x01]) + Self.fakeJPEG("ada-thumb"),
                       image: Data([0x02]) + Data("A1B2C3D4-0000-0000-0000-000000000001".utf8) + Data([0]), hash: Data(repeating: 0xAB, count: 16))
        try writeExternalImage("A1B2C3D4-0000-0000-0000-000000000001", Self.fakeJPEG("ada-full"))
        try addContact(first: "Ben", last: "Sample", emails: ["Ben@Example.com"])
        try addContact(first: "Cléo", last: "Demo", phones: ["+1 415 555 0103"])
        try chat(c.adaChat, identifier: c.ada, handles: [c.ada])
        try chat(c.benChat, identifier: c.ben, handles: [c.ben])
        try chat(c.group, identifier: "chat900000000000000001", group: true, name: "Trail crew", handles: [c.ada, c.cleo])
        return c
    }
}

extension Data {
    init(hexString: String) {
        var bytes: [UInt8] = []
        var it = hexString.makeIterator()
        while let a = it.next(), let b = it.next() { bytes.append(UInt8(String([a, b]), radix: 16)!) }
        self.init(bytes)
    }
}
