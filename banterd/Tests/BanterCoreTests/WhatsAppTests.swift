import XCTest
@testable import BanterCore

/// Protobuf, just enough to write the blobs WhatsApp keeps.
enum PB {
    static func varint(_ v: UInt64) -> Data {
        var v = v
        var out = Data()
        repeat {
            var b = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { b |= 0x80 }
            out.append(b)
        } while v != 0
        return out
    }
    static func int(_ field: Int, _ v: UInt64) -> Data { varint(UInt64(field << 3)) + varint(v) }
    static func bytes(_ field: Int, _ d: Data) -> Data { varint(UInt64(field << 3 | 2)) + varint(UInt64(d.count)) + d }
    static func str(_ field: Int, _ s: String) -> Data { bytes(field, Data(s.utf8)) }

    /// ZWAMESSAGEINFO.ZRECEIPTINFO with these reactions in field 7.
    static func reactions(_ list: [(sender: String?, emoji: String, ms: UInt64)]) -> Data {
        var items = Data()
        for (i, r) in list.enumerated() {
            var item = str(1, String(format: "3EB0%016X", i + 1))
            if let s = r.sender { item += str(2, s) } else { item += int(6, 1) }
            item += str(3, r.emoji) + int(4, r.ms) + int(5, 1) + int(7, 1)
            items += bytes(1, item)
        }
        return bytes(2, bytes(1, Data([0x01, 0x02])) + int(4, 1)) + bytes(7, items)
    }

    /// Field 7 as WhatsApp for Mac writes the reaction sent from it: 7.2 {1 stanza, 2 emoji, 3 ms};
    /// no emoji once taken back. `others` go in 7.1 beside it.
    static func mine(_ emoji: String?, ms: UInt64, others: [(sender: String?, emoji: String, ms: UInt64)] = []) -> Data {
        var items = Data()
        for (i, r) in others.enumerated() {
            var item = str(1, String(format: "3EB0%016X", i + 1))
            if let s = r.sender { item += str(2, s) } else { item += int(6, 1) }
            item += str(3, r.emoji) + int(4, r.ms) + int(5, 1) + int(7, 1)
            items += bytes(1, item)
        }
        var own = str(1, "3EB0MINE0000000000000")
        if let emoji { own += str(2, emoji) }
        own += int(3, ms) + int(4, 1) + int(7, 0)
        return bytes(2, bytes(1, Data([0x01, 0x02])) + int(4, 1)) + int(4, 2) + bytes(7, items + bytes(2, own))
    }

    /// ZWAMEDIAITEM.ZMETADATA for a reply: quoted stanza id (5), its sender (6), its message (19).
    static func quote(stanza: String, sender: String, text: String) -> Data {
        str(5, stanza) + str(6, sender) + bytes(19, str(1, text)) + bytes(68, Data([0x0A, 0x01, 0x00]))
    }
}

/// A synthetic WhatsApp for Mac group container: ChatStorage.sqlite, ContactsV2.sqlite, the
/// shared preferences, a thumbnail and a profile picture. Every name and number is made up.
final class WAFixture {
    let root: String
    let db: SQLiteDB
    let contactsDB: SQLiteDB
    static let ownPhone = "14155550100"
    static let ownLID = "90000000000001@lid"
    var sort: Int64 = 0
    var stanzaN = 0

