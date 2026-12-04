import Foundation

// Apple's NSArchiver "typedstream" format, which chat.db uses for message.attributedBody and for
// the text of each edit in message_summary_info. Layout, as written by the old typedstream.c:
//
//   header:  04 0B "streamtyped" 81 E8 03    (version 4, signature, system version 1000)
//   then a sequence of groups. A group is a type-encoding string ("@", "iI", "+", …) followed by
//   one value per type character.
//
// Integers: a byte in -110…127 stands for itself; 0x81 is followed by an int16, 0x82 by an int32,
// 0x83 introduces a raw float or double. 0x84 starts something new, 0x85 is nil, 0x86 ends an
// object. Any other integer in a label position is a back-reference: label + 110 indexes a table.
//
// Two tables: shared strings (type encodings and class names) and labels, shared by objects,
// classes and C strings (an object takes its label before its class is read). A C string ("*")
// is 0x84 and a shared string, which takes the next label, or a label back to an earlier one;
// NSNumber and NSValue archive their objCType this way.

public final class TSClass {
    public let name: String
    public let version: Int64
    public internal(set) var superclass: TSClass?
    init(name: String, version: Int64) { self.name = name; self.version = version }

    public var chain: [String] {
        var out: [String] = []
        var c: TSClass? = self
        while let x = c { out.append(x.name); c = x.superclass }
        return out
    }
}

public final class TSObject {
    public internal(set) var cls: TSClass?
    public internal(set) var groups: [[TSValue]] = []
    public var className: String { cls?.name ?? "" }

    public func isKind(of name: String) -> Bool { cls?.chain.contains(name) ?? false }

    /// All values in order, flattened across groups.
    public var values: [TSValue] { groups.flatMap { $0 } }
}

public indirect enum TSValue {
    case int(Int64)
    case double(Double)
    case bytes(Data)            // "+" (NSString's UTF-8) and byte arrays
    case cString(String?)       // "*" C strings, "%" and ":" shared strings
    case object(TSObject?)
    case classRef(TSClass?)
    case array([TSValue])

    public var intValue: Int64? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int64(d)
        default: return nil
        }
    }

    public var objectValue: TSObject? { if case .object(let o) = self { return o }; return nil }
}

public struct TypedStreamError: Error, CustomStringConvertible {
    public let offset: Int
    public let reason: String
    public var description: String { "typedstream at \(offset): \(reason)" }
}

public struct TypedStreamDecoder {
    static let tagInt16: UInt8 = 0x81
    static let tagInt32: UInt8 = 0x82
    static let tagFloat: UInt8 = 0x83
    static let tagNew: UInt8 = 0x84
    static let tagNil: UInt8 = 0x85
    static let tagEnd: UInt8 = 0x86
    static let labelBias: Int64 = 110 // label byte 0x92 (-110) is index 0

    private let b: [UInt8]
    private var i = 0
    private var strings: [[UInt8]] = []
    private enum Ref { case object(TSObject), cls(TSClass), cString([UInt8]) }
    private var refs: [Ref] = []
    private var depth = 0

    public init(_ data: Data) { b = [UInt8](data) }

    /// Decodes the whole stream into its top-level groups.
    public static func decode(_ data: Data) throws -> [[TSValue]] {
        var d = TypedStreamDecoder(data)
        return try d.decodeAll()
    }

    public mutating func decodeAll() throws -> [[TSValue]] {
        let version = try readInt()
        guard version == 4 || version == 3 else { throw fail("unsupported version \(version)") }
        let sigLen = try readInt()
        guard sigLen == 11, i + 11 <= b.count, String(decoding: b[i..<i + 11], as: UTF8.self) == "streamtyped" else {
            throw fail("missing streamtyped signature")
        }
        i += 11
        _ = try readInt() // system version
        var groups: [[TSValue]] = []
        while i < b.count {
            if b[i] == Self.tagEnd { i += 1; continue }
            groups.append(try readGroup())
        }
        return groups
    }

