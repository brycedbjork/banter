import Foundation

/// Which text-fallback tapbacks (FallbackReactions) in chat.db fold onto which messages.
///
/// A fallback row names its target only by the target's text, or by the kind of attachment
/// ("an image"). Its target is the newest earlier message in the same chat (by message date: an
/// MMS can land after a reaction to it, with a higher ROWID, but never with a later date) whose
/// text matches the quote (exact, then the prefix of a truncated quote), or that carries that kind
/// of attachment. A row with no such target stays a message.
///
/// Per chat, the store keeps the fallback rows it has seen (scanned forward by ROWID, so a new
/// message costs one small query) and each row's target once found. A row without a target is
/// tried again once its chat has newer rows.
final class FallbackIndex {
    struct Candidate {
        var rowid: Int64
        var date: Int64
        var fromMe: Bool
        var handle: String?
        var parsed: FallbackReactions.Parsed
    }

    struct Match: Equatable {
        var guid: String
        var part: Int
    }

    struct Chat {
        var scannedTo: Int64 = 0
        var candidates: [Int64: Candidate] = [:]
        var byDate: [Candidate] = []
    }

    var chats: [Int64: Chat] = [:]
    var matched: [Int64: Match] = [:]
    var unmatchedAt: [Int64: Int64] = [:]   // rowid → its chat's newest ROWID when last tried

    /// How far back, in the chat's messages, a target may be.
    static let window = 120
}

extension MessageStore {
    func chatRowID(guid: String) throws -> Int64? {
        try db.scalarInt("SELECT ROWID FROM chat WHERE guid = ?", [.text(guid)])
    }

    func chatMaxRowID(_ chat: Int64) throws -> Int64 {
        try db.scalarInt("SELECT IFNULL(MAX(message_id), 0) FROM chat_message_join WHERE chat_id = ?", [.int(chat)]) ?? 0
    }

    /// The chat's fallback rows, brought up to date with any newer rows.
    func fallbackChat(_ chat: Int64) throws -> (FallbackIndex.Chat, Int64) {
        let top = try chatMaxRowID(chat)
        var c = fallbacks.chats[chat] ?? FallbackIndex.Chat()
        if top > c.scannedTo {
            let rows = try db.query("""
                SELECT m.ROWID AS rowid, m.text, j.message_date AS d, m.is_from_me, h.id AS handle
                FROM chat_message_join j JOIN message m ON m.ROWID = j.message_id LEFT JOIN handle h ON h.ROWID = m.handle_id
                WHERE j.chat_id = ? AND m.ROWID > ? AND m.ROWID <= ? AND IFNULL(m.associated_message_type, 0) = 0
                  AND IFNULL(\(mcol("item_type")), 0) = 0 AND \(FallbackReactions.sqlCandidate)
                """, [.int(chat), .int(c.scannedTo), .int(top)])
            var added = false
            for r in rows {
                guard let id = r.int("rowid"), let t = r.string("text"), let p = FallbackReactions.parse(t) else { continue }
                c.candidates[id] = FallbackIndex.Candidate(rowid: id, date: r.int("d") ?? 0, fromMe: r.bool("is_from_me"), handle: r.string("handle"), parsed: p)
                added = true
            }
            if added { c.byDate = c.candidates.values.sorted { ($0.date, $0.rowid) < ($1.date, $1.rowid) } }
            c.scannedTo = top
            fallbacks.chats[chat] = c
        }
        return (c, top)
    }

    /// The message a fallback row reacts to, or nil when nothing matches (yet).
    func fallbackTarget(_ cand: FallbackIndex.Candidate, chat: Int64, top: Int64) throws -> FallbackIndex.Match? {
        if let m = fallbacks.matched[cand.rowid] { return m }
        if let at = fallbacks.unmatchedAt[cand.rowid], at >= top { return nil }
        let found = try searchTarget(cand, chat: chat)
        if let found { fallbacks.matched[cand.rowid] = found; fallbacks.unmatchedAt[cand.rowid] = nil } else { fallbacks.unmatchedAt[cand.rowid] = top }
        return found
    }

