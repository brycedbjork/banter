# banter protocol, version 1

The contract between `banter` (the app) and `banterd serve` (the Mac helper). Both sides code against this file; change it in the same pull request as the code that needs the change.

## Transport

The app starts `ssh -T -o BatchMode=yes -o ServerAliveInterval=15 -o ConnectTimeout=10 <host> banterd serve` as an argv array and talks over its stdin and stdout. stderr is diagnostics only: the app logs it and never parses it.

Each line is one JSON-RPC 2.0 object, UTF-8, ending in `\n`. No line may contain a raw newline; JSON escapes them. Lines may be large (an attachment chunk is at most 256 KiB of base64), so readers must not assume a short line.

- Requests from the app carry an integer `id`. `banterd` answers each with `result` or `error`, in any order.
- Events from `banterd` are notifications: `{"jsonrpc":"2.0","method":"message.added","params":{...}}`, with no `id`.
- `banterd` exits when stdin closes. The app reconnects with backoff (1, 2, 4, 8, 16, 30 s, then every 30 s) and resumes with its last cursor.

### Errors

`error.code` is a JSON-RPC code; `error.data.kind` is the machine-readable reason:

| kind | code | meaning |
|---|---|---|
| `bad_request` | -32602 | params missing or malformed (an unreadable line is -32700, an unknown method -32601, both with this kind) |
| `not_found` | -32001 | no such chat, message, attachment or contact |
| `no_db_access` | -32002 | chat.db can't be opened: sshd lacks Full Disk Access |
| `agent_down` | -32003 | `banterd agent` isn't running or its socket doesn't answer |
| `unavailable` | -32004 | the capability is off right now; `error.data.reason` is one of the capability states below |
| `refused` | -32005 | Messages' own rules forbid it (edit past 15 minutes or 5 edits, unsend past 2 minutes, editing or unsending someone else's message, edit or unsend outside iMessage), or WhatsApp's composer holds a draft (`draft_open`) or the chat has none (`read_only`); `error.data.reason` says which |
| `unconfirmed` | -32006 | the action was performed but no matching row appeared before the deadline |
| `cursor_expired` | -32007 | `subscribe`'s cursor can't be replayed (another database, unreadable, or older than 30 days) |
| `internal` | -32603 | a bug, or Messages' or WhatsApp's window didn't do what banterd expected; `error.message` says what. `error.data.reason` is `not_sent` when it failed before anything could reach anyone (the chat or the bubble wasn't found, the reply view never opened) |

## Identifiers

- **chat**: the chat's `guid` from chat.db (for example `iMessage;-;+14155550142` or `iMessage;+;chat123…`). Stable across reconnects.
- **message**: its `guid`. `part` is the index of a part within a message (text and attachments are parts), starting at 0.
- **contact_id**: AddressBook's `ZUNIQUEID` for a person, or `handle:<id>` for a handle with no contact, or `whatsapp:<jid>` for a WhatsApp member Contacts doesn't know.
- **WhatsApp**: chats are `whatsapp:<jid>` (`whatsapp:14155550142@s.whatsapp.net`, `whatsapp:120363…@g.us` for a group), messages `whatsapp:<stanza id>`, attachments `whatsapp:att:<stanza id>`. chat.db guids never start with `whatsapp:`, so the two never collide. A WhatsApp message's `rowid` is 1000000000 plus its order in its chat (WhatsApp's `ZSORT`, which can be negative for history synced later); it orders and pages within the chat, as chat.db's ROWID does, and means nothing across chats or stores.
- **cursor**: an opaque string from `banterd`. The app stores the latest one it has fully applied and passes it back to `subscribe`. If `db_id` in `hello` changes (a different Mac or a rebuilt database), the app drops its local copy and resyncs.

Times are ISO 8601 UTC strings (`2026-12-04T22:16:03.120Z`). chat.db stores nanoseconds since 2001-01-01; `banterd` converts.

## Objects

