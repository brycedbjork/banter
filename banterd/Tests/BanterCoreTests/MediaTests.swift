import XCTest
@testable import BanterCore
#if canImport(ImageIO)
import ImageIO
import CoreGraphics

/// Image conversion runs only where ImageIO exists (the Mac). The pictures are drawn here.
final class MediaTests: XCTestCase {
    func drawnImage(width: Int, height: Int) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.7, blue: 0.1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
        return try XCTUnwrap(ctx.makeImage())
    }

    func write(_ image: CGImage, as type: String, to path: String) -> Bool {
        guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, type as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest)
    }

    func testHEICBecomesJPEGAndThumb() throws {
        let dir = NSTemporaryDirectory() + "bt-media-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let heic = dir + "/photo.heic"
        guard write(try drawnImage(width: 2000, height: 1500), as: "public.heic", to: heic) else {
            throw XCTSkip("this Mac has no HEIC encoder")
        }
        XCTAssertTrue(Media.dimensions(path: heic)! == (2000, 1500))

        let cache = VariantCache(dir: dir + "/variants")
        let jpeg = try cache.file(guid: "ATT-1", source: heic, mime: "image/heic", variant: "jpeg")
        XCTAssertEqual(jpeg.mime, "image/jpeg")
        let jdata = try Data(contentsOf: URL(fileURLWithPath: jpeg.path))
        XCTAssertEqual(imageMime(jdata), "image/jpeg")
        XCTAssertTrue(Media.dimensions(path: jpeg.path)! == (2000, 1500))
        XCTAssertEqual(jpeg.sha256, SHA256.hex(jdata))

        let thumb = try cache.file(guid: "ATT-1", source: heic, mime: "image/heic", variant: "thumb")
        let (tw, th) = try XCTUnwrap(Media.dimensions(path: thumb.path))
        XCTAssertEqual(max(tw, th), Media.thumbMaxPixels)
        // Cached: the same file comes back.
        XCTAssertEqual(try cache.file(guid: "ATT-1", source: heic, mime: "image/heic", variant: "thumb").path, thumb.path)

        // The original is served as it is, in chunks.
        let orig = try cache.file(guid: "ATT-1", source: heic, mime: "image/heic", variant: "original")
        let (first, done) = try orig.chunk(at: 0)
        XCTAssertEqual(Int64(first.count), min(orig.size, Int64(Media.chunkSize)))
        XCTAssertEqual(done, orig.size <= Int64(Media.chunkSize))
    }

    func testPNGContactPhotoBecomesSmallJPEG() throws {
        let dir = NSTemporaryDirectory() + "bt-media-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let png = dir + "/p.png"
        XCTAssertTrue(write(try drawnImage(width: 600, height: 600), as: "public.png", to: png))
        let out = try Media.jpeg(fromData: try Data(contentsOf: URL(fileURLWithPath: png)), maxPixels: 256)
        XCTAssertEqual(imageMime(out), "image/jpeg")
        let src = try XCTUnwrap(CGImageSourceCreateWithData(out as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 256)
    }
    func encoded(_ image: CGImage, as type: String) throws -> Data {
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out as CFMutableData, type as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    func decodedRGBA(_ data: Data) throws -> RGBAImage {
        let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        let w = try XCTUnwrap(props[kCGImagePropertyPixelWidth] as? Int)
        return try XCTUnwrap(Media.rgba(PhotoSource(data: data), maxPixels: w))
    }

    /// A shared "Name and Photo" image: a flat disc with a dot, transparent outside.
    func testCircularPNGPhotoBecomesAFilledSquare() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 400, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red: 0.3, green: 0.6, blue: 0.4, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 0, y: 0, width: 400, height: 400))
        ctx.setFillColor(CGColor(red: 0.95, green: 0.85, blue: 0.2, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 150, y: 150, width: 100, height: 100))
        let png = try encoded(try XCTUnwrap(ctx.makeImage()), as: "public.png")

        let out = try Media.squarePhoto([PhotoSource(data: png)], maxPixels: 256)
        XCTAssertEqual(imageMime(out), "image/jpeg")
        let img = try decodedRGBA(out)
        XCTAssertEqual(img.width, 256)
        let ring = img[128, 12]   // just inside the disc, in whatever colour space the JPEG ended up in
        XCTAssertGreaterThan(ring.g, ring.r + 40)
        for p in [img[0, 0], img[255, 0], img[0, 255], img[255, 255]] { XCTAssertLessThan(p.distance(ring), 8) }
        XCTAssertFalse(PhotoSquare.hasCircleCorners(img))
    }

    /// AddressBook's original with its crop rect, origin at the bottom left, is used when the
    /// thumbnail is a circle.
    func testCropRectPicksTheSquareFromTheOriginal() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 200, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))     // CG's origin is the bottom left too
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 100, width: 200, height: 200))
        let original = try encoded(try XCTUnwrap(ctx.makeImage()), as: "public.png")
        let circle = try encoded(try XCTUnwrap({
            let c = CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            c.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
            c.fillEllipse(in: CGRect(x: 0, y: 0, width: 100, height: 100))
            return c.makeImage()
        }()), as: "public.png")
        let out = try decodedRGBA(try Media.squarePhoto([PhotoSource(data: circle), PhotoSource(data: original, crop: (0, 0, 100, 100))], maxPixels: 64))
        // The crop is the bottom 100 px of the original: red, edge to edge.
        for p in [out[0, 0], out[63, 63], out[32, 32]] { XCTAssertGreaterThan(p.r, 180); XCTAssertLessThan(p.b, 90) }
    }
}
#endif
