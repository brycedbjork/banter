import Foundation

/// The write side shared by `serve` and `mcp`: dedupe by client_id, check what Messages would
/// refuse, forward to agent, then wait for the matching row in chat.db (serve verifies, agent
/// only performs).
public final class Writes {
    let paths: BanterPaths
    let agent: AgentClient
    let clientIDs: ClientIDStore
    let openStore: () throws -> MessageStore
    /// WhatsApp's store, opened per write (nil: this Mac has none).
    public var openWhatsApp: () throws -> WhatsAppStore? = { nil }
    /// Scales every deadline (tests shrink it).
    public var deadlineScale: Double = 1
    var now: () -> Date = Date.init

    public init(paths: BanterPaths, agent: AgentClient, clientIDs: ClientIDStore, openStore: @escaping () throws -> MessageStore) {
        self.paths = paths
        self.agent = agent
        self.clientIDs = clientIDs
        self.openStore = openStore
    }

    public static let deadlines: [String: TimeInterval] = [
        "send.text": 15, "send.file": 60, "chat.create": 20, "react": 10, "reply": 15, "edit": 10, "unsend": 10, "chat.markRead": 10,
        "attachment.download": 60,
    ]

    // MARK: dedupe

    /// Runs `body` once per client_id. A repeat gets the first answer (result or error).
    public func once(_ clientID: String, method: String, _ body: () throws -> JSON) throws -> JSON {
        guard !clientID.isEmpty, clientID.count <= 128 else { throw BanterError.bad("client_id is required") }
        let key = method + ":" + clientID
        switch try clientIDs.claim(key) {
        case .done(let r):
            return try unwrap(r)
        case .pending:
            if let r = try clientIDs.wait(key, timeout: (Self.deadlines[method] ?? 15) * deadlineScale + 10) { return try unwrap(r) }
            throw BanterError("unconfirmed", "an earlier request with this client_id is still running")
        case .fresh:
            do {
                let r = try body()
                try clientIDs.finish(key, result: .object([("result", r)]))
                return r
            } catch let e as BanterError {
                // Nothing reached Messages for these: let a retry try again.
                if ["bad_request", "not_found", "agent_down", "unavailable", "refused", "no_db_access", "cursor_expired"].contains(e.kind)
                    || e.reason == "not_sent" {
                    try? clientIDs.finish(key, result: nil)
                } else {
                    try? clientIDs.finish(key, result: .object([("error", e.json)]))
                }
                throw e
            } catch {
                try? clientIDs.finish(key, result: nil)
                throw error
            }
        }
    }

    func unwrap(_ stored: JSON) throws -> JSON {
        if let r = stored["result"] { return r }
        if let e = stored["error"] {
            throw BanterError(e["data"]?["kind"]?.string ?? "internal", e["message"]?.string ?? "earlier attempt failed",
                              reason: e["data"]?["reason"]?.string)
        }
        return stored
    }

    // MARK: helpers

    func target(_ store: MessageStore, chat: String) throws -> (ChatTarget, Int64) {
        guard let row = try store.chatRow(guid: chat) else { throw BanterError.notFound("no chat \(chat)") }
        let handles = try store.participants(chatRowID: row.rowid)
        let t = ChatTarget(guid: row.guid, identifier: row.identifier ?? "", isGroup: row.style == 43,
                           service: try store.service(of: row), handles: handles)
        return (t, row.rowid)
    }

    func wait<T>(_ method: String, _ check: (MessageStore) throws -> T?) throws -> T {
        let store = try openStore()
        let deadline = now().addingTimeInterval((Self.deadlines[method] ?? 15) * deadlineScale)
        repeat {
            if let v = try check(store) { return v }
            Thread.sleep(forTimeInterval: 0.15)
        } while now() < deadline
        throw BanterError("unconfirmed", "\(method) was performed but no matching row appeared in chat.db before the deadline")
    }

    func confirmed(_ message: JSON) -> JSON { .object([("state", .string("confirmed")), ("message", message)]) }