    private func fail(_ r: String) -> TypedStreamError { TypedStreamError(offset: i, reason: r) }

    private mutating func byte() throws -> UInt8 {
        guard i < b.count else { throw fail("unexpected end") }
        defer { i += 1 }
        return b[i]
    }

    private func peek() throws -> UInt8 {
        guard i < b.count else { throw fail("unexpected end") }
        return b[i]
    }

    private mutating func readLE(_ n: Int) throws -> UInt64 {
        guard i + n <= b.count else { throw fail("unexpected end") }
        var v: UInt64 = 0
        for k in 0..<n { v |= UInt64(b[i + k]) << (8 * UInt64(k)) }
        i += n
        return v
    }

    mutating func readInt() throws -> Int64 {
        let c = try byte()
        switch c {
        case Self.tagInt16: return Int64(Int16(bitPattern: UInt16(try readLE(2))))
        case Self.tagInt32: return Int64(Int32(bitPattern: UInt32(try readLE(4))))
        case Self.tagFloat, Self.tagNew, Self.tagNil, Self.tagEnd: throw fail("expected integer, found tag \(c)")
        default: return Int64(Int8(bitPattern: c))
        }
    }

    /// Unsigned values: a lone byte is read as unsigned, which tolerates writers that store
    /// 128…255 in one byte.
    mutating func readUInt() throws -> Int64 {
        let c = try peek()
        if c == Self.tagInt16 || c == Self.tagInt32 {
            let v = try readInt()
            if c == Self.tagInt16 { return Int64(UInt16(truncatingIfNeeded: v)) }
            return Int64(UInt32(truncatingIfNeeded: v))
        }
        i += 1
        return Int64(c)
    }

    private mutating func readSharedString() throws -> [UInt8]? {
        let c = try peek()
        if c == Self.tagNil { i += 1; return nil }
        if c == Self.tagNew {
            i += 1
            let len = Int(try readUInt())
            guard len >= 0, i + len <= b.count else { throw fail("string runs past end") }
            let s = Array(b[i..<i + len])
            i += len
            strings.append(s)
            return s
        }
        let idx = Int(try readInt() + Self.labelBias)
        guard idx >= 0, idx < strings.count else { throw fail("bad string reference \(idx)") }
        return strings[idx]
    }

    private mutating func readCString() throws -> [UInt8]? {
        let c = try peek()
        if c == Self.tagNil { i += 1; return nil }
        if c == Self.tagNew {
            i += 1
            let s = try readSharedString() ?? []
            refs.append(.cString(s))
            return s
        }
        let idx = Int(try readInt() + Self.labelBias)
        guard idx >= 0, idx < refs.count, case .cString(let s) = refs[idx] else { throw fail("bad C string reference \(idx)") }
        return s
    }

    private mutating func readClass() throws -> TSClass? {
        let c = try peek()
        if c == Self.tagNil { i += 1; return nil }
        if c == Self.tagNew {
            i += 1
            guard let nameBytes = try readSharedString() else { throw fail("class without name") }
            let version = try readInt()
            let cls = TSClass(name: String(decoding: nameBytes, as: UTF8.self), version: version)
            refs.append(.cls(cls))
            cls.superclass = try readClass()
            return cls
        }
        let idx = Int(try readInt() + Self.labelBias)
        guard idx >= 0, idx < refs.count, case .cls(let cls) = refs[idx] else { throw fail("bad class reference \(idx)") }
        return cls
    }

    private mutating func readObject() throws -> TSObject? {
        let c = try peek()
        if c == Self.tagNil { i += 1; return nil }
        if c == Self.tagNew {
            i += 1
            depth += 1
            defer { depth -= 1 }
            guard depth < 64 else { throw fail("objects nested too deeply") }
            let obj = TSObject()
            refs.append(.object(obj))
            obj.cls = try readClass()
            while try peek() != Self.tagEnd {
                obj.groups.append(try readGroup())
            }
            i += 1 // end of object
            return obj
        }
        let idx = Int(try readInt() + Self.labelBias)
        guard idx >= 0, idx < refs.count else { throw fail("bad object reference \(idx)") }
        switch refs[idx] {
        case .object(let o): return o
        case .cls: throw fail("object reference points at a class")
        case .cString: throw fail("object reference points at a C string")
        }
    }

