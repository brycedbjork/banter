import Foundation

/// Tapbacks that reach chat.db as ordinary text. When an iPhone reacts in a chat that isn't all
/// iMessage (an SMS or MMS group with an Android phone in it, say), the reaction travels as a
/// sentence, “Loved “see you at 6””, and the receiving Mac stores it as a plain message:
/// associated_message_type 0, no associated_message_guid, nothing in message_summary_info or the
/// attributedBody that says what it is. Messages recognises the sentence when it shows the chat,
/// and so does banterd: parse the sentence, find the message it names, and fold it in as a
/// reaction. The sentences are the ones Messages itself writes for these recipients
/// (IMSharedUtilities' "Loved “%@”", "Laughed at an image", "Removed a heart from “%@”"…).
public enum FallbackReactions {
    public enum Target: Equatable {
        /// The quoted text. `truncated` when Messages cut it short with an ellipsis.
        case quote(String, truncated: Bool)
        case image, video, audio, attachment, link
    }

    public struct Parsed: Equatable {
        public var kind: String          // a Reactions kind
        public var emoji: String?
        public var remove: Bool
        public var target: Target
    }

    static let verbs: [(String, String)] = [
        ("Loved ", "love"), ("Liked ", "like"), ("Disliked ", "dislike"), ("Laughed at ", "laugh"),
        ("Emphasized ", "emphasize"), ("Emphasised ", "emphasize"), ("Questioned ", "question"),
    ]

    /// What "Removed a … from" names, as Messages words it.
    static let removedNouns: [String: String] = [
        "heart": "love", "like": "like", "dislike": "dislike", "laugh": "laugh",
        "exclamation": "emphasize", "exclamation mark": "emphasize", "exclamation point": "emphasize",
        "question mark": "question",
    ]

    static let objects: [String: Target] = [
        "an image": .image, "a photo": .image, "a movie": .video, "a video": .video,
        "an audio message": .audio, "an attachment": .attachment, "a link": .link,
    ]

    /// A cheap filter for SQL: rows whose text could be one of these sentences.
    public static let sqlCandidate = """
        (m.text LIKE 'Loved %' OR m.text LIKE 'Liked %' OR m.text LIKE 'Disliked %' OR m.text LIKE 'Laughed at %' \
        OR m.text LIKE 'Emphasi_ed %' OR m.text LIKE 'Questioned %' OR m.text LIKE 'Reacted % to %' OR m.text LIKE 'Removed a% from %')
        """

    public static func parse(_ raw: String) -> Parsed? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var kind: String?
        var emoji: String?
        var remove = false
        var rest = Substring(text)
        for (prefix, k) in verbs where text.hasPrefix(prefix) {
            kind = k; rest = text.dropFirst(prefix.count); break
        }
        if kind == nil, text.hasPrefix("Reacted "), let to = text.range(of: " to ") {
            let e = String(text[text.index(text.startIndex, offsetBy: 8)..<to.lowerBound])
            guard isEmoji(e) else { return nil }
            kind = "emoji"; emoji = e; rest = text[to.upperBound...]
        }
        if kind == nil, text.hasPrefix("Removed "), let from = text.range(of: " from ") {
            var noun = String(text[text.index(text.startIndex, offsetBy: 8)..<from.lowerBound])
            if noun.hasPrefix("a ") { noun.removeFirst(2) } else if noun.hasPrefix("an ") { noun.removeFirst(3) } else { return nil }
            if let k = removedNouns[noun] { kind = k } else if isEmoji(noun) { kind = "emoji"; emoji = noun } else { return nil }
            remove = true; rest = text[from.upperBound...]
        }
        guard let kind else { return nil }
        let r = String(rest)
        if let t = objects[r] { return Parsed(kind: kind, emoji: emoji, remove: remove, target: t) }
        guard let first = r.first, first == "“" || first == "\"", let last = r.last, last == "”" || last == "\"", r.count >= 3 else { return nil }
        var inner = String(r.dropFirst().dropLast())
        var truncated = false
        for e in ["…", "..."] where inner.hasSuffix(e) {
            truncated = true; inner = String(inner.dropLast(e.count))
        }
        let q = normalize(inner)
        guard !q.isEmpty else { return nil }
        return Parsed(kind: kind, emoji: emoji, remove: remove, target: .quote(q, truncated: truncated))
    }

    static func isEmoji(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 2 else { return false }
        return s.unicodeScalars.contains { $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 0xFF) }
    }

    /// Whitespace runs collapsed to one space, trimmed, object replacement characters dropped.
    public static func normalize(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{FFFC}", with: "")
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    public enum Strength: Int, Comparable {
        case prefix = 1, exact = 2
        public static func < (a: Strength, b: Strength) -> Bool { a.rawValue < b.rawValue }
    }

    /// How well a message's text matches the quote: exact (after whitespace normalisation), or
    /// the start of it when Messages truncated the quote. Messages' own interpreter
    /// (IMDPlainTextTapbackInterpreter) resolves the ones it converts the same way.
    public static func match(quote: String, truncated: Bool, text: String) -> Strength? {
        let t = normalize(text)
        guard !t.isEmpty else { return nil }
        if t == quote { return .exact }
        if truncated, t.hasPrefix(quote) { return .prefix }
        return nil
    }
}
