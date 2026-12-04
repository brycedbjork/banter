import Foundation

/// The text and per-run attributes of an archived NSAttributedString.
public struct AttributedBody: Equatable {
    public struct Run: Equatable {
        public var location: Int          // UTF-16 offset into text
        public var length: Int            // UTF-16 length
        public var attributes: [String: AttributeValue]
    }

    public enum AttributeValue: Equatable {
        case string(String)
        case number(Int64)
        case other
    }

    public var text: String
    public var runs: [Run]

    public static let partKey = "__kIMMessagePartAttributeName"
    public static let fileKey = "__kIMFileTransferGUIDAttributeName"
    public static let mentionKey = "__kIMMentionConfirmedMention"
    public static let linkKey = "__kIMLinkAttributeName"
    public static let objectReplacement: Character = "\u{FFFC}"

    /// Decodes attributedBody. Returns nil for anything that isn't an archived attributed string.
    public static func decode(_ data: Data) -> AttributedBody? {
        guard let groups = try? TypedStreamDecoder.decode(data) else {
            return nil
        }
        for g in groups {
            for v in g {
                if let obj = v.objectValue, obj.isKind(of: "NSAttributedString") {
                    return from(obj)
                }
            }
        }
        return nil
    }

    static func from(_ obj: TSObject) -> AttributedBody? {
        var text: String?
        var runs: [Run] = []
        var dictsByID: [Int64: [String: AttributeValue]] = [:]
        var pendingRunID: Int64?
        var location = 0
        for group in obj.groups {
            if text == nil {
                if let s = group.first?.objectValue.flatMap(stringValue) {
                    text = s
                    continue
                }
                if case .bytes(let d)? = group.first {
                    text = String(decoding: d, as: UTF8.self)
                    continue
                }
            }
            if group.count == 2, let id = group[0].intValue, let len = group[1].intValue {
                let r = Run(location: location, length: Int(len), attributes: dictsByID[id] ?? [:])
                runs.append(r)
                location += Int(len)
                pendingRunID = id
                continue
            }
            if group.count == 1, let dictObj = group[0].objectValue, dictObj.isKind(of: "NSDictionary") {
                let attrs = dictionary(dictObj)
                if let id = pendingRunID { dictsByID[id] = attrs }
                if !runs.isEmpty { runs[runs.count - 1].attributes = attrs }
                pendingRunID = nil
            }
        }
        guard let text else { return nil }
        return AttributedBody(text: text, runs: runs)
    }

    static func stringValue(_ obj: TSObject) -> String? {
        if obj.isKind(of: "NSString") || obj.isKind(of: "NSMutableString") {
            for v in obj.values {
                if case .bytes(let d) = v { return String(decoding: d, as: UTF8.self) }
                if let inner = v.objectValue, let s = stringValue(inner) { return s }
            }
            return ""
        }
        return nil
    }

    /// The first string found anywhere inside an object (NSURL keeps its string a level down).
    static func anyString(_ obj: TSObject, depth: Int = 0) -> String? {
        if let s = stringValue(obj) { return s }
        guard depth < 6 else { return nil }
        for v in obj.values {
            if let inner = v.objectValue, let s = anyString(inner, depth: depth + 1) { return s }
        }
        return nil
    }

    static func numberValue(_ obj: TSObject) -> Int64? {
        guard obj.isKind(of: "NSNumber") || obj.isKind(of: "NSValue") else { return nil }
        for v in obj.values { if let i = v.intValue { return i } }
        return nil
    }

    static func dictionary(_ obj: TSObject) -> [String: AttributeValue] {
        var out: [String: AttributeValue] = [:]
        let objects = obj.values.compactMap { v -> TSObject?? in
            if case .object(let o) = v { return .some(o) }
            return nil
        }
        var k = 0
        while k + 1 < objects.count {
            if let keyObj = objects[k], let key = stringValue(keyObj) {
                if let valObj = objects[k + 1] {
                    if let n = numberValue(valObj) {
                        out[key] = .number(n)
                    } else if let s = anyString(valObj) {
                        out[key] = .string(s)
                    } else {
                        out[key] = .other
                    }
                } else {
                    out[key] = .other
                }
            }
            k += 2
        }
        return out
    }

    // MARK: parts

    public struct Part: Equatable {
        public var index: Int
        public var text: String           // object replacement characters removed
        public var attachmentGUID: String?
        public var mentions: [(handle: String, offset: Int, length: Int)]
        public var links: [(url: String, offset: Int, length: Int)]

        public static func == (a: Part, b: Part) -> Bool {
            a.index == b.index && a.text == b.text && a.attachmentGUID == b.attachmentGUID
                && a.mentions.map { "\($0.handle)|\($0.offset)|\($0.length)" } == b.mentions.map { "\($0.handle)|\($0.offset)|\($0.length)" }
                && a.links.map { "\($0.url)|\($0.offset)|\($0.length)" } == b.links.map { "\($0.url)|\($0.offset)|\($0.length)" }
        }
    }

