import Foundation

/// message.message_summary_info: a binary plist. Banter reads two keys:
///   ec  — edit history per part: { "0": [ { t: <typedstream>, d: <seconds since 2001> }, … ] },
///         oldest first; the last entry is the current text.
///   rp  — indexes of parts that were unsent (retracted). date_retracted is often 0, so this is
///         the reliable signal.
public struct SummaryInfo: Equatable {
    public struct Edit: Equatable {
        public var part: Int
        public var text: String
        public var at: Date?
    }

    /// Previous versions only (the current text is the message itself), oldest first.
    public var edits: [Edit]
    public var retractedParts: [Int]
    public var editedParts: [Int]

    public static let empty = SummaryInfo(edits: [], retractedParts: [], editedParts: [])

    public static func decode(_ data: Data?) -> SummaryInfo {
        guard let data, !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plist as? [String: Any] else { return .empty }
        var edits: [Edit] = []
        var editedParts: [Int] = []
        if let ec = dict["ec"] as? [String: Any] {
            for (k, v) in ec {
                guard let part = Int(k), let versions = v as? [Any] else { continue }
                editedParts.append(part)
                let decoded: [Edit] = versions.compactMap { item in
                    guard let e = item as? [String: Any] else { return nil }
                    var text = ""
                    if let t = e["t"] as? Data {
                        text = AttributedBody.decode(t)?.plainText ?? ""
                    } else if let s = e["t"] as? String {
                        text = s
                    }
                    var at: Date?
                    if let d = e["d"] as? Double { at = AppleTime.date(fromReferenceSeconds: d) }
                    else if let d = e["d"] as? Int { at = AppleTime.date(fromReferenceSeconds: Double(d)) }
                    else if let d = e["d"] as? NSNumber { at = AppleTime.date(fromReferenceSeconds: d.doubleValue) }
                    return Edit(part: part, text: text, at: at)
                }
                edits.append(contentsOf: decoded.dropLast())
            }
        }
        edits.sort { ($0.part, $0.at ?? .distantPast) < ($1.part, $1.at ?? .distantPast) }
        var retracted: [Int] = []
        if let rp = dict["rp"] as? [Any] {
            retracted = rp.compactMap { ($0 as? Int) ?? ($0 as? NSNumber)?.intValue }
        }
        return SummaryInfo(edits: edits, retractedParts: retracted.sorted(), editedParts: editedParts.sorted())
    }

    /// Builds a summary plist for fixtures.
    public static func encode(edits: [Int: [(String, Double)]] = [:], retracted: [Int] = []) -> Data {
        var dict: [String: Any] = ["amc": 1, "ust": true]
        if !edits.isEmpty {
            var ec: [String: Any] = [:]
            for (part, versions) in edits {
                ec[String(part)] = versions.map { ["t": AttributedBodyBuilder.plain($0.0), "d": $0.1] as [String: Any] }
            }
            dict["ec"] = ec
            dict["ep"] = Array(edits.keys).sorted()
        }
        if !retracted.isEmpty { dict["rp"] = retracted }
        return (try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)) ?? Data()
    }
}
