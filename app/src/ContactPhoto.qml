import QtQuick

// A square contact photo: the person's or group's, two members' overlapped
// for a group without one, or a plain tile with initials, # for short codes
// and ? for unknown numbers. Square because Hyprland's rounding is.
Item {
    id: photo
    property string photo1
    property string photo2
    property string glyph
    property color outline: theme.side
    property int size: 38
    width: size
    height: size

    Rectangle {
        anchors.fill: parent
        visible: !photo.photo1
        color: theme.deep
        radius: Math.min(4, theme.radius)
        Text {
            anchors.centerIn: parent
            text: photo.glyph
            color: theme.fg2
            font.family: theme.font
            font.pixelSize: photo.glyph.length > 1 ? Math.round(photo.size * 0.28) : Math.round(photo.size * 0.33)
            font.bold: true
        }
    }

    Image {
        visible: !!photo.photo1 && !photo.photo2
        anchors.fill: parent
        source: photo.photo1 && !photo.photo2 ? photo.photo1 : ""
        sourceSize: Qt.size(photo.size * 2, photo.size * 2)
        fillMode: Image.PreserveAspectCrop
        asynchronous: true
        smooth: true
    }

    Item {
        anchors.fill: parent
        visible: !!photo.photo2
        readonly property int part: Math.round(photo.size * 0.68)
        Image {
            x: 0; y: 0
            width: parent.part; height: parent.part
            source: photo.photo2 ? photo.photo1 : ""
            sourceSize: Qt.size(width * 2, height * 2)
            fillMode: Image.PreserveAspectCrop
            asynchronous: true
        }
        Rectangle {
            x: photo.size - parent.part - 2; y: photo.size - parent.part - 2
            width: parent.part + 2; height: parent.part + 2
            color: photo.outline
        }
        Image {
            x: photo.size - parent.part; y: photo.size - parent.part
            width: parent.part; height: parent.part
            source: photo.photo2
            sourceSize: Qt.size(width * 2, height * 2)
            fillMode: Image.PreserveAspectCrop
            asynchronous: true
        }
    }
}
