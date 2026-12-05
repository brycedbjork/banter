import XCTest
@testable import BanterCore

/// Tapbacks that arrive as plain sentences (an SMS or MMS group): parsed, matched to their target
/// and folded in, or left as messages when nothing matches. All made up.
final class FallbackReactionTests: XCTestCase {
    func testParsesMessagesSentences() {
        typealias P = FallbackReactions.Parsed
        XCTAssertEqual(FallbackReactions.parse("Loved “see you at 6”"), P(kind: "love", emoji: nil, remove: false, target: .quote("see you at 6", truncated: false)))
        XCTAssertEqual(FallbackReactions.parse("Laughed at \"bring  the\nsnacks \""), P(kind: "laugh", emoji: nil, remove: false, target: .quote("bring the snacks", truncated: false)))
        XCTAssertEqual(FallbackReactions.parse("Emphasized “the long one about the ferry sched…”"),
                       P(kind: "emphasize", emoji: nil, remove: false, target: .quote("the long one about the ferry sched", truncated: true)))
        XCTAssertEqual(FallbackReactions.parse("Questioned “ok...”")?.target, .quote("ok", truncated: true))
        XCTAssertEqual(FallbackReactions.parse("Reacted 🦊 to “trail map”"), P(kind: "emoji", emoji: "🦊", remove: false, target: .quote("trail map", truncated: false)))
        XCTAssertEqual(FallbackReactions.parse("Reacted ❤️ to an image"), P(kind: "emoji", emoji: "❤️", remove: false, target: .image))
        XCTAssertEqual(FallbackReactions.parse("Removed a heart from “see you at 6”"), P(kind: "love", emoji: nil, remove: true, target: .quote("see you at 6", truncated: false)))
        XCTAssertEqual(FallbackReactions.parse("Removed an exclamation from an image"), P(kind: "emphasize", emoji: nil, remove: true, target: .image))
        XCTAssertEqual(FallbackReactions.parse("Removed a 🦊 from a movie"), P(kind: "emoji", emoji: "🦊", remove: true, target: .video))
        XCTAssertEqual(FallbackReactions.parse("Liked an image")?.target, .image)
        XCTAssertEqual(FallbackReactions.parse("Loved a movie")?.target, .video)
        XCTAssertEqual(FallbackReactions.parse("Disliked an attachment")?.target, .attachment)
        XCTAssertEqual(FallbackReactions.parse("Liked a link")?.target, .link)
        XCTAssertEqual(FallbackReactions.parse("Loved an audio message")?.target, .audio)
        // Ordinary messages that only start the same way.
        for s in ["Loved our visit", "Liked the name you picked", "Loved seeing those 💚", "Reacted badly to the news",
                  "Removed the tent from the car", "Loved “", "Loved “”", "Liked an image of the lake", "loved “lowercase”"] {
            XCTAssertNil(FallbackReactions.parse(s), s)
        }
    }

    func testMatchIsExactThenTruncatedPrefix() {
        XCTAssertEqual(FallbackReactions.match(quote: "see you at 6", truncated: false, text: "see you\nat 6 "), .exact)
        XCTAssertEqual(FallbackReactions.match(quote: "the long one", truncated: true, text: "the long one about the ferry"), .prefix)
        XCTAssertNil(FallbackReactions.match(quote: "the long one", truncated: false, text: "the long one about the ferry"))
        XCTAssertNil(FallbackReactions.match(quote: "See you at 6!", truncated: false, text: "see you at 6"))
    }

    /// An SMS group: Ada and Cléo on Android-style fallbacks.
    func smsGroup(_ f: Fixture) throws -> Fixture.Cast {
        let c = try f.standardCast()
        _ = try f.db.query("UPDATE chat SET service_name = 'SMS' WHERE guid = ?", [.text(c.group)])
        return c
    }