    init(_ f: Fixture) throws {
        root = f.paths.whatsApp
        for d in ["/Message/Media/120363000000000001@g.us/a/b", "/Media/Profile", "/Library/Preferences"] {
            try FileManager.default.createDirectory(atPath: root + d, withIntermediateDirectories: true)
        }
        db = try SQLiteDB(createAt: root + "/ChatStorage.sqlite")
        try db.execute("PRAGMA journal_mode=WAL")
        try db.execute("""
            CREATE TABLE ZWACHATSESSION (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER DEFAULT 1, ZARCHIVED INTEGER DEFAULT 0, ZHIDDEN INTEGER DEFAULT 0,
              ZREMOVED INTEGER DEFAULT 0, ZSESSIONTYPE INTEGER, ZUNREADCOUNT INTEGER DEFAULT 0, ZGROUPINFO INTEGER, ZLASTMESSAGE INTEGER,
              ZLASTMESSAGEDATE TIMESTAMP, ZCONTACTJID VARCHAR, ZPARTNERNAME VARCHAR);
            CREATE TABLE ZWAMESSAGE (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER DEFAULT 1, ZISFROMME INTEGER, ZMESSAGESTATUS INTEGER,
              ZMESSAGETYPE INTEGER, ZGROUPEVENTTYPE INTEGER, ZSORT INTEGER, ZCHATSESSION INTEGER, ZGROUPMEMBER INTEGER, ZMEDIAITEM INTEGER,
              ZMESSAGEINFO INTEGER, ZMESSAGEDATE TIMESTAMP, ZFROMJID VARCHAR, ZTOJID VARCHAR, ZSTANZAID VARCHAR, ZTEXT VARCHAR, ZPUSHNAME VARCHAR);
            CREATE TABLE ZWAMEDIAITEM (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER DEFAULT 1, ZFILESIZE INTEGER, ZMOVIEDURATION INTEGER,
              ZMESSAGE INTEGER, ZLATITUDE FLOAT, ZLONGITUDE FLOAT, ZMEDIALOCALPATH VARCHAR, ZMEDIAURL VARCHAR, ZTHUMBNAILLOCALPATH VARCHAR, ZTITLE VARCHAR,
              ZVCARDNAME VARCHAR, ZVCARDSTRING VARCHAR, ZXMPPTHUMBPATH VARCHAR, ZMETADATA BLOB);
            CREATE TABLE ZWAGROUPMEMBER (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER DEFAULT 1, ZISACTIVE INTEGER DEFAULT 1,
              ZCHATSESSION INTEGER, ZCONTACTNAME VARCHAR, ZFIRSTNAME VARCHAR, ZMEMBERJID VARCHAR);
            CREATE TABLE ZWAMESSAGEINFO (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER DEFAULT 1, ZMESSAGE INTEGER, ZRECEIPTINFO BLOB);
            CREATE TABLE ZWAPROFILEPICTUREITEM (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER DEFAULT 1, ZREQUESTDATE TIMESTAMP, ZJID VARCHAR,
              ZPATH VARCHAR, ZPICTUREID VARCHAR);
            CREATE TABLE ZWAPROFILEPUSHNAME (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER DEFAULT 1, ZJID VARCHAR, ZPUSHNAME VARCHAR);
            CREATE TABLE Z_METADATA (Z_VERSION INTEGER PRIMARY KEY, Z_UUID VARCHAR(255), Z_PLIST BLOB);
            INSERT INTO Z_METADATA VALUES (1, 'SYNTH-WA-STORE-0001', NULL);
            """)
        contactsDB = try SQLiteDB(createAt: root + "/ContactsV2.sqlite")
        try contactsDB.execute("""
            CREATE TABLE ZWAADDRESSBOOKCONTACT (Z_PK INTEGER PRIMARY KEY, ZLID VARCHAR, ZWHATSAPPID VARCHAR, ZPHONENUMBER VARCHAR,
              ZFULLNAME VARCHAR, ZBUSINESSNAME VARCHAR);
            """)
        let lid = try SQLiteDB(createAt: root + "/LID.sqlite")
        try lid.execute("""
            CREATE TABLE ZWAZACCOUNT (Z_PK INTEGER PRIMARY KEY, ZIDENTIFIER VARCHAR, ZPHONENUMBER VARCHAR, ZDISPLAYNAME VARCHAR);
            INSERT INTO ZWAZACCOUNT (ZIDENTIFIER, ZPHONENUMBER) VALUES ('90000000000004@lid', '14155550104');
            """)
        let plist: [String: Any] = ["OwnJabberID": Self.ownPhone + "@s.whatsapp.net", "lid": Self.ownLID]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: root + "/Library/Preferences/group.net.whatsapp.WhatsApp.shared.plist"))
    }

    static func ref(_ d: Date) -> Double { d.timeIntervalSince1970 - AppleTime.referenceOffset }

    @discardableResult
    func session(_ jid: String, group: Bool = false, name: String?, unread: Int64 = 0) throws -> Int64 {
        _ = try db.query("INSERT INTO ZWACHATSESSION (ZSESSIONTYPE, ZCONTACTJID, ZPARTNERNAME, ZUNREADCOUNT) VALUES (?, ?, ?, ?)",
                         [.int(group ? 1 : 0), .text(jid), name.map { .text($0) } ?? .null, .int(unread)])
        return try db.scalarInt("SELECT last_insert_rowid()")!
    }

    @discardableResult
    func member(_ session: Int64, _ jid: String, name: String?, first: String? = nil) throws -> Int64 {
        _ = try db.query("INSERT INTO ZWAGROUPMEMBER (ZCHATSESSION, ZMEMBERJID, ZCONTACTNAME, ZFIRSTNAME) VALUES (?, ?, ?, ?)",
                         [.int(session), .text(jid), name.map { .text($0) } ?? .null, first.map { .text($0) } ?? .null])
        return try db.scalarInt("SELECT last_insert_rowid()")!
    }

    func person(_ jid: String, lid: String?, phone: String, name: String) throws {
        _ = try contactsDB.query("INSERT INTO ZWAADDRESSBOOKCONTACT (ZLID, ZWHATSAPPID, ZPHONENUMBER, ZFULLNAME) VALUES (?, ?, ?, ?)",
                                 [lid.map { .text($0) } ?? .null, .text(jid), .text(phone), .text(name)])
    }

    struct Msg {
        var text: String?
        var fromMe = false
        var type: Int64 = 0
        var member: Int64?
        var fromJID: String?
        var status: Int64 = 0
        var date = Date()
        var groupEvent: Int64?
        var media: Media?
        var receipt: Data?
    }

    struct Media {
        var mime = "image/jpeg"
        var size: Int64 = 1234
        var width: Double = 1600
        var height: Double = 1200
        var title: String?
        var thumb: Data?
        var meta: Data?
        /// The original, downloaded on the Mac, with its file extension.
        var local: (Data, String)?
        var url: String?
    }

    /// Adds a message and returns (Z_PK, stanza id). The chat's last message date follows it.
    @discardableResult
    func message(_ session: Int64, _ m: Msg) throws -> (pk: Int64, stanza: String) {
        sort += 1
        stanzaN += 1
        let stanza = String(format: "3EB0SYNTH%011d", stanzaN)
        _ = try db.query("""
            INSERT INTO ZWAMESSAGE (ZISFROMME, ZMESSAGESTATUS, ZMESSAGETYPE, ZGROUPEVENTTYPE, ZSORT, ZCHATSESSION, ZGROUPMEMBER, ZMESSAGEDATE,
              ZFROMJID, ZSTANZAID, ZTEXT) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.int(m.fromMe ? 1 : 0), .int(m.status), .int(m.type), m.groupEvent.map { .int($0) } ?? .null, .int(sort), .int(session),
                  m.member.map { .int($0) } ?? .null, .double(Self.ref(m.date)), m.fromJID.map { .text($0) } ?? .null, .text(stanza),
                  m.text.map { .text($0) } ?? .null])
        let pk = try db.scalarInt("SELECT last_insert_rowid()")!
        if let media = m.media {
            var thumbPath: String?
            if let t = media.thumb {
                thumbPath = "Media/120363000000000001@g.us/a/b/\(stanza).thumb"
                try t.write(to: URL(fileURLWithPath: root + "/Message/" + thumbPath!))
            }
            var localPath: String?
            if let (data, ext) = media.local {
                localPath = "Media/120363000000000001@g.us/a/b/\(stanza).\(ext)"
                try data.write(to: URL(fileURLWithPath: root + "/Message/" + localPath!))
            }
            // WhatsApp keeps the height in ZLATITUDE and the width in ZLONGITUDE.
            _ = try db.query("""
                INSERT INTO ZWAMEDIAITEM (ZMESSAGE, ZFILESIZE, ZLATITUDE, ZLONGITUDE, ZTITLE, ZVCARDSTRING, ZXMPPTHUMBPATH, ZMETADATA,
                  ZMEDIALOCALPATH, ZMEDIAURL)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [.int(pk), .int(media.size), .double(media.height), .double(media.width), media.title.map { .text($0) } ?? .null,
                      .text(media.mime), thumbPath.map { .text($0) } ?? .null, media.meta.map { .blob($0) } ?? .null,
                      localPath.map { .text($0) } ?? .null, media.url.map { .text($0) } ?? .null])
            let mid = try db.scalarInt("SELECT last_insert_rowid()")!
            _ = try db.query("UPDATE ZWAMESSAGE SET ZMEDIAITEM = ? WHERE Z_PK = ?", [.int(mid), .int(pk)])
        }
        if let r = m.receipt { try setReceipt(pk, r) }
        _ = try db.query("UPDATE ZWACHATSESSION SET ZLASTMESSAGEDATE = ?, Z_OPT = Z_OPT + 1 WHERE Z_PK = ?", [.double(Self.ref(m.date)), .int(session)])
        return (pk, stanza)
    }

    /// Sets a message's receipt info the way Core Data does: a new row or a bumped Z_OPT.
    func setReceipt(_ pk: Int64, _ blob: Data) throws {
        if let info = try db.scalarInt("SELECT ZMESSAGEINFO FROM ZWAMESSAGE WHERE Z_PK = ?", [.int(pk)]) {
            _ = try db.query("UPDATE ZWAMESSAGEINFO SET ZRECEIPTINFO = ?, Z_OPT = Z_OPT + 1 WHERE Z_PK = ?", [.blob(blob), .int(info)])
        } else {
            _ = try db.query("INSERT INTO ZWAMESSAGEINFO (ZMESSAGE, ZRECEIPTINFO) VALUES (?, ?)", [.int(pk), .blob(blob)])
            let info = try db.scalarInt("SELECT last_insert_rowid()")!
            _ = try db.query("UPDATE ZWAMESSAGE SET ZMESSAGEINFO = ? WHERE Z_PK = ?", [.int(info), .int(pk)])
        }
    }

    func picture(_ jid: String, _ data: Data) throws {
        let rel = "Media/Profile/\(abs(jid.hashValue % 100000))-1700000000"
        try data.write(to: URL(fileURLWithPath: root + "/" + rel + ".thumb"))
        _ = try db.query("INSERT INTO ZWAPROFILEPICTUREITEM (ZJID, ZPATH) VALUES (?, ?)", [.text(jid), .text(rel)])
    }

    func store(_ f: Fixture) throws -> WhatsAppStore {
        try XCTUnwrap(try WhatsAppStore(root: root, contacts: ContactBook(root: f.paths.addressBookRoot), caches: f.paths.caches))
    }

    /// A cast: Ada (in Contacts) on her phone number, Dot (WhatsApp contact behind an @lid), a
    /// group with both and someone known only by push name, and your own "Message yourself" chat.
    struct Cast {
        var ada = "14155550101@s.whatsapp.net"
        var dotLID = "90000000000002@lid"
        var eveLID = "90000000000003@lid"
        var gusLID = "90000000000004@lid"
        var group = "120363000000000001@g.us"
        var adaSession: Int64 = 0
        var dotSession: Int64 = 0
        var groupSession: Int64 = 0
        var selfSession: Int64 = 0
        var adaMember: Int64 = 0
        var dotMember: Int64 = 0
        var eveMember: Int64 = 0
        var gusMember: Int64 = 0
    }

    func cast() throws -> Cast {
        var c = Cast()
        try person("14155550177@s.whatsapp.net", lid: c.dotLID, phone: "14155550177", name: "Dot Sample")
        _ = try db.query("INSERT INTO ZWAPROFILEPUSHNAME (ZJID, ZPUSHNAME) VALUES (?, 'Evie')", [.text(c.eveLID)])
        c.adaSession = try session(c.ada, name: "Ada E.")
        c.dotSession = try session(c.dotLID, name: "Dot Sample")
        c.groupSession = try session(c.group, group: true, name: "Lisbon trip", unread: 2)
        c.selfSession = try session(Self.ownLID, name: "My notes")
        c.adaMember = try member(c.groupSession, c.ada, name: "Ada E.")
        c.dotMember = try member(c.groupSession, c.dotLID, name: nil)
        c.eveMember = try member(c.groupSession, c.eveLID, name: nil)
        c.gusMember = try member(c.groupSession, c.gusLID, name: nil, first: "Gus")
        try member(c.groupSession, Self.ownLID, name: nil)
        return c
    }
}

