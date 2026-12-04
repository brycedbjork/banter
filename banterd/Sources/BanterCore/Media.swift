import Foundation
#if canImport(ImageIO)
import ImageIO
import CoreGraphics
#endif
#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

public enum MediaError: Error, CustomStringConvertible {
    case unsupported(String)
    case unreadable(String)
    public var description: String {
        switch self {
        case .unsupported(let s): return "unsupported: \(s)"
        case .unreadable(let s): return "unreadable: \(s)"
        }
    }
}

/// Attachment variants: the original file, a JPEG of it, and a JPEG thumbnail at most 640 px on
/// its long side. Converted variants are cached so chunked reads see the same bytes.
public enum Media {
    public static let thumbMaxPixels = 640
    /// 192 KiB raw is exactly 256 KiB of base64.
    public static let chunkSize = 196_608

    static let utiMimes: [String: String] = [
        "public.jpeg": "image/jpeg", "public.heic": "image/heic", "public.heif": "image/heif",
        "public.png": "image/png", "com.compuserve.gif": "image/gif", "public.tiff": "image/tiff",
        "org.webmproject.webp": "image/webp", "com.apple.quicktime-movie": "video/quicktime",
        "public.mpeg-4": "video/mp4", "com.apple.m4v-video": "video/x-m4v",
        "com.apple.coreaudio-format": "audio/x-caf", "public.mp3": "audio/mpeg",
        "com.apple.m4a-audio": "audio/mp4", "public.mpeg-4-audio": "audio/mp4",
        "public.vcard": "text/vcard", "com.adobe.pdf": "application/pdf",
        "public.plain-text": "text/plain", "com.apple.pkpass": "application/vnd.apple.pkpass",
    ]

    static let extMimes: [String: String] = [
        "jpg": "image/jpeg", "jpeg": "image/jpeg", "heic": "image/heic", "heif": "image/heif",
        "png": "image/png", "gif": "image/gif", "webp": "image/webp", "tif": "image/tiff", "tiff": "image/tiff",
        "mov": "video/quicktime", "mp4": "video/mp4", "m4v": "video/x-m4v", "caf": "audio/x-caf",
        "m4a": "audio/mp4", "mp3": "audio/mpeg", "vcf": "text/vcard", "pdf": "application/pdf", "txt": "text/plain",
    ]

    public static func mime(uti: String?, mime: String?, name: String?) -> String {
        if let m = mime, !m.isEmpty { return m }
        if let u = uti, let m = utiMimes[u] { return m }
        if let n = name {
            let ext = (n as NSString).pathExtension.lowercased()
            if let m = extMimes[ext] { return m }
        }
        return "application/octet-stream"
    }

    public static func isImage(_ mime: String) -> Bool { mime.hasPrefix("image/") }
    public static func isVideo(_ mime: String) -> Bool { mime.hasPrefix("video/") }

    public static func dimensions(path: String) -> (Int, Int)? {
        #if canImport(ImageIO)
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 ? (h, w) : (w, h)
        #else
        return nil
        #endif
    }

    /// Re-encodes any image ImageIO reads (HEIC, PNG, …) as JPEG, optionally downscaled.
    public static func jpeg(fromImageAt path: String, maxPixels: Int?) throws -> Data {
        #if canImport(ImageIO)
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else {
            throw MediaError.unreadable(path)
        }
        var opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if let m = maxPixels {
            opts[kCGImageSourceThumbnailMaxPixelSize] = m
        } else if let (w, h) = dimensions(path: path) {
            opts[kCGImageSourceThumbnailMaxPixelSize] = max(w, h)
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw MediaError.unreadable(path)
        }
        return try encodeJPEG(image)
        #else
        throw MediaError.unsupported("image conversion needs ImageIO (macOS)")
        #endif
    }

