import Foundation

/// `banterd mcp`: MCP over stdio on the same core, for agents through Executor. Read tools are
/// passive (nothing is marked read). send_message is the only write; Executor asks first.
/// Rich actions stay out until they are built and tested for the app.
public final class MCPServer {
    let paths: BanterPaths
    let contacts: ContactBook
    let store: MessageStore?
    let whatsApp: WhatsAppStore?
    let openError: BanterError?
    let writes: Writes
    let agent: AgentClient
    let out: LineWriter

    public init(paths: BanterPaths, out: LineWriter = LineWriter(), agent: AgentClient? = nil) {
        self.paths = paths
        self.out = out
        let contacts = ContactBook(root: paths.addressBookRoot)
        self.contacts = contacts
        self.agent = agent ?? AgentClient(path: paths.agentSocket)
        var s: MessageStore?
        var err: BanterError?
        do { s = try MessageStore(paths: paths, contacts: contacts) } catch let e as BanterError { err = e } catch { err = BanterError("no_db_access", "\(error)") }
        store = s
        openError = err
        writes = Writes(paths: paths, agent: self.agent, clientIDs: ClientIDStore(path: paths.clientIDs)) { try MessageStore(paths: paths, contacts: contacts) }
        writes.openWhatsApp = { try WhatsAppStore(root: paths.whatsApp, contacts: contacts, caches: paths.caches) }
        whatsApp = (try? WhatsAppStore(root: paths.whatsApp, contacts: contacts, caches: paths.caches)) ?? nil
    }

    public func run() -> Never {
        while let line = readLine(strippingNewline: true) {
            if let reply = handle(line) { out.send(reply) }
        }
        exit(0)
    }

    static func schema(_ props: [(String, JSON)], required: [String] = []) -> JSON {
        .object([("type", .string("object")), ("properties", .object(props)), ("required", .array(required.map(JSON.string)))])
    }
    static func prop(_ type: String, _ desc: String) -> JSON { .object([("type", .string(type)), ("description", .string(desc))]) }

