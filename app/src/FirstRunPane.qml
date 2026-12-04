import QtQuick
import QtQuick.Layouts

// First run: what the Mac needs to give banter, checked live. Reading works
// as soon as the history check passes; space opens messages meanwhile.
Rectangle {
    id: firstRun
    color: theme.bg
    signal finished()
    onVisibleChanged: if (visible) keys.forceActiveFocus()
    Component.onCompleted: if (visible) keys.forceActiveFocus()

    readonly property bool allDone: {
        for (const check of backend.checks)
            if (!check.optional && check.state !== "done" && check.state !== "next") return false
        return backend.checks.length > 0
    }

    Item {
        id: keys
        focus: firstRun.visible
        Keys.onPressed: (event) => {
            if (backend.askToConnect && (event.key === Qt.Key_Return || event.key === Qt.Key_Enter))
                backend.checkAgain()
            else if (backend.askToConnect && event.key === Qt.Key_Space)
                return
            else if (event.key === Qt.Key_Space || (firstRun.allDone && (event.key === Qt.Key_Return || event.key === Qt.Key_Enter)))
                firstRun.finished()
            else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter)
                backend.checkAgain()
            else if (event.key === Qt.Key_Q && (event.modifiers & Qt.ControlModifier))
                win.requestQuit()
            else return
            event.accepted = true
        }
    }

    ColumnLayout {
        anchors.centerIn: parent
        width: Math.min(parent.width - 48, 600)
        spacing: 0

        Text {
            text: "banter"
            color: theme.fg
            font.family: theme.font
            font.pixelSize: 20
            font.bold: true
        }
        Text {
            Layout.fillWidth: true
            Layout.topMargin: 10
            Layout.bottomMargin: 20
            wrapMode: Text.Wrap
            text: backend.askToConnect
                  ? qsTr("iMessage through your Mac. banter connects to %1 over SSH once you say so.").arg(backend.host)
                  : qsTr("iMessage through your Mac. Checking what %1 needs to give banter.").arg(backend.host)
            color: theme.fg2
            font.family: theme.font
            font.pixelSize: 13
        }

        Rectangle {
            Layout.fillWidth: true
            implicitHeight: checkColumn.implicitHeight + 2
            color: "transparent"
            border.color: theme.line

            ColumnLayout {
                id: checkColumn
                x: 1; y: 1
                width: parent.width - 2
                spacing: 0

                Repeater {
                    model: backend.checks
                    delegate: Rectangle {
                        id: check
                        required property var modelData
                        required property int index
                        readonly property bool waiting: modelData.state === "waiting"
                        readonly property bool failed: modelData.state === "failed"
                        Layout.fillWidth: true
                        implicitHeight: checkRow.implicitHeight + 28
                        color: waiting ? Qt.rgba(theme.selection.r, theme.selection.g, theme.selection.b, theme.light ? 0.6 : 0.9)
                             : failed ? Qt.rgba(theme.red.r, theme.red.g, theme.red.b, 0.12) : "transparent"
                        Rectangle {
                            visible: check.index > 0
                            width: parent.width; height: 1
                            color: theme.line
                        }

                        RowLayout {
                            id: checkRow
                            x: 16
                            anchors.verticalCenter: parent.verticalCenter
                            width: parent.width - 32
                            spacing: 14
                            Text {
                                Layout.alignment: Qt.AlignTop
                                Layout.preferredWidth: 12
                                text: check.modelData.state === "done" ? "✓" : check.waiting ? "●" : check.failed ? "✕" : "○"
                                color: check.waiting ? theme.accent : check.failed ? theme.red : check.modelData.state === "done" ? theme.fg2 : theme.muted
                                font.family: theme.font
                                font.pixelSize: 13
                            }
                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: 4
                                Text {
                                    Layout.fillWidth: true
                                    text: check.modelData.title
                                    color: theme.fg
                                    font.family: theme.font
                                    font.pixelSize: 13
                                    elide: Text.ElideRight
                                }
                                Text {
                                    Layout.fillWidth: true
                                    visible: !!check.modelData.detail
                                    text: check.modelData.detail
                                    wrapMode: Text.Wrap
                                    color: check.failed ? theme.red : check.waiting ? theme.fg2 : theme.muted
                                    font.family: theme.font
                                    font.pixelSize: 12
                                }
                            }
                            Text {
                                Layout.alignment: Qt.AlignTop
                                text: check.modelData.value || (check.waiting ? qsTr("waiting") : check.modelData.state === "next" ? qsTr("next") : "")
                                color: check.waiting ? theme.accent : theme.muted
                                font.family: theme.font
                                font.pixelSize: 12
                            }
                        }
                    }
                }
            }
        }

        RowLayout {
            Layout.topMargin: 22
            spacing: 14
            Rectangle {
                implicitWidth: buttonText.implicitWidth + 28
                implicitHeight: 34
                color: theme.accent
                radius: Math.min(4, theme.radius)
                Text {
                    id: buttonText
                    anchors.centerIn: parent
                    text: backend.askToConnect ? qsTr("↵ Connect to %1").arg(backend.host)
                        : firstRun.allDone ? qsTr("↵ Open messages") : qsTr("↵ Check again")
                    color: theme.onAccent
                    font.family: theme.font
                    font.pixelSize: 12
                    font.bold: true
                }
                TapHandler { onTapped: firstRun.allDone && !backend.askToConnect ? firstRun.finished() : backend.checkAgain() }
            }
            Text {
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                text: backend.askToConnect ? qsTr("ctrl q quits without connecting")
                    : firstRun.allDone ? qsTr("space open messages") : qsTr("space open messages now · you can read while this finishes")
                color: theme.muted
                font.family: theme.font
                font.pixelSize: 12
                // The hint is a way in too, so a pointer never gets stuck here.
                TapHandler { enabled: !backend.askToConnect; onTapped: firstRun.finished() }
                HoverHandler { enabled: !backend.askToConnect; cursorShape: Qt.PointingHandCursor }
            }
        }
    }
}
