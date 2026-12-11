import Foundation

public struct BanterError: Error, CustomStringConvertible {
    public var kind: String          // docs/protocol.md error kinds
    public var message: String
    public var reason: String?       // for "unavailable": a capability state
    public var extra: [(String, JSON)] = []

    public init(_ kind: String, _ message: String, reason: String? = nil, extra: [(String, JSON)] = []) {
        self.kind = kind; self.message = message; self.reason = reason; self.extra = extra
    }

    public var description: String { "\(kind): \(message)" }

    public var code: Int64 {
        switch kind {
        case "bad_request": return -32602
        case "internal": return -32603
        case "not_found": return -32001
        case "no_db_access": return -32002
        case "agent_down": return -32003
        case "unavailable": return -32004
        case "refused": return -32005
        case "unconfirmed": return -32006
        case "cursor_expired": return -32007
        default: return -32000
        }
    }

    public var json: JSON {
        var data: [(String, JSON)] = [("kind", .string(kind))]
        if let reason { data.append(("reason", .string(reason))) }
        data.append(contentsOf: extra)
        return .object([("code", .int(code)), ("message", .string(message)), ("data", .object(data))])
    }

    public static func bad(_ m: String) -> BanterError { BanterError("bad_request", m) }
    public static func notFound(_ m: String) -> BanterError { BanterError("not_found", m) }
}

/// Reads chat.db (read-only, WAL-aware) and turns rows into the protocol's Chat, Message and
/// Attachment objects. Not thread-safe: give each thread its own store.
public final class MessageStore {
    public let db: SQLiteDB
    public let paths: BanterPaths
    public let contacts: ContactBook
    public let variants: VariantCache
    let messageColumns: Set<String>
    let chatColumns: Set<String>
    private var dimensionCache: [String: (Int, Int)] = [:]
    private var pinnedCache: (Date, Set<String>)?
    let fallbacks = FallbackIndex()

    public init(paths: BanterPaths, contacts: ContactBook) throws {
        self.paths = paths
        self.contacts = contacts
        self.variants = VariantCache(dir: paths.variantCache)
        do {
            db = try SQLiteDB(readOnlyPath: paths.chatDB)
            _ = try db.scalarInt("SELECT count(*) FROM sqlite_master")
        } catch {
            throw BanterError("no_db_access", "can't open \(paths.chatDB): \(error). Give sshd Full Disk Access.")
        }
        messageColumns = db.tableColumns("message")
        chatColumns = db.tableColumns("chat")
    }

    // MARK: identity

    public func maxRowID() throws -> Int64 { try db.scalarInt("SELECT IFNULL(MAX(ROWID), 0) FROM message") ?? 0 }

    /// Stable per database: changes for a different Mac or a rebuilt database.
    public func dbID() -> String {
        let first = (try? db.query("SELECT guid FROM message ORDER BY ROWID ASC LIMIT 1").first?.string("guid")) ?? nil
        let firstChat = (try? db.query("SELECT guid FROM chat ORDER BY ROWID ASC LIMIT 1").first?.string("guid")) ?? nil
        return String(SHA256.hex("banter-db|\(first ?? "-")|\(firstChat ?? "-")").prefix(24))
    }

    // MARK: SQL fragments

    func mcol(_ c: String) -> String { messageColumns.contains(c) ? "m.\(c)" : "NULL" }

    var messageSelect: String {
        """
        SELECT m.ROWID AS rowid, m.guid, m.text, \(mcol("attributedBody")) AS attributedBody, m.handle_id, m.service,
               m.date, m.date_read, m.date_delivered, m.is_from_me, m.is_read, m.is_delivered,
               IFNULL(\(mcol("item_type")), 0) AS item_type, IFNULL(\(mcol("group_action_type")), 0) AS group_action_type,
               \(mcol("group_title")) AS group_title, \(mcol("associated_message_guid")) AS associated_message_guid,
               IFNULL(\(mcol("associated_message_type")), 0) AS associated_message_type,
               \(mcol("associated_message_emoji")) AS associated_message_emoji,
               \(mcol("message_summary_info")) AS message_summary_info,
               \(mcol("thread_originator_guid")) AS thread_originator_guid, \(mcol("thread_originator_part")) AS thread_originator_part,
               \(mcol("date_edited")) AS date_edited, \(mcol("date_retracted")) AS date_retracted,
               IFNULL(\(mcol("is_audio_message")), 0) AS is_audio_message,
               \(mcol("balloon_bundle_id")) AS balloon_bundle_id, \(mcol("payload_data")) AS payload_data,
               h.id AS handle, oh.id AS other_handle_id,
               (SELECT c.guid FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id WHERE j.message_id = m.ROWID LIMIT 1) AS chat_guid
        FROM message m
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        LEFT JOIN handle oh ON oh.ROWID = \(messageColumns.contains("other_handle") ? "m.other_handle" : "NULL")
        """
    }

    /// Rows banter shows: ordinary messages and group events, never tapbacks.
    var visibleFilter: String { "\(Reactions.sqlNotReaction) AND IFNULL(\(mcol("item_type")), 0) IN (0, 1, 2, 3)" }

    // MARK: people

