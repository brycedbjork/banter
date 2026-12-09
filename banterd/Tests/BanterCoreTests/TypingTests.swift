import XCTest
@testable import BanterCore

/// Typing read from the chat lists: phrases, rows, and rows to chats. Made-up names only; the
/// row labels have the shape probed on workstation ("<name>, <last message>, <time>").
final class TypingTests: XCTestCase {
    let messages = TypingPhrases.messages(["contact.typing.message": "Buddy is typing", "contact.typing.message.with.name": "%@ is typing",
                                           "typing.message.bubble.text.unknown.sender": "Typing…",
                                           "ACCESSIBILITY_GROUP_TYPING_LIST_PLURAL": "%@ are typing"])
    let whatsApp = TypingPhrases.whatsApp

    func testPhrases() {
        XCTAssertEqual(messages.match("Buddy is typing"), "")
        XCTAssertEqual(messages.match("Typing…"), "")
        XCTAssertEqual(messages.match("Typing..."), "")
        XCTAssertEqual(messages.match("Ada is typing"), "Ada")
        XCTAssertEqual(messages.match("Ada and Ben are typing"), "")
        XCTAssertNil(messages.match("is typing"))
        XCTAssertNil(messages.match("Ada is typing a long reply, hold on"))
        XCTAssertNil(messages.match("see you at 5"))

        XCTAssertEqual(whatsApp.match("typing..."), "")
        XCTAssertEqual(whatsApp.match("typing…"), "")
        XCTAssertEqual(whatsApp.match("Dot Sample is typing..."), "Dot Sample")
        XCTAssertEqual(whatsApp.match("~Dot is typing…"), "~Dot")
        XCTAssertEqual(whatsApp.match("Ada and Dot are typing..."), "")
        XCTAssertEqual(whatsApp.match("Ada and 3 others are typing..."), "")
        XCTAssertEqual(whatsApp.match("Ada & 2 others typing..."), "")
        XCTAssertEqual(whatsApp.match("4 people typing..."), "")
        XCTAssertNil(whatsApp.match("Ada & two others typing..."))
        XCTAssertNil(whatsApp.match("typing"))
        XCTAssertNil(whatsApp.match("Ada is typing"))
    }

    func testMessagesRows() {
        XCTAssertEqual(ChatListTyping.typing(label: "Ada Example, Buddy is typing, 4:51 PM", phrases: messages), "")
        XCTAssertEqual(ChatListTyping.typing(label: "Trail crew, Ada is typing, 4:51 PM", phrases: messages), "Ada")
        XCTAssertEqual(ChatListTyping.typing(label: "\u{200E}Ada Example, Typing…", phrases: messages), "")
        XCTAssertNil(ChatListTyping.typing(label: "Ada Example, see you at 5, 4:51 PM", phrases: messages))
        XCTAssertNil(ChatListTyping.typing(label: "Ada Example, sure, Buddy is typing a lot today, 4:51 PM", phrases: messages))
        // The chat's own name is never read as the phrase.
        XCTAssertNil(ChatListTyping.typing(label: "Typing…, lunch?, 4:51 PM", phrases: messages))
    }

    func testWhatsAppRows() {
        XCTAssertEqual(ChatListTyping.typing(label: "Dot Sample, typing..., 16:51", phrases: whatsApp), "")
        // WhatsApp 26.48: the row's label is the name, its value the subtitle and time.
        XCTAssertEqual(ChatListTyping.typing(label: "Dot Sample", texts: ["typing..., 16:51"], phrases: whatsApp), "")
        XCTAssertEqual(ChatListTyping.typing(label: "Lisbon trip", texts: ["Dot is typing..., 16:51, Muted"], phrases: whatsApp), "Dot")
        XCTAssertNil(ChatListTyping.typing(label: "Lisbon trip", texts: ["Dot, see you at the gate, Yesterday, 2"], phrases: whatsApp))
        XCTAssertEqual(ChatListTyping.typing(label: "Lisbon trip", texts: ["Lisbon trip", "Dot is typing…", "16:51"], phrases: whatsApp), "Dot")
        XCTAssertEqual(ChatListTyping.typing(label: "Lisbon trip", texts: ["Lisbon trip, Ada is typing..., 16:51"], phrases: whatsApp), "Ada")
        XCTAssertNil(ChatListTyping.typing(label: "Lisbon trip", texts: ["Lisbon trip", "Ada: on my way", "16:51"], phrases: whatsApp))
    }

