import QtQuick
import QtQuick.Layouts

// What can be done to the picked message: tapbacks on 1–6 above it, and
// reply, edit, unsend and copy below, each saying when the Mac can't do it
// (held while locked, waiting on a grant at the Mac, or not built yet) and how much of Messages' edit and
// unsend windows is left.
Item {
    id: menu
    property MessageRow message
    property var actions: ({})
    property Item anchorItem
    property bool above: false
    signal action(string action, var argument)

    readonly property var kinds: ["love", "like", "dislike", "laugh", "emphasize", "question"]
    readonly property var glyphs: ["♥", "👍", "👎", "😂", "‼", "?"]
    readonly property bool fromMe: actions.fromMe === true
    // mapToItem() alone is evaluated once: name the geometry it depends on so
    // the menu follows the bubble when a thumbnail or photo above it loads.
    readonly property point anchorPos: {
        if (!anchorItem)
            return Qt.point(0, 0)
        const parentItem = anchorItem.parent
        void (anchorItem.x + anchorItem.y + anchorItem.height + menu.width + menu.height
              + (parentItem ? parentItem.x + parentItem.y + parentItem.height : 0))
        return anchorItem.mapToItem(menu, 0, 0)
    }
    readonly property real anchorX: anchorPos.x
    readonly property real anchorY: anchorPos.y
    readonly property real anchorW: anchorItem ? anchorItem.width : 0
    readonly property real anchorH: anchorItem ? anchorItem.height : 0
    readonly property bool reactOk: actions.react === "ok"
    readonly property bool reactAvailable: actions.reactAvailable === true

    function alignX(w) {
        const x = fromMe ? anchorX + anchorW - w : anchorX
        return Math.max(8, Math.min(x, menu.width - w - 8))
    }

    Rectangle {
        id: tapbacks
        x: menu.alignX(width)
        y: menu.anchorY - height - 12
        width: tapRow.implicitWidth + 8
        height: 54
        color: theme.raised
        border.color: theme.line
        radius: Math.min(4, theme.radius)

        Row {
            id: tapRow
            x: 4
            anchors.verticalCenter: parent.verticalCenter
            spacing: 4
            Repeater {
                model: 6
                delegate: Rectangle {
                    required property int index
                    opacity: menu.reactAvailable ? 1 : 0.45
                    width: 36
                    height: 46
                    color: menu.actions.myReaction === menu.kinds[index] ? theme.selection : "transparent"
                    Column {
                        anchors.centerIn: parent
                        spacing: 2
                        Text {
                            anchors.horizontalCenter: parent.horizontalCenter
                            text: menu.glyphs[index]
                            color: theme.fg
                            font.pixelSize: 16
                            font.bold: true
                        }
                        Text {
                            anchors.horizontalCenter: parent.horizontalCenter
                            text: String(index + 1)
                            color: theme.muted
                            font.family: theme.font
                            font.pixelSize: 10
                        }
                    }
                    TapHandler { onTapped: menu.action("react", menu.kinds[index]) }
                }
            }
            Text {
                visible: !menu.reactOk
                anchors.verticalCenter: parent.verticalCenter
                width: Math.min(implicitWidth, 220)
                wrapMode: Text.Wrap
                text: menu.actions.reactNote || ""
                color: theme.muted
                font.family: theme.font
                font.pixelSize: 11
                rightPadding: 8
            }
        }
    }

    Rectangle {
        id: list
        x: menu.alignX(width)
        y: menu.above ? tapbacks.y - height - 6 : menu.anchorY + menu.anchorH + 8
        width: 300
        height: rows.implicitHeight + 8
        color: theme.raised
        border.color: theme.line
        radius: Math.min(4, theme.radius)

        ColumnLayout {
            id: rows
            x: 0
            y: 4
            width: parent.width
            spacing: 0

            component ActionRow: Item {
                id: actionRow
                property string key
                property string label
                property string note
                property bool available: true
                property string action
                Layout.fillWidth: true
                implicitHeight: 34
                RowLayout {
                    anchors.fill: parent
                    anchors.leftMargin: 14
                    anchors.rightMargin: 14
                    spacing: 12
                    Text {
                        text: actionRow.key
                        color: actionRow.available ? theme.accent : theme.muted
                        font.family: theme.font
                        font.pixelSize: 12
                        font.bold: true
                        Layout.preferredWidth: 14
                    }
                    Text {
                        text: actionRow.label
                        color: actionRow.available ? theme.fg : theme.muted
                        font.family: theme.font
                        font.pixelSize: 12
                        font.bold: actionRow.available
                    }
                    Text {
                        Layout.fillWidth: true
                        horizontalAlignment: Text.AlignRight
                        elide: Text.ElideRight
                        text: actionRow.note
                        color: theme.muted
                        font.family: theme.font
                        font.pixelSize: 11
                    }
                }
                TapHandler { onTapped: if (actionRow.action) menu.action(actionRow.action, null) }
            }

            ActionRow {
                key: "r"; label: qsTr("Reply in thread"); action: "reply"
                note: menu.actions.replyNote || ""
                available: menu.actions.replyAvailable === true
            }
            ActionRow {
                visible: menu.actions.showEdit === true
                key: "e"; label: qsTr("Edit"); action: "edit"
                note: menu.actions.editNote || ""
                available: menu.actions.canEdit === true
            }
            ActionRow {
                visible: menu.actions.showUnsend === true
                key: "u"; label: qsTr("Unsend"); action: "unsend"
                note: menu.actions.unsendNote || ""
                available: menu.actions.canUnsend === true
            }
            ActionRow {
                visible: !!menu.actions.text
                key: "y"; label: qsTr("Copy text"); action: "copy"
            }
            ActionRow {
                visible: menu.message && menu.message.attachments && menu.message.attachments.length > 0
                key: "␣"; label: qsTr("Open attachment"); action: "open"
            }
            ActionRow {
                key: "i"; label: menu.actions.receipt || ""; available: false
            }
        }
    }
}