    func searchTarget(_ cand: FallbackIndex.Candidate, chat: Int64) throws -> FallbackIndex.Match? {
        let rows = try db.query("""
            SELECT m.ROWID AS rowid, m.guid, m.text, \(mcol("attributedBody")) AS attributedBody,
                   \(mcol("message_summary_info")) AS message_summary_info, \(mcol("balloon_bundle_id")) AS balloon_bundle_id,
                   IFNULL(\(mcol("is_audio_message")), 0) AS is_audio_message, IFNULL(\(mcol("cache_has_attachments")), 0) AS has_att
            FROM chat_message_join fj JOIN message m ON m.ROWID = fj.message_id
            WHERE fj.chat_id = ? AND m.ROWID != ? AND (fj.message_date < ? OR (fj.message_date = ? AND m.ROWID < ?))
              AND \(visibleFilter) AND IFNULL(\(mcol("item_type")), 0) = 0
            ORDER BY fj.message_date DESC, m.ROWID DESC LIMIT \(FallbackIndex.window)
            """, [.int(chat), .int(cand.rowid), .int(cand.date), .int(cand.date), .int(cand.rowid)])
        var best: (FallbackReactions.Strength, FallbackIndex.Match)?
        let wantsFile: Bool
        switch cand.parsed.target { case .quote, .link: wantsFile = false; default: wantsFile = true }
        for batch in rows.chunked(40) {
            // Attachments only for the rows that might need them.
            let attIDs = batch.filter { $0.bool("has_att") || $0.string("balloon_bundle_id") != nil }.compactMap { $0.int("rowid") }
            let atts = attIDs.isEmpty ? [:] : try attachments(forMessages: attIDs)
            for r in batch {
                guard let guid = r.string("guid") else { continue }
                let column = r.string("text")
                // Another fallback sentence (or a real tapback's text) is never a target.
                if let t = column, FallbackReactions.parse(t) != nil { continue }
                if wantsFile && !r.bool("has_att") { continue }
                // Most rows carry their whole text in the text column: skip decoding those that
                // can't match (a single run of text that isn't the quote).
                if case .quote(let q, let truncated) = cand.parsed.target, let t = column, !t.isEmpty, !t.contains("\u{FFFC}"),
                   !r.bool("has_att"), FallbackReactions.match(quote: q, truncated: truncated, text: t) == nil { continue }
                var a = atts[r.int("rowid") ?? 0] ?? []
                let isLink = r.string("balloon_bundle_id") == LinkPreview.balloonBundleID
                if isLink { a.removeAll { Self.isPluginPayload($0) } }
                let summary = SummaryInfo.decode(r.data("message_summary_info"))
                let slots = partSlots(row: r, attachments: a, retracted: Set(summary.retractedParts))
                switch cand.parsed.target {
                case .quote(let q, let truncated):
                    // The whole text first, then each text part on its own.
                    var hits: [(FallbackReactions.Strength, Int)] = []
                    let whole = slots.compactMap { $0.text }.joined(separator: "\n")
                    if let m = FallbackReactions.match(quote: q, truncated: truncated, text: whole) { hits.append((m, slots.first { $0.text != nil }?.index ?? 0)) }
                    for s in slots { if let t = s.text, let m = FallbackReactions.match(quote: q, truncated: truncated, text: t) { hits.append((m, s.index)) } }
                    guard let hit = hits.max(by: { $0.0 < $1.0 }) else { continue }
                    let match = FallbackIndex.Match(guid: guid, part: hit.1)
                    if hit.0 == .exact { return match }
                    if best == nil || hit.0 > best!.0 { best = (hit.0, match) }
                case .link:
                    if isLink || slots.contains(where: { !$0.links.isEmpty || ($0.text ?? "").contains("http") }) {
                        return FallbackIndex.Match(guid: guid, part: 0)
                    }
                default:
                    let voice = r.bool("is_audio_message")
                    if let s = slots.last(where: { s in s.attachment.map { Self.attachmentIs(cand.parsed.target, $0, voice: voice) } ?? false }) {
                        return FallbackIndex.Match(guid: guid, part: s.index)
                    }
                }
            }
        }
        return best?.1
    }