    func testRowsMapToOneChat() {
        let c: [ChatListTyping.Candidate] = [
            .init(chat: "ada-imessage", name: "Ada Example", people: ["ada"]),
            .init(chat: "ada-sms", name: "Ada Example", people: ["ada"]),
            .init(chat: "ada-work", name: "Ada Example, Work", people: ["ada", "ben"]),
            .init(chat: "ben", name: "Ben Sample", people: ["ben"]),
            .init(chat: "ben2", name: "Ben Sample", people: ["ben2"]),
            .init(chat: "cleo", name: "Cléo", people: ["cleo"]),
        ]
        // One person's iMessage and SMS chats share a row: the newer.
        XCTAssertEqual(ChatListTyping.chat(forRow: "Ada Example, Buddy is typing, 4:51 PM", candidates: c), "ada-imessage")
        // The longest name wins.
        XCTAssertEqual(ChatListTyping.chat(forRow: "Ada Example, Work, Buddy is typing, 4:51 PM", candidates: c), "ada-work")
        // Two people with one name: refused.
        XCTAssertNil(ChatListTyping.chat(forRow: "Ben Sample, Buddy is typing, 4:51 PM", candidates: c))
        // A name that's only a prefix of a word doesn't count.
        XCTAssertNil(ChatListTyping.chat(forRow: "Cléopatra, Buddy is typing", candidates: c))
        XCTAssertEqual(ChatListTyping.chat(forRow: "Cléo", candidates: c), "cleo")
        XCTAssertNil(ChatListTyping.chat(forRow: "Nobody, Buddy is typing", candidates: c))
    }

    func testTypingNowMergesTranscriptAndRows() {
        let c: [String: [ChatListTyping.Candidate]] = [
            "messages": [.init(chat: "ada", name: "Ada Example", people: ["ada"]), .init(chat: "crew", name: "Trail crew", people: ["ada", "cleo"])],
            "whatsapp": [.init(chat: "whatsapp:dot", name: "Dot Sample", people: ["dot"])],
        ]
        let rows = [TypingRow(app: "messages", label: "Trail crew, Ada is typing, 4:51 PM", who: "Ada"),
                    TypingRow(app: "whatsapp", label: "Dot Sample, typing..., 16:51", who: ""),
                    TypingRow(app: "messages", label: "Someone new, Buddy is typing", who: "")]
        let now = Server.typingNow(open: "ada", openActive: true, rows: rows) { c[$0] ?? [] }
        XCTAssertEqual(now.active, ["ada": "", "crew": "Ada", "whatsapp:dot": ""])
        XCTAssertEqual(now.unmatched, 1)
        XCTAssertEqual(Server.typingNow(open: "ada", openActive: false, rows: []) { c[$0] ?? [] }.active, [:])
    }

    func testCandidatesFromBothStores() throws {
        let f = try Fixture()
        let cast = try f.standardCast()
        try f.chat("any;+;chat900000000000000002", identifier: "chat900000000000000002", group: true, handles: [cast.ada, cast.cleo])
        for g in [cast.adaChat, cast.benChat, cast.group, "any;+;chat900000000000000002"] { try f.message(g, .init(text: "hi")) }
        let names = Dictionary(grouping: try f.store().typingCandidates(), by: { $0.chat }).mapValues { Set($0.map(\.name)) }
        XCTAssertEqual(names[cast.adaChat], ["Ada Example", "+1 (415) 555-0101"])
        XCTAssertEqual(names[cast.group], ["Trail crew"])
        XCTAssertEqual(names["any;+;chat900000000000000002"], ["Ada, Cléo", "Ada & Cléo"])
        XCTAssertEqual(ChatListTyping.chat(forRow: "Ada & Cléo, Buddy is typing, 4:51 PM", candidates: try f.store().typingCandidates()),
                       "any;+;chat900000000000000002")

        let wa = try WAFixture(f)
        let dot = try wa.session("14155550109@s.whatsapp.net", name: "Dot Sample")
        let trip = try wa.session("120363000000000001@g.us", group: true, name: "Lisbon trip")
        let me = try wa.session(WAFixture.ownLID, name: nil)
        for s in [dot, trip, me] { try wa.message(s, .init(text: "hi")) }
        let wnames = Dictionary(grouping: try wa.store(f).typingCandidates(), by: { $0.chat }).mapValues { Set($0.map(\.name)) }
        XCTAssertTrue(wnames["whatsapp:14155550109@s.whatsapp.net"]?.contains("Dot Sample") == true)
        XCTAssertEqual(wnames["whatsapp:120363000000000001@g.us"], ["Lisbon trip"])
        XCTAssertTrue(wnames["whatsapp:" + WAFixture.ownLID]?.contains(where: { $0.hasSuffix("(You)") }) == true)
    }

