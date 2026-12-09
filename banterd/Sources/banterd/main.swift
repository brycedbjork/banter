import BanterCore
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

let usage = """
usage: banterd <command>

  serve     protocol v1 over stdin/stdout (what the banter app runs over SSH)
  agent     the LaunchAgent: sends and Messages UI actions, on a 0600 Unix socket
  mcp       MCP server over stdin/stdout, for agents through Executor
  grants    ask macOS, as the running agent, for the Automation and Accessibility grants
            (shows prompts on the Mac's screen; run it while you are at the Mac)
  doctor    check database access, Contacts, the agent socket and grants; prints JSON
  version   print the version

"""

setvbuf(stdout, nil, _IOFBF, 1 << 16)
signal(SIGPIPE, SIG_IGN)
let args = CommandLine.arguments.dropFirst()
let paths = BanterPaths.fromEnvironment()

switch args.first {
case "serve":
    setvbuf(stdout, nil, _IONBF, 0)
    Server(paths: paths).run()
case "mcp":
    setvbuf(stdout, nil, _IONBF, 0)
    MCPServer(paths: paths).run()
case "agent":
    #if os(macOS)
    let (strings, raw) = MacStrings.load()
    let ui = AXMessagesUI(strings: raw, messages: strings)
    let service = AgentService(sender: AppleScriptSender(), rich: UIRichActions(ui: ui, strings: strings), session: MacSession.current,
                               requestGrants: MacSession.requestGrants, whatsApp: AXWhatsApp(),
                               chatLists: AXChatLists(messages: .messages(raw)))
    do {
        try service.serve(socketPath: paths.agentSocket)
    } catch {
        log("agent failed: \(error)")
        exit(1)
    }
    #else
    log("banterd agent runs only on macOS")
    exit(2)
    #endif
case "grants":
    do {
        let r = try AgentClient(path: paths.agentSocket).call("grants.request", timeout: 300)
        print(r.serialized())
        fflush(stdout)
    } catch {
        log("the agent isn't reachable at \(paths.agentSocket): load its LaunchAgent first (see README)")
        exit(1)
    }
case "doctor":
    print(Doctor(paths: paths).report().serialized())
    fflush(stdout)
case "version", "--version", "-v":
    print("banterd \(BanterVersion.version) (protocol \(BanterVersion.protocolVersion))")
    fflush(stdout)
default:
    FileHandle.standardError.write(Data(usage.utf8))
    exit(args.first == nil || args.first == "help" || args.first == "--help" ? 0 : 2)
}
