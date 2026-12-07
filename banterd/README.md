# banterd

The Mac side of banter. One binary, five commands:

| command | what it does | runs as |
|---|---|---|
| `banterd serve` | protocol v1 over stdin/stdout ([docs/protocol.md](../docs/protocol.md)); what the app runs over SSH | `ssh <mac> banterd serve`, so it inherits sshd's Full Disk Access |
| `banterd mcp` | an MCP server over stdin/stdout with `list_chats`, `read_chat`, `search_messages`, `get_attachment`, `find_contact`, `check_access` and `send_message` | `ssh <mac> banterd mcp`, from an MCP bridge |
| `banterd agent` | holds the Automation and Accessibility grants in your login session and does what `serve` and `mcp` ask, one action at a time, on a `0600` Unix socket | a LaunchAgent |
| `banterd grants` | asks macOS, as the running agent, for those two grants | you, at the Mac |
| `banterd doctor` | what works right now, as JSON: database, Contacts, agent, grants, signing. Read-only; prompts for nothing | anyone |

`serve` and `mcp` only read: chat.db opened read-only (WAL-aware), AddressBook read-only, attachments read in place. They never write to anything of Messages'. Every write goes to `banterd agent`, and `serve` answers it only once the matching row shows up in chat.db.

They read WhatsApp for Mac the same way when it is installed: its `ChatStorage.sqlite` (and the `ContactsV2.sqlite` and `LID.sqlite` beside it, for names and numbers) opened read-only, never written, checkpointed or locked, and watched with its `-wal` for live events. Its chats come into the same list as Messages', with `service: "WhatsApp"` and `whatsapp:` ids. WhatsApp only syncs while it is open on the Mac. Set `BANTERD_WHATSAPP` to read a store somewhere else.

## How writes reach Messages