    public func person(handle: String?) -> JSON {
        guard let handle else { return .null }
        let c = contacts.contact(forHandle: handle)
        return .object([
            ("handle", .string(handle)),
            ("contact_id", .string(c?.id ?? "handle:\(handle)")),
            ("name", .string(c.map { $0.name.isEmpty ? formatHandle(handle) : $0.name } ?? formatHandle(handle))),
            ("photo_hash", .str(c?.photoHash)),
        ])
    }

    func displayName(handle: String?) -> String {
        guard let handle else { return "Someone" }
        if let c = contacts.contact(forHandle: handle), !c.name.isEmpty { return c.name }
        return formatHandle(handle)
    }

    // MARK: messages

    public func messages(rowids: [Int64]) throws -> [JSON] {
        guard !rowids.isEmpty else { return [] }
        var rows: [Row] = []
        for chunk in rowids.chunked(400) {
            let ph = chunk.map { _ in "?" }.joined(separator: ",")
            rows += try db.query(messageSelect + " WHERE m.ROWID IN (\(ph))", chunk.map { .int($0) })
        }
        let order = Dictionary(uniqueKeysWithValues: rowids.enumerated().map { ($1, $0) })
        rows.sort { (order[$0.int("rowid") ?? 0] ?? 0) < (order[$1.int("rowid") ?? 0] ?? 0) }
        return try build(rows)
    }

    public func message(guid: String) throws -> JSON? {
        let rows = try db.query(messageSelect + " WHERE m.guid = ?", [.text(guid)])
        return try build(rows).first
    }

    public func rowid(guid: String) throws -> Int64? {
        try db.scalarInt("SELECT ROWID FROM message WHERE guid = ?", [.text(guid)])
    }

    struct AttachmentRow {
        var guid: String
        var path: String?
        var uti: String?
        var mime: String
        var name: String?
        var size: Int64
        var isSticker: Bool
        var transferState: Int64
    }

    func attachments(forMessages ids: [Int64]) throws -> [Int64: [AttachmentRow]] {
        var out: [Int64: [AttachmentRow]] = [:]
        for chunk in ids.chunked(400) {
            let ph = chunk.map { _ in "?" }.joined(separator: ",")
            let rows = try db.query("""
                SELECT j.message_id, a.guid, a.filename, a.uti, a.mime_type, a.transfer_name, a.total_bytes,
                       IFNULL(a.is_sticker, 0) AS is_sticker, IFNULL(a.transfer_state, 0) AS transfer_state
                FROM message_attachment_join j JOIN attachment a ON a.ROWID = j.attachment_id
                WHERE j.message_id IN (\(ph)) ORDER BY j.message_id, a.ROWID
                """, chunk.map { .int($0) })
            for r in rows {
                guard let mid = r.int("message_id"), let guid = r.string("guid") else { continue }
                let name = r.string("transfer_name") ?? r.string("filename").map { ($0 as NSString).lastPathComponent }
                out[mid, default: []].append(AttachmentRow(
                    guid: guid, path: r.string("filename").map(paths.expand), uti: r.string("uti"),
                    mime: Media.mime(uti: r.string("uti"), mime: r.string("mime_type"), name: name),
                    name: name, size: r.int("total_bytes") ?? 0, isSticker: r.bool("is_sticker"),
                    transferState: r.int("transfer_state") ?? 0))
            }
        }
        return out
    }

    func attachmentJSON(_ a: AttachmentRow, voice: Bool) -> JSON {
        let available = a.path.map { FileManager.default.isReadableFile(atPath: $0) } ?? false
        var dims: (Int, Int)?
        if available, Media.isImage(a.mime), let p = a.path {
            if let d = dimensionCache[a.guid] { dims = d } else {
                dims = Media.dimensions(path: p)
                if let d = dims { dimensionCache[a.guid] = d }
            }
        }
        return .object([
            ("guid", .string(a.guid)),
            ("name", .str(a.name)),
            ("mime", .string(a.mime)),
            ("uti", .str(a.uti)),
            ("size", .int(a.size)),
            ("width", .num(dims?.0)),
            ("height", .num(dims?.1)),
            ("duration", .null),
            ("is_sticker", .bool(a.isSticker)),
            ("is_voice", .bool(voice || a.uti == "com.apple.coreaudio-format")),
            ("available", .bool(available)),
        ])
    }

    func reactionRows(targets guids: [String], partCounts: [String: Int]) throws -> [Reactions.Row] {
        var keys: [String] = []
        for g in guids {
            keys.append("bp:\(g)")
            keys.append(g)
            for p in 0...max(partCounts[g] ?? 1, 1) { keys.append("p:\(p)/\(g)") }
        }
        var out: [Reactions.Row] = []
        for chunk in keys.chunked(400) {
            let ph = chunk.map { _ in "?" }.joined(separator: ",")
            let rows = try db.query("""
                SELECT m.ROWID AS rowid, m.associated_message_guid, m.associated_message_type, \(mcol("associated_message_emoji")) AS emoji,
                       m.is_from_me, m.date, h.id AS handle
                FROM message m LEFT JOIN handle h ON h.ROWID = m.handle_id
                WHERE m.associated_message_guid IN (\(ph))
                """, chunk.map { .text($0) })
            for r in rows {
                guard let t = r.string("associated_message_guid"), let type = r.int("associated_message_type"), Reactions.isReaction(type) else { continue }
                out.append(Reactions.Row(rowid: r.int("rowid") ?? 0, target: t, type: type, emoji: r.string("emoji"),
                                         fromMe: r.bool("is_from_me"), handle: r.string("handle"), date: r.int("date")))
            }
        }
        return out
    }

