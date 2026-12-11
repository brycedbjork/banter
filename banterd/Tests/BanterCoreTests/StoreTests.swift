import XCTest
@testable import BanterCore

final class StoreTests: XCTestCase {
    func testChatsListNamesUnreadAndOrder() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        try f.message(c.benChat, .init(text: "older", sender: c.ben, isRead: true))
        try f.message(c.adaChat, .init(text: "hello", sender: c.ada))
        try f.message(c.adaChat, .init(text: "again", sender: c.ada))
        try f.message(c.group, .init(text: "group hi", fromMe: true))
        let s = try f.store()
        let (chats, more) = try s.chats(limit: 2, before: nil)
        XCTAssertTrue(more)
        XCTAssertEqual(chats.map { $0["chat"]?.string }, [c.group, c.adaChat])
        let group = chats[0], ada = chats[1]
        XCTAssertEqual(group["name"]?.string, "Trail crew")
        XCTAssertEqual(group["is_group"]?.bool, true)
        XCTAssertEqual(group["participants"]?.array?.count, 2)
        XCTAssertEqual(ada["name"]?.string, "Ada Example")
        XCTAssertEqual(ada["unread"]?.int, 2)
        XCTAssertEqual(ada["photo"]?["kind"]?.string, "contact")
        XCTAssertEqual(ada["photo"]?["hash"]?.string, photoHashVersion(String(repeating: "ab", count: 16)))
        XCTAssertEqual(ada["last_message"]?["parts"]?[0]?["text"]?.string, "again")
        XCTAssertEqual(ada["participants"]?[0]?["contact_id"]?.string?.hasSuffix(":ABPerson"), true)
        // Paging by time continues where the first page ended.
        let before = AppleTime.parseISO(ada["last_message"]!["sent"]!.string!)
        let (next, _) = try s.chats(limit: 5, before: before)
        XCTAssertEqual(next.map { $0["chat"]?.string }, [c.benChat])
        XCTAssertEqual(next.first?["name"]?.string, "Ben Sample") // email matched case-insensitively
    }

    func testUnknownHandleFallsBackToFormattedNumber() throws {
        let f = try Fixture()
        try f.chat("any;-;+14155550199", identifier: "+14155550199", handles: ["+14155550199"])
        try f.message("any;-;+14155550199", .init(text: "who dis", sender: "+14155550199"))
        let c = try XCTUnwrap(try f.store().chat(guid: "any;-;+14155550199"))
        XCTAssertEqual(c["name"]?.string, "+1 (415) 555-0199")
        XCTAssertEqual(c["participants"]?[0]?["contact_id"]?.string, "handle:+14155550199")
        XCTAssertEqual(c["photo"]?["kind"]?.string, "none")
    }

    func testUnnamedGroupNamesStrangersByTheirWholeNumber() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let g = "any;+;chat-strangers"
        try f.chat(g, identifier: "chat-strangers", group: true, handles: ["+14155550199", "+17815550123", c.ada])
        try f.message(g, .init(text: "hi all", sender: "+14155550199"))
        let chat = try XCTUnwrap(try f.store().chat(guid: g))
        XCTAssertEqual(chat["name"]?.string, "Ada, +1 (415) 555-0199, +1 (781) 555-0123")
    }

    func testMessagePageFoldsEverything() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let t0 = f.tick()
        // A message with text, an attachment and a mention, built only in attributedBody.
        let body = AttributedBodyBuilder.archive([("see ", [.part(0)]), ("Ada", [.part(0), .mention(c.ada)]), ("\u{FFFC}", [.part(1), .file("ATT-PHOTO")])])
        let m1 = try f.message(c.group, .init(body: body, fromMe: true, date: t0, dateRead: t0 + 5_000_000_000, dateDelivered: t0 + 1_000_000_000))
        try f.attach(m1.rowid, guid: "ATT-PHOTO", name: "IMG_0001.HEIC", mime: nil, uti: "public.heic", data: Data(repeating: 7, count: 1000))
        // Reactions on it, one removed.
        try f.message(c.group, .init(text: "Loved “see Ada”", sender: c.ada, assocGUID: "p:0/\(m1.guid)", assocType: 2000))
        try f.message(c.group, .init(text: "Laughed", sender: c.cleo, assocGUID: "p:1/\(m1.guid)", assocType: 2003))
        try f.message(c.group, .init(text: "Removed", sender: c.cleo, assocGUID: "p:1/\(m1.guid)", assocType: 3003))
        try f.message(c.group, .init(text: "Reacted 🦊", sender: c.cleo, assocGUID: "p:0/\(m1.guid)", assocType: 2006, assocEmoji: "🦊"))
        // An edited message and an unsent one.
        let base = Double(f.tick()) / 1e9
        let edited = try f.message(c.group, .init(text: "leaving at 6:30", fromMe: true,
                                                  summary: SummaryInfo.encode(edits: [0: [("leaving at 6", base), ("leaving at 6:30", base + 20)]]), dateEdited: f.tick()))
        let unsent = try f.message(c.group, .init(body: nil, fromMe: true, summary: SummaryInfo.encode(retracted: [0])))
        // A thread reply and a group event.
        let reply = try f.message(c.group, .init(text: "replying", sender: c.cleo, threadGUID: m1.guid, threadPart: "0:0:7"))
        let renamed = try f.message(c.group, .init(sender: c.ada, itemType: 2, groupTitle: "Trail crew"))
        let added = try f.message(c.group, .init(sender: c.ada, itemType: 1, groupActionType: 0, otherHandle: c.cleo))

        let s = try f.store()
        let (page, more) = try s.messagesPage(chat: c.group, beforeRowID: nil, limit: 50)
        XCTAssertFalse(more)
        XCTAssertEqual(page.map { $0["rowid"]?.int }, [m1.rowid, edited.rowid, unsent.rowid, reply.rowid, renamed.rowid, added.rowid])

        let first = page[0]
        XCTAssertEqual(first["from_me"]?.bool, true)
        XCTAssertTrue(first["sender"]?.isNull == true)
        XCTAssertNotNil(first["read"]?.string)
        XCTAssertNotNil(first["delivered"]?.string)
        let parts = try XCTUnwrap(first["parts"]?.array)
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[0]["text"]?.string, "see Ada")
        XCTAssertEqual(parts[0]["mentions"]?[0]?["offset"]?.int, 4)
        XCTAssertEqual(parts[1]["kind"]?.string, "attachment")
        XCTAssertEqual(parts[1]["attachment"]?["mime"]?.string, "image/heic")
        XCTAssertEqual(parts[1]["attachment"]?["available"]?.bool, true)
        XCTAssertEqual(parts[1]["attachment"]?["size"]?.int, 1000)
        let reactions = try XCTUnwrap(first["reactions"]?.array)
        XCTAssertEqual(reactions.count, 2)
        XCTAssertEqual(reactions[0]["kind"]?.string, "love")
        XCTAssertEqual(reactions[0]["sender"]?["name"]?.string, "Ada Example")
        XCTAssertEqual(reactions[1]["kind"]?.string, "emoji")
        XCTAssertEqual(reactions[1]["emoji"]?.string, "🦊")
        XCTAssertEqual(reactions[1]["sender"]?["name"]?.string, "Cléo Demo")
        XCTAssertEqual(first["thread_reply_count"]?.int, 1)

        XCTAssertEqual(page[1]["edits"]?.array?.count, 1)
        XCTAssertEqual(page[1]["edits"]?[0]?["text"]?.string, "leaving at 6")
        XCTAssertEqual(page[1]["parts"]?[0]?["text"]?.string, "leaving at 6:30")
        XCTAssertEqual(page[2]["kind"]?.string, "unsent_notice")
        XCTAssertEqual(page[2]["unsent_parts"]?.array, [.int(0)])
        XCTAssertEqual(page[3]["reply_to"]?["guid"]?.string, m1.guid)
        XCTAssertEqual(page[3]["reply_to"]?["part"]?.int, 0)
        XCTAssertEqual(page[4]["kind"]?.string, "group_event")
        XCTAssertEqual(page[4]["group_event"]?["type"]?.string, "renamed")
        XCTAssertEqual(page[4]["group_event"]?["text"]?.string, "Ada Example named the conversation “Trail crew”")
        XCTAssertEqual(page[5]["group_event"]?["type"]?.string, "added")
        XCTAssertEqual(page[5]["group_event"]?["text"]?.string, "Ada Example added Cléo Demo")

        // Paging backwards.
        let (older, olderMore) = try s.messagesPage(chat: c.group, beforeRowID: reply.rowid, limit: 2)
        XCTAssertTrue(olderMore)
        XCTAssertEqual(older.map { $0["rowid"]?.int }, [edited.rowid, unsent.rowid])
        XCTAssertThrowsError(try s.messagesPage(chat: "any;-;nobody", beforeRowID: nil, limit: 5))
    }

    func testTextColumnOnlyAndAttachmentsWithoutBody() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let m = try f.message(c.adaChat, .init(sender: c.ada))
        _ = try f.db.query("UPDATE message SET text = ?, attributedBody = NULL WHERE ROWID = ?", [.text("plain text column"), .int(m.rowid)])
        let pic = try f.message(c.adaChat, .init(sender: c.ada))
        _ = try f.db.query("UPDATE message SET attributedBody = NULL WHERE ROWID = ?", [.int(pic.rowid)])
        try f.attach(pic.rowid, guid: "ATT-NOFILE", name: "clip.mov", mime: "video/quicktime", uti: "com.apple.quicktime-movie", data: nil, transferState: 0)
        let msgs = try f.store().messages(rowids: [m.rowid, pic.rowid])
        XCTAssertEqual(msgs[0]["parts"]?[0]?["text"]?.string, "plain text column")
        XCTAssertEqual(msgs[1]["parts"]?[0]?["kind"]?.string, "attachment")
        XCTAssertEqual(msgs[1]["parts"]?[0]?["attachment"]?["available"]?.bool, false)
    }

    func testSearchIsCaseAndAccentInsensitive() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        try f.message(c.adaChat, .init(text: "Sauna at the Café?", sender: c.ada))
        try f.message(c.benChat, .init(text: "no sauna today", fromMe: true))
        let bodyOnly = try f.message(c.benChat, .init(body: AttributedBodyBuilder.plain("SAUNA in body only"), sender: c.ben))
        try f.message(c.adaChat, .init(text: "unrelated", sender: c.ada))
        let s = try f.store()
        let hits = try s.search(query: "sauna", chat: nil, limit: 10)
        XCTAssertEqual(hits.count, 3)
        XCTAssertEqual(hits.first?["rowid"]?.int, bodyOnly.rowid) // newest first
        XCTAssertEqual(try s.search(query: "cafe", chat: nil, limit: 10).count, 1)
        XCTAssertEqual(try s.search(query: "sauna", chat: c.benChat, limit: 10).count, 2)
        XCTAssertEqual(try s.search(query: "sauna", chat: nil, limit: 1).count, 1)
    }

    func testAttachmentChunksAndHash() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let m = try f.message(c.adaChat, .init(sender: c.ada))
        var big = Data(count: 500_000)
        for i in 0..<big.count { big[i] = UInt8(i % 251) }
        try f.attach(m.rowid, guid: "ATT-BIG", name: "file.bin", mime: "application/octet-stream", uti: nil, data: big)
        let s = try f.store()
        let file = try s.attachmentFile(guid: "ATT-BIG", variant: "original")
        XCTAssertEqual(file.size, 500_000)
        XCTAssertEqual(file.sha256, SHA256.hex(big))
        var got = Data()
        var offset: Int64 = 0
        while true {
            let (chunk, done) = try file.chunk(at: offset)
            XCTAssertLessThanOrEqual(chunk.base64EncodedString().count, 262_144)
            got += chunk
            offset += Int64(chunk.count)
            if done { break }
        }
        XCTAssertEqual(got, big)
        XCTAssertThrowsError(try s.attachmentFile(guid: "nope", variant: "original"))
        XCTAssertThrowsError(try s.attachmentFile(guid: "ATT-BIG", variant: "thumb")) // not an image
    }

    func testContactsAndPhotos() throws {
        let f = try Fixture()
        try f.standardCast()
        let book = ContactBook(root: f.paths.addressBookRoot)
        XCTAssertEqual(book.contacts.count, 3)
        let ada = try XCTUnwrap(book.contact(forHandle: "+14155550101"))
        XCTAssertEqual(ada.name, "Ada Example")
        XCTAssertEqual(book.contact(forHandle: "4155550101")?.id, ada.id)
        XCTAssertEqual(book.contact(forHandle: "BEN@example.com")?.name, "Ben Sample")
        XCTAssertNil(book.contact(forHandle: "+14155550142"))
        XCTAssertEqual(book.search("cleo").first?.name, "Cléo Demo")
        XCTAssertEqual(book.search("555 0103").first?.name, "Cléo Demo")
        XCTAssertEqual(book.photo(id: ada.id, size: .thumb), Fixture.fakeJPEG("ada-thumb"))
        XCTAssertEqual(book.photo(id: ada.id, size: .full), Fixture.fakeJPEG("ada-full"))
        XCTAssertNil(book.photo(id: book.search("Ben").first!.id, size: .thumb))
        // A reference that tries to leave the folder is ignored.
        XCTAssertNil(ContactBook.resolveImage(Data([0x02]) + Data("../../etc/passwd".utf8) + Data([0]), source: f.abSource))
    }

    func testPinnedFromPreferences() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        try f.message(c.benChat, .init(text: "x", sender: c.ben))
        let plist: [String: Any] = ["pD": ["pP": [c.benChat], "pV": 2]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: URL(fileURLWithPath: f.paths.pinning))
        XCTAssertEqual(try f.store().chat(guid: c.benChat)?["pinned"]?.bool, true)
        XCTAssertEqual(try f.store().chat(guid: c.adaChat)?["pinned"]?.bool, false)
    }

    func testGroupPhotoFromProperties() throws {
        let f = try Fixture()
        let props = try PropertyListSerialization.data(fromPropertyList: ["groupPhotoGuid": "ATT-GROUP"], format: .binary, options: 0)
        try f.chat("any;+;chat1", identifier: "chat1", group: true, handles: ["+14155550101"], properties: props)
        let m = try f.message("any;+;chat1", .init(sender: "+14155550101", itemType: 3, groupActionType: 1))
        try f.attach(m.rowid, guid: "ATT-GROUP", name: "group.jpg", mime: "image/jpeg", uti: "public.jpeg", data: Fixture.fakeJPEG("group"))
        let s = try f.store()
        let chat = try XCTUnwrap(try s.chat(guid: "any;+;chat1"))
        XCTAssertEqual(chat["photo"]?["kind"]?.string, "group")
        let (data, hash) = try XCTUnwrap(try s.groupPhoto(chat: "any;+;chat1"))
        XCTAssertEqual(data, Fixture.fakeJPEG("group"))
        XCTAssertEqual(hash, chat["photo"]?["hash"]?.string)
        XCTAssertEqual(try s.messages(rowids: [m.rowid]).first?["group_event"]?["type"]?.string, "photo_changed")
    }
}

