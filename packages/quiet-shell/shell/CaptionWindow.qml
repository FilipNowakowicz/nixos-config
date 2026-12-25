import QtQuick
import Quickshell
import Quickshell.Wayland

// The caption while an agent uses your screen (Caption.qml): a pill at the bottom
// of the focused screen, over every desktop. It has a surface of its own, only as
// big as the pill, and takes clicks only on its buttons: the agent's clicks land on
// your real windows, so nothing else here may catch them.
PanelWindow {
    id: win

    readonly property bool focused: Ui.focusedScreen === "" || !screen || Ui.focusedScreen === screen.name
    readonly property bool asks: Caption.phase === "waiting"
    readonly property bool done: Caption.phase === "finished"

    visible: Caption.phase !== "" && focused
    anchors.bottom: true
    margins.bottom: Ui.dockRevealed || Ui.panel === "dock" ? 88 : 20
    exclusionMode: ExclusionMode.Ignore
    color: "transparent"
    WlrLayershell.namespace: "quiet-shell-caption"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
    implicitWidth: Caption.collapsed ? 300 : 500
    implicitHeight: body.height + 24
    mask: Region { item: buttons }

    // More solid than the shell's other glass: it is read over any window at all.
    Glass {
        anchors.fill: parent
        radius: Caption.collapsed ? height / 2 : 22
        tint: Qt.rgba(Theme.glassBase.r, Theme.glassBase.g, Theme.glassBase.b, 0.92)
    }
    Rectangle {
        anchors.fill: parent
        radius: Caption.collapsed ? height / 2 : 22
        visible: win.asks
        color: "transparent"
        border.width: 2
        border.color: Theme.accent
    }

    Column {
        id: body
        x: 18
        y: 12
        width: parent.width - 36
        spacing: 5

        Item {
            width: parent.width
            height: 26
            Icon {
                id: glyph
                anchors.verticalCenter: parent.verticalCenter
                size: 15
                color: win.asks ? Theme.accent : Theme.text
                name: win.asks ? "bell-ring" : win.done ? "check" : "monitor"
            }
            Label {
                anchors.left: glyph.right
                anchors.leftMargin: 9
                anchors.right: buttons.left
                anchors.rightMargin: 8
                anchors.verticalCenter: parent.verticalCenter
                text: Caption.collapsed ? Caption.doing : Caption.title
                font.weight: Font.Medium
            }
            Row {
                id: buttons
                anchors.right: parent.right
                anchors.rightMargin: -8
                anchors.verticalCenter: parent.verticalCenter
                spacing: 4
                CaptionButton { visible: Caption.known && !Caption.collapsed; text: "Go to chat"; onClicked: Caption.open() }
                CaptionButton { visible: Caption.host !== null; text: "Stop"; onClicked: Caption.stop() }
                CaptionButton {
                    visible: Caption.phase === "working"
                    text: Caption.collapsed ? "Show" : "Shrink"
                    onClicked: Caption.collapsed = !Caption.collapsed
                }
                CaptionButton { visible: win.done || win.asks; text: "Close"; onClicked: Caption.dismiss() }
            }
        }
        Label {
            visible: !Caption.collapsed && text !== ""
            width: parent.width
            text: Caption.words
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            maximumLineCount: Caption.phase === "working" ? 3 : 8
            font.pixelSize: 14
            lineHeight: 1.15
        }
        Label {
            visible: !Caption.collapsed && text !== ""
            width: parent.width
            text: Caption.options
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            maximumLineCount: 2
            color: Theme.dim
        }
        Label {
            visible: !Caption.collapsed
            width: parent.width
            text: [Caption.doing, Caption.left].filter(t => t).join("  ·  ")
            textFormat: Text.PlainText
            font.pixelSize: 12
            color: Theme.dim
        }
    }
}
