import QtQuick

// A photo from the thread over the whole window, whole (fit, never cropped):
// the thumbnail at once, then the full-size image when banterd has sent it.
// ← → step through the chat's photos, o opens it in the default app, and esc,
// space or a click anywhere closes it.
Item {
    id: box
    visible: false
    property var photos: [] // [{guid, thumb, aspect}] in thread order
    property int index: -1
    property string full: ""
    readonly property var current: index >= 0 && index < photos.length ? photos[index] : null
    signal closed()

    function collect() {
        const list = []
        for (let i = 0; i < backend.thread.count; ++i) {
            const row = backend.thread.get(i)
            if (row.type !== "message" || !row.attachments)
                continue
            for (const a of row.attachments)
                if (a.image && !a.video && a.available !== false)
                    list.push({ guid: a.guid, thumb: a.thumb || "", aspect: a.aspect })
        }
        return list
    }

    function open(guid) {
        photos = collect()
        index = photos.findIndex(p => p.guid === guid)
        if (index < 0)
            return
        visible = true
        keys.forceActiveFocus()
        load()
    }

    function load() {
        full = ""
        if (current)
            backend.viewAttachment(current.guid)
    }

    function step(by) {
        const next = index + by
        if (next < 0 || next >= photos.length)
            return
        index = next
        load()
    }

    function close() {
        visible = false
        full = ""
        closed()
    }

    Connections {
        target: backend
        function onAttachmentViewable(guid, url) {
            if (box.current && guid === box.current.guid)
                box.full = url
        }
    }

    Rectangle {
        anchors.fill: parent
        color: Qt.rgba(0, 0, 0, 0.88)
        TapHandler { onTapped: box.close() }
    }

    // The thumbnail fills in until the full image has loaded.
    Image {
        id: thumb
        anchors.fill: parent
        anchors.margins: 48
        visible: fullImage.status !== Image.Ready
        source: box.current ? box.current.thumb : ""
        fillMode: Image.PreserveAspectFit
        asynchronous: true
    }
    Image {
        id: fullImage
        objectName: "lightboxImage"
        anchors.fill: parent
        anchors.margins: 48
        source: box.full
        sourceSize: Qt.size(width * 2, height * 2)
        fillMode: Image.PreserveAspectFit
        asynchronous: true
        autoTransform: true
    }

    Text {
        anchors.bottom: parent.bottom
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottomMargin: 16
        text: (box.photos.length > 1 ? qsTr("%1 of %2").arg(box.index + 1).arg(box.photos.length) + "   ·   ← → " : "")
              + qsTr("o open   ·   esc close")
        color: "#bbbbbb"
        font.family: theme.font
        font.pixelSize: 11
    }

    Item {
        id: keys
        focus: box.visible
        Keys.onPressed: (event) => {
            if (event.key === Qt.Key_Escape || event.key === Qt.Key_Space) box.close()
            else if (event.key === Qt.Key_Left || event.key === Qt.Key_Up) box.step(-1)
            else if (event.key === Qt.Key_Right || event.key === Qt.Key_Down) box.step(1)
            else if (event.text === "o" && box.current) backend.openAttachment(box.current.guid)
            else return
            event.accepted = true
        }
    }
}
