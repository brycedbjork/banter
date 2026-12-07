# banter (the app)

![banter in Ponzu Light, a made-up conversation](docs/screenshots/main-ponzu-light.png)

`banter` reads and answers your iMessages, and your WhatsApp chats, on Omarchy through a Mac you own. It starts `ssh -T -o BatchMode=yes <host> banterd serve` and speaks [protocol v1](../docs/protocol.md) over that pipe, keeps a local copy so it opens instantly and reads offline, and follows the Omarchy theme, language and window rounding live.

C++ and Qt Quick, built with CMake into one binary, the way Omarchy's own apps are.

## Install

```sh
bin/build
cmake --install build --prefix ~/.local   # the binary, .desktop entry and icon, for this user
```

That puts banter in the app launcher (`Super + Space`). It isn't packaged yet; once it is, remove the local copy with `xargs rm < build/install_manifest.txt` so its `.desktop` entry doesn't shadow the package's.

The Mac needs `banterd` (see [`../banterd`](../banterd)) and SSH access with a key (`BatchMode=yes` never prompts). banter connects to `workstation` unless `~/.config/banter/config.json` says otherwise:

```json
{ "host": "my-mac", "remote_command": ["/opt/homebrew/bin/banterd", "serve"], "cache_mb": 1024 }
```

`banter --host my-mac` overrides the host for one run. The first run connects only once you press ↵, then checks what the Mac still needs (SSH, banterd, Full Disk Access, Messages automation) and says how to fix each.

## Where it keeps things

| | |
|---|---|
| `~/.local/share/banter/banter.db` | SQLite mirror of chats and messages banter has seen, the cursor it resumes from, and the queue of writes the Mac hasn't confirmed |
| `~/.cache/banter/` | attachments and contact photos, checked against their SHA-256 before use, evicted oldest-used first past `cache_mb` |

A different Mac (or a rebuilt `chat.db`) has a new `db_id`, and banter drops its copy and resyncs.

## Offline, locked, not built

- **Offline**: banter shows what's saved, retries on the protocol's backoff (1, 2, 4, 8, 16, 30 s), and queues sends. Each write carries a `client_id`, kept with the queued write, so a retry after a dropped connection never sends twice. `x` cancels one that hasn't gone.
- **Locked**: actions that need the Mac's screen (tapbacks, replies, edits, unsends, mark-as-read) are held and marked as held, then sent when `banterd` says the capability is back. Plain messages still send.
- **Needs Accessibility**: tapbacks, replies, edits, unsends, mark-as-read and typing drive Messages' window, so `banterd` needs Accessibility on the Mac (System Settings › Privacy & Security › Accessibility › banterd). Until it has it, banterd reports them `no_grant`, banter shows a SETUP banner, and those actions say so instead of being held: unlocking alone wouldn't send them. Reading, plain messages and photos work without it.
- **Not downloaded on the Mac**: a photo or file Messages on the Mac never fetched (Messages in iCloud synced the message but not the file, or the transfer never started) shows its name and **Download on the Mac** (`d` on the picked message). banterd clicks it in Messages' transcript, which is the only thing that makes Messages fetch it: Downloading… shows until the photo lands, or Messages' own "couldn't download it". It needs what tapbacks need (Accessibility, an unlocked screen) and switches the chat Messages shows on the Mac, so banter never does it by itself when a chat opens.
- **Not built**: when `banterd` reports a capability as `not_built`, the action says so instead of pretending.
- **WhatsApp**: when the Mac has WhatsApp for Mac, its chats are in the same list, newest first, with a small mark before each preview for the network (iMessage, SMS, WhatsApp); colours follow the theme whatever the network. The same person on Messages and on WhatsApp is two rows. Messages to a WhatsApp chat go through WhatsApp on the Mac (`whatsapp.send.text`), and wait, marked held, while WhatsApp isn't open there. Tapbacks, replies, edits, unsends, files and mark-as-read aren't built for WhatsApp yet, and say so.

