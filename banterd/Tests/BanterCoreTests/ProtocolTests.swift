import XCTest
@testable import BanterCore

final class Captured {
    private let lock = NSLock()
    private var lines: [JSON] = []
    lazy var writer = LineWriter { [self] line in
        XCTAssertFalse(line.contains("\n"))
        let j = try! JSON.parse(line)
        lock.lock(); lines.append(j); lock.unlock()
    }

    func wait(timeout: TimeInterval = 5, _ match: (JSON) -> Bool) -> JSON? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let found = lines.first(where: match)
            lock.unlock()
            if let found { return found }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return nil
    }

    func response(_ id: Int64) -> JSON? { wait { $0["id"]?.int == id } }
    var all: [JSON] { lock.lock(); defer { lock.unlock() }; return lines }
}

final class ServeProtocolTests: XCTestCase {
    func request(_ s: Server, _ id: Int64, _ method: String, _ params: JSON) {
        s.handleLine(JSON.object([("jsonrpc", .string("2.0")), ("id", .int(id)), ("method", .string(method)), ("params", params)]).serialized())
    }

    func testHelloListPageAndErrors() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        try f.message(c.adaChat, .init(text: "hello", sender: c.ada))
        let out = Captured()
        let s = Server(paths: f.paths, out: out.writer)

        request(s, 1, "hello", .object([("protocol", .int(1)), ("client", .string("banter/0.1.0"))]))
        let hello = try XCTUnwrap(out.response(1)?["result"])
        XCTAssertEqual(hello["server"]?.string, "banterd/0.1.0")
        XCTAssertNotNil(hello["db_id"]?.string)
        XCTAssertNotNil(hello["cursor"]?.string)
        XCTAssertEqual(hello["capabilities"]?["react"]?.string, "agent_down")
        XCTAssertEqual(hello["capabilities"]?.object?.map { $0.0 }, Capability.writeMethods)

        request(s, 2, "hello", .object([("protocol", .int(2))]))
        let bad = try XCTUnwrap(out.response(2)?["error"])
        XCTAssertEqual(bad["code"]?.int, -32602)
        XCTAssertEqual(bad["data"]?["kind"]?.string, "bad_request")
        XCTAssertEqual(bad["data"]?["supported"]?.array, [.int(1)])

        request(s, 3, "chats.list", .object([("limit", .int(10)), ("before", .null)]))
        XCTAssertEqual(out.response(3)?["result"]?["chats"]?.array?.count, 1)

        request(s, 4, "messages.page", .object([("chat", .string(c.adaChat)), ("before_rowid", .null), ("limit", .int(50))]))
        XCTAssertEqual(out.response(4)?["result"]?["messages"]?[0]?["parts"]?[0]?["text"]?.string, "hello")

        request(s, 5, "messages.page", .object([("chat", .string("any;-;missing"))]))
        XCTAssertEqual(out.response(5)?["error"]?["data"]?["kind"]?.string, "not_found")

        request(s, 6, "no.such.method", .object([]))
        XCTAssertEqual(out.response(6)?["error"]?["code"]?.int, -32601)

        s.handleLine("{not json")
        XCTAssertNotNil(out.wait { $0["error"]?["code"]?.int == -32700 })

        request(s, 7, "send.text", .object([("chat", .string(c.adaChat)), ("text", .string("hi")), ("client_id", .string("c-1"))]))
        XCTAssertEqual(out.response(7)?["error"]?["data"]?["kind"]?.string, "agent_down")