    static func normalize(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func bodyText(of r: Row) -> String {
        if let t = r.string("text"), !t.isEmpty { return t }
        if let b = r.data("attributedBody"), let body = AttributedBody.decode(b) { return body.plainText }
        return ""
    }

    // MARK: sends

    public func sendText(chat: String, text: String, clientID: String) throws -> JSON {
        guard !text.isEmpty else { throw BanterError.bad("text is empty") }
        return try once(clientID, method: "send.text") { try sendTextNow(chat: chat, text: text) }
    }

    func sendTextNow(chat: String, text: String, method: String = "send.text") throws -> JSON {
        let store = try openStore()
        let (t, chatRowID) = try target(store, chat: chat)
        let since = try store.maxRowID()
        _ = try agent.call("send.text", .object([("chat", t.json), ("text", .string(text))]))
        let want = Self.normalize(text)
        return try wait(method) { s in
            for r in try s.db.query("""
                SELECT m.ROWID AS rowid, m.guid, m.text, \(s.mcol("attributedBody")) AS attributedBody FROM message m
                JOIN chat_message_join j ON j.message_id = m.ROWID
                WHERE j.chat_id = ? AND m.ROWID > ? AND m.is_from_me = 1 ORDER BY m.ROWID
                """, [.int(chatRowID), .int(since)]) where Self.normalize(bodyText(of: r)) == want {
                if let g = r.string("guid"), let m = try s.message(guid: g) { return confirmed(m) }
            }
            return nil
        }
    }

    // MARK: WhatsApp

    /// Sends text to a WhatsApp chat through WhatsApp's window, and answers once the row is in
    /// WhatsApp's store.
    /// With dryRun, agent opens the chat and checks it, then stops before typing: nothing is sent,
    /// and the answer is `{ "state": "dry_run" }`.
    public func sendWhatsAppText(chat: String, text: String, clientID: String, dryRun: Bool = false) throws -> JSON {
        guard !text.isEmpty else { throw BanterError.bad("text is empty") }
        return try once(clientID, method: dryRun ? "send.text.dry_run" : "send.text") {
            guard let wa = try openWhatsApp() else { throw BanterError.notFound("this Mac has no WhatsApp store") }
            let target = try wa.sendTarget(chat: chat)
            let since = try wa.maxPK()
            var params = target.json.object ?? []
            params.append(("text", .string(text)))
            params.append(("dry_run", .bool(dryRun)))
            _ = try agent.call("whatsapp.send.text", .object(params), timeout: 45)
            if dryRun { return .object([("state", .string("dry_run")), ("chat", try wa.chat(id: chat) ?? .null)]) }
            let deadline = now().addingTimeInterval((Self.deadlines["send.text"] ?? 15) * deadlineScale)
            repeat {
                if let m = try wa.sentRow(chat: chat, text: text, since: since) { return confirmed(m) }
                Thread.sleep(forTimeInterval: 0.15)
            } while now() < deadline
            throw BanterError("unconfirmed", "send.text was performed but no matching row appeared in WhatsApp's store before the deadline")
        }
    }

    /// Sends a staged file to a WhatsApp chat: agent pastes it into the chat's composer, which
    /// opens WhatsApp's send editor for that chat, and presses Send there. Confirmed by a from-me
    /// photo, video or document row in the chat (a document of the same size).
    public func sendWhatsAppFile(chat: String, path: String, size: Int64, clientID: String) throws -> JSON {
        try once(clientID, method: "send.file") {
            let wa = try whatsApp()
            let target = try wa.sendTarget(chat: chat)
            let since = try wa.maxPK()
            var params = target.json.object ?? []
            params.append(("path", .string(path)))
            _ = try agent.call("whatsapp.send.file", .object(params), timeout: 60)
            let document = !Self.isPhotoOrVideo(path)
            return try waWait("send.file") { try wa.sentMediaRow(chat: chat, since: since, document: document, size: size).map(confirmed) }
        }
    }

    /// WhatsApp sends these as a photo or video (re-encoded); anything else as a document.
    static func isPhotoOrVideo(_ path: String) -> Bool {
        ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "tif", "tiff", "bmp", "mov", "mp4", "m4v", "3gp"]
            .contains((path as NSString).pathExtension.lowercased())
    }

    func whatsApp() throws -> WhatsAppStore {
        guard let wa = try openWhatsApp() else { throw BanterError.notFound("this Mac has no WhatsApp store") }
        return wa
    }

    func waWait<T>(_ method: String, _ check: () throws -> T?) throws -> T {
        let deadline = now().addingTimeInterval((Self.deadlines[method] ?? 15) * deadlineScale)
        repeat {
            if let v = try check() { return v }
            Thread.sleep(forTimeInterval: 0.15)
        } while now() < deadline
        throw BanterError("unconfirmed", "\(method) was performed but WhatsApp's store didn't show it before the deadline")
    }

