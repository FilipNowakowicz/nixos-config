import QtQuick
import QtQuick.Layouts

// The mouse and the Buds, a row each, like the phone card holds the phone and the
// tablet. The mouse is read over HID++ by status.py (scripts/hidpp.py) at most once
// a minute and keeps its last reading while it sleeps; no receiver, no row. The
// Buds show while connected: left, right and case when they have said so (a read
// means reconnecting to them, so it happens when the card appears, not on a
// timer), otherwise the one figure Bluetooth reports.
Item {
    id: root
    readonly property var mouse: Sys.mouse
    readonly property var buds: Sys.buds
    readonly property var info: Sys.budsInfo
    readonly property bool budsOn: !!buds && buds.connected
    readonly property bool lowMouse: !!mouse && mouse.level <= 15 && !mouse.charging
    function part(label, value) { return value === null || value === undefined ? "" : label + " " + value + "%"; }
    readonly property string budsText: {
        const parts = info ? [part("L", info.left), part("R", info.right), part("Case", info.case)].filter(p => p) : [];
        if (parts.length)
            return parts.join(" · ");
        return buds && buds.battery !== null ? buds.battery + "%" : "";
    }
    // The lowest of what is shown, to mark the row when a bud runs low.
    readonly property bool lowBuds: {
        const levels = info ? [info.left, info.right].filter(v => v !== null && v !== undefined) : [];
        const lowest = levels.length ? Math.min(...levels) : (buds && buds.battery !== null ? buds.battery : 100);
        return lowest <= 15;
    }

    visible: mouse !== null || budsOn
    implicitHeight: rows.implicitHeight + 24
    onBudsOnChanged: if (budsOn) Sys.refreshBuds()
    onVisibleChanged: if (visible && budsOn) Sys.refreshBuds()

    Glass { anchors.fill: parent; radius: 22 }
    ColumnLayout {
        id: rows
        x: 16
        y: 12
        width: parent.width - 32
        spacing: 8
        RowLayout {
            visible: root.mouse !== null
            Layout.fillWidth: true
            spacing: 8
            Icon { name: "mouse"; size: 14 }
            Label {
                Layout.fillWidth: true
                text: root.mouse ? root.mouse.name : ""
                elide: Text.ElideRight
                font.pixelSize: 12
                font.weight: Font.Medium
            }
            Icon {
                name: root.mouse && root.mouse.charging ? "battery-charging" : "battery-medium"
                size: 14
                color: root.lowMouse ? Theme.text : Theme.dim
            }
            Label {
                text: root.mouse ? root.mouse.level + "%" : ""
                font.pixelSize: 10
                font.features: { "tnum": 1 }
                color: root.lowMouse ? Theme.text : Theme.dim
            }
        }
        RowLayout {
            visible: root.budsOn
            Layout.fillWidth: true
            spacing: 8
            Icon { name: "headphones"; size: 14 }
            Label {
                Layout.fillWidth: true
                text: root.buds ? root.buds.name : ""
                elide: Text.ElideRight
                font.pixelSize: 12
                font.weight: Font.Medium
            }
            Label {
                visible: root.budsText !== ""
                text: root.budsText
                font.pixelSize: 10
                font.features: { "tnum": 1 }
                color: root.lowBuds ? Theme.text : Theme.dim
            }
        }
    }
}
