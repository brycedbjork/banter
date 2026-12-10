import Foundation

/// What `banterd mcp` asks both stores for: text, a chat, a time window and who sent it. Every
/// part given must match; none given matches every message.
public struct MessageQuery {
    public var text: String?
    public var chat: String?
    public var after: Date?
    public var before: Date?
    /// true: only mine; false: only others'.
    public var fromMe: Bool?
    /// Phone numbers and emails (any spelling) a message must be from; empty: anyone.
    public var senders: [String]

    public init(text: String? = nil, chat: String? = nil, after: Date? = nil, before: Date? = nil, fromMe: Bool? = nil, senders: [String] = []) {
        self.text = text
        self.chat = chat
        self.after = after
        self.before = before
        self.fromMe = fromMe
        self.senders = senders
    }
}