    static func attachmentIs(_ t: FallbackReactions.Target, _ a: AttachmentRow, voice: Bool) -> Bool {
        if isPluginPayload(a) { return false }
        switch t {
        case .image: return Media.isImage(a.mime) && !a.isSticker
        case .video: return a.mime.hasPrefix("video/")
        case .audio: return voice || a.mime.hasPrefix("audio/") || a.uti == "com.apple.coreaudio-format"
        case .attachment: return true
        default: return false
        }
    }

    /// Of these rows in one chat, the fallback rows that fold onto a target.
    func foldedFallbacks(chat: Int64, rowids: [Int64]) throws -> Set<Int64> {
        let (c, top) = try fallbackChat(chat)
        var out = Set<Int64>()
        for id in rowids { if let cand = c.candidates[id], try fallbackTarget(cand, chat: chat, top: top) != nil { out.insert(id) } }
        return out
    }

    /// Reaction rows, as Reactions.fold takes them, from the chat's fallback rows that react to
    /// any of `targets`. Only rows dated at or after `since` (the oldest target) can.
    func fallbackReactionRows(chat: Int64, targets: Set<String>, since: Int64) throws -> [Reactions.Row] {
        let (c, top) = try fallbackChat(chat)
        guard !c.byDate.isEmpty else { return [] }
        var out: [Reactions.Row] = []
        var lo = 0, hi = c.byDate.count
        while lo < hi { let mid = (lo + hi) / 2; if c.byDate[mid].date < since { lo = mid + 1 } else { hi = mid } }
        for cand in c.byDate[lo...] {
            guard let m = try fallbackTarget(cand, chat: chat, top: top), targets.contains(m.guid),
                  let k = Reactions.kinds.firstIndex(of: cand.parsed.kind) else { continue }
            out.append(Reactions.Row(rowid: cand.rowid, target: "p:\(m.part)/\(m.guid)", type: Int64((cand.parsed.remove ? 3000 : 2000) + k),
                                     emoji: cand.parsed.emoji, fromMe: cand.fromMe, handle: cand.handle, date: cand.date))
        }
        return out
    }

    /// For a fallback row: the message it folds onto, as (chat guid, guid, rowid), or nil.
    public func fallbackTarget(rowid: Int64) throws -> (chat: String, guid: String, rowid: Int64)? {
        guard let r = try db.query("""
            SELECT m.text, j.chat_id, c.guid AS chat_guid FROM message m JOIN chat_message_join j ON j.message_id = m.ROWID JOIN chat c ON c.ROWID = j.chat_id
            WHERE m.ROWID = ? AND IFNULL(m.associated_message_type, 0) = 0 LIMIT 1
            """, [.int(rowid)]).first, let t = r.string("text"), FallbackReactions.parse(t) != nil,
              let chat = r.int("chat_id"), let chatGUID = r.string("chat_guid") else { return nil }
        let (c, top) = try fallbackChat(chat)
        guard let cand = c.candidates[rowid], let m = try fallbackTarget(cand, chat: chat, top: top),
              let trow = try self.rowid(guid: m.guid) else { return nil }
        return (chatGUID, m.guid, trow)
    }

    /// Drops the fallback rows that fold from a list of rows, any chats, keeping order.
    func withoutFolded(_ rows: [(rowid: Int64, chat: Int64?, text: String?)]) throws -> [Int64] {
        var byChat: [Int64: [Int64]] = [:]
        for r in rows { if let c = r.chat, let t = r.text, FallbackReactions.parse(t) != nil { byChat[c, default: []].append(r.rowid) } }
        var folded = Set<Int64>()
        for (c, ids) in byChat { folded.formUnion(try foldedFallbacks(chat: c, rowids: ids)) }
        return rows.map { $0.rowid }.filter { !folded.contains($0) }
    }
}
