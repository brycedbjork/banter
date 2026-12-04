import XCTest
@testable import BanterCore

final class TypedStreamTests: XCTestCase {
    func testPlainMessageMatchesMessagesByteLayout() {
        // The opening bytes every attributedBody on a Mac starts with: header, the "@" type,
        // NSAttributedString and NSObject classes, then the NSString with its "+" bytes.
        let expected = "040b73747265616d747970656481e803840140848484124e5341747472696275746564537472696e67008484084e534f626a656374008592848484084e53537472696e67019484012b"
        let data = AttributedBodyBuilder.plain("hi")
        XCTAssertTrue(data.hexString.hasPrefix(expected), data.hexString)
        XCTAssertEqual(AttributedBody.decode(data)?.plainText, "hi")
    }

    func testNumbersCarryLabelledCStrings() throws {
        // Laid out as Messages writes it: each NSNumber archives its objCType as a C string
        // (84, then the shared string "q"), and that C string takes a label, so later
        // back-references count past it. Three runs: part 0, then part 1 as a new NSNumber,
        // then part 1 again by reference to that number.
        let hex = "040b73747265616d747970656481e803840140848484124e5341747472696275746564537472696e67008484084e534f626a656374008592848484084e53537472696e67019484012b1762616e74657220747970656473747265616d207465737486840269490107928484840c4e5344696374696f6e617279009484016901928496961d5f5f6b494d4d657373616765506172744174747269627574654e616d658692848484084e534e756d626572008484074e5356616c7565009484012a848401719d0086869702049284989901929992849b9c849d9d01868697030c92849899019299929f8686"
        let body = try XCTUnwrap(AttributedBody.decode(Data(hexString: hex)))
        XCTAssertEqual(body.plainText, "banter typedstream test")
        XCTAssertEqual(body.runs.map { $0.attributes[AttributedBody.partKey] }, [.number(0), .number(1), .number(1)])
        XCTAssertEqual(body.parts.map { $0.index }, [0, 1])
        XCTAssertEqual(body.parts.map { $0.text }, ["banter ", "typedstream test"])
        // The builder writes the same layout.
        let built = AttributedBodyBuilder.archive([("hi", [.part(0)])])
        XCTAssertTrue(built.hexString.contains("4e5356616c7565009484012a84840171"), built.hexString)
        XCTAssertEqual(AttributedBody.decode(built)?.plainText, "hi")
    }

    func testRoundTripPartsMentionsLinks() throws {
        let data = AttributedBodyBuilder.archive([
            ("Look ", [.part(0)]),
            ("Ada", [.part(0), .mention("+14155550101")]),
            (" at ", [.part(0)]),
            ("example.com", [.part(0), .link("https://example.com")]),
            ("\u{FFFC}", [.part(1), .file("ATT-1")]),
            ("and 🦊 café", [.part(2)]),
        ])
        let body = try XCTUnwrap(AttributedBody.decode(data))
        XCTAssertEqual(body.plainText, "Look Ada at example.comand 🦊 café")
        let parts = body.parts
        XCTAssertEqual(parts.map { $0.index }, [0, 1, 2])
        XCTAssertEqual(parts[0].text, "Look Ada at example.com")
        XCTAssertEqual(parts[0].mentions.first?.handle, "+14155550101")
        XCTAssertEqual(parts[0].mentions.first?.offset, 5)
        XCTAssertEqual(parts[0].mentions.first?.length, 3)
        XCTAssertEqual(parts[0].links.first?.url, "https://example.com")
        XCTAssertEqual(parts[0].links.first?.offset, 12)
        XCTAssertEqual(parts[1].attachmentGUID, "ATT-1")
        XCTAssertEqual(parts[1].text, "")
        XCTAssertEqual(parts[2].text, "and 🦊 café")
    }

    func testSharedDictionariesAreReferences() throws {
        // Two runs with the same attributes: the second dictionary is a back-reference.
        let data = AttributedBodyBuilder.archive([("one ", [.part(0)]), ("\u{FFFC}", [.part(1), .file("G")]), ("two", [.part(0)])])
        let body = try XCTUnwrap(AttributedBody.decode(data))
        XCTAssertEqual(body.runs.count, 3)
        XCTAssertEqual(body.runs[2].attributes[AttributedBody.partKey], .number(0))
        XCTAssertEqual(body.parts.first?.text, "one two")
    }

    func testLongTextUsesWideLengths() throws {
        let long = String(repeating: "abcdefghij", count: 400) // 4000 bytes: int16 length
        XCTAssertEqual(AttributedBody.decode(AttributedBodyBuilder.plain(long))?.plainText, long)
        let huge = String(repeating: "x", count: 70_000) // int32 length
        XCTAssertEqual(AttributedBody.decode(AttributedBodyBuilder.plain(huge))?.plainText, huge)
    }

    func testGarbageIsRejected() {
        XCTAssertNil(AttributedBody.decode(Data([0x04, 0x0B, 0x01])))
        XCTAssertNil(AttributedBody.decode(Data("not a stream".utf8)))
        XCTAssertNil(AttributedBody.decode(Data()))
        var truncated = AttributedBodyBuilder.plain("hello there")
        truncated.removeLast(8)
        XCTAssertNil(AttributedBody.decode(truncated))
    }