    func threadCounts(_ guids: [String]) throws -> [String: Int64] {
        guard messageColumns.contains("thread_originator_guid") else { return [:] }
        var out: [String: Int64] = [:]
        for chunk in guids.chunked(400) {
            let ph = chunk.map { _ in "?" }.joined(separator: ",")
            for r in try db.query("SELECT thread_originator_guid AS g, count(*) AS n FROM message WHERE thread_originator_guid IN (\(ph)) GROUP BY 1", chunk.map { .text($0) }) {
                if let g = r.string("g") { out[g] = r.int("n") ?? 0 }
            }
        }
        return out
    }

    /// One part of a message, before it becomes JSON: its index, and its text or attachment.
    struct PartSlot {
        var index: Int
        var text: String?
        var mentions: [JSON] = []
        var links: [JSON] = []
        var attachment: AttachmentRow?
    }

    /// The parts of a message row: from attributedBody when present, else text plus attachments.
    func partSlots(row: Row, attachments: [AttachmentRow], retracted: Set<Int>) -> [PartSlot] {
        var out: [PartSlot] = []
        var used = Set<String>()
        let byGUID = Dictionary(attachments.map { ($0.guid, $0) }, uniquingKeysWith: { a, _ in a })
        if let body = row.data("attributedBody").flatMap(AttributedBody.decode) {
            for p in body.parts where !retracted.contains(p.index) {
                if let g = p.attachmentGUID {
                    if let a = byGUID[g] { out.append(PartSlot(index: p.index, attachment: a)); used.insert(g) }
                } else if !p.text.isEmpty {
                    out.append(PartSlot(index: p.index, text: p.text,
                        mentions: p.mentions.map { .object([("handle", .string($0.handle)), ("offset", .int(Int64($0.offset))), ("length", .int(Int64($0.length)))]) },
                        links: p.links.map { .object([("url", .string($0.url)), ("offset", .int(Int64($0.offset))), ("length", .int(Int64($0.length)))]) }))
                }
            }
        } else if let t = row.string("text") {
            let cleaned = t.replacingOccurrences(of: "\u{FFFC}", with: "")
            if !cleaned.isEmpty && !retracted.contains(0) { out.append(PartSlot(index: 0, text: cleaned)) }
        }
        var next = (out.map { $0.index }.max() ?? -1) + 1
        for a in attachments where !used.contains(a.guid) {
            if !retracted.contains(next) { out.append(PartSlot(index: next, attachment: a)) }
            next += 1
        }
        return out.sorted { $0.index < $1.index }
    }

    func parts(row: Row, attachments: [AttachmentRow], retracted: Set<Int>) -> [JSON] {
        let voice = row.bool("is_audio_message")
        return partSlots(row: row, attachments: attachments, retracted: retracted).map { p in
            if let a = p.attachment {
                return .object([("index", .int(Int64(p.index))), ("kind", .string("attachment")), ("attachment", attachmentJSON(a, voice: voice))])
            }
            return .object([("index", .int(Int64(p.index))), ("kind", .string("text")), ("text", .string(p.text ?? "")),
                            ("mentions", .array(p.mentions)), ("links", .array(p.links))])
        }
    }

    func build(_ rows: [Row]) throws -> [JSON] {
        guard !rows.isEmpty else { return [] }
        let ids = rows.compactMap { $0.int("rowid") }
        let guids = rows.compactMap { $0.string("guid") }
        let atts = try attachments(forMessages: ids)
        var partCounts: [String: Int] = [:]
        for r in rows { if let g = r.string("guid") { partCounts[g] = max(1, (atts[r.int("rowid") ?? 0]?.count ?? 0) + 1) } }
        var reactionInput = try reactionRows(targets: guids, partCounts: partCounts)
        // Text-fallback tapbacks (FallbackIndex), per chat, from rows dated after the oldest target.
        var byChat: [String: (Set<String>, Int64)] = [:]
        for r in rows {
            guard let c = r.string("chat_guid"), let g = r.string("guid") else { continue }
            var e = byChat[c] ?? ([], Int64.max)
            e.0.insert(g); e.1 = min(e.1, r.int("date") ?? 0)
            byChat[c] = e
        }
        for (c, (targets, since)) in byChat {
            guard let cid = try chatRowID(guid: c) else { continue }
            reactionInput += try fallbackReactionRows(chat: cid, targets: targets, since: since)
        }
        let reactions = Reactions.fold(reactionInput)
        let threads = try threadCounts(guids)
        return rows.map { buildOne($0, attachments: atts[$0.int("rowid") ?? 0] ?? [], reactions: reactions, threads: threads) }
    }