```jsonc
// Chat
{
  "chat": "iMessage;-;maya.okafor@icloud.com",
  "service": "iMessage",            // iMessage | SMS | RCS | WhatsApp: what the chat is on now (below)
  "is_group": false,
  "name": "Maya Okafor",            // display name: group name, or the contact's name, or the formatted handle
  "participants": [{ "handle": "maya.okafor@icloud.com", "contact_id": "ABC…", "name": "Maya Okafor", "photo_hash": "9f2c…" }],
  "photo": { "kind": "group" | "contact" | "none", "hash": "…" },
  "last_message": Message,          // newest non-reaction message, for the list preview
  "last_reaction": Reaction & { "message": { "guid", "from_me", "text", "mime" } } | null,
                                    // the chat's newest reaction still standing, and the message it's on
  "last_activity": "2026-12-04T22:16:03.120Z", // the later of last_message.sent and last_reaction.at:
                                    // the chat list's order, as in Messages and WhatsApp
  "unread": 0,
  "last_read": "2026-12-04T22:16:03Z",
  "pinned": false
}

// Message
{
  "guid": "…",
  "chat": "…",
  "rowid": 812345,
  "from_me": true,
  "sender": { "handle": "…", "contact_id": "…", "name": "…", "photo_hash": "…" },  // null when from_me
  "service": "iMessage",
  "sent": "…",
  "delivered": "…" | null,
  "read": "…" | null,               // our messages: when the peer read it; theirs: when we did
  "parts": [
    { "index": 0, "kind": "text", "text": "leaving at 6:30 tonight", "mentions": [], "links": [] },
    { "index": 1, "kind": "attachment", "attachment": Attachment }
  ],
  "edits": [{ "part": 0, "text": "leaving at 6 tonight", "at": "…" }],   // older versions, oldest first
  "unsent_parts": [1],
  "reply_to": { "guid": "…", "part": 0 } | null,                         // thread_originator_guid
  "thread_reply_count": 2,
  "reactions": [{ "kind": "love", "emoji": null, "part": 0, "from_me": true, "sender": { … }, "at": "…" }],
  "kind": "message" | "group_event" | "unsent_notice",
  "group_event": null | { "type": "renamed" | "added" | "removed" | "left" | "photo_changed", "text": "Jonah named the conversation “Tahoe crew”" },
  "link_preview": null | { "url": "https://example.com/trail-guide", "title": "Trail guide" | null, "site": "Example Trails" | null,
                           "summary": "…" | null, "image": "<attachment guid>" | null, "icon": "<attachment guid>" | null }
}
// reaction kinds: love, like, dislike, laugh, emphasize, question, emoji (with "emoji"), sticker
// mentions: [{ "handle": "…", "offset": 0, "length": 4 }], links: [{ "url": "https://…", "offset": 10, "length": 21 }]
//   offsets and lengths count UTF-16 code units in the part's text, as Messages stores them

// Attachment
{ "guid": "…", "name": "IMG_4417.HEIC", "mime": "image/heic", "uti": "public.heic",
  "size": 2412331, "width": 4032, "height": 3024, "duration": null,
  "is_sticker": false, "is_voice": false, "available": true,    // available false: not downloaded to the Mac yet
  "thumb": true }                                                // WhatsApp only: whether attachment.get thumb answers
```

A WhatsApp chat's and message's `service` is always `WhatsApp`; the same person on Messages and on WhatsApp is two chats. Otherwise a chat's `service` is the service of its recent messages, not chat.db's `service_name` (which keeps whatever the chat started on, so a chat that once fell back to SMS stays "SMS" there): the service of our newest message among the chat's last 20, else of the newest message, else `service_name`. A message's own `service` is the one it went over.

