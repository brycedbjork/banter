import XCTest
@testable import BanterCore

/// Circles baked into square photos, drawn here: flat-colour and gradient discs on transparent
/// corners (Memoji, monograms), a "photo" disc on white corners, and pictures to leave alone.
final class PhotoSquareTests: XCTestCase {
    let n = 128

    /// A disc of radius n/2 filled by `inside`, on `outside`, with a soft one-pixel edge.
    func disc(inside: (Int, Int) -> Pixel, outside: Pixel) -> RGBAImage {
        var img = RGBAImage(width: n, height: n, fill: (0, 0, 0, 0))
        let c = Double(n - 1) / 2
        for y in 0..<n {
            for x in 0..<n {
                let d = hypot(Double(x) - c, Double(y) - c)
                let t = min(max(Double(n) / 2 - d, 0), 1)   // 1 inside, 0 outside
                let p = inside(x, y)
                if outside.a == 0 {
                    img[x, y] = Pixel(p.r, p.g, p.b, 255 * t)
                } else {
                    img[x, y] = p * t + outside * (1 - t)
                }
            }
        }
        return img
    }

    /// Deterministic texture standing in for a photo.
    func texture(_ x: Int, _ y: Int) -> Pixel {
        var h = UInt32(truncatingIfNeeded: x &* 73_856_093 ^ y &* 19_349_663)
        h = (h ^ (h >> 13)) &* 0x5bd1_e995
        return Pixel(Double(h & 0xFF), Double((h >> 8) & 0xFF), Double((h >> 16) & 0xFF))
    }

    func corners(_ img: RGBAImage) -> [Pixel] { [img[0, 0], img[n - 1, 0], img[0, n - 1], img[n - 1, n - 1]] }

    func testFlatRingFillsCornersWithItsColour() throws {
        let coral = Pixel(230, 120, 90)
        // A face in the middle, flat colour to the edge: a Memoji.
        let img = disc(inside: { x, y in hypot(Double(x - 64), Double(y - 60)) < 30 ? Pixel(250, 200, 60) : coral }, outside: Pixel(0, 0, 0, 0))
        let circle = try XCTUnwrap(PhotoSquare.findCircle(img))
        XCTAssertTrue(circle.transparent)
        XCTAssertEqual(circle.fix, .fill)
        let out = PhotoSquare.squared(img)
        XCTAssertTrue(out.isOpaque)
        for p in corners(out) { XCTAssertLessThanOrEqual(p.distance(coral), 2) }
        XCTAssertLessThanOrEqual(out[64, 60].distance(Pixel(250, 200, 60)), 1)   // the face is untouched
        XCTAssertFalse(PhotoSquare.hasCircleCorners(out))
    }

    func testGradientRingIsCarriedOutward() throws {
        // Top light blue to bottom deep blue: a monogram's background.
        let img = disc(inside: { _, y in Pixel(150, 190 - Double(y) / 2, 250 - Double(y) / 2) }, outside: Pixel(0, 0, 0, 0))
        let circle = try XCTUnwrap(PhotoSquare.findCircle(img))
        XCTAssertEqual(circle.fix, .extend)
        let out = PhotoSquare.squared(img)
        XCTAssertTrue(out.isOpaque)
        XCTAssertGreaterThan(out[0, 0].b, out[0, n - 1].b + 30)   // lighter at the top, as the ring is
        XCTAssertFalse(PhotoSquare.hasCircleCorners(out))
    }

    func testPhotoOnWhiteZoomsToFill() throws {
        let img = disc(inside: texture, outside: Pixel(255, 255, 255))
        let circle = try XCTUnwrap(PhotoSquare.findCircle(img))
        XCTAssertFalse(circle.transparent)
        XCTAssertEqual(circle.fix, .zoom)
        let out = PhotoSquare.squared(img)
        for p in corners(out) { XCTAssertGreaterThan(p.distance(Pixel(255, 255, 255)), 0) }
        XCTAssertFalse(PhotoSquare.hasCircleCorners(out))
    }

    func testPhotoOnBlackZoomsToFill() throws {
        let img = disc(inside: { x, y in self.texture(x, y) * 0.8 + Pixel(40, 40, 40) * 1 }, outside: Pixel(0, 0, 0))
        XCTAssertEqual(PhotoSquare.findCircle(img)?.fix, .zoom)
        XCTAssertFalse(PhotoSquare.hasCircleCorners(PhotoSquare.squared(img)))
    }