    func testIntegerEncodings() throws {
        let enc = TypedStreamEncoder()
        enc.writeGroup("i", [.int(-110)])
        enc.writeGroup("i", [.int(127)])
        enc.writeGroup("i", [.int(-111)])
        enc.writeGroup("i", [.int(40_000)])
        enc.writeGroup("d", [.double(2.5)])
        let groups = try TypedStreamDecoder.decode(enc.data)
        XCTAssertEqual(groups.map { $0.first?.intValue }, [-110, 127, -111, 40_000, 2])
        if case .double(let d)? = groups.last?.first { XCTAssertEqual(d, 2.5) } else { XCTFail() }
    }
}

final class SummaryInfoTests: XCTestCase {
    func testEditsAndRetractions() {
        let base = 800_000_000.0
        let data = SummaryInfo.encode(edits: [0: [("first", base), ("second", base + 30), ("third", base + 60)]], retracted: [1])
        let s = SummaryInfo.decode(data)
        XCTAssertEqual(s.edits.map { $0.text }, ["first", "second"])
        XCTAssertEqual(s.edits.first?.part, 0)
        XCTAssertEqual(s.edits.first?.at, AppleTime.date(fromReferenceSeconds: base))
        XCTAssertEqual(s.retractedParts, [1])
        XCTAssertEqual(SummaryInfo.decode(nil), .empty)
        XCTAssertEqual(SummaryInfo.decode(Data("junk".utf8)), .empty)
    }
}

final class ReactionTests: XCTestCase {
    func row(_ id: Int64, _ type: Int64, _ target: String = "p:0/T", me: Bool = false, h: String? = "+14155550101", emoji: String? = nil) -> Reactions.Row {
        Reactions.Row(rowid: id, target: target, type: type, emoji: emoji, fromMe: me, handle: me ? nil : h, date: id)
    }

    func testParseTarget() {
        XCTAssertEqual(Reactions.parseTarget("p:2/ABC").part, 2)
        XCTAssertEqual(Reactions.parseTarget("p:2/ABC").guid, "ABC")
        XCTAssertEqual(Reactions.parseTarget("bp:ABC").guid, "ABC")
        XCTAssertEqual(Reactions.parseTarget("ABC").guid, "ABC")
    }

    func testFoldReplacesRemovesAndStacksStickers() {
        let folded = Reactions.fold([
            row(1, 2000),                          // Ada loves
            row(2, 2003),                          // Ada switches to laugh
            row(3, 2001, me: true),                // I like
            row(4, 2006, h: "ben@example.com", emoji: "🦊"),
            row(5, 3001, me: true),                // I remove my like
            row(6, 2007), row(7, 2007),            // two stickers stack
            row(8, 2000, "p:1/T"),                 // Ada loves part 1 too
            row(9, 3006, h: "ben@example.com", emoji: "🦊"),
        ])
        let r = folded["T"] ?? []
        XCTAssertEqual(r.filter { $0.part == 0 && $0.kind != "sticker" }.map { $0.kind }, ["laugh"])
        XCTAssertEqual(r.filter { $0.kind == "sticker" }.count, 2)
        XCTAssertEqual(r.filter { $0.part == 1 }.map { $0.kind }, ["love"])
        XCTAssertFalse(r.contains { $0.fromMe })
        XCTAssertFalse(r.contains { $0.kind == "emoji" })
    }

    func testOrderIndependent() {
        let a = Reactions.fold([row(2, 3000), row(1, 2000)])
        XCTAssertNil(a["T"])
    }
}

final class JSONTests: XCTestCase {
    func testRoundTripAndEscapes() throws {
        let j = JSON.object([("a", .string("line\nbreak \"q\" \u{2028} 🦊")), ("b", .array([.int(1), .double(1.5), .bool(true), .null]))])
        let s = j.serialized()
        XCTAssertFalse(s.contains("\n"))
        XCTAssertEqual(try JSON.parse(s), j)
        XCTAssertEqual(try JSON.parse("{\"x\":\"\\ud83e\\udd8a\"}")["x"]?.string, "🦊")
        XCTAssertThrowsError(try JSON.parse("{\"x\":"))
    }

    func testISO() {
        let d = Date(timeIntervalSince1970: 1_796_423_763.12)
        XCTAssertEqual(ISO.format(d), "2026-12-04T22:36:03.120Z")
        XCTAssertEqual(ISO.parse("2026-12-04T22:36:03.120Z")!.timeIntervalSince1970, d.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(ISO.parse("2026-12-04T14:36:03-08:00")!.timeIntervalSince1970, 1_796_423_763, accuracy: 0.001)
        XCTAssertEqual(AppleTime.date(fromChatDB: AppleTime.chatDBValue(from: d))!.timeIntervalSince1970, d.timeIntervalSince1970, accuracy: 0.000_01)
    }

    func testSHA256() {
        XCTAssertEqual(SHA256.hex(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256.hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256.hex(String(repeating: "a", count: 1000)), "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }
}
