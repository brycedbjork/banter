import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// The open conversation: its header, what the Mac can't do right now, the
// messages, and the composer. Alt ↑↓ picks a message to act on; esc returns
// to typing.
Rectangle {
    id: pane
    color: theme.bg
    property bool narrow: false
    property bool blocked: false
    property int picked: -1
    property var pickedActions: ({})
    property var replyTo: null   // { guid, part, sender, text }
    property var editing: null   // { guid, part, text }
    // ctrl n: the To row is up while people are being picked; a new chat's
    // first message shows here until the Mac confirms it.
    readonly property bool composing: backend.composing
    readonly property bool newChat: !!backend.currentChatInfo.isNew
    property int suggestion: 0
    property bool navigated: false
    property string shownChat: ""
    signal searchRequested(bool inChat)
    signal helpRequested()
    signal backRequested()
    signal imageRequested(string guid) // show this photo in the lightbox

    // A word beside a message for a moment ("Copied"), in its empty side.
    property string flashGuid: ""
    property string flashText: ""
    function flash(guid, text) {
        flashText = text
        flashGuid = guid
        flashTimer.restart()
    }
    Timer { id: flashTimer; interval: 1400; onTriggered: pane.flashGuid = "" }

    function focusComposer() {
        picked = -1
        if (backend.currentChat !== "" || composing)
            composer.forceActiveFocus()
    }

    function newMessage() {
        backend.startCompose()
        toField.text = ""
        Qt.callLater(focusTo)
    }

    function focusTo() {
        picked = -1
        if (composing)
            toField.forceActiveFocus()
    }

    // The highlighted suggestion, or what was typed as it is.
    function pickRecipient() {
        const list = backend.suggestions
        const typed = toField.text.trim()
        let error = ""
        if (list.length && (typed || navigated)) {
            const s = list[Math.max(0, Math.min(suggestion, list.length - 1))]
            error = backend.addRecipient(s.handle, s.name)
        } else if (typed) {
            error = backend.addRecipient(typed, "")
        } else {
            return
        }
        if (error) {
            toast(error)
            return
        }
        toField.text = ""
        suggestion = 0
        navigated = false
    }

    function toast(message) {
        toastText.text = message
        toastBox.visible = true
        toastTimer.restart()
    }

    function showMessage(index) {
        messages.stick = false
        messages.positionViewAtIndex(index, ListView.Center)
        pick(index)
    }

    function attach() {
        const error = backend.attachFile()
        if (error) toast(error)
    }

    function isPickable(index) {
        const row = backend.thread.get(index)
        return row.type === "message" || row.type === "pending"
    }

    function pick(index) {
        picked = index
        const row = backend.thread.get(index)
        pickedActions = row.type === "message" ? backend.messageActions(row.guid) : ({})
        if (index >= 0) {
            messages.positionViewAtIndex(index, ListView.Contain)
            pickKeys.forceActiveFocus()
        }
    }

    // The hint row for a picked message: only what can be done to it, with the
    // reason when something can't (the strip beside the bubble leaves those out).
    function pickHints(a) {
        // Keys first; a held or not-yet-granted tapback or reply says why. An
        // edit or unsend window that has passed just drops out.
        const hints = [qsTr("↑↓ move")]
        hints.push(a.reactAvailable === true ? (a.glyphs ? qsTr("1–6 react") : qsTr("1–6 tapback")) : (a.reactNote || ""))
        if (a.replyAvailable === true) hints.push(qsTr("r reply"))
        if (a.text) hints.push(qsTr("c copy"))
        if (a.showEdit === true && a.canEdit === true) hints.push(qsTr("e edit"))
        if (a.showUnsend === true && a.canUnsend === true) hints.push(qsTr("u unsend"))
        if (a.receipt) hints.push(a.receipt)
        return hints.filter(h => !!h)
    }

    function movePick(step) {
        let index = picked < 0 ? backend.thread.count : picked
        do { index += step } while (index >= 0 && index < backend.thread.count && !isPickable(index))
        if (index < 0)
            return
        if (index >= backend.thread.count) {
            focusComposer()
            return
        }
        pick(index)
    }

    function doAction(action, argument) {
        const row = backend.thread.get(picked)
        if (!row.key)
            return
        if (row.type === "pending") {
            if (action === "cancel") { backend.cancelOutbox(row.clientId); focusComposer() }
            else if (action === "retry") backend.retryOutbox(row.clientId)
            return
        }
        const a = pickedActions
        let error = ""
        if (action === "react") {
            error = backend.react(row.guid, row.part, argument)
            if (!error) focusComposer()
        } else if (action === "reply") {
            if (!a.replyAvailable) { error = a.replyWhyNot }
            else {
                editing = null
                replyTo = { guid: row.guid, part: row.part, text: row.text || (row.attachments.length ? qsTr("Photo") : ""),
                            sender: row.fromMe ? qsTr("yourself") : (row.sender || backend.currentChatInfo.name.split(" ")[0]) }
                focusComposer()
            }
        } else if (action === "edit") {
            if (!a.canEdit) error = a.editWhyNot
            else {
                replyTo = null
                editing = { guid: row.guid, part: a.part, text: a.text }
                composer.text = a.text
                focusComposer()
                composer.cursorPosition = composer.length
            }
        } else if (action === "unsend") {
            if (!a.canUnsend) error = a.unsendWhyNot
            else { error = backend.unsend(row.guid, a.part); if (!error) focusComposer() }
        } else if (action === "copy") {
            backend.copyText(a.text)
            flash(row.guid, qsTr("Copied"))
            focusComposer() // done with the message
        } else if (action === "download") {
            const missing = backend.missingAttachment(row.guid)
            if (!missing) error = qsTr("Everything in this message is on the Mac.")
            else error = backend.downloadAttachment(missing)
        } else if (action === "open") {
            if (row.attachments.length) {
                const first = row.attachments[0]
                if (first.image) imageRequested(first.guid)
                else backend.openAttachment(first.guid)
            }
        }
        if (error) toast(error)
    }

    function submit() {
        const text = composer.text
        if (!text.trim().length)
            return
        let error = ""
        if (editing) error = backend.edit(editing.guid, editing.part, text)
        else if (replyTo) error = backend.sendReply(replyTo.guid, replyTo.part, text)
        else if (composing) error = backend.sendCompose(text)
        else error = backend.sendText(text)
        if (error) {
            toast(error)
            return
        }
        composer.text = ""
        replyTo = null
        editing = null
        messages.stick = true
        backend.setTyping(false)
    }

    Connections {
        target: backend
        function onCurrentChatChanged() {
            // Picking people moves between chats; what's typed stays.
            const keep = backend.composing || pane.shownChat.startsWith("new:")
            pane.shownChat = backend.currentChat
            pane.picked = -1
            pane.replyTo = null
            pane.editing = null
            if (!keep)
                composer.text = ""
            messages.stick = true
            Qt.callLater(messages.positionViewAtEnd)
        }
        function onNoticeChanged() { if (backend.notice) pane.toast(backend.notice) }
    }
    Connections {
        target: backend
        enabled: pane.picked >= 0
        function onTickChanged() {
            const row = backend.thread.get(pane.picked)
            if (row.type === "message")
                pane.pickedActions = backend.messageActions(row.guid)
        }
    }

    Text {
        anchors.centerIn: parent
        visible: backend.currentChat === "" && !pane.composing
        text: qsTr("Pick a conversation · ctrl j / k · ctrl n new")
        color: theme.muted
        font.family: theme.font
        font.pixelSize: 12
    }

    ColumnLayout {
        anchors.fill: parent
        spacing: 0
        visible: backend.currentChat !== "" || pane.composing

        // To: who a new message goes to ---------------------------------------
        RowLayout {
            objectName: "toRow"
            visible: pane.composing
            Layout.fillWidth: true
            Layout.leftMargin: 22
            Layout.rightMargin: 22
            Layout.topMargin: 14
            Layout.bottomMargin: 14
            spacing: 10

            KeyChip {
                visible: pane.narrow
                Layout.alignment: Qt.AlignTop
                text: "‹ esc"
                onClicked: { backend.cancelCompose(); pane.focusComposer() }
            }
            Text {
                Layout.alignment: Qt.AlignTop
                topPadding: 6
                text: qsTr("To:")
                color: theme.muted
                font.family: theme.font
                font.pixelSize: 13
            }
            Flow {
                id: chips
                Layout.fillWidth: true
                spacing: 6
                Repeater {
                    model: backend.recipients
                    delegate: Rectangle {
                        required property var modelData
                        required property int index
                        objectName: "recipientChip"
                        implicitWidth: chipText.implicitWidth + 18
                        implicitHeight: 28
                        color: theme.selection
                        border.color: theme.accent
                        radius: Math.min(4, theme.radius)
                        Text {
                            id: chipText
                            anchors.centerIn: parent
                            text: modelData.name || modelData.handle
                            color: theme.fg
                            font.family: theme.font
                            font.pixelSize: 12
                        }
                        TapHandler { onTapped: backend.removeRecipient(index) }
                    }
                }
                TextInput {
                    id: toField
                    objectName: "toField"
                    width: Math.min(chips.width, Math.max(200, contentWidth + 24))
                    height: 28
                    verticalAlignment: TextInput.AlignVCenter
                    color: theme.fg
                    selectionColor: theme.selection
                    selectedTextColor: theme.fg
                    font.family: theme.font
                    font.pixelSize: 13
                    clip: true
                    enabled: !pane.blocked

                    Text {
                        anchors.verticalCenter: parent.verticalCenter
                        visible: !toField.text && !toField.preeditText
                        text: backend.recipients.length ? qsTr("Add someone else") : qsTr("Name, number or email")
                        color: theme.muted
                        font: toField.font
                    }

                    onTextChanged: {
                        pane.suggestion = 0
                        pane.navigated = false
                        backend.searchRecipients(text)
                    }

                    Keys.onPressed: (event) => {
                        const n = backend.suggestions.length
                        if (event.key === Qt.Key_Down) {
                            pane.suggestion = pane.navigated ? Math.min(pane.suggestion + 1, n - 1) : 0
                            pane.navigated = n > 0
                        } else if (event.key === Qt.Key_Up) {
                            pane.suggestion = Math.max(pane.suggestion - 1, 0)
                            pane.navigated = n > 0
                        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                            if (toField.text.trim() || pane.navigated) pane.pickRecipient()
                            else if (backend.recipients.length) pane.focusComposer()
                        } else if (event.key === Qt.Key_Tab) {
                            if (toField.text.trim()) pane.pickRecipient()
                            else if (backend.recipients.length) pane.focusComposer()
                        } else if (event.text === "," && toField.text.trim()) {
                            pane.pickRecipient()
                        } else if (event.key === Qt.Key_Backspace && toField.text === "") {
                            backend.removeRecipient(-1)
                        } else if (event.key === Qt.Key_Escape) {
                            if (toField.text) toField.text = ""
                            else { backend.cancelCompose(); pane.focusComposer() }
                        } else {
                            return
                        }
                        event.accepted = true
                    }
                }
            }
            KeyChip {
                visible: !pane.narrow
                Layout.alignment: Qt.AlignTop
                text: qsTr("esc cancel")
                onClicked: { backend.cancelCompose(); pane.focusComposer() }
            }
        }

        // Header ------------------------------------------------------------
        RowLayout {
            visible: !pane.composing
            Layout.fillWidth: true
            Layout.leftMargin: 22
            Layout.rightMargin: 22
            Layout.topMargin: 14
            Layout.bottomMargin: 14
            spacing: 12

            KeyChip {
                visible: pane.narrow
                text: "‹ esc"
                count: backend.currentChatInfo.unreadElsewhere || 0
                onClicked: pane.backRequested()
            }
            ContactPhoto {
                size: 34
                photo1: backend.currentChatInfo.photo1 || ""
                photo2: backend.currentChatInfo.photo2 || ""
                glyph: backend.currentChatInfo.glyph || ""
                outline: theme.bg
            }
            ColumnLayout {
                Layout.fillWidth: true
                spacing: 2
                Text {
                    Layout.fillWidth: true
                    elide: Text.ElideRight
                    text: backend.currentChatInfo.name || ""
                    color: theme.fg
                    font.family: theme.font
                    font.pixelSize: 14
                    font.bold: true
                }
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 5
                    ServiceIcon {
                        visible: !backend.currentChatInfo.isNew && !!backend.currentChatInfo.service
                        service: backend.currentChatInfo.service || ""
                        color: theme.muted
                        implicitWidth: 11
                        implicitHeight: 11
                    }
                    Text {
                        Layout.fillWidth: true
                        elide: Text.ElideRight
                        text: backend.currentChatInfo.subtitle || ""
                        color: theme.muted
                        font.family: theme.font
                        font.pixelSize: 11
                    }
                }
            }
            KeyChip { text: qsTr("ctrl f find"); onClicked: pane.searchRequested(true) }
            KeyChip { visible: !pane.narrow; text: qsTr("? keys"); onClicked: pane.helpRequested() }
        }
        Rectangle { Layout.fillWidth: true; implicitHeight: 1; color: theme.line }

        // Banners: locked, then offline -----------------------------------------
        StatusBanner {
            Layout.fillWidth: true
            visible: backend.connectionState === "live" && backend.locked
            label: qsTr("LOCKED")
            labelColor: theme.accent
            background: Qt.rgba(theme.selection.r, theme.selection.g, theme.selection.b, theme.light ? 0.6 : 0.9)
            title: qsTr("%1's screen is locked. Messages still arrive and plain messages still send.").arg(backend.host)
            detail: qsTr("Tapbacks, replies, edits, unsends and mark-as-read are held here until it's unlocked.")
            side: backend.heldCount > 0 ? qsTr("%n held", "", backend.heldCount) : ""
        }
        StatusBanner {
            Layout.fillWidth: true
            visible: backend.connectionState === "live" && !backend.locked && backend.needsAccessibility
            label: qsTr("SETUP")
            labelColor: theme.accent
            background: theme.side
            title: qsTr("Tapbacks, replies, edits, unsends and mark-as-read need Accessibility on %1.").arg(backend.host)
            detail: qsTr("Turn on banterd in System Settings › Privacy & Security › Accessibility there. Reading and plain messages work now.")
        }
        StatusBanner {
            Layout.fillWidth: true
            visible: backend.connectionState === "offline"
            label: qsTr("OFFLINE")
            labelColor: theme.red
            background: theme.bg
            lineColor: theme.red
            title: qsTr("Can't reach %1: %2").arg(backend.host).arg(backend.lastError || qsTr("no answer"))
            detail: (backend.retryIn > 0 ? qsTr("Showing what's saved on this machine. Retrying in %1s.").arg(backend.retryIn)
                                         : qsTr("Showing what's saved on this machine. Retrying now."))
                    + (backend.lastSynced ? " " + qsTr("Last synced %1.").arg(backend.lastSynced) : "")
            chip: qsTr("ctrl r retry")
            onChipClicked: backend.retryNow()
        }

        // Messages -------------------------------------------------------------
        // The list sits on the composer and grows upward, as in Messages, until
        // it fills the pane and scrolls.
        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true

        Column {
            anchors.centerIn: parent
            spacing: 6
            visible: backend.thread.count === 0 && (pane.composing || pane.newChat)
            Text {
                anchors.horizontalCenter: parent.horizontalCenter
                text: qsTr("New message")
                color: theme.fg2
                font.family: theme.font
                font.pixelSize: 14
                font.bold: true
            }
            Text {
                anchors.horizontalCenter: parent.horizontalCenter
                text: backend.recipients.length === 0 ? qsTr("Type a name, number or email above")
                    : backend.recipients.length > 1 ? qsTr("Sending starts a group with these people")
                    : qsTr("Sending starts a conversation")
                color: theme.muted
                font.family: theme.font
                font.pixelSize: 12
            }
        }

        // People to add, under the To row.
        Rectangle {
            objectName: "suggestions"
            z: 3
            visible: pane.composing && toField.activeFocus && backend.suggestions.length > 0
            anchors.top: parent.top
            anchors.left: parent.left
            anchors.leftMargin: 22
            width: Math.min(parent.width - 44, 460)
            height: suggestionColumn.implicitHeight + 2
            color: theme.raised
            border.color: theme.line
            radius: Math.min(4, theme.radius)

            Column {
                id: suggestionColumn
                x: 1
                y: 1
                width: parent.width - 2
                Repeater {
                    model: backend.suggestions
                    delegate: Rectangle {
                        required property var modelData
                        required property int index
                        readonly property bool current: index === pane.suggestion && (pane.navigated || toField.text.trim() !== "")
                        width: suggestionColumn.width
                        height: 46
                        color: current ? theme.selection : "transparent"
                        Rectangle { visible: parent.current; width: 3; height: parent.height; color: theme.accent }
                        RowLayout {
                            anchors.fill: parent
                            anchors.leftMargin: 14
                            anchors.rightMargin: 14
                            spacing: 10
                            ContactPhoto {
                                size: 28
                                photo1: modelData.photo || ""
                                glyph: modelData.glyph || ""
                                outline: theme.raised
                            }
                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: 1
                                Text {
                                    Layout.fillWidth: true
                                    elide: Text.ElideRight
                                    text: modelData.raw ? qsTr("Send to %1").arg(modelData.handle) : (modelData.name || modelData.handle)
                                    color: theme.fg
                                    font.family: theme.font
                                    font.pixelSize: 13
                                }
                                Text {
                                    Layout.fillWidth: true
                                    visible: !modelData.raw && !!modelData.name
                                    elide: Text.ElideRight
                                    text: modelData.handle
                                    color: theme.muted
                                    font.family: theme.font
                                    font.pixelSize: 11
                                }
                            }
                        }
                        TapHandler {
                            onTapped: {
                                pane.suggestion = index
                                pane.navigated = true
                                pane.pickRecipient()
                                toField.forceActiveFocus()
                            }
                        }
                    }
                }
            }
        }

        ListView {
            id: messages
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            height: Math.min(parent.height, contentHeight + topMargin + bottomMargin)
            clip: true
            objectName: "messages"
            model: backend.thread
            spacing: 6
            property bool stick: true
            topMargin: 20
            bottomMargin: 12
            boundsBehavior: Flickable.StopAtBounds
            ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

            onCountChanged: if (stick) Qt.callLater(positionViewAtEnd)
            onHeightChanged: if (stick) Qt.callLater(positionViewAtEnd)
            onMovementEnded: stick = atYEnd
            onAtYBeginningChanged: if (atYBeginning && moving && backend.hasMore) backend.loadOlder()

            delegate: MessageRow {
                picked: index === pane.picked
                flash: pane.flashGuid !== "" && guid === pane.flashGuid ? pane.flashText : ""
                actions: index === pane.picked ? pane.pickedActions : ({})
                menuAbove: {
                    if (index !== pane.picked) return false
                    const bottom = y - messages.contentY + height
                    return bottom + 260 > messages.height && y - messages.contentY > 320
                }
                onPickAction: (action, argument) => pane.doAction(action, argument)
                onViewImage: (guid) => pane.imageRequested(guid)
                onOpenFile: (guid) => backend.openAttachment(guid)
                onDownloadRequested: (guid) => { const error = backend.downloadAttachment(guid); if (error) pane.toast(error) }
                TapHandler {
                    acceptedButtons: Qt.LeftButton
                    onDoubleTapped: if (parent.type === "message" || parent.type === "pending") pane.pick(parent.index)
                }
                // Right-click opens the same tapbacks and actions, as in Messages.
                TapHandler {
                    acceptedButtons: Qt.RightButton
                    onTapped: if (parent.type === "message" || parent.type === "pending") pane.pick(parent.index)
                }
            }

            footer: Item {
                width: ListView.view.width
                height: backend.typingName ? 44 : 0
                visible: !!backend.typingName
                Row {
                    x: 22
                    y: 10
                    spacing: 10
                    Rectangle {
                        width: 42
                        height: 28
                        color: theme.recv
                        Row {
                            anchors.centerIn: parent
                            spacing: 5
                            Repeater {
                                model: 3
                                delegate: Rectangle {
                                    required property int index
                                    width: 6; height: 6
                                    color: theme.muted
                                    SequentialAnimation on opacity {
                                        loops: Animation.Infinite
                                        running: !!backend.typingName
                                        PauseAnimation { duration: index * 200 }
                                        NumberAnimation { from: 0.3; to: 1; duration: 360 }
                                        NumberAnimation { from: 1; to: 0.3; duration: 360 }
                                        PauseAnimation { duration: 480 - index * 200 }
                                    }
                                }
                            }
                        }
                    }
                    Text {
                        anchors.verticalCenter: parent.verticalCenter
                        text: qsTr("%1 is typing").arg(backend.typingName)
                        color: theme.muted
                        font.family: theme.font
                        font.pixelSize: 11
                    }
                }
            }
        }
        }

        // Pick mode keys: act on the picked message.
        Item {
            id: pickKeys
            Keys.onPressed: (event) => {
                const alt = event.modifiers & Qt.AltModifier
                const row = backend.thread.get(pane.picked)
                if (event.key === Qt.Key_Up) { pane.movePick(-1) }
                else if (event.key === Qt.Key_Down) { pane.movePick(1) }
                else if (event.key === Qt.Key_Escape) { pane.focusComposer() }
                else if (row.type === "pending") {
                    if (event.text === "x") pane.doAction("cancel")
                    else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) pane.doAction("retry")
                    else return
                }
                else if (event.text >= "1" && event.text <= "6") { pane.doAction("react", ["love", "like", "dislike", "laugh", "emphasize", "question"][parseInt(event.text) - 1]) }
                else if (event.text === "r" || event.key === Qt.Key_Return) { pane.doAction("reply") }
                else if (event.text === "e") { pane.doAction("edit") }
                else if (event.text === "u") { pane.doAction("unsend") }
                else if (event.text === "c" || event.text === "y") { pane.doAction("copy") }
                else if (event.text === "d") { pane.doAction("download") }
                else if (event.key === Qt.Key_Space) { pane.doAction("open") }
                else if (event.text === "?") { pane.helpRequested() }
                else if (event.text === "/") { pane.searchRequested(false) }
                else return
                event.accepted = true
            }
        }

        // Toast: why something didn't happen, or that it did.
        Rectangle {
            id: toastBox
            Layout.fillWidth: true
            Layout.leftMargin: 22
            Layout.rightMargin: 22
            Layout.bottomMargin: 8
            visible: false
            implicitHeight: toastText.implicitHeight + 14
            color: theme.raised
            border.color: theme.line
            Text {
                id: toastText
                x: 12
                anchors.verticalCenter: parent.verticalCenter
                width: parent.width - 24
                wrapMode: Text.Wrap
                color: theme.fg
                font.family: theme.font
                font.pixelSize: 12
            }
            Timer {
                id: toastTimer
                interval: 4500
                onTriggered: { toastBox.visible = false; backend.dismissNotice() }
            }
        }

        // Composer ---------------------------------------------------------------
        Rectangle { Layout.fillWidth: true; implicitHeight: 1; color: theme.line }
        ColumnLayout {
            Layout.fillWidth: true
            Layout.leftMargin: 22
            Layout.rightMargin: 22
            Layout.topMargin: 12
            Layout.bottomMargin: 14
            spacing: 8

            Rectangle {
                Layout.fillWidth: true
                visible: !!pane.replyTo || !!pane.editing
                implicitHeight: 28
                color: theme.side
                Rectangle { width: 3; height: parent.height; color: theme.accent }
                RowLayout {
                    anchors.fill: parent
                    anchors.leftMargin: 13
                    anchors.rightMargin: 10
                    spacing: 10
                    Text {
                        Layout.maximumWidth: parent.width * 0.4
                        elide: Text.ElideRight
                        maximumLineCount: 1
                        text: pane.editing ? qsTr("Editing") : pane.replyTo ? qsTr("Replying to %1").arg(pane.replyTo.sender) : ""
                        color: theme.muted
                        font.family: theme.font
                        font.pixelSize: 12
                    }
                    Text {
                        // One line, however long or many-lined the message is.
                        Layout.fillWidth: true
                        elide: Text.ElideRight
                        maximumLineCount: 1
                        textFormat: Text.PlainText
                        text: (pane.editing ? pane.editing.text : pane.replyTo ? pane.replyTo.text : "").replace(/\s+/g, " ")
                        color: theme.fg2
                        font.family: theme.font
                        font.pixelSize: 12
                    }
                    Text { text: "esc"; color: theme.muted; font.family: theme.font; font.pixelSize: 12 }
                }
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: 10

                Rectangle {
                    implicitWidth: 36
                    implicitHeight: 36
                    Layout.alignment: Qt.AlignBottom
                    color: "transparent"
                    border.color: theme.line
                    radius: Math.min(4, theme.radius)
                    Text { anchors.centerIn: parent; text: "+"; color: theme.muted; font.family: theme.font; font.pixelSize: 18 }
                    TapHandler { onTapped: pane.attach() }
                }

                Rectangle {
                    id: field
                    Layout.fillWidth: true
                    implicitHeight: Math.min(160, composer.implicitHeight + 4)
                    color: theme.raised
                    border.color: composer.activeFocus ? theme.accent : theme.line
                    border.width: 2
                    radius: Math.min(4, theme.radius)

                    Flickable {
                        id: flick
                        anchors.fill: parent
                        anchors.margins: 2
                        contentHeight: composer.implicitHeight
                        clip: true
                        boundsBehavior: Flickable.StopAtBounds
                        TextArea.flickable: TextArea {
                            id: composer
                            font.family: theme.font
                            font.pixelSize: 14
                            color: theme.fg
                            selectionColor: theme.selection
                            selectedTextColor: theme.fg
                            wrapMode: TextEdit.Wrap
                            leftPadding: 10
                            rightPadding: 10
                            topPadding: 8
                            bottomPadding: 8
                            background: null
                            enabled: !pane.blocked

                            Text {
                                x: composer.leftPadding
                                y: composer.topPadding
                                visible: composer.length === 0 && !composer.preeditText
                                text: pane.composing && backend.recipients.length === 0 ? qsTr("Pick who it's to first")
                                    : backend.currentChatInfo.sms ? qsTr("Text message to %1").arg(backend.currentChatInfo.name || "")
                                    : backend.currentChatInfo.service === "WhatsApp" ? qsTr("WhatsApp to %1").arg(backend.currentChatInfo.name || "")
                                    : qsTr("iMessage to %1").arg(backend.currentChatInfo.name || "")
                                color: theme.muted
                                font: composer.font
                            }

                            onTextChanged: backend.setTyping(length > 0)

                            Keys.onPressed: (event) => {
                                const alt = event.modifiers & Qt.AltModifier
                                const shift = event.modifiers & Qt.ShiftModifier
                                const ctrl = event.modifiers & Qt.ControlModifier
                                if ((event.key === Qt.Key_Return || event.key === Qt.Key_Enter) && !shift) {
                                    pane.submit(); event.accepted = true
                                } else if (alt && event.key === Qt.Key_Up) {
                                    pane.movePick(-1); event.accepted = true
                                } else if (event.key === Qt.Key_Escape && pane.composing && !pane.replyTo && !pane.editing) {
                                    pane.focusTo()
                                    event.accepted = true
                                } else if (event.key === Qt.Key_Escape) {
                                    if (pane.replyTo || pane.editing) {
                                        if (pane.editing) composer.text = ""
                                        pane.replyTo = null; pane.editing = null
                                    } else if (pane.narrow) {
                                        pane.backRequested()
                                    }
                                    event.accepted = true
                                } else if (event.key === Qt.Key_Up && composer.length === 0 && !alt) {
                                    // ↑ from an empty box walks up the thread; the picked
                                    // message takes 1–6, r, e, u, c. (Edit last is ↑ then e.)
                                    pane.movePick(-1)
                                    event.accepted = true
                                } else if (ctrl && event.key === Qt.Key_V && backend.clipboardHasImage()) {
                                    const error = backend.pasteImage()
                                    if (error) pane.toast(error)
                                    event.accepted = true
                                } else if (composer.length === 0 && event.text === "/") {
                                    pane.searchRequested(false); event.accepted = true
                                } else if (composer.length === 0 && event.text === "?") {
                                    pane.helpRequested(); event.accepted = true
                                }
                            }
                        }
                    }
                }

                Rectangle {
                    Layout.alignment: Qt.AlignBottom
                    implicitWidth: sendLabel.implicitWidth + 28
                    implicitHeight: 36
                    color: backend.currentChatInfo.sms ? theme.green : theme.accent
                    radius: Math.min(4, theme.radius)
                    Text {
                        id: sendLabel
                        anchors.centerIn: parent
                        text: pane.editing ? qsTr("↵ Save") : qsTr("↵ Send")
                        color: backend.currentChatInfo.sms ? theme.onGreen : theme.onAccent
                        font.family: theme.font
                        font.pixelSize: 12
                        font.bold: true
                    }
                    TapHandler { onTapped: pane.submit() }
                }
            }

            Flow {
                Layout.fillWidth: true
                spacing: 14
                Repeater {
                    model: pane.picked >= 0
                        ? (backend.thread.get(pane.picked).type === "pending"
                           ? [qsTr("↑↓ move"), qsTr("x cancel"), qsTr("↵ retry"), qsTr("esc back to typing")]
                           : pane.pickHints(pane.pickedActions))
                        : pane.composing ? [qsTr("↵ send"), qsTr("⇧↵ new line"), qsTr("esc back to To")]
                        : [qsTr("↑ pick a message"), qsTr("⇧↵ new line"), qsTr("ctrl o attach"), qsTr("ctrl v paste image")]
                    delegate: Text {
                        required property string modelData
                        text: modelData
                        color: theme.muted
                        font.family: theme.font
                        font.pixelSize: 11
                    }
                }
            }
        }
    }
}