final class WhatsAppTests: XCTestCase {
    func testChatsMessagesPeopleMediaReactionsAndReplies() throws {
        let f = try Fixture()
        try f.standardCast()
        let wa = try WAFixture(f)
        let c = try wa.cast()
        let t0 = Date().addingTimeInterval(-3600)
        let first = try wa.message(c.groupSession, .init(text: "which weekend works for everyone?", member: c.dotMember, fromJID: c.group, date: t0))
        try wa.message(c.groupSession, .init(text: "the 14th", fromMe: true, status: 8, date: t0.addingTimeInterval(60)))
        try wa.message(c.groupSession, .init(text: "flights are booked!", member: c.adaMember, fromJID: c.group, date: t0.addingTimeInterval(120),
                                             media: .init(meta: PB.quote(stanza: first.stanza, sender: c.dotLID, text: "which weekend works for everyone?")),
                                             receipt: PB.reactions([(c.eveLID, "🎉", 1_790_000_000_000), (nil, "❤️", 1_790_000_100_000), (c.dotLID, "", 1_790_000_200_000)])))
        try wa.message(c.groupSession, .init(text: nil, type: 1, member: c.eveMember, fromJID: c.group, date: t0.addingTimeInterval(180),
                                             media: .init(title: "view from the hill", thumb: Fixture.fakeJPEG("wa-thumb"))))
        try wa.message(c.groupSession, .init(text: nil, type: 14, member: c.dotMember, fromJID: c.group, date: t0.addingTimeInterval(240)))
        try wa.message(c.groupSession, .init(text: c.eveLID, type: 6, date: t0.addingTimeInterval(250), groupEvent: 2))
        try wa.message(c.groupSession, .init(text: "Messages are end-to-end encrypted", type: 10, date: t0.addingTimeInterval(260)))
        let s = try wa.store(f)

        let (chats, more) = try s.chatsDated(limit: 10, before: nil)
        XCTAssertFalse(more)
        XCTAssertEqual(chats.count, 1, "chats without messages stay out of the list")
        let g = chats[0].0
        XCTAssertEqual(g["chat"]?.string, "whatsapp:120363000000000001@g.us")
        XCTAssertEqual(g["service"]?.string, "WhatsApp")
        XCTAssertEqual(g["is_group"]?.bool, true)
        XCTAssertEqual(g["name"]?.string, "Lisbon trip")
        XCTAssertEqual(g["unread"]?.int, 2)
        let names = (g["participants"]?.array ?? []).compactMap { $0["name"]?.string }
        XCTAssertEqual(names, ["Ada Example", "Dot Sample", "~Evie", "Gus"], "Contacts first, then WhatsApp's names; never yourself")
        XCTAssertEqual(g["participants"]?[3]?["handle"]?.string, "+14155550104", "LID.sqlite knows the number behind an @lid id")
        XCTAssertEqual(g["participants"]?[0]?["handle"]?.string, "+14155550101")
        XCTAssertEqual(g["participants"]?[1]?["handle"]?.string, "+14155550177", "an @lid id resolves to its number")
        XCTAssertEqual(g["participants"]?[2]?["contact_id"]?.string, "whatsapp:90000000000003@lid")
        XCTAssertEqual(g["last_message"]?["kind"]?.string, "group_event", "the encryption notice is bookkeeping")

        let (page, pmore) = try s.messagesPage(chat: "whatsapp:120363000000000001@g.us", beforeRowID: nil, limit: 50)
        XCTAssertFalse(pmore)
        XCTAssertEqual(page.count, 6)
        XCTAssertEqual(page.map { $0["rowid"]?.int ?? 0 }, (1...6).map { WhatsAppID.rowidBase + Int64($0) })
        XCTAssertEqual(page[0]["guid"]?.string, "whatsapp:" + first.stanza)
        XCTAssertEqual(page[0]["sender"]?["name"]?.string, "Dot Sample")
        XCTAssertEqual(page[0]["service"]?.string, "WhatsApp")
        XCTAssertEqual(page[1]["from_me"]?.bool, true)
        XCTAssertNotNil(page[1]["read"]?.string, "status 8 is read")
        XCTAssertEqual(page[2]["reply_to"]?["guid"]?.string, "whatsapp:" + first.stanza)
        let reactions = page[2]["reactions"]?.array ?? []
        XCTAssertEqual(reactions.count, 2, "an empty emoji is a reaction taken back")
        XCTAssertEqual(reactions[0]["emoji"]?.string, "🎉")
        XCTAssertEqual(reactions[0]["sender"]?["name"]?.string, "~Evie")
        XCTAssertEqual(reactions[1]["from_me"]?.bool, true)
        let photo = page[3]
        XCTAssertEqual(photo["parts"]?[0]?["attachment"]?["mime"]?.string, "image/jpeg")
        XCTAssertEqual(photo["parts"]?[0]?["attachment"]?["available"]?.bool, false)
        XCTAssertEqual(photo["parts"]?[0]?["attachment"]?["width"]?.int, 1600)
        XCTAssertEqual(photo["parts"]?[0]?["attachment"]?["height"]?.int, 1200)
        XCTAssertEqual(photo["parts"]?[0]?["attachment"]?["thumb"]?.bool, true, "WhatsApp's preview stands in")
        XCTAssertEqual(photo["parts"]?[1]?["text"]?.string, "view from the hill")
        XCTAssertEqual(page[4]["kind"]?.string, "unsent_notice")
        XCTAssertEqual(page[5]["group_event"]?["text"]?.string, "~Evie joined")

        // Paging back by rowid.
        let (older, omore) = try s.messagesPage(chat: "whatsapp:120363000000000001@g.us", beforeRowID: WhatsAppID.rowidBase + 3, limit: 1)
        XCTAssertTrue(omore)
        XCTAssertEqual(older.first?["rowid"]?.int, WhatsAppID.rowidBase + 2)

        // The thumbnail stands in until the photo is downloaded; the original isn't there.
        let aguid = try XCTUnwrap(photo["parts"]?[0]?["attachment"]?["guid"]?.string)
        XCTAssertTrue(aguid.hasPrefix("whatsapp:att:"))
        let thumb = try s.attachmentFile(guid: aguid, variant: "thumb")
        XCTAssertEqual(FileManager.default.contents(atPath: thumb.path), Fixture.fakeJPEG("wa-thumb"))
        XCTAssertThrowsError(try s.attachmentFile(guid: aguid, variant: "original")) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "not_found")
        }

        // Search: text and captions, accent- and case-insensitive.
        XCTAssertEqual(try s.searchDated(query: "FLIGHTS", chat: nil, limit: 10).count, 1)
        XCTAssertEqual(try s.searchDated(query: "hill", chat: "whatsapp:120363000000000001@g.us", limit: 10).count, 1)
    }

    func testLinksDocumentsAndPreviews() throws {
        let f = try Fixture()
        try f.standardCast()
        let wa = try WAFixture(f)
        let c = try wa.cast()
        let t0 = Date().addingTimeInterval(-3600)
        let url = "https://example.com/trail-guide"
        // A link WhatsApp made a preview for: URL (1), description (3); its image is the thumb.
        let link = try wa.message(c.adaSession, .init(text: url, type: 7, date: t0,
                                                      media: .init(mime: "", title: "Trail guide", thumb: Fixture.fakeJPEG("wa-link"),
                                                                   meta: PB.str(1, url) + PB.str(3, "Every loop around the lake"), url: url)))
        try wa.message(c.adaSession, .init(text: "see https://www.example.org/plan.pdf.", type: 7, date: t0.addingTimeInterval(10),
                                           media: .init(mime: "", title: "", meta: PB.str(1, "https://www.example.org/plan.pdf"))))
        // A bare link WhatsApp sent without a preview.
        try wa.message(c.adaSession, .init(text: "https://example.net/menu", fromMe: true, status: 6, date: t0.addingTimeInterval(20),
                                           media: .init(mime: "", meta: Data([0xA2, 0x04, 0x00]))))
        try wa.message(c.adaSession, .init(text: "no link here", date: t0.addingTimeInterval(25)))
        // A document on the Mac with its first page as WhatsApp's preview, and one without either.
        let doc = try wa.message(c.adaSession, .init(text: "Itinerary.pdf", fromMe: true, type: 8, status: 6, date: t0.addingTimeInterval(30),
                                                     media: .init(mime: "application/pdf", size: 4321, width: 0, height: 0,
                                                                  thumb: Fixture.fakeJPEG("wa-page"), local: (Data("%PDF-1.3 synthetic".utf8), "pdf"))))
        let bare = try wa.message(c.adaSession, .init(text: "Notes.txt", type: 8, date: t0.addingTimeInterval(40),
                                                      media: .init(mime: "text/plain", size: 27, width: 0, height: 0)))
        // A portrait video known only by its preview, and a photo downloaded on the Mac.
        try wa.message(c.adaSession, .init(type: 2, date: t0.addingTimeInterval(50),
                                           media: .init(mime: "video/mp4", width: 480, height: 848, thumb: Fixture.fakeJPEG("wa-video"))))
        let photo = try wa.message(c.adaSession, .init(type: 1, date: t0.addingTimeInterval(60),
                                                       media: .init(local: (Fixture.fakeJPEG("wa-photo"), "jpg"))))
        let s = try wa.store(f)
        let (page, _) = try s.messagesPage(chat: "whatsapp:14155550101@s.whatsapp.net", beforeRowID: nil, limit: 50)
        XCTAssertEqual(page.count, 8)

        let lp = try XCTUnwrap(page[0]["link_preview"])
        XCTAssertEqual(lp["url"]?.string, url)
        XCTAssertEqual(lp["title"]?.string, "Trail guide")
        XCTAssertEqual(lp["site"]?.string, "example.com")
        XCTAssertEqual(lp["summary"]?.string, "Every loop around the lake")
        XCTAssertEqual(lp["image"]?.string, "whatsapp:att:" + link.stanza)
        XCTAssertEqual(page[0]["parts"]?.array?.count, 1, "the preview's image is no part of its own")
        let linkImage = try s.attachmentFile(guid: "whatsapp:att:" + link.stanza, variant: "thumb")
        XCTAssertEqual(FileManager.default.contents(atPath: linkImage.path), Fixture.fakeJPEG("wa-link"))

        XCTAssertEqual(page[1]["link_preview"]?["url"]?.string, "https://www.example.org/plan.pdf", "trailing punctuation isn't the link's")
        XCTAssertEqual(page[1]["link_preview"]?["site"]?.string, "example.org")
        XCTAssertEqual(page[1]["link_preview"]?["title"], .null)
        XCTAssertEqual(page[1]["link_preview"]?["image"], .null)

        XCTAssertEqual(page[2]["link_preview"]?["url"]?.string, "https://example.net/menu", "a bare link still gets a card")
        XCTAssertEqual(page[2]["link_preview"]?["site"]?.string, "example.net")
        XCTAssertEqual(page[2]["link_preview"]?["title"], .null)
        XCTAssertEqual(page[3]["link_preview"], .null)

        let d = try XCTUnwrap(page[4]["parts"]?[0]?["attachment"])
        XCTAssertEqual(d["name"]?.string, "Itinerary.pdf")
        XCTAssertEqual(d["mime"]?.string, "application/pdf")
        XCTAssertEqual(d["available"]?.bool, true)
        XCTAssertEqual(d["thumb"]?.bool, true)
        XCTAssertEqual(d["width"], .null)
        let dguid = "whatsapp:att:" + doc.stanza
        XCTAssertEqual(FileManager.default.contents(atPath: try s.attachmentFile(guid: dguid, variant: "thumb").path), Fixture.fakeJPEG("wa-page"),
                       "a document's thumb is WhatsApp's picture of its first page")
        XCTAssertEqual(FileManager.default.contents(atPath: try s.attachmentFile(guid: dguid, variant: "original").path), Data("%PDF-1.3 synthetic".utf8))

        let n = try XCTUnwrap(page[5]["parts"]?[0]?["attachment"])
        XCTAssertEqual(n["thumb"]?.bool, false)
        XCTAssertEqual(n["available"]?.bool, false)
        XCTAssertThrowsError(try s.attachmentFile(guid: "whatsapp:att:" + bare.stanza, variant: "thumb"))

        let v = try XCTUnwrap(page[6]["parts"]?[0]?["attachment"])
        XCTAssertEqual(v["width"]?.int, 480)
        XCTAssertEqual(v["height"]?.int, 848, "portrait: ZLATITUDE is the height")
        XCTAssertEqual(v["thumb"]?.bool, true)
        XCTAssertEqual(v["available"]?.bool, false)

        let p = try XCTUnwrap(page[7]["parts"]?[0]?["attachment"])
        XCTAssertEqual(p["available"]?.bool, true)
        XCTAssertEqual(p["thumb"]?.bool, true)
        let original = try s.attachmentFile(guid: "whatsapp:att:" + photo.stanza, variant: "original")
        XCTAssertEqual(FileManager.default.contents(atPath: original.path), Fixture.fakeJPEG("wa-photo"))
    }

    func testSelfChatAndPictures() throws {
        let f = try Fixture()
        try f.standardCast()
        let wa = try WAFixture(f)
        let c = try wa.cast()
        try wa.message(c.selfSession, .init(text: "note to self", fromMe: true, status: 8))
        try wa.message(c.dotSession, .init(text: "hi", fromJID: c.dotLID))
        try wa.picture(c.dotLID, Fixture.fakeJPEG("dot-pic"))
        let s = try wa.store(f)
        XCTAssertEqual(s.ownJIDs, ["14155550100@s.whatsapp.net", WAFixture.ownLID])
        let me = try XCTUnwrap(try s.chat(id: "whatsapp:" + WAFixture.ownLID))
        XCTAssertEqual(me["name"]?.string, "My notes (You)")
        XCTAssertTrue(s.isSelf(chat: "whatsapp:" + WAFixture.ownLID))
        let target = try s.sendTarget(chat: "whatsapp:" + WAFixture.ownLID)
        XCTAssertTrue(target.isSelf)
        XCTAssertEqual(target.phone, "+14155550100")
        let dot = try XCTUnwrap(try s.chat(id: "whatsapp:" + c.dotLID))
        XCTAssertEqual(dot["photo"]?["kind"]?.string, "contact")
        XCTAssertEqual(dot["participants"]?[0]?["photo_hash"]?.string, dot["photo"]?["hash"]?.string)
        XCTAssertEqual(s.picture(jid: c.dotLID)?.0, Fixture.fakeJPEG("dot-pic"))
        XCTAssertEqual(try s.sendTarget(chat: "whatsapp:" + c.dotLID).phone, "+14155550177")
        // A group opens by its name in WhatsApp's chat list.
        let g = try s.sendTarget(chat: "whatsapp:" + c.group)
        XCTAssertEqual(g.group, "Lisbon trip")
        XCTAssertNil(g.phone)
        XCTAssertEqual(WhatsAppTarget(json: g.json), g)
        XCTAssertNil(WhatsAppTarget(json: .object([("self", .bool(true))])), "a target needs a phone or a group")
    }

    func testGroupTargetsMustBeFindable() throws {
        let f = try Fixture()
        try f.standardCast()
        let wa = try WAFixture(f)
        let c = try wa.cast()
        // Another chat with the same name: the list can't tell them apart.
        let twin = try wa.session("120363000000000002@g.us", group: true, name: "Lisbon trip")
        try wa.message(twin, .init(text: "hello", fromJID: "120363000000000002@g.us"))
        XCTAssertThrowsError(try wa.store(f).sendTarget(chat: "whatsapp:" + c.group)) { e in
            XCTAssertEqual((e as? BanterError)?.reason, "ambiguous")
        }
        let unnamed = try wa.session("120363000000000003@g.us", group: true, name: nil)
        try wa.message(unnamed, .init(text: "hello", fromJID: "120363000000000003@g.us"))
        XCTAssertThrowsError(try wa.store(f).sendTarget(chat: "whatsapp:120363000000000003@g.us")) { e in
            XCTAssertEqual((e as? BanterError)?.reason, "not_built")
        }
    }

    func testProtoReader() {
        let blob = PB.reactions([("90000000000009@lid", "👍", 5)])
        let top = Proto.fields(blob)
        XCTAssertNotNil(top)
        XCTAssertEqual(Proto.all(top!, 7).count, 1)
        XCTAssertNil(Proto.fields(Data([0x0A, 0x05, 0x01])), "a length past the end isn't a message")
        XCTAssertEqual(WhatsAppID.jid(chat: "whatsapp:1@g.us"), "1@g.us")
        XCTAssertNil(WhatsAppID.jid(chat: "whatsapp:3EB0ABC"))
        XCTAssertEqual(WhatsAppID.stanza(message: "whatsapp:3EB0ABC"), "3EB0ABC")
        XCTAssertEqual(WhatsAppID.stanza(attachment: "whatsapp:att:3EB0ABC"), "3EB0ABC")
        XCTAssertNil(WhatsAppID.jid(chat: "any;-;+14155550101"))
    }

    func testOwnReactionFromThisMacWins() throws {
        let f = try Fixture()
        try f.standardCast()
        let wa = try WAFixture(f)
        let c = try wa.cast()
        let m = try wa.message(c.dotSession, .init(text: "dinner at 8?", fromJID: c.dotLID,
                                                   receipt: PB.mine("😂", ms: 2_000, others: [(c.dotLID, "👍", 1_000), (nil, "❤️", 1_500)])))
        let s = try wa.store(f)
        let r = try XCTUnwrap(try s.message(guid: "whatsapp:" + m.stanza)?["reactions"]?.array)
        XCTAssertEqual(r.compactMap { $0["emoji"]?.string }, ["👍", "😂"], "the reaction from this Mac replaces the one relayed earlier")
        XCTAssertEqual(r.compactMap { $0["from_me"]?.bool }, [false, true])
        XCTAssertEqual(try s.myReaction(guid: "whatsapp:" + m.stanza), "😂")
        try wa.setReceipt(m.pk, PB.mine(nil, ms: 3_000, others: [(c.dotLID, "👍", 1_000), (nil, "❤️", 1_500)]))
        XCTAssertNil(try wa.store(f).myReaction(guid: "whatsapp:" + m.stanza), "taken back")
    }

    func testMessageRefHints() throws {
        let f = try Fixture()
        try f.standardCast()
        let wa = try WAFixture(f)
        let c = try wa.cast()
        let a = try wa.message(c.dotSession, .init(text: "ok", fromJID: c.dotLID))
        try wa.message(c.dotSession, .init(text: "ok", fromMe: true))
        try wa.message(c.dotSession, .init(text: "ok", fromJID: c.dotLID))
        let photo = try wa.message(c.dotSession, .init(text: nil, type: 1, fromJID: c.dotLID, media: .init(title: "the view")))
        let s = try wa.store(f)
        let ref = try s.messageRef(guid: "whatsapp:" + a.stanza)
        XCTAssertEqual(ref.chat, "whatsapp:" + c.dotLID)
        XCTAssertEqual(ref.hint, WhatsAppHint(fromMe: false, text: "ok", kind: "text", fromEnd: 1), "one later \"ok\" from them; yours doesn't count")
        XCTAssertEqual(try s.messageRef(guid: "whatsapp:" + photo.stanza).hint, WhatsAppHint(fromMe: false, text: "the view", kind: "image"))
        XCTAssertEqual(WhatsAppHint(json: ref.hint.json), ref.hint)
        XCTAssertThrowsError(try s.messageRef(guid: "whatsapp:nope"))
    }

    func testCapabilities() {
        var s = WriteTests.unlocked
        XCTAssertEqual(Capability.compute(s, richBuilt: true, whatsAppBuilt: true)["whatsapp.send.text"], "whatsapp_down")
        s.whatsAppRunning = true
        let caps = Capability.compute(s, richBuilt: true, whatsAppBuilt: true)
        XCTAssertEqual(caps["whatsapp.send.text"], "ok")
        XCTAssertEqual(caps["whatsapp.react"], "ok")
        XCTAssertEqual(caps["whatsapp.reply"], "ok")
        XCTAssertEqual(caps["whatsapp.chat.markRead"], "ok")
        XCTAssertEqual(caps["whatsapp.edit"], "not_built")
        s.screenLocked = true
        XCTAssertEqual(Capability.compute(s, richBuilt: true, whatsAppBuilt: true)["whatsapp.send.text"], "locked")
        s.accessibilityTrusted = false
        XCTAssertEqual(Capability.compute(s, richBuilt: true, whatsAppBuilt: true)["whatsapp.send.text"], "no_grant")
        XCTAssertEqual(Capability.compute(s, richBuilt: true)["whatsapp.send.text"], "not_built")
    }
}