    /// A reaction on WhatsApp: an emoji (banter's tapback kinds map to WhatsApp's nearest, see
    /// WhatsAppReactions). Confirmed when your reaction on the message in WhatsApp's store is that
    /// emoji, or gone for remove.
    public func reactWhatsApp(chat: String, guid: String, kind: String, emoji: String?, remove: Bool, clientID: String) throws -> JSON {
        let want: String
        if kind == "emoji" {
            guard let e = emoji, !e.isEmpty else { throw BanterError.bad("emoji reactions need emoji") }
            want = e
        } else {
            guard let e = WhatsAppReactions.forKind[kind] else { throw BanterError.bad("kind must be one of love, like, dislike, laugh, emphasize, question, emoji") }
            want = e
        }
        return try once(clientID, method: "react") {
            try requireCapability("whatsapp.react")
            let wa = try whatsApp()
            let ref = try wa.messageRef(guid: guid)
            guard ref.chat == chat else { throw BanterError.notFound("message \(guid) isn't in \(chat)") }
            let target = try wa.sendTarget(chat: chat)
            let mine = try wa.myReaction(guid: guid)
            if remove {
                // Only your own reaction can be taken back, and only the one that's there.
                guard let mine, WhatsAppReactions.same(mine, want) else { return confirmed(try wa.message(guid: guid) ?? .null) }
            } else if let mine, WhatsAppReactions.same(mine, want) {
                return confirmed(try wa.message(guid: guid) ?? .null)
            }
            var params = target.json.object ?? []
            params += [("hint", ref.hint.json), ("emoji", .string(want)), ("remove", .bool(remove))]
            _ = try agent.call("whatsapp.react", .object(params), timeout: 45)
            return try waWait("react") {
                let now = try wa.myReaction(guid: guid)
                let done = remove ? now == nil : now.map { WhatsAppReactions.same($0, want) } == true
                return done ? confirmed(try wa.message(guid: guid) ?? .null) : nil
            }
        }
    }

    /// A reply on WhatsApp: text quoting the message, confirmed by a from-me row that quotes it.
    public func replyWhatsApp(chat: String, guid: String, text: String, clientID: String) throws -> JSON {
        guard !text.isEmpty else { throw BanterError.bad("text is empty") }
        return try once(clientID, method: "reply") {
            try requireCapability("whatsapp.reply")
            let wa = try whatsApp()
            let ref = try wa.messageRef(guid: guid)
            guard ref.chat == chat else { throw BanterError.notFound("message \(guid) isn't in \(chat)") }
            let target = try wa.sendTarget(chat: chat)
            let since = try wa.maxPK()
            var params = target.json.object ?? []
            params += [("hint", ref.hint.json), ("text", .string(text))]
            _ = try agent.call("whatsapp.reply", .object(params), timeout: 45)
            return try waWait("reply") { try wa.replyRow(chat: chat, quoted: guid, text: text, since: since).map(confirmed) }
        }
    }

    /// Marks a WhatsApp chat read: agent opens it in WhatsApp (which marks it read, as opening
    /// it there yourself does) and clears a by-hand unread mark. Confirmed by its unread count 0.
    public func markReadWhatsApp(chat: String, clientID: String) throws -> JSON {
        try once(clientID, method: "chat.markRead") {
            let wa = try whatsApp()
            func done() throws -> JSON { .object([("state", .string("confirmed")), ("chat", try wa.chat(id: chat) ?? .null)]) }
            guard let unread = try wa.unread(chat: chat) else { throw BanterError.notFound("no chat \(chat)") }
            if unread == 0 { return try done() }
            try requireCapability("whatsapp.chat.markRead")
            let target = try wa.sendTarget(chat: chat)
            _ = try agent.call("whatsapp.chat.markRead", target.json, timeout: 45)
            return try waWait("chat.markRead") { try wa.unread(chat: chat) == 0 ? try done() : nil }
        }
    }

    // MARK: new conversations