        request(s, 8, "react", .object([("chat", .string(c.adaChat)), ("guid", .string("x")), ("part", .int(0)), ("kind", .string("love")), ("client_id", .string("c-2"))]))
        XCTAssertEqual(out.response(8)?["error"]?["data"]?["kind"]?.string, "agent_down")
    }

    func testSubscribeStreamsLiveEvents() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let first = try f.message(c.adaChat, .init(text: "before", fromMe: true))
        let out = Captured()
        let s = Server(paths: f.paths, out: out.writer)
        s.pollInterval = 0.05
        s.startWatching()
        request(s, 1, "subscribe", .object([("cursor", .null)]))
        let sub = try XCTUnwrap(out.response(1)?["result"])
        XCTAssertEqual(sub["replayed"]?.int, 0)

        let m = try f.message(c.adaChat, .init(text: "live one", sender: c.ada, date: AppleTime.nowChatDB))
        let added = try XCTUnwrap(out.wait { $0["method"]?.string == "message.added" })
        XCTAssertNil(added["id"])
        XCTAssertEqual(added["params"]?["message"]?["guid"]?.string, m.guid)
        XCTAssertEqual(added["params"]?["chat"]?.string, c.adaChat)
        let changed = try XCTUnwrap(out.wait { $0["method"]?.string == "chat.changed" })
        XCTAssertEqual(changed["params"]?["chat"]?["unread"]?.int, 1)

        try f.message(c.adaChat, .init(text: "Liked", sender: c.ada, assocGUID: "p:0/\(first.guid)", assocType: 2001))
        let react = try XCTUnwrap(out.wait { $0["params"]?["what"]?.string == "reactions" })
        XCTAssertEqual(react["params"]?["message"]?["reactions"]?[0]?["kind"]?.string, "like")
        XCTAssertFalse(out.all.contains { $0["params"]?["message"]?["parts"]?[0]?["text"]?.string == "Liked" }, "tapbacks are never messages")

        // Reconnect with the last cursor: a fresh serve replays what it missed.
        let cursor = try XCTUnwrap(react["params"]?["cursor"]?.string)
        try f.message(c.benChat, .init(text: "missed", sender: c.ben))
        let out2 = Captured()
        let s2 = Server(paths: f.paths, out: out2.writer)
        request(s2, 9, "subscribe", .object([("cursor", .string(cursor))]))
        let r = try XCTUnwrap(out2.response(9)?["result"])
        XCTAssertGreaterThanOrEqual(r["replayed"]?.int ?? 0, 2)
        let idx = out2.all.firstIndex { $0["id"]?.int == 9 }!
        XCTAssertTrue(out2.all[..<idx].contains { $0["method"]?.string == "message.added" && $0["params"]?["message"]?["parts"]?[0]?["text"]?.string == "missed" })

        request(s2, 10, "subscribe", .object([("cursor", .string("bogus"))]))
        XCTAssertEqual(out2.response(10)?["error"]?["data"]?["kind"]?.string, "cursor_expired")
    }

    func testContactPhotoAndAttachmentOverTheWire() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let m = try f.message(c.adaChat, .init(sender: c.ada))
        try f.attach(m.rowid, guid: "ATT-DOC", name: "notes.pdf", mime: "application/pdf", uti: "com.adobe.pdf", data: Data("%PDF-1.4 synthetic".utf8))
        let out = Captured()
        let s = Server(paths: f.paths, out: out.writer)
        let ada = try XCTUnwrap(ContactBook(root: f.paths.addressBookRoot).contact(forHandle: c.ada))

        request(s, 1, "contact.photo", .object([("contact_id", .string(ada.id)), ("size", .string("full")), ("known_hash", .null)]))
        let p = try XCTUnwrap(out.response(1)?["result"])
        XCTAssertEqual(p["status"]?.string, "ok")
        XCTAssertEqual(p["hash"]?.string, ada.photoHash)
        XCTAssertEqual(Data(base64Encoded: p["data"]!.string!), Fixture.fakeJPEG("ada-full"))
        request(s, 2, "contact.photo", .object([("contact_id", .string(ada.id)), ("known_hash", .string(ada.photoHash!))]))
        XCTAssertEqual(out.response(2)?["result"]?["status"]?.string, "unchanged")
        request(s, 3, "contact.photo", .object([("contact_id", .string("handle:+14155550199"))]))
        XCTAssertEqual(out.response(3)?["result"]?["status"]?.string, "none")

        request(s, 4, "attachment.get", .object([("guid", .string("ATT-DOC")), ("variant", .string("original")), ("offset", .int(0))]))
        let a = try XCTUnwrap(out.response(4)?["result"])
        XCTAssertEqual(a["done"]?.bool, true)
        XCTAssertEqual(a["mime"]?.string, "application/pdf")
        XCTAssertEqual(a["sha256"]?.string, SHA256.hex(Data("%PDF-1.4 synthetic".utf8)))
        request(s, 5, "attachment.get", .object([("guid", .string("ATT-DOC")), ("variant", .string("huge"))]))
        XCTAssertEqual(out.response(5)?["error"]?["data"]?["kind"]?.string, "bad_request")
    }

    func testNoDatabase() throws {
        var paths = BanterPaths(home: "/tmp/bt-none-" + UUID().uuidString.prefix(6))
        paths.chatDB = "/tmp/bt-does-not-exist/chat.db"
        let out = Captured()
        let s = Server(paths: paths, out: out.writer)
        request(s, 1, "hello", .object([("protocol", .int(1))]))
        XCTAssertEqual(out.response(1)?["error"]?["data"]?["kind"]?.string, "no_db_access")
        let doctor = Doctor(paths: paths).report()
        XCTAssertEqual(doctor["ok"]?.bool, false)
        XCTAssertEqual(doctor["chat_db"]?["readable"]?.bool, false)
    }
}