/// Stands in for WhatsApp: "sending" writes the from-me row WhatsApp would write.
final class FakeWhatsApp: WhatsAppDriver {
    let wa: WAFixture
    let session: Int64
    var groupSession: Int64?
    var sent: [(String, Bool, String)] = []
    var dryRuns: [WhatsAppTarget] = []
    var reacted: [(WhatsAppHint, String, Bool)] = []
    var onReact: (WhatsAppHint, String, Bool) throws -> Void = { _, _, _ in }
    var onReply: (WhatsAppHint, String) throws -> Void = { _, _ in }
    var onMarkRead: (WhatsAppTarget) throws -> Void = { _ in }
    func react(_ target: WhatsAppTarget, hint: WhatsAppHint, emoji: String, remove: Bool) throws {
        reacted.append((hint, emoji, remove))
        try onReact(hint, emoji, remove)
    }
    func reply(_ target: WhatsAppTarget, hint: WhatsAppHint, text: String) throws { try onReply(hint, text) }
    var files: [(WhatsAppTarget, String, Bool)] = []
    var onSendFile: (WhatsAppTarget, String) throws -> Void = { _, _ in }
    func sendFile(_ target: WhatsAppTarget, path: String, dryRun: Bool) throws {
        files.append((target, path, dryRun))
        if !dryRun { try onSendFile(target, path) }
    }
    func markRead(_ target: WhatsAppTarget) throws { try onMarkRead(target) }
    init(_ wa: WAFixture, session: Int64, groupSession: Int64? = nil) { self.wa = wa; self.session = session; self.groupSession = groupSession }
    var isBuilt: Bool { true }
    func sendText(_ t: WhatsAppTarget, text: String, dryRun: Bool) throws {
        if dryRun { dryRuns.append(t); return }
        sent.append((t.phone ?? t.group ?? "", t.isSelf, text))
        try wa.message(t.group != nil ? (groupSession ?? session) : session, .init(text: text, fromMe: true, status: 1))
    }
}