    /// Starts a conversation with these people, or continues the one they already have, as
    /// Messages does: one handle goes to its 1:1 chat, several to the group with exactly them.
    /// Only when there is none does agent open a New Message. Answers the chat with the message;
    /// `created` says whether the chat is new. With dryRun nothing is sent: agent fills a New
    /// Message up to Send and discards it.
    public func createChat(to raw: [String], text: String, clientID: String, allowSMS: Bool = false, dryRun: Bool = false) throws -> JSON {
        guard !text.isEmpty else { throw BanterError.bad("text is empty") }
        let handles = try Handles.parse(raw)
        return try once(clientID, method: "chat.create") {
            let store = try openStore()
            if let existing = try store.findChat(handles: handles) {
                if dryRun {
                    return .object([("state", .string("dry_run")), ("created", .bool(false)), ("chat", try store.chat(guid: existing) ?? .null)])
                }
                let r = try sendTextNow(chat: existing, text: text, method: "chat.create")
                return .object([("state", .string("confirmed")), ("created", .bool(false)),
                                ("chat", try openStore().chat(guid: existing) ?? .null), ("message", r["message"] ?? .null)])
            }
            try requireCapability("chat.create")
            let since = try store.maxRowID()
            let outcome = try agent.call("chat.create", .object([
                ("handles", .array(handles.map(JSON.string))), ("text", .string(text)),
                ("allow_sms", .bool(allowSMS)), ("dry_run", .bool(dryRun)),
            ]), timeout: 45)
            if dryRun {
                return .object([("state", .string("dry_run")), ("created", .bool(true)), ("chat", .null),
                                ("service", outcome["service"] ?? .null), ("recipients", outcome["recipients"] ?? .null)])
            }
            let want = Self.normalize(text)
            let keys = Set(handles.map(Handles.key))
            return try wait("chat.create") { s in
                for r in try s.db.query("""
                    SELECT m.ROWID AS rowid, m.guid, m.text, \(s.mcol("attributedBody")) AS attributedBody, j.chat_id FROM message m
                    JOIN chat_message_join j ON j.message_id = m.ROWID
                    WHERE m.ROWID > ? AND m.is_from_me = 1 ORDER BY m.ROWID
                    """, [.int(since)]) where Self.normalize(bodyText(of: r)) == want {
                    guard let chatID = r.int("chat_id"), let g = r.string("guid") else { continue }
                    let members = Set(try s.participants(chatRowID: chatID).map(Handles.key))
                    guard members == keys,
                          let chatGUID = try s.db.query("SELECT guid FROM chat WHERE ROWID = ?", [.int(chatID)]).first?.string("guid"),
                          let m = try s.message(guid: g) else { continue }
                    return .object([("state", .string("confirmed")), ("created", .bool(true)),
                                    ("chat", try s.chat(guid: chatGUID) ?? .null), ("message", m)])
                }
                return nil
            }
        }
    }

    /// Stages an upload in the outbox; chunks follow. Returns how much is already there, so a
    /// reconnect resumes instead of starting over.
    public func beginFile(chat: String, name: String, size: Int64, sha256: String, clientID: String) throws -> JSON {
        guard !clientID.isEmpty, clientID.count <= 128, !clientID.contains("/"), !clientID.hasPrefix(".") else { throw BanterError.bad("bad client_id") }
        let safe = (name as NSString).lastPathComponent.replacingOccurrences(of: "\u{0}", with: "")
        guard !safe.isEmpty, safe != ".", safe != "..", size >= 0, size <= 2 << 30, sha256.count == 64 else {
            throw BanterError.bad("bad name, size or sha256")
        }
        if WhatsAppID.isWhatsApp(chat) {
            _ = try whatsApp().sendTarget(chat: chat) // refuses what can't be sent before the upload
        } else {
            let store = try openStore()
            guard try store.chatExists(chat) else { throw BanterError.notFound("no chat \(chat)") }
        }
        try BanterPaths.ensureDirectory(paths.outbox, mode: 0o700)
        let dir = paths.outbox + "/" + clientID
        try BanterPaths.ensureDirectory(dir, mode: 0o700)
        let meta = JSON.object([("chat", .string(chat)), ("name", .string(safe)), ("size", .int(size)), ("sha256", .string(sha256.lowercased()))])
        let metaPath = dir + "/.meta.json"
        if let existing = FileManager.default.contents(atPath: metaPath), let j = try? JSON.parse(existing), j != meta {
            throw BanterError.bad("client_id already used for a different file")
        }
        try Data(meta.serialized().utf8).write(to: URL(fileURLWithPath: metaPath))
        let file = dir + "/" + safe
        if !FileManager.default.fileExists(atPath: file) { _ = FileManager.default.createFile(atPath: file, contents: nil, attributes: [.posixPermissions: 0o600]) }
        let have = ((try? FileManager.default.attributesOfItem(atPath: file))?[.size] as? NSNumber)?.int64Value ?? 0
        return .object([("state", .string("receiving")), ("offset", .int(have))])
    }

