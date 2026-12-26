import QtQuick

Press {
    id: root
    property string text
    name: text
    width: label.implicitWidth + 18
    height: 26
    radius: 13
    rest: Theme.fill
    Label { id: label; anchors.centerIn: parent; text: root.text; font.pixelSize: 12 }
}