    func buildOne(_ r: Row, attachments: [AttachmentRow], reactions: [String: [Reactions.Reaction]], threads: [String: Int64]) -> JSON {
        let guid = r.string("guid") ?? ""
        let fromMe = r.bool("is_from_me")
        let summary = SummaryInfo.decode(r.data("message_summary_info"))
        var retracted = Set(summary.retractedParts)
        if retracted.isEmpty, (r.int("date_retracted") ?? 0) > 0 { retracted = [0] }
        var attachments = attachments
        var linkPreview: JSON = .null
        if r.string("balloon_bundle_id") == LinkPreview.balloonBundleID {
            if let lp = LinkPreview.decode(r.data("payload_data")) { linkPreview = linkPreviewJSON(lp, guid: guid, attachments: attachments) }
            // The preview's image and icon travel as .pluginPayloadAttachment files: they belong
            // to the preview, not the message's parts.
            attachments.removeAll { Self.isPluginPayload($0) }
        }
        let parts = parts(row: r, attachments: attachments, retracted: retracted)
        let itemType = r.int("item_type") ?? 0
        var kind = "message"
        var groupEvent: JSON = .null
        if itemType != 0 {
            kind = "group_event"
            groupEvent = self.groupEvent(r, itemType: itemType)
        } else if !retracted.isEmpty && parts.isEmpty {
            kind = "unsent_notice"
        }
        var replyTo: JSON = .null
        if let t = r.string("thread_originator_guid"), !t.isEmpty {
            let part = r.string("thread_originator_part").flatMap { Int($0.split(separator: ":").first ?? "") } ?? 0
            replyTo = .object([("guid", .string(t)), ("part", .int(Int64(part)))])
        }
        let delivered = (r.int("date_delivered") ?? 0) > 0 ? AppleTime.iso(chatDB: r.int("date_delivered")) : nil
        let read = (r.int("date_read") ?? 0) > 0 ? AppleTime.iso(chatDB: r.int("date_read")) : nil
        return .object([
            ("guid", .string(guid)),
            ("chat", .str(r.string("chat_guid"))),
            ("rowid", .int(r.int("rowid") ?? 0)),
            ("from_me", .bool(fromMe)),
            ("sender", fromMe ? .null : person(handle: r.string("handle"))),
            ("service", .str(r.string("service"))),
            ("sent", .str(AppleTime.iso(chatDB: r.int("date")))),
            ("delivered", .str(delivered)),
            ("read", .str(read)),
            ("parts", .array(parts)),
            ("edits", .array(summary.edits.map { .object([("part", .int(Int64($0.part))), ("text", .string($0.text)), ("at", .str(AppleTime.iso($0.at)))]) })),
            ("unsent_parts", .array(retracted.sorted().map { .int(Int64($0)) })),
            ("reply_to", replyTo),
            ("thread_reply_count", .int(threads[guid] ?? 0)),
            ("reactions", .array((reactions[guid] ?? []).map { x in
                .object([("kind", .string(x.kind)), ("emoji", .str(x.emoji)), ("part", .int(Int64(x.part))),
                         ("from_me", .bool(x.fromMe)), ("sender", x.fromMe ? .null : person(handle: x.handle)),
                         ("at", .str(AppleTime.iso(chatDB: x.date)))])
            })),
            ("kind", .string(kind)),
            ("group_event", groupEvent),
            ("link_preview", linkPreview),
        ])
    }

    static func isPluginPayload(_ a: AttachmentRow) -> Bool {
        (a.name ?? a.path ?? "").hasSuffix(".pluginPayloadAttachment")
    }

    /// A preview's image or icon index names one of the message's attachments: the one whose guid
    /// is at_<index>_<message guid>, else the index-th in ROWID order. Only files on the Mac count.
    func linkPreviewJSON(_ lp: LinkPreview, guid: String, attachments: [AttachmentRow]) -> JSON {
        func attachment(_ index: Int?) -> JSON {
            guard let i = index else { return .null }
            let a = attachments.first { $0.guid == "at_\(i)_\(guid)" } ?? (i < attachments.count ? attachments[i] : nil)
            guard let a, let p = a.path, FileManager.default.isReadableFile(atPath: p) else { return .null }
            return .string(a.guid)
        }
        return .object([
            ("url", .string(lp.url)),
            ("title", .str(lp.title)),
            ("site", .str(lp.site)),
            ("summary", .str(lp.summary)),
            ("image", attachment(lp.imageIndex)),
            ("icon", attachment(lp.iconIndex)),
        ])
    }

    func groupEvent(_ r: Row, itemType: Int64) -> JSON {
        let actor = r.bool("is_from_me") ? "You" : displayName(handle: r.string("handle"))
        let other = displayName(handle: r.string("other_handle_id"))
        let action = r.int("group_action_type") ?? 0
        let type: String
        let text: String
        switch (itemType, action) {
        case (1, 0): type = "added"; text = "\(actor) added \(other)"
        case (1, _): type = "removed"; text = "\(actor) removed \(other)"
        case (2, _):
            type = "renamed"
            if let t = r.string("group_title"), !t.isEmpty { text = "\(actor) named the conversation “\(t)”" } else { text = "\(actor) removed the conversation name" }
        case (3, 0): type = "left"; text = "\(actor) left the conversation"
        default: type = "photo_changed"; text = action == 2 ? "\(actor) removed the group photo" : "\(actor) changed the group photo"
        }
        return .object([("type", .string(type)), ("text", .string(text))])
    }

    // MARK: chats

    struct ChatRow {
        var rowid: Int64
        var guid: String
        var style: Int64
        var service: String?
        var displayName: String?
        var identifier: String?
        var groupID: String?
        var properties: Data?
        var lastRead: Int64?
        var lastDate: Int64?
    }

