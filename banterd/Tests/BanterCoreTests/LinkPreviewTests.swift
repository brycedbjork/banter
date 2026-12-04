import XCTest
@testable import BanterCore

/// Link previews: Messages' RichLink archives, decoded without Foundation's keyed unarchiver.
/// The archives below were made for these tests (Python's plistlib, NSKeyedArchiver layout as
/// Messages writes it); every URL and title is made up.
final class LinkPreviewTests: XCTestCase {
    enum Archives {
    static let full = "YnBsaXN0MDDUAQIDBAUGBwpZJGFyY2hpdmVyWCR2ZXJzaW9uVCR0b3BYJG9iamVjdHNfEA9OU0tleWVkQXJjaGl2ZXISAAGGoNEICVRyb290gA+vEBALDBIVGBscIyQsLS8wMTJCVSRudWxs0g0ODxBaJGNsYXNzbmFtZVgkY2xhc3Nlc1hSaWNoTGlua6IPEVhOU09iamVjdNINDhMUXkxQTGlua01ldGFkYXRhohMR0g0OFhdfECFSaWNoTGlua0ltYWdlQXR0YWNobWVudFN1YnN0aXR1dGWiFhHSDQ4ZGlVOU1VSTKIZEV8QH2h0dHBzOi8vZXhhbXBsZS5jb20vdHJhaWwtZ3VpZGXTHR4fICEiViRjbGFzc1dOUy5iYXNlW05TLnJlbGF0aXZlgASAAIAFWmltYWdlL2pwZWfUHSUmJygpKitfECZyaWNoTGlua0ltYWdlQXR0YWNobWVudFN1YnN0aXR1dGVJbmRleFhNSU1FVHlwZVlpbWFnZVR5cGWAAxABgAcQAFlpbWFnZS9wbmfUHSUmJygrLiuACV8QG1RyYWlsIGd1aWRlOiB0aGUgcmlkZ2UgbG9vcF5FeGFtcGxlIFRyYWlsc18QJk5pbmUgbWlsZXMsIHR3byBsYWtlcywgb25lIGxvbmcgY2xpbWIu2R0zNDU2Nzg5Ojs8PD0+P0BBKVNVUkxbb3JpZ2luYWxVUkxVdGl0bGVYc2l0ZU5hbWVXc3VtbWFyeVVpbWFnZVRpY29uV3ZlcnNpb26AAoAGgAuADIANgAiACtMdQ0RFRkdfEBVyaWNoTGlua0lzUGxhY2Vob2xkZXJfEBByaWNoTGlua01ldGFkYXRhgAEIgA4ACAARABsAJAApADIARABJAEwAUQBTAGYAbABxAHwAhQCOAJEAmgCfAK4AsQC2ANoA3QDiAOgA6wENARQBGwEjAS8BMQEzATUBQAFJAXIBewGFAYcBiQGLAY0BlwGgAaIBwAHPAfgCCwIPAhsCIQIqAjICOAI9AkUCRwJJAksCTQJPAlECUwJaAnIChQKHAogAAAAAAAACAQAAAAAAAABIAAAAAAAAAAAAAAAAAAACig=="
    static let bare = "YnBsaXN0MDDUAQIDBAUGBwpZJGFyY2hpdmVyWCR2ZXJzaW9uVCR0b3BYJG9iamVjdHNfEA9OU0tleWVkQXJjaGl2ZXISAAGGoNEICVRyb290gAipCwwSFRgZICEpVSRudWxs0g0ODxBaJGNsYXNzbmFtZVgkY2xhc3Nlc1hSaWNoTGlua6IPEVhOU09iamVjdNINDhMUXkxQTGlua01ldGFkYXRhohMR0g0OFhdVTlNVUkyiFhFfEB1odHRwczovL3d3dy5leGFtcGxlLm9yZy9ub3Rlc9MaGxwdHh9WJGNsYXNzV05TLmJhc2VbTlMucmVsYXRpdmWAA4AAgARvEBIAQwBhAGYA6QAgAG4AbwB0AGUAcwAgIBQAIABkAHIAYQBmAHTUGiIjJCUmJyhbb3JpZ2luYWxVUkxVdGl0bGVXdmVyc2lvboACgAWABhAB0xoqKywtLl8QFXJpY2hMaW5rSXNQbGFjZWhvbGRlcl8QEHJpY2hMaW5rTWV0YWRhdGGAAQiABwAIABEAGwAkACkAMgBEAEkATABRAFMAXQBjAGgAcwB8AIUAiACRAJYApQCoAK0AswC2ANYA3QDkAOwA+AD6APwA/gElAS4BOgFAAUgBSgFMAU4BUAFXAW8BggGEAYUAAAAAAAACAQAAAAAAAAAvAAAAAAAAAAAAAAAAAAABhw=="
    static let placeholder = "YnBsaXN0MDDUAQIDBAUGBwpZJGFyY2hpdmVyWCR2ZXJzaW9uVCR0b3BYJG9iamVjdHNfEA9OU0tleWVkQXJjaGl2ZXISAAGGoNEICVRyb290gAKjCwwSVSRudWxs0g0ODxBaJGNsYXNzbmFtZVgkY2xhc3Nlc1hSaWNoTGlua6IPEVhOU09iamVjdNMTFBUWFxhWJGNsYXNzXxAVcmljaExpbmtJc1BsYWNlaG9sZGVyXxAQcmljaExpbmtNZXRhZGF0YYABCYAACBEbJCkyRElMUVNXXWJtdn+Ci5KZscTGxwAAAAAAAAEBAAAAAAAAABkAAAAAAAAAAAAAAAAAAADJ"
    static let based = "YnBsaXN0MDDUAQIDBAUGBwpZJGFyY2hpdmVyWCR2ZXJzaW9uVCR0b3BYJG9iamVjdHNfEA9OU0tleWVkQXJjaGl2ZXISAAGGoNEICVRyb290gAytCwwSFRgZICIjJygpM1UkbnVsbNINDg8QWiRjbGFzc25hbWVYJGNsYXNzZXNYUmljaExpbmuiDxFYTlNPYmplY3TSDQ4TFF5MUExpbmtNZXRhZGF0YaITEdINDhYXVU5TVVJMohYRXxAUaHR0cHM6Ly9leGFtcGxlLm5ldC/TGhscHR4fViRjbGFzc1dOUy5iYXNlW05TLnJlbGF0aXZlgAOAAIAE0g0OFiGiFhFccmVjaXBlcy9zb3Vw0xobHCQlJoAGgAWAB1xTb3VwLCBzbG93bHlSICDVGiorLC0uLzAxMlNVUkxVdGl0bGVYc2l0ZU5hbWVXdmVyc2lvboACgAiACYAKEAHTGjQ1Njc4XxAVcmljaExpbmtJc1BsYWNlaG9sZGVyXxAQcmljaExpbmtNZXRhZGF0YYABCIALAAgAEQAbACQAKQAyAEQASQBMAFEAUwBhAGcAbAB3AIAAiQCMAJUAmgCpAKwAsQC3ALoA0QDYAN8A5wDzAPUA9wD5AP4BAQEOARUBFwEZARsBKAErATYBOgFAAUkBUQFTAVUBVwFZAVsBYgF6AY0BjwGQAAAAAAAAAgEAAAAAAAAAOQAAAAAAAAAAAAAAAAAAAZI="
    static let other = "YnBsaXN0MDDUAQIDBAUGBwpZJGFyY2hpdmVyWCR2ZXJzaW9uVCR0b3BYJG9iamVjdHNfEA9OU0tleWVkQXJjaGl2ZXISAAGGoNEICVRyb290gAKjCwwSVSRudWxs0g0ODxBaJGNsYXNzbmFtZVgkY2xhc3Nlc1xOU0RpY3Rpb25hcnmiDxFYTlNPYmplY3TTExQVFhcYViRjbGFzc1dOUy5rZXlzWk5TLm9iamVjdHOAAaCgCBEbJCkyRElMUVNXXWJtdoOGj5adpbCyswAAAAAAAAEBAAAAAAAAABkAAAAAAAAAAAAAAAAAAAC0"
        static func data(_ s: String) -> Data { Data(base64Encoded: s)! }
    }

