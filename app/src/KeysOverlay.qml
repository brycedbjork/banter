import QtQuick
import QtQuick.Layouts

// ? shows every key. Any key closes it.
Rectangle {
    id: overlay
    color: Qt.rgba(theme.deep.r, theme.deep.g, theme.deep.b, 0.82)
    onVisibleChanged: if (visible) keys.forceActiveFocus()

    Item {
        id: keys
        Keys.onPressed: (event) => {
            overlay.visible = false
            event.accepted = true
        }
    }
    TapHandler { onTapped: overlay.visible = false }

    readonly property var groups: [
        { title: qsTr("CHATS"), keys: [[qsTr("Next / previous"), qsTr("ctrl j / k")], [qsTr("Next unread"), qsTr("ctrl u")],
                                       [qsTr("Search"), "/"], [qsTr("Find in this chat"), qsTr("ctrl f")],
                                       [qsTr("Pin chat"), qsTr("ctrl p")]] },
        { title: qsTr("NEW MESSAGE"), keys: [[qsTr("New message or group"), qsTr("ctrl n")], [qsTr("Pick a person"), "↑↓ ↵"],
                                             [qsTr("Number or email as typed"), "↵ / ,"], [qsTr("Remove the last person"), "⌫"],
                                             [qsTr("On to the message"), qsTr("tab")], [qsTr("Cancel"), qsTr("esc")]] },
        { title: qsTr("COMPOSE"), keys: [[qsTr("Send"), "↵"], [qsTr("New line"), "⇧ ↵"],
                                         [qsTr("Attach file"), qsTr("ctrl o")], [qsTr("Paste image"), qsTr("ctrl v")]] },
        { title: qsTr("ON A MESSAGE"), keys: [[qsTr("Pick a message"), qsTr("↑↓ · right-click")], [qsTr("Tapback (WhatsApp: ❤️ 👍 👎 😂 😮 🙏)"), "1–6"],
                                              [qsTr("Reply in thread"), "r"], [qsTr("Edit / unsend"), "e / u"],
                                              [qsTr("Copy text"), "c"], [qsTr("Open attachment"), qsTr("space")],
                                              [qsTr("Download on the Mac"), "d"],
                                              [qsTr("Cancel unsent"), "x"]] },
        { title: qsTr("ANYWHERE"), keys: [[qsTr("Quick reply"), qsTr("super alt m")], [qsTr("Retry connection"), qsTr("ctrl r")],
                                          [qsTr("These keys"), "?"], [qsTr("Quit"), qsTr("ctrl q")]] }
    ]

    Rectangle {
        anchors.centerIn: parent
        width: Math.min(parent.width - 40, 760)
        height: grid.implicitHeight + 52
        color: theme.side
        border.color: theme.accent
        border.width: 2
        radius: theme.radius

        GridLayout {
            id: grid
            anchors.fill: parent
            anchors.margins: 26
            columns: width > 620 ? 3 : width > 380 ? 2 : 1
            columnSpacing: 28
            rowSpacing: 20

            Repeater {
                model: overlay.groups
                delegate: ColumnLayout {
                    required property var modelData
                    Layout.fillWidth: true
                    Layout.alignment: Qt.AlignTop
                    spacing: 8
                    Text {
                        text: modelData.title
                        color: theme.accent
                        font.family: theme.font
                        font.pixelSize: 11
                        font.bold: true
                    }
                    Repeater {
                        model: modelData.keys
                        delegate: RowLayout {
                            required property var modelData
                            Layout.fillWidth: true
                            spacing: 12
                            Text {
                                Layout.fillWidth: true
                                text: modelData[0]
                                color: theme.fg
                                font.family: theme.font
                                font.pixelSize: 12
                                elide: Text.ElideRight
                            }
                            Text {
                                text: modelData[1]
                                color: theme.muted
                                font.family: theme.font
                                font.pixelSize: 12
                            }
                        }
                    }
                }
            }
        }
    }
}