    func testFallbacksFoldOntoTheirTargets() throws {
        let f = try Fixture()
        let c = try smsGroup(f)
        let plan = try f.message(c.group, .init(text: "meet at the trailhead at 6", fromMe: true, service: "SMS"))
        let photo = try f.message(c.group, .init(fromMe: true, service: "SMS"))
        _ = try f.db.query("UPDATE message SET attributedBody = NULL WHERE ROWID = ?", [.int(photo.rowid)])
        try f.attach(photo.rowid, guid: "ATT-LAKE", name: "lake.jpeg", mime: "image/jpeg", uti: "public.jpeg", data: Fixture.fakeJPEG("lake"))
        let long = try f.message(c.group, .init(text: "the ferry leaves at noon so we should pack the night before", sender: c.cleo, service: "SMS"))
        // The same words twice: the reaction goes to the newer one.
        try f.message(c.group, .init(text: "ok", sender: c.ada, service: "SMS"))
        let ok2 = try f.message(c.group, .init(text: "ok", sender: c.cleo, service: "SMS"))

        let loved = try f.message(c.group, .init(text: "Loved “meet at the trailhead at 6”", sender: c.ada, service: "SMS"))
        let laughed = try f.message(c.group, .init(text: "Laughed at an image", sender: c.cleo, service: "SMS"))
        let trunc = try f.message(c.group, .init(text: "Emphasized “the ferry leaves at noon so we…”", sender: c.ada, service: "SMS"))
        let liked = try f.message(c.group, .init(text: "Liked “ok”", sender: c.ada, service: "SMS"))
        let mine = try f.message(c.group, .init(text: "Reacted 🦊 to “ok”", fromMe: true, service: "SMS"))
        // Liked, then removed: nothing left from Cléo on the plan.
        let liked2 = try f.message(c.group, .init(text: "Liked “meet at the trailhead at 6”", sender: c.cleo, service: "SMS"))
        let removed = try f.message(c.group, .init(text: "Removed a like from “meet at the trailhead at 6”", sender: c.cleo, service: "SMS"))
        // Nothing says this: it stays a message.
        let orphan = try f.message(c.group, .init(text: "Loved “a message from before banter”", sender: c.ada, service: "SMS"))
        // And a message that only looks like one.
        let plain = try f.message(c.group, .init(text: "Loved our visit", sender: c.ada, service: "SMS"))
        _ = (loved, laughed, trunc, liked, mine, liked2, removed)

        let s = try f.store()
        let (page, more) = try s.messagesPage(chat: c.group, beforeRowID: nil, limit: 50)
        XCTAssertFalse(more)
        XCTAssertEqual(page.map { $0["rowid"]?.int }, [plan.rowid, photo.rowid, long.rowid, ok2.rowid - 1, ok2.rowid, orphan.rowid, plain.rowid])
        func reactions(_ rowid: Int64) -> [String] {
            (page.first { $0["rowid"]?.int == rowid }?["reactions"]?.array ?? []).map { r in
                "\(r["from_me"]?.bool == true ? "me" : r["sender"]?["name"]?.string ?? "?"):\(r["emoji"]?.string ?? r["kind"]?.string ?? ""):\(r["part"]?.int ?? -1)"
            }
        }
        XCTAssertEqual(reactions(plan.rowid), ["Ada Example:love:0"])
        XCTAssertEqual(reactions(photo.rowid), ["Cléo Demo:laugh:0"])
        XCTAssertEqual(reactions(long.rowid), ["Ada Example:emphasize:0"])
        XCTAssertEqual(reactions(ok2.rowid - 1), [])
        XCTAssertEqual(reactions(ok2.rowid), ["Ada Example:like:0", "me:🦊:0"])
        XCTAssertEqual(reactions(orphan.rowid), [])

        // The chat list's preview skips folded rows too.
        let newest = try f.message(c.group, .init(text: "Loved “Loved our visit”", sender: c.cleo, service: "SMS"))
        _ = newest
        XCTAssertEqual(try f.store().chat(guid: c.group)?["last_message"]?["rowid"]?.int, plain.rowid)

        // Search finds the message, not the reaction quoting it.
        XCTAssertEqual(try f.store().search(query: "trailhead", chat: nil, limit: 10).map { $0["rowid"]?.int }, [plan.rowid])
    }