## Notifications and quick reply

banter posts one desktop notification per chat over `org.freedesktop.Notifications`, with Reply, 👍 and Mark read when the Mac can do them. Reply opens a small floating window. To open it from anywhere, add a key in `~/.config/hypr/bindings.lua`, and float the window by its title:

```lua
o.bind("SUPER + ALT + M", "Reply in banter", "banter quick-reply")
o.window({ class = "^banter$", title = "^banter · quick reply$" }, { float = true, center = true })
```

`banter quick-reply` hands the request to a running banter over D-Bus, or starts one in the background. Notifications need banter running, so closing its window only hides it (`ctrl q` quits), and launching banter again shows it. `banter --background` starts it without a window; put it in `~/.config/hypr/autostart.lua` (`o.launch_on_start("banter --background")`) so notifications come from login on.

## Keys

| Key | Does |
|---|---|
| `ctrl j` / `ctrl k` | Next / previous chat |
| `ctrl u` | Next unread chat |
| `/` | Search people and messages (`tab` narrows to this chat) |
| `ctrl f` | Find in this chat |
| `ctrl n` | New message: type names, numbers or emails in To (`↵` or `,` adds one, `⌫` takes the last back, `tab` moves on to the message). Several people start a group; people you already have a chat with go to it |
| `ctrl p` | Pin chat (here, not on the Mac) |
| `↵` / `⇧ ↵` | Send / new line |
| `ctrl o` / `ctrl v` | Attach a file / paste an image |
| `↑` / `↓` | Pick a message: `↑` from an empty message box (or `alt ↑` anytime), right-click works too; `↓` past the last one goes back to typing |
| `1`–`6` | Tapback on the picked message |
| `r` `c` `e` `u` | Reply, copy, edit, unsend the picked message (`↑` then `e` edits your last one) |
| `space` | Open the picked message's attachment: photos and videos in banter's viewer (`←` `→` step through the chat's, `space` plays and pauses a video, `,` `.` skip 5 s, `o` opens it in the default app, `esc` closes) |
| `d` | Download the picked message's photo or file on the Mac, when the Mac doesn't have it yet |
| `x` | Cancel a send that hasn't gone |
| `esc` | Back to typing; in a narrow window, back to the list |
| `ctrl r` | Retry the connection now |
| `?` | Every key |
| `ctrl q` | Quit (asks if something is still waiting to send); closing the window only hides it, so notifications keep coming |

## Develop

```sh
bin/build        # cmake into build/: build/banter, the tests, the harness
bin/test         # builds, then ctest offscreen: Qt Test against tests/fake/fake-banterd, and the real window
bin/harness      # screenshots of every state in Ponzu Light and Dark, to screenshots/
omarchy agent look app -- ./build/banter   # the window as it opens, offscreen
BANTER_COMMAND='["python3","tests/fake/fake-banterd","--state","/tmp/fake.json"]' \
  BANTER_DATA_DIR=/tmp/banter-data BANTER_CACHE_DIR=/tmp/banter-cache build/banter
```

`tests/fake/fake-banterd` is a stand-in for `banterd serve` with made-up people and conversations; it also drops connections, expires cursors, corrupts attachments and changes capabilities on cue for the tests. Screenshots here come from it, never from real messages.

## More screens

Made up by the fake banterd, in Ponzu Light and Dark: [all of them](docs/screenshots).

| | |
|---|---|
| ![Picking a message](docs/screenshots/actions-ponzu-dark.png) | ![Workstation locked](docs/screenshots/locked-ponzu-light.png) |
| ![Can't reach workstation](docs/screenshots/offline-ponzu-dark.png) | ![Search](docs/screenshots/search-ponzu-light.png) |
| ![Waiting on Accessibility](docs/screenshots/grant-ponzu-dark.png) | ![New message to a group](docs/screenshots/compose-ponzu-light.png) |