    static let tools: [JSON] = [
        .object([("name", .string("list_chats")),
                 ("description", .string("List conversations on the Mac, newest activity first: Messages (iMessage, SMS, RCS) and WhatsApp, each with its service, name, unread count and last message.")),
                 ("annotations", .object([("readOnlyHint", .bool(true))])),
                 ("inputSchema", schema([("limit", prop("integer", "How many (default 20, max 200)")),
                                         ("query", prop("string", "Only chats whose name or participants match")),
                                         ("service", prop("string", "Only this service: messages (iMessage, SMS, RCS) or whatsapp"))]))]),
        .object([("name", .string("read_chat")),
                 ("description", .string("Read messages from one conversation, oldest first within the page. Identify it by chat id (WhatsApp chats start with whatsapp:), or by a phone number, email or contact name (their Messages chat, else their WhatsApp chat; service picks one). Or give around, a message guid, for the messages either side of it. Reading never marks anything read.")),
                 ("annotations", .object([("readOnlyHint", .bool(true))])),
                 ("inputSchema", schema([("chat", prop("string", "Chat id from list_chats")),
                                         ("with", prop("string", "Phone number, email or contact name, instead of chat")),
                                         ("service", prop("string", "With with: messages or whatsapp, for that person's chat on that service")),
                                         ("limit", prop("integer", "How many messages (default 30, max 200)")),
                                         ("before_rowid", prop("integer", "Page back: only messages older than the message with this rowid (the first one you have)")),
                                         ("around", prop("string", "A message guid (from search_messages or read_chat): that message with the ones before and after it, in its chat")),
                                         ("context", prop("integer", "With around: how many messages on each side (default 10, max 100)"))]))]),
        .object([("name", .string("search_messages")),
                 ("description", .string("Find messages in Messages and WhatsApp, newest first: by text (case- and accent-insensitive, captions too), chat, sender and time. Give query or any filter; every one given must match. Page with offset. Each hit has its chat and guid; read_chat around that guid shows the conversation around it.")),
                 ("annotations", .object([("readOnlyHint", .bool(true))])),
                 ("inputSchema", schema([("query", prop("string", "Words to find")),
                                         ("chat", prop("string", "Only in this chat id")),
                                         ("from", prop("string", "Only from this person (phone number, email or contact name), or me for my own")),
                                         ("after", prop("string", "Only messages sent at or after this time: ISO 8601, or a date (YYYY-MM-DD, midnight on the Mac)")),
                                         ("before", prop("string", "Only messages sent before this time, as after")),
                                         ("service", prop("string", "Only this service: messages or whatsapp")),
                                         ("limit", prop("integer", "Default 20, max 200")),
                                         ("offset", prop("integer", "Skip this many of the newest hits, for the next page (max 2000)"))]))]),
        .object([("name", .string("get_attachment")),
                 ("description", .string("Fetch an attachment by guid (Messages or WhatsApp). Images come back as an image (thumb by default); other files (video, audio, documents) as their path and details on the Mac. Only media the Mac has downloaded: WhatsApp media its app hasn't fetched isn't there yet.")),
                 ("annotations", .object([("readOnlyHint", .bool(true))])),
                 ("inputSchema", schema([("guid", prop("string", "Attachment guid from read_chat")),
                                         ("variant", prop("string", "thumb (default), jpeg or original"))], required: ["guid"]))]),
        .object([("name", .string("find_contact")),
                 ("description", .string("Find people by name, phone or email: in Contacts, and on WhatsApp (its own names for people who aren't in Contacts), with their handles and their one-to-one chats on both services, newest first.")),
                 ("annotations", .object([("readOnlyHint", .bool(true))])),
                 ("inputSchema", schema([("query", prop("string", "Name, phone number or email")),
                                         ("limit", prop("integer", "Default 10"))], required: ["query"]))]),
        .object([("name", .string("check_access")),
                 ("description", .string("Report whether banterd can read Messages and Contacts and whether sending works right now.")),
                 ("annotations", .object([("readOnlyHint", .bool(true))])),
                 ("inputSchema", schema([]))]),
        .object([("name", .string("send_message")),
                 ("description", .string("Send a text, or a file by its path on the Mac, through Messages: to an existing conversation, or to one person or several, starting the conversation (a group for several) when there isn't one. Several people who already have a group with exactly them get that group. A WhatsApp chat id (whatsapp:…), or a person with service whatsapp, sends through WhatsApp for Mac instead (text and files, one-to-one chats and groups that already exist). An audio file goes as a file, not a voice note. Waits until the message appears in the app's database.")),
                 ("annotations", .object([("readOnlyHint", .bool(false)), ("destructiveHint", .bool(false))])),
                 ("inputSchema", schema([("to", prop("string", "Chat id (Messages or whatsapp:…); or a phone number, email or contact name; several people separated by commas for a group")),
                                         ("text", prop("string", "Text to send")),
                                         ("file_path", prop("string", "Absolute path of a file on the Mac to send (existing conversations only)")),
                                         ("service", prop("string", "whatsapp: send to this one person's WhatsApp chat (to is their phone number or name)")),
                                         ("allow_sms", prop("boolean", "Starting a conversation with someone not on iMessage: send it as a text message (SMS/RCS) instead of refusing")),
                                         ("client_id", prop("string", "Optional idempotency key: a retry with the same key never sends twice"))], required: ["to"]))]),
    ]

