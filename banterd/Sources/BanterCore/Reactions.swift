import Foundation

/// Tapback rows (associated_message_type 2000–2007 add, 3000–3007 remove) folded onto their
/// target message. Each person has at most one tapback per part; a new one replaces the old.
/// Stickers (2007) stack.
public enum Reactions {
    public static let kinds = ["love", "like", "dislike", "laugh", "emphasize", "question", "emoji", "sticker"]

    public static func isReaction(_ type: Int64) -> Bool {
        (2000...2007).contains(type) || (3000...3007).contains(type)
    }

    public static let sqlNotReaction = "NOT (IFNULL(m.associated_message_type, 0) BETWEEN 2000 AND 2007 OR IFNULL(m.associated_message_type, 0) BETWEEN 3000 AND 3007)"

    /// "p:1/GUID" → (1, GUID); "bp:GUID" → (0, GUID); a bare GUID → (0, GUID).
    public static func parseTarget(_ s: String) -> (part: Int, guid: String) {
        if s.hasPrefix("p:"), let slash = s.firstIndex(of: "/") {
            let n = Int(s[s.index(s.startIndex, offsetBy: 2)..<slash]) ?? 0
            return (n, String(s[s.index(after: slash)...]))
        }
        if s.hasPrefix("bp:") { return (0, String(s.dropFirst(3))) }
        return (0, s)
    }

    public struct Row {
        public var rowid: Int64
        public var target: String        // associated_message_guid as stored
        public var type: Int64
        public var emoji: String?
        public var fromMe: Bool
        public var handle: String?
        public var date: Int64?
        public init(rowid: Int64, target: String, type: Int64, emoji: String?, fromMe: Bool, handle: String?, date: Int64?) {
            self.rowid = rowid; self.target = target; self.type = type; self.emoji = emoji
            self.fromMe = fromMe; self.handle = handle; self.date = date
        }
    }

    public struct Reaction: Equatable {
        public var kind: String
        public var emoji: String?
        public var part: Int
        public var fromMe: Bool
        public var handle: String?
        public var date: Int64?
    }

    /// Folds rows (any order) into the current reactions per target GUID.
    public static func fold(_ rows: [Row]) -> [String: [Reaction]] {
        var out: [String: [Reaction]] = [:]
        for r in rows.sorted(by: { $0.rowid < $1.rowid }) {
            guard isReaction(r.type) else { continue }
            let (part, guid) = parseTarget(r.target)
            let kind = kinds[Int(r.type % 1000)]
            var list = out[guid] ?? []
            let same: (Reaction) -> Bool = { $0.part == part && $0.fromMe == r.fromMe && (r.fromMe || $0.handle == r.handle) }
            if r.type < 3000 {
                if kind != "sticker" { list.removeAll { same($0) && $0.kind != "sticker" } }
                list.append(Reaction(kind: kind, emoji: kind == "emoji" ? r.emoji : nil, part: part, fromMe: r.fromMe, handle: r.handle, date: r.date))
            } else {
                if let i = list.lastIndex(where: { same($0) && $0.kind == kind && (kind != "emoji" || r.emoji == nil || $0.emoji == r.emoji) }) {
                    list.remove(at: i)
                }
            }
            out[guid] = list
        }
        return out.filter { !$0.value.isEmpty }
    }
}
