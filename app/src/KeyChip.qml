import QtQuick

// A key hint in a box ("ctrl f find"), clickable for the mouse too.
Rectangle {
    id: chip
    property alias text: label.text
    property int count: 0
    signal clicked()
    implicitWidth: row.implicitWidth + 14
    implicitHeight: row.implicitHeight + 6
    color: "transparent"
    border.color: theme.line
    radius: Math.min(4, theme.radius)

    Row {
        id: row
        anchors.centerIn: parent
        spacing: 6
        Text {
            id: label
            color: theme.muted
            font.family: theme.font
            font.pixelSize: 11
        }
        Rectangle {
            visible: chip.count > 0
            width: countText.implicitWidth + 8
            height: countText.implicitHeight
            color: theme.accent
            Text {
                id: countText
                anchors.centerIn: parent
                text: chip.count.toLocaleString(Qt.locale(), 'f', 0)
                color: theme.onAccent
                font.family: theme.font
                font.pixelSize: 10
                font.bold: true
            }
        }
    }
    TapHandler { onTapped: chip.clicked() }
}
