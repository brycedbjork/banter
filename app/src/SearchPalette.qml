import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// / searches people and messages: what's saved here at once, then what
// banterd finds on the Mac. ↑↓ move, ↵ jumps, tab narrows to this chat.
Rectangle {
    id: searchPalette
    color: Qt.rgba(theme.deep.r, theme.deep.g, theme.deep.b, 0.82)
    property bool inChat: false
    property int current: 0
    signal jump(string chat, string guid)
    signal chosen(string chat)
    signal closed()

    readonly property var items: {
        const list = []
        for (const p of backend.peopleResults) list.push({ kind: "person", data: p })
        for (const m of backend.messageResults) list.push({ kind: "message", data: m })
        return list
    }

    function show(onlyThisChat) {
        inChat = onlyThisChat && backend.currentChat !== ""
        input.text = ""
        current = 0
        backend.search("", inChat)
        visible = true
        input.forceActiveFocus()
    }

    function close() {
        visible = false
        closed()
    }

    function activate() {
        const item = items[current]
        if (!item) return
        visible = false
        if (item.kind === "person") chosen(item.data.guid)
        else jump(item.data.chat, item.data.guid)
    }

    TapHandler { onTapped: searchPalette.close() }

    Rectangle {
        id: box
        anchors.horizontalCenter: parent.horizontalCenter
        y: Math.min(60, parent.height * 0.08)
        width: Math.min(parent.width - 40, 640)
        height: Math.min(parent.height - y - 20, layout.implicitHeight)
        color: theme.side
        border.color: theme.accent
        border.width: 2
        radius: theme.radius
        TapHandler {}

        ColumnLayout {
            id: layout
            anchors.fill: parent
            anchors.margins: 2
            spacing: 0

            RowLayout {
                Layout.fillWidth: true
                Layout.margins: 14
                spacing: 10
                Text { text: "/"; color: theme.accent; font.family: theme.font; font.pixelSize: 16; font.bold: true }
                TextInput {
                    id: input
                    Layout.fillWidth: true
                    color: theme.fg
                    font.family: theme.font
                    font.pixelSize: 16
                    selectionColor: theme.selection
                    cursorDelegate: Rectangle { width: 2; color: theme.accent }
                    clip: true
                    onTextChanged: {
                        searchPalette.current = 0
                        backend.search(text, searchPalette.inChat)
                    }
                    Text {
                        visible: !input.text
                        text: searchPalette.inChat ? qsTr("Search %1").arg(backend.currentChatInfo.name || "") : qsTr("Search people and messages")
                        color: theme.muted
                        font: input.font
                    }
                    Keys.onPressed: (event) => {
                        if (event.key === Qt.Key_Escape) searchPalette.close()
                        else if (event.key === Qt.Key_Down) searchPalette.current = Math.min(searchPalette.items.length - 1, searchPalette.current + 1)
                        else if (event.key === Qt.Key_Up) searchPalette.current = Math.max(0, searchPalette.current - 1)
                        else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) searchPalette.activate()
                        else if (event.key === Qt.Key_Tab || event.key === Qt.Key_Backtab) {
                            if (backend.currentChat !== "") {
                                searchPalette.inChat = !searchPalette.inChat
                                backend.search(input.text, searchPalette.inChat)
                            }
                        } else return
                        event.accepted = true
                    }
                }
                Text {
                    text: searchPalette.inChat ? qsTr("this chat") : qsTr("all chats · %1 saved messages").arg(backend.savedMessages.toLocaleString(Qt.locale(), 'f', 0))
                    color: theme.muted
                    font.family: theme.font
                    font.pixelSize: 11
                }
            }
            Rectangle { Layout.fillWidth: true; implicitHeight: 1; color: theme.line }

            ListView {
                id: results
                Layout.fillWidth: true
                Layout.preferredHeight: Math.min(contentHeight, 420)
                clip: true
                model: searchPalette.items
                currentIndex: searchPalette.current
                onCurrentIndexChanged: positionViewAtIndex(currentIndex, ListView.Contain)
                boundsBehavior: Flickable.StopAtBounds

                section.property: "kind"
                delegate: Item {
                    id: result
                    required property var modelData
                    required property int index
                    readonly property bool first: index === 0 || !searchPalette.items[index - 1] || searchPalette.items[index - 1].kind !== modelData.kind
                    readonly property bool selected: index === searchPalette.current
                    width: ListView.view.width
                    height: body.implicitHeight + (first ? header.implicitHeight + 8 : 0)

                    Text {
                        id: header
                        visible: result.first
                        x: 14
                        y: 8
                        text: result.modelData.kind === "person" ? qsTr("PEOPLE")
                                                                 : qsTr("MESSAGES · %1").arg(backend.messageResults.length)
                        color: theme.muted
                        font.family: theme.font
                        font.pixelSize: 11
                    }

                    Rectangle {
                        id: body
                        y: result.first ? header.implicitHeight + 16 : 0
                        width: parent.width
                        implicitHeight: (result.modelData.kind === "person" ? personRow.implicitHeight : messageColumn.implicitHeight) + 16
                        color: result.selected ? theme.selection : "transparent"
                        Rectangle { visible: result.selected; width: 3; height: parent.height; color: theme.accent }
                        TapHandler { onTapped: { searchPalette.current = result.index; searchPalette.activate() } }

                        RowLayout {
                            id: personRow
                            visible: result.modelData.kind === "person"
                            x: 14; y: 8
                            width: parent.width - 28
                            spacing: 10
                            ContactPhoto {
                                size: 24
                                photo1: result.modelData.data.photo1 || ""
                                photo2: result.modelData.data.photo2 || ""
                                glyph: result.modelData.data.glyph || ""
                            }
                            Text {
                                Layout.fillWidth: true
                                textFormat: Text.StyledText
                                text: result.modelData.data.html || ""
                                color: theme.fg
                                font.family: theme.font
                                font.pixelSize: 13
                                elide: Text.ElideRight
                            }
                            Text {
                                text: result.modelData.data.detail || ""
                                color: theme.muted
                                font.family: theme.font
                                font.pixelSize: 11
                            }
                        }

                        ColumnLayout {
                            id: messageColumn
                            visible: result.modelData.kind === "message"
                            x: 14; y: 8
                            width: parent.width - 28
                            spacing: 4
                            RowLayout {
                                Layout.fillWidth: true
                                Text {
                                    Layout.fillWidth: true
                                    text: result.modelData.data.title || ""
                                    color: theme.fg
                                    font.family: theme.font
                                    font.pixelSize: 13
                                    font.bold: true
                                    elide: Text.ElideRight
                                }
                                Text {
                                    text: result.modelData.data.time || ""
                                    color: theme.muted
                                    font.family: theme.font
                                    font.pixelSize: 11
                                }
                            }
                            Text {
                                Layout.fillWidth: true
                                textFormat: Text.StyledText
                                wrapMode: Text.Wrap
                                maximumLineCount: 2
                                elide: Text.ElideRight
                                text: result.modelData.data.html || ""
                                color: theme.fg2
                                font.family: theme.font
                                font.pixelSize: 13
                            }
                        }
                    }
                }
            }

            Text {
                Layout.margins: 14
                visible: input.text.length > 0 && searchPalette.items.length === 0
                text: qsTr("Nothing found for “%1”").arg(input.text)
                color: theme.muted
                font.family: theme.font
                font.pixelSize: 12
            }

            Rectangle { Layout.fillWidth: true; implicitHeight: 1; color: theme.line }
            Flow {
                Layout.fillWidth: true
                Layout.margins: 12
                Layout.leftMargin: 14
                spacing: 16
                Repeater {
                    model: [qsTr("↑↓ move"), qsTr("↵ jump to message"),
                            searchPalette.inChat ? qsTr("tab all chats") : qsTr("tab only this chat"), qsTr("esc close")]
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
