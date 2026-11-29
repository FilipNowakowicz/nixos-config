import QtQuick
import QtQuick.Layouts

// The bar's agents panel (SUPER+A, or the agents button in the bar): every
// running session and the usage limits. 1–9 go to that session's terminal.
ColumnLayout {
    id: root
    width: 360
    spacing: 8

    onVisibleChanged: AgentStatus.watch(visible)
    function pressKey(text) {
        const n = parseInt(text);
        if (n >= 1 && n <= 9 && AgentStatus.sessions[n - 1]) {
            AgentStatus.jump(AgentStatus.sessions[n - 1]);
            return true;
        }
        return false;
    }

    // The sessions, under a summary, scrolling when there are many.
    Item {
        Layout.fillWidth: true
        implicitHeight: head.implicitHeight + Math.min(list.implicitHeight, 560) + 34
        Glass { anchors.fill: parent; radius: 22 }
        // A click on the card itself must not reach the backdrop, which closes the panel.
        MouseArea { anchors.fill: parent }
        RowLayout {
            id: head
            x: 16
            y: 12
            width: parent.width - 32
            Label { text: "Agents"; font.pixelSize: 14; font.weight: Font.Medium }
            Item { Layout.fillWidth: true }
            Label {
                text: [AgentStatus.waitingSessions.length ? AgentStatus.waitingSessions.length + " need you" : "",
                       AgentStatus.working ? AgentStatus.working + " working" : "",
                       AgentStatus.live - AgentStatus.working - AgentStatus.waitingSessions.length > 0
                           ? (AgentStatus.live - AgentStatus.working - AgentStatus.waitingSessions.length) + " idle" : ""]
                    .filter(x => x).join(" · ") || "none running"
                font.pixelSize: 11
                color: Theme.dim
            }
        }
        Flickable {
            x: 12
            y: head.y + head.height + 10
            width: parent.width - 24
            height: parent.height - y - 12
            contentHeight: list.implicitHeight
            interactive: contentHeight > height
            boundsBehavior: Flickable.StopAtBounds
            clip: true
            AgentList {
                id: list
                width: parent.width
            }
        }
    }

    Item {
        visible: AgentStatus.tools.length > 0
        Layout.fillWidth: true
        implicitHeight: limits.implicitHeight + 24
        Glass { anchors.fill: parent; radius: 22 }
        // A click on the card itself must not reach the backdrop, which closes the panel.
        MouseArea { anchors.fill: parent }
        AgentLimits {
            id: limits
            x: 16
            y: 12
            width: parent.width - 32
        }
    }
}
