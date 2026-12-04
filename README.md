# banter

iMessage on Linux, through a Mac you own.

banter is two programs:

- **`app/`**: `banter`, an [Omarchy](https://omarchy.org) desktop app (C++ and Qt Quick). It follows the Omarchy theme, works from the keyboard, and keeps a local copy of your conversations so it opens instantly and still reads while offline.
- **`banterd/`**: `banterd`, a small Swift helper that runs on a Mac signed in to Messages. It reads the Messages database and Contacts read-only, streams changes, serves attachments and contact photos, and sends through Messages. It also speaks MCP (`banterd mcp`), so coding agents get the same conversations.

The app starts `ssh -T <mac> banterd serve` and speaks newline-delimited JSON-RPC over that pipe ([docs/protocol.md](docs/protocol.md)). There's no server to expose, no new port, and nothing to sign in to beyond SSH.

## Status

Early. Reading, live updates, attachments, contact photos and plain sends are the first milestone. Tapbacks, threaded replies, edits, unsends, mark-as-read and typing need either Messages' Accessibility UI or a private-API helper in a dedicated macOS VM; that route isn't settled yet.

## Requirements

- A Mac on macOS 26 signed in to Messages, reachable over SSH (Tailscale works well), with **Full Disk Access** for `sshd` (System Settings › Privacy & Security › Full Disk Access › `sshd-keygen-wrapper`) so `banterd serve` can read `~/Library/Messages/chat.db`.
- For sending: `banterd agent` running as a LaunchAgent in your login session, allowed to control Messages (Automation).
- Linux with Qt 6 for the app. Omarchy has everything it needs.

## License

MIT