    public func handle(_ line: String) -> JSON? {
        guard let req = try? JSON.parse(line) else {
            return .object([("jsonrpc", .string("2.0")), ("id", .null), ("error", .object([("code", .int(-32700)), ("message", .string("parse error"))]))])
        }
        let id = req["id"]
        let method = req["method"]?.string ?? ""
        func ok(_ r: JSON) -> JSON? { id.map { .object([("jsonrpc", .string("2.0")), ("id", $0), ("result", r)]) } }
        func err(_ code: Int64, _ m: String) -> JSON? { id.map { .object([("jsonrpc", .string("2.0")), ("id", $0), ("error", .object([("code", .int(code)), ("message", .string(m))]))]) } }
        switch method {
        case "initialize":
            let pv = req["params"]?["protocolVersion"]?.string ?? "2025-06-18"
            return ok(.object([("protocolVersion", .string(pv)),
                               ("capabilities", .object([("tools", .object([("listChanged", .bool(false))]))])),
                               ("serverInfo", .object([("name", .string("banterd")), ("version", .string(BanterVersion.version))])),
                               ("instructions", .string("Messages (iMessage, SMS, RCS) and WhatsApp on this Mac. Read tools are passive. search_messages finds by text, person and time; read_chat around a guid shows the conversation there. send_message needs approval; it also starts new conversations and groups in Messages."))]))
        case "notifications/initialized", "notifications/cancelled": return nil
        case "ping": return ok(.object([]))
        case "tools/list": return ok(.object([("tools", .array(Self.tools))]))
        case "tools/call":
            let name = req["params"]?["name"]?.string ?? ""
            let args = req["params"]?["arguments"] ?? .object([])
            whatsApp?.reloadNames()
            do {
                return ok(try call(name, args))
            } catch let e as BanterError {
                return ok(.object([("content", .array([.object([("type", .string("text")), ("text", .string("\(e.kind): \(e.message)"))])])), ("isError", .bool(true))]))
            } catch {
                return ok(.object([("content", .array([.object([("type", .string("text")), ("text", .string("internal: \(error)"))])])), ("isError", .bool(true))]))
            }
        default:
            return err(-32601, "unknown method \(method)")
        }
    }

    func text(_ j: JSON) -> JSON {
        .object([("content", .array([.object([("type", .string("text")), ("text", .string(j.serialized()))])]))])
    }

    func db() throws -> MessageStore {
        if let s = store { return s }
        throw openError ?? BanterError("no_db_access", "chat.db isn't open")
    }

    /// Both stores' chats, newest activity first.
    func mergedChats(limit: Int, before: Date?) throws -> ([JSON], Bool) {
        let (mine, moreMine) = try db().chatsDated(limit: limit, before: before)
        guard let w = whatsApp else { return (mine.map { $0.0 }, moreMine) }
        let (theirs, moreTheirs) = (try? w.chatsDated(limit: limit, before: before)) ?? ([], false)
        let all = (mine + theirs).sorted { $0.1 > $1.1 }
        return (all.prefix(limit).map { $0.0 }, moreMine || moreTheirs || all.count > limit)
    }

    /// A compact message for agents: who, when, text, attachments, reactions.
    func brief(_ m: JSON) -> JSON {
        var o: [(String, JSON)] = [("rowid", m["rowid"] ?? .null), ("guid", m["guid"] ?? .null), ("sent", m["sent"] ?? .null)]
        o.append(("from", m["from_me"]?.bool == true ? .string("me") : (m["sender"]?["name"] ?? m["sender"]?["handle"] ?? .null)))
        let parts = m["parts"]?.array ?? []
        let text = parts.compactMap { $0["text"]?.string }.joined(separator: "\n")
        if !text.isEmpty { o.append(("text", .string(text))) }
        let atts = parts.compactMap { $0["attachment"] }.map { a in
            JSON.object([("guid", a["guid"] ?? .null), ("name", a["name"] ?? .null), ("mime", a["mime"] ?? .null), ("available", a["available"] ?? .null)])
        }
        if !atts.isEmpty { o.append(("attachments", .array(atts))) }
        if let ge = m["group_event"], !ge.isNull { o.append(("event", ge["text"] ?? .null)) }
        if m["kind"]?.string == "unsent_notice" { o.append(("unsent", .bool(true))) }
        if let e = m["edits"]?.array, !e.isEmpty { o.append(("edited", .bool(true))) }
        if let r = m["reply_to"], !r.isNull { o.append(("reply_to", r["guid"] ?? .null)) }
        let reactions = (m["reactions"]?.array ?? []).map { r -> JSON in
            let who = r["from_me"]?.bool == true ? "me" : (r["sender"]?["name"]?.string ?? "?")
            return .string("\(who): \(r["emoji"]?.string ?? r["kind"]?.string ?? "")")
        }
        if !reactions.isEmpty { o.append(("reactions", .array(reactions))) }
        if m["from_me"]?.bool == true {
            if let r = m["read"], !r.isNull { o.append(("read", r)) } else if let d = m["delivered"], !d.isNull { o.append(("delivered", d)) }
        }
        return .object(o)
    }

