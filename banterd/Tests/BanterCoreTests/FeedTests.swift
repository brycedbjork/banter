import XCTest
@testable import BanterCore

final class FeedTests: XCTestCase {
    func kinds(_ events: [(ChangeEvent, Cursor)]) -> [String] {
        events.map { e in
            switch e.0 {
            case .added: return "added"
            case .changed(_, _, _, let what): return "changed:\(what)"
            case .chatChanged: return "chat"
            }
        }
    }

    func testLiveChanges() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let mine = try f.message(c.adaChat, .init(text: "first", fromMe: true))
        var clock = AppleTime.chatDBValue(from: f.nextDate) + 1_000_000_000
        let feed = try ChangeFeed(store: try f.store(), now: { clock })
        let start = feed.cursor
        XCTAssertEqual(try feed.scan().count, 0)

        // A new message.
        let m = try f.message(c.adaChat, .init(text: "new", sender: c.ada))
        XCTAssertTrue(feed.dataChanged())
        var ev = try feed.scan()
        XCTAssertEqual(kinds(ev), ["added", "chat"])
        XCTAssertEqual(feed.cursor.rowid, m.rowid)
        XCTAssertEqual(ev.last?.1, feed.cursor)

        // A read receipt on my message.
        clock += 10_000_000_000
        _ = try f.db.query("UPDATE message SET date_read = ?, is_read = 1 WHERE ROWID = ?", [.int(clock - 1_000_000_000), .int(mine.rowid)])
        ev = try feed.scan()
        XCTAssertEqual(kinds(ev), ["changed:receipt", "chat"])

        // A tapback is a change to its target, never a message.
        try f.message(c.adaChat, .init(text: "Loved", sender: c.ada, assocGUID: "p:0/\(mine.guid)", assocType: 2000))
        ev = try feed.scan()
        XCTAssertEqual(kinds(ev), ["changed:reactions", "chat"])
        if case .changed(_, let g, _, _) = ev[0].0 { XCTAssertEqual(g, mine.guid) }

        // An edit, then an unsend (date_retracted left at 0, only rp set).
        let base = Double(clock) / 1e9
        _ = try f.db.query("UPDATE message SET message_summary_info = ?, date_edited = ? WHERE ROWID = ?",
                           [.blob(SummaryInfo.encode(edits: [0: [("first", base), ("first!", base + 1)]])), .int(clock), .int(mine.rowid)])
        ev = try feed.scan()
        XCTAssertEqual(kinds(ev), ["changed:edit", "chat"])
        _ = try f.db.query("UPDATE message SET message_summary_info = ? WHERE ROWID = ?", [.blob(SummaryInfo.encode(retracted: [0])), .int(m.rowid)])
        ev = try feed.scan()
        XCTAssertEqual(kinds(ev), ["changed:unsend", "chat"])
        XCTAssertGreaterThan(feed.cursor.rowid, start.rowid)
    }

    func testHiddenRowsNeverChangeAsMessages() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let photo = try f.message(c.adaChat, .init(text: "here it is", fromMe: true))
        var clock = AppleTime.chatDBValue(from: f.nextDate) + 1_000_000_000
        let feed = try ChangeFeed(store: try f.store(), now: { clock })
        let tap = try f.message(c.adaChat, .init(text: "Loved “here it is”", sender: c.ada, assocGUID: "p:0/\(photo.guid)", assocType: 2000))
        let fallback = try f.message(c.adaChat, .init(text: "Liked “here it is”", sender: c.ada))
        _ = try feed.scan()

        // Delivered and read receipts on the tapback and the folded fallback: nothing to send.
        clock += 10_000_000_000
        for row in [tap.rowid, fallback.rowid] {
            _ = try f.db.query("UPDATE message SET date_delivered = ?, is_delivered = 1, date_read = ?, is_read = 1 WHERE ROWID = ?",
                               [.int(clock - 1_000_000_000), .int(clock - 1_000_000_000), .int(row)])
        }
        let ev = try feed.scan()
        XCTAssertFalse(ev.contains { if case .changed(_, let g, _, _) = $0.0 { return g == tap.guid || g == fallback.guid }; return false })
        XCTAssertFalse(ev.contains { if case .added = $0.0 { return true }; return false })
    }

    func testReplayAfterReconnect() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let old = try f.message(c.benChat, .init(text: "old", fromMe: true))
        let recent = try f.message(c.benChat, .init(text: "just sent", fromMe: true))
        var clock = AppleTime.chatDBValue(from: f.nextDate) + 30_000_000_000
        let feed = try ChangeFeed(store: try f.store(), now: { clock })
        let saved = feed.cursor

        // While disconnected: two messages, a receipt on an old row.
        clock += 60_000_000_000
        try f.message(c.benChat, .init(text: "while away 1", sender: c.ben))
        try f.message(c.adaChat, .init(text: "while away 2", sender: c.ada))
        _ = try f.db.query("UPDATE message SET date_delivered = ? WHERE ROWID = ?", [.int(clock - 1), .int(old.rowid)])

        let fresh = try ChangeFeed(store: try f.store(), now: { clock })
        let ev = try fresh.replay(from: Cursor(token: saved.token)!)
        let k = kinds(ev)
        XCTAssertEqual(k.filter { $0 == "added" }.count, 2)
        XCTAssertTrue(k.contains("changed:receipt"))
        // The row sent just before the cursor is re-sent, in case it was unsent meanwhile.
        XCTAssertTrue(ev.contains { if case .changed(_, let g, _, "unsend") = $0.0 { return g == recent.guid }; return false })
        XCTAssertEqual(ev.last?.1, fresh.cursor)

        // A different database or a cursor from the future: resync.
        XCTAssertThrowsError(try fresh.replay(from: Cursor(dbID: "other", rowid: 1, macTime: clock))) { e in
            XCTAssertEqual((e as? BanterError)?.kind, "cursor_expired")
        }
        XCTAssertThrowsError(try fresh.replay(from: Cursor(dbID: fresh.dbID, rowid: 999_999, macTime: clock)))
        XCTAssertThrowsError(try fresh.replay(from: Cursor(dbID: fresh.dbID, rowid: 1, macTime: clock - ChangeFeed.maxCursorAgeNs - 1)))
    }

    func testCursorTokenIsOpaqueAndRoundTrips() {
        let c = Cursor(dbID: "abc123", rowid: 384_510, macTime: 818_105_275_950_187_008)
        XCTAssertFalse(c.token.contains("|"))
        XCTAssertEqual(Cursor(token: c.token), c)
        XCTAssertNil(Cursor(token: "garbage"))
    }
}

final class ClientIDTests: XCTestCase {
    func testClaimFinishAndExpiry() throws {
        let dir = "/tmp/bt-" + String(UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var now = Date()
        let store = ClientIDStore(path: dir + "/ids.json", now: { now })
        XCTAssertEqual(try store.claim("a"), .fresh)
        XCTAssertEqual(try store.claim("a"), .pending)
        try store.finish("a", result: .object([("result", .string("ok"))]))
        XCTAssertEqual(try store.claim("a"), .done(.object([("result", .string("ok"))])))
        // Released ids can be claimed again.
        XCTAssertEqual(try store.claim("b"), .fresh)
        try store.finish("b", result: nil)
        XCTAssertEqual(try store.claim("b"), .fresh)
        // A day later everything is forgotten.
        now = now.addingTimeInterval(86_401)
        XCTAssertEqual(try store.claim("a"), .fresh)
        let mode = (try FileManager.default.attributesOfItem(atPath: dir + "/ids.json")[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(mode, 0o600)
    }
}