final class LastReactionTests: XCTestCase {
    /// A reaction puts its chat on top, as in Messages and WhatsApp: the chat carries its newest
    /// reaction and the later of that and its last message as last_activity.
    func testAReactionIsTheChatsLastActivity() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let wa = try WAFixture(f)
        let w = try wa.cast()
        let now = Date()
        func ago(_ s: Double) -> Int64 { AppleTime.chatDBValue(from: now.addingTimeInterval(-s)) }
        let mine = try f.message(c.adaChat, .init(text: "dinner at 8?", fromMe: true, date: ago(3 * 3600)))
        try f.message(c.benChat, .init(text: "see you there", sender: c.ben, date: ago(3600)))
        try f.message(c.adaChat, .init(sender: c.ada, date: ago(600), assocGUID: "p:0/\(mine.guid)", assocType: 2000))
        // WhatsApp: a message from two days ago that Dot reacted to a minute ago.
        let old = try wa.message(w.dotSession, .init(text: "the cabin photos", fromMe: true, date: now.addingTimeInterval(-2 * 86400)))
        let reactedAt = UInt64((now.timeIntervalSince1970 - 60) * 1000)
        try wa.setReceipt(old.pk, PB.reactions([(w.dotLID, "😂", reactedAt)]))
        try wa.message(w.groupSession, .init(text: "flights booked", member: w.adaMember, fromJID: w.group, date: now.addingTimeInterval(-1800)))

        let store = try f.store()
        let ada = try XCTUnwrap(try store.chat(guid: c.adaChat))
        XCTAssertEqual(ada["last_reaction"]?["kind"]?.string, "love")
        XCTAssertEqual(ada["last_reaction"]?["from_me"]?.bool, false)
        XCTAssertEqual(ada["last_reaction"]?["message"]?["guid"]?.string, mine.guid)
        XCTAssertEqual(ada["last_reaction"]?["message"]?["text"]?.string, "dinner at 8?")
        XCTAssertEqual(ada["last_activity"]?.string, ada["last_reaction"]?["at"]?.string)
        XCTAssertGreaterThan(ada["last_activity"]?.string ?? "", ada["last_message"]?["sent"]?.string ?? "")
        let ben = try XCTUnwrap(try store.chat(guid: c.benChat))
        XCTAssertTrue(ben["last_reaction"]?.isNull ?? false)
        XCTAssertEqual(ben["last_activity"]?.string, ben["last_message"]?["sent"]?.string)

        let s = try wa.store(f)
        let dot = try XCTUnwrap(try s.chat(id: "whatsapp:" + w.dotLID))
        XCTAssertEqual(dot["last_reaction"]?["emoji"]?.string, "😂")
        XCTAssertEqual(dot["last_reaction"]?["message"]?["text"]?.string, "the cabin photos")
        XCTAssertEqual(dot["last_reaction"]?["message"]?["from_me"]?.bool, true)
        XCTAssertEqual(dot["last_activity"]?.string, dot["last_reaction"]?["at"]?.string)