    func chatRow(_ r: Row) -> ChatRow {
        ChatRow(rowid: r.int("ROWID") ?? 0, guid: r.string("guid") ?? "", style: r.int("style") ?? 45,
                service: r.string("service_name"), displayName: r.string("display_name"), identifier: r.string("chat_identifier"),
                groupID: r.string("group_id"), properties: r.data("properties"), lastRead: r.int("last_read_message_timestamp"),
                lastDate: r.int("last_date"))
    }

    var chatSelect: String {
        let lr = chatColumns.contains("last_read_message_timestamp") ? "c.last_read_message_timestamp" : "NULL AS last_read_message_timestamp"
        return "SELECT c.ROWID, c.guid, c.style, c.service_name, c.display_name, c.chat_identifier, c.group_id, c.properties, \(lr)"
    }

    func chatRow(guid: String) throws -> ChatRow? {
        try db.query(chatSelect + ", (SELECT MAX(message_date) FROM chat_message_join WHERE chat_id = c.ROWID) AS last_date FROM chat c WHERE c.guid = ?", [.text(guid)])
            .first.map(chatRow)
    }

    public func chatExists(_ guid: String) throws -> Bool { try chatRow(guid: guid) != nil }

    public func chats(limit: Int, before: Date?) throws -> ([JSON], Bool) {
        let (list, more) = try chatsDated(limit: limit, before: before)
        return (list.map { $0.0 }, more)
    }

    /// Chats with their last activity, newest first: what chats.list merges with WhatsApp's.
    public func chatsDated(limit: Int, before: Date?) throws -> ([(JSON, Date)], Bool) {
        let lim = max(1, min(limit, 500))
        var params: [SQLValue] = []
        var having = ""
        if let before {
            having = "HAVING last_date < ?"
            params.append(.int(AppleTime.chatDBValue(from: before)))
        }
        params.append(.int(Int64(lim + 1)))
        let rows = try db.query(chatSelect + """
            , MAX(j.message_date) AS last_date
            FROM chat c JOIN chat_message_join j ON j.chat_id = c.ROWID
            GROUP BY c.ROWID \(having) ORDER BY last_date DESC LIMIT ?
            """, params)
        let more = rows.count > lim
        return (try rows.prefix(lim).map { r in
            let c = chatRow(r)
            return (try chatJSON(c), AppleTime.date(fromChatDB: c.lastDate) ?? .distantPast)
        }, more)
    }

    public func chat(guid: String) throws -> JSON? {
        guard let row = try chatRow(guid: guid) else { return nil }
        return try chatJSON(row)
    }

    public func participants(chatRowID: Int64) throws -> [String] {
        try db.query("SELECT h.id FROM chat_handle_join chj JOIN handle h ON h.ROWID = chj.handle_id WHERE chj.chat_id = ? ORDER BY h.ROWID", [.int(chatRowID)])
            .compactMap { $0.string("id") }
    }

    func pinned() -> Set<String> {
        if let (at, set) = pinnedCache, Date().timeIntervalSince(at) < 30 { return set }
        var set = Set<String>()
        if let data = FileManager.default.contents(atPath: paths.pinning),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let pd = plist["pD"] as? [String: Any], let pins = pd["pP"] as? [Any] {
            for p in pins { if let s = p as? String { set.insert(s) } }
        }
        pinnedCache = (Date(), set)
        return set
    }

    /// A group's members by first name (anyone not in Contacts by their whole number or address,
    /// never its first word, "+1").
    func memberFirstNames(_ handles: [String]) -> [String] {
        handles.map { h -> String in
            if let c = contacts.contact(forHandle: h), !c.name.isEmpty { return c.name.split(separator: " ").first.map(String.init) ?? c.name }
            return formatHandle(h)
        }.filter { !$0.isEmpty }
    }

    func chatName(_ c: ChatRow, handles: [String]) -> String {
        if let n = c.displayName, !n.isEmpty { return n }
        if c.style == 43 {
            let names = memberFirstNames(handles)
            return names.count <= 3 ? names.joined(separator: ", ") : names.prefix(2).joined(separator: ", ") + " & \(names.count - 2) others"
        }
        return displayName(handle: handles.first ?? c.identifier)
    }

    /// The newest chats with the names Messages' conversation list may show for them, to tell
    /// which chat a row is: banter's own name, and for an unnamed group the lists Messages
    /// writes ("Lena & Max", "Lena, Max & Sam").
    public func typingCandidates(limit: Int = 120) throws -> [ChatListTyping.Candidate] {
        let rows = try db.query(chatSelect + """
            , MAX(j.message_date) AS last_date
            FROM chat c JOIN chat_message_join j ON j.chat_id = c.ROWID
            GROUP BY c.ROWID ORDER BY last_date DESC LIMIT ?
            """, [.int(Int64(limit))])
        var out: [ChatListTyping.Candidate] = []
        for r in rows {
            let c = chatRow(r)
            let handles = try participants(chatRowID: c.rowid)
            let people = handles.map { contacts.contact(forHandle: $0)?.id ?? Handles.key($0) }
            var names = [chatName(c, handles: handles)]
            if c.style == 43, (c.displayName ?? "").isEmpty {
                let firsts = memberFirstNames(handles)
                if firsts.count >= 2 { names.append(firsts.dropLast().joined(separator: ", ") + " & " + firsts.last!) }
            }
            if c.style != 43, let h = handles.first ?? c.identifier { names.append(formatHandle(h)) }
            for n in Set(names) { out.append(.init(chat: c.guid, name: n, people: people)) }
        }
        return out
    }

