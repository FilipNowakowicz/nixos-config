import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.Greetd
import Quickshell.Wayland

// The login screen. A separate entry point: greetd runs it before anyone is logged
// in (modules/nixos/profiles/login-screen), and it looks like hyprlock.conf.
ShellRoot {
    id: root
    readonly property string passwordFlag: Quickshell.env("LOGIN_PASSWORD_FLAG")
    readonly property string launchedFlag: Quickshell.env("LOGIN_LAUNCHED_FLAG")
    readonly property bool fingerprint: Quickshell.env("LOGIN_FINGERPRINT") === "1"

    property bool asked: false          // PAM is waiting for the password.
    property var typed: null            // Submitted before PAM asked for it.
    property bool checking: false
    property bool leaving: false
    property string note: ""

    // The flag ends the fingerprint wait, so that PAM gets to the password.
    function begin() {
        asked = false;
        flag.exec(typed === null ? ["rm", "-f", passwordFlag] : ["touch", passwordFlag]);
    }
    function submit(password) {
        note = "";
        checking = true;
        if (asked) {
            asked = false;
            Greetd.respond(password);
        } else {
            typed = password;
            Quickshell.execDetached(["touch", passwordFlag]);
        }
    }
    function failed(message) {
        note = message;
        checking = false;
        typed = null;
        asked = false;
        // Not at once: Quickshell would take greetd's reply to the cancelled
        // attempt for a success of the new one.
        again.restart();
    }

    Component.onCompleted: begin()
    Timer { id: again; interval: 500; onTriggered: root.begin() }
    Process { id: flag; onExited: Greetd.createSession(Quickshell.env("LOGIN_USER")) }
    Process {
        id: leave
        command: ["touch", root.launchedFlag]
        onExited: Greetd.launch([Quickshell.env("LOGIN_SESSION"), ">/dev/null", "2>&1"], [], false)
    }
    // Ends the compositor and this with it, so that this picture is its last one.
    Process { id: end; command: [Quickshell.env("LOGIN_END")]; onExited: Qt.quit() }
    // The last picture drawn stays up until the desktop is there, so the fade below
    // starts this once it is done, with time to draw. Else it runs out by itself.
    Timer { id: fade; onTriggered: leave.running = true }

    Connections {
        target: Greetd
        function onAuthMessage(message, error, responseRequired, echoResponse) {
            if (!responseRequired) {
                root.note = message;
            } else if (root.typed !== null) {
                const password = root.typed;
                root.typed = null;
                Greetd.respond(password);
            } else {
                root.asked = true;
            }
        }
        function onAuthFailure(message) { root.failed("That password didn't work"); }
        function onError(error) {
            // After a wrong password, only that the attempt is already over.
            if (again.running) return;
            Quickshell.execDetached(["rm", "-f", root.launchedFlag]);
            root.leaving = false;
            root.failed("Login failed, try again");
        }
        function onLaunched() { end.running = true; }
        function onReadyToLaunch() {
            root.note = "";
            root.leaving = true;
            fade.interval = 1000;
            fade.start();
        }
    }

    SystemClock { id: clock; precision: SystemClock.Minutes }

    Variants {
        model: Quickshell.screens
        PanelWindow {
            id: win
            required property var modelData
            readonly property bool main: modelData === Quickshell.screens[0]
            screen: modelData
            anchors { left: true; right: true; top: true; bottom: true }
            exclusionMode: ExclusionMode.Ignore
            color: "black"
            WlrLayershell.layer: WlrLayer.Overlay
            WlrLayershell.namespace: "login-screen"
            WlrLayershell.keyboardFocus: main ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None

            Item {
                id: scene
                anchors.fill: parent
                opacity: ready ? 1 : 0
                property bool ready: wallpaper.status !== Image.Loading
                Behavior on opacity { NumberAnimation { duration: 240; easing.type: Easing.OutCubic } }

                Image {
                    id: wallpaper
                    anchors.fill: parent
                    source: "file://" + Quickshell.env("LOGIN_BACKGROUND")
                    fillMode: Image.PreserveAspectCrop
                    asynchronous: true
                }
                // The wallpaper as the desktop shows it, which starts on this picture.
                Image {
                    anchors.fill: parent
                    source: "file://" + Quickshell.env("LOGIN_DESKTOP")
                    fillMode: Image.PreserveAspectCrop
                    asynchronous: true
                    opacity: root.leaving ? 1 : 0
                    onOpacityChanged: if (opacity === 1 && win.main && fade.running) {
                        fade.interval = 50;
                        fade.restart();
                    }
                    Behavior on opacity { NumberAnimation { duration: 240; easing.type: Easing.InOutQuad } }
                }
            }

            Item {
                anchors.fill: parent
                opacity: root.leaving ? 0 : scene.opacity
                Behavior on opacity { enabled: root.leaving; NumberAnimation { duration: 160 } }

                Label {
                    visible: win.main
                    anchors.centerIn: parent
                    anchors.verticalCenterOffset: -240
                    text: Qt.formatDate(clock.date, "dddd d MMMM")
                    font { family: "Inter Display"; pixelSize: 29; weight: Font.DemiBold }
                    opacity: 0.85
                }
                Label {
                    visible: win.main
                    anchors.centerIn: parent
                    anchors.verticalCenterOffset: -130
                    text: Qt.formatTime(clock.date, "HH:mm")
                    font { family: "Inter Display"; pixelSize: 181; weight: Font.Bold; letterSpacing: -6 }
                    opacity: 0.85
                }

                Label {
                    visible: win.main
                    anchors { horizontalCenter: parent.horizontalCenter; bottom: field.top; bottomMargin: 14 }
                    text: root.note
                    font { family: "Inter Display"; pixelSize: 14 }
                }
                Rectangle {
                    id: field
                    visible: win.main
                    anchors { horizontalCenter: parent.horizontalCenter; bottom: parent.bottom; bottomMargin: 96 }
                    width: 280
                    height: 42
                    radius: height / 2
                    color: Qt.rgba(Theme.bg.r, Theme.bg.g, Theme.bg.b, 0.5)
                    border.width: 1
                    border.color: root.checking ? Theme.accent : Qt.rgba(Theme.text.r, Theme.text.g, Theme.text.b, 0.18)

                    TextInput {
                        id: input
                        anchors { fill: parent; leftMargin: 20; rightMargin: 20 }
                        horizontalAlignment: TextInput.AlignHCenter
                        verticalAlignment: TextInput.AlignVCenter
                        echoMode: TextInput.Password
                        passwordCharacter: "●"
                        color: Theme.text
                        font { family: "Inter Display"; pixelSize: 14; letterSpacing: 2 }
                        clip: true
                        focus: win.main
                        cursorVisible: false
                        cursorDelegate: Item {}
                        readOnly: root.checking || root.leaving
                        opacity: root.checking ? 0.5 : 1
                        Accessible.role: Accessible.EditableText
                        Accessible.name: "Password"
                        Accessible.passwordEdit: true
                        onAccepted: if (text !== "" && !readOnly) root.submit(text)
                        Keys.onEscapePressed: if (!readOnly) text = ""
                        Connections {
                            target: root
                            function onCheckingChanged() { if (!root.checking) input.text = ""; }
                        }
                    }
                    Label {
                        anchors.centerIn: parent
                        visible: input.text === ""
                        text: root.fingerprint ? "Touch sensor or type password" : "Password"
                        font { family: "Inter Display"; pixelSize: 14 }
                        color: Theme.dim
                    }
                }

                Row {
                    visible: win.main
                    anchors { right: parent.right; bottom: parent.bottom; margins: 28 }
                    spacing: 8
                    Repeater {
                        model: [
                            { name: "Restart", icon: "rotate-ccw", verb: "reboot" },
                            { name: "Shut Down", icon: "power", verb: "poweroff" }
                        ]
                        Press {
                            required property var modelData
                            implicitWidth: 42
                            implicitHeight: 42
                            radius: 21
                            rest: Theme.fill
                            name: modelData.name
                            onClicked: Quickshell.execDetached(["systemctl", modelData.verb])
                            Icon { anchors.centerIn: parent; name: modelData.icon; size: 17 }
                        }
                    }
                }
            }
        }
    }
}
