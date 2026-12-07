import Foundation

/// `banterd doctor`: what works on this Mac right now, as JSON. Read-only; prompts for nothing.
public struct Doctor {
    let paths: BanterPaths
    public init(paths: BanterPaths) { self.paths = paths }

    static func run(_ argv: [String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: argv[0])
        p.arguments = Array(argv.dropFirst())
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func mode(_ path: String) -> String? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path), let m = a[.posixPermissions] as? NSNumber else { return nil }
        return String(format: "%04o", m.intValue)
    }

    public func report() -> JSON {
        var ok = true
        var db: [(String, JSON)] = [("path", .string(paths.chatDB))]
        let fm = FileManager.default
        db.append(("wal", .bool(fm.fileExists(atPath: paths.chatDB + "-wal"))))
        let contacts = ContactBook(root: paths.addressBookRoot)
        do {
            let s = try MessageStore(paths: paths, contacts: contacts)
            db.append(("readable", .bool(true)))
            db.append(("messages", .int(try s.db.scalarInt("SELECT count(*) FROM message") ?? 0)))
            db.append(("chats", .int(try s.db.scalarInt("SELECT count(*) FROM chat") ?? 0)))
            db.append(("max_rowid", .int(try s.maxRowID())))
            db.append(("db_id", .string(s.dbID())))
            let missing = ["attributedBody", "message_summary_info", "date_edited", "date_retracted", "thread_originator_guid", "associated_message_emoji"]
                .filter { !s.messageColumns.contains($0) }
            db.append(("missing_columns", .array(missing.map(JSON.string))))
        } catch let e as BanterError {
            ok = false
            db.append(("readable", .bool(false)))
            db.append(("error", .string(e.kind)))
        } catch {
            ok = false
            db.append(("readable", .bool(false)))
            db.append(("error", .string("\(error)")))
        }
        let attDir = paths.home + "/Library/Messages/Attachments"
        db.append(("attachments_readable", .bool((try? fm.contentsOfDirectory(atPath: attDir)) != nil)))

        let people = contacts.contacts
        let ab: JSON = .object([
            ("databases", .int(Int64(contacts.databasePaths.count))),
            ("contacts", .int(Int64(people.count))),
            ("with_photo", .int(Int64(people.filter { $0.photoHash != nil }.count))),
            ("error", .str(contacts.loadError)),
        ])
        if people.isEmpty { ok = false }

        // WhatsApp's store: counts only. Its absence isn't a fault.
        var wa: [(String, JSON)] = [("path", .string(paths.whatsApp))]
        do {
            if let w = try WhatsAppStore(root: paths.whatsApp, contacts: contacts, caches: paths.caches) {
                wa.append(("readable", .bool(true)))
                wa.append(("messages", .int(try w.db.scalarInt("SELECT count(*) FROM ZWAMESSAGE") ?? 0)))
                wa.append(("chats", .int(try w.db.scalarInt("SELECT count(*) FROM ZWACHATSESSION s WHERE \(w.sessionFilter)") ?? 0)))
                wa.append(("own_ids", .int(Int64(w.ownJIDs.count))))
                wa.append(("self_chat", .bool(try w.ownJIDs.contains { try w.session(jid: $0) != nil })))
                wa.append(("synced", .str(AppleTime.iso(w.lastWrite()))))
            } else {
                wa.append(("readable", .bool(false)))
                wa.append(("error", .string("no store")))
            }
        } catch {
            wa.append(("readable", .bool(false)))
            wa.append(("error", .string("\(error)")))
        }

        let agent = AgentClient(path: paths.agentSocket)
        var ag: [(String, JSON)] = [("socket", .string(paths.agentSocket)), ("exists", .bool(agent.socketExists)),
                                    ("socket_mode", .str(mode(paths.agentSocket))), ("dir_mode", .str(mode(paths.runDir)))]
        if let r = try? agent.call("capabilities", timeout: 3) {
            ag.append(("reachable", .bool(true)))
            ag.append(("capabilities", r["capabilities"] ?? .null))
            ag.append(("session", r["session"] ?? .null))
        } else {
            ag.append(("reachable", .bool(false)))
            ag.append(("capabilities", Capability.json(Capability.all("agent_down"))))
        }

        var signing: [(String, JSON)] = []
        #if os(macOS)
        let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
        signing.append(("binary", .string(exe)))
        let (_, cs) = Self.run(["/usr/bin/codesign", "-dv", "--verbose=2", exe])
        let authority = cs.split(separator: "\n").first { $0.hasPrefix("Authority=") }.map { String($0.dropFirst(10)) }
        let adhoc = cs.contains("Signature=adhoc") || cs.contains("flags=0x2(adhoc)") || cs.contains("adhoc")
        let ident = cs.split(separator: "\n").first { $0.hasPrefix("Identifier=") }.map { String($0.dropFirst(11)) }
        signing.append(("signature", .string(authority != nil ? "identity" : (adhoc ? "adhoc" : "unsigned"))))
        signing.append(("authority", .str(authority)))
        signing.append(("identifier", .str(ident)))
        let (_, ids) = Self.run(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"])
        let count = ids.split(separator: "\n").last { $0.contains("valid identities found") }.flatMap { Int($0.trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "") } ?? 0
        signing.append(("codesigning_identities", .int(Int64(count))))
        #endif

        return .object([
            ("banterd", .string(BanterVersion.version)),
            ("protocol", .int(BanterVersion.protocolVersion)),
            ("macos", .string(BanterVersion.macOS)),
            ("ok", .bool(ok)),
            ("chat_db", .object(db)),
            ("addressbook", ab),
            ("whatsapp", .object(wa)),
            ("agent", .object(ag)),
            ("signing", .object(signing)),
            ("outbox", .string(paths.outbox)),
        ])
    }
}