    func chatJSON(_ c: ChatRow) throws -> JSON {
        let handles = try participants(chatRowID: c.rowid)
        let isGroup = c.style == 43
        let people = handles.map { person(handle: $0) }
        let name = chatName(c, handles: handles)
        var photo: JSON = .object([("kind", .string("none")), ("hash", .null)])
        if isGroup, let g = groupPhotoGUID(c.properties),
           let a = try db.query("SELECT guid, total_bytes FROM attachment WHERE guid = ?", [.text(g)]).first {
            photo = .object([("kind", .string("group")), ("hash", .string(photoHashVersion(String(SHA256.hex("\(g)|\(a.int("total_bytes") ?? 0)").prefix(32)))))])
        } else if !isGroup, let h = handles.first, let ct = contacts.contact(forHandle: h), let hash = ct.photoHash {
            photo = .object([("kind", .string("contact")), ("hash", .string(hash))])
        }
        let recent = try db.query("""
            SELECT m.ROWID AS rowid, m.text FROM chat_message_join j JOIN message m ON m.ROWID = j.message_id
            WHERE j.chat_id = ? AND \(visibleFilter) ORDER BY j.message_date DESC, m.ROWID DESC LIMIT 12
            """, [.int(c.rowid)])
        let last = try withoutFolded(recent.compactMap { r in r.int("rowid").map { ($0, c.rowid, r.string("text")) } }).first
        let lastMessage = try last.flatMap { try messages(rowids: [$0]).first } ?? .null
        let unread = try db.scalarInt("""
            SELECT count(*) FROM chat_message_join j JOIN message m ON m.ROWID = j.message_id
            WHERE j.chat_id = ? AND m.is_read = 0 AND m.is_from_me = 0 AND IFNULL(\(mcol("item_type")), 0) = 0
              AND m.is_finished = 1 AND IFNULL(\(mcol("associated_message_type")), 0) = 0
            """, [.int(c.rowid)]) ?? 0
        let pins = pinned()
        let isPinned = pins.contains(c.guid) || c.identifier.map(pins.contains) == true || c.groupID.map(pins.contains) == true
        let lastRead = (c.lastRead ?? 0) > 0 ? AppleTime.iso(chatDB: c.lastRead) : nil
        let reaction = try lastReaction(chat: c)
        return .object([
            ("chat", .string(c.guid)),
            ("service", .string(try service(of: c))),
            ("is_group", .bool(isGroup)),
            ("name", .string(name)),
            ("participants", .array(people)),
            ("photo", photo),
            ("last_message", lastMessage),
            ("last_reaction", reaction ?? .null),
            ("last_activity", .str(Reactions.lastActivity(lastMessage, reaction))),
            ("unread", .int(unread)),
            ("last_read", .str(lastRead)),
            ("pinned", .bool(isPinned)),
        ])
    }

    /// The chat's newest tapback, if it still stands (not taken back or replaced since).
    func lastReaction(chat c: ChatRow) throws -> JSON? {
        guard let r = try db.query("""
            SELECT m.associated_message_guid AS amg, m.date AS date FROM chat_message_join j JOIN message m ON m.ROWID = j.message_id
            WHERE j.chat_id = ? AND IFNULL(\(mcol("associated_message_type")), 0) BETWEEN 2000 AND 2007
            ORDER BY j.message_date DESC, m.ROWID DESC LIMIT 1
            """, [.int(c.rowid)]).first, let amg = r.string("amg"), let at = AppleTime.iso(chatDB: r.int("date")),
              let m = try message(guid: Reactions.parseTarget(amg).guid),
              let x = m["reactions"]?.array?.last(where: { $0["at"]?.string == at }) else { return nil }
        return Reactions.lastReaction(x, on: m)
    }

    /// The service the chat is on now. chat.service_name keeps whatever the chat started on (a chat
    /// that once fell back to SMS stays "SMS"), so this reads its recent messages instead: the
    /// newest of ours among the last 20, else the newest of theirs, else service_name.
    func service(of c: ChatRow) throws -> String {
        let rows = try db.query("""
            SELECT m.service, m.is_from_me FROM chat_message_join j JOIN message m ON m.ROWID = j.message_id
            WHERE j.chat_id = ? AND \(visibleFilter) AND IFNULL(\(mcol("item_type")), 0) = 0 AND m.service IS NOT NULL AND m.service != ''
            ORDER BY j.message_date DESC, m.ROWID DESC LIMIT 20
            """, [.int(c.rowid)])
        if let mine = rows.first(where: { $0.bool("is_from_me") })?.string("service") { return mine }
        if let newest = rows.first?.string("service") { return newest }
        return c.service ?? "iMessage"
    }

    func groupPhotoGUID(_ props: Data?) -> String? {
        guard let props, let p = try? PropertyListSerialization.propertyList(from: props, options: [], format: nil) as? [String: Any] else { return nil }
        return p["groupPhotoGuid"] as? String
    }

    public func chatRowIDs(handle: String) throws -> [String] {
        try db.query("""
            SELECT c.guid, (SELECT MAX(message_date) FROM chat_message_join WHERE chat_id = c.ROWID) AS d
            FROM chat c JOIN chat_handle_join chj ON chj.chat_id = c.ROWID JOIN handle h ON h.ROWID = chj.handle_id
            WHERE h.id = ? COLLATE NOCASE AND c.style = 45 ORDER BY d DESC
            """, [.text(handle)]).compactMap { $0.string("guid") }
    }