- **New conversations** (`chat.create`, and MCP `send_message` to people without a conversation): Messages' own New Message window, through Accessibility. Messages' AppleScript can't start a group on macOS 26 (its dictionary makes chats read-only), so the agent opens an `imessage://open?addresses=…` link in the background, checks every recipient in the To field and the service the composer names, sets the text and presses Return. It never presses Return on a recipient Messages can't reach, or on SMS unless asked, and discards the draft whenever it stops. People who already have a chat (one person, or a group with exactly them) get a plain send there instead.
- **Sends** (`send.text`, `send.file`, MCP `send_message`): Messages' AppleScript, called as handlers with real Apple event parameters, so no text is ever spliced into a script. Needs the Automation grant ("banterd wants to control Messages").
- **WhatsApp** (`send.text` and `send.file` to a `whatsapp:` chat, MCP `send_message` likewise): WhatsApp for Mac's own window through Accessibility, in the background. The agent opens a one-to-one chat with WhatsApp's `whatsapp://send?phone=` link without bringing WhatsApp forward, and a group by pressing its row in WhatsApp's chat list (paging the list until it shows); it checks that the chat header names that chat, puts the text in the empty composer (waiting a moment when it holds a link, so WhatsApp can fetch the link's preview) and posts Return to WhatsApp, then pages the list back and goes back to the chat WhatsApp showed (or closes the chat if it showed none). It never touches a draft. Reactions, replies and read marks open the chat the same way and act on the message's bubble through its own menu (Reply, React and its emoji picker), and opening a chat marks it read. A file is pasted into the chat's empty composer (the clipboard is put back right after), which opens WhatsApp's send editor for that chat; banterd checks the editor names that chat and presses its Send. All of these need the Accessibility grant, an unlocked screen and WhatsApp running (`whatsapp.send.text` and the others say `no_grant`, `locked` or `whatsapp_down` otherwise). Edits, deletes and downloads aren't built for WhatsApp yet.
- **Rich actions** (`react`, `reply`, `edit`, `unsend`, `chat.markRead`, `typing.set`, `attachment.download`, and the incoming `typing` event): Messages' own window through Accessibility, the way Beeper's platform-imessage targets it. The agent opens the message with an `imessage:open?message-guid=p:N/GUID` link without bringing Messages forward, finds the selected bubble in the transcript, and runs its React, Reply, Edit or Undo Send action. (On macOS 26.7 the bubble's own Reply… action does nothing while Messages is in the background, so reply falls back to the bubble's context menu, and types only once the reply view is open.) Messages' link selects only text bubbles: for a photo or other attachment it scrolls the message to the middle of the transcript without selecting it, so serve tells the agent the part's time, side, kind and file name, and which of that minute's parts it is, and the agent takes the bubble that matches (refusing rather than guessing when several do). Mark as Read is the conversation row's own action; Messages lists only the rows on screen, so a selected chat scrolled out of view is paged into view first and the list put back after. A 1:1 chat opens by its address percent-encoded (a bare `+` reaches Messages as a space, and it starts a New Message instead); a New Message it opens anyway is deleted, and Mark as Read falls back to the chat's newest message's link. When an action fails, its error message and the agent log (`~/Library/Logs/banterd/agent.log`) name the Accessibility step that broke, never the message text. One queue, one action at a time. `attachment.download` presses the bubble of a photo or file the Mac hasn't downloaded, Messages' own "Click to Download" (seeing the bubble isn't enough, and no menu offers it), and dismisses the alert Messages shows when it can't. A draft you were typing on the Mac is put back afterwards. Needs the Accessibility grant, an unlocked screen and Messages running; the capabilities say `no_grant`, `locked` or `messages_down` otherwise, and nothing reaches the UI.

## Build

On a Mac with Xcode or the Command Line Tools (Swift 5.10 or later):

```sh
swift build -c release --package-path banterd
swift test --package-path banterd
install -m 0755 banterd/.build/release/banterd ~/.local/bin/banterd
```

The core library and the tests also build on Linux (`swift test --package-path banterd`), against synthetic databases the tests make; the Mac-only parts (ImageIO, AppleScript, Accessibility) compile out there.

## Setting up the Mac

`serve` and `mcp` need nothing beyond Full Disk Access for `sshd` (see the top-level README). The steps below are for the agent, and need you at the Mac, because macOS asks you in person.

### 1. Sign banterd with a stable identity

macOS ties the Automation and Accessibility grants to the binary's code signature. An ad-hoc signature changes with every build, so the grants would reset each time. Sign with one identity and one identifier, every build:

1. Check for an identity: `security find-identity -v -p codesigning`. If it lists one you want to use (an Apple Development or Developer ID certificate), skip to 4.
2. Otherwise make a local one, in Terminal at the Mac: `banterd/scripts/make-signing-identity.sh`. (Or by hand: Keychain Access › Certificate Assistant › Create a Certificate…, Name `banterd local signing`, Identity Type **Self Signed Root**, Certificate Type **Code Signing**, Create.) It goes in your login keychain.
3. `security find-identity -p codesigning` lists it as `CSSMERR_TP_NOT_TRUSTED`; sign with it by its SHA-1 from that list. The grants follow the designated requirement (identifier and certificate), not trust. If codesign refuses it, open the certificate in Keychain Access › Trust and set Code Signing to **Always Trust**.
4. Sign, and check. The first time, macOS asks for your login keychain password ("codesign wants to access key"): enter it and click **Always Allow**, and later signs don't ask. Over SSH the login keychain is locked, so sign in Terminal at the Mac (or a shell started in your login session, such as a tmux server Terminal started):

   ```sh
   id=$(security find-identity -p codesigning | awk '/"banterd local signing"/ { print $2; exit }')
   codesign --force --sign "$id" --identifier dev.banter.banterd ~/.local/bin/banterd
   codesign -dv --verbose=2 ~/.local/bin/banterd    # Identifier=dev.banter.banterd, Authority=banterd local signing
   banterd doctor | plutil -extract signing json -o - -
   ```

Re-sign the same way after every install, then restart the agent (step 2's `kickstart`).

### 2. Install the LaunchAgent

```sh
mkdir -p ~/Library/Logs/banterd
sed -e "s|__BANTERD__|$HOME/.local/bin/banterd|" -e "s|__LOGDIR__|$HOME/Library/Logs/banterd|" \
    banterd/launchd/dev.banter.banterd.agent.plist > ~/Library/LaunchAgents/dev.banter.banterd.agent.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.banter.banterd.agent.plist
launchctl print gui/$(id -u)/dev.banter.banterd.agent | grep -E 'state|pid'
```

It runs only in your graphical login session (`Aqua`), and its socket is `~/Library/Application Support/banterd/run/agent.sock`, mode `0600` in a `0700` folder; it answers only your own user. After re-signing: `launchctl kickstart -k gui/$(id -u)/dev.banter.banterd.agent`. To remove it: `launchctl bootout gui/$(id -u)/dev.banter.banterd.agent` and delete the plist.

### 3. Grant Automation and Accessibility

With Messages open and you at the Mac (over SSH works, the prompts appear on the Mac's screen):

```sh
banterd grants
```

- Accessibility: click **Open System Settings** on the prompt, and in Privacy & Security › Accessibility turn on **banterd**. macOS asks for your password (or Touch ID) to change it.
- Automation: "“banterd” wants access to control “Messages”". Click **Allow**. If you missed it, it's under System Settings › Privacy & Security › Automation › banterd › Messages.

Both grants belong to the signature: sign with the stable identity before granting, or they reset at the next re-sign.

Then `banterd doctor`: `agent.capabilities` should read `ok` for every method, and `agent.session` should show `accessibility_trusted: true` and `automation: "granted"`. Nothing else in banterd ever prompts: `doctor`, `serve` and `mcp` only look.

### 4. Point the MCP bridge at banterd

In the bridge's server list, replace the old iMessage MCP's command with `banterd mcp` over the same SSH line (`ssh -T -o BatchMode=yes <mac> <path>/banterd mcp`). The tool names differ from the old server's; Executor's approval on `send_message` stays as it is.

## Testing it together

Everything here sends real messages or acts in real chats, so do it with the Mac's owner watching, in a chat with someone who agreed to it (best: a second Apple ID or device of your own). Run banter or `banterd serve` by hand from another machine and watch the Mac's screen.

Before you start: `banterd doctor` shows every capability `ok`; Messages open on the test chat's neighbour, with a half-typed draft in some other chat (to check drafts survive).

1. **Plain send.** `send.text` "banter test 1". Expect `confirmed` within 15 s, the message on the other device, and `message.added` in the stream. Retry the same `client_id`: the same result, nothing sent twice.
2. **File.** `send.file` with a small JPEG, in two chunks; drop the connection after the first chunk and reconnect: `send.file` answers the offset to resume from. Expect `confirmed` once the transfer finishes.
3. **Locked screen.** Lock the Mac. `capabilities.changed` arrives with rich methods `locked` and sends `unknown`. Try `send.text` (Q6: does a locked Mac send?) and note the result. Unlock.
4. **React.** `react` love on the other side's last message, then `remove: true`. Watch the bubble get and lose the heart; expect `message.changed` with `what: "reactions"` each time.
5. **Reply.** `reply` to a message; expect a threaded reply on the other device, `reply_to` set.
6. **Edit.** `edit` your message from step 1; the other device shows "Edited"; `message.changed` with `what: "edit"` and the old text in `edits`. Edit an hour-old message: `refused`.
7. **Unsend.** Send "banter test 7", `unsend` it within two minutes: gone on the other device, `what: "unsend"`. Try again after two minutes: `refused`.
8. **Mark read.** Have the other side send something, then `chat.markRead`: the unread badge clears on the Mac and the result carries the chat with `unread: 0`.
9. **Typing.** `typing.set on: true`: the other device shows the typing bubble; `on: false` clears it. Type on the other device while the chat is the one the agent last opened: `typing` events arrive.
10. **Drafts and focus.** Through all of it, Messages never came to the front over what you were doing, and the half-typed draft is still there.
11. **Missing grant.** Turn Accessibility off for banterd: rich methods become `no_grant` and fail before touching the UI. Quit Messages: `messages_down`. Turn it back on.

Record pass or fail per step (and the macOS version); don't paste message contents into issues.

## Layout

- `Sources/BanterCore`: the chat.db reader (typedstream `attributedBody` and `message_summary_info` decoding, reaction folding, edits and unsends), AddressBook names and photos, attachments (HEIC to JPEG and thumbnails through ImageIO), the WhatsApp store reader (its own change feed folded into the cursor), the change feed (cursor, replay), client id dedupe, `serve`, `mcp`, the agent and its Messages drivers.
- `Sources/banterd`: the command line.
- `Tests/BanterCoreTests`: tests against synthetic chat.db and AddressBook databases built on the fly. Nothing in this repository comes from a real Mac.