        // The list: Dot's reaction (a minute ago) first, then Ada's (ten minutes), then the
        // WhatsApp group's message (half an hour), then Ben's (an hour).
        let out = Captured()
        let server = Server(paths: f.paths, out: out.writer)
        for (id, method, params) in [(Int64(1), "hello", JSON.object([("protocol", .int(1))])), (2, "chats.list", .object([("limit", .int(10))]))] {
            server.handleLine(JSON.object([("jsonrpc", .string("2.0")), ("id", .int(id)), ("method", .string(method)), ("params", params)]).serialized())
        }
        let chats = try XCTUnwrap(out.response(2)?["result"]?["chats"]?.array).compactMap { $0["chat"]?.string }
        XCTAssertEqual(Array(chats.prefix(4)), ["whatsapp:" + w.dotLID, c.adaChat, "whatsapp:" + w.group, c.benChat])

        // Taken back: no last reaction.
        try f.message(c.adaChat, .init(sender: c.ada, date: ago(300), assocGUID: "p:0/\(mine.guid)", assocType: 3000))
        XCTAssertTrue(try f.store().chat(guid: c.adaChat)?["last_reaction"]?.isNull ?? false)
    }
}

final class WhatsAppMCPTests: XCTestCase {
    func tool(_ m: MCPServer, _ name: String, _ args: [(String, JSON)]) throws -> JSON {
        let line = JSON.object([("jsonrpc", .string("2.0")), ("id", .int(9)), ("method", .string("tools/call")),
                                ("params", .object([("name", .string(name)), ("arguments", .object(args))]))]).serialized()
        let r = try XCTUnwrap(m.handle(line)?["result"])
        let text = r["content"]?[0]?["text"]?.string ?? ""
        if r["isError"]?.bool == true { return .object([("error", .string(text))]) }
        return (try? JSON.parse(text)) ?? .string(text)
    }

    func texts(_ j: JSON) -> [String?] { j["messages"]?.array?.map { $0["text"]?.string } ?? [] }

    /// What the old WhatsApp MCP offered: filters by sender and time, paging, the conversation
    /// around a hit, and WhatsApp people who aren't in Contacts.
    func testSearchFiltersContextAndWhatsAppPeople() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let wa = try WAFixture(f)
        let w = try wa.cast()
        let now = Date()
        func ago(_ days: Double) -> Int64 { AppleTime.chatDBValue(from: now.addingTimeInterval(-days * 86400)) }
        try f.message(c.adaChat, .init(text: "one", sender: c.ada, date: ago(5)))
        let mid = try f.message(c.adaChat, .init(text: "two cabin", fromMe: true, date: ago(4)))
        try f.message(c.adaChat, .init(text: "three", sender: c.ada, date: ago(3)))
        try f.message(c.group, .init(text: "cabin snacks", sender: c.cleo, date: ago(2)))
        try wa.message(w.groupSession, .init(text: "cabin sauna", member: w.adaMember, fromJID: w.group, date: now.addingTimeInterval(-86400)))
        let dot = try wa.message(w.dotSession, .init(text: "hello from dot", fromJID: w.dotLID, date: now.addingTimeInterval(-3600)))
        let m = MCPServer(paths: f.paths, out: LineWriter { _ in })

        // By sender, across both services: Ada's Contacts number is her WhatsApp number.
        XCTAssertEqual(texts(try tool(m, "search_messages", [("from", .string("Ada"))])), ["cabin sauna", "three", "one"])
        XCTAssertEqual(texts(try tool(m, "search_messages", [("from", .string("(415) 555-0101")), ("service", .string("messages"))])), ["three", "one"])
        XCTAssertEqual(texts(try tool(m, "search_messages", [("from", .string("me"))])), ["two cabin"])
        XCTAssertEqual(texts(try tool(m, "search_messages", [("from", .string("Dot"))])), ["hello from dot"])
        // By time, and text within a window.
        XCTAssertEqual(texts(try tool(m, "search_messages", [("after", .string(AppleTime.iso(now.addingTimeInterval(-2.5 * 86400))!))])),
                       ["hello from dot", "cabin sauna", "cabin snacks"])
        XCTAssertEqual(texts(try tool(m, "search_messages", [("query", .string("cabin")), ("before", .string(AppleTime.iso(now.addingTimeInterval(-1.5 * 86400))!))])),
                       ["cabin snacks", "two cabin"])
        // Paging.
        let p2 = try tool(m, "search_messages", [("query", .string("cabin")), ("limit", .int(1)), ("offset", .int(1))])
        XCTAssertEqual(texts(p2), ["cabin snacks"])
        XCTAssertEqual(p2["more"]?.bool, true)
        XCTAssertEqual(try tool(m, "search_messages", [("query", .string("cabin")), ("offset", .int(2))])["more"]?.bool, false)
        XCTAssertNotNil(try tool(m, "search_messages", [])["error"])
        XCTAssertNotNil(try tool(m, "search_messages", [("after", .string("last tuesday"))])["error"])
        XCTAssertEqual(try tool(m, "search_messages", [("from", .string("nobody at all"))])["error"]?.string?.hasPrefix("not_found"), true)

        // The conversation around a message, on both services.
        let around = try tool(m, "read_chat", [("around", .string(mid.guid)), ("context", .int(1))])
        XCTAssertEqual(texts(around), ["one", "two cabin", "three"])
        XCTAssertEqual(around["chat"]?.string, c.adaChat)
        let waAround = try tool(m, "read_chat", [("around", .string(WhatsAppID.message(dot.stanza)))])
        XCTAssertEqual(texts(waAround), ["hello from dot"])
        XCTAssertEqual(waAround["service"]?.string, "WhatsApp")

        // A person by name or number: their Messages chat, else their WhatsApp chat.
        XCTAssertEqual(try tool(m, "read_chat", [("with", .string("Dot"))])["chat"]?.string, "whatsapp:" + w.dotLID)
        XCTAssertEqual(try tool(m, "read_chat", [("with", .string("Ada"))])["chat"]?.string, c.adaChat)
        XCTAssertEqual(try tool(m, "read_chat", [("with", .string("Ada")), ("service", .string("whatsapp"))])["chat"]?.string, "whatsapp:" + w.ada)
        XCTAssertEqual(try tool(m, "read_chat", [("with", .string("+1 415 555 0177")), ("service", .string("whatsapp"))])["chat"]?.string, "whatsapp:" + w.dotLID)

        // find_contact: Contacts with their WhatsApp chats too, and WhatsApp-only people.
        let ada = try tool(m, "find_contact", [("query", .string("ada"))])
        XCTAssertEqual(ada["contacts"]?[0]?["chats"]?.array, [.string(c.adaChat), .string("whatsapp:" + w.ada)])
        let dotFound = try tool(m, "find_contact", [("query", .string("dot"))])
        XCTAssertEqual(dotFound["contacts"]?.array?.count, 1)
        XCTAssertEqual(dotFound["contacts"]?[0]?["chats"]?.array, [.string("whatsapp:" + w.dotLID)])
        XCTAssertEqual(dotFound["contacts"]?[0]?["handles"]?.array, [.string("+14155550177")])

        // Chats by service.
        let waChats = try tool(m, "list_chats", [("service", .string("whatsapp"))])["chats"]?.array ?? []
        XCTAssertFalse(waChats.isEmpty)
        XCTAssertTrue(waChats.allSatisfy { $0["service"]?.string == "WhatsApp" })
        XCTAssertTrue((try tool(m, "list_chats", [("service", .string("messages"))])["chats"]?.array ?? []).allSatisfy { $0["service"]?.string != "WhatsApp" })

        // WhatsApp sends go to one existing chat.
        XCTAssertEqual(try tool(m, "send_message", [("to", .string("Ada, Dot")), ("text", .string("hi")), ("service", .string("whatsapp"))])["error"]?.string?.hasPrefix("bad_request"), true)
    }
}

final class WhatsAppServeTests: XCTestCase {
    func request(_ s: Server, _ id: Int64, _ method: String, _ params: JSON) {
        s.handleLine(JSON.object([("jsonrpc", .string("2.0")), ("id", .int(id)), ("method", .string(method)), ("params", params)]).serialized())
    }