    public func fileChunk(clientID: String, offset: Int64, data: Data) throws -> JSON {
        guard !clientID.contains("/"), !clientID.hasPrefix(".") else { throw BanterError.bad("bad client_id") }
        let dir = paths.outbox + "/" + clientID
        guard let metaData = FileManager.default.contents(atPath: dir + "/.meta.json"), let meta = try? JSON.parse(metaData),
              let chat = meta["chat"]?.string, let name = meta["name"]?.string, let size = meta["size"]?.int, let sha = meta["sha256"]?.string else {
            // Already sent and cleaned up: answer as the first time did.
            if case .done(let r) = try clientIDs.claimPeek("send.file:" + clientID) { return try unwrap(r) }
            throw BanterError.bad("send.file must come before send.file.chunk")
        }
        let file = dir + "/" + name
        let have = ((try? FileManager.default.attributesOfItem(atPath: file))?[.size] as? NSNumber)?.int64Value ?? 0
        guard offset == have else {
            throw BanterError("bad_request", "expected offset \(have)", extra: [("expected_offset", .int(have))])
        }
        guard have + Int64(data.count) <= size else { throw BanterError.bad("chunk runs past the declared size") }
        if !data.isEmpty {
            guard let fh = FileHandle(forWritingAtPath: file) else { throw BanterError("internal", "can't write the staged file") }
            fh.seekToEndOfFile()
            fh.write(data)
            try? fh.close()
        }
        let now = have + Int64(data.count)
        guard now == size else { return .object([("state", .string("receiving")), ("offset", .int(now))]) }
        guard SHA256.hex(fileAt: file) == sha else {
            try? FileManager.default.removeItem(atPath: dir)
            throw BanterError.bad("sha256 doesn't match; start the upload again")
        }
        let result = try sendStagedFile(chat: chat, path: file, name: name, size: size, clientID: clientID)
        try? FileManager.default.removeItem(atPath: dir)
        return result
    }

    public func sendStagedFile(chat: String, path: String, name: String, size: Int64, clientID: String) throws -> JSON {
        if WhatsAppID.isWhatsApp(chat) { return try sendWhatsAppFile(chat: chat, path: path, size: size, clientID: clientID) }
        return try once(clientID, method: "send.file") {
            let store = try openStore()
            let (t, chatRowID) = try target(store, chat: chat)
            let since = try store.maxRowID()
            _ = try agent.call("send.file", .object([("chat", t.json), ("path", .string(path))]), timeout: 60)
            return try wait("send.file") { s in
                for r in try s.db.query("""
                    SELECT m.guid, IFNULL(a.transfer_state, 0) AS ts, IFNULL(m.error, 0) AS err FROM message m
                    JOIN chat_message_join j ON j.message_id = m.ROWID
                    JOIN message_attachment_join maj ON maj.message_id = m.ROWID JOIN attachment a ON a.ROWID = maj.attachment_id
                    WHERE j.chat_id = ? AND m.ROWID > ? AND m.is_from_me = 1 AND a.transfer_name = ? AND a.total_bytes = ?
                    """, [.int(chatRowID), .int(since), .text(name), .int(size)]) {
                    // Messages marks a transfer it couldn't make with state 6 and an error on the row.
                    if (r.int("ts") ?? 0) == 6 || (r.int("err") ?? 0) != 0 {
                        throw BanterError("unconfirmed", "Messages couldn't send the file (error \(r.int("err") ?? 0))", reason: "send_failed")
                    }
                    if (r.int("ts") ?? 0) == 5, let g = r.string("guid"), let m = try s.message(guid: g) { return confirmed(m) }
                }
                return nil
            }
        }
    }

