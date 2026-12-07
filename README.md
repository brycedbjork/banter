# banter

iMessage on Linux, through a Mac you own.

banter is two programs:

- **`app/`**: `banter`, an [Omarchy](https://omarchy.org) desktop app (C++ and Qt Quick). It follows the Omarchy theme, works from the keyboard, and keeps a local copy of your conversations so it opens instantly and still reads while offline.
- **`banterd/`**: `banterd`, a small Swift helper that runs on a Mac signed in to Messages. It reads the Messages database and Contacts read-only, streams changes, serves attachments and contact photos, and sends through Messages. It also speaks MCP (`banterd mcp`), so coding agents get the same conversations.

The app starts `ssh -T <mac> banterd serve` and speaks newline-delimited JSON-RPC over that pipe ([docs/protocol.md](docs/protocol.md)). There's no server to expose, no new port, and nothing to sign in to beyond SSH.

## Status

Early. `banterd` reads, streams live updates, serves attachments and contact photos, sends through Messages' AppleScript, and drives tapbacks, threaded replies, edits, unsends, mark-as-read, typing and attachment downloads through Messages' Accessibility UI ([banterd/README.md](banterd/README.md)). The Omarchy app is in [`app/`](app); it reads, sends text and photos, and shows the rich actions as waiting until banterd has Accessibility on the Mac.

## Requirements

- A Mac on macOS 26 signed in to Messages, reachable over SSH (Tailscale works well), with **Full Disk Access** for `sshd` (System Settings › Privacy & Security › Full Disk Access › `sshd-keygen-wrapper`) so `banterd serve` can read `~/Library/Messages/chat.db`.
- For sending and rich actions: `banterd agent` running as a LaunchAgent in your login session, allowed to control Messages (Automation) and granted Accessibility. [banterd/README.md](banterd/README.md) has the steps.
- Linux with Qt 6 for the app. Omarchy has everything it needs.

## License

MIT
