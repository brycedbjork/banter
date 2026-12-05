import Foundation

/// Phone numbers and email addresses as Messages takes them: what `chat.create` and `chats.find`
/// accept, and how a chat's participants are compared with a list of them.
public enum Handles {
    static func digits(_ s: String) -> String { ContactBook.digits(s) }

    /// The handle as chat.db stores it: an email lowercased, a phone number as + and its digits
    /// (ten digits are a North American number, so +1), a short code as its digits. nil for
    /// anything that is neither, such as a name.
    public static func normalize(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for scheme in ["tel:", "mailto:", "sms:", "imessage:"] where s.lowercased().hasPrefix(scheme) {
            s = String(s.dropFirst(scheme.count))
        }
        guard !s.isEmpty else { return nil }
        if s.contains("@") {
            let halves = s.split(separator: "@", omittingEmptySubsequences: false)
            guard halves.count == 2, !halves[0].isEmpty, halves[1].contains("."), !halves[1].hasPrefix("."),
                  !halves[1].hasSuffix("."), !s.contains(where: { $0.isWhitespace || $0 == "," || $0 == ";" }) else { return nil }
            return s.lowercased()
        }
        let allowed = CharacterSet(charactersIn: "+0123456789 ()-.\u{00A0}")
        guard s.unicodeScalars.allSatisfy(allowed.contains), !s.dropFirst().contains("+") else { return nil }
        let d = digits(s)
        if s.hasPrefix("+") { return d.count >= 7 && d.count <= 15 ? "+" + d : nil }
        switch d.count {
        case 3...6: return d                       // a short code
        case 10: return "+1" + d
        case 11 where d.hasPrefix("1"): return "+" + d
        case 11...15: return "+" + d
        default: return nil
        }
    }

    /// What two spellings of one handle share: an email lowercased, a phone number's last ten digits.
    public static func key(_ handle: String) -> String {
        if handle.contains("@") { return handle.trimmingCharacters(in: .whitespaces).lowercased() }
        let d = digits(handle)
        return d.count > 10 ? String(d.suffix(10)) : d
    }

    /// Normalizes a list, keeping its order and dropping repeats. Throws bad_request naming the
    /// position of the first entry that isn't a phone number or email (never its text).
    public static func parse(_ list: [String]) throws -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for (i, raw) in list.enumerated() {
            guard let h = normalize(raw) else {
                throw BanterError("bad_request", "recipient \(i + 1) isn't a phone number or email", extra: [("index", .int(Int64(i)))])
            }
            if seen.insert(key(h)).inserted { out.append(h) }
        }
        guard !out.isEmpty else { throw BanterError.bad("to needs at least one phone number or email") }
        guard out.count <= 32 else { throw BanterError.bad("at most 32 recipients") }
        return out
    }
}

extension MessageStore {
    /// The chat Messages would reuse for these handles: for one, its 1:1 chat; for several, a
    /// group with exactly them. The one with the newest message when there are several (an
    /// iMessage and an SMS chat with the same number, say). nil when there is none.
    public func findChat(handles: [String]) throws -> String? {
        let want = Set(handles.map(Handles.key))
        guard !want.isEmpty else { return nil }
        let style: Int64 = handles.count == 1 ? 45 : 43
        let rows = try db.query("""
            SELECT c.ROWID AS rowid, c.guid, (SELECT MAX(message_date) FROM chat_message_join WHERE chat_id = c.ROWID) AS d,
                   group_concat(h.id, char(31)) AS ids, count(*) AS n
            FROM chat c JOIN chat_handle_join chj ON chj.chat_id = c.ROWID JOIN handle h ON h.ROWID = chj.handle_id
            WHERE c.style = ? GROUP BY c.ROWID HAVING n = ? ORDER BY d IS NULL, d DESC
            """, [.int(style), .int(Int64(want.count))])
        for r in rows {
            let ids = (r.string("ids") ?? "").split(separator: "\u{1F}").map { Handles.key(String($0)) }
            if Set(ids) == want, let g = r.string("guid") { return g }
        }
        return nil
    }
}
