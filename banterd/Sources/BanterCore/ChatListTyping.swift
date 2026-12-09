import Foundation

/// The phrases a chat list shows in place of a row's last message while someone is typing there:
/// whole phrases ("typing...") and formats with the typer's name ("%@ is typing...").
public struct TypingPhrases {
    public let whole: [String]
    /// Formats naming one typer ("%@ is typing"): the name is who.
    public let single: [String]
    /// Formats naming several, or counting them ("%@ are typing", "%d people typing...").
    public let several: [String]
    let wholeSet: Set<String>
    let compiled: [(parts: [String], names: [Bool], single: Bool)]
    /// Text every phrase contains (a whole phrase, or a format's last literal piece), in both
    /// spellings of the ellipsis: a label holding none of them can't hold a phrase. Polls run every
    /// 2 s over every row on screen, so this keeps them cheap.
    let needles: [String]

    public init(whole: [String], single: [String], several: [String] = []) {
        self.whole = whole
        self.single = single
        self.several = several
        wholeSet = Set(whole.map(Self.norm))
        compiled = single.map { let p = Self.pieces(Self.norm($0)); return (p.parts, p.names, true) }
            + several.map { let p = Self.pieces(Self.norm($0)); return (p.parts, p.names, false) }
        var n = Set<String>()
        for w in wholeSet where !w.isEmpty { n.insert(w) }
        for c in compiled {
            let tail = c.parts.last?.trimmingCharacters(in: .whitespaces) ?? ""
            n.insert(tail.isEmpty ? (c.parts.max { $0.count < $1.count } ?? "").trimmingCharacters(in: .whitespaces) : tail)
        }
        needles = n.filter { !$0.isEmpty }.flatMap { [$0, $0.replacingOccurrences(of: "...", with: "…")] }
    }

    /// Whether `text` could hold a phrase at all.
    public func mayMatch(_ text: String) -> Bool { needles.contains { text.contains($0) } }

    /// Messages' own, from ChatKit's string tables (MacStrings.load's raw strings), with English
    /// fallbacks. The Accessibility bundle calls an unnamed typer "Buddy".
    public static func messages(_ raw: [String: String] = [:]) -> TypingPhrases {
        var whole = ["Buddy is typing", "Typing…"]
        var single = ["%@ is typing"]
        var several = ["%@ are typing"]
        for k in ["contact.typing.message", "typing.message.bubble.text.unknown.sender"] { if let v = raw[k] { whole.append(v) } }
        for k in ["contact.typing.message.with.name", "ACCESSIBILITY_GROUP_TYPING_LIST_SINGULAR"] { if let v = raw[k] { single.append(v) } }
        if let v = raw["ACCESSIBILITY_GROUP_TYPING_LIST_PLURAL"] { several.append(v) }
        return TypingPhrases(whole: whole, single: single, several: several)
    }

    /// WhatsApp for Mac's (26.48, English): its chat list's subtitle while someone types.
    public static let whatsApp = TypingPhrases(
        whole: ["typing..."],
        single: ["%@ is typing..."],
        several: ["%1$@ and %2$@ are typing...", "%1$@ and %2$d others are typing...",
                  "%1$@ & %2$d other typing...", "%1$@ & %2$d others typing...", "%d people typing..."])

    static func norm(_ s: String) -> String {
        AXName.clean(s).replacingOccurrences(of: "…", with: "...")
    }

    /// A format's literal pieces around its placeholders (%@, %1$@, %d, %2$d).
    static func pieces(_ format: String) -> (parts: [String], names: [Bool]) {
        var parts: [String] = []
        var names: [Bool] = []
        var cur = ""
        var i = format.startIndex
        while i < format.endIndex {
            if format[i] == "%" {
                var j = format.index(after: i)
                while j < format.endIndex, format[j].isNumber || format[j] == "$" { j = format.index(after: j) }
                if j < format.endIndex, format[j] == "@" || format[j] == "d" {
                    parts.append(cur)
                    names.append(format[j] == "@")
                    cur = ""
                    i = format.index(after: j)
                    continue
                }
            }
            cur.append(format[i])
            i = format.index(after: i)
        }
        parts.append(cur)
        return (parts, names)
    }

