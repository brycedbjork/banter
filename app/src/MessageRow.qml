import QtQuick

// One row of a thread: a day divider, a group event, a message, or a send the
// Mac hasn't confirmed yet. Sent bubbles use the theme's accent, SMS its
// green, received ones the step off the background.
Item {
    id: row
    required property int index
    required property string type
    required property string guid
    required property int part
    required property bool fromMe
    required property string text
    required property string sender
    required property bool sms
    required property var attachments
    required property string reactions
    required property string held
    required property bool edited
    required property string editedWas
    required property string replyQuote
    required property int threadReplies
    required property string receipt
    required property string clientId
    required property string sendState
    required property string error
    required property bool gapBefore

    property bool picked: false
    property bool menuAbove: false
    property var actions: ({})
    signal pickAction(string action, var argument)

    readonly property bool isBubble: type === "message" || type === "pending"
    readonly property real maxWidth: Math.max(160, width * 0.68)
    readonly property color bubbleColor: !fromMe ? theme.recv : sms ? theme.green : theme.accent
    readonly property color bubbleText: !fromMe ? theme.fg : sms ? theme.onGreen : theme.onAccent
    readonly property bool dashed: type === "pending" && (sendState === "queued" || sendState === "held")

    width: ListView.view ? ListView.view.width : 400
    height: content.implicitHeight + topPad
    z: picked ? 100 : 0
    readonly property int topPad: type === "day" ? 8 : !isBubble ? 4
                                : (reactions || held ? 16 : 0) + (gapBefore || sender ? 6 : 0) + 6

    Column {
        id: content
        x: 22
        y: row.topPad
        width: row.width - 44
        spacing: 3

        // Day dividers and events sit in the middle.
        Text {
            visible: row.type === "day" || row.type === "event"
            anchors.horizontalCenter: parent.horizontalCenter
            text: row.text
            color: theme.muted
            font.family: theme.font
            font.pixelSize: 11
            topPadding: row.type === "event" ? 2 : 0
            bottomPadding: row.type === "day" ? 8 : 2
        }

        Text {
            visible: !!row.sender
            text: row.sender
            color: theme.muted
            font.family: theme.font
            font.pixelSize: 11
            leftPadding: 2
        }

        Rectangle {
            visible: row.isBubble && !!row.replyQuote
            anchors.right: row.fromMe ? parent.right : undefined
            width: Math.min(quote.implicitWidth + 10, row.maxWidth)
            height: quote.implicitHeight
            color: "transparent"
            Rectangle { width: 2; height: parent.height; color: theme.line }
            Text {
                id: quote
                x: 10
                width: parent.width - 10
                text: "↳ " + row.replyQuote
                elide: Text.ElideRight
                color: theme.muted
                font.family: theme.font
                font.pixelSize: 12
            }
        }

        Repeater {
            model: row.type === "message" ? row.attachments : []
            delegate: Column {
                id: attachment
                required property var modelData
                anchors.right: row.fromMe ? parent.right : undefined
                spacing: 4
                readonly property real shown: Math.min(320, row.maxWidth)

                Rectangle {
                    visible: attachment.modelData.image
                    width: attachment.shown
                    height: Math.round(attachment.shown * Math.min(1.4, attachment.modelData.aspect))
                    color: theme.deep
                    border.color: row.picked ? theme.fg : "transparent"
                    border.width: row.picked ? 2 : 0
                    Image {
                        anchors.fill: parent
                        anchors.margins: parent.border.width
                        source: attachment.modelData.thumb || ""
                        sourceSize: Qt.size(attachment.shown * 2, parent.height * 2)
                        fillMode: Image.PreserveAspectCrop
                        asynchronous: true
                    }
                    Text {
                        visible: !attachment.modelData.thumb
                        anchors.centerIn: parent
                        text: qsTr("Loading photo…")
                        color: theme.muted
                        font.family: theme.font
                        font.pixelSize: 11
                    }
                }

                Rectangle {
                    visible: !attachment.modelData.image
                    width: Math.min(fileLabel.implicitWidth + 24, row.maxWidth)
                    height: fileLabel.implicitHeight + 18
                    color: row.fromMe ? row.bubbleColor : theme.recv
                    Text {
                        id: fileLabel
                        x: 12; y: 9
                        width: parent.width - 24
                        elide: Text.ElideMiddle
                        text: (attachment.modelData.mime.startsWith("audio/") ? "▶ " : "▤ ") + attachment.modelData.label
                        color: row.fromMe ? row.bubbleText : theme.fg
                        font.family: theme.font
                        font.pixelSize: 14
                    }
                }

                Text {
                    text: attachment.modelData.available
                          ? (attachment.modelData.image ? attachment.modelData.name + " · " + attachment.modelData.size
                                                        : attachment.modelData.size)
                          : qsTr("Not downloaded on the Mac yet")
                    color: theme.muted
                    font.family: theme.font
                    font.pixelSize: 11
                }
            }
        }

        Item {
            id: bubbleSlot
            visible: row.isBubble && !!row.text
            anchors.right: row.fromMe ? parent.right : undefined
            width: bubble.width
            height: bubble.height

            Rectangle {
                id: bubble
                width: Math.min(body.implicitWidth, row.maxWidth - 24) + 24
                height: body.height + 18
                color: row.type === "pending" && row.sendState !== "sending" ? "transparent" : row.bubbleColor
                opacity: row.type === "pending" && row.sendState === "sending" ? 0.7 : 1
                border.color: row.sendState === "failed" ? theme.red : "transparent"
                border.width: row.sendState === "failed" ? 1 : 0

                Text {
                    id: body
                    x: 12
                    y: 9
                    width: Math.min(implicitWidth, row.maxWidth - 24)
                    text: row.text
                    wrapMode: Text.Wrap
                    textFormat: Text.PlainText
                    color: row.type === "pending" && row.sendState !== "sending" ? theme.fg : row.bubbleText
                    font.family: theme.font
                    font.pixelSize: 14
                    lineHeight: 1.1
                }
            }

            DashedBox {
                visible: row.dashed
                anchors.fill: bubble
            }

            // The picked message is outlined, as on the canvas.
            Rectangle {
                visible: row.picked
                anchors.fill: bubble
                anchors.margins: -4
                color: "transparent"
                border.color: theme.fg
                border.width: 2
                Rectangle {
                    anchors.fill: parent
                    anchors.margins: 2
                    color: "transparent"
                    border.color: theme.bg
                    border.width: 2
                }
            }

            // Tapbacks ride on the bubble's top corner.
            Row {
                visible: !!row.reactions || !!row.held
                anchors.bottom: bubble.top
                anchors.bottomMargin: -10
                anchors.right: row.fromMe ? undefined : bubble.right
                anchors.rightMargin: -12
                anchors.left: row.fromMe ? bubble.left : undefined
                anchors.leftMargin: -12
                spacing: 4
                Rectangle {
                    visible: !!row.reactions
                    width: chip.implicitWidth + 12
                    height: chip.implicitHeight + 2
                    color: row.reactions.indexOf(qsTr("you")) >= 0 ? theme.accent : theme.raised
                    border.color: theme.bg
                    border.width: 2
                    Text {
                        id: chip
                        anchors.centerIn: parent
                        text: row.reactions
                        color: row.reactions.indexOf(qsTr("you")) >= 0 ? theme.onAccent : theme.fg
                        font.family: theme.font
                        font.pixelSize: 12
                    }
                }
                Item {
                    visible: !!row.held
                    width: heldChip.implicitWidth + 12
                    height: heldChip.implicitHeight + 4
                    Rectangle { anchors.fill: parent; color: theme.bg }
                    DashedBox { anchors.fill: parent }
                    Text {
                        id: heldChip
                        anchors.centerIn: parent
                        text: row.held
                        color: theme.accent
                        font.family: theme.font
                        font.pixelSize: 12
                    }
                }
            }
        }

        Text {
            visible: row.type === "message" && row.edited
            anchors.right: row.fromMe ? parent.right : undefined
            width: Math.min(implicitWidth, row.maxWidth)
            elide: Text.ElideRight
            text: row.editedWas ? qsTr("Edited · was “%1”").arg(row.editedWas) : qsTr("Edited")
            color: theme.muted
            font.family: theme.font
            font.pixelSize: 11
        }

        Text {
            visible: row.type === "message" && row.threadReplies > 0
            anchors.right: row.fromMe ? parent.right : undefined
            text: qsTr("%n replies in thread ›", "", row.threadReplies)
            color: theme.accent
            font.family: theme.font
            font.pixelSize: 11
        }

        Text {
            visible: row.type === "message" && !!row.receipt
            anchors.right: row.fromMe ? parent.right : undefined
            text: row.receipt
            color: theme.muted
            font.family: theme.font
            font.pixelSize: 11
        }

        Text {
            visible: row.type === "pending"
            anchors.right: parent.right
            width: Math.min(implicitWidth, row.maxWidth)
            horizontalAlignment: Text.AlignRight
            wrapMode: Text.Wrap
            text: row.sendState === "sending" ? qsTr("Sending…")
                : row.sendState === "failed" ? qsTr("Not sent · %1 · ↵ retry · x cancel").arg(row.error)
                : row.sendState === "held" ? qsTr("Held · %1 · x cancel").arg(row.error)
                : qsTr("Not sent yet · sends when %1 is back · x cancel").arg(backend.host)
            color: row.sendState === "failed" ? theme.red : row.sendState === "sending" ? theme.muted : theme.accent
            font.family: theme.font
            font.pixelSize: 11
        }
    }

    // Pick mode: the tapback row above the bubble and the actions below.
    Loader {
        active: row.picked && row.type === "message"
        anchors.fill: parent
        sourceComponent: MessageActions {
            message: row
            actions: row.actions
            anchorItem: bubbleSlot.visible ? bubbleSlot : content
            above: row.menuAbove
            onAction: (action, argument) => row.pickAction(action, argument)
        }
    }
}
