import QtQuick
import QtQuick.Layouts

Item {
    id: root
    readonly property bool hovered: hover.hovered
    implicitWidth: row.implicitWidth + 16
    implicitHeight: 68
    HoverHandler { id: hover }

    // SUPER+E hands the dock the keyboard: arrows, h and l, Tab or Home and End walk
    // it; Return or Space does what a click does; 1 to 9 go straight to an app; Up, k,
    // m or the menu key open its menu; n opens a new window and q closes the app.
    readonly property bool keyed: Ui.panel === "dock" && Ui.dockCursor >= 0
    readonly property int cursor: Math.min(Ui.dockCursor, Dockable.apps.length - 1)
    function step(by) {
        const n = Dockable.apps.length;
        if (n)
            Ui.dockCursor = (cursor + by + n) % n;
    }
    function activate() {
        Ui.dockApp(cursor + 1);
    }
    function openMenu() {
        const item = apps.itemAt(cursor);
        if (item)
            Ui.openDockMenu(item.modelData, item.mapToItem(null, item.width / 2, 0).x, true);
    }
    function pressKey(event) {
        if (!keyed || Ui.dockMenu)
            return false;
        const app = Dockable.apps[cursor];
        const k = event.key;
        const t = event.text.toLowerCase();
        const n = parseInt(t);
        if (k === Qt.Key_Left || t === "h") step(-1);
        else if (k === Qt.Key_Right || t === "l") step(1);
        else if (k === Qt.Key_Home) Ui.dockCursor = 0;
        else if (k === Qt.Key_End) Ui.dockCursor = Dockable.apps.length - 1;
        else if (k === Qt.Key_Up || k === Qt.Key_Menu || t === "k" || t === "m") openMenu();
        else if (t === " ") activate();
        else if (n >= 1 && n <= 9) Ui.dockApp(n);
        else if (t === "n" && app) { Dockable.launch(app); Ui.close(); }
        else if (t === "q" && app) Dockable.closeAll(app);
        else return false;
        return true;
    }

    Glass { anchors.fill: parent; radius: 22 }
    Row {
        id: row
        anchors.centerIn: parent
        spacing: 6
        Repeater {
            id: apps
            model: Dockable.apps
            Press {
                id: item
                required property var modelData
                required property int index
                readonly property bool minimized: modelData.windows.every(Dockable.isHidden)
                readonly property bool here: modelData.windows.some(Dockable.here)
                width: 52
                height: 56
                radius: 13
                name: modelData.name
                marked: root.keyed && index === root.cursor
                onClicked: { Dockable.click(modelData); if (Ui.overview) Ui.close(); }
                onSecondaryClicked: Ui.openDockMenu(modelData, mapToItem(null, width / 2, 0).x)
                AppIcon {
                    anchors.centerIn: parent
                    size: 44
                    icon: item.modelData.icon
                    glyph: item.modelData.glyph
                    fallback: item.modelData.name
                    lit: item.hovered || item.marked || item.modelData.windows.some(Dockable.isActive)
                    opacity: item.minimized ? 0.45 : 1
                    scale: item.hovered ? 1.1 : 1
                    Behavior on scale { NumberAnimation { duration: 120; easing.type: Easing.OutCubic } }
                }
                Item {
                    visible: item.hovered && Ui.panel === "" || item.marked && !Ui.dockMenu
                    anchors.horizontalCenter: parent.horizontalCenter
                    y: -38
                    width: nameText.implicitWidth + 18
                    height: 26
                    Glass { anchors.fill: parent; radius: 13 }
                    // With the keyboard on the dock, the number that goes straight here.
                    Label {
                        id: nameText
                        anchors.centerIn: parent
                        text: item.modelData.name + (root.keyed && item.index < 9 ? "  " + (item.index + 1) : "")
                        font.pixelSize: 12
                    }
                }
                // Bright on this desktop, faint on another, gone when minimised.
                Rectangle {
                    anchors.horizontalCenter: parent.horizontalCenter
                    anchors.bottom: parent.bottom
                    width: 4
                    height: 4
                    radius: 2
                    color: item.here ? Theme.text : Theme.faint
                    visible: !item.minimized
                }
            }
        }
    }
}