    func testOrdinaryPicturesAreLeftAlone() {
        // A square photo.
        var photo = RGBAImage(width: n, height: n, fill: (0, 0, 0, 255))
        for y in 0..<n { for x in 0..<n { photo[x, y] = texture(x, y) } }
        XCTAssertNil(PhotoSquare.findCircle(photo))
        XCTAssertEqual(PhotoSquare.squared(photo), photo)
        // A ring-shaped logo on white, white inside too: already right as a square.
        let logo = disc(inside: { x, y in hypot(Double(x) - 63.5, Double(y) - 63.5) > 44 ? Pixel(30, 110, 220) : Pixel(255, 255, 255) },
                        outside: Pixel(255, 255, 255))
        XCTAssertNil(PhotoSquare.findCircle(logo))
        // A plain colour.
        let flat = RGBAImage(width: n, height: n, fill: (90, 90, 90, 255))
        XCTAssertEqual(PhotoSquare.squared(flat), flat)
    }

    func testOtherTransparencyFlattensOntoItsBorderNotBlack() {
        // A rounded square on transparent corners: not a circle.
        var img = RGBAImage(width: n, height: n, fill: (240, 240, 240, 255))
        for y in 0..<n { for x in 0..<n where min(x, n - 1 - x) + min(y, n - 1 - y) < 10 { img[x, y] = Pixel(0, 0, 0, 0) } }
        XCTAssertNil(PhotoSquare.findCircle(img))
        let out = PhotoSquare.squared(img)
        XCTAssertTrue(out.isOpaque)
        XCTAssertLessThanOrEqual(out[0, 0].distance(Pixel(240, 240, 240)), 1)
    }

    func testNonSquareIsCentreCropped() {
        let img = RGBAImage(width: 120, height: 80, fill: (10, 20, 30, 255))
        let out = PhotoSquare.squared(img)
        XCTAssertEqual(out.width, 80)
        XCTAssertEqual(out.height, 80)
    }

    func testCropRectParsing() {
        XCTAssertTrue(PhotoSource.parseCrop("{{0, 248}, {640, 640}}")! == (0, 248, 640, 640))
        XCTAssertNil(PhotoSource.parseCrop("{{0, 0}, {0, 0}}"))
        XCTAssertNil(PhotoSource.parseCrop("nonsense"))
        XCTAssertNil(PhotoSource.parseCrop(nil))
    }

    func testChatServiceFollowsRecentMessages() throws {
        let f = try Fixture()
        // Started on SMS, now iMessage both ways.
        try f.chat("any;-;+14155550111", identifier: "+14155550111", service: "SMS", handles: ["+14155550111"])
        try f.message("any;-;+14155550111", .init(text: "old", fromMe: true, service: "SMS"))
        try f.message("any;-;+14155550111", .init(text: "new", fromMe: true, service: "iMessage"))
        try f.message("any;-;+14155550111", .init(text: "reply", sender: "+14155550111", service: "iMessage"))
        // Ours went out as SMS most recently, though theirs is newer and iMessage: what we send is what counts.
        try f.chat("any;-;+14155550112", identifier: "+14155550112", service: "iMessage", handles: ["+14155550112"])
        try f.message("any;-;+14155550112", .init(text: "a", fromMe: true, service: "SMS"))
        try f.message("any;-;+14155550112", .init(text: "b", sender: "+14155550112", service: "iMessage"))
        // Only theirs: the newest decides.
        try f.chat("any;-;+14155550113", identifier: "+14155550113", service: "SMS", handles: ["+14155550113"])
        try f.message("any;-;+14155550113", .init(text: "c", sender: "+14155550113", service: "SMS"))
        try f.message("any;-;+14155550113", .init(text: "d", sender: "+14155550113", service: "iMessage"))
        // No messages: the chat's own.
        try f.chat("any;-;+14155550114", identifier: "+14155550114", service: "SMS", handles: ["+14155550114"])
        let s = try f.store()
        XCTAssertEqual(try s.chat(guid: "any;-;+14155550111")?["service"]?.string, "iMessage")
        XCTAssertEqual(try s.chat(guid: "any;-;+14155550112")?["service"]?.string, "SMS")
        XCTAssertEqual(try s.chat(guid: "any;-;+14155550113")?["service"]?.string, "iMessage")
        XCTAssertEqual(try s.chat(guid: "any;-;+14155550114")?["service"]?.string, "SMS")
    }
}
