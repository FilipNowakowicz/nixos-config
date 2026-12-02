import QtQuick
import QtQuick.Layouts

// The Buds on one line, like the mouse: their name and battery. It shows only while
// they are connected, and the battery is what Bluetooth already reports, so it
// never reconnects to them to ask (the control centre does that).
Item {
    id: root
    readonly property var buds: Sys.buds
    readonly property bool low: !!buds && buds.battery !== null && buds.battery <= 15
    visible: !!buds && buds.connected
    implicitHeight: visible ? row.implicitHeight + 24 : 0

    Glass { anchors.fill: parent; radius: 22 }
    RowLayout {
        id: row
        x: 16
        y: 12
        width: parent.width - 32
        spacing: 8
        Icon { name: "headphones"; size: 14 }
        Label {
            Layout.fillWidth: true
            text: root.buds ? root.buds.name : ""
            elide: Text.ElideRight
            font.pixelSize: 12
            font.weight: Font.Medium
        }
        Icon { visible: root.buds && root.buds.battery !== null; name: "battery-medium"; size: 14; color: root.low ? Theme.text : Theme.dim }
        Label {
            visible: root.buds && root.buds.battery !== null
            text: root.buds && root.buds.battery !== null ? root.buds.battery + "%" : ""
            font.pixelSize: 10
            font.features: { "tnum": 1 }
            color: root.low ? Theme.text : Theme.dim
        }
    }
}