    func testFullPreview() throws {
        let lp = try XCTUnwrap(LinkPreview.decode(Archives.data(Archives.full)))
        XCTAssertEqual(lp, LinkPreview(url: "https://example.com/trail-guide", title: "Trail guide: the ridge loop", site: "Example Trails",
                                       summary: "Nine miles, two lakes, one long climb.", imageIndex: 1, iconIndex: 0))
    }

    func testSiteFallsBackToHostAndUTF16Title() throws {
        let lp = try XCTUnwrap(LinkPreview.decode(Archives.data(Archives.bare)))
        XCTAssertEqual(lp.url, "https://www.example.org/notes")
        XCTAssertEqual(lp.title, "Café notes — draft")
        XCTAssertEqual(lp.site, "example.org")
        XCTAssertNil(lp.summary)
        XCTAssertNil(lp.imageIndex)
        XCTAssertNil(lp.iconIndex)
    }

    func testRelativeURLAndBlankSite() throws {
        let lp = try XCTUnwrap(LinkPreview.decode(Archives.data(Archives.based)))
        XCTAssertEqual(lp.url, "https://example.net/recipes/soup")
        XCTAssertEqual(lp.site, "example.net")
    }

    func testNotAPreview() {
        XCTAssertNil(LinkPreview.decode(Archives.data(Archives.placeholder)))
        XCTAssertNil(LinkPreview.decode(Archives.data(Archives.other)))
        XCTAssertNil(LinkPreview.decode(nil))
        XCTAssertNil(LinkPreview.decode(Data("not a plist at all, just some bytes".utf8)))
        let xml = try! PropertyListSerialization.data(fromPropertyList: ["a": 1], format: .xml, options: 0)
        XCTAssertNil(LinkPreview.decode(xml))
        // Cut short anywhere: nil, never a crash.
        let full = Archives.data(Archives.full)
        for n in stride(from: 0, to: full.count, by: 7) { _ = LinkPreview.decode(full.prefix(n)) }
    }