    /// Sends a file already on the Mac (MCP's send_message with a path): copied into the outbox
    /// first so agent and Messages read a stable copy.
    public func sendLocalFile(chat: String, path: String, clientID: String) throws -> JSON {
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: path) else { throw BanterError.notFound("no readable file at \(path)") }
        let name = (path as NSString).lastPathComponent
        let dir = paths.outbox + "/" + clientID
        try BanterPaths.ensureDirectory(paths.outbox, mode: 0o700)
        try BanterPaths.ensureDirectory(dir, mode: 0o700)
        let staged = dir + "/" + name
        if !fm.fileExists(atPath: staged) { try fm.copyItem(atPath: path, toPath: staged) }
        let size = ((try fm.attributesOfItem(atPath: staged))[.size] as? NSNumber)?.int64Value ?? 0
        let r = try sendStagedFile(chat: chat, path: staged, name: name, size: size, clientID: clientID)
        try? fm.removeItem(atPath: dir)
        return r
    }

    /// Outgoing files that were never confirmed are deleted after a day.
    public func cleanOutbox(olderThan age: TimeInterval = 86_400) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: paths.outbox) else { return }
        for i in items {
            let p = paths.outbox + "/" + i
            if let m = (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date, now().timeIntervalSince(m) > age {
                try? fm.removeItem(atPath: p)
            }
        }
    }

    // MARK: rich actions

    func requireCapability(_ method: String) throws {
        let caps = agent.capabilities()
        let state = caps[method] ?? "unknown"
        guard state == "ok" else {
            if state == "agent_down" { throw BanterError("agent_down", "banterd agent isn't running") }
            throw BanterError("unavailable", "\(method) is \(state)", reason: state)
        }
    }

    func targetMessage(_ s: MessageStore, guid: String) throws -> Row {
        guard let r = try s.db.query(s.messageSelect + " WHERE m.guid = ?", [.text(guid)]).first else {
            throw BanterError.notFound("no message \(guid)")
        }
        return r
    }

    /// What the agent needs to find a part's bubble when Messages' link doesn't select it (photos
    /// and other attachments): when it was sent, which side, its kind and file name, and which of
    /// the parts of its kind on that side in that minute it is, as the transcript shows only the
    /// minute.
    func hint(_ s: MessageStore, chatRowID: Int64, guid: String, part: Int) -> MessageHint? {
        guard let r = try? targetMessage(s, guid: guid), let date = AppleTime.date(fromChatDB: r.int("date")),
              let message = try? s.message(guid: guid) else { return nil }
        let fromMe = r.bool("is_from_me")
        guard let mine = message["parts"]?.array?.first(where: { $0["index"]?.int == Int64(part) }) else {
            return MessageHint(date: date, fromMe: fromMe)
        }
        let kind = mine["kind"]?.string ?? "text"
        var h = MessageHint(date: date, fromMe: fromMe, attachment: kind == "attachment", name: mine["attachment"]?["name"]?.string)
        guard let minute = Calendar.current.dateInterval(of: .minute, for: date),
              let rowids = try? s.db.query("""
                SELECT m.ROWID AS r FROM chat_message_join j JOIN message m ON m.ROWID = j.message_id
                WHERE j.chat_id = ? AND m.date >= ? AND m.date < ? AND m.is_from_me = ?
                AND IFNULL(\(s.mcol("associated_message_type")), 0) = 0 AND IFNULL(\(s.mcol("item_type")), 0) = 0
                ORDER BY m.date, m.ROWID
                """, [.int(chatRowID), .int(AppleTime.chatDBValue(from: minute.start)), .int(AppleTime.chatDBValue(from: minute.end)),
                      .int(fromMe ? 1 : 0)]).compactMap({ $0.int("r") }),
              let messages = try? s.messages(rowids: rowids) else { return h }
        var count = 0
        for m in messages {
            for p in m["parts"]?.array ?? [] where p["kind"]?.string == kind {
                if m["guid"]?.string == guid, p["index"]?.int == Int64(part) { h.ordinal = count }
                count += 1
            }
        }
        if h.ordinal != nil { h.count = count }
        return h
    }

    func withHint(_ params: [(String, JSON)], _ h: MessageHint?) -> JSON {
        .object(params + (h.map { [("hint", $0.json)] } ?? []))
    }

    public func react(chat: String, guid: String, part: Int, kind: String, emoji: String?, remove: Bool, clientID: String) throws -> JSON {
        guard let k = Reactions.kinds.firstIndex(of: kind), kind != "sticker" else { throw BanterError.bad("kind must be one of love, like, dislike, laugh, emphasize, question, emoji") }
        if kind == "emoji", emoji?.isEmpty != false { throw BanterError.bad("emoji reactions need emoji") }
        return try once(clientID, method: "react") {
            try requireCapability("react")
            let store = try openStore()
            let (t, chatRowID) = try target(store, chat: chat)
            _ = try targetMessage(store, guid: guid)
            let since = try store.maxRowID()
            var params: [(String, JSON)] = [("chat", t.json), ("guid", .string(guid)), ("part", .int(Int64(part))), ("kind", .string(kind)), ("remove", .bool(remove))]
            if let emoji { params.append(("emoji", .string(emoji))) }
            _ = try agent.call("react", withHint(params, hint(store, chatRowID: chatRowID, guid: guid, part: part)), timeout: 30)
            let type = Int64((remove ? 3000 : 2000) + k)
            return try wait("react") { s in
                let n = try s.db.scalarInt("""
                    SELECT count(*) FROM message WHERE ROWID > ? AND is_from_me = 1 AND associated_message_type = ?
                    AND associated_message_guid IN (?, ?)
                    """, [.int(since), .int(type), .text("p:\(part)/\(guid)"), .text(part == 0 ? "bp:\(guid)" : "p:\(part)/\(guid)")]) ?? 0
                guard n > 0 else { return nil }
                return confirmed(try s.message(guid: guid) ?? .null)
            }
        }
    }

    public func reply(chat: String, guid: String, part: Int, text: String, clientID: String) throws -> JSON {
        guard !text.isEmpty else { throw BanterError.bad("text is empty") }
        return try once(clientID, method: "reply") {
            try requireCapability("reply")
            let store = try openStore()
            let (t, chatRowID) = try target(store, chat: chat)
            _ = try targetMessage(store, guid: guid)
            let since = try store.maxRowID()
            _ = try agent.call("reply", withHint([("chat", t.json), ("guid", .string(guid)), ("part", .int(Int64(part))), ("text", .string(text))],
                                                 hint(store, chatRowID: chatRowID, guid: guid, part: part)), timeout: 30)
            return try wait("reply") { s in
                guard let g = try s.db.query("SELECT guid FROM message WHERE ROWID > ? AND is_from_me = 1 AND thread_originator_guid = ? ORDER BY ROWID DESC LIMIT 1",
                                             [.int(since), .text(guid)]).first?.string("guid") else { return nil }
                return confirmed(try s.message(guid: g) ?? .null)
            }
        }
    }

    public func edit(guid: String, part: Int, text: String, clientID: String) throws -> JSON {
        guard !text.isEmpty else { throw BanterError.bad("text is empty") }
        return try once(clientID, method: "edit") {
            try requireCapability("edit")
            let store = try openStore()
            let r = try targetMessage(store, guid: guid)
            guard r.bool("is_from_me") else { throw BanterError("refused", "only your own messages can be edited") }
            guard r.string("service") == "iMessage" else { throw BanterError("refused", "only iMessages can be edited") }
            let sent = AppleTime.date(fromChatDB: r.int("date")) ?? .distantPast
            guard now().timeIntervalSince(sent) <= 15 * 60 else { throw BanterError("refused", "messages can only be edited for 15 minutes") }
            let summary = SummaryInfo.decode(r.data("message_summary_info"))
            guard summary.edits.filter({ $0.part == part }).count < 5 else { throw BanterError("refused", "a message can be edited 5 times") }
            guard let chat = r.string("chat_guid") else { throw BanterError.notFound("message \(guid) has no chat") }
            let (t, chatRowID) = try target(store, chat: chat)
            let before = r.int("date_edited") ?? 0
            _ = try agent.call("edit", withHint([("chat", t.json), ("guid", .string(guid)), ("part", .int(Int64(part))), ("text", .string(text))],
                                                hint(store, chatRowID: chatRowID, guid: guid, part: part)), timeout: 30)
            return try wait("edit") { s in
                let now = try s.db.scalarInt("SELECT IFNULL(date_edited, 0) FROM message WHERE guid = ?", [.text(guid)]) ?? 0
                guard now > before else { return nil }
                return confirmed(try s.message(guid: guid) ?? .null)
            }
        }
    }

    public func unsend(guid: String, part: Int, clientID: String) throws -> JSON {
        try once(clientID, method: "unsend") {
            try requireCapability("unsend")
            let store = try openStore()
            let r = try targetMessage(store, guid: guid)
            guard r.bool("is_from_me") else { throw BanterError("refused", "only your own messages can be unsent") }
            guard r.string("service") == "iMessage" else { throw BanterError("refused", "only iMessages can be unsent") }
            let sent = AppleTime.date(fromChatDB: r.int("date")) ?? .distantPast
            guard now().timeIntervalSince(sent) <= 2 * 60 else { throw BanterError("refused", "messages can only be unsent for 2 minutes") }
            guard let chat = r.string("chat_guid") else { throw BanterError.notFound("message \(guid) has no chat") }
            let (t, chatRowID) = try target(store, chat: chat)
            _ = try agent.call("unsend", withHint([("chat", t.json), ("guid", .string(guid)), ("part", .int(Int64(part)))],
                                                  hint(store, chatRowID: chatRowID, guid: guid, part: part)), timeout: 30)
            return try wait("unsend") { s in
                guard let row = try s.db.query("SELECT \(s.mcol("message_summary_info")) AS msi, \(s.mcol("date_retracted")) AS dr FROM message m WHERE m.guid = ?", [.text(guid)]).first else { return nil }
                let info = SummaryInfo.decode(row.data("msi"))
                guard info.retractedParts.contains(part) || (row.int("dr") ?? 0) > 0 else { return nil }
                return confirmed(try s.message(guid: guid) ?? .null)
            }
        }
    }

    public func markRead(chat: String, clientID: String) throws -> JSON {
        try once(clientID, method: "chat.markRead") {
            try requireCapability("chat.markRead")
            let store = try openStore()
            let (t, chatRowID) = try target(store, chat: chat)
            // Its newest message: the agent opens that link if the chat's own opens a New Message.
            let latest = try store.db.query("""
                SELECT m.guid AS g FROM chat_message_join j JOIN message m ON m.ROWID = j.message_id
                WHERE j.chat_id = ? AND IFNULL(\(store.mcol("associated_message_type")), 0) = 0 ORDER BY m.date DESC LIMIT 1
                """, [.int(chatRowID)]).first?.string("g")
            _ = try agent.call("chat.markRead", .object([("chat", t.json), ("latest", .str(latest))]), timeout: 30)
            return try wait("chat.markRead") { s in
                let unread = try s.db.scalarInt("""
                    SELECT count(*) FROM chat_message_join j JOIN message m ON m.ROWID = j.message_id
                    WHERE j.chat_id = ? AND m.is_read = 0 AND m.is_from_me = 0 AND IFNULL(\(s.mcol("item_type")), 0) = 0
                    AND m.is_finished = 1 AND IFNULL(\(s.mcol("associated_message_type")), 0) = 0
                    """, [.int(chatRowID)]) ?? 0
                guard unread == 0 else { return nil }
                return .object([("state", .string("confirmed")), ("chat", try s.chat(guid: chat) ?? .null)])
            }
        }
    }

    /// Has Messages download an attachment the Mac doesn't have yet, and answers once chat.db
    /// shows it transferred (state 5) and its file is readable. One already on the Mac answers at
    /// once without touching Messages.
    public func downloadAttachment(guid: String, clientID: String) throws -> JSON {
        try once(clientID, method: "attachment.download") {
            let store = try openStore()
            guard let place = try store.attachmentPlace(guid: guid) else { throw BanterError.notFound("no attachment \(guid)") }
            func done(_ s: MessageStore, _ p: MessageStore.AttachmentPlace) throws -> JSON {
                .object([("state", .string("confirmed")), ("attachment", .string(guid)), ("message", try s.message(guid: p.message) ?? .null)])
            }
            if place.available { return try done(store, place) }
            guard let chat = place.chat else { throw BanterError.notFound("attachment \(guid) isn't in a chat") }
            try requireCapability("attachment.download")
            let (t, chatRowID) = try target(store, chat: chat)
            _ = try agent.call("attachment.download", withHint([("chat", t.json), ("guid", .string(place.message)), ("part", .int(Int64(place.part))),
                                                                ("name", .str(place.name))], hint(store, chatRowID: chatRowID, guid: place.message, part: place.part)),
                               timeout: 45)
            return try wait("attachment.download") { s in
                guard let p = try s.attachmentPlace(guid: guid) else { return nil }
                if p.transferState == 6 {
                    throw BanterError("unconfirmed", "Messages couldn't download the attachment", reason: "download_failed")
                }
                guard p.transferState == 5, p.available else { return nil }
                return try done(s, p)
            }
        }
    }

    public func setTyping(chat: String, on: Bool) throws -> JSON {
        try requireCapability("typing.set")
        let store = try openStore()
        let (t, _) = try target(store, chat: chat)
        _ = try agent.call("typing.set", .object([("chat", t.json), ("on", .bool(on))]), timeout: 15)
        return .object([("state", .string("best_effort"))])
    }
}

extension ClientIDStore {
    /// Looks without claiming.
    func claimPeek(_ id: String) throws -> Claim {
        let c = try claim(id)
        if c == .fresh { try finish(id, result: nil) }
        return c
    }
}
