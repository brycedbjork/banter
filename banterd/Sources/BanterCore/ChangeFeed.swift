import Foundation

/// The opaque cursor: database id, highest ROWID applied, and the Mac's clock (chat.db units)
/// at the last scan, then WhatsApp's store id and highest Z_PK applied when there is one.
/// Encoded as base64url so the app treats it as a token.
public struct Cursor: Equatable {
    public var dbID: String
    public var rowid: Int64
    public var macTime: Int64
    public var waID: String = ""
    public var waPK: Int64 = -1

    public var token: String {
        var raw = "b1|\(dbID)|\(rowid)|\(macTime)"
        if !waID.isEmpty { raw += "|\(waID)|\(waPK)" }
        return Data(raw.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    public init(dbID: String, rowid: Int64, macTime: Int64, waID: String = "", waPK: Int64 = -1) {
        self.dbID = dbID; self.rowid = rowid; self.macTime = macTime; self.waID = waID; self.waPK = waPK
    }

    public init?(token: String) {
        var b64 = token.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let d = Data(base64Encoded: b64), let s = String(data: d, encoding: .utf8) else { return nil }
        let p = s.split(separator: "|", omittingEmptySubsequences: false)
        guard p.count == 4 || p.count == 6, p[0] == "b1", let r = Int64(p[2]), let t = Int64(p[3]) else { return nil }
        dbID = String(p[1]); rowid = r; macTime = t
        if p.count == 6 {
            guard let w = Int64(p[5]) else { return nil }
            waID = String(p[4]); waPK = w
        }
    }
}

/// One change to send to the app.
public enum ChangeEvent: Equatable {
    case added(chat: String, rowid: Int64)
    case changed(chat: String, guid: String, rowid: Int64, what: String)
    case chatChanged(chat: String)
}

/// Finds what changed in chat.db. chat.db has no "modified at" column, so:
///  - new rows are ROWID > cursor;
///  - receipts, edits and unsends on recent rows come from a fingerprint of the newest rows;
///  - older rows are found by their read, delivered, edited and retracted dates;
///  - on replay after a reconnect, rows sent within unsend's two-minute window before the cursor
///    are re-sent as changed, because an unsend can leave date_retracted at 0.
public final class ChangeFeed {
    public let store: MessageStore
    /// WhatsApp's store, when this Mac has one: its changes ride the same cursor.
    public let whatsApp: WhatsAppFeed?
    public let dbID: String
    public private(set) var cursor: Cursor
    var fingerprints: [Int64: String] = [:]
    var lastDataVersion: Int64 = -1
    public static let window: Int64 = 2000
    /// Unsend works for two minutes after sending; leave margin for clock skew between devices.
    public static let unsendWindowNs: Int64 = 180 * 1_000_000_000
    /// Cursors older than this answer cursor_expired; the app resyncs from chats.list.
    public static let maxCursorAgeNs: Int64 = 30 * 86_400 * 1_000_000_000
    var nowMac: () -> Int64

    public init(store: MessageStore, whatsApp: WhatsAppStore? = nil, now: @escaping () -> Int64 = { AppleTime.nowChatDB }) throws {
        self.store = store
        self.whatsApp = try whatsApp.map { try WhatsAppFeed(store: $0) }
        self.nowMac = now
        dbID = store.dbID()
        cursor = Cursor(dbID: dbID, rowid: try store.maxRowID(), macTime: now(),
                        waID: self.whatsApp?.store.dbID ?? "", waPK: self.whatsApp?.maxPK ?? -1)
        try snapshotFingerprints()
        lastDataVersion = (try? store.db.dataVersion()) ?? -1
    }

    var hasDateRetracted: Bool { store.messageColumns.contains("date_retracted") }
    var hasDateEdited: Bool { store.messageColumns.contains("date_edited") }

    func fingerprintSQL(where cond: String) -> String {
        """
        SELECT m.ROWID AS rowid, m.guid, IFNULL(m.date_read, 0) || ':' || IFNULL(m.date_delivered, 0) || ':' || IFNULL(m.is_read, 0) || ':' ||
               IFNULL(m.is_delivered, 0) || ':' || IFNULL(m.error, 0) || ':' || IFNULL(\(store.mcol("date_edited")), 0) || ':' ||
               IFNULL(\(store.mcol("date_retracted")), 0) || ':' || IFNULL(length(\(store.mcol("message_summary_info"))), 0) || ':' ||
               IFNULL(hex(substr(\(store.mcol("message_summary_info")), -24)), '') || ':' ||
               IFNULL((SELECT group_concat(a.transfer_state || '/' || IFNULL(a.filename, '')) FROM message_attachment_join j
                       JOIN attachment a ON a.ROWID = j.attachment_id WHERE j.message_id = m.ROWID), '') AS fp,
               IFNULL(m.date_read, 0) AS dr, IFNULL(m.date_delivered, 0) AS dd, IFNULL(\(store.mcol("date_edited")), 0) AS de,
               IFNULL(m.is_read, 0) AS ir, IFNULL(m.is_delivered, 0) AS idl,
               (SELECT c.guid FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id WHERE j.message_id = m.ROWID LIMIT 1) AS chat_guid,
               IFNULL(m.associated_message_type, 0) AS amt, m.associated_message_guid AS amg,
               IFNULL(\(store.mcol("item_type")), 0) AS it, m.text AS txt
        FROM message m WHERE \(cond)
        """
    }

    func snapshotFingerprints() throws {
        fingerprints = [:]
        for r in try store.db.query(fingerprintSQL(where: "m.ROWID > ?"), [.int(cursor.rowid - Self.window)]) {
            if let id = r.int("rowid"), let fp = r.string("fp") { fingerprints[id] = fp }
        }
    }

    /// True when chat.db (or WhatsApp's store) has been written since the last call.
    public func dataChanged() -> Bool {
        let wa = whatsApp?.dataChanged() ?? false
        guard let v = try? store.db.dataVersion() else { return wa }
        if v != lastDataVersion { lastDataVersion = v; return true }
        return wa
    }

    /// Rows banter never shows as messages: tapbacks, Messages' bookkeeping rows (item_type 4+),
    /// and text-fallback tapbacks that fold onto a message. Their receipts and other date changes
    /// are never sent as message.changed, or the app would mirror them as messages.
    func isHidden(_ r: Row, rowid id: Int64) throws -> Bool {
        let amt = r.int("amt") ?? 0
        if Reactions.isReaction(amt) { return true }
        if ![0, 1, 2, 3].contains(r.int("it") ?? 0) { return true }
        if amt == 0, let t = r.string("txt"), FallbackReactions.parse(t) != nil, try store.fallbackTarget(rowid: id) != nil { return true }
        return false
    }

    /// Live scan: everything since the current cursor. Returns events and advances the cursor.
    public func scan(datesForAllRows: Bool = false) throws -> [(ChangeEvent, Cursor)] {
        let scanStart = nowMac() - 2_000_000_000 // two seconds of slack for writes in flight
        let prev = cursor
        var events: [(ChangeEvent, Cursor)] = []
        var changedChats: [String] = []
        var touched = Set<String>()

        // Old rows whose dates moved since the last scan.
        var dateConds = ["IFNULL(m.date_read, 0) > ?", "IFNULL(m.date_delivered, 0) > ?"]
        var params: [SQLValue] = [.int(prev.macTime), .int(prev.macTime)]
        if hasDateEdited { dateConds.append("IFNULL(m.date_edited, 0) > ?"); params.append(.int(prev.macTime)) }
        if hasDateRetracted { dateConds.append("IFNULL(m.date_retracted, 0) > ?"); params.append(.int(prev.macTime)) }
        params.insert(.int(datesForAllRows ? prev.rowid : prev.rowid - Self.window), at: 0)
        for r in try store.db.query(fingerprintSQL(where: "m.ROWID <= ? AND (\(dateConds.joined(separator: " OR ")))"), params) {
            guard let id = r.int("rowid"), let guid = r.string("guid"), let chat = r.string("chat_guid") else { continue }
            if try isHidden(r, rowid: id) { continue }
            let what = (r.int("de") ?? 0) > prev.macTime ? "edit" : "receipt"
            if touched.insert(guid).inserted {
                events.append((.changed(chat: chat, guid: guid, rowid: id, what: what), prev))
                changedChats.append(chat)
            }
        }

        // Recent rows: compare fingerprints.
        for r in try store.db.query(fingerprintSQL(where: "m.ROWID > ? AND m.ROWID <= ?"), [.int(prev.rowid - Self.window), .int(prev.rowid)]) {
            guard let id = r.int("rowid"), let guid = r.string("guid"), let fp = r.string("fp") else { continue }
            let old = fingerprints[id]
            fingerprints[id] = fp
            guard let old, old != fp, let chat = r.string("chat_guid") else { continue }
            if try isHidden(r, rowid: id) { continue }
            let what = Self.classify(old: old, new: fp)
            if touched.insert(guid).inserted {
                events.append((.changed(chat: chat, guid: guid, rowid: id, what: what), prev))
                changedChats.append(chat)
            }
        }

        // New rows.
        var newMax = prev.rowid
        for r in try store.db.query(fingerprintSQL(where: "m.ROWID > ?") + " ORDER BY m.ROWID", [.int(prev.rowid)]) {
            guard let id = r.int("rowid"), let guid = r.string("guid") else { continue }
            newMax = max(newMax, id)
            if let fp = r.string("fp") { fingerprints[id] = fp }
            var progress = prev
            progress.rowid = id
            let amt = r.int("amt") ?? 0
            if Reactions.isReaction(amt), let amg = r.string("amg") {
                let target = Reactions.parseTarget(amg).guid
                if let t = try store.db.query("""
                    SELECT m.ROWID AS rowid, (SELECT c.guid FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id WHERE j.message_id = m.ROWID LIMIT 1) AS chat_guid
                    FROM message m WHERE m.guid = ?
                    """, [.text(target)]).first, let tchat = t.string("chat_guid"), let trow = t.int("rowid") {
                    events.append((.changed(chat: tchat, guid: target, rowid: trow, what: "reactions"), progress))
                    changedChats.append(tchat)
                }
                continue
            }
            guard let chat = r.string("chat_guid") else { continue }
            guard [0, 1, 2, 3].contains(r.int("it") ?? 0) else { continue }
            // A text-fallback tapback that folds onto a message changes that message instead.
            if amt == 0, let t = r.string("txt"), FallbackReactions.parse(t) != nil, let target = try store.fallbackTarget(rowid: id) {
                events.append((.changed(chat: target.chat, guid: target.guid, rowid: target.rowid, what: "reactions"), progress))
                changedChats.append(target.chat)
                continue
            }
            events.append((.added(chat: chat, rowid: id), progress))
            changedChats.append(chat)
            touched.insert(guid)
        }
        // Drop fingerprints that fell out of the window.
        let floor = newMax - Self.window
        if fingerprints.count > Int(Self.window) * 2 { fingerprints = fingerprints.filter { $0.key > floor } }

        var seen = Set<String>()
        for c in changedChats where seen.insert(c).inserted {
            events.append((.chatChanged(chat: c), prev))
        }
        if let wa = whatsApp {
            for e in try wa.scan() { events.append((e, prev)) }
        }
        cursor = Cursor(dbID: dbID, rowid: newMax, macTime: max(prev.macTime, scanStart), waID: whatsApp?.store.dbID ?? "", waPK: whatsApp?.maxPK ?? -1)
        if !events.isEmpty {
            events[events.count - 1].1 = cursor
        }
        return events
    }

    /// Which part of a fingerprint moved: dates and flags → receipt, edit date → edit,
    /// retraction date or summary → unsend, attachment state → attachment.
    static func classify(old: String, new: String) -> String {
        let a = old.split(separator: ":", omittingEmptySubsequences: false)
        let b = new.split(separator: ":", omittingEmptySubsequences: false)
        guard a.count >= 10, b.count >= 10 else { return "receipt" }
        if a[5] != b[5] { return "edit" }
        if a[6] != b[6] { return "unsend" }
        if a[7] != b[7] || a[8] != b[8] { return "unsend" }
        if a[9...] != b[9...] { return "attachment" }
        return "receipt"
    }

    /// Replay after a reconnect: everything after `from`, then the live cursor takes over.
    public func replay(from: Cursor) throws -> [(ChangeEvent, Cursor)] {
        guard from.dbID == dbID else {
            throw BanterError("cursor_expired", "cursor is for a different database")
        }
        // A cursor from before WhatsApp (or from another WhatsApp store) can't say what the app
        // has of it: resync once from chats.list.
        if let wa = whatsApp, from.waID != wa.store.dbID {
            throw BanterError("cursor_expired", "cursor predates this Mac's WhatsApp store")
        }
        let maxRow = try store.maxRowID()
        guard from.rowid <= maxRow, nowMac() - from.macTime < Self.maxCursorAgeNs else {
            throw BanterError("cursor_expired", "cursor too old to replay")
        }
        // WhatsApp first: rows after the cursor's, and recent older ones re-sent as changed.
        var waEvents: [ChangeEvent] = []
        if let wa = whatsApp {
            waEvents = try wa.replay(fromPK: from.waPK, since: AppleTime.date(fromChatDB: from.macTime) ?? Date())
        }
        // A normal scan from the old cursor, with fingerprints taken as of now (so for old rows
        // only date-based changes count) and every row's dates checked.
        cursor = from
        cursor.waID = whatsApp?.store.dbID ?? ""
        cursor.waPK = whatsApp?.maxPK ?? -1
        try snapshotFingerprints()
        let scanned = try scan(datesForAllRows: true)
        var touched = Set<String>()
        for (e, _) in scanned {
            if case .changed(_, let g, _, _) = e { touched.insert(g) }
        }
        // Then rows from the unsend window just before the cursor, re-sent as changed: an unsend
        // can leave date_retracted at 0, so nothing else would show it.
        var events: [(ChangeEvent, Cursor)] = []
        for r in try store.db.query("""
            SELECT m.ROWID AS rowid, m.guid, (SELECT c.guid FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id WHERE j.message_id = m.ROWID LIMIT 1) AS chat_guid
            FROM message m WHERE m.ROWID <= ? AND m.ROWID > ? AND m.date > ? AND \(Reactions.sqlNotReaction)
            """, [.int(from.rowid), .int(from.rowid - Self.window), .int(from.macTime - Self.unsendWindowNs)]) {
            guard let id = r.int("rowid"), let guid = r.string("guid"), let chat = r.string("chat_guid") else { continue }
            if touched.insert(guid).inserted {
                events.append((.changed(chat: chat, guid: guid, rowid: id, what: "unsend"), from))
            }
        }
        events.append(contentsOf: waEvents.map { ($0, from) })
        events.append(contentsOf: scanned)
        if !events.isEmpty { events[events.count - 1].1 = cursor }
        try snapshotFingerprints()
        return events
    }
}