    func testBinaryPlistAgreesWithFoundation() throws {
        let value: [String: Any] = ["s": "plain", "u": "naïve ☃", "i": 42, "neg": -7, "big": 1 << 40, "r": 2.5, "t": true, "f": false,
                                    "d": Data([1, 2, 3]), "a": ["x", 1], "n": ["k": "v"]]
        let data = try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
        let p = try XCTUnwrap(BinaryPlist.parse(data))
        XCTAssertEqual(p["s"], .string("plain"))
        XCTAssertEqual(p["u"], .string("naïve ☃"))
        XCTAssertEqual(p["i"], .int(42))
        XCTAssertEqual(p["neg"], .int(-7))
        XCTAssertEqual(p["big"], .int(1 << 40))
        XCTAssertEqual(p["r"], .real(2.5))
        XCTAssertEqual(p["t"], .bool(true))
        XCTAssertEqual(p["f"], .bool(false))
        XCTAssertEqual(p["d"], .data(Data([1, 2, 3])))
        XCTAssertEqual(p["a"], .array([.string("x"), .int(1)]))
        XCTAssertEqual(p["n"], .dict(["k": .string("v")]))
    }

    func testMessageCarriesPreviewAndHidesItsFiles() throws {
        let f = try Fixture()
        let c = try f.standardCast()
        let m = try f.message(c.adaChat, .init(text: "https://example.com/trail-guide", sender: c.ada, guid: "MSG-LINK-1",
                                                balloon: LinkPreview.balloonBundleID, payload: Archives.data(Archives.full)))
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 0, count: 24)
        try f.attach(m.rowid, guid: "at_0_MSG-LINK-1", name: "AB12CD34.pluginPayloadAttachment", mime: nil, uti: "dyn.synthetic", data: png)
        try f.attach(m.rowid, guid: "at_1_MSG-LINK-1", name: "EF56AB78.pluginPayloadAttachment", mime: nil, uti: "dyn.synthetic", data: Fixture.fakeJPEG("preview"))
        // A message whose preview image is gone from the Mac: text-only card.
        let m2 = try f.message(c.adaChat, .init(text: "https://www.example.org/notes", fromMe: true, guid: "MSG-LINK-2",
                                                 balloon: LinkPreview.balloonBundleID, payload: Archives.data(Archives.full)))
        try f.attach(m2.rowid, guid: "at_0_MSG-LINK-2", name: "11112222.pluginPayloadAttachment", mime: nil, uti: "dyn.synthetic", data: nil, transferState: 0)
        // Still fetching: no preview at all.
        let m3 = try f.message(c.adaChat, .init(text: "https://example.com/later", fromMe: true,
                                                 balloon: LinkPreview.balloonBundleID, payload: Archives.data(Archives.placeholder)))

        let s = try f.store()
        let msgs = try s.messages(rowids: [m.rowid, m2.rowid, m3.rowid])
        let lp = try XCTUnwrap(msgs[0]["link_preview"])
        XCTAssertEqual(lp["url"]?.string, "https://example.com/trail-guide")
        XCTAssertEqual(lp["title"]?.string, "Trail guide: the ridge loop")
        XCTAssertEqual(lp["site"]?.string, "Example Trails")
        XCTAssertEqual(lp["image"]?.string, "at_1_MSG-LINK-1")
        XCTAssertEqual(lp["icon"]?.string, "at_0_MSG-LINK-1")
        let kinds = msgs[0]["parts"]?.array?.compactMap { $0["kind"]?.string }
        XCTAssertEqual(kinds, ["text"])

        XCTAssertEqual(msgs[1]["link_preview"]?["image"], .null)
        XCTAssertEqual(msgs[1]["link_preview"]?["icon"], .null)
        XCTAssertEqual(msgs[1]["parts"]?.array?.count, 1)
        XCTAssertEqual(msgs[2]["link_preview"], .null)

        // The image and icon come through the attachment path, typed by their bytes.
        XCTAssertEqual(try s.attachmentFile(guid: "at_0_MSG-LINK-1", variant: "original").mime, "image/png")
        XCTAssertEqual(try s.attachmentFile(guid: "at_1_MSG-LINK-1", variant: "original").mime, "image/jpeg")
    }
}