final class MCPTests: XCTestCase {
    func call(_ m: MCPServer, _ id: Int64, _ method: String, _ params: JSON = .object([])) -> JSON? {
        m.handle(JSON.object([("jsonrpc", .string("2.0")), ("id", .int(id)), ("method", .string(method)), ("params", params)]).serialized())
    }

    func tool(_ m: MCPServer, _ name: String, _ args: [(String, JSON)]) throws -> JSON {
        let r = try XCTUnwrap(call(m, 9, "tools/call", .object([("name", .string(name)), ("arguments", .object(args))]))?["result"])
        let text = r["content"]?[0]?["text"]?.string ?? ""
        if r["isError"]?.bool == true { return .object([("error", .string(text))]) }
        return (try? JSON.parse(text)) ?? .string(text)
    }

    func testToolsReadPassively() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        try f.message(c.group, .init(text: "who brings snacks", sender: c.ada))
        try f.message(c.adaChat, .init(text: "trail at 7?", sender: c.ada))
        try f.message(c.adaChat, .init(text: "yes", fromMe: true))
        let m = MCPServer(paths: f.paths, out: LineWriter { _ in })

        let initR = try XCTUnwrap(call(m, 1, "initialize", .object([("protocolVersion", .string("2025-06-18"))]))?["result"])
        XCTAssertEqual(initR["serverInfo"]?["name"]?.string, "banterd")
        XCTAssertNil(m.handle("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"))
        let names = call(m, 2, "tools/list")?["result"]?["tools"]?.array?.compactMap { $0["name"]?.string }
        XCTAssertEqual(names, ["list_chats", "read_chat", "search_messages", "get_attachment", "find_contact", "check_access", "send_message"])
        XCTAssertFalse(names!.contains { ["react", "edit", "unsend", "mark_read"].contains($0) })

        let chats = try tool(m, "list_chats", [("limit", .int(5))])
        XCTAssertEqual(chats["chats"]?[0]?["name"]?.string, "Ada Example")
        XCTAssertEqual(try tool(m, "list_chats", [("query", .string("ada"))])["chats"]?.array?.count, 2) // Ada's chat and the group she's in

        let read = try tool(m, "read_chat", [("with", .string("Ada"))])
        XCTAssertEqual(read["chat"]?.string, c.adaChat)
        XCTAssertEqual(read["messages"]?.array?.map { $0["text"]?.string }, ["trail at 7?", "yes"])
        XCTAssertEqual(read["messages"]?[1]?["from"]?.string, "me")
        XCTAssertEqual(try tool(m, "read_chat", [("with", .string("4155550101"))])["chat"]?.string, c.adaChat)
        // Reading didn't mark anything read.
        XCTAssertEqual(try f.store().chat(guid: c.adaChat)?["unread"]?.int, 1)

        XCTAssertEqual(try tool(m, "search_messages", [("query", .string("TRAIL"))])["messages"]?.array?.count, 1)
        XCTAssertEqual(try tool(m, "find_contact", [("query", .string("ben"))])["contacts"]?[0]?["chats"]?.array, [.string(c.benChat)])
        XCTAssertNotNil(try tool(m, "check_access", [])["chat_db"])
        XCTAssertNotNil(try tool(m, "read_chat", [("with", .string("nobody at all"))])["error"])
        // Sending needs the agent; without it the tool says so.
        XCTAssertEqual(try tool(m, "send_message", [("to", .string("Ada")), ("text", .string("hi"))])["error"]?.string?.hasPrefix("agent_down"), true)
    }
}