    /// A chat id, or a handle / contact name resolved to its most recent 1:1 chat.
    func resolveChat(_ s: MessageStore, _ who: String) throws -> String {
        if try s.chatExists(who) { return who }
        var handles: [String] = [who]
        if !who.contains("@"), ContactBook.digits(who).count < 7 {
            handles = contacts.search(who, limit: 5).flatMap { $0.handles }
        } else if let c = contacts.contact(forHandle: who) {
            handles = [who] + c.handles
        }
        for h in handles {
            var candidates = [h]
            let d = ContactBook.digits(h)
            if !h.contains("@"), d.count == 10 { candidates.append("+1" + d) }
            if !h.contains("@"), d.count >= 10 { candidates.append("+" + d) }
            for c in candidates { if let g = try s.chatRowIDs(handle: c).first { return g } }
        }
        throw BanterError.notFound("no conversation with \(who)")
    }

    /// A phone number or email as given, or the one handle of the one contact a name matches:
    /// the handle they already talk on, else their first phone number.
    func handle(for who: String, _ s: MessageStore) throws -> String {
        if let h = Handles.normalize(who) { return h }
        let found = contacts.search(who, limit: 5)
        guard !found.isEmpty else { throw BanterError.notFound("no contact matches \(who)") }
        guard found.count == 1, let c = found.first else {
            throw BanterError.bad("\(found.count) contacts match \(who): give a phone number or email")
        }
        let handles = c.handles.compactMap(Handles.normalize)
        if let talked = handles.first(where: { ((try? s.findChat(handles: [$0])) ?? nil) != nil }) { return talked }
        guard let first = handles.first(where: { !$0.contains("@") }) ?? handles.first else {
            throw BanterError.notFound("\(c.name) has no phone number or email")
        }
        return first
    }

    /// An ISO 8601 time, or a date alone as midnight where the Mac is.
    func time(_ v: JSON?, _ name: String) throws -> Date? {
        guard let raw = v?.string?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if let d = AppleTime.parseISO(raw) { return d }
        let p = raw.split(separator: "-").compactMap { Int($0) }
        if raw.count == 10, p.count == 3, let d = Calendar.current.date(from: DateComponents(year: p[0], month: p[1], day: p[2])) { return d }
        throw BanterError.bad("\(name) isn't a time: use ISO 8601 (2026-12-04T09:00:00Z) or a date (2026-12-04)")
    }

    /// A service filter: "messages", "whatsapp" or nil for both.
    func service(_ v: JSON?) throws -> String? {
        guard let raw = v?.string?.lowercased(), !raw.isEmpty else { return nil }
        switch raw {
        case "messages", "imessage", "sms", "rcs": return "messages"
        case "whatsapp": return "whatsapp"
        default: throw BanterError.bad("service is messages or whatsapp")
        }
    }

    /// Everyone a person could be writing from: a phone number or email as given, else every
    /// handle of the contacts and WhatsApp people the name matches.
    func senderHandles(_ who: String) throws -> [String] {
        if let h = Handles.normalize(who) { return [h] }
        var out = contacts.search(who, limit: 10).flatMap { $0.handles }
        out += ((try? whatsApp?.findPeople(who, limit: 10)) ?? []).compactMap { $0.phone }
        guard !out.isEmpty else { throw BanterError.notFound("no contact matches \(who)") }
        return out
    }

    /// A person's one-to-one WhatsApp chat: by phone number, by their Contacts card's numbers,
    /// or by WhatsApp's name for them.
    func whatsAppChat(_ who: String) throws -> String {
        guard let w = whatsApp else { throw BanterError.notFound("this Mac has no WhatsApp store") }
        if WhatsAppID.isWhatsApp(who) { return who }
        if let h = Handles.normalize(who) {
            if let c = try w.chats(withPhone: h).first { return c }
            throw BanterError.notFound("no WhatsApp chat with \(who)")
        }
        for c in contacts.search(who, limit: 5) {
            for h in c.handles { if let chat = try w.chats(withPhone: h).first { return chat } }
        }
        let found = try w.findPeople(who, limit: 5)
        guard !found.isEmpty else { throw BanterError.notFound("no WhatsApp chat with \(who)") }
        guard found.count == 1 else { throw BanterError.bad("\(found.count) WhatsApp chats match \(who): give a phone number or chat id") }
        return found[0].chat
    }

