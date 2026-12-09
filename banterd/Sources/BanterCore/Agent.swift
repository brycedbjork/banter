import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// serve (and mcp) talk to agent over a Unix socket: one JSON request per line, one JSON reply
// per line. The folder is 0700 and the socket 0600, and agent refuses a peer whose uid isn't its
// own, so only the user's own processes can reach it.

enum UnixSocket {
    static func makeAddress(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < cap else { throw BanterError("internal", "socket path too long: \(path)") }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        return addr
    }

    static var streamType: Int32 {
        #if canImport(Darwin)
        return SOCK_STREAM
        #else
        return Int32(SOCK_STREAM.rawValue)
        #endif
    }

    static func connect(_ path: String, timeout: TimeInterval) throws -> Int32 {
        let fd = socket(AF_UNIX, streamType, 0)
        guard fd >= 0 else { throw BanterError("agent_down", "socket() failed") }
        var addr = try makeAddress(path)
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let r = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glue.connect(fd, $0, len) }
        }
        guard r == 0 else {
            close(fd)
            throw BanterError("agent_down", "banterd agent isn't running (no socket at \(path))")
        }
        setTimeout(fd, timeout)
        return fd
    }

    static func setTimeout(_ fd: Int32, _ seconds: TimeInterval) {
        var tv = timeval()
        tv.tv_sec = .init(seconds)
        tv.tv_usec = .init((seconds - floor(seconds)) * 1_000_000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { buf -> Bool in
            var off = 0
            while off < buf.count {
                let n = Glue.write(fd, buf.baseAddress! + off, buf.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }

    /// Reads one newline-terminated line (without the newline). nil on EOF, timeout or error.
    static func readLine(_ fd: Int32, max: Int = 64 << 20) -> Data? {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while out.count < max {
            let n = Glue.read(fd, &buf, buf.count)
            if n <= 0 { return out.isEmpty ? nil : out }
            if let nl = buf[0..<n].firstIndex(of: 0x0A) {
                out.append(contentsOf: buf[0..<nl])
                return out
            }
            out.append(contentsOf: buf[0..<n])
        }
        return nil
    }

    static func peerUID(_ fd: Int32) -> uid_t? {
        #if canImport(Darwin)
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
        #else
        // struct ucred: pid, uid, gid (Glibc hides it without _GNU_SOURCE). agent only runs on
        // macOS; this keeps the socket tests honest on Linux.
        var cred = [UInt32](repeating: 0, count: 3)
        var len = socklen_t(12)
        return getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &len) == 0 ? uid_t(cred[1]) : nil
        #endif
    }
}

/// libc calls whose Swift names clash with our own methods.
enum Glue {
    static func connect(_ fd: Int32, _ a: UnsafePointer<sockaddr>, _ l: socklen_t) -> Int32 {
        #if canImport(Darwin)
        return Darwin.connect(fd, a, l)
        #else
        return Glibc.connect(fd, a, l)
        #endif
    }
    static func write(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.write(fd, p, n)
        #else
        return Glibc.write(fd, p, n)
        #endif
    }
    static func read(_ fd: Int32, _ p: UnsafeMutableRawPointer, _ n: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.read(fd, p, n)
        #else
        return Glibc.read(fd, p, n)
        #endif
    }
}

/// serve's and mcp's side of the socket.
public final class AgentClient {
    public let path: String
    public init(path: String) { self.path = path }

    public var socketExists: Bool { FileManager.default.fileExists(atPath: path) }

    /// Sends one request and waits for its reply. Errors come back as BanterError with the
    /// protocol's kinds; a missing or silent agent is "agent_down".
    public func call(_ op: String, _ params: JSON = .object([]), timeout: TimeInterval = 20) throws -> JSON {
        let fd = try UnixSocket.connect(path, timeout: timeout)
        defer { close(fd) }
        let req = JSON.object([("op", .string(op)), ("params", params)])
        guard UnixSocket.writeAll(fd, Data((req.serialized() + "\n").utf8)) else {
            throw BanterError("agent_down", "banterd agent closed the socket")
        }
        guard let line = UnixSocket.readLine(fd) else {
            throw BanterError("agent_down", "banterd agent didn't answer")
        }
        let reply: JSON
        do { reply = try JSON.parse(line) } catch { throw BanterError("internal", "agent sent bad JSON: \(error)") }
        if let err = reply["error"] {
            var e = BanterError(err["kind"]?.string ?? "internal", err["message"]?.string ?? "agent error", reason: err["reason"]?.string,
                                extra: err["extra"]?.object ?? [])
            if e.kind == "unavailable", e.reason == nil { e.reason = "unknown" }
            throw e
        }
        return reply["result"] ?? .null
    }

    public func capabilities() -> [String: String] { status().caps }

    /// The capabilities, and the session as agent sees it (nil when agent is down).
    public func status() -> (caps: [String: String], session: JSON?) {
        guard let r = try? call("capabilities", timeout: 3), let caps = Capability.parse(r["capabilities"]) else {
            return (Capability.all("agent_down"), nil)
        }
        return (caps, r["session"])
    }
}

/// banterd agent: holds the Automation and Accessibility grants in the GUI session and does
/// exactly what serve asks, one UI action at a time. It never reads chat.db: serve verifies.
public final class AgentService {
    let sender: MessageSender
    let rich: RichActions
    let whatsApp: WhatsAppDriver
    let session: () -> SessionState
    let requestGrants: () -> Void
    let chatLists: ChatListReader?
    let sendQueue = DispatchQueue(label: "banterd.agent.send")

    /// requestGrants asks macOS for Automation and Accessibility as the agent itself, so the
    /// grants attach to banterd and not to the Terminal that runs `banterd grants`. Only that
    /// op prompts; nothing else the agent does ever asks.
    public init(sender: MessageSender, rich: RichActions, session: @escaping () -> SessionState,
                requestGrants: @escaping () -> Void = {}, whatsApp: WhatsAppDriver = NotBuiltWhatsApp(),
                chatLists: ChatListReader? = nil) {
        self.chatLists = chatLists
        self.sender = sender
        self.rich = rich
        self.whatsApp = whatsApp
        self.session = session
        self.requestGrants = requestGrants
    }

    public func capabilities() -> [String: String] {
        Capability.compute(session(), richBuilt: rich.isBuilt, whatsAppBuilt: whatsApp.isBuilt)
    }

    func ok(_ extra: [(String, JSON)] = []) -> JSON { .object([("state", .string("performed"))] + extra) }

    /// Checks the capability before touching Messages, so a locked screen or a missing grant
    /// never reaches the UI.
    func require(_ method: String) throws {
        let state = capabilities()[method] ?? "unknown"
        // Sends while locked are untested (Q6): "unknown" is allowed through for sends.
        if state == "ok" { return }
        if state == "unknown", method.hasPrefix("send.") { return }
        throw BanterError("unavailable", "\(method) is \(state) on this Mac", reason: state)
    }

    public func handle(op: String, params p: JSON) throws -> JSON {
        func str(_ k: String) throws -> String {
            guard let v = p[k]?.string else { throw BanterError.bad("missing \(k)") }
            return v
        }
        func chat() throws -> ChatTarget {
            guard let c = ChatTarget(json: p["chat"]) else { throw BanterError.bad("missing chat") }
            return c
        }
        let part = Int(p["part"]?.int ?? 0)
        let hint = MessageHint(json: p["hint"])
        switch op {
        case "ping":
            return .object([("pong", .bool(true)), ("pid", .int(Int64(getpid())))])
        case "capabilities":
            return .object([("capabilities", Capability.json(capabilities())), ("session", session().json)])
        case "grants.request":
            requestGrants()
            return .object([("capabilities", Capability.json(capabilities())), ("session", session().json)])
        case "send.text":
            try require("send.text")
            let c = try chat(), t = try str("text")
            try sendQueue.sync { try sender.sendText(c, text: t) }
            return ok()
        case "send.file":
            try require("send.file")
            let c = try chat(), path = try str("path")
            guard FileManager.default.isReadableFile(atPath: path) else { throw BanterError.notFound("no staged file at \(path)") }
            try sendQueue.sync { try sender.sendFile(c, path: path) }
            return ok()
        case "react":
            try require("react")
            try rich.react(try chat(), guid: try str("guid"), part: part, kind: try str("kind"), emoji: p["emoji"]?.string, remove: p["remove"]?.bool ?? false, hint: hint)
            return ok()
        case "reply":
            try require("reply")
            try rich.reply(try chat(), guid: try str("guid"), part: part, text: try str("text"), hint: hint)
            return ok()
        case "edit":
            try require("edit")
            try rich.edit(try chat(), guid: try str("guid"), part: part, text: try str("text"), hint: hint)
            return ok()
        case "unsend":
            try require("unsend")
            try rich.unsend(try chat(), guid: try str("guid"), part: part, hint: hint)
            return ok()
        case "chat.markRead":
            try require("chat.markRead")
            try rich.markRead(try chat(), latest: p["latest"]?.string)
            return ok()
        case "typing.set":
            try require("typing.set")
            try rich.setTyping(try chat(), on: p["on"]?.bool ?? false)
            return ok()
        case "chat.create":
            try require("chat.create")
            guard let handles = p["handles"]?.array?.compactMap({ $0.string }), !handles.isEmpty else { throw BanterError.bad("missing handles") }
            let outcome = try rich.compose(to: handles, text: try str("text"), allowSMS: p["allow_sms"]?.bool ?? false,
                                           dryRun: p["dry_run"]?.bool ?? false)
            return ok(outcome.json.object ?? [])
        case "attachment.download":
            try require("attachment.download")
            try rich.download(try chat(), guid: try str("guid"), part: part, name: p["name"]?.string, hint: hint)
            return ok()
        case "whatsapp.send.text":
            try require("whatsapp.send.text")
            guard let target = WhatsAppTarget(json: p) else { throw BanterError.bad("missing phone or group") }
            let t = try str("text"), dry = p["dry_run"]?.bool ?? false
            try sendQueue.sync { try whatsApp.sendText(target, text: t, dryRun: dry) }
            return ok(dry ? [("dry_run", .bool(true))] : [])
        case "whatsapp.send.file":
            try require("whatsapp.send.file")
            guard let target = WhatsAppTarget(json: p) else { throw BanterError.bad("missing phone or group") }
            let path = try str("path"), dry = p["dry_run"]?.bool ?? false
            guard FileManager.default.isReadableFile(atPath: path) else { throw BanterError.notFound("no readable file at that path") }
            try sendQueue.sync { try whatsApp.sendFile(target, path: path, dryRun: dry) }
            return ok(dry ? [("dry_run", .bool(true))] : [])
        case "whatsapp.react", "whatsapp.reply", "whatsapp.chat.markRead":
            try require(op)
            guard let target = WhatsAppTarget(json: p) else { throw BanterError.bad("missing phone or group") }
            let wh = WhatsAppHint(json: p["hint"])
            try sendQueue.sync {
                switch op {
                case "whatsapp.react":
                    guard let wh else { throw BanterError.bad("missing hint") }
                    try whatsApp.react(target, hint: wh, emoji: try str("emoji"), remove: p["remove"]?.bool ?? false)
                case "whatsapp.reply":
                    guard let wh else { throw BanterError.bad("missing hint") }
                    try whatsApp.reply(target, hint: wh, text: try str("text"))
                default:
                    try whatsApp.markRead(target)
                }
            }
            return ok()
        case "typing.status":
            // The chat Messages has open (its transcript), and every row on screen in both apps'
            // chat lists. Nothing while the screen is locked or without the Accessibility grant.
            let caps = capabilities()
            let messagesUI = caps["typing.set"] == "ok"
            let whatsAppUI = caps["whatsapp.send.text"] == "ok"
            var out: [(String, JSON)] = []
            if messagesUI, let s = rich.typingStatus() {
                out += [("known", .bool(true)), ("chat", .str(s.chat)), ("active", .bool(s.active))]
            } else {
                out.append(("known", .bool(false)))
            }
            if let chatLists, messagesUI || whatsAppUI {
                let r = chatLists.typingRows(messages: messagesUI, whatsApp: whatsAppUI)
                out.append(("rows", .array(r.rows.map { $0.json })))
                out.append(("lists", .array(r.read.sorted().map(JSON.string))))
            }
            return .object(out)
        default:
            throw BanterError.bad("unknown op \(op)")
        }
    }

    /// One log line per action: "reply: performed", or the error's kind and message, which name
    /// the step that failed ("reply: internal: find the Reply action: …"). Error messages never
    /// carry message text.
    static func logLine(op: String, reply: JSON) -> String {
        guard let err = reply["error"] else { return "\(op): performed" }
        let kind = err["kind"]?.string ?? "internal"
        guard let m = err["message"]?.string, !m.isEmpty else { return "\(op): \(kind)" }
        return "\(op): \(kind): \(m)"
    }

    /// Listens on the socket until the process ends.
    public func serve(socketPath: String) throws -> Never {
        let dir = (socketPath as NSString).deletingLastPathComponent
        try BanterPaths.ensureDirectory(dir, mode: 0o700)
        unlink(socketPath)
        let fd = socket(AF_UNIX, UnixSocket.streamType, 0)
        guard fd >= 0 else { throw BanterError("internal", "socket() failed") }
        var addr = try UnixSocket.makeAddress(socketPath)
        let oldMask = umask(0o177)
        let r = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(oldMask)
        guard r == 0 else { throw BanterError("internal", "bind \(socketPath) failed: errno \(errno)") }
        chmod(socketPath, 0o600)
        guard listen(fd, 16) == 0 else { throw BanterError("internal", "listen failed") }
        log("listening on \(socketPath)")
        let me = getuid()
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 { continue }
            guard UnixSocket.peerUID(c) == me else {
                log("refused a peer with another uid")
                close(c)
                continue
            }
            DispatchQueue.global().async { [self] in
                defer { close(c) }
                UnixSocket.setTimeout(c, 120)
                guard let line = UnixSocket.readLine(c), let req = try? JSON.parse(line), let op = req["op"]?.string else { return }
                let reply: JSON
                do {
                    reply = .object([("result", try handle(op: op, params: req["params"] ?? .object([])))])
                } catch let e as BanterError {
                    reply = .object([("error", .object([("kind", .string(e.kind)), ("message", .string(e.message)), ("reason", .str(e.reason)),
                                                        ("extra", .object(e.extra))]))])
                } catch {
                    reply = .object([("error", .object([("kind", .string("internal")), ("message", .string("\(error)"))]))])
                }
                if op != "capabilities" && op != "typing.status" && op != "ping" {
                    log(Self.logLine(op: op, reply: reply))
                }
                _ = UnixSocket.writeAll(c, Data((reply.serialized() + "\n").utf8))
            }
        }
    }
}

/// Diagnostics go to stderr only, and never include message text.
public func log(_ s: String) {
    FileHandle.standardError.write(Data("banterd: \(s)\n".utf8))
}
