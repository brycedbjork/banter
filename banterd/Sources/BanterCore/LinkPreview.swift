import Foundation

/// A value from a binary property list. Foundation's reader hides NSKeyedArchiver's UID
/// references (they come back as an opaque CF type), so banterd reads bplist00 itself.
public indirect enum PlistValue: Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case real(Double)
    case date(Double)
    case data(Data)
    case string(String)
    case uid(Int)
    case array([PlistValue])
    case dict([String: PlistValue])

    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var int: Int64? { if case .int(let i) = self { return i }; return nil }
    public var dict: [String: PlistValue]? { if case .dict(let d) = self { return d }; return nil }
    public var array: [PlistValue]? { if case .array(let a) = self { return a }; return nil }
    public subscript(_ key: String) -> PlistValue? { dict?[key] }
}

public enum BinaryPlist {
    /// Parses a bplist00 document; nil for anything else or anything malformed.
    public static func parse(_ data: Data) -> PlistValue? {
        let b = [UInt8](data)
        guard b.count >= 40, b.starts(with: Array("bplist00".utf8)) else { return nil }
        let t = b.count - 32
        let offsetSize = Int(b[t + 6]), refSize = Int(b[t + 7])
        guard let count = uint(b, t + 8, 8), let top = uint(b, t + 16, 8), let tableAt = uint(b, t + 24, 8),
              (1...8).contains(offsetSize), (1...8).contains(refSize), count > 0, count < 1 << 24, top < count,
              tableAt + count * offsetSize <= t else { return nil }
        var offsets: [Int] = []
        offsets.reserveCapacity(count)
        for i in 0..<count {
            guard let o = uint(b, tableAt + i * offsetSize, offsetSize), o < t else { return nil }
            offsets.append(o)
        }
        let reader = Reader(b: b, offsets: offsets, refSize: refSize, limit: t)
        return reader.object(top, depth: 0)
    }

    static func uint(_ b: [UInt8], _ at: Int, _ size: Int) -> Int? {
        guard at >= 0, size > 0, at + size <= b.count else { return nil }
        var v: UInt64 = 0
        for i in 0..<size { v = v << 8 | UInt64(b[at + i]) }
        return v > UInt64(Int.max) ? nil : Int(v)
    }

    struct Reader {
        let b: [UInt8]
        let offsets: [Int]
        let refSize: Int
        let limit: Int

        func object(_ index: Int, depth: Int) -> PlistValue? {
            guard index >= 0, index < offsets.count, depth < 64 else { return nil }
            let at = offsets[index]
            let marker = b[at]
            let high = marker >> 4, low = Int(marker & 0x0F)
            // Length: in the low nibble, or a following int when it's 0xF.
            func length() -> (Int, Int)? {
                if low != 0xF { return (low, at + 1) }
                guard at + 1 < limit, b[at + 1] >> 4 == 0x1 else { return nil }
                let size = 1 << Int(b[at + 1] & 0x0F)
                guard let n = BinaryPlist.uint(b, at + 2, size) else { return nil }
                return (n, at + 2 + size)
            }
            switch high {
            case 0x0:
                switch marker { case 0x08: return .bool(false); case 0x09: return .bool(true); default: return .null }
            case 0x1:
                let size = 1 << low
                guard at + 1 + size <= limit else { return nil }
                var v: UInt64 = 0
                for i in 0..<size { v = v << 8 | UInt64(b[at + 1 + i]) }
                return .int(Int64(bitPattern: v))
            case 0x2:
                let size = 1 << low
                guard size == 4 || size == 8, at + 1 + size <= limit else { return nil }
                var v: UInt64 = 0
                for i in 0..<size { v = v << 8 | UInt64(b[at + 1 + i]) }
                return .real(size == 4 ? Double(Float(bitPattern: UInt32(v))) : Double(bitPattern: v))
            case 0x3:
                guard at + 9 <= limit, let raw = bits(at + 1) else { return nil }
                return .date(Double(bitPattern: raw))
            case 0x4:
                guard let (n, start) = length(), start + n <= limit else { return nil }
                return .data(Data(b[start..<(start + n)]))
            case 0x5:
                guard let (n, start) = length(), start + n <= limit else { return nil }
                return .string(String(decoding: b[start..<(start + n)], as: UTF8.self))
            case 0x6:
                guard let (n, start) = length(), start + 2 * n <= limit else { return nil }
                var units: [UInt16] = []
                for i in 0..<n { units.append(UInt16(b[start + 2 * i]) << 8 | UInt16(b[start + 2 * i + 1])) }
                return .string(String(decoding: units, as: UTF16.self))
            case 0x8:
                guard at + 2 + low <= limit, let v = BinaryPlist.uint(b, at + 1, low + 1) else { return nil }
                return .uid(v)
            case 0xA, 0xC:
                guard let (n, start) = length(), start + n * refSize <= limit else { return nil }
                var items: [PlistValue] = []
                for i in 0..<n {
                    guard let r = BinaryPlist.uint(b, start + i * refSize, refSize), let v = object(r, depth: depth + 1) else { return nil }
                    items.append(v)
                }
                return .array(items)
            case 0xD:
                guard let (n, start) = length(), start + 2 * n * refSize <= limit else { return nil }
                var d: [String: PlistValue] = [:]
                for i in 0..<n {
                    guard let kr = BinaryPlist.uint(b, start + i * refSize, refSize),
                          let vr = BinaryPlist.uint(b, start + (n + i) * refSize, refSize),
                          let k = object(kr, depth: depth + 1)?.string, let v = object(vr, depth: depth + 1) else { return nil }
                    d[k] = v
                }
                return .dict(d)
            default:
                return nil
            }
        }

