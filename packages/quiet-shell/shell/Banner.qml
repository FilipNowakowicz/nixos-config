import QtQuick

NoticeCard {
    entry: Notify.shown
    anchors.right: parent.right
    anchors.rightMargin: entry ? 8 : -360
    // Just under the bar while it shows, at the very top while it is hidden.
    y: Ui.topShown ? 42 : 8
    Behavior on y { NumberAnimation { duration: Theme.motion; easing.type: Easing.OutCubic } }
    opacity: entry ? 1 : 0
    onHoveredChanged: Notify.holdBanner(hovered)
    Behavior on anchors.rightMargin { NumberAnimation { duration: Theme.motion; easing.type: Easing.OutCubic } }
    Behavior on opacity { NumberAnimation { duration: Theme.motion } }
}
