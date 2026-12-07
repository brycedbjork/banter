import Foundation

/// Where banterd reads and keeps things on the Mac. Everything is overridable for tests.
public struct BanterPaths {
    public var home: String
    public var chatDB: String
    public var addressBookRoot: String
    public var support: String          // ~/Library/Application Support/banterd
    public var caches: String           // ~/Library/Caches/banterd
    public var pinning: String
    /// Outgoing files wait here for Messages. Messages is sandboxed and fails a transfer
    /// (error 25) for a file it can't read, such as one under Application Support; it reads
    /// the Pictures folder. Messages copies each file into its own Attachments when it sends.
    public var outbox: String
    /// WhatsApp for Mac's group container: ChatStorage.sqlite, ContactsV2.sqlite, media.
    public var whatsApp: String

    public init(home: String = NSHomeDirectory()) {
        self.home = home
        chatDB = home + "/Library/Messages/chat.db"
        addressBookRoot = home + "/Library/Application Support/AddressBook"
        support = home + "/Library/Application Support/banterd"
        caches = home + "/Library/Caches/banterd"
        pinning = home + "/Library/Preferences/com.apple.messages.pinning.plist"
        outbox = home + "/Pictures/.banterd-outbox"
        whatsApp = WhatsAppStore.defaultRoot(home: home)
    }

    public static func fromEnvironment() -> BanterPaths {
        let env = ProcessInfo.processInfo.environment
        var p = BanterPaths(home: env["BANTERD_HOME"] ?? NSHomeDirectory())
        if let v = env["BANTERD_CHAT_DB"] { p.chatDB = v }
        if let v = env["BANTERD_ADDRESSBOOK"] { p.addressBookRoot = v }
        if let v = env["BANTERD_SUPPORT"] { p.support = v }
        if let v = env["BANTERD_CACHES"] { p.caches = v }
        if let v = env["BANTERD_OUTBOX"] { p.outbox = v }
        if let v = env["BANTERD_WHATSAPP"] { p.whatsApp = v }
        return p
    }

    public var runDir: String { support + "/run" }
    public var agentSocket: String { runDir + "/agent.sock" }
    public var clientIDs: String { support + "/client-ids.json" }
    public var variantCache: String { caches + "/variants" }

    /// Expands chat.db's "~/Library/Messages/Attachments/…" filenames.
    public func expand(_ path: String) -> String {
        if path.hasPrefix("~/") { return home + String(path.dropFirst(1)) }
        if path == "~" { return home }
        return path
    }

    public static func ensureDirectory(_ path: String, mode: Int) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: path) {
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: mode])
        }
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
    }
}

public enum BanterVersion {
    public static let version = "0.1.0"
    public static let protocolVersion: Int64 = 1
    public static var server: String { "banterd/\(version)" }

    public static var macOS: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion > 0 ? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)" : "\(v.majorVersion).\(v.minorVersion)"
    }
}
