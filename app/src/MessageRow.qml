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
    required property var link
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
    property string flash: "" // a word beside the bubble for a moment, like "Copied"
    property bool menuAbove: false
    property var actions: ({})
    signal pickAction(string action, var argument)
    signal viewImage(string guid) // a photo was clicked: show it in the lightbox
    signal openFile(string guid) // a file's card was clicked: open it in the default app
    signal downloadRequested(string guid) // Download on the Mac was clicked

    readonly property bool isBubble: type === "message" || type === "pending"
    readonly property bool hasLink: type === "message" && !!link && !!link.url
    // WhatsApp's link images are small (about 72 px): they sit beside the title, not above it.
    readonly property bool smallLinkImage: linkProbe.status === Image.Ready && linkProbe.implicitWidth > 0
                                           && linkProbe.implicitWidth < 200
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
                text: "↳ " + (row.replyQuote || "").replace(/\s+/g, " ")
                elide: Text.ElideRight
                maximumLineCount: 1
                textFormat: Text.PlainText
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
                // Photos keep their shape, whole: as wide as fits up to 320 px, and
                // no taller than 360 px (a tall one is narrower instead).
                // The loaded thumbnail's own shape wins over the Mac's numbers, which
                // can be the sensor's before rotation; but a stand-in (WhatsApp's small
                // square crop of a photo not on the Mac) takes the photo's own shape.
                readonly property real aspect: !attachment.modelData.standIn && photo.status === Image.Ready && photo.implicitWidth > 0
                                               ? photo.implicitHeight / photo.implicitWidth
                                               : attachment.modelData.aspect > 0 ? attachment.modelData.aspect : 0.66
                readonly property real shown: Math.min(320, row.maxWidth, 360 / aspect)

                Rectangle {
                    visible: attachment.modelData.image
                    width: Math.round(attachment.shown)
                    height: Math.round(attachment.shown * attachment.aspect)
                    color: photo.status === Image.Ready ? "transparent" : theme.deep
                    border.color: row.picked ? theme.fg : "transparent"
                    border.width: row.picked ? 2 : 0
                    Image {
                        id: photo
                        anchors.fill: parent
                        anchors.margins: parent.border.width
                        source: attachment.modelData.thumb || ""
                        sourceSize: Qt.size(720, 720) // a bound; the image keeps its shape
                        fillMode: attachment.modelData.standIn ? Image.PreserveAspectCrop : Image.PreserveAspectFit
                        asynchronous: true
                    }
                    HoverHandler { cursorShape: Qt.PointingHandCursor }
                    TapHandler {
                        onTapped: row.viewImage(attachment.modelData.guid)
                    }
                    Rectangle {
                        visible: attachment.modelData.video && !!attachment.modelData.thumb
                        anchors.centerIn: parent
                        width: 44; height: 44; radius: 22
                        color: Qt.rgba(0, 0, 0, 0.55)
                        Text {
                            anchors.centerIn: parent
                            anchors.horizontalCenterOffset: 2
                            text: "▶"
                            color: "white"
                            font.pixelSize: 18
                        }
                    }
                    Text {
                        visible: !attachment.modelData.thumb
                        anchors.centerIn: parent
                        text: attachment.modelData.video ? qsTr("Loading video…") : qsTr("Loading photo…")
                        color: theme.muted
                        font.family: theme.font
                        font.pixelSize: 11
                    }
                }

                // Any other file: a card with a picture of its first page when the Mac has
                // one (WhatsApp keeps one for most documents), else its kind; its name, kind
                // and size. A click opens it, once it's on the Mac.
                Rectangle {
                    id: fileCard
                    objectName: "fileCard"
                    visible: !attachment.modelData.image
                    width: Math.min(Math.max(fileName.implicitWidth, fileDetail.implicitWidth) + 74, 300, row.maxWidth)
                    height: Math.max(markBox.height, fileText.implicitHeight) + 20
                    color: row.fromMe ? row.bubbleColor : theme.recv
                    Rectangle {
                        id: markBox
                        x: 10; y: 10
                        width: 40; height: 52
                        clip: true
                        color: page.status === Image.Ready ? "white" : row.fromMe ? Qt.rgba(0, 0, 0, 0.14) : theme.deep
                        Image {
                            id: page
                            anchors.fill: parent
                            visible: !!attachment.modelData.pagePreview
                            source: attachment.modelData.pagePreview ? attachment.modelData.thumb || "" : ""
                            sourceSize: Qt.size(80, 104)
                            fillMode: Image.PreserveAspectCrop
                            verticalAlignment: Image.AlignTop
                            asynchronous: true
                        }
                        Text {
                            anchors.centerIn: parent
                            visible: page.status !== Image.Ready
                            text: attachment.modelData.kindMark || "▤"
                            color: row.fromMe ? row.bubbleText : theme.muted
                            font.family: theme.font
                            font.pixelSize: 11
                            font.weight: Font.DemiBold
                        }
                    }
                    Column {
                        id: fileText
                        x: markBox.x + markBox.width + 12
                        anchors.verticalCenter: parent.verticalCenter
                        width: parent.width - x - 12
                        spacing: 3
                        Text {
                            id: fileName
                            width: parent.width
                            elide: Text.ElideMiddle
                            text: attachment.modelData.label
                            textFormat: Text.PlainText
                            color: row.fromMe ? row.bubbleText : theme.fg
                            font.family: theme.font
                            font.pixelSize: 14
                        }
                        Text {
                            id: fileDetail
                            width: parent.width
                            elide: Text.ElideRight
                            text: attachment.modelData.detail || attachment.modelData.size || ""
                            color: row.fromMe ? row.bubbleText : theme.muted
                            opacity: row.fromMe ? 0.75 : 1
                            font.family: theme.font
                            font.pixelSize: 11
                        }
                    }
                    HoverHandler { cursorShape: attachment.modelData.available ? Qt.PointingHandCursor : Qt.ArrowCursor }
                    TapHandler {
                        enabled: !!attachment.modelData.available
                        onTapped: row.openFile(attachment.modelData.guid)
                    }
                }

                // The caption, and for a photo or file the Mac doesn't have yet,
                // Download on the Mac (d on the picked message).
                Row {
                    anchors.right: row.fromMe ? parent.right : undefined
                    visible: !!attachment.modelData.caption || attachment.modelData.downloadable
                    spacing: 8
                    Text {
                        anchors.verticalCenter: parent.verticalCenter
                        visible: !!attachment.modelData.caption
                        text: attachment.modelData.caption
                        color: theme.muted
                        font.family: theme.font
                        font.pixelSize: 11
                    }
                    KeyChip {
                        anchors.verticalCenter: parent.verticalCenter
                        visible: !!attachment.modelData.downloadable
                        text: row.picked ? qsTr("d download on the Mac") : qsTr("Download on the Mac")
                        onClicked: row.downloadRequested(attachment.modelData.guid)
                        HoverHandler { cursorShape: Qt.PointingHandCursor }
                    }
                }
            }
        }

        Item {
            id: bubbleSlot
            visible: row.isBubble && (!!row.text || row.hasLink)
            anchors.right: row.fromMe ? parent.right : undefined
            width: stack.width
            height: stack.height

            // The text bubble, then a link's preview card below it.
            Column {
                id: stack
                spacing: 4
                width: Math.max(bubble.visible ? bubble.width : 0, card.visible ? card.width : 0)

                Rectangle {
                    id: bubble
                    visible: !!row.text
                    x: row.fromMe ? stack.width - width : 0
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

                    DashedBox {
                        visible: row.dashed
                        anchors.fill: parent
                    }
                }

                // Square like the rest of banter: the image on top, title and site below.
                // Links Messages has no image for show the text alone.
                Rectangle {
                    id: card
                    objectName: "linkCard"
                    visible: row.hasLink
                    x: row.fromMe ? stack.width - width : 0
                    width: Math.min(320, row.maxWidth)
                    height: cardColumn.height
                    color: theme.recv
                    border.color: theme.line
                    border.width: 1

                    Column {
                        id: cardColumn
                        width: parent.width

                        // Reads the image's own size, to tell a banner from a small one.
                        Image {
                            id: linkProbe
                            visible: false
                            source: row.hasLink ? row.link.image || "" : ""
                            asynchronous: true
                        }

                        Rectangle {
                            visible: row.hasLink && row.link.hasImage && !row.smallLinkImage
                            x: 1; y: 1
                            width: parent.width - 2
                            height: Math.round(width / 1.91)
                            color: theme.deep
                            Image {
                                anchors.fill: parent
                                source: row.hasLink ? row.link.image || "" : ""
                                sourceSize: Qt.size(parent.width * 2, parent.height * 2)
                                fillMode: Image.PreserveAspectCrop
                                asynchronous: true
                            }
                        }

                        Item {
                            width: parent.width
                            height: Math.max(cardText.height, smallImage.visible ? smallImage.height + 20 : 0)

                            Rectangle {
                                id: smallImage
                                visible: row.smallLinkImage
                                x: 10; y: 10
                                width: 56; height: 56
                                clip: true
                                color: theme.deep
                                Image {
                                    anchors.fill: parent
                                    source: row.smallLinkImage ? row.link.image || "" : ""
                                    sourceSize: Qt.size(112, 112)
                                    fillMode: Image.PreserveAspectCrop
                                    asynchronous: true
                                }
                            }

                            Column {
                                id: cardText
                                x: smallImage.visible ? smallImage.x + smallImage.width + 12 : 12
                                width: parent.width - x - 12
                                topPadding: 9
                                bottomPadding: 10
                                spacing: 3

                                Text {
                                    width: parent.width
                                    text: row.hasLink ? (row.link.title || row.link.url) : ""
                                    wrapMode: Text.Wrap
                                    maximumLineCount: 2
                                    elide: Text.ElideRight
                                    textFormat: Text.PlainText
                                    color: theme.fg
                                    font.family: theme.font
                                    font.pixelSize: 14
                                    font.weight: Font.DemiBold
                                }

                                Row {
                                    spacing: 6
                                    width: parent.width
                                    Image {
                                        id: siteIcon
                                        visible: row.hasLink && !!row.link.icon
                                        width: 14; height: 14
                                        anchors.verticalCenter: parent.verticalCenter
                                        source: row.hasLink ? row.link.icon || "" : ""
                                        sourceSize: Qt.size(28, 28)
                                        fillMode: Image.PreserveAspectFit
                                        asynchronous: true
                                    }
                                    Text {
                                        width: parent.width - (siteIcon.visible ? 20 : 0)
                                        text: row.hasLink ? (row.link.site || row.link.url) : ""
                                        elide: Text.ElideRight
                                        textFormat: Text.PlainText
                                        color: theme.muted
                                        font.family: theme.font
                                        font.pixelSize: 12
                                    }
                                }
                            }
                        }
                    }

                    MouseArea {
                        anchors.fill: parent
                        cursorShape: Qt.PointingHandCursor
                        onClicked: Qt.openUrlExternally(row.link.url)
                    }
                }
            }

            // The picked message is outlined, as on the canvas.
            Rectangle {
                visible: row.picked
                anchors.fill: stack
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
                anchors.bottom: stack.top
                anchors.bottomMargin: -10
                anchors.right: row.fromMe ? undefined : stack.right
                anchors.rightMargin: -12
                anchors.left: row.fromMe ? stack.left : undefined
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

    // "Copied" (or similar), muted, in the empty side next to the bubble; it fades.
    Text {
        id: flashText
        readonly property Item anchorItem: bubbleSlot.visible ? bubbleSlot : content
        readonly property point at: {
            void (anchorItem.x + anchorItem.y + anchorItem.width + anchorItem.height + row.width + row.height)
            return anchorItem.mapToItem(row, 0, 0)
        }
        text: row.flash || shown
        property string shown: ""
        onTextChanged: if (row.flash) shown = row.flash
        x: row.fromMe ? at.x - implicitWidth - 10 : at.x + anchorItem.width + 10
        y: at.y + Math.max(0, Math.min(anchorItem.height, 44) - implicitHeight) / 2
        opacity: row.flash ? 1 : 0
        visible: opacity > 0
        Behavior on opacity { NumberAnimation { duration: row.flash ? 120 : 400 } }
        color: theme.muted
        font.family: theme.font
        font.pixelSize: 11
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