    func testTargetOnAnEarlierPageAndAfterByRowID() throws {
        let f = try Fixture()
        let c = try smsGroup(f)
        let target = try f.message(c.group, .init(text: "who has the stove", sender: c.ada, service: "SMS"))
        var filler: [Int64] = []
        for i in 0..<4 { filler.append(try f.message(c.group, .init(text: "filler \(i)", fromMe: true, service: "SMS")).rowid) }
        try f.message(c.group, .init(text: "Liked “who has the stove”", sender: c.cleo, service: "SMS"))
        try f.message(c.group, .init(text: "Loved “who has the stove”", fromMe: true, service: "SMS"))
        let last = try f.message(c.group, .init(text: "last", sender: c.ada, service: "SMS"))

        let s = try f.store()
        // The newest page holds the two reactions' rows but shows a full page of messages.
        let (newer, more) = try s.messagesPage(chat: c.group, beforeRowID: nil, limit: 3)
        XCTAssertTrue(more)
        XCTAssertEqual(newer.map { $0["rowid"]?.int }, [filler[2], filler[3], last.rowid])
        let (older, _) = try s.messagesPage(chat: c.group, beforeRowID: filler[2], limit: 3)
        XCTAssertEqual(older.map { $0["rowid"]?.int }, [target.rowid, filler[0], filler[1]])
        XCTAssertEqual(older[0]["reactions"]?.array?.map { $0["kind"]?.string }, ["like", "love"])

        // An MMS that lands after the reaction to it (higher ROWID, earlier date) still matches.
        let reactDate = f.tick()
        let early = reactDate - 30_000_000_000
        try f.message(c.group, .init(text: "Emphasized “late picture caption”", sender: c.ada, service: "SMS", date: reactDate))
        let late = try f.message(c.group, .init(text: "late picture caption", sender: c.cleo, service: "SMS", date: early))
        let msg = try XCTUnwrap(try f.store().messages(rowids: [late.rowid]).first)
        XCTAssertEqual(msg["reactions"]?.array?.map { $0["kind"]?.string }, ["emphasize"])
        // A quote of a later message never matches.
        let ahead = try f.message(c.group, .init(text: "Liked “said later”", sender: c.ada, service: "SMS"))
        let saidLater = try f.message(c.group, .init(text: "said later", sender: c.cleo, service: "SMS"))
        let all = try f.store().messagesPage(chat: c.group, beforeRowID: nil, limit: 3).0
        XCTAssertEqual(all.map { $0["rowid"]?.int }, [late.rowid, ahead.rowid, saidLater.rowid])
        XCTAssertEqual(all[2]["reactions"]?.array?.count, 0)
    }

    func testFeedTurnsAFallbackIntoAReactionChange() throws {
        let f = try Fixture()
        let c = try smsGroup(f)
        let target = try f.message(c.group, .init(text: "pancakes at 8", fromMe: true, service: "SMS"))
        let clock = AppleTime.chatDBValue(from: f.nextDate) + 1_000_000_000
        let feed = try ChangeFeed(store: try f.store(), now: { clock })
        try f.message(c.group, .init(text: "Loved “pancakes at 8”", sender: c.ada, service: "SMS"))
        let ev = try feed.scan()
        XCTAssertEqual(ev.count, 2)
        XCTAssertEqual(ev[0].0, .changed(chat: c.group, guid: target.guid, rowid: target.rowid, what: "reactions"))
        XCTAssertEqual(ev[1].0, .chatChanged(chat: c.group))
        // Without a target it's an ordinary new message.
        let orphan = try f.message(c.group, .init(text: "Loved “waffles at 9”", sender: c.ada, service: "SMS"))
        XCTAssertEqual(try feed.scan().first?.0, .added(chat: c.group, rowid: orphan.rowid))
    }

    func testMCPShowsFoldedReactions() throws {
        let f = try Fixture()
        let c = try smsGroup(f)
        try f.message(c.group, .init(text: "summit by noon", fromMe: true, service: "SMS"))
        try f.message(c.group, .init(text: "Liked “summit by noon”", sender: c.ada, service: "SMS"))
        let m = MCPServer(paths: f.paths, out: LineWriter { _ in })
        func tool(_ name: String, _ args: [(String, JSON)]) throws -> JSON {
            let line = JSON.object([("jsonrpc", .string("2.0")), ("id", .int(1)), ("method", .string("tools/call")),
                                    ("params", .object([("name", .string(name)), ("arguments", .object(args))]))]).serialized()
            let text = try XCTUnwrap(m.handle(line)?["result"]?["content"]?[0]?["text"]?.string)
            return try JSON.parse(text)
        }
        let read = try tool("read_chat", [("chat", .string(c.group))])
        XCTAssertEqual(read["messages"]?.array?.count, 1)
        XCTAssertEqual(read["messages"]?[0]?["reactions"]?.array, [.string("Ada Example: like")])
        let found = try tool("search_messages", [("query", .string("summit"))])
        XCTAssertEqual(found["messages"]?.array?.count, 1)
        XCTAssertEqual(found["messages"]?[0]?["reactions"]?.array, [.string("Ada Example: like")])
    }
}
