import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Remembers each write's client_id for a day with its first result, so a retry after a dropped
/// connection (a new serve process) answers the same instead of sending twice. One small JSON
/// file, guarded by flock so concurrent serve and mcp processes agree.
public final class ClientIDStore {
    public let path: String
    public static let ttl: TimeInterval = 86_400
    /// A pending entry older than this belongs to a process that died mid-write.
    public static let pendingTTL: TimeInterval = 120
    var now: () -> Date

    public init(path: String, now: @escaping () -> Date = Date.init) {
        self.path = path
        self.now = now
    }

    public enum Claim: Equatable {
        case fresh                 // first time: go ahead
        case done(JSON)            // answered before: reply with this
        case pending               // another request with this id is still running
    }

    private func withLock<T>(_ body: (inout [String: (Date, String, JSON?)]) throws -> T) throws -> T {
        let dir = (path as NSString).deletingLastPathComponent
        try BanterPaths.ensureDirectory(dir, mode: 0o700)
        let fd = open(path + ".lock", O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw BanterError("internal", "can't open client id lock") }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }
        var entries: [String: (Date, String, JSON?)] = [:]
        if let data = FileManager.default.contents(atPath: path), let j = try? JSON.parse(data), let obj = j.object {
            for (k, v) in obj {
                guard let at = v["at"]?.int, let state = v["state"]?.string else { continue }
                entries[k] = (Date(timeIntervalSince1970: Double(at)), state, v["result"])
            }
        }
        let t = now()
        entries = entries.filter { t.timeIntervalSince($0.value.0) < Self.ttl && ($0.value.1 != "pending" || t.timeIntervalSince($0.value.0) < Self.pendingTTL) }
        let before = entries.count
        let result = try body(&entries)
        _ = before
        let out = JSON.object(entries.sorted { $0.key < $1.key }.map { k, v in
            var o: [(String, JSON)] = [("at", .int(Int64(v.0.timeIntervalSince1970))), ("state", .string(v.1))]
            if let r = v.2 { o.append(("result", r)) }
            return (k, .object(o))
        })
        let tmp = path + ".tmp\(getpid())"
        _ = FileManager.default.createFile(atPath: tmp, contents: Data(out.serialized().utf8), attributes: [.posixPermissions: 0o600])
        _ = rename(tmp, path)
        return result
    }

    public func claim(_ id: String) throws -> Claim {
        try withLock { entries in
            if let e = entries[id] {
                if e.1 == "done", let r = e.2 { return .done(r) }
                return .pending
            }
            entries[id] = (now(), "pending", nil)
            return .fresh
        }
    }

    /// Records the answer. Errors that mean nothing was sent (agent down, bad request) release
    /// the id so a retry can try again; anything that may have reached Messages is kept.
    public func finish(_ id: String, result: JSON?) throws {
        try withLock { entries in
            if let r = result {
                entries[id] = (now(), "done", r)
            } else {
                entries.removeValue(forKey: id)
            }
        }
    }

    public func wait(_ id: String, timeout: TimeInterval) throws -> JSON? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let state: JSON?? = try withLock { entries in
                guard let e = entries[id] else { return .some(nil) }
                return e.1 == "done" ? .some(e.2) : nil
            }
            if let s = state { return s }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return nil
    }
}