    /// Splits the body into message parts by __kIMMessagePartAttributeName. Attachment runs
    /// (an object replacement character carrying a file transfer GUID) become their own parts.
    public var parts: [Part] {
        let utf16 = Array(text.utf16)
        var byIndex: [Int: Part] = [:]
        var order: [Int] = []
        let effectiveRuns = runs.isEmpty ? [Run(location: 0, length: utf16.count, attributes: [:])] : runs
        for run in effectiveRuns {
            let lo = min(max(run.location, 0), utf16.count)
            let hi = min(lo + max(run.length, 0), utf16.count)
            let slice = String(decoding: utf16[lo..<hi], as: UTF16.self)
            var idx = 0
            if case .number(let n)? = run.attributes[Self.partKey] { idx = Int(n) }
            if case .string(let guid)? = run.attributes[Self.fileKey] {
                if byIndex[idx] == nil { order.append(idx) }
                var p = byIndex[idx] ?? Part(index: idx, text: "", attachmentGUID: nil, mentions: [], links: [])
                p.attachmentGUID = guid
                byIndex[idx] = p
                continue
            }
            if byIndex[idx] == nil { order.append(idx) }
            var p = byIndex[idx] ?? Part(index: idx, text: "", attachmentGUID: nil, mentions: [], links: [])
            let cleaned = slice.replacingOccurrences(of: String(Self.objectReplacement), with: "")
            let offset = p.text.utf16.count
            let len = cleaned.utf16.count
            if case .string(let h)? = run.attributes[Self.mentionKey], len > 0 {
                p.mentions.append((h, offset, len))
            }
            if case .string(let u)? = run.attributes[Self.linkKey], len > 0 {
                p.links.append((u, offset, len))
            }
            p.text += cleaned
            byIndex[idx] = p
        }
        return order.compactMap { byIndex[$0] }.sorted { $0.index < $1.index }
    }

    /// The visible text: every text part, joined, without attachment placeholders.
    public var plainText: String {
        text.replacingOccurrences(of: String(Self.objectReplacement), with: "")
    }
}

// MARK: - Building attributed bodies (fixtures and tests)

public enum AttributedBodyBuilder {
    public enum Attr {
        case part(Int)
        case file(String)
        case mention(String)
        case link(String)
    }

    static func nsString(_ s: String) -> TSOutObject {
        TSOutObject([("NSString", 1), ("NSObject", 0)], [("+", [.bytes(Data(s.utf8))])])
    }

    static func nsNumber(_ n: Int64) -> TSOutObject {
        TSOutObject([("NSNumber", 0), ("NSValue", 0), ("NSObject", 0)], [("*", [.cString("q")]), ("q", [.int(n)])])
    }

    /// Archives runs the way Messages does: the string, then for each run an "iI" group
    /// (attribute-dictionary id, UTF-16 length) and the dictionary, shared when repeated.
    public static func archive(_ runs: [(String, [Attr])]) -> Data {
        let enc = TypedStreamEncoder()
        let full = runs.map { $0.0 }.joined()
        let root = TSOutObject([("NSAttributedString", 0), ("NSObject", 0)])
        root.groups.append(("@", [.object(nsString(full))]))
        var dicts: [String: (Int64, TSOutObject)] = [:]
        // Keys are shared NSString objects, as in real archives.
        var keyObjects: [String: TSOutObject] = [:]
        func key(_ k: String) -> TSOutObject {
            if let o = keyObjects[k] { return o }
            let o = nsString(k)
            keyObjects[k] = o
            return o
        }
        for (text, attrs) in runs {
            var pairs: [(String, TSOutObject)] = []
            for a in attrs {
                switch a {
                case .part(let n): pairs.append((AttributedBody.partKey, nsNumber(Int64(n))))
                case .file(let g): pairs.append((AttributedBody.fileKey, nsString(g)))
                case .mention(let h): pairs.append((AttributedBody.mentionKey, nsString(h)))
                case .link(let u):
                    let url = TSOutObject([("NSURL", 0), ("NSObject", 0)], [("c", [.int(0)]), ("@", [.object(nsString(u))])])
                    pairs.append((AttributedBody.linkKey, url))
                }
            }
            let signature = pairs.map { "\($0.0)=\(describe($0.1))" }.joined(separator: ";")
            let len = Int64(text.utf16.count)
            if let (id, dict) = dicts[signature] {
                root.groups.append(("iI", [.int(id), .int(len)]))
                root.groups.append(("@", [.object(dict)]))
            } else {
                let id = Int64(dicts.count + 1)
                var groups: [(String, [TSOut])] = [("i", [.int(Int64(pairs.count))])]
                for (k, v) in pairs {
                    groups.append(("@", [.object(key(k))]))
                    groups.append(("@", [.object(v)]))
                }
                let dict = TSOutObject([("NSDictionary", 0), ("NSObject", 0)], groups)
                dicts[signature] = (id, dict)
                root.groups.append(("iI", [.int(id), .int(len)]))
                root.groups.append(("@", [.object(dict)]))
            }
        }
        enc.writeGroup("@", [.object(root)])
        return enc.data
    }

    private static func describe(_ o: TSOutObject) -> String {
        o.groups.map { g in g.1.map { v -> String in
            switch v {
            case .bytes(let d): return String(decoding: d, as: UTF8.self)
            case .int(let i): return String(i)
            case .cString(let s): return s
            case .object(let x): return x.map(describe) ?? "nil"
            case .double(let d): return String(d)
            }
        }.joined(separator: ",") }.joined(separator: "|")
    }

    /// A plain message: one text part.
    public static func plain(_ text: String) -> Data {
        archive([(text, [.part(0)])])
    }
}