`link_preview` is the rich link Messages made for a message with a URL (`balloon_bundle_id` `com.apple.messages.URLBalloonProvider`, decoded from `payload_data`): its title, site name (or the URL's host), summary, and its image and icon as attachment guids for `attachment.get` (`thumb` works for both). `image` and `icon` are null when Messages never fetched them or the files are gone from the Mac, and the whole field is null while Messages is still fetching the preview. The `.pluginPayloadAttachment` files that carry the image and icon are not listed in `parts`.

Reaction rows (`associated_message_type` 2000–2007 and 3000–3007) are never sent as messages: `banterd` folds them into their target's `reactions`, and removes a reaction when its 300x row arrives.

Tapbacks that reached the Mac as plain text are folded the same way. When someone reacts from a phone in a chat that isn't all iMessage (an SMS or MMS group, say), the reaction arrives as a sentence such as `Loved “see you at 6”`, `Laughed at an image` or `Removed a heart from “…”`. Messages on recent macOS turns most incoming ones into real tapback rows as they arrive. Older ones, and those it couldn't resolve, stay in chat.db as ordinary rows: `associated_message_type` 0, and nothing but the text says what they are. `banterd` parses Messages' own sentences (Loved, Liked, Disliked, Laughed at, Emphasized, Questioned, `Reacted <emoji> to`, `Removed a … from`; a quote in curly or straight quotes, possibly cut short with `…`, or "an image", "a movie", "an audio message", "an attachment", "a link"). It looks for the newest earlier message in the same chat, by date (an MMS can land after a reaction to it), whose text equals the quote (or starts with it, when the quote was cut short), or that carries that kind of attachment, among the 120 messages before it. A row that matches becomes a reaction from its sender on that message: it is left out of `messages.page`, `messages.search` and `last_message`, and its arrival sends `message.changed` with `what: "reactions"` on the target instead of `message.added`. A row with no match stays a message. Rows Messages keeps for its own bookkeeping (`item_type` 4, 5 and 6: location shares, FaceTime and similar notices) are not sent either.

## WhatsApp

`banterd` also reads WhatsApp for Mac's store (`~/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite`), strictly read-only (SQLite's read-only mode, falling back to `immutable=1`; it never writes, checkpoints or locks it), and watches it and its `-wal` like chat.db. WhatsApp's chats and messages take the same objects, with these differences:

- Names come from Contacts (by phone number), else WhatsApp's own address book, else the name the group knows the member by, else the formatted number, else the person's WhatsApp push name with a `~` in front, as WhatsApp shows it. Your own chat ("Message yourself") is named with " (You)" after it.
- `delivered` and `read` on our messages come from WhatsApp's status (delivered, read); WhatsApp keeps no time for them, so they carry the sent time. Incoming messages have `read` null.
- `reactions` are all `kind: "emoji"` with the emoji. `reply_to` is the quoted message (`part` 0). `edits` stay empty; a deleted message is `kind: "unsent_notice"`.
- Group joins are `group_event` `added`; other group changes are `changed`. WhatsApp's system notices (encryption, disappearing messages and the like) aren't sent.
- `link_preview`: for a link message, what WhatsApp fetched: the URL, its title, its description as `summary`, the URL's host as `site`, and as `image` the message's own attachment guid when WhatsApp kept the preview's picture (`attachment.get` `thumb` serves it, a JPEG of 60 to 140 px; it is never one of the message's `parts`). A text message with a link WhatsApp made no preview for (sent before the preview loaded, say) gets one too, with the first link's URL and host and no title or image. `icon` is always null.
- Attachments: images, videos, voice notes (`is_voice`), documents, stickers (`is_sticker`) and GIFs. WhatsApp for Mac downloads originals only when someone opens them, so most are `available: false`. Each carries `thumb`, whether `attachment.get` `thumb` answers: from the original when it's on the Mac, else WhatsApp's own small preview, a JPEG of about 72 px that is a centre crop of a photo or video and a picture of a document's first page. `width` and `height` are the original's, so the preview can be shown at its shape. Messages' attachments leave `thumb` out: there, `thumb` answers for a photo or video exactly when it's `available`.

## Session