    /// nil when `text` isn't a typing phrase; "" when it is one without a single typer's name
    /// ("typing...", "Lena and Max are typing..."); else that one typer's name ("Lena").
    public func match(_ text: String) -> String? {
        let t = Self.norm(text)
        guard !t.isEmpty else { return nil }
        if wholeSet.contains(t) { return "" }
        for (parts, names, isSingle) in compiled {
            guard names.count >= 1 else { continue }
            // The pieces in order, each placeholder at least one character.
            var rest = Substring(t)
            guard rest.hasPrefix(parts[0]) else { continue }
            rest = rest.dropFirst(parts[0].count)
            var values: [String] = []
            var ok = true
            for k in 1..<parts.count {
                let p = parts[k]
                if k == parts.count - 1 {
                    guard rest.hasSuffix(p), rest.count > p.count else { ok = false; break }
                    values.append(String(rest.dropLast(p.count)))
                    rest = ""
                } else {
                    guard let r = rest.dropFirst().range(of: p) else { ok = false; break }
                    values.append(String(rest[rest.startIndex..<r.lowerBound]))
                    rest = rest[r.upperBound...]
                }
            }
            guard ok, values.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { continue }
            if zip(names, values).contains(where: { !$0.0 && Int($0.1) == nil }) { continue }
            return isSingle && names.count == 1 && names[0] ? values[0].trimmingCharacters(in: .whitespaces) : ""
        }
        return nil
    }
}

/// Reading typing from a chat list's rows. A row's label is the chat's name, then its last
/// message (or, while someone types, a typing phrase), then the time, joined by ", ":
/// "Maya Okafor, Buddy is typing, 4:51 PM" in Messages. Nothing here is logged.
public enum ChatListTyping {
    /// Who is typing in the row: nil if nobody, "" if someone unnamed, else their name. `texts`
    /// are other texts the row holds (its subtitle, where it isn't part of the label). The name
    /// (the label's first part) is never taken for the phrase.
    public static func typing(label: String, texts: [String] = [], phrases: TypingPhrases) -> String? {
        guard phrases.mayMatch(label) || texts.contains(where: phrases.mayMatch) else { return nil }
        let parts = AXName.clean(label).components(separatedBy: ", ")
        for p in parts.dropFirst() { if let who = phrases.match(p) { return who } }
        for t in texts {
            if let who = phrases.match(t) { return who }
            for p in AXName.clean(t).components(separatedBy: ", ") where p != t { if let who = phrases.match(p) { return who } }
        }
        return nil
    }

    public struct Candidate {
        public var chat: String
        public var name: String
        /// Who's in it, for telling one person's merged chats (iMessage and SMS) from two people
        /// who share a name.
        public var people: [String]
        public init(chat: String, name: String, people: [String]) {
            self.chat = chat
            self.name = name
            self.people = people
        }
    }

    /// The chat a row stands for: the candidate whose name the label starts with, the longest
    /// such name winning. Two chats with that name are refused (nil) unless they're the same
    /// people, as when Messages shows one person's iMessage and SMS chats as one row; then the
    /// first (candidates come newest first).
    public static func chat(forRow label: String, candidates: [Candidate]) -> String? {
        let l = AXName.clean(label)
        var best: [Candidate] = []
        var bestLength = 0
        for c in candidates {
            let n = AXName.clean(c.name)
            guard !n.isEmpty, l == n || l.hasPrefix(n + ", ") else { continue }
            if n.count > bestLength { best = [c]; bestLength = n.count } else if n.count == bestLength { best.append(c) }
        }
        guard let first = best.first else { return nil }
        let people = Set(first.people)
        guard best.allSatisfy({ $0.chat == first.chat || (!people.isEmpty && Set($0.people) == people) }) else { return nil }
        return first.chat
    }
}

/// A chat-list row that shows someone typing, as `banterd agent` read it: which app's list, the
/// row's label (serve maps it to a chat by name), and who ("" when the row doesn't say).
public struct TypingRow: Equatable {
    public var app: String
    public var label: String
    public var who: String
    public init(app: String, label: String, who: String) {
        self.app = app
        self.label = label
        self.who = who
    }

    public var json: JSON { .object([("app", .string(app)), ("label", .string(label)), ("who", .string(who))]) }

    public init?(json: JSON) {
        guard let a = json["app"]?.string, let l = json["label"]?.string else { return nil }
        self.init(app: a, label: l, who: json["who"]?.string ?? "")
    }
}

/// Reads the rows on screen in Messages' conversation list and WhatsApp's chat list, without
/// changing anything: no window is touched, nothing scrolled or activated.
public protocol ChatListReader: AnyObject {
    /// The rows showing typing, and which apps' lists could be read at all ("messages",
    /// "whatsapp"): a list that couldn't be read says nothing about its chats.
    func typingRows(messages: Bool, whatsApp: Bool) -> (rows: [TypingRow], read: Set<String>)
}
