import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// The chat list: header with the search field, conversations newest first,
// and the connection to the Mac at the foot.
Rectangle {
    id: sidebar
    color: theme.side
    signal chosen(string guid)
    signal searchRequested()

    Rectangle {
        anchors.right: parent.right
        width: 1
        height: parent.height
        color: theme.line
        visible: !win.narrow
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.rightMargin: win.narrow ? 0 : 1
        spacing: 0

        ColumnLayout {
            Layout.fillWidth: true
            Layout.margins: 18
            Layout.bottomMargin: 12
            spacing: 12

            RowLayout {
                Layout.fillWidth: true
                Text {
                    text: "banter"
                    color: theme.fg
                    font.family: theme.font
                    font.pixelSize: 15
                    font.bold: true
                }
                Item { Layout.fillWidth: true }
                Text {
                    text: qsTr("ctrl n new · ? keys")
                    color: theme.muted
                    font.family: theme.font
                    font.pixelSize: 11
                }
            }

            Rectangle {
                Layout.fillWidth: true
                implicitHeight: 34
                color: theme.bg
                border.color: theme.line
                radius: Math.min(4, theme.radius)
                RowLayout {
                    anchors.fill: parent
                    anchors.leftMargin: 10
                    anchors.rightMargin: 10
                    spacing: 8
                    Rectangle {
                        implicitWidth: slash.implicitWidth + 10
                        implicitHeight: slash.implicitHeight + 2
                        color: "transparent"
                        border.color: theme.line
                        Text {
                            id: slash
                            anchors.centerIn: parent
                            text: "/"
                            color: theme.muted
                            font.family: theme.font
                            font.pixelSize: 11
                        }
                    }
                    Text {
                        Layout.fillWidth: true
                        text: qsTr("Search people and messages")
                        color: theme.muted
                        font.family: theme.font
                        font.pixelSize: 12
                        elide: Text.ElideRight
                    }
                }
                MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: sidebar.searchRequested()
                }
            }
        }

        ListView {
            id: list
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true
            model: backend.chats
            boundsBehavior: Flickable.StopAtBounds
            ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }
            currentIndex: -1

            Connections {
                target: backend
                function onCurrentChatChanged() {
                    const index = backend.chats.indexOf(backend.currentChat)
                    if (index >= 0)
                        list.positionViewAtIndex(index, ListView.Contain)
                }
            }

            delegate: Rectangle {
                id: row
                required property string guid
                required property string name
                required property string preview
                required property bool sms
                required property string service
                required property string time
                required property int unread
                required property string photo1
                required property string photo2
                required property string glyph
                required property bool typing
                required property bool pinned
                readonly property bool selected: guid === backend.currentChat && !win.narrow
                width: ListView.view.width
                height: 60
                color: selected ? theme.selection : hover.hovered ? Qt.rgba(theme.selection.r, theme.selection.g, theme.selection.b, 0.35) : "transparent"

                HoverHandler { id: hover }
                TapHandler { onTapped: sidebar.chosen(row.guid) }

                Rectangle {
                    visible: row.selected
                    width: 3
                    height: parent.height
                    color: theme.accent
                }

                RowLayout {
                    anchors.fill: parent
                    anchors.leftMargin: 18
                    anchors.rightMargin: 18
                    spacing: 12

                    ContactPhoto {
                        Layout.alignment: Qt.AlignVCenter
                        photo1: row.photo1
                        photo2: row.photo2
                        glyph: row.glyph
                        outline: row.selected ? theme.selection : theme.side
                    }

                    ColumnLayout {
                        Layout.fillWidth: true
                        Layout.alignment: Qt.AlignVCenter
                        spacing: 3

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 8
                            Text {
                                Layout.fillWidth: true
                                text: (row.pinned ? "▴ " : "") + row.name
                                color: theme.fg
                                font.family: theme.font
                                font.pixelSize: 13
                                font.bold: true
                                elide: Text.ElideRight
                            }
                            Text {
                                text: row.time
                                color: row.unread > 0 ? theme.accent : theme.muted
                                font.family: theme.font
                                font.pixelSize: 11
                                font.bold: row.unread > 0
                            }
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 8
                            ServiceIcon {
                                Layout.alignment: Qt.AlignVCenter
                                service: row.service
                                color: theme.muted
                            }
                            Text {
                                Layout.fillWidth: true
                                Layout.leftMargin: -2
                                textFormat: Text.PlainText
                                text: row.preview
                                color: row.unread > 0 ? theme.fg : theme.fg2
                                font.family: theme.font
                                font.pixelSize: 12
                                elide: Text.ElideRight
                                maximumLineCount: 1
                                wrapMode: Text.NoWrap
                            }
                            Rectangle {
                                visible: row.unread > 0
                                implicitWidth: unreadText.implicitWidth + 12
                                implicitHeight: unreadText.implicitHeight + 2
                                color: theme.accent
                                Text {
                                    id: unreadText
                                    anchors.centerIn: parent
                                    text: row.unread.toLocaleString(Qt.locale(), 'f', 0)
                                    color: theme.onAccent
                                    font.family: theme.font
                                    font.pixelSize: 10
                                    font.bold: true
                                }
                            }
                        }
                    }
                }
            }

            Text {
                anchors.centerIn: parent
                width: parent.width - 36
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.Wrap
                visible: list.count === 0
                text: backend.connectionState === "live" ? qsTr("No conversations yet")
                                                         : qsTr("Nothing saved here yet. Conversations appear once banter reaches %1.").arg(backend.host)
                color: theme.muted
                font.family: theme.font
                font.pixelSize: 12
            }
        }

        Rectangle {
            Layout.fillWidth: true
            implicitHeight: 1
            color: theme.line
        }

        RowLayout {
            Layout.fillWidth: true
            Layout.leftMargin: 18
            Layout.rightMargin: 18
            Layout.topMargin: 10
            Layout.bottomMargin: 10
            spacing: 8

            Rectangle {
                implicitWidth: 7
                implicitHeight: 7
                radius: 3.5
                color: backend.connectionState === "live" ? theme.green
                     : backend.connectionState === "connecting" ? theme.accent : theme.red
            }
            Text {
                Layout.fillWidth: true
                elide: Text.ElideRight
                text: backend.connectionState === "live" ? qsTr("%1 · live").arg(backend.host)
                    : backend.connectionState === "connecting" ? qsTr("%1 · connecting…").arg(backend.host)
                    : qsTr("%1 · unreachable").arg(backend.host)
                color: theme.muted
                font.family: theme.font
                font.pixelSize: 11
            }
            Text {
                text: backend.queuedCount > 0 ? qsTr("%n waiting to send", "", backend.queuedCount)
                    : backend.lastSynced ? qsTr("synced %1").arg(backend.lastSynced) : ""
                color: backend.queuedCount > 0 ? theme.accent : theme.muted
                font.family: theme.font
                font.pixelSize: 11
            }
        }
    }
}
