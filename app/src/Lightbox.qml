import QtQuick
import QtMultimedia

// A photo or video from the thread over the whole window, whole (fit, never
// cropped): the thumbnail at once, then the full-size image, or the video
// playing, when banterd has sent it. ← → step through the chat's photos and
// videos, space plays and pauses a video, o opens it in the default app, and
// esc or a click outside closes it. A photo or video that isn't on the Mac shows
// the small preview WhatsApp keeps, at the photo's shape, and says so.
Item {
    id: box
    visible: false
    property var photos: [] // [{guid, thumb, aspect, video, standIn}] in thread order
    property int index: -1
    property string full: ""
    readonly property var current: index >= 0 && index < photos.length ? photos[index] : null
    readonly property bool isVideo: !!current && current.video === true
    readonly property bool standIn: !!current && current.standIn === true
    signal closed()

    function collect() {
        const list = []
        for (let i = 0; i < backend.thread.count; ++i) {
            const row = backend.thread.get(i)
            if (row.type !== "message" || !row.attachments)
                continue
            for (const a of row.attachments)
                if (a.image && (a.available !== false || a.standIn))
                    list.push({ guid: a.guid, thumb: a.thumb || "", aspect: a.aspect, video: a.video === true,
                                standIn: a.standIn === true })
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
        player.stop()
        full = ""
        if (current && !current.standIn)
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
        player.stop()
        visible = false
        full = ""
        closed()
    }

    function togglePlay() {
        if (!isVideo || !full)
            return
        if (player.playbackState === MediaPlayer.PlayingState) player.pause()
        else {
            if (player.position >= player.duration && player.duration > 0)
                player.position = 0
            player.play()
        }
    }

    function seek(ms) {
        if (isVideo && player.seekable)
            player.position = Math.max(0, Math.min(player.duration, player.position + ms))
    }

    function clock(ms) {
        const s = Math.max(0, Math.floor(ms / 1000))
        return Math.floor(s / 60) + ":" + String(s % 60).padStart(2, "0")
    }

    Connections {
        target: backend
        function onAttachmentViewable(guid, url) {
            if (box.current && guid === box.current.guid) {
                box.full = url
                if (box.isVideo)
                    player.play()
            }
        }
    }

    Rectangle {
        anchors.fill: parent
        color: Qt.rgba(0, 0, 0, 0.88)
        TapHandler { onTapped: box.close() }
    }

    // The thumbnail fills in until the full image or the video's first frame is up.
    // A stand-in is a small square crop: shown at the photo's shape, no bigger than it
    // reads, filled.
    Image {
        id: thumb
        readonly property real aspect: box.current && box.current.aspect > 0 ? box.current.aspect : 0.66
        readonly property real standInWidth: Math.min(parent.width - 96, 480, (parent.height - 160) / aspect)
        anchors.centerIn: parent
        width: box.standIn ? standInWidth : parent.width - 96
        height: box.standIn ? standInWidth * aspect : parent.height - 96
        visible: box.isVideo ? !video.shown : fullImage.status !== Image.Ready
        source: box.current ? box.current.thumb : ""
        fillMode: box.standIn ? Image.PreserveAspectCrop : Image.PreserveAspectFit
        asynchronous: true
    }
    Text {
        objectName: "lightboxStandIn"
        visible: box.standIn
        anchors.top: thumb.bottom
        anchors.topMargin: 12
        anchors.horizontalCenter: parent.horizontalCenter
        text: box.isVideo ? qsTr("WhatsApp's preview · the video isn't on the Mac yet")
                          : qsTr("WhatsApp's preview · the photo isn't on the Mac yet")
        color: "#bbbbbb"
        font.family: theme.font
        font.pixelSize: 12
    }
    Image {
        id: fullImage
        objectName: "lightboxImage"
        anchors.fill: parent
        anchors.margins: 48
        visible: !box.isVideo
        source: box.isVideo ? "" : box.full
        sourceSize: Qt.size(width * 2, height * 2)
        fillMode: Image.PreserveAspectFit
        asynchronous: true
        autoTransform: true
    }

    MediaPlayer {
        id: player
        objectName: "lightboxPlayer"
        source: box.isVideo ? box.full : ""
        videoOutput: video
        audioOutput: AudioOutput {}
    }
    VideoOutput {
        id: video
        objectName: "lightboxVideo"
        readonly property bool shown: box.isVideo && player.mediaStatus !== MediaPlayer.NoMedia
                                      && player.mediaStatus !== MediaPlayer.LoadingMedia
                                      && player.mediaStatus !== MediaPlayer.InvalidMedia
        anchors.fill: parent
        anchors.margins: 48
        visible: shown
        fillMode: VideoOutput.PreserveAspectFit
        // A click on the video plays or pauses it; outside it, closes.
        TapHandler { onTapped: box.togglePlay() }
    }

    // Over the thumbnail while the video comes from the Mac, or when it can't play.
    Text {
        anchors.centerIn: parent
        visible: box.isVideo && !box.standIn && (!box.full || player.mediaStatus === MediaPlayer.InvalidMedia)
        text: player.mediaStatus === MediaPlayer.InvalidMedia ? qsTr("banter can't play this video · o opens it")
                                                              : qsTr("Loading video…")
        color: "#eeeeee"
        font.family: theme.font
        font.pixelSize: 13
        style: Text.Outline
        styleColor: Qt.rgba(0, 0, 0, 0.6)
    }

    // Where the video is, and how long it runs.
    Item {
        id: scrub
        visible: box.isVideo && video.shown && player.duration > 0
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        anchors.leftMargin: 48
        anchors.rightMargin: 48
        anchors.bottomMargin: 36
        height: 16
        Text {
            id: elapsed
            anchors.verticalCenter: parent.verticalCenter
            text: box.clock(player.position)
            color: "#bbbbbb"
            font.family: theme.font
            font.pixelSize: 11
        }
        Text {
            id: total
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            text: box.clock(player.duration)
            color: "#bbbbbb"
            font.family: theme.font
            font.pixelSize: 11
        }
        Rectangle {
            id: track
            anchors.left: elapsed.right
            anchors.right: total.left
            anchors.leftMargin: 12
            anchors.rightMargin: 12
            anchors.verticalCenter: parent.verticalCenter
            height: 3
            color: Qt.rgba(1, 1, 1, 0.2)
            Rectangle {
                width: player.duration > 0 ? parent.width * player.position / player.duration : 0
                height: parent.height
                color: "#eeeeee"
            }
            TapHandler {
                margin: 8
                onTapped: (point) => { if (player.seekable) player.position = player.duration * point.position.x / track.width }
            }
        }
    }

    Text {
        anchors.bottom: parent.bottom
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottomMargin: 12
        text: (box.photos.length > 1 ? qsTr("%1 of %2").arg(box.index + 1).arg(box.photos.length) + "   ·   ← → " : "")
              + (box.isVideo && !box.standIn ? qsTr("space play   ·   , . skip   ·   ") : "")
              + (box.standIn ? qsTr("esc close") : qsTr("o open   ·   esc close"))
        color: "#bbbbbb"
        font.family: theme.font
        font.pixelSize: 11
    }

    Item {
        id: keys
        focus: box.visible
        Keys.onPressed: (event) => {
            if (event.key === Qt.Key_Escape) box.close()
            else if (event.key === Qt.Key_Space) { if (box.isVideo) box.togglePlay(); else box.close() }
            else if (event.key === Qt.Key_Left || event.key === Qt.Key_Up) box.step(-1)
            else if (event.key === Qt.Key_Right || event.key === Qt.Key_Down) box.step(1)
            else if (event.text === ",") box.seek(-5000)
            else if (event.text === ".") box.seek(5000)
            else if (event.text === "o" && box.current && !box.standIn) { player.pause(); backend.openAttachment(box.current.guid) }
            else return
            event.accepted = true
        }
    }
}