    final class Lists: ChatListReader {
        var asked: [(Bool, Bool)] = []
        func typingRows(messages: Bool, whatsApp: Bool) -> (rows: [TypingRow], read: Set<String>) {
            asked.append((messages, whatsApp))
            return ([TypingRow(app: "messages", label: "Ada Example, Buddy is typing", who: "")], messages ? ["messages"] : [])
        }
    }

    func testAgentReadsTheListsOnlyWhileItCan() throws {
        let lists = Lists()
        var session = WriteTests.unlocked
        let agent = AgentService(sender: NeverSender(), rich: NotBuiltRichActions(), session: { session }, chatLists: lists)
        // Rich actions not built: Messages' UI isn't read.
        var r = try agent.handle(op: "typing.status", params: .object([]))
        XCTAssertEqual(r["known"]?.bool, false)
        XCTAssertNil(r["rows"])

        let ui = FakeUI()
        let built = AgentService(sender: NeverSender(), rich: UIRichActions(ui: ui), session: { session }, chatLists: lists)
        r = try built.handle(op: "typing.status", params: .object([]))
        XCTAssertEqual(r["rows"]?.array?.count, 1)
        XCTAssertEqual(r["lists"]?.array?.compactMap { $0.string }, ["messages"])
        XCTAssertEqual(lists.asked.last?.0, true)
        XCTAssertEqual(lists.asked.last?.1, false) // WhatsApp's driver isn't built here

        session = SessionState(onConsole: true, screenLocked: true, messagesRunning: true, accessibilityTrusted: true, automation: .granted)
        let before = lists.asked.count
        r = try built.handle(op: "typing.status", params: .object([]))
        XCTAssertNil(r["rows"])
        XCTAssertEqual(lists.asked.count, before, "nothing is read while the screen is locked")
    }

    func testOutgoingTypingLeavesMessagesAloneWhileInUse() throws {
        let chat = ChatTarget(guid: "any;-;+14155550101", identifier: "+14155550101", isGroup: false, service: "iMessage", handles: ["+14155550101"])
        let other = ChatTarget(guid: "any;-;+14155550103", identifier: "+14155550103", isGroup: false, service: "iMessage", handles: ["+14155550103"])
        let ui = FakeUI()
        let a = UIRichActions(ui: ui)
        // Someone is using Messages on the Mac: no chat is switched under them.
        ui.frontmost = true
        try a.setTyping(chat, on: true)
        XCTAssertFalse(ui.log.contains { $0.hasPrefix("open") })
        XCTAssertNil(ui.drafts[chat.guid])
        // In the background it opens the chat as before.
        ui.frontmost = false
        try a.setTyping(chat, on: true)
        XCTAssertEqual(ui.drafts[chat.guid]?.value, " ")
        // In front again, the chat it already shows still works, and stopping always does.
        ui.frontmost = true
        try a.setTyping(chat, on: false)
        XCTAssertEqual(ui.drafts[chat.guid]?.value, "")
        try a.setTyping(chat, on: true)
        XCTAssertEqual(ui.drafts[chat.guid]?.value, " ")
        try a.setTyping(chat, on: false)
        try a.setTyping(other, on: true)
        XCTAssertNil(ui.drafts[other.guid])
    }
}
