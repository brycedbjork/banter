import QtQuick
import QtQuick.Shapes

// A dashed outline: what's held or not sent yet, rather than delivered.
Shape {
    id: box
    property color strokeColor: theme.accent
    preferredRendererType: Shape.CurveRenderer
    ShapePath {
        strokeColor: box.strokeColor
        strokeWidth: 1
        strokeStyle: ShapePath.DashLine
        dashPattern: [3, 2]
        fillColor: "transparent"
        startX: 0.5; startY: 0.5
        PathLine { x: box.width - 0.5; y: 0.5 }
        PathLine { x: box.width - 0.5; y: box.height - 0.5 }
        PathLine { x: 0.5; y: box.height - 0.5 }
        PathLine { x: 0.5; y: 0.5 }
    }
}
