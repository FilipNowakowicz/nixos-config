import QtQuick
import QtQuick.Layouts

// The running sessions, one AgentItem each.
ColumnLayout {
    id: root
    spacing: 8

    Repeater {
        model: AgentStatus.sessions
        AgentItem {
            required property var modelData
            Layout.fillWidth: true
            session: modelData
        }
    }
    Label {
        visible: AgentStatus.all.length === 0
        text: "No agents running"
        font.pixelSize: 11
        color: Theme.faint
    }
}
