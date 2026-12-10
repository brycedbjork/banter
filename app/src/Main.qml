import QtQuick
import QtQuick.Controls
import QtQuick.Controls.Material
import QtQuick.Layouts

ApplicationWindow {
    id: win
    width: 1270
    height: 1000
    minimumWidth: 380
    minimumHeight: 420
    visible: !app.background
    title: backend.composing && !backend.currentChatInfo.name ? "banter · " + qsTr("New message")
         : backend.currentChatInfo.name ? "banter · " + backend.currentChatInfo.name : "banter"
    color: theme.bg
    font.family: theme.font

    Material.theme: theme.light ? Material.Light : Material.Dark
    Material.accent: theme.accent
    Material.foreground: theme.fg
    Material.background: theme.bg

    // Below about 760px the chat list hides and esc goes back to it.
    readonly property bool narrow: width < 760
    readonly property bool listVisible: !narrow || (backend.currentChat === "" && !backend.composing)
    readonly property bool threadVisible: !narrow || backend.currentChat !== "" || backend.composing
    readonly property bool overlayOpen: help.visible || search.visible || lightbox.visible || quitConfirm.visible || !backend.setupDone
    property bool quitting: false

    onActiveChanged: backend.windowActive = active
    Component.onCompleted: backend.windowActive = active

    // Closing the window hides it and banter keeps running, so notifications
    // keep coming; ctrl q quits.
    onClosing: (close) => {
        if (!quitting) {
            close.accepted = false
            win.hide()
        }
    }

    function toast(message) {
        if (message)
            thread.toast(message)
    }

    // Where the keys go when an overlay closes or a chat is left: the open chat's
    // composer, else the chat list's keys ("/", "?", arrows). The narrow layout
    // has no composer on screen then, so focus mustn't be handed to it.
    function restoreFocus() {
        if (backend.currentChat !== "" || backend.composing)
            thread.focusComposer()
        else
            listKeys.forceActiveFocus()
    }

    function openChat(guid) {
        if (!guid)
            return
        backend.openChat(guid)
        thread.focusComposer()
    }

    function requestQuit() {
        if (backend.queuedCount > 0 && !quitConfirm.visible) {
            quitConfirm.visible = true
            return
        }
        quitting = true
        Qt.quit()
    }

    function showWindow() {
        win.show()
        win.raise()
        win.requestActivate()
    }

    Connections {
        target: app
        function onActivateRequested() { win.showWindow() }
        function onQuickReplyRequested(chat) { quickReply.open(chat) }
    }

    Connections {
        target: backend
        function onShowChat(chat) {
            win.showWindow()
            win.openChat(chat)
        }
        function onQuickReplyRequested(chat) { quickReply.open(chat) }
    }

    // Keys that work anywhere. Plain-letter keys live with the views that own
    // them, so typing a message never triggers them.
    Shortcut { sequence: "Ctrl+Q"; onActivated: win.requestQuit() }
    Shortcut { sequence: "Ctrl+R"; onActivated: backend.retryNow() }
    Shortcut {
        sequence: "Ctrl+J"; enabled: !win.overlayOpen
        onActivated: win.openChat(backend.nextChat(1))
    }
    Shortcut {
        sequence: "Ctrl+K"; enabled: !win.overlayOpen
        onActivated: win.openChat(backend.nextChat(-1))
    }
    Shortcut {
        sequence: "Ctrl+U"; enabled: !win.overlayOpen
        onActivated: {
            const next = backend.nextUnread()
            if (next) win.openChat(next); else win.toast(qsTr("No unread chats"))
        }
    }
    Shortcut {
        sequence: "Ctrl+P"; enabled: !win.overlayOpen && backend.currentChat !== ""
        onActivated: backend.togglePin(backend.currentChat)
    }
    Shortcut {
        sequence: "Ctrl+F"; enabled: !win.overlayOpen && backend.currentChat !== ""
        onActivated: search.show(true)
    }
    Shortcut {
        sequence: "Ctrl+N"; enabled: !win.overlayOpen
        onActivated: thread.newMessage()
    }
    Shortcut {
        sequence: "Ctrl+O"; enabled: !win.overlayOpen && backend.currentChat !== ""
        onActivated: thread.attach()
    }

    Item {
        id: root
        anchors.fill: parent
        LayoutMirroring.enabled: Qt.application.layoutDirection === Qt.RightToLeft
        LayoutMirroring.childrenInherit: true

        RowLayout {
            anchors.fill: parent
            spacing: 0

            ChatSidebar {
                id: sidebar
                Layout.fillHeight: true
                Layout.preferredWidth: win.narrow ? win.width : 340
                Layout.fillWidth: win.narrow
                visible: win.listVisible
                onChosen: (guid) => win.openChat(guid)
                onSearchRequested: search.show(false)
            }

            ThreadPane {
                id: thread
                objectName: "thread"
                Layout.fillHeight: true
                Layout.fillWidth: true
                visible: win.threadVisible
                narrow: win.narrow
                blocked: win.overlayOpen
                onSearchRequested: (inChat) => search.show(inChat)
                onHelpRequested: help.visible = true
                onImageRequested: (guid) => lightbox.open(guid)
                onBackRequested: {
                    backend.closeChat()
                    win.restoreFocus()
                }
            }
        }

        // Keys for the list when no chat is open (narrow, or nothing chosen).
        Item {
            id: listKeys
            objectName: "listKeys"
            focus: backend.currentChat === "" && !backend.composing && !win.overlayOpen
            Keys.onPressed: (event) => {
                if (event.text === "/") { search.show(false); event.accepted = true }
                else if (event.text === "?") { help.visible = true; event.accepted = true }
                else if (event.key === Qt.Key_Down || event.key === Qt.Key_Return) {
                    win.openChat(backend.nextChat(1)); event.accepted = true
                }
            }
        }

        Lightbox {
            id: lightbox
            objectName: "lightbox"
            anchors.fill: parent
            z: 50
            onClosed: win.restoreFocus()
        }

        KeysOverlay {
            id: help
            objectName: "help"
            anchors.fill: parent
            visible: false
            onVisibleChanged: if (!visible) win.restoreFocus()
        }

        SearchPalette {
            id: search
            objectName: "search"
            anchors.fill: parent
            visible: false
            onJump: (chat, guid) => {
                const index = backend.jumpTo(chat, guid)
                thread.focusComposer()
                if (index >= 0)
                    thread.showMessage(index)
            }
            onChosen: (chat) => win.openChat(chat)
            onClosed: win.restoreFocus()
        }

        FirstRunPane {
            anchors.fill: parent
            visible: !backend.setupDone
            onFinished: {
                backend.finishSetup()
                if (backend.currentChat === "")
                    win.openChat(backend.nextChat(1))
                else
                    thread.focusComposer()
            }
        }

        // Asked only when something hasn't been sent; it stays queued either way.
        Rectangle {
            id: quitConfirm
            anchors.fill: parent
            visible: false
            color: Qt.rgba(theme.deep.r, theme.deep.g, theme.deep.b, 0.8)
            onVisibleChanged: if (visible) quitKeys.forceActiveFocus()

            Item {
                id: quitKeys
                Keys.onPressed: (event) => {
                    if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                        win.quitting = true
                        Qt.quit()
                    } else if (event.key === Qt.Key_Escape) {
                        quitConfirm.visible = false
                        win.restoreFocus()
                    }
                    event.accepted = true
                }
            }

            Rectangle {
                anchors.centerIn: parent
                width: Math.min(parent.width - 40, 520)
                height: quitColumn.implicitHeight + 40
                color: theme.side
                border.color: theme.accent
                border.width: 2
                radius: theme.radius

                Column {
                    id: quitColumn
                    anchors.fill: parent
                    anchors.margins: 20
                    spacing: 10
                    Label {
                        width: parent.width
                        wrapMode: Text.Wrap
                        font.pixelSize: 14
                        font.bold: true
                        color: theme.fg
                        text: qsTr("%n messages waiting to send", "", backend.queuedCount)
                    }
                    Label {
                        width: parent.width
                        wrapMode: Text.Wrap
                        font.pixelSize: 12
                        color: theme.fg2
                        text: qsTr("They stay queued and go out the next time banter connects to %1.").arg(backend.host)
                    }
                    Label {
                        font.pixelSize: 11
                        color: theme.muted
                        text: qsTr("↵ quit anyway · esc stay")
                    }
                }
            }
        }
    }

    QuickReplyWindow {
        id: quickReply
        objectName: "quickReply"
    }
}
