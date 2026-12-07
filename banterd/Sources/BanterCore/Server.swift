import Foundation

/// Line-oriented output shared by every thread: one JSON object per line on stdout.
public final class LineWriter {
    private let lock = NSLock()
    private let write: (String) -> Void

    public init(write: @escaping (String) -> Void = { line in
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }) {
        self.write = write
    }

    public func send(_ j: JSON) {
        let line = j.serialized()
        lock.lock()
        write(line)
        lock.unlock()
    }
}

/// `banterd serve`: protocol v1 (docs/protocol.md) over stdin and stdout.
public final class Server {
    let paths: BanterPaths
    let contacts: ContactBook
    let out: LineWriter
    let agent: AgentClient
    let writes: Writes
    let readQueue = DispatchQueue(label: "banterd.reads")
    let feedQueue = DispatchQueue(label: "banterd.feed")
    let writeQueue = DispatchQueue(label: "banterd.writes", attributes: .concurrent)
    var reads: MessageStore?
    var feed: ChangeFeed?
    var subscribed = false
    var lastCaps: [String: String] = [:]
    var lastTyping: (String?, Bool)?
    var contactSnapshot: [String: String] = [:]
    var openError: BanterError?
    public var pollInterval: TimeInterval = 0.25

    public init(paths: BanterPaths, out: LineWriter = LineWriter(), agent: AgentClient? = nil) {
        self.paths = paths
        self.out = out
        let contacts = ContactBook(root: paths.addressBookRoot)
        self.contacts = contacts
        self.agent = agent ?? AgentClient(path: paths.agentSocket)
        self.writes = Writes(paths: paths, agent: self.agent, clientIDs: ClientIDStore(path: paths.clientIDs)) {
            try MessageStore(paths: paths, contacts: contacts)
        }
        do {
            reads = try MessageStore(paths: paths, contacts: contacts)
            feed = try ChangeFeed(store: try MessageStore(paths: paths, contacts: contacts))
        } catch let e as BanterError {
            openError = e
        } catch {
            openError = BanterError("no_db_access", "\(error)")
        }
        contactSnapshot = Self.snapshot(contacts)
        writes.cleanOutbox()
    }