    // MARK: pages and search

    public func messagesPage(chat: String, beforeRowID: Int64?, limit: Int) throws -> ([JSON], Bool) {
        guard let c = try chatRow(guid: chat) else { throw BanterError.notFound("no chat \(chat)") }
        let lim = max(1, min(limit, 500))
        // Text-fallback tapbacks that fold onto a message aren't messages: skip them, and read on
        // until the page is full.
        // In time order, not ROWID order: Messages in iCloud writes history it syncs down later
        // with higher ROWIDs than newer messages. Paging is from a message (its date, then ROWID).
        var ids: [Int64] = []
        var before = try beforeRowID.map { try position(chat: c.rowid, rowid: $0) }
        var exhausted = false
        while ids.count <= lim && !exhausted {
            var params: [SQLValue] = [.int(c.rowid)]
            var cond = ""
            if let b = before {
                cond = "AND (j.message_date < ? OR (j.message_date = ? AND m.ROWID < ?))"
                params += [.int(b.date), .int(b.date), .int(b.rowid)]
            }
            let want = lim + 1 - ids.count
            params.append(.int(Int64(want)))
            let rows = try db.query("""
                SELECT m.ROWID AS rowid, m.text, j.message_date AS d FROM chat_message_join j JOIN message m ON m.ROWID = j.message_id
                WHERE j.chat_id = ? \(cond) AND \(visibleFilter) ORDER BY j.message_date DESC, m.ROWID DESC LIMIT ?
                """, params)
            exhausted = rows.count < want
            guard let last = rows.last, let lr = last.int("rowid") else { break }
            before = (last.int("d") ?? 0, lr)
            ids += try withoutFolded(rows.compactMap { r in r.int("rowid").map { ($0, c.rowid, r.string("text")) } })
        }
        let more = ids.count > lim
        let page = Array(ids.prefix(lim).reversed())
        return (try messages(rowids: page), more)
    }

    /// Decoded text, case- and accent-insensitive, newest first.
    public func search(query: String, chat: String?, limit: Int) throws -> [JSON] {
        guard !fold(query.trimmingCharacters(in: .whitespacesAndNewlines)).isEmpty else { throw BanterError.bad("empty query") }
        return try find(MessageQuery(text: query, chat: chat), limit: limit).map { $0.0 }
    }

