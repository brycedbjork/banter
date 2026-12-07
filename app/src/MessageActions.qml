import QtQuick

// What can be done to the picked message, in one slim strip: the six tapbacks
// (1–6; on WhatsApp ❤️ 👍 👎 😂 😮 🙏), then reply, copy, edit and unsend. It sits beside the bubble, in the
// empty side of the thread, so the messages around it stay readable. When
// there isn't room for all of it there, only the tapbacks go beside it (the
// hint row under the composer lists the keys for the rest); only when even
// those don't fit does it sit on the bubble's top edge. What's unavailable is
// left out; the hint row says why and shows the receipt.
Item {
    id: menu
    property MessageRow message
    property var actions: ({})
    property Item anchorItem
    property bool above: false // kept for MessageRow; the strip places itself
    signal action(string action, var argument)

    readonly property var kinds: ["love", "like", "dislike", "laugh", "emphasize", "question"]
    // WhatsApp's own emoji on a WhatsApp message (banterd maps the keys to them).
    readonly property var glyphs: actions.glyphs ? actions.glyphs : ["♥", "👍", "👎", "😂", "‼", "?"]
    readonly property bool fromMe: actions.fromMe === true
    // mapToItem() alone is evaluated once: name the geometry it depends on so
    // the strip follows the bubble when a thumbnail or photo above it loads.
    readonly property point anchorPos: {
        if (!anchorItem)
            return Qt.point(0, 0)
        const parentItem = anchorItem.parent
        void (anchorItem.x + anchorItem.y + anchorItem.height + anchorItem.width + menu.width + menu.height
              + (parentItem ? parentItem.x + parentItem.y + parentItem.height : 0))
        return anchorItem.mapToItem(menu, 0, 0)
    }
    readonly property real anchorX: anchorPos.x
    readonly property real anchorY: anchorPos.y
    readonly property real anchorW: anchorItem ? anchorItem.width : 0
    readonly property real anchorH: anchorItem ? anchorItem.height : 0
    readonly property bool reactAvailable: actions.reactAvailable === true

    readonly property bool wantReply: actions.replyAvailable === true
    readonly property bool wantCopy: !!actions.text
    readonly property bool wantEdit: actions.showEdit === true && actions.canEdit === true
    readonly property bool wantUnsend: actions.showUnsend === true && actions.canUnsend === true
    readonly property var attachments: message && message.attachments ? message.attachments : []
    readonly property bool wantOpen: attachments.some(a => a.available !== false || !!a.standIn)
    // A photo or file the Mac doesn't have yet: download it there instead.
    readonly property bool wantDownload: attachments.some(a => !!a.downloadable)

    readonly property real tapsWidth: reactAvailable ? 6 * 26 : 0
    readonly property real actionsWidth: (wantReply ? replyAction.fullWidth : 0) + (wantCopy ? copyAction.fullWidth : 0)
                                         + (wantEdit ? editAction.fullWidth : 0) + (wantUnsend ? unsendAction.fullWidth : 0)
                                         + (wantOpen ? openAction.fullWidth : 0) + (wantDownload ? downloadAction.fullWidth : 0)
    readonly property real fullWidth: tapsWidth + (reactAvailable && actionsWidth > 0 ? 1 : 0) + actionsWidth + 8

    readonly property real gap: 10
    readonly property real room: fromMe ? anchorX - gap - 8 : menu.width - 8 - (anchorX + anchorW + gap)
    readonly property bool compact: room < fullWidth && reactAvailable && room >= tapsWidth + 8
    readonly property bool beside: room >= fullWidth || compact

    Rectangle {
        id: strip
        objectName: "actionStrip"
        width: row.implicitWidth + 8
        height: 30
        x: menu.beside ? (menu.fromMe ? menu.anchorX - width - menu.gap : menu.anchorX + menu.anchorW + menu.gap)
                       : Math.max(8, Math.min(menu.fromMe ? menu.anchorX + menu.anchorW - width : menu.anchorX, menu.width - width - 8))
        // Level with a one-line bubble; at the top of a tall one (a photo).
        y: menu.beside ? menu.anchorY + Math.max(0, Math.min(menu.anchorH, 44) - height) / 2
                       : menu.anchorY - height + 8
        color: theme.raised
        border.color: theme.line
        radius: Math.min(4, theme.radius)

        Row {
            id: row
            x: 4
            anchors.verticalCenter: parent.verticalCenter

            Repeater {
                model: menu.reactAvailable ? 6 : 0
                delegate: Rectangle {
                    required property int index
                    width: 26
                    height: 24
                    anchors.verticalCenter: parent.verticalCenter
                    color: menu.actions.myReaction === menu.kinds[index] ? theme.selection
                         : tapHover.hovered ? theme.side : "transparent"
                    Text {
                        anchors.centerIn: parent
                        text: menu.glyphs[index]
                        color: theme.fg
                        font.pixelSize: 13
                        font.bold: true
                    }
                    HoverHandler { id: tapHover; cursorShape: Qt.PointingHandCursor }
                    TapHandler { onTapped: menu.action("react", menu.kinds[index]) }
                }
            }

            Rectangle {
                visible: menu.reactAvailable && menu.actionsWidth > 0 && !menu.compact
                width: 1
                height: 16
                anchors.verticalCenter: parent.verticalCenter
                color: theme.line
            }

            component StripAction: Rectangle {
                id: stripAction
                property string label
                property string action
                property bool wanted
                readonly property real fullWidth: actionText.implicitWidth + 16
                visible: wanted && !menu.compact
                width: fullWidth
                height: 24
                anchors.verticalCenter: parent ? parent.verticalCenter : undefined
                color: actionHover.hovered ? theme.side : "transparent"
                Text {
                    id: actionText
                    anchors.centerIn: parent
                    text: stripAction.label
                    color: theme.fg2
                    font.family: theme.font
                    font.pixelSize: 11
                }
                HoverHandler { id: actionHover; cursorShape: Qt.PointingHandCursor }
                TapHandler { onTapped: menu.action(stripAction.action, null) }
            }

            StripAction { id: replyAction; wanted: menu.wantReply; label: qsTr("reply"); action: "reply" }
            StripAction { id: copyAction; wanted: menu.wantCopy; label: qsTr("copy"); action: "copy" }
            StripAction { id: editAction; wanted: menu.wantEdit; label: qsTr("edit"); action: "edit" }
            StripAction { id: unsendAction; wanted: menu.wantUnsend; label: qsTr("unsend"); action: "unsend" }
            StripAction { id: openAction; wanted: menu.wantOpen; label: qsTr("open"); action: "open" }
            StripAction { id: downloadAction; wanted: menu.wantDownload; label: qsTr("download"); action: "download" }
        }
    }
}