/// Messages in iCloud writes history it syncs down later with higher ROWIDs than newer
/// messages, so pages, context and search go by time, not ROWID.
final class TimeOrderTests: XCTestCase {
    func testPagesAndSearchGoByTimeNotRowID() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let now = Date()
        func ago(_ s: Double) -> Int64 { AppleTime.chatDBValue(from: now.addingTimeInterval(-s)) }
        let newest = try f.message(c.adaChat, .init(text: "see you at 7", sender: c.ada, date: ago(3600)))
        let synced = try f.message(c.adaChat, .init(text: "see you in 2018", fromMe: true, date: ago(8 * 365 * 86400)))
        let middle = try f.message(c.adaChat, .init(text: "see you soon", fromMe: true, date: ago(7200)))
        XCTAssertGreaterThan(synced.rowid, newest.rowid, "the fixture writes the old one later, as iCloud does")
        let s = try f.store()
        func texts(_ ms: [JSON]) -> [String?] { ms.map { $0["parts"]?[0]?["text"]?.string } }

        let (p1, more1) = try s.messagesPage(chat: c.adaChat, beforeRowID: nil, limit: 2)
        XCTAssertEqual(texts(p1), ["see you soon", "see you at 7"])
        XCTAssertTrue(more1)
        let (p2, more2) = try s.messagesPage(chat: c.adaChat, beforeRowID: p1[0]["rowid"]?.int, limit: 2)
        XCTAssertEqual(texts(p2), ["see you in 2018"])
        XCTAssertFalse(more2)
        XCTAssertEqual(texts(try s.messagesAfter(chat: c.adaChat, afterRowID: synced.rowid, limit: 5)), ["see you soon", "see you at 7"])
        XCTAssertEqual(texts(try s.search(query: "see you", chat: nil, limit: 5)), ["see you at 7", "see you soon", "see you in 2018"])
        XCTAssertEqual(try s.chat(guid: c.adaChat)?["last_message"]?["guid"]?.string, newest.guid)

        let m = MCPServer(paths: f.paths, out: LineWriter { _ in })
        let line = JSON.object([("jsonrpc", .string("2.0")), ("id", .int(1)), ("method", .string("tools/call")),
                                ("params", .object([("name", .string("read_chat")), ("arguments", .object([("around", .string(middle.guid)), ("context", .int(1))]))]))]).serialized()
        let text = try XCTUnwrap(m.handle(line)?["result"]?["content"]?[0]?["text"]?.string)
        XCTAssertEqual(try JSON.parse(text)["messages"]?.array?.map { $0["text"]?.string }, ["see you in 2018", "see you soon", "see you at 7"])
    }
}
