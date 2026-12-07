import QtQuick
import QtQuick.Shapes

// Which network a chat is on, as a 12 px mark before its preview: an outlined
// bubble for iMessage (and RCS), a filled one for SMS, WhatsApp's own shape for
// WhatsApp. It takes the text's colour, so the network never changes the theme.
Item {
    id: icon
    property string service: "iMessage"
    property color color: "black"
    readonly property bool whatsApp: service === "WhatsApp"
    readonly property bool sms: service === "SMS"
    implicitWidth: 12
    implicitHeight: 12

    Shape {
        width: 16
        height: 16
        scale: icon.width / 16
        transformOrigin: Item.TopLeft
        preferredRendererType: Shape.CurveRenderer

        ShapePath {
            strokeColor: icon.color
            strokeWidth: 1.5
            fillColor: icon.sms ? icon.color : "transparent"
            joinStyle: ShapePath.RoundJoin
            PathSvg {
                path: icon.whatsApp
                    ? "M8 1.8a6.2 6.2 0 0 0-5.4 9.3L1.8 14.2l3.2-.8A6.2 6.2 0 1 0 8 1.8z"
                    : "M8 2.5c3.3 0 6 2.1 6 4.8s-2.7 4.8-6 4.8c-.7 0-1.4-.1-2-.3L3 13l.8-2.4C2.7 9.7 2 8.6 2 7.3 2 4.6 4.7 2.5 8 2.5z"
            }
        }
        ShapePath {
            strokeColor: "transparent"
            fillColor: icon.whatsApp ? icon.color : "transparent"
            PathSvg {
                path: "M5.9 5.1c-.3.3-.5.8-.3 1.5.4 1.4 1.8 2.9 3.3 3.4.7.2 1.2 0 1.5-.3l.3-.6-1.3-.7-.6.5c-.7-.3-1.3-.9-1.6-1.6l.5-.6-.7-1.3z"
            }
        }
    }
}
