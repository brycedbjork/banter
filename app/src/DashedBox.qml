import QtQuick

// A dashed outline: what's held or not sent yet, rather than delivered.
// Painted on a Canvas rather than a Shape: a Shape's curve renderer could
// leave its outline drawn, outside the thread's clip, after the row it
// belonged to was sent and removed.
Canvas {
    id: box
    property color strokeColor: theme.accent
    onStrokeColorChanged: requestPaint()
    onWidthChanged: requestPaint()
    onHeightChanged: requestPaint()
    onVisibleChanged: if (visible) requestPaint()
    onPaint: {
        const ctx = getContext("2d")
        ctx.reset()
        ctx.strokeStyle = box.strokeColor
        ctx.lineWidth = 1
        ctx.setLineDash([3, 2])
        ctx.strokeRect(0.5, 0.5, width - 1, height - 1)
    }
}