    func call(_ name: String, _ a: JSON) throws -> JSON {
        switch name {
        case "list_chats":
            let limit = Int(min(max(a["limit"]?.int ?? 20, 1), 200))
            let q = a["query"]?.string.map(fold)
            let svc = try service(a["service"])
            var out: [JSON] = []
            var before: Date?
            while out.count < limit {
                let (chats, more) = try mergedChats(limit: q == nil && svc == nil ? limit : 100, before: before)
                for c in chats {
                    if let svc, (c["service"]?.string == "WhatsApp") != (svc == "whatsapp") { continue }
                    if let q {
                        let hay = fold((c["name"]?.string ?? "") + " " + (c["participants"]?.array ?? []).map { ($0["name"]?.string ?? "") + " " + ($0["handle"]?.string ?? "") }.joined(separator: " "))
                        if !hay.contains(q) { continue }
                    }
                    out.append(.object([("chat", c["chat"] ?? .null), ("name", c["name"] ?? .null), ("service", c["service"] ?? .null),
                                        ("is_group", c["is_group"] ?? .null), ("unread", c["unread"] ?? .null),
                                        ("last_message", c["last_message"].map(brief) ?? .null)]))
                    if out.count >= limit { break }
                }
                guard more, q != nil || svc != nil, let last = chats.last?["last_message"]?["sent"]?.string, let d = AppleTime.parseISO(last) else { break }
                before = d
            }
            return text(.object([("chats", .array(out))]))
        case "read_chat":
            let s = try db()
            if let around = a["around"]?.string {
                let n = Int(min(max(a["context"]?.int ?? 10, 0), 100))
                let wa = WhatsAppID.isWhatsApp(around)
                if wa, whatsApp == nil { throw BanterError.notFound("this Mac has no WhatsApp store") }
                guard let m = try (wa ? whatsApp!.message(guid: around) : s.message(guid: around)),
                      let chat = m["chat"]?.string, let rowid = m["rowid"]?.int else { throw BanterError.notFound("no message \(around)") }
                var before: [JSON] = []
                if n > 0 { before = try wa ? whatsApp!.messagesPage(chat: chat, beforeRowID: rowid, limit: n).0 : s.messagesPage(chat: chat, beforeRowID: rowid, limit: n).0 }
                before.append(m)
                var after: [JSON] = []
                if n > 0 { after = try wa ? whatsApp!.messagesAfter(chat: chat, afterRowID: rowid, limit: n) : s.messagesAfter(chat: chat, afterRowID: rowid, limit: n) }
                let c = try wa ? whatsApp!.chat(id: chat) : s.chat(guid: chat)
                return text(.object([("chat", .string(chat)), ("name", c?["name"] ?? .null), ("service", c?["service"] ?? m["service"] ?? .null),
                                     ("around", .string(around)), ("messages", .array((before + after).map(brief)))]))
            }
            guard var who = a["chat"]?.string ?? a["with"]?.string else { throw BanterError.bad("give chat, with or around") }
            switch try service(a["service"]) {
            case "whatsapp": who = try whatsAppChat(who)
            case "messages": who = try resolveChat(s, who)
            default:
                if !WhatsAppID.isWhatsApp(who), (try? resolveChat(s, who)) == nil, whatsApp != nil, let wa = try? whatsAppChat(who) { who = wa }
            }
            if WhatsAppID.isWhatsApp(who) {
                guard let w = whatsApp else { throw BanterError.notFound("this Mac has no WhatsApp store") }
                let (msgs, more) = try w.messagesPage(chat: who, beforeRowID: a["before_rowid"]?.int, limit: Int(min(max(a["limit"]?.int ?? 30, 1), 200)))
                let c = try w.chat(id: who)
                return text(.object([("chat", .string(who)), ("name", c?["name"] ?? .null), ("service", .string("WhatsApp")),
                                     ("messages", .array(msgs.map(brief))), ("more", .bool(more))]))
            }
            let chat = try resolveChat(s, who)
            let (msgs, more) = try s.messagesPage(chat: chat, beforeRowID: a["before_rowid"]?.int, limit: Int(min(max(a["limit"]?.int ?? 30, 1), 200)))
            let c = try s.chat(guid: chat)
            return text(.object([("chat", .string(chat)), ("name", c?["name"] ?? .null), ("messages", .array(msgs.map(brief))), ("more", .bool(more))]))
        case "search_messages":
            let lim = Int(min(max(a["limit"]?.int ?? 20, 1), 200))
            let offset = Int(min(max(a["offset"]?.int ?? 0, 0), 2000))
            var q = MessageQuery(text: a["query"]?.string.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 },
                                 chat: a["chat"]?.string, after: try time(a["after"], "after"), before: try time(a["before"], "before"))
            if let from = a["from"]?.string?.trimmingCharacters(in: .whitespaces), !from.isEmpty {
                if from.lowercased() == "me" { q.fromMe = true } else { q.senders = try senderHandles(from) }
            }
            guard q.text != nil || q.chat != nil || q.after != nil || q.before != nil || q.fromMe != nil || !q.senders.isEmpty else {
                throw BanterError.bad("give query, or at least one of chat, from, after and before")
            }
            var svc = try service(a["service"])
            if let c = q.chat { svc = WhatsAppID.isWhatsApp(c) ? "whatsapp" : "messages" }
            let want = lim + offset + 1
            var dated: [(JSON, Date)] = []
            if svc != "whatsapp" { dated += try db().find(q, limit: want) }
            if svc != "messages" {
                if let w = whatsApp { dated += try w.find(q, limit: want) }
                else if svc == "whatsapp" { throw BanterError.notFound("this Mac has no WhatsApp store") }
            }
            dated.sort { $0.1 > $1.1 }
            let page = dated.dropFirst(offset).prefix(lim)
            return text(.object([("messages", .array(page.map { m in brief(m.0).setting("chat", m.0["chat"] ?? .null).setting("service", m.0["service"] ?? .null) })),
                                 ("more", .bool(dated.count > offset + lim))]))
        case "get_attachment":
            guard let guid = a["guid"]?.string else { throw BanterError.bad("guid is required") }
            let variant = a["variant"]?.string ?? "thumb"
            let s = try db()
            let f: ServedFile
            func file(_ v: String) throws -> ServedFile {
                if WhatsAppID.isWhatsApp(guid) {
                    guard let w = whatsApp else { throw BanterError.notFound("this Mac has no WhatsApp store") }
                    return try w.attachmentFile(guid: guid, variant: v)
                }
                return try s.attachmentFile(guid: guid, variant: v)
            }
            do {
                f = try file(variant)
            } catch let e as BanterError where e.kind == "bad_request" && variant != "original" {
                f = try file("original")
            }
            let info = JSON.object([("guid", .string(guid)), ("path", .string(f.path)), ("mime", .string(f.mime)), ("size", .int(f.size)), ("sha256", .string(f.sha256))])
            if f.mime.hasPrefix("image/"), f.size <= 4 << 20, let d = FileManager.default.contents(atPath: f.path) {
                return .object([("content", .array([
                    .object([("type", .string("image")), ("data", .string(d.base64EncodedString())), ("mimeType", .string(f.mime))]),
                    .object([("type", .string("text")), ("text", .string(info.serialized()))]),
                ]))])
            }
            return text(info)
        case "find_contact":
            guard let q = a["query"]?.string else { throw BanterError.bad("query is required") }
            let s = try db()
            let lim = Int(min(max(a["limit"]?.int ?? 10, 1), 50))
            let found = contacts.search(q, limit: lim)
            var listed = Set<String>()
            var out: [JSON] = found.map { c in
                let chats = c.handles.flatMap { h -> [String] in
                    let d = ContactBook.digits(h)
                    var cands = [h]
                    if !h.contains("@"), d.count == 10 { cands.append("+1" + d) }
                    if !h.contains("@"), d.count >= 10 { cands.append("+" + d) }
                    return cands.flatMap { (try? s.chatRowIDs(handle: $0)) ?? [] }
                }
                var wa: [String] = []
                for h in c.handles { for chat in (try? whatsApp?.chats(withPhone: h)) ?? [] where !wa.contains(chat) { wa.append(chat) } }
                listed.formUnion(wa)
                return .object([("contact_id", .string(c.id)), ("name", .string(c.name)), ("handles", .array(c.handles.map(JSON.string))),
                                ("chats", .array((Array(Set(chats)).sorted() + wa).map(JSON.string)))])
            }
            // People WhatsApp knows who aren't in Contacts.
            for p in (try? whatsApp?.findPeople(q, limit: lim)) ?? [] where !listed.contains(p.chat) && out.count < lim {
                listed.insert(p.chat)
                out.append(.object([("contact_id", .null), ("name", .string(p.name)), ("handles", .array(p.phone.map { [JSON.string($0)] } ?? [])),
                                    ("chats", .array([.string(p.chat)])), ("source", .string("WhatsApp"))]))
            }
            return text(.object([("contacts", .array(out))]))
        case "check_access":
            return text(Doctor(paths: paths).report())
        case "send_message":
            var to: [String]
            if let list = a["to"]?.array { to = list.compactMap { $0.string } }
            else if let one = a["to"]?.string { to = one.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
            else { throw BanterError.bad("to is required") }
            guard !to.isEmpty else { throw BanterError.bad("to is required") }
            let s = try db()
            let cid = a["client_id"]?.string ?? UUID().uuidString
            let body = a["text"]?.string ?? ""
            let path = a["file_path"]?.string ?? ""
            guard !body.isEmpty || !path.isEmpty else { throw BanterError.bad("give text or file_path") }
            if try service(a["service"]) == "whatsapp" {
                guard to.count == 1 else { throw BanterError.bad("WhatsApp sends go to one chat: start new WhatsApp groups in WhatsApp") }
                to = [try whatsAppChat(to[0])]
            }
            if to.count == 1, WhatsAppID.isWhatsApp(to[0]) {
                var sent: [JSON] = []
                if !path.isEmpty { sent.append(try writes.sendLocalFile(chat: to[0], path: path, clientID: cid + "-file")) }
                if !body.isEmpty { sent.append(try writes.sendWhatsAppText(chat: to[0], text: body, clientID: cid)) }
                return text(.object([("chat", .string(to[0])), ("started", .bool(false)), ("sent", .array(sent.map { r in
                    .object([("state", r["state"] ?? .null), ("message", r["message"].map(brief) ?? .null)]) }))]))
            }
            // One chat id, or one person with a conversation already: as before.
            var chat: String?
            if to.count == 1 { chat = try? resolveChat(s, to[0]) }
            var handles: [String] = []
            if chat == nil {
                handles = try to.map { try handle(for: $0, s) }
                chat = try s.findChat(handles: try Handles.parse(handles))
            }
            var results: [JSON] = []
            if !path.isEmpty {
                guard let chat else { throw BanterError.bad("files go to existing conversations: send text first to start this one") }
                results.append(try writes.sendLocalFile(chat: chat, path: path, clientID: cid + "-file"))
            }
            var started = false
            if !body.isEmpty {
                if let chat {
                    results.append(try writes.sendText(chat: chat, text: body, clientID: cid))
                } else {
                    let r = try writes.createChat(to: handles, text: body, clientID: cid, allowSMS: a["allow_sms"]?.bool ?? false)
                    chat = r["chat"]?["chat"]?.string
                    started = r["created"]?.bool ?? false
                    results.append(r)
                }
            }
            return text(.object([("chat", .str(chat)), ("started", .bool(started)), ("sent", .array(results.map { r in
                .object([("state", r["state"] ?? .null), ("message", r["message"].map(brief) ?? .null)])
            }))]))
        default:
            throw BanterError.bad("unknown tool \(name)")
        }
    }
}
