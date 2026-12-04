import Foundation

/// chat.db stores times as nanoseconds since 2001-01-01 UTC (older rows: seconds).
public enum AppleTime {
    public static let referenceOffset: TimeInterval = 978_307_200 // 2001-01-01 in Unix time

    public static func date(fromChatDB value: Int64?) -> Date? {
        guard let v = value, v > 0 else { return nil }
        // Rows from before High Sierra hold seconds, not nanoseconds.
        let seconds: Double = v > 100_000_000_000 ? Double(v) / 1e9 : Double(v)
        return Date(timeIntervalSince1970: seconds + referenceOffset)
    }

    public static func chatDBValue(from date: Date) -> Int64 {
        Int64(((date.timeIntervalSince1970 - referenceOffset) * 1e9).rounded())
    }

    /// Seconds since 2001 (as used in message_summary_info edit entries).
    public static func date(fromReferenceSeconds s: Double) -> Date {
        Date(timeIntervalSince1970: s + referenceOffset)
    }

    public static var nowChatDB: Int64 { chatDBValue(from: Date()) }

    public static func iso(_ date: Date?) -> String? {
        guard let date else { return nil }
        return ISO.format(date)
    }

    public static func iso(chatDB value: Int64?) -> String? { iso(date(fromChatDB: value)) }

    public static func parseISO(_ s: String) -> Date? { ISO.parse(s) }
}

/// Fixed-format ISO 8601 with milliseconds, UTC: 2026-12-04T22:16:03.120Z
enum ISO {
    static func format(_ date: Date) -> String {
        let totalMs = Int64((date.timeIntervalSince1970 * 1000).rounded())
        var secs = totalMs / 1000
        var ms = Int(totalMs % 1000)
        if ms < 0 { ms += 1000; secs -= 1 }
        var days = secs / 86400
        var rem = secs % 86400
        if rem < 0 { rem += 86400; days -= 1 }
        let (y, m, d) = civil(fromDays: days)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ", y, m, d, Int(rem / 3600), Int(rem % 3600 / 60), Int(rem % 60), min(ms, 999))
    }

    static func parse(_ s: String) -> Date? {
        // Accepts YYYY-MM-DDTHH:MM:SS[.fff][Z|±HH:MM]
        let u = Array(s.utf8)
        func num(_ a: Int, _ n: Int) -> Int? {
            guard a + n <= u.count else { return nil }
            var v = 0
            for i in a..<a + n {
                let c = u[i]
                guard c >= 48 && c <= 57 else { return nil }
                v = v * 10 + Int(c - 48)
            }
            return v
        }
        guard u.count >= 19, let y = num(0, 4), let mo = num(5, 2), let d = num(8, 2),
              let h = num(11, 2), let mi = num(14, 2), let se = num(17, 2) else { return nil }
        var i = 19
        var frac = 0.0
        if i < u.count, u[i] == UInt8(ascii: ".") {
            i += 1
            var scale = 0.1
            while i < u.count, u[i] >= 48, u[i] <= 57 {
                frac += Double(u[i] - 48) * scale
                scale /= 10
                i += 1
            }
        }
        var offset = 0
        if i < u.count, u[i] == UInt8(ascii: "+") || u[i] == UInt8(ascii: "-") {
            let sign = u[i] == UInt8(ascii: "-") ? -1 : 1
            guard let oh = num(i + 1, 2) else { return nil }
            let om = num(i + 4, 2) ?? num(i + 3, 2) ?? 0
            offset = sign * (oh * 3600 + om * 60)
        }
        let days = daysFromCivil(y, mo, d)
        let secs = Double(days * 86400 + h * 3600 + mi * 60 + se - offset) + frac
        return Date(timeIntervalSince1970: secs)
    }

    // Howard Hinnant's civil date algorithms.
    static func civil(fromDays z0: Int64) -> (Int, Int, Int) {
        let z = z0 + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        return (Int(m <= 2 ? y + 1 : y), Int(m), Int(d))
    }

    static func daysFromCivil(_ y0: Int, _ m: Int, _ d: Int) -> Int {
        let y = m <= 2 ? y0 - 1 : y0
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}