    /// Messages matching every part of a query, newest first, as (message, sent).
    public func find(_ q: MessageQuery, limit: Int) throws -> [(JSON, Date)] {
        let needle = q.text.map { fold($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0.isEmpty ? nil : $0 }
        let lim = max(1, min(limit, 5000))
        var params: [SQLValue] = []
        var join = ""
        var cond = ""
        if let chat = q.chat {
            guard let c = try chatRow(guid: chat) else { throw BanterError.notFound("no chat \(chat)") }
            join = "JOIN chat_message_join j ON j.message_id = m.ROWID AND j.chat_id = ?"
            params.append(.int(c.rowid))
        }
        if needle != nil { cond += " AND (m.text IS NOT NULL OR \(mcol("attributedBody")) IS NOT NULL)" }
        if let a = q.after { cond += " AND m.date >= ?"; params.append(.int(AppleTime.chatDBValue(from: a))) }
        if let b = q.before { cond += " AND m.date < ?"; params.append(.int(AppleTime.chatDBValue(from: b))) }
        if let me = q.fromMe { cond += " AND m.is_from_me = ?"; params.append(.int(me ? 1 : 0)) }
        let senders = Set(q.senders.map(Handles.key))
        if !senders.isEmpty { cond += " AND m.is_from_me = 0" }
        var hits: [Int64] = []
        try db.each("""
            SELECT m.ROWID AS rowid, m.text, \(mcol("attributedBody")) AS attributedBody, h.id AS handle,
                   (SELECT chat_id FROM chat_message_join WHERE message_id = m.ROWID LIMIT 1) AS cid
            FROM message m \(join) LEFT JOIN handle h ON h.ROWID = m.handle_id
            WHERE \(visibleFilter) \(cond)
            ORDER BY m.date DESC, m.ROWID DESC
            """, params) { r in
            guard let id = r.int("rowid") else { return true }
            if !senders.isEmpty, !senders.contains(Handles.key(r.string("handle") ?? "")) { return true }
            var text = r.string("text")
            if text == nil || text?.isEmpty == true, let b = r.data("attributedBody") {
                text = AttributedBody.decode(b)?.plainText
            }
            if let needle, !(text.map { fold($0).contains(needle) } ?? false) { return true }
            // A text-fallback tapback that folds is a reaction, not a message.
            if let t = text, FallbackReactions.parse(t) != nil, (try? withoutFolded([(id, r.int("cid"), t)]).isEmpty) == true { return true }
            hits.append(id)
            return hits.count < lim
        }
        return try messages(rowids: hits).map { m in (m, m["sent"]?.string.flatMap(AppleTime.parseISO) ?? .distantPast) }
    }

    /// A message's place in its chat's time order: its date there, then its ROWID. A ROWID the
    /// chat doesn't hold (gone since) keeps its message's own date, else sorts as the newest.
    func position(chat: Int64, rowid: Int64) throws -> (date: Int64, rowid: Int64) {
        if let d = try db.scalarInt("SELECT message_date FROM chat_message_join WHERE chat_id = ? AND message_id = ?", [.int(chat), .int(rowid)]) {
            return (d, rowid)
        }
        if let d = try db.scalarInt("SELECT date FROM message WHERE ROWID = ?", [.int(rowid)]) { return (d, rowid) }
        return (Int64.max, rowid)
    }

    /// The messages just after one in its chat, oldest first.
    public func messagesAfter(chat: String, afterRowID: Int64, limit: Int) throws -> [JSON] {
        guard let c = try chatRow(guid: chat) else { throw BanterError.notFound("no chat \(chat)") }
        let lim = max(1, min(limit, 200))
        let a = try position(chat: c.rowid, rowid: afterRowID)
        let rows = try db.query("""
            SELECT m.ROWID AS rowid, m.text FROM chat_message_join j JOIN message m ON m.ROWID = j.message_id
            WHERE j.chat_id = ? AND (j.message_date > ? OR (j.message_date = ? AND m.ROWID > ?)) AND \(visibleFilter)
            ORDER BY j.message_date ASC, m.ROWID ASC LIMIT ?
            """, [.int(c.rowid), .int(a.date), .int(a.date), .int(a.rowid), .int(Int64(lim * 2))])
        let ids = try withoutFolded(rows.compactMap { r in r.int("rowid").map { ($0, c.rowid, r.string("text")) } })
        return try messages(rowids: Array(ids.prefix(lim)))
    }

    // MARK: attachments and photos

    public func attachmentFile(guid: String, variant: String) throws -> ServedFile {
        guard let r = try db.query("SELECT filename, uti, mime_type, transfer_name FROM attachment WHERE guid = ?", [.text(guid)]).first else {
            throw BanterError.notFound("no attachment \(guid)")
        }
        guard let fn = r.string("filename") else { throw BanterError("not_found", "attachment \(guid) isn't downloaded to the Mac") }
        var mime = Media.mime(uti: r.string("uti"), mime: r.string("mime_type"), name: r.string("transfer_name") ?? fn)
        if mime == "application/octet-stream" {
            // A link preview's image or icon (.pluginPayloadAttachment) names no type: sniff it.
            let fh = FileHandle(forReadingAtPath: paths.expand(fn))
            let head = (try? fh?.read(upToCount: 16)) ?? nil
            try? fh?.close()
            if let head, imageMime(head) != "application/octet-stream" { mime = imageMime(head) }
        }
        do {
            return try variants.file(guid: guid, source: paths.expand(fn), mime: mime, variant: variant)
        } catch let e as MediaError {
            switch e {
            case .unreadable: throw BanterError("not_found", "attachment \(guid): \(e)")
            case .unsupported: throw BanterError("bad_request", "attachment \(guid): \(e)")
            }
        }
    }

    /// Where an attachment sits: its message and chat, its part in that message (as `parts`
    /// numbers it), the name Messages shows for it, and whether its file is on the Mac.
    public struct AttachmentPlace: Equatable {
        public var message: String
        public var chat: String?
        public var part: Int
        public var name: String?
        public var available: Bool
        public var transferState: Int64
    }

    public func attachmentPlace(guid: String) throws -> AttachmentPlace? {
        guard let r = try db.query("""
            SELECT m.guid AS mguid, a.transfer_name, a.filename, IFNULL(a.transfer_state, 0) AS ts,
                   (SELECT c.guid FROM chat_message_join cj JOIN chat c ON c.ROWID = cj.chat_id WHERE cj.message_id = m.ROWID LIMIT 1) AS chat_guid
            FROM attachment a JOIN message_attachment_join j ON j.attachment_id = a.ROWID JOIN message m ON m.ROWID = j.message_id
            WHERE a.guid = ? LIMIT 1
            """, [.text(guid)]).first, let mguid = r.string("mguid") else { return nil }
        guard let message = try message(guid: mguid),
              let part = message["parts"]?.array?.first(where: { $0["attachment"]?["guid"]?.string == guid }) else { return nil }
        return AttachmentPlace(message: mguid, chat: r.string("chat_guid"), part: Int(part["index"]?.int ?? 0),
                               name: r.string("transfer_name") ?? r.string("filename").map { ($0 as NSString).lastPathComponent },
                               available: part["attachment"]?["available"]?.bool ?? false, transferState: r.int("ts") ?? 0)
    }

    /// A group's photo, from the attachment named in chat.properties' groupPhotoGuid.
    public func groupPhoto(chat: String) throws -> (Data, String)? {
        guard let c = try chatRow(guid: chat), let g = groupPhotoGUID(c.properties),
              let a = try db.query("SELECT filename, total_bytes FROM attachment WHERE guid = ?", [.text(g)]).first,
              let fn = a.string("filename"), let data = FileManager.default.contents(atPath: paths.expand(fn)) else { return nil }
        return (data, photoHashVersion(String(SHA256.hex("\(g)|\(a.int("total_bytes") ?? 0)").prefix(32))))
    }
}

extension Array {
    func chunked(_ n: Int) -> [[Element]] {
        stride(from: 0, to: count, by: n).map { Array(self[$0..<Swift.min($0 + n, count)]) }
    }
}