    private mutating func readGroup() throws -> [TSValue] {
        guard let enc = try readSharedString() else { throw fail("group without a type") }
        var p = 0
        var values: [TSValue] = []
        while p < enc.count {
            values.append(try readValue(enc, &p))
        }
        return values
    }

    private mutating func readValue(_ enc: [UInt8], _ p: inout Int) throws -> TSValue {
        let t = enc[p]
        p += 1
        switch t {
        case UInt8(ascii: "@"):
            return .object(try readObject())
        case UInt8(ascii: "#"):
            return .classRef(try readClass())
        case UInt8(ascii: "+"):
            let len = Int(try readUInt())
            guard len >= 0, i + len <= b.count else { throw fail("bytes run past end") }
            defer { i += len }
            return .bytes(Data(b[i..<i + len]))
        case UInt8(ascii: "*"):
            return .cString(try readCString().map { String(decoding: $0, as: UTF8.self) })
        case UInt8(ascii: "%"), UInt8(ascii: ":"):
            return .cString(try readSharedString().map { String(decoding: $0, as: UTF8.self) })
        case UInt8(ascii: "c"), UInt8(ascii: "s"), UInt8(ascii: "i"), UInt8(ascii: "l"), UInt8(ascii: "q"), UInt8(ascii: "B"):
            return .int(try readInt())
        case UInt8(ascii: "C"), UInt8(ascii: "S"), UInt8(ascii: "I"), UInt8(ascii: "L"), UInt8(ascii: "Q"):
            return .int(try readUInt())
        case UInt8(ascii: "f"):
            if try peek() == Self.tagFloat {
                i += 1
                return .double(Double(Float(bitPattern: UInt32(try readLE(4)))))
            }
            return .double(Double(try readInt()))
        case UInt8(ascii: "d"):
            if try peek() == Self.tagFloat {
                i += 1
                return .double(Double(bitPattern: try readLE(8)))
            }
            return .double(Double(try readInt()))
        case UInt8(ascii: "["):
            var n = 0
            while p < enc.count, enc[p] >= 48, enc[p] <= 57 { n = n * 10 + Int(enc[p] - 48); p += 1 }
            guard p < enc.count else { throw fail("bad array type") }
            let elem = enc[p]
            if elem == UInt8(ascii: "c") || elem == UInt8(ascii: "C") {
                p += 1
                guard p < enc.count, enc[p] == UInt8(ascii: "]") else { throw fail("bad array type") }
                p += 1
                guard i + n <= b.count else { throw fail("array runs past end") }
                defer { i += n }
                return .bytes(Data(b[i..<i + n]))
            }
            let start = p
            var items: [TSValue] = []
            for _ in 0..<n {
                p = start
                items.append(try readValue(enc, &p))
            }
            if n == 0 { _ = try skipType(enc, &p) }
            guard p < enc.count, enc[p] == UInt8(ascii: "]") else { throw fail("bad array type") }
            p += 1
            return .array(items)
        case UInt8(ascii: "{"):
            while p < enc.count, enc[p] != UInt8(ascii: "=") && enc[p] != UInt8(ascii: "}") { p += 1 }
            if p < enc.count, enc[p] == UInt8(ascii: "=") { p += 1 }
            var fields: [TSValue] = []
            while p < enc.count, enc[p] != UInt8(ascii: "}") {
                fields.append(try readValue(enc, &p))
            }
            p += 1
            return .array(fields)
        default:
            throw fail("unsupported type \(Character(Unicode.Scalar(t)))")
        }
    }