    func testListMergesBothStoresAndSearchCoversBoth() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let wa = try WAFixture(f)
        let w = try wa.cast()
        let now = Date()
        // Messages: Ada's chat has the newest activity of all; the group an older message.
        try f.message(c.group, .init(text: "who's bringing the cooler", sender: c.ada, date: AppleTime.chatDBValue(from: now.addingTimeInterval(-7200))))
        try f.message(c.adaChat, .init(text: "sending the cabin link", sender: c.ada, date: AppleTime.chatDBValue(from: now.addingTimeInterval(-60))))
        // WhatsApp: the group in between, Dot's chat oldest.
        try wa.message(w.groupSession, .init(text: "the cabin has a sauna", member: w.adaMember, fromJID: w.group, date: now.addingTimeInterval(-600)))
        try wa.message(w.dotSession, .init(text: "see you at the cabin", fromJID: w.dotLID, date: now.addingTimeInterval(-86400)))
        let out = Captured()
        let s = Server(paths: f.paths, out: out.writer)

        request(s, 1, "hello", .object([("protocol", .int(1))]))
        let hello = try XCTUnwrap(out.response(1)?["result"])
        XCTAssertNotNil(hello["whatsapp"]?["synced"]?.string)
        XCTAssertEqual(hello["capabilities"]?["whatsapp.send.text"]?.string, "agent_down")

        request(s, 2, "chats.list", .object([("limit", .int(10))]))
        let chats = try XCTUnwrap(out.response(2)?["result"]?["chats"]?.array)
        XCTAssertEqual(chats.compactMap { $0["chat"]?.string },
                       [c.adaChat, "whatsapp:" + w.group, c.group, "whatsapp:" + w.dotLID])
        XCTAssertEqual(chats.compactMap { $0["service"]?.string }, ["iMessage", "WhatsApp", "iMessage", "WhatsApp"])

        // Paging: two at a time, then the rest from where the first page ended.
        request(s, 3, "chats.list", .object([("limit", .int(2))]))
        let p1 = try XCTUnwrap(out.response(3)?["result"])
        XCTAssertEqual(p1["more"]?.bool, true)
        XCTAssertEqual(p1["chats"]?.array?.count, 2)

        request(s, 4, "messages.search", .object([("query", .string("cabin")), ("limit", .int(10))]))
        let hits = try XCTUnwrap(out.response(4)?["result"]?["messages"]?.array)
        XCTAssertEqual(hits.compactMap { $0["service"]?.string }, ["iMessage", "WhatsApp", "WhatsApp"], "newest first, both stores")

        request(s, 5, "messages.page", .object([("chat", .string("whatsapp:" + w.group)), ("limit", .int(10))]))
        XCTAssertEqual(out.response(5)?["result"]?["messages"]?[0]?["parts"]?[0]?["text"]?.string, "the cabin has a sauna")

        request(s, 6, "edit", .object([("guid", .string("whatsapp:x")), ("text", .string("x")), ("client_id", .string("c-1"))]))
        XCTAssertEqual(out.response(6)?["error"]?["data"]?["reason"]?.string, "not_built")

