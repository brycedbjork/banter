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
    signal searchRequested(bool inChat)
    signal helpRequested()
    signal backRequested()

    function focusComposer() {
        picked = -1
        if (backend.currentChat !== "")
            composer.forceActiveFocus()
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
            if (!a.replyAvailable) { error = backend.explainCapability("reply") }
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
        } else if (action === "open") {
            if (row.attachments.length) backend.openAttachment(row.attachments[0].guid)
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
            pane.picked = -1
            pane.replyTo = null
            pane.editing = null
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
        visible: backend.currentChat === ""
        text: qsTr("Pick a conversation · ctrl j / k")
        color: theme.muted
        font.family: theme.font
        font.pixelSize: 12
    }

    ColumnLayout {
        anchors.fill: parent
        spacing: 0
        visible: backend.currentChat !== ""

        // Header ------------------------------------------------------------
        RowLayout {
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
                Text {
                    Layout.fillWidth: true
                    elide: Text.ElideRight
                    text: backend.currentChatInfo.subtitle || ""
                    color: theme.muted
                    font.family: theme.font
                    font.pixelSize: 11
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
        ListView {
            id: messages
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            height: Math.min(parent.height, contentHeight + topMargin + bottomMargin)
            clip: true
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
                actions: index === pane.picked ? pane.pickedActions : ({})
                menuAbove: {
                    if (index !== pane.picked) return false
                    const bottom = y - messages.contentY + height
                    return bottom + 260 > messages.height && y - messages.contentY > 320
                }
                onPickAction: (action, argument) => pane.doAction(action, argument)
                TapHandler {
                    acceptedButtons: Qt.LeftButton
                    onDoubleTapped: if (parent.type === "message" || parent.type === "pending") pane.pick(parent.index)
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
                else if (event.text === "y") { pane.doAction("copy") }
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
                        text: pane.editing ? qsTr("Editing") : pane.replyTo ? qsTr("Replying to %1").arg(pane.replyTo.sender) : ""
                        color: theme.muted
                        font.family: theme.font
                        font.pixelSize: 12
                    }
                    Text {
                        Layout.fillWidth: true
                        elide: Text.ElideRight
                        text: pane.editing ? pane.editing.text : pane.replyTo ? pane.replyTo.text : ""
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
                                text: backend.currentChatInfo.sms ? qsTr("Text message to %1").arg(backend.currentChatInfo.name || "")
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
                                } else if (event.key === Qt.Key_Escape) {
                                    if (pane.replyTo || pane.editing) {
                                        if (pane.editing) composer.text = ""
                                        pane.replyTo = null; pane.editing = null
                                    } else if (pane.narrow) {
                                        pane.backRequested()
                                    }
                                    event.accepted = true
                                } else if (event.key === Qt.Key_Up && composer.length === 0 && !alt) {
                                    const guid = backend.lastEditable()
                                    if (guid) {
                                        const index = backend.thread.indexOf("m:" + guid)
                                        pane.pick(index)
                                        pane.doAction("edit")
                                    }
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
                           : [qsTr("1–6 tapback"), qsTr("r reply"), qsTr("e edit"), qsTr("u unsend"), qsTr("y copy"), qsTr("esc back to typing")])
                        : [qsTr("↑ edit last"), qsTr("alt ↑↓ pick a message"), qsTr("⇧↵ new line"), qsTr("ctrl o attach"), qsTr("ctrl v paste image")]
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
