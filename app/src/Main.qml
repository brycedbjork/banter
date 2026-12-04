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
    title: backend.currentChatInfo.name ? "banter · " + backend.currentChatInfo.name : "banter"
    color: theme.bg
    font.family: theme.font

    Material.theme: theme.dark ? Material.Dark : Material.Light
    Material.accent: theme.accent
    Material.foreground: theme.fg
    Material.background: theme.bg

    // Below about 760px the chat list hides and esc goes back to it.
    readonly property bool narrow: width < 760
    readonly property bool listVisible: !narrow || backend.currentChat === ""
    readonly property bool threadVisible: !narrow || backend.currentChat !== ""
    readonly property bool overlayOpen: help.visible || search.visible || quitConfirm.visible || !backend.setupDone
    property bool quitting: false

    onActiveChanged: backend.windowActive = active
    Component.onCompleted: backend.windowActive = active

    onClosing: (close) => {
        if (app.background && !quitting) {
            close.accepted = false
            win.hide()
        }
    }

    function toast(message) {
        if (message)
            thread.toast(message)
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
    Shortcut { sequence: "Ctrl+Q"; context: Qt.ApplicationShortcut; onActivated: win.requestQuit() }
    Shortcut { sequence: "Ctrl+R"; context: Qt.ApplicationShortcut; onActivated: backend.retryNow() }
    Shortcut {
        sequence: "Ctrl+J"; context: Qt.WindowShortcut; enabled: !win.overlayOpen
        onActivated: win.openChat(backend.nextChat(1))
    }
    Shortcut {
        sequence: "Ctrl+K"; context: Qt.WindowShortcut; enabled: !win.overlayOpen
        onActivated: win.openChat(backend.nextChat(-1))
    }
    Shortcut {
        sequence: "Ctrl+U"; context: Qt.WindowShortcut; enabled: !win.overlayOpen
        onActivated: {
            const next = backend.nextUnread()
            if (next) win.openChat(next); else win.toast(qsTr("No unread chats"))
        }
    }
    Shortcut {
        sequence: "Ctrl+P"; context: Qt.WindowShortcut; enabled: !win.overlayOpen && backend.currentChat !== ""
        onActivated: backend.togglePin(backend.currentChat)
    }
    Shortcut {
        sequence: "Ctrl+F"; context: Qt.WindowShortcut; enabled: !win.overlayOpen && backend.currentChat !== ""
        onActivated: search.show(true)
    }
    Shortcut {
        sequence: "Ctrl+N"; context: Qt.WindowShortcut; enabled: !win.overlayOpen
        onActivated: search.show(false)
    }
    Shortcut {
        sequence: "Ctrl+O"; context: Qt.WindowShortcut; enabled: !win.overlayOpen && backend.currentChat !== ""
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
                onBackRequested: {
                    backend.closeChat()
                    sidebar.forceActiveFocus()
                }
            }
        }

        // Keys for the list when no chat is open (narrow, or nothing chosen).
        Item {
            id: listKeys
            focus: backend.currentChat === "" && !win.overlayOpen
            Keys.onPressed: (event) => {
                if (event.text === "/") { search.show(false); event.accepted = true }
                else if (event.text === "?") { help.visible = true; event.accepted = true }
                else if (event.key === Qt.Key_Down || event.key === Qt.Key_Return) {
                    win.openChat(backend.nextChat(1)); event.accepted = true
                }
            }
        }

        KeysOverlay {
            id: help
            objectName: "help"
            anchors.fill: parent
            visible: false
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
            onClosed: thread.focusComposer()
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
                        thread.focusComposer()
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
                        text: qsTr("%n message(s) waiting to send", "", backend.queuedCount)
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