    #if canImport(ImageIO)
    static func encodeJPEG(_ image: CGImage, quality: Double = 0.85) throws -> Data {
        let out = NSMutableData()
        let type: CFString
        #if canImport(UniformTypeIdentifiers)
        type = UTType.jpeg.identifier as CFString
        #else
        type = "public.jpeg" as CFString
        #endif
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, type, 1, nil) else {
            throw MediaError.unsupported("jpeg encoder")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw MediaError.unsupported("jpeg encode failed") }
        return out as Data
    }
    #endif

    /// A frame from a video, as a JPEG thumbnail.
    public static func videoThumb(path: String) throws -> Data {
        #if canImport(AVFoundation) && canImport(ImageIO)
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: thumbMaxPixels, height: thumbMaxPixels)
        let sem = DispatchSemaphore(value: 0)
        var result: CGImage?
        gen.generateCGImagesAsynchronously(forTimes: [NSValue(time: CMTime(seconds: 0.5, preferredTimescale: 600))]) { _, img, _, _, _ in
            result = img
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 10)
        guard let img = result else { throw MediaError.unreadable(path) }
        return try encodeJPEG(img)
        #else
        throw MediaError.unsupported("video thumbnails need AVFoundation (macOS)")
        #endif
    }

    /// Converts a photo (contact or group) to a JPEG of at most maxPixels, or returns it unchanged
    /// when it is already a JPEG and no size is asked for.
    public static func jpeg(fromData data: Data, maxPixels: Int?) throws -> Data {
        if maxPixels == nil, imageMime(data) == "image/jpeg" { return data }
        #if canImport(ImageIO)
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { throw MediaError.unreadable("photo") }
        var opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true]
        if let m = maxPixels { opts[kCGImageSourceThumbnailMaxPixelSize] = m } else { opts[kCGImageSourceThumbnailMaxPixelSize] = 4096 }
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { throw MediaError.unreadable("photo") }
        return try encodeJPEG(image)
        #else
        if imageMime(data) == "image/jpeg" { return data }
        throw MediaError.unsupported("image conversion needs ImageIO (macOS)")
        #endif
    }
}

/// A file ready to be served in chunks: where it is, its size and hash.
public struct ServedFile {
    public var path: String
    public var size: Int64
    public var sha256: String
    public var mime: String

    public func chunk(at offset: Int64) throws -> (Data, Bool) {
        guard offset >= 0, offset <= size else { throw MediaError.unreadable("offset past end") }
        guard let fh = FileHandle(forReadingAtPath: path) else { throw MediaError.unreadable(path) }
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(offset))
        let data = fh.readData(ofLength: Media.chunkSize)
        return (data, offset + Int64(data.count) >= size)
    }
}

/// Builds and caches variants on disk, keyed by attachment GUID and the source file's size and
/// modification time, so a re-downloaded file gets fresh variants.
public final class VariantCache {
    let dir: String
    private var hashes: [String: String] = [:]
    private let lock = NSLock()

    public init(dir: String) { self.dir = dir }

    func key(_ guid: String, _ source: String, _ variant: String) -> String {
        let a = try? FileManager.default.attributesOfItem(atPath: source)
        let size = (a?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return String(SHA256.hex("\(guid)|\(size)|\(mtime)|\(variant)").prefix(40))
    }

    public func sha256(of path: String) -> String? {
        let a = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (a?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let k = "\(path)|\(size)|\(mtime)"
        lock.lock()
        if let h = hashes[k] { lock.unlock(); return h }
        lock.unlock()
        guard let h = SHA256.hex(fileAt: path) else { return nil }
        lock.lock(); hashes[k] = h; lock.unlock()
        return h
    }

    /// The file for a variant of an attachment whose original is at `source`.
    public func file(guid: String, source: String, mime: String, variant: String) throws -> ServedFile {
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: source) else { throw MediaError.unreadable("not downloaded") }
        func served(_ p: String, _ m: String) throws -> ServedFile {
            let size = ((try fm.attributesOfItem(atPath: p))[.size] as? NSNumber)?.int64Value ?? 0
            guard let h = sha256(of: p) else { throw MediaError.unreadable(p) }
            return ServedFile(path: p, size: size, sha256: h, mime: m)
        }
        switch variant {
        case "original":
            return try served(source, mime)
        case "jpeg":
            if mime == "image/jpeg" { return try served(source, mime) }
            guard Media.isImage(mime) else { throw MediaError.unsupported("jpeg of \(mime)") }
            let out = try cached(guid, source, "jpeg") { try Media.jpeg(fromImageAt: source, maxPixels: nil) }
            return try served(out, "image/jpeg")
        case "thumb":
            let out = try cached(guid, source, "thumb") {
                if Media.isVideo(mime) { return try Media.videoThumb(path: source) }
                guard Media.isImage(mime) else { throw MediaError.unsupported("thumb of \(mime)") }
                return try Media.jpeg(fromImageAt: source, maxPixels: Media.thumbMaxPixels)
            }
            return try served(out, "image/jpeg")
        default:
            throw MediaError.unsupported("variant \(variant)")
        }
    }

    private func cached(_ guid: String, _ source: String, _ variant: String, make: () throws -> Data) throws -> String {
        let path = dir + "/" + key(guid, source, variant) + ".jpg"
        if FileManager.default.fileExists(atPath: path) { return path }
        try BanterPaths.ensureDirectory(dir, mode: 0o700)
        let data = try make()
        let tmp = path + ".tmp\(getpid())"
        try data.write(to: URL(fileURLWithPath: tmp))
        _ = try? FileManager.default.removeItem(atPath: path)
        try FileManager.default.moveItem(atPath: tmp, toPath: path)
        return path
    }
}