        func bits(_ at: Int) -> UInt64? {
            guard at + 8 <= limit else { return nil }
            var v: UInt64 = 0
            for i in 0..<8 { v = v << 8 | UInt64(b[at + i]) }
            return v
        }
    }
}

/// An NSKeyedArchiver archive: objects that point at each other by UID.
struct KeyedArchive {
    let objects: [PlistValue]
    let root: PlistValue

    init?(_ data: Data) {
        guard let top = BinaryPlist.parse(data), top["$archiver"]?.string == "NSKeyedArchiver",
              let objs = top["$objects"]?.array, case .uid(let r)? = top["$top"]?["root"], r < objs.count else { return nil }
        objects = objs
        root = objs[r]
    }

    /// A value with its UID followed; "$null" is nil.
    func resolve(_ v: PlistValue?) -> PlistValue? {
        guard var v else { return nil }
        if case .uid(let i) = v {
            guard i < objects.count else { return nil }
            v = objects[i]
        }
        if v.string == "$null" { return nil }
        return v
    }

    func className(_ v: PlistValue?) -> String? { resolve(resolve(v)?["$class"])?["$classname"]?.string }

    func string(_ v: PlistValue?) -> String? {
        guard let o = resolve(v) else { return nil }
        if let s = o.string { return s }
        if let s = resolve(o["NS.string"])?.string { return s }   // NSMutableString
        return nil
    }

    /// An NSURL: its relative string against its base, if any.
    func url(_ v: PlistValue?) -> String? {
        guard let o = resolve(v) else { return nil }
        if let s = o.string { return s }
        guard let rel = string(o["NS.relative"]) else { return nil }
        if let base = url(o["NS.base"]), let u = URL(string: rel, relativeTo: URL(string: base)) { return u.absoluteString }
        return rel
    }
}

/// A rich link preview, as Messages stores it on a message whose balloon_bundle_id is
/// com.apple.messages.URLBalloonProvider: payload_data is an NSKeyedArchiver archive of a
/// RichLink holding LPLinkMetadata. Its image and icon aren't inside it: each names the index
/// of one of the message's .pluginPayloadAttachment files.
public struct LinkPreview: Equatable {
    public static let balloonBundleID = "com.apple.messages.URLBalloonProvider"

    public var url: String
    public var title: String?
    public var site: String?
    public var summary: String?
    public var imageIndex: Int?
    public var iconIndex: Int?

    public init(url: String, title: String? = nil, site: String? = nil, summary: String? = nil, imageIndex: Int? = nil, iconIndex: Int? = nil) {
        self.url = url; self.title = title; self.site = site; self.summary = summary; self.imageIndex = imageIndex; self.iconIndex = iconIndex
    }

    /// nil for a placeholder (Messages still fetching), an archive without a URL, or anything
    /// that isn't an archive of a RichLink.
    public static func decode(_ payload: Data?) -> LinkPreview? {
        guard let payload, let a = KeyedArchive(payload), a.className(a.root) == "RichLink" else { return nil }
        guard let meta = a.resolve(a.root["richLinkMetadata"]), meta.dict != nil,
              let url = a.url(meta["URL"]) ?? a.url(meta["originalURL"]), !url.isEmpty else { return nil }
        func text(_ k: String) -> String? {
            guard let s = a.string(meta[k])?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return s
        }
        func index(_ k: String) -> Int? {
            guard let o = a.resolve(meta[k]), let i = a.resolve(o["richLinkImageAttachmentSubstituteIndex"])?.int, i >= 0 else { return nil }
            return Int(i)
        }
        var site = text("siteName")
        if site == nil, let host = URL(string: url)?.host {
            site = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        return LinkPreview(url: url, title: text("title"), site: site, summary: text("summary"),
                           imageIndex: index("image"), iconIndex: index("icon"))
    }
}
