import QtQuick
import QtQuick.Layouts

// The sessions in one of AgentStatus's styles: rows (compact, detailed, pets) or
// the feed.
ColumnLayout {
    id: root
    property string style: "compact"
    property int feedRows: 10
    spacing: style === "compact" ? 2 : 8

    Repeater {
        model: root.style === "feed" ? [] : AgentStatus.sessions
        AgentItem {
            required property var modelData
            Layout.fillWidth: true
            session: modelData
            style: root.style
        }
    }
    AgentFeed {
        visible: root.style === "feed"
        Layout.fillWidth: true
        rows: root.feedRows
    }
    Label {
        visible: AgentStatus.all.length === 0
        text: "No agents running"
        font.pixelSize: 11
        color: Theme.faint
    }
}