        request(s, 7, "messages.page", .object([("chat", .string("whatsapp:nobody@s.whatsapp.net"))]))
        XCTAssertEqual(out.response(7)?["error"]?["data"]?["kind"]?.string, "not_found")
    }

    func testLiveEventsAndCursor() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        try f.message(c.adaChat, .init(text: "hello", sender: c.ada))
        let wa = try WAFixture(f)
        let w = try wa.cast()
        let first = try wa.message(w.groupSession, .init(text: "first", member: w.adaMember, fromJID: w.group))
        let out = Captured()
        let s = Server(paths: f.paths, out: out.writer)
        s.pollInterval = 0.05
        request(s, 1, "hello", .object([("protocol", .int(1))]))
        let token = try XCTUnwrap(out.response(1)?["result"]?["cursor"]?.string)
        let cur = try XCTUnwrap(Cursor(token: token))
        XCTAssertFalse(cur.waID.isEmpty)
        request(s, 2, "subscribe", .object([("cursor", .null)]))
        XCTAssertNotNil(out.response(2)?["result"])
        s.startWatching()

        try wa.message(w.groupSession, .init(text: "second", member: w.dotMember, fromJID: w.group))
        let added = try XCTUnwrap(out.wait { $0["method"]?.string == "message.added" })
        XCTAssertEqual(added["params"]?["chat"]?.string, "whatsapp:" + w.group)
        XCTAssertEqual(added["params"]?["message"]?["parts"]?[0]?["text"]?.string, "second")
        XCTAssertNotNil(out.wait { $0["method"]?.string == "chat.changed" && $0["params"]?["chat"]?["chat"]?.string == "whatsapp:" + w.group })

        try wa.setReceipt(first.pk, PB.reactions([(w.dotLID, "😂", 1)]))
        let changed = try XCTUnwrap(out.wait { $0["method"]?.string == "message.changed" })
        XCTAssertEqual(changed["params"]?["what"]?.string, "reactions")
        XCTAssertEqual(changed["params"]?["message"]?["reactions"]?[0]?["emoji"]?.string, "😂")
        let latest = try XCTUnwrap(changed["params"]?["cursor"]?.string)

        // Replay: a cursor from before WhatsApp can't say what the app has of it.
        let old = Cursor(dbID: cur.dbID, rowid: cur.rowid, macTime: cur.macTime)
        let s2 = Server(paths: f.paths, out: out.writer)
        request(s2, 10, "subscribe", .object([("cursor", .string(old.token))]))
        XCTAssertEqual(out.response(10)?["error"]?["data"]?["kind"]?.string, "cursor_expired")
        // A current cursor replays WhatsApp rows added since.
        try wa.message(w.groupSession, .init(text: "third", member: w.dotMember, fromJID: w.group))
        let s3 = Server(paths: f.paths, out: out.writer)
        request(s3, 11, "subscribe", .object([("cursor", .string(latest))]))
        XCTAssertNotNil(out.response(11)?["result"])
        XCTAssertNotNil(out.wait { $0["method"]?.string == "message.added" && $0["params"]?["message"]?["parts"]?[0]?["text"]?.string == "third" })
    }

    func agentWith(_ f: Fixture, _ driver: FakeWhatsApp) -> AgentClient {
        var session = WriteTests.unlocked
        session.whatsAppRunning = true
        let sess = session
        let service = AgentService(sender: NeverSender(), rich: NotBuiltRichActions(), session: { sess }, whatsApp: driver)
        let path = f.paths.agentSocket
        Thread.detachNewThread { try? service.serve(socketPath: path) }
        let agent = AgentClient(path: path)
        for _ in 0..<50 where (try? agent.call("ping", timeout: 1)) == nil { Thread.sleep(forTimeInterval: 0.05) }
        return agent
    }

    func testReactReplyAndMarkReadThroughWhatsApp() throws {
        let f = try Fixture()
        try f.standardCast()
        let wa = try WAFixture(f)
        let w = try wa.cast()
        let note = try wa.message(w.selfSession, .init(text: "pack the charger", fromMe: true, status: 8))
        let driver = FakeWhatsApp(wa, session: w.selfSession)
        let agent = agentWith(f, driver)
        let writes = Writes(paths: f.paths, agent: agent, clientIDs: ClientIDStore(path: f.paths.clientIDs)) { try f.store() }
        writes.deadlineScale = 0.2
        writes.openWhatsApp = { try WhatsAppStore(root: wa.root, contacts: ContactBook(root: f.paths.addressBookRoot), caches: f.paths.caches) }
        let me = "whatsapp:" + WAFixture.ownLID, guid = "whatsapp:" + note.stanza

        // A tapback kind becomes WhatsApp's nearest emoji; the store confirms it.
        driver.onReact = { _, emoji, remove in try wa.setReceipt(note.pk, PB.mine(remove ? nil : emoji, ms: UInt64(Date().timeIntervalSince1970 * 1000))) }
        let r = try writes.reactWhatsApp(chat: me, guid: guid, kind: "love", emoji: nil, remove: false, clientID: "r-1")
        XCTAssertEqual(r["state"]?.string, "confirmed")
        XCTAssertEqual(r["message"]?["reactions"]?[0]?["emoji"]?.string, "❤️")
        XCTAssertEqual(driver.reacted.last?.0, WhatsAppHint(fromMe: true, text: "pack the charger", kind: "text"))
        // Already there: nothing reaches WhatsApp.
        _ = try writes.reactWhatsApp(chat: me, guid: guid, kind: "emoji", emoji: "❤", remove: false, clientID: "r-2")
        XCTAssertEqual(driver.reacted.count, 1)
        let off = try writes.reactWhatsApp(chat: me, guid: guid, kind: "love", emoji: nil, remove: true, clientID: "r-3")
        XCTAssertEqual(off["message"]?["reactions"]?.array?.count, 0)
        XCTAssertEqual(driver.reacted.last?.2, true)
        // A reaction WhatsApp never shows is unconfirmed, honestly.
        driver.onReact = { _, _, _ in }
        XCTAssertThrowsError(try writes.reactWhatsApp(chat: me, guid: guid, kind: "dislike", emoji: nil, remove: false, clientID: "r-4")) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "unconfirmed")
        }
        XCTAssertEqual(driver.reacted.last?.1, "👎")
        XCTAssertThrowsError(try writes.reactWhatsApp(chat: "whatsapp:" + w.group, guid: guid, kind: "love", emoji: nil, remove: false, clientID: "r-5")) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "not_found", "the message isn't in that chat")
        }

        // A reply: a from-me row quoting it.
        driver.onReply = { _, text in
            try wa.message(w.selfSession, .init(text: text, fromMe: true, status: 1,
                                                 media: .init(mime: "", size: 0, meta: PB.quote(stanza: note.stanza, sender: WAFixture.ownLID, text: "pack the charger"))))
        }
        let rep = try writes.replyWhatsApp(chat: me, guid: guid, text: "and the adapter", clientID: "p-1")
        XCTAssertEqual(rep["message"]?["reply_to"]?["guid"]?.string, guid)
        XCTAssertEqual(rep["message"]?["parts"]?[0]?["text"]?.string, "and the adapter")

        // Mark read: confirmed by the unread count, and nothing reaches WhatsApp when it's read already.
        let group = "whatsapp:" + w.group
        driver.onMarkRead = { _ in _ = try wa.db.query("UPDATE ZWACHATSESSION SET ZUNREADCOUNT = 0 WHERE Z_PK = ?", [.int(w.groupSession)]) }
        var marks = 0
        let inner = driver.onMarkRead
        driver.onMarkRead = { t in marks += 1; try inner(t) }
        let read = try writes.markReadWhatsApp(chat: group, clientID: "m-1")
        XCTAssertEqual(read["chat"]?["unread"]?.int, 0)
        _ = try writes.markReadWhatsApp(chat: group, clientID: "m-2")
        XCTAssertEqual(marks, 1)
    }

    func testSendFileThroughWhatsApp() throws {
        let f = try Fixture()
        try f.standardCast()
        let wa = try WAFixture(f)
        let w = try wa.cast()
        let driver = FakeWhatsApp(wa, session: w.selfSession, groupSession: w.groupSession)
        let agent = agentWith(f, driver)
        XCTAssertEqual(agent.capabilities()["whatsapp.send.file"], "ok")
        let writes = Writes(paths: f.paths, agent: agent, clientIDs: ClientIDStore(path: f.paths.clientIDs)) { try f.store() }
        writes.deadlineScale = 0.2
        writes.openWhatsApp = { try WhatsAppStore(root: wa.root, contacts: ContactBook(root: f.paths.addressBookRoot), caches: f.paths.caches) }
        let me = "whatsapp:" + WAFixture.ownLID

        // A photo, uploaded the way the app sends it: WhatsApp re-encodes it, so any size goes.
        let photo = Data(repeating: 7, count: 3000)
        driver.onSendFile = { _, path in
            XCTAssertEqual(FileManager.default.contents(atPath: path), photo)
            try wa.message(w.selfSession, .init(fromMe: true, type: 1, status: 1, media: .init(mime: "image/jpeg", size: 900)))
        }
        XCTAssertEqual(try writes.beginFile(chat: me, name: "beach.png", size: Int64(photo.count), sha256: SHA256.hex(photo), clientID: "f-1")["offset"]?.int, 0)
        let r = try writes.fileChunk(clientID: "f-1", offset: 0, data: photo)
        XCTAssertEqual(r["state"]?.string, "confirmed")
        XCTAssertEqual(r["message"]?["chat"]?.string, me)
        XCTAssertEqual(driver.files.count, 1)
        XCTAssertTrue(driver.files[0].0.isSelf)
        // A retry with the same client_id sends nothing.
        XCTAssertEqual(try writes.fileChunk(clientID: "f-1", offset: 0, data: photo)["state"]?.string, "confirmed")
        XCTAssertEqual(driver.files.count, 1)

        // A document to a group: its row must have the file's size.
        let doc = Data("made-up notes\n".utf8)
        let group = "whatsapp:" + w.group
        driver.onSendFile = { t, _ in
            XCTAssertEqual(t.group, "Lisbon trip")
            try wa.message(w.groupSession, .init(fromMe: true, type: 8, status: 1, media: .init(mime: "text/plain", size: 999)))
        }
        _ = try writes.beginFile(chat: group, name: "notes.txt", size: Int64(doc.count), sha256: SHA256.hex(doc), clientID: "f-2")
        XCTAssertThrowsError(try writes.fileChunk(clientID: "f-2", offset: 0, data: doc)) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "unconfirmed", "a document of another size isn't this one")
        }
        driver.onSendFile = { _, _ in
            try wa.message(w.groupSession, .init(fromMe: true, type: 8, status: 1, media: .init(mime: "text/plain", size: Int64(doc.count))))
        }
        _ = try writes.beginFile(chat: group, name: "notes.txt", size: Int64(doc.count), sha256: SHA256.hex(doc), clientID: "f-3")
        XCTAssertEqual(try writes.fileChunk(clientID: "f-3", offset: 0, data: doc)["state"]?.string, "confirmed")

        // A chat banterd can't send to is refused before the upload.
        XCTAssertThrowsError(try writes.beginFile(chat: "whatsapp:999@s.whatsapp.net", name: "x.txt", size: 1, sha256: String(repeating: "0", count: 64), clientID: "f-4"))
    }

    func testSendTextThroughWhatsApp() throws {
        let f = try Fixture()
        try f.standardCast()
        let wa = try WAFixture(f)
        let w = try wa.cast()
        try wa.message(w.selfSession, .init(text: "earlier note", fromMe: true, status: 8))
        let driver = FakeWhatsApp(wa, session: w.selfSession, groupSession: w.groupSession)
        var session = WriteTests.unlocked
        session.whatsAppRunning = true
        let sess = session
        let service = AgentService(sender: NeverSender(), rich: NotBuiltRichActions(), session: { sess }, whatsApp: driver)
        let path = f.paths.agentSocket
        Thread.detachNewThread { try? service.serve(socketPath: path) }
        let agent = AgentClient(path: path)
        for _ in 0..<50 where (try? agent.call("ping", timeout: 1)) == nil { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(agent.capabilities()["whatsapp.send.text"], "ok")

        let writes = Writes(paths: f.paths, agent: agent, clientIDs: ClientIDStore(path: f.paths.clientIDs)) { try f.store() }
        writes.deadlineScale = 0.2
        writes.openWhatsApp = { try WhatsAppStore(root: wa.root, contacts: ContactBook(root: f.paths.addressBookRoot), caches: f.paths.caches) }
        let me = "whatsapp:" + WAFixture.ownLID
        let r = try writes.sendWhatsAppText(chat: me, text: "banter test note", clientID: "wa-1")
        XCTAssertEqual(r["state"]?.string, "confirmed")
        XCTAssertEqual(r["message"]?["chat"]?.string, me)
        XCTAssertEqual(r["message"]?["service"]?.string, "WhatsApp")
        XCTAssertEqual(driver.sent.count, 1)
        XCTAssertEqual(driver.sent[0].0, "+14155550100")
        XCTAssertTrue(driver.sent[0].1)
        // A retry with the same client_id sends nothing.
        _ = try writes.sendWhatsAppText(chat: me, text: "banter test note", clientID: "wa-1")
        XCTAssertEqual(driver.sent.count, 1)
        // A group: by its name; a dry run reaches WhatsApp but sends nothing.
        let group = "whatsapp:" + w.group
        let dry = try writes.sendWhatsAppText(chat: group, text: "x", clientID: "wa-2", dryRun: true)
        XCTAssertEqual(dry["state"]?.string, "dry_run")
        XCTAssertEqual(dry["chat"]?["chat"]?.string, group)
        XCTAssertEqual(driver.dryRuns, [WhatsAppTarget(group: "Lisbon trip")])
        XCTAssertEqual(driver.sent.count, 1)
        let g = try writes.sendWhatsAppText(chat: group, text: "banter group note", clientID: "wa-2")
        XCTAssertEqual(g["state"]?.string, "confirmed", "the same client_id sends for real: a dry run is remembered apart")
        XCTAssertEqual(g["message"]?["chat"]?.string, group)
        XCTAssertEqual(driver.sent.last?.0, "Lisbon trip")
        XCTAssertEqual(driver.sent.count, 2)
    }
}
