import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// A small floating window to answer without switching to banter: from a
// notification's Reply, or `banter quick-reply` on a Hyprland key. Hyprland
// floats it by its title; the README has the rule.
Window {
    id: quick
    title: "banter · quick reply"
    width: 460
    height: column.implicitHeight + 4
    minimumWidth: 320
    color: theme.side
    flags: Qt.Dialog
    property var target: ({})

    function open(chat) {
        target = backend.quickReplyTarget(chat)
        if (!target.chat) {
            target = { chat: "", name: "", last: qsTr("Nothing to reply to yet.") }
        }
        input.text = ""
        show()
        raise()
        requestActivate()
        input.forceActiveFocus()
    }

    function send() {
        if (!target.chat || !input.text.trim())
            return
        const error = backend.sendTextTo(target.chat, input.text)
        if (error) {
            status.text = error
            return
        }
        close()
    }

    Rectangle {
        anchors.fill: parent
        color: "transparent"
        border.color: theme.accent
        border.width: 2
        z: 10
    }

    ColumnLayout {
        id: column
        x: 2; y: 2
        width: parent.width - 4
        spacing: 0

        ColumnLayout {
            Layout.fillWidth: true
            Layout.margins: 14
            spacing: 6
            Text {
                Layout.fillWidth: true
                elide: Text.ElideRight
                text: quick.target.name ? qsTr("Reply to %1 · super alt m").arg(quick.target.name) : qsTr("Quick reply")
                color: theme.muted
                font.family: theme.font
                font.pixelSize: 11
            }
            Text {
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                maximumLineCount: 3
                elide: Text.ElideRight
                text: quick.target.last || ""
                color: theme.fg2
                font.family: theme.font
                font.pixelSize: 12
            }
        }
        Rectangle { Layout.fillWidth: true; implicitHeight: 1; color: theme.line }
        RowLayout {
            Layout.fillWidth: true
            Layout.margins: 14
            spacing: 10
            TextInput {
                id: input
                Layout.fillWidth: true
                color: theme.fg
                font.family: theme.font
                font.pixelSize: 14
                font.bold: true
                clip: true
                selectionColor: theme.selection
                cursorDelegate: Rectangle { width: 2; color: theme.accent }
                Text {
                    visible: !input.text
                    text: quick.target.service === "SMS" ? qsTr("Text message") : qsTr("iMessage")
                    color: theme.muted
                    font: input.font
                }
                Keys.onPressed: (event) => {
                    if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) quick.send()
                    else if (event.key === Qt.Key_Escape) quick.close()
                    else return
                    event.accepted = true
                }
            }
            Text {
                text: qsTr("↵ send")
                color: theme.muted
                font.family: theme.font
                font.pixelSize: 11
            }
        }
        Text {
            id: status
            Layout.fillWidth: true
            Layout.margins: 14
            Layout.topMargin: 0
            visible: !!text
            wrapMode: Text.Wrap
            color: theme.red
            font.family: theme.font
            font.pixelSize: 11
        }
    }
}
