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
    /// WhatsApp's store for reads (readQueue); the feed holds its own.
    var whatsApp: WhatsAppStore?
    var lastWhatsApp: JSON = .null
    var whatsAppRunning: Bool?
    var subscribed = false
    var lastCaps: [String: String] = [:]
    /// Chats shown typing: who (or ""), and when banter was last told, so a long spell of typing is
    /// told again before banter's 60 s expiry.
    var typingActive: [String: (who: String, told: Date)] = [:]
    /// Each app's row-to-chat candidates, kept a minute.
    var typingCandidates: [String: (at: Date, list: [ChatListTyping.Candidate])] = [:]
    var typingUnmatched = 0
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
        writes.openWhatsApp = { try WhatsAppStore(root: paths.whatsApp, contacts: contacts, caches: paths.caches) }
        do {
            whatsApp = try WhatsAppStore(root: paths.whatsApp, contacts: contacts, caches: paths.caches)
        } catch {
            log("WhatsApp store: \(error)")
        }
        do {
            reads = try MessageStore(paths: paths, contacts: contacts)
            let waFeed = whatsApp == nil ? nil : try? WhatsAppStore(root: paths.whatsApp, contacts: contacts, caches: paths.caches)
            feed = try ChangeFeed(store: try MessageStore(paths: paths, contacts: contacts), whatsApp: waFeed)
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
        // The WhatsApp writes banterd can't do yet.
        if Capability.writeMethods.contains(method), !Capability.whatsAppBuiltMethods.contains("whatsapp." + method),
           ["chat", "guid", "attachment"].contains(where: { WhatsAppID.isWhatsApp(p[$0]?.string ?? "") }) {
            throw BanterError("unavailable", "\(method) isn't built for WhatsApp yet", reason: "not_built")
        }
        switch method {
        case "hello": return try hello(p)
        case "subscribe": return try subscribe(p)
        case "chats.list":
            var before: Date?
            if let b = p["before"]?.string {
                guard let d = AppleTime.parseISO(b) else { throw BanterError.bad("before must be an ISO time") }
                before = d
            }
            let (chats, more) = try mergedChats(limit: Int(p["limit"]?.int ?? 50), before: before)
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
        case "messages.page" where WhatsAppID.isWhatsApp(p["chat"]?.string ?? ""):
            let (msgs, more) = try wa().messagesPage(chat: try str(p, "chat"), beforeRowID: p["before_rowid"]?.int, limit: Int(p["limit"]?.int ?? 50))
            return .object([("messages", .array(msgs)), ("more", .bool(more))])
        case "messages.page":
            let (msgs, more) = try store().messagesPage(chat: try str(p, "chat"), beforeRowID: p["before_rowid"]?.int, limit: Int(p["limit"]?.int ?? 50))
            return .object([("messages", .array(msgs)), ("more", .bool(more))])
        case "messages.search":
            let msgs = try mergedSearch(query: try str(p, "query"), chat: p["chat"]?.string, limit: Int(p["limit"]?.int ?? 50))
            return .object([("messages", .array(msgs))])
        case "attachment.get":
            let variant = p["variant"]?.string ?? "original"
            guard ["original", "jpeg", "thumb"].contains(variant) else { throw BanterError.bad("variant must be original, jpeg or thumb") }
            let guid = try str(p, "guid")
            let f = WhatsAppID.isWhatsApp(guid) ? try wa().attachmentFile(guid: guid, variant: variant)
                                                : try store().attachmentFile(guid: guid, variant: variant)
            let offset = p["offset"]?.int ?? 0
            guard offset >= 0, offset <= f.size else { throw BanterError.bad("offset past the end") }
            let (data, done) = try f.chunk(at: offset)
            return .object([("size", .int(f.size)), ("sha256", .string(f.sha256)), ("mime", .string(f.mime)),
                            ("offset", .int(offset)), ("data", .string(data.base64EncodedString())), ("done", .bool(done))])
        case "contact.photo": return try contactPhoto(p)
        case "send.text" where WhatsAppID.isWhatsApp(p["chat"]?.string ?? ""):
            return try writes.sendWhatsAppText(chat: try str(p, "chat"), text: try str(p, "text"), clientID: try clientID(p),
                                               dryRun: p["dry_run"]?.bool ?? false)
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
        case "react" where WhatsAppID.isWhatsApp(p["chat"]?.string ?? ""):
            return try writes.reactWhatsApp(chat: try str(p, "chat"), guid: try str(p, "guid"), kind: try str(p, "kind"), emoji: p["emoji"]?.string,
                                            remove: p["remove"]?.bool ?? false, clientID: try clientID(p))
        case "reply" where WhatsAppID.isWhatsApp(p["chat"]?.string ?? ""):
            return try writes.replyWhatsApp(chat: try str(p, "chat"), guid: try str(p, "guid"), text: try str(p, "text"), clientID: try clientID(p))
        case "chat.markRead" where WhatsAppID.isWhatsApp(p["chat"]?.string ?? ""):
            return try writes.markReadWhatsApp(chat: try str(p, "chat"), clientID: try clientID(p))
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
        let (agentCaps, session) = agent.status()
        var caps = agentCaps
        if let r = session?["whatsapp_running"]?.bool { whatsAppRunning = r } else if session != nil { whatsAppRunning = nil }
        for m in Capability.writeMethods where caps[m] == nil { caps[m] = "unknown" }
        // An agent that predates WhatsApp says nothing about it: it can't send there.
        if session != nil, session?["whatsapp_running"] == nil {
            for m in Capability.whatsAppMethods { caps[m] = "not_built" }
        }
        if whatsApp == nil { for m in Capability.whatsAppMethods { caps[m] = "not_built" } }
        return caps
    }

    func wa() throws -> WhatsAppStore {
        if let w = whatsApp { return w }
        throw BanterError.notFound("this Mac has no WhatsApp store")
    }

    /// WhatsApp's state for the app's footer: whether it's running on the Mac (it only syncs
    /// then), and when its store last changed. null when this Mac has no WhatsApp.
    func whatsAppStatus() -> JSON {
        guard let w = whatsApp else { return .null }
        return .object([("running", whatsAppRunning.map(JSON.bool) ?? .null), ("synced", .str(AppleTime.iso(w.lastWrite())))])
    }

    /// Both stores' chats, newest activity first.
    func mergedChats(limit: Int, before: Date?) throws -> ([JSON], Bool) {
        let lim = max(1, min(limit, 500))
        let (mine, moreMine) = try store().chatsDated(limit: lim, before: before)
        guard let w = whatsApp else { return (mine.map { $0.0 }, moreMine) }
        let (theirs, moreTheirs) = (try? w.chatsDated(limit: lim, before: before)) ?? ([], false)
        let all = (mine + theirs).sorted { $0.1 > $1.1 }
        return (all.prefix(lim).map { $0.0 }, moreMine || moreTheirs || all.count > lim)
    }

    /// Both stores' hits, newest first. A chat id searches only its own store.
    func mergedSearch(query: String, chat: String?, limit: Int) throws -> [JSON] {
        let lim = max(1, min(limit, 200))
        if let chat, WhatsAppID.isWhatsApp(chat) { return try wa().searchDated(query: query, chat: chat, limit: lim).map { $0.0 } }
        let mine = try store().search(query: query, chat: chat, limit: lim)
        guard chat == nil, let w = whatsApp else { return mine }
        let dated = mine.map { m in (m, m["sent"]?.string.flatMap(AppleTime.parseISO) ?? .distantPast) }
        let theirs = (try? w.searchDated(query: query, chat: nil, limit: lim)) ?? []
        return (dated + theirs).sorted { $0.1 > $1.1 }.prefix(lim).map { $0.0 }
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
            ("whatsapp", whatsAppStatusTracked()),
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
        let wa = feed?.whatsApp?.store
        func message(_ chat: String, _ rowid: Int64) throws -> JSON? {
            if WhatsAppID.isWhatsApp(chat) { return try wa?.messages(pks: [rowid]).first }
            return try store.messages(rowids: [rowid]).first
        }
        do {
            switch e {
            case .added(let chat, let rowid):
                guard let m = try message(chat, rowid) else { return }
                notify("message.added", .object([("chat", .string(chat)), ("message", m), ("cursor", .string(cursor.token))]))
            case .changed(let chat, let guid, let rowid, let what):
                guard let m = try message(chat, rowid) else { return }
                notify("message.changed", .object([("chat", .string(chat)), ("guid", .string(guid)), ("what", .string(what)),
                                                   ("message", m), ("cursor", .string(cursor.token))]))
            case .chatChanged(let chat):
                guard let c = WhatsAppID.isWhatsApp(chat) ? try wa?.chat(id: chat) : try store.chat(guid: chat) else { return }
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
        if let chat = p["chat"]?.string, WhatsAppID.isWhatsApp(chat) {
            // A WhatsApp group's picture, or the person's (their Contacts photo first).
            let w = try wa()
            guard let c = try w.chat(id: chat) else { throw BanterError.notFound("no chat \(chat)") }
            if c["is_group"]?.bool == true {
                if let (d, h) = w.picture(jid: WhatsAppID.jid(chat: chat) ?? "") { data = d; hash = h; sources = [PhotoSource(data: d)] }
            } else if let pid = c["participants"]?[0]?["contact_id"]?.string, let card = contacts.contact(id: pid) {
                load(card)
            } else if let (d, h) = w.picture(jid: WhatsAppID.jid(chat: chat) ?? "") {
                data = d; hash = h; sources = [PhotoSource(data: d)]
            }
        } else if let cid = p["contact_id"]?.string, WhatsAppID.isWhatsApp(cid) {
            if let (d, h) = try wa().picture(jid: String(cid.dropFirst(WhatsAppID.prefix.count))) { data = d; hash = h; sources = [PhotoSource(data: d)] }
        } else if let chat = p["chat"]?.string {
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
            if ticks % 40 == 0 { checkCapabilities(); checkWhatsApp() }
            // Every 2 s, while the Mac is unlocked and agent can read Messages or WhatsApp.
            if ticks % 8 == 0, lastCaps["typing.set"] == "ok" || lastCaps["whatsapp.send.text"] == "ok" { checkTyping() }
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

    /// Tracks what hello last said about WhatsApp, so whatsapp.changed goes out only on a change.
    func whatsAppStatusTracked() -> JSON {
        let s = whatsAppStatus()
        lastWhatsApp = s
        return s
    }

    /// whatsapp.changed: WhatsApp started or quit on the Mac, or, while it isn't running, its
    /// store changed anyway (a sync at quit).
    func checkWhatsApp() {
        guard subscribed, whatsApp != nil else { return }
        let s = whatsAppStatus()
        let runningChanged = s["running"] != lastWhatsApp["running"]
        let syncedChanged = s["running"]?.bool != true && s["synced"] != lastWhatsApp["synced"]
        guard runningChanged || syncedChanged else { return }
        lastWhatsApp = s
        notify("whatsapp.changed", .object([("whatsapp", s)]))
    }

    func candidates(_ app: String) -> [ChatListTyping.Candidate] {
        if let c = typingCandidates[app], Date().timeIntervalSince(c.at) < 60 { return c.list }
        let list = readQueue.sync { () -> [ChatListTyping.Candidate] in
            (try? (app == "whatsapp" ? whatsApp?.typingCandidates() : reads?.typingCandidates())) ?? []
        }
        typingCandidates[app] = (Date(), list)
        return list
    }

    /// `typing` notifications from what agent sees: the transcript of the chat Messages has open,
    /// and the chat-list rows on screen in Messages and WhatsApp that show someone typing. A row
    /// is matched to a chat by name; one no chat or two chats could be is skipped. Typing stops
    /// when the chat's row (or transcript) is read again without it.
    func checkTyping() {
        guard let r = try? agent.call("typing.status", timeout: 2) else { return }
        let rows = (r["rows"]?.array ?? []).compactMap(TypingRow.init(json:))
        let lists = Set((r["lists"]?.array ?? []).compactMap { $0.string })
        let open = r["known"]?.bool == true ? r["chat"]?.string : nil
        let now = Self.typingNow(open: open, openActive: r["active"]?.bool == true, rows: rows) { [self] app in candidates(app) }
        // A row that just started typing may belong to a chat newer than the cached names.
        var state = now
        if state.unmatched > 0, rows.contains(where: { r in typingCandidates[r.app].map { Date().timeIntervalSince($0.at) > 5 } ?? false }) {
            typingCandidates = [:]
            state = Self.typingNow(open: open, openActive: r["active"]?.bool == true, rows: rows) { [self] app in candidates(app) }
        }
        if state.unmatched != typingUnmatched {
            if state.unmatched > 0 { log("typing: \(state.unmatched) typing row(s) matched no single chat") }
            typingUnmatched = state.unmatched
        }
        let date = Date()
        for (chat, _) in typingActive where state.active[chat] == nil {
            let app = WhatsAppID.isWhatsApp(chat) ? "whatsapp" : "messages"
            // Unread lists say nothing; banter lets it expire.
            guard lists.contains(app) || chat == open else { continue }
            typingActive[chat] = nil
            notify("typing", .object([("chat", .string(chat)), ("active", .bool(false))]))
        }
        for (chat, who) in state.active {
            if let a = typingActive[chat], a.who == who, date.timeIntervalSince(a.told) < 30 { continue }
            typingActive[chat] = (who, date)
            var p: [(String, JSON)] = [("chat", .string(chat)), ("active", .bool(true))]
            if !who.isEmpty { p.append(("who", .string(who))) }
            notify("typing", .object(p))
        }
    }

    /// The chats typing now, with who ("" when unnamed), and how many typing rows matched no
    /// single chat.
    static func typingNow(open: String?, openActive: Bool, rows: [TypingRow],
                          candidates: (String) -> [ChatListTyping.Candidate]) -> (active: [String: String], unmatched: Int) {
        var active: [String: String] = [:]
        var unmatched = 0
        if let open, openActive { active[open] = "" }
        for row in rows {
            guard let chat = ChatListTyping.chat(forRow: row.label, candidates: candidates(row.app)) else { unmatched += 1; continue }
            if active[chat]?.isEmpty ?? true { active[chat] = row.who }
        }
        return (active, unmatched)
    }
}
