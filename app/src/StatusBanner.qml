import QtQuick
import QtQuick.Layouts

// LOCKED or OFFLINE across the top of the thread: what the Mac can't do now,
// and what banter does meanwhile.
Rectangle {
    id: banner
    property string label
    property color labelColor: theme.accent
    property color background: theme.side
    property color lineColor: theme.line
    property string title
    property string detail
    property string side
    property string chip
    signal chipClicked()

    color: background
    implicitHeight: layout.implicitHeight + 28

    RowLayout {
        id: layout
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        anchors.leftMargin: 22
        anchors.rightMargin: 22
        spacing: 12

        Text {
            Layout.alignment: Qt.AlignTop
            text: banner.label
            color: banner.labelColor
            font.family: theme.font
            font.pixelSize: 12
            font.bold: true
        }
        ColumnLayout {
            Layout.fillWidth: true
            spacing: 4
            Text {
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                text: banner.title
                color: theme.fg
                font.family: theme.font
                font.pixelSize: 12
            }
            Text {
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                text: banner.detail
                color: theme.fg2
                font.family: theme.font
                font.pixelSize: 11
            }
        }
        Text {
            Layout.alignment: Qt.AlignTop
            visible: !!banner.side
            text: banner.side
            color: theme.muted
            font.family: theme.font
            font.pixelSize: 11
        }
        KeyChip {
            Layout.alignment: Qt.AlignTop
            visible: !!banner.chip
            text: banner.chip
            onClicked: banner.chipClicked()
        }
    }

    Rectangle {
        anchors.bottom: parent.bottom
        width: parent.width
        height: banner.lineColor === theme.line ? 1 : 2
        color: banner.lineColor
    }
}