### `hello`
`{ "protocol": 1, "client": "banter/0.1.0" }` → `{ "server": "banterd/0.1.0", "macos": "26.7.3", "db_id": "…", "capabilities": Capabilities, "cursor": "…", "whatsapp": { "running": true | false | null, "synced": "<ISO time>" } | null }`

`whatsapp` is null when the Mac has no WhatsApp store. `running` says whether WhatsApp for Mac is open (null when `banterd agent` can't say), and `synced` is when its store last changed. WhatsApp only syncs while it is open, so the app shows `synced` while `running` is false.

A server whose protocol differs answers `bad_request` with `data.supported: [1]`.

`Capabilities` maps each write method to `ok`, `locked`, `no_grant`, `messages_down`, `agent_down`, `unknown` or `not_built`:
`{ "send.text": "ok", "send.file": "ok", "chat.create": "ok", "react": "ok", "reply": "ok", "edit": "ok", "unsend": "ok", "chat.markRead": "ok", "typing.set": "ok", "attachment.download": "ok" }`

A server that predates a method leaves it out; the app treats a missing method as `not_built`.

Writes to a WhatsApp chat have capabilities of their own, `whatsapp.` and the method (`whatsapp.send.text`, `whatsapp.send.file`, `whatsapp.react`, `whatsapp.reply`, `whatsapp.edit`, `whatsapp.unsend`, `whatsapp.chat.markRead`, `whatsapp.typing.set`, `whatsapp.attachment.download`). `whatsapp.send.text`, `whatsapp.send.file`, `whatsapp.react`, `whatsapp.reply` and `whatsapp.chat.markRead` are built: each is `ok`, `no_grant` (no Accessibility grant), `locked`, `whatsapp_down` (WhatsApp isn't open on the Mac) or `agent_down`. The rest are `not_built`, and such a write to a WhatsApp chat or message answers `unavailable` with `reason: "not_built"`.

Sends go through Messages' AppleScript; the other methods drive Messages' window through Accessibility. `attachment.download` clicks a bubble in Messages' transcript, so it is a rich method too. `chat.create`'s capability is for starting a chat Messages doesn't have yet (a New Message window), so it follows the rich methods; a `chat.create` that lands in an existing chat is a plain send and needs only what `send.text` needs. So the rich methods are `no_grant` without the Accessibility grant (even while the screen is locked, since unlocking alone wouldn't help), `locked` while the screen is locked or another user has the console, and `messages_down` while Messages isn't running. Sends need the Automation grant (`no_grant` without it) and report `unknown` while the screen is locked: banterd tries them, and confirms against chat.db as usual.

### `subscribe`
`{ "cursor": "…" | null }` → `{ "cursor": "…", "replayed": 37 }`

Replays every change after `cursor` as ordinary events, then streams live ones. The cursor covers WhatsApp's store too; a cursor from before this Mac had one (or from another WhatsApp store) answers `cursor_expired` once, so the app resyncs and picks up WhatsApp's chats. WhatsApp's replay sends `message.added` for every row past the cursor, and `message.changed` for messages of the last two days whose receipts, reactions or attachments changed since. With `null`, it starts from now: the app pages history with `chats.list` and `messages.page` instead. A cursor too old to replay answers `error.data.kind = "cursor_expired"`; the app then resyncs from `chats.list`.

## Reads

### `chats.list`
`{ "limit": 50, "before": "<ISO time>" | null }` → `{ "chats": [Chat], "more": true }`, newest activity first, Messages' and WhatsApp's chats together. Page with `before` set to the oldest `last_message.sent` you have.

### `chats.find`
`{ "to": ["+14155550142", "maya.okafor@icloud.com"] }` → `{ "chat": Chat | null }`

Messages only. The chat Messages would use for these people: for one handle its 1:1 chat, for several the group with exactly them (any order), the one with the newest message if there are several. `null` when there is none. Handles are phone numbers or emails in any common spelling (`(415) 555-0142`, `+1 415 555 0142`, `tel:+14155550142`); anything else answers `bad_request` with `data.index`, the position of the first one that isn't.

### `contacts.search`
`{ "query": "maya", "limit": 10 }` → `{ "contacts": [{ "contact_id": "…", "name": "Maya Okafor", "handles": ["+14155550142", "maya.okafor@icloud.com"], "photo_hash": "…" | null }] }`

People in Contacts whose name, number or email matches, case- and accent-insensitive; handles normalized as chat.db stores them.

### `messages.page`
`{ "chat": "…", "before_rowid": 812345 | null, "limit": 50 }` → `{ "messages": [Message], "more": true }`, oldest first within the page. Pages go by time (the message's date, then its rowid), never by rowid alone: Messages in iCloud writes history it syncs down later with higher rowids than newer messages. `before_rowid` is the oldest message you have; the page is what came before it.

### `messages.search`
`{ "query": "sauna", "chat": "…" | null, "limit": 50 }` → `{ "messages": [Message] }`, newest first, both stores. Matches decoded text (WhatsApp: text and captions), case- and accent-insensitive.

### `attachment.get`
`{ "guid": "…", "variant": "original" | "jpeg" | "thumb", "offset": 0 }` → `{ "size": 2412331, "sha256": "…", "mime": "image/jpeg", "offset": 0, "data": "<base64, ≤256 KiB>", "done": false }`

The app calls again with the next offset until `done`. `jpeg` converts HEIC and other images; `thumb` is a JPEG at most 640 px on its long side. `sha256` is of the whole variant, so the app checks it before caching.

### `contact.photo`
`{ "contact_id": "…" | null, "chat": "…" | null, "size": "thumb" | "full", "known_hash": "…" | null }` → `{ "status": "ok", "hash": "…", "mime": "image/jpeg", "data": "<base64>" }` or `{ "status": "unchanged" }` or `{ "status": "none" }`

With `chat`, returns the group photo (for a WhatsApp chat, WhatsApp's own picture of the chat or person, when it has one). A `whatsapp:` contact id answers WhatsApp's picture of that person. The app draws initials on `none`. Photos are always square and opaque: AddressBook's thumbnail, else its original cropped by its crop rect; a photo that is a circle (a shared "Name and Photo" image, a Memoji, a monogram) has the ring's colour carried out to the corners, or, for a photo, is zoomed to the square inside the circle. `hash` names the photo, not the bytes: it is the same for `thumb` and `full` and equals `photo_hash` on participants and senders, so the app can tell from a `contacts.changed` event which photos to fetch again. `thumb` is a JPEG at most 256 px on a side. When the way `banterd` draws photos changes, so do the hashes, and apps fetch them again.

## Writes

Every write carries a `client_id` (a UUID the app makes) so a retry after a dropped connection doesn't send twice: `banterd` remembers client ids for a day and answers a repeat with the first result. Failures that left nothing done (`bad_request`, `not_found`, `agent_down`, `unavailable`, `refused`, and `internal` with reason `not_sent`) aren't remembered, so a retry tries again.

`serve` notes the newest ROWID, forwards the write to `banterd agent` over its Unix socket, and answers once it sees the matching row in chat.db, or `unconfirmed` at the deadline. The result is `{ "state": "confirmed", "message": Message }`.

| method | params | waits for | deadline |
|---|---|---|---|
| `send.text` | `{ chat, text, client_id, dry_run? }` (`dry_run`: WhatsApp only) | a from-me row in that chat with that text (WhatsApp too, below) | 15 s |
| `chat.create` | `{ to: [handle], text, client_id, allow_sms?, dry_run? }` | a from-me row with that text in a chat whose participants are exactly `to` | 20 s |
| `send.file` | `{ chat, name, size, sha256, client_id }`, then `send.file.chunk { client_id, offset, data }` until done (below) | a from-me row with an attachment of that name and size, transfer finished | 60 s |
| `react` | `{ chat, guid, part, kind, emoji?, remove?, client_id }` | a from-me row with `associated_message_guid` `p:<part>/<guid>` | 10 s |
| `reply` | `{ chat, guid, part, text, client_id }` | a from-me row with `thread_originator_guid` = guid | 15 s |
| `edit` | `{ guid, part, text, client_id }` | a newer `date_edited` for that message | 10 s |
| `unsend` | `{ guid, part, client_id }` | the part listed as retracted in `message_summary_info` | 10 s |
| `chat.markRead` | `{ chat, client_id }` | the chat's incoming rows read | 10 s |
| `typing.set` | `{ chat, on }` | nothing; answers `best_effort` | — |
| `attachment.download` | `{ attachment, client_id }` | the attachment's `transfer_state` 5 and its file readable | 60 s |

**Starting a conversation.** `chat.create` sends `text` to one person or several and answers `{ "state": "confirmed", "created": true | false, "chat": Chat, "message": Message }`. It goes where Messages would put it: when `chats.find` has a chat for `to`, it is a plain send there (`created: false`). Otherwise banterd agent opens a New Message in Messages' window (an `imessage://open?addresses=…` link, in the background), checks that the To field took every recipient, reads the service from the composer, types the text and presses Return; serve answers once the row appears, with the new chat (`created: true`). Anything short of a send discards the draft, so nothing is left in Messages. It answers `refused` with `data.reason`:

- `not_imessage`: not everyone has iMessage and Messages would send it as a text message; `data.sms_available` is true and `data.service` says `SMS` or `RCS`. Send again with `allow_sms: true` to go ahead.
- `not_registered`: Messages can't reach some recipients by iMessage or text message (an email that isn't on iMessage); `data.unreachable` lists their positions in `to`.
- `draft_open`: Messages on the Mac already has a New Message someone is writing; banterd won't touch it.

`dry_run: true` does everything up to Return, then discards the draft and answers `{ "state": "dry_run", "created": true, "chat": null, "service": "iMessage", "recipients": 2 }` (or, for an existing chat, `created: false` and the chat). Nothing is sent. Like every write, `refused` isn't remembered, so the same `client_id` may try again.

`chat.markRead` answers `{ "state": "confirmed", "chat": Chat }`, and `typing.set` answers `{ "state": "best_effort" }`. `typing.set` opens the chat in Messages on the Mac and types a space into its composer; while Messages is the app in front there (someone is using it), it starts typing only in the chat Messages already shows, never switching to another. Clients should send it only on a change, no more than every 2 s. `whatsapp.typing.set` is `not_built`: it would have to open the chat in WhatsApp's window and leave text in its composer. Rich actions never touch a draft already in the Mac's compose field: if Messages' composer for that chat holds text, `typing.set` does nothing and the others leave the draft as they found it.

**Sending on WhatsApp.** `send.text` to a `whatsapp:` chat goes through WhatsApp for Mac, in the background. `banterd agent` opens a one-to-one chat with WhatsApp's own `whatsapp://send?phone=` link (WhatsApp isn't brought forward). A group has no such link, so agent finds it by name in WhatsApp's chat list, paging the list down until its row shows, and presses the row. Either way it checks that WhatsApp's chat header names that chat (your own chat's ends in "(You)"; a group's is its name, and WhatsApp's Chat menu must offer Group Info), puts the text in the empty composer through Accessibility and posts Return to WhatsApp. serve answers once WhatsApp's store has a from-me row in that chat with that text. Afterwards WhatsApp's list pages back to where it was, and WhatsApp goes back to the chat it was showing (Chat › Close Chat if it showed none). Opening a chat in WhatsApp marks it read there, as it does when you open it yourself.

It answers `unavailable` with `data.reason`: `not_built` for a one-to-one chat without a phone number (someone WhatsApp knows only by an anonymous id) or a group without a name; `ambiguous` for a group whose name another chat has too (the list can't tell them apart); `archived` for an archived group (agent looks only in the main list). A composer that holds a draft answers `refused` `draft_open`, and a chat WhatsApp shows without a composer (a group only admins may post in, or one you left) `refused` `read_only`.

`dry_run: true` does everything up to typing (opens the chat, checks its header and that the composer is empty, then puts WhatsApp back) and answers `{ "state": "dry_run", "chat": Chat }`. Nothing is typed or sent. A dry run's `client_id` is remembered apart from a real send's.

**Reactions, replies and read marks on WhatsApp.** These drive WhatsApp for Mac's window like a send: `banterd agent` opens the chat (as above), finds the message's bubble, and acts on it through the bubble's own menu, then puts WhatsApp back. It finds a bubble by the text it shows (a photo's or video's caption) and its side, the newest such bubble first when several match, paging the chat up at most 8 pages. So a message without text or caption answers `unavailable` `not_built`. serve confirms each in WhatsApp's store:

- `react`: WhatsApp's reactions are emoji, one per person per message. A tapback `kind` maps to WhatsApp's nearest: `love` ❤️, `like` 👍, `dislike` 👎, `laugh` 😂, `emphasize` 😮, `question` 🙏. `kind: "emoji"` takes any emoji, and a new reaction replaces your previous one. WhatsApp's six quick reactions (👍 ❤️ 😂 😮 😢 🙏) are pressed in its reaction tray; any other emoji is chosen from its emoji picker, searched by the emoji itself, plain skin tone unless the emoji names one. `remove` takes yours back. WhatsApp for Mac can take back only a quick reaction, so removing another emoji answers `refused` `custom_reaction` (react with another to replace it). Confirmed when your reaction in the store is that emoji, or gone. A reaction already as asked answers at once without touching WhatsApp.
- `reply`: Reply in the bubble's menu, then the text in the composer and Return. Confirmed by a from-me row with that text quoting the message. A composer holding a draft answers `refused` `draft_open`.
- `chat.markRead`: opening the chat in WhatsApp marks its messages read there (and sends read receipts, as opening it yourself does); a chat marked unread by hand is cleared with Chat › Mark as Read. Confirmed when the chat's unread count in the store is 0. A chat with nothing unread answers at once.

**Files on WhatsApp.** `send.file` to a WhatsApp chat uploads the same way (`send.file`, then `send.file.chunk`). `banterd agent` opens the chat, puts the file on the clipboard for a moment, and chooses Edit › Paste with the chat's empty composer focused. That opens WhatsApp's send editor for that chat (a photo or video in its photo editor, anything else as a document). It checks that the editor names that chat as its only recipient, waits 1.5 s for WhatsApp to read the file, puts the clipboard back as it was (every item and type), and presses Send. Confirmed by a from-me photo, video or document row in the chat after the send; a document's must have the file's size, while photos and videos are re-encoded by WhatsApp, so any size goes. When WhatsApp's main window shows no chat, its send link may open a one-to-one chat in a window of its own; banterd works there and closes that window afterwards. A composer holding a draft answers `refused` `draft_open`.

A failure before anything is typed or pressed (the chat, the bubble, its menu, the reply bar or the send editor wasn't found, or the editor named another chat) is `internal` with `reason: "not_sent"`, as for Messages, so a retry with the same `client_id` runs again.

**Downloading an attachment.** An attachment with `available: false` is one the Mac doesn't have: Messages in iCloud synced the message but never fetched the file, or an incoming transfer never started (chat.db: `transfer_state` 0 and no `filename`). Messages fetches one only when its bubble is clicked, its own "Click to Download": opening the chat with the bubble in view doesn't start it, and no menu offers it. So `attachment.download` opens the message in Messages (switching the chat Messages shows, like the other rich actions), presses the bubble that still names the file, and answers `{ "state": "confirmed", "attachment": "<guid>", "message": Message }` once chat.db has the file, with `message.changed` (`what: "attachment"`) for the message so the app swaps its placeholder for the photo. An attachment already on the Mac answers at once without touching Messages. When Messages can't fetch it, it shows "Unable to download Item"; banterd dismisses that and answers `unconfirmed` with `data.reason: "download_failed"` (as it does when chat.db marks the transfer failed). `not_found` when no attachment has that guid. Nothing works while the screen is locked: the capability says `locked`.

**Sending a file.** `send.file` answers `{ "state": "receiving", "offset": N }`: N is how many bytes `banterd` already holds for that `client_id` (0 for a new upload, more after a reconnect), and the app sends `send.file.chunk` from there, at most 256 KiB of base64 each. Every chunk but the last answers `{ "state": "receiving", "offset": <next> }`. A chunk at the wrong offset answers `bad_request` with `data.expected_offset`. The last chunk is answered like any write, `{ "state": "confirmed", "message": Message }`, once the sha256 matches and the row appears; a sha256 mismatch answers `bad_request` and discards the upload.

Outgoing files are staged in `~/Pictures/.banterd-outbox` (Messages is sandboxed and can't send a file from Application Support; it reads Pictures) and deleted once confirmed, or after a day. A transfer Messages marks failed answers `unconfirmed` at once, with `data.reason: "send_failed"`.

## Events

| method | params |
|---|---|
| `message.added` | `{ chat, message, cursor }` |
| `message.changed` | `{ chat, guid, what: "receipt" \| "edit" \| "unsend" \| "reactions" \| "attachment", message, cursor }` |
| `chat.changed` | `{ chat: Chat, cursor }` |
| `contacts.changed` | `{ contacts: [{ contact_id, name, handles, photo_hash }] }` |
| `typing` | `{ chat, active, who? }`, expiring after 60 s (sent again every 30 s while it lasts). `banterd agent` reads, every 2 s, the rows on screen in Messages' conversation list and WhatsApp's chat list, and the transcript of the chat Messages has open; a row showing a typing phrase ("Buddy is typing", "typing...", "Lena is typing...") is matched to a chat by its name, and a row two chats could be is skipped. `who` is the typer as the app names them, in a group row that names one. `active: false` comes once the chat's row is read again without it. Only chats whose rows are on screen on the Mac, only while the screen is unlocked and agent has Accessibility; reading changes nothing on the Mac |
| `capabilities.changed` | `{ capabilities: Capabilities }` |
| `whatsapp.changed` | `{ whatsapp: { running, synced } }`, when WhatsApp opens or quits on the Mac, or its store changes while it isn't open |

## MCP

`banterd mcp` speaks MCP over stdio on the same core, for agents through Executor. Its tools are read-mostly: `list_chats`, `read_chat`, `search_messages`, `get_attachment`, `find_contact`, `check_access`, and `send_message` (text, and files by path on the Mac). `send_message`'s `to` is a chat id, or one or more people (phone numbers, emails or contact names, separated by commas): people who already have a conversation get it, and otherwise it starts one with `chat.create`, a group for several. `allow_sms` lets it start one as a text message. Its reads cover WhatsApp too (`whatsapp:` chat ids, with each message's `service`), and `send_message` to a `whatsapp:` chat id, or to one person with `service: "whatsapp"`, sends text and files there (an audio file goes as a file, not a voice note). Executor gates `send_message` behind approval. It never exposes rich actions until those are built and tested for the app.

It replaces a separate WhatsApp MCP, so its reads take what that one did:

- `search_messages` takes `query` and any of `chat`, `from` (a person, or `me`), `after` and `before` (ISO 8601, or a date as midnight on the Mac), `service` (`messages` or `whatsapp`), `limit` and `offset`; every one given must match, newest first, with `more` when there's another page.
- `read_chat` takes `around` (a message guid) and `context` (messages on each side, default 10) for the conversation around a hit. Its `with` finds the person's Messages chat, else their WhatsApp chat; `service` picks one.
- `find_contact` lists each Contacts card's WhatsApp chats beside its Messages ones, and people WhatsApp knows who aren't in Contacts (`source: "WhatsApp"`).
- `list_chats` takes `service`.
- `get_attachment` serves only media the Mac has: WhatsApp media its app hasn't downloaded isn't fetched.