    static func snapshot(_ c: ContactBook) -> [String: String] {
        Dictionary(c.contacts.map { ($0.id, "\($0.name)|\($0.handles.joined(separator: ","))|\($0.photoHash ?? "")") }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: loop

    /// Reads requests until stdin closes, then exits.
    public func run() -> Never {
        startWatching()
        while let line = readLine(strippingNewline: true) {
            handleLine(line)
        }
        exit(0)
    }

    public func handleLine(_ line: String) {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let req: JSON
        do { req = try JSON.parse(line) } catch {
            out.send(.object([("jsonrpc", .string("2.0")), ("id", .null),
                              ("error", .object([("code", .int(-32700)), ("message", .string("parse error")), ("data", .object([("kind", .string("bad_request"))]))]))]))
            return
        }
        let id = req["id"] ?? .null
        guard let method = req["method"]?.string else {
            reply(id, error: BanterError.bad("missing method"))
            return
        }
        let params = req["params"] ?? .object([])
        let queue: DispatchQueue
        switch method {
        case "hello", "subscribe": queue = feedQueue
        case "chats.list", "chats.find", "contacts.search", "messages.page", "messages.search", "attachment.get", "contact.photo": queue = readQueue
        default: queue = writeQueue
        }
        queue.async { [self] in
            do {
                let result = try dispatch(method, params)
                if !id.isNull { reply(id, result: result) }
            } catch let e as BanterError {
                if !id.isNull { reply(id, error: e) }
            } catch {
                if !id.isNull { reply(id, error: BanterError("internal", "\(error)")) }
            }
        }
    }

    func reply(_ id: JSON, result: JSON) {
        out.send(.object([("jsonrpc", .string("2.0")), ("id", id), ("result", result)]))
    }

    func reply(_ id: JSON, error: BanterError) {
        var e = error
        if e.kind == "bad_request", e.message.hasPrefix("unknown method") {
            out.send(.object([("jsonrpc", .string("2.0")), ("id", id), ("error", .object([("code", .int(-32601)), ("message", .string(e.message)), ("data", .object([("kind", .string("bad_request"))]))]))]))
            return
        }
        if e.kind == "unavailable", e.reason == nil { e.reason = "unknown" }
        out.send(.object([("jsonrpc", .string("2.0")), ("id", id), ("error", e.json)]))
    }

    func notify(_ method: String, _ params: JSON) {
        out.send(.object([("jsonrpc", .string("2.0")), ("method", .string(method)), ("params", params)]))
    }

    // MARK: dispatch

    func store() throws -> MessageStore {
        if let r = reads { return r }
        throw openError ?? BanterError("no_db_access", "chat.db isn't open")
    }

    func str(_ p: JSON, _ k: String) throws -> String {
        guard let v = p[k]?.string, !v.isEmpty else { throw BanterError.bad("missing \(k)") }
        return v
    }

    func clientID(_ p: JSON) throws -> String { try str(p, "client_id") }

    func strings(_ p: JSON, _ k: String) throws -> [String] {
        guard let a = p[k]?.array else { throw BanterError.bad("\(k) must be a list") }
        let list = a.compactMap { $0.string }
        guard list.count == a.count else { throw BanterError.bad("\(k) must be a list of strings") }
        return list
    }

    public func dispatch(_ method: String, _ p: JSON) throws -> JSON {
        switch method {
        case "hello": return try hello(p)
        case "subscribe": return try subscribe(p)
        case "chats.list":
            var before: Date?
            if let b = p["before"]?.string {
                guard let d = AppleTime.parseISO(b) else { throw BanterError.bad("before must be an ISO time") }
                before = d
            }
            let (chats, more) = try store().chats(limit: Int(p["limit"]?.int ?? 50), before: before)
            return .object([("chats", .array(chats)), ("more", .bool(more))])
        case "chats.find":
            let handles = try Handles.parse(try strings(p, "to"))
            let s = try store()
            return .object([("chat", try s.findChat(handles: handles).flatMap { try s.chat(guid: $0) } ?? .null)])
        case "contacts.search":
            let q = try str(p, "query")
            let limit = Int(min(max(p["limit"]?.int ?? 10, 1), 50))
            return .object([("contacts", .array(contacts.search(q, limit: limit).map { c in
                .object([("contact_id", .string(c.id)), ("name", .string(c.name)),
                         ("handles", .array(c.handles.map { .string(Handles.normalize($0) ?? $0) })), ("photo_hash", .str(c.photoHash))])
            }))])
        case "messages.page":
            let (msgs, more) = try store().messagesPage(chat: try str(p, "chat"), beforeRowID: p["before_rowid"]?.int, limit: Int(p["limit"]?.int ?? 50))
            return .object([("messages", .array(msgs)), ("more", .bool(more))])
        case "messages.search":
            let msgs = try store().search(query: try str(p, "query"), chat: p["chat"]?.string, limit: Int(p["limit"]?.int ?? 50))
            return .object([("messages", .array(msgs))])
        case "attachment.get":
            let variant = p["variant"]?.string ?? "original"
            guard ["original", "jpeg", "thumb"].contains(variant) else { throw BanterError.bad("variant must be original, jpeg or thumb") }
            let f = try store().attachmentFile(guid: try str(p, "guid"), variant: variant)
            let offset = p["offset"]?.int ?? 0
            guard offset >= 0, offset <= f.size else { throw BanterError.bad("offset past the end") }
            let (data, done) = try f.chunk(at: offset)
            return .object([("size", .int(f.size)), ("sha256", .string(f.sha256)), ("mime", .string(f.mime)),
                            ("offset", .int(offset)), ("data", .string(data.base64EncodedString())), ("done", .bool(done))])
        case "contact.photo": return try contactPhoto(p)
        case "send.text":
            return try writes.sendText(chat: try str(p, "chat"), text: try str(p, "text"), clientID: try clientID(p))
        case "chat.create":
            return try writes.createChat(to: try strings(p, "to"), text: try str(p, "text"), clientID: try clientID(p),
                                         allowSMS: p["allow_sms"]?.bool ?? false, dryRun: p["dry_run"]?.bool ?? false)
        case "send.file":
            guard let size = p["size"]?.int else { throw BanterError.bad("missing size") }
            return try writes.beginFile(chat: try str(p, "chat"), name: try str(p, "name"), size: size, sha256: try str(p, "sha256"), clientID: try clientID(p))
        case "send.file.chunk":
            guard let offset = p["offset"]?.int else { throw BanterError.bad("missing offset") }
            guard let data = Data(base64Encoded: p["data"]?.string ?? "") else { throw BanterError.bad("data must be base64") }
            guard data.count <= Media.chunkSize else { throw BanterError.bad("chunks are at most 256 KiB of base64") }
            return try writes.fileChunk(clientID: try clientID(p), offset: offset, data: data)
        case "react":
            return try writes.react(chat: try str(p, "chat"), guid: try str(p, "guid"), part: Int(p["part"]?.int ?? 0),
                                    kind: try str(p, "kind"), emoji: p["emoji"]?.string, remove: p["remove"]?.bool ?? false, clientID: try clientID(p))
        case "reply":
            return try writes.reply(chat: try str(p, "chat"), guid: try str(p, "guid"), part: Int(p["part"]?.int ?? 0), text: try str(p, "text"), clientID: try clientID(p))
        case "edit":
            return try writes.edit(guid: try str(p, "guid"), part: Int(p["part"]?.int ?? 0), text: try str(p, "text"), clientID: try clientID(p))
        case "unsend":
            return try writes.unsend(guid: try str(p, "guid"), part: Int(p["part"]?.int ?? 0), clientID: try clientID(p))
        case "chat.markRead":
            return try writes.markRead(chat: try str(p, "chat"), clientID: try clientID(p))
        case "attachment.download":
            let r = try writes.downloadAttachment(guid: try str(p, "attachment"), clientID: try clientID(p))
            // The change feed only fingerprints recent rows, so say it here too: the app swaps the
            // placeholder for the photo.
            if let m = r["message"], let chat = m["chat"]?.string, let g = m["guid"]?.string, let rowid = m["rowid"]?.int {
                feedQueue.async { [self] in
                    guard subscribed, let feed else { return }
                    emit(.changed(chat: chat, guid: g, rowid: rowid, what: "attachment"), feed.cursor)
                }
            }
            return r
        case "typing.set":
            guard let on = p["on"]?.bool else { throw BanterError.bad("missing on") }
            return try writes.setTyping(chat: try str(p, "chat"), on: on)
        default:
            throw BanterError.bad("unknown method \(method)")
        }
    }

    func capabilities() -> [String: String] {
        var caps = agent.capabilities()
        for m in Capability.writeMethods where caps[m] == nil { caps[m] = "unknown" }
        return caps
    }

    func hello(_ p: JSON) throws -> JSON {
        guard let v = p["protocol"]?.int else { throw BanterError.bad("missing protocol") }
        guard v == BanterVersion.protocolVersion else {
            throw BanterError("bad_request", "protocol \(v) isn't supported", extra: [("supported", .array([.int(BanterVersion.protocolVersion)]))])
        }
        if let e = openError { throw e }
        let caps = capabilities()
        lastCaps = caps
        return .object([
            ("server", .string(BanterVersion.server)),
            ("macos", .string(BanterVersion.macOS)),
            ("db_id", .string(feed?.dbID ?? "")),
            ("capabilities", Capability.json(caps)),
            ("cursor", .string(feed?.cursor.token ?? "")),
        ])
    }

    /// Runs on feedQueue, so replayed events go out before the result and before live ones.
    func subscribe(_ p: JSON) throws -> JSON {
        guard let feed else { throw openError ?? BanterError("no_db_access", "chat.db isn't open") }
        var replayed = 0
        if let token = p["cursor"]?.string {
            guard let c = Cursor(token: token) else { throw BanterError("cursor_expired", "unreadable cursor") }
            let events = try feed.replay(from: c)
            for (e, cur) in events { emit(e, cur) }
            replayed = events.count
        } else {
            _ = try feed.scan() // move to now without sending
            _ = feed.dataChanged()
        }
        subscribed = true
        return .object([("cursor", .string(feed.cursor.token)), ("replayed", .int(Int64(replayed)))])
    }

    func emit(_ e: ChangeEvent, _ cursor: Cursor) {
        guard let store = feed?.store else { return }
        do {
            switch e {
            case .added(let chat, let rowid):
                guard let m = try store.messages(rowids: [rowid]).first else { return }
                notify("message.added", .object([("chat", .string(chat)), ("message", m), ("cursor", .string(cursor.token))]))
            case .changed(let chat, let guid, let rowid, let what):
                guard let m = try store.messages(rowids: [rowid]).first else { return }
                notify("message.changed", .object([("chat", .string(chat)), ("guid", .string(guid)), ("what", .string(what)),
                                                   ("message", m), ("cursor", .string(cursor.token))]))
            case .chatChanged(let chat):
                guard let c = try store.chat(guid: chat) else { return }
                notify("chat.changed", .object([("chat", c), ("cursor", .string(cursor.token))]))
            }
        } catch {
            log("event failed: \(error)")
        }
    }

    func contactPhoto(_ p: JSON) throws -> JSON {
        let size = p["size"]?.string ?? "thumb"
        let known = p["known_hash"]?.string
        let photoSize: ContactBook.PhotoSize = size == "full" ? .full : .thumb
        var data: Data?
        var sources: [PhotoSource] = []
        var hash: String?
        func load(_ c: Contact) {
            hash = c.photoHash
            if hash != nil, hash != known {
                data = contacts.photo(id: c.id, size: photoSize)
                sources = contacts.photoSources(id: c.id)
            }
        }
        if let chat = p["chat"]?.string {
            if let (d, h) = try store().groupPhoto(chat: chat) { data = d; hash = h; sources = [PhotoSource(data: d)] }
            else if let s = try? store(), let row = try s.chatRow(guid: chat), row.style != 43,
                    let h = try s.participants(chatRowID: row.rowid).first, let c = contacts.contact(forHandle: h) {
                load(c)
            }
        } else if let cid = p["contact_id"]?.string {
            if cid.hasPrefix("handle:") { return .object([("status", .string("none"))]) }
            guard let c = contacts.contact(id: cid) else { throw BanterError.notFound("no contact \(cid)") }
            load(c)
        } else {
            throw BanterError.bad("contact_id or chat is required")
        }
        guard let h = hash else { return .object([("status", .string("none"))]) }
        if h == known { return .object([("status", .string("unchanged"))]) }
        guard var d = data else { return .object([("status", .string("none"))]) }
        // Square, filling any circle out to the corners (PhotoSquare); where that can't run
        // (no ImageIO, or an image it can't read), the photo as it is.
        if let square = try? Media.squarePhoto(sources, maxPixels: size == "thumb" ? 256 : nil) {
            d = square
        } else if size == "thumb" || imageMime(d) != "image/jpeg" {
            d = (try? Media.jpeg(fromData: d, maxPixels: size == "thumb" ? 256 : nil)) ?? d
        }
        return .object([("status", .string("ok")), ("hash", .string(h)), ("mime", .string(imageMime(d))), ("data", .string(d.base64EncodedString()))])
    }

    // MARK: watching

    func startWatching() {
        let timer = DispatchSource.makeTimerSource(queue: feedQueue)
        var ticks = 0
        timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
        timer.setEventHandler { [self] in
            ticks += 1
            guard subscribed, let feed else { return }
            if feed.dataChanged() {
                do {
                    for (e, c) in try feed.scan() { emit(e, c) }
                } catch {
                    log("scan failed: \(error)")
                }
            }
            if ticks % 20 == 0 { checkContacts() }
            if ticks % 40 == 0 { checkCapabilities() }
            if ticks % 8 == 0, lastCaps["typing.set"] == "ok" { checkTyping() }
        }
        timer.resume()
        watchTimer = timer
    }

    var watchTimer: DispatchSourceTimer?

    func checkContacts() {
        guard contacts.currentFingerprint() != contacts.fingerprint else { return }
        contacts.reload()
        let now = Self.snapshot(contacts)
        let changed = now.filter { contactSnapshot[$0.key] != $0.value }.map { $0.key }
        contactSnapshot = now
        guard !changed.isEmpty else { return }
        let list: [JSON] = changed.compactMap { id in
            guard let c = contacts.contact(id: id) else { return nil }
            return .object([("contact_id", .string(c.id)), ("name", .string(c.name)), ("handles", .array(c.handles.map(JSON.string))), ("photo_hash", .str(c.photoHash))])
        }
        notify("contacts.changed", .object([("contacts", .array(list))]))
    }

    func checkCapabilities() {
        let caps = capabilities()
        if caps != lastCaps {
            lastCaps = caps
            notify("capabilities.changed", .object([("capabilities", Capability.json(caps))]))
        }
    }

    func checkTyping() {
        guard let r = try? agent.call("typing.status", timeout: 2), r["known"]?.bool == true else { return }
        let now: (String?, Bool) = (r["chat"]?.string, r["active"]?.bool ?? false)
        if let last = lastTyping, last.0 == now.0, last.1 == now.1 { return }
        if let last = lastTyping, let lc = last.0, last.1, lc != now.0 {
            notify("typing", .object([("chat", .string(lc)), ("active", .bool(false))]))
        }
        lastTyping = now
        if let c = now.0 { notify("typing", .object([("chat", .string(c)), ("active", .bool(now.1))])) }
    }
}