    private func skipType(_ enc: [UInt8], _ p: inout Int) throws -> Bool {
        guard p < enc.count else { return false }
        let t = enc[p]
        p += 1
        if t == UInt8(ascii: "[") {
            while p < enc.count, enc[p] != UInt8(ascii: "]") { p += 1 }
        } else if t == UInt8(ascii: "{") {
            var level = 1
            while p < enc.count, level > 0 {
                if enc[p] == UInt8(ascii: "{") { level += 1 }
                if enc[p] == UInt8(ascii: "}") { level -= 1 }
                p += 1
            }
        }
        return true
    }
}

// MARK: - Encoder (used to build fixtures; mirrors what Messages writes)

public final class TSOutObject {
    public let classChain: [(String, Int64)]
    public var groups: [(String, [TSOut])]
    public init(_ classChain: [(String, Int64)], _ groups: [(String, [TSOut])] = []) {
        self.classChain = classChain
        self.groups = groups
    }
}

public indirect enum TSOut {
    case int(Int64)
    case bytes(Data)
    case cString(String)
    case object(TSOutObject?)
    case double(Double)
}

public final class TypedStreamEncoder {
    private var out: [UInt8] = []
    private var strings: [String: Int] = [:]
    private var classes: [String: Int] = [:]
    private var objects: [ObjectIdentifier: Int] = [:]
    private var nextLabel = 0

    public init() {
        writeInt(4)
        writeInt(11)
        out += Array("streamtyped".utf8)
        writeInt(1000)
    }

    public func writeInt(_ v: Int64) {
        if v >= -110 && v <= 127 {
            out.append(UInt8(bitPattern: Int8(v)))
        } else if v >= Int64(Int16.min) && v <= Int64(Int16.max) {
            out.append(0x81)
            let u = UInt16(bitPattern: Int16(v))
            out += [UInt8(u & 0xff), UInt8(u >> 8)]
        } else {
            out.append(0x82)
            let u = UInt32(bitPattern: Int32(truncatingIfNeeded: v))
            out += [UInt8(u & 0xff), UInt8((u >> 8) & 0xff), UInt8((u >> 16) & 0xff), UInt8(u >> 24)]
        }
    }

    private func writeShared(_ s: String) {
        if let idx = strings[s] {
            writeInt(Int64(idx) - 110)
            return
        }
        out.append(0x84)
        let bytes = Array(s.utf8)
        writeInt(Int64(bytes.count))
        out += bytes
        strings[s] = strings.count
    }

    private func writeClass(_ chain: ArraySlice<(String, Int64)>) {
        guard let (name, version) = chain.first else { out.append(0x85); return }
        if let label = classes[name] {
            writeInt(Int64(label) - 110)
            return
        }
        out.append(0x84)
        writeShared(name)
        writeInt(version)
        classes[name] = nextLabel
        nextLabel += 1
        writeClass(chain.dropFirst())
    }

    private func writeObject(_ obj: TSOutObject?) {
        guard let obj else { out.append(0x85); return }
        if let label = objects[ObjectIdentifier(obj)] {
            writeInt(Int64(label) - 110)
            return
        }
        out.append(0x84)
        objects[ObjectIdentifier(obj)] = nextLabel
        nextLabel += 1
        writeClass(obj.classChain[...])
        for (type, values) in obj.groups { writeGroup(type, values) }
        out.append(0x86)
    }

    public func writeGroup(_ type: String, _ values: [TSOut]) {
        writeShared(type)
        for v in values {
            switch v {
            case .int(let i): writeInt(i)
            case .bytes(let d):
                writeInt(Int64(d.count))
                out += [UInt8](d)
            case .cString(let s):
                // A C string ("*"): new, then its text as a shared string; it takes a label.
                out.append(0x84)
                writeShared(s)
                nextLabel += 1
            case .object(let o): writeObject(o)
            case .double(let d):
                out.append(0x83)
                let bits = d.bitPattern
                for k in 0..<8 { out.append(UInt8((bits >> (UInt64(k) * 8)) & 0xff)) }
            }
        }
    }

    public var data: Data { Data(out) }
}
