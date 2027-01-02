import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Services.Pipewire

Item {
    id: root
    // The unsaved network waiting for a password, if any.
    property var asked: null
    // A weak network can miss a scan, and its password field must outlive that.
    readonly property var networks: {
        const found = kind === "wifi" && Sys.state.wifi ? Sys.state.wifi.networks : [];
        return asked && !found.some(n => n.name === asked.name) ? found.concat([asked]) : found;
    }
    onKindChanged: {
        asked = null;
        if (kind === "wifi") Sys.rescanWifi();
        if (kind === "bluetooth") Sys.scanBluetooth();
        if (kind === "mullvad") Sys.loadCountries();
        if (kind === "spotify") Sys.loadSpotify();
        Qt.callLater(startCursor);
    }
    implicitHeight: body.implicitHeight + 16
    readonly property string kind: Ui.detail
    readonly property var exitNodes: Sys.state.vpn ? Sys.state.vpn.exitNodes : []
    readonly property string title: ({ wifi: "Wi-Fi", bluetooth: "Bluetooth", vpn: "VPN", sound: "Sound", theme: "Theme", mullvad: "Mullvad location", spotify: "Play on" })[kind] || ""

    function spotifyKey(device) { return "spotify " + (device.id || device.name); }
    // The row in use, where the keyboard starts: the network, device or theme that is on,
    // or else the first.
    // The VPN menu is a list of switches, so it has none, and Mullvad's list keeps its own.
    readonly property string current: {
        const key = (list, test, name) => { const row = (list || []).find(test) || (list || [])[0]; return row ? name(row) : ""; };
        if (kind === "wifi") return key(networks, n => n.active, n => n.name);
        if (kind === "bluetooth") return key(Sys.btDevices, d => d.connected, d => d.name);
        if (kind === "sound") return key(Sys.state.devices && Sys.state.devices.sinks, d => d.active, d => d.desc);
        if (kind === "theme") return "theme " + Theme.name;
        if (kind === "spotify") return key(Sys.spotify && Sys.spotify.devices, d => d.active, spotifyKey);
        return "";
    }
    // Later, because opening a menu also clears the cursor, in no fixed order.
    onCurrentChanged: Qt.callLater(startCursor)
    function startCursor() {
        // Try again is gone once the devices are there.
        const lost = kind === "spotify" && !cursorStops(body, []).some(s => s.cursorKey === Ui.detailCursor);
        if (current !== "" && (Ui.detailCursor === "" || lost))
            Ui.detailCursor = current;
    }

    // Everything j and k stop on, top to bottom. Hidden rows don't count.
    function cursorStops(item, found) {
        for (const child of item.children) {
            if (!child.visible)
                continue;
            if (child.cursorKey !== undefined)
                found.push(child);
            else
                cursorStops(child, found);
        }
        return found;
    }
    function moveCursor(step) {
        const stops = cursorStops(body, []);
        if (!stops.length)
            return;
        const at = stops.findIndex(s => s.cursorKey === Ui.detailCursor);
        Ui.detailCursor = stops[at < 0 ? 0 : Math.max(0, Math.min(stops.length - 1, at + step))].cursorKey;
        // Enter belongs to the cursor now, not to a row reached with Tab.
        Ui.refocus();
    }

    // A letter does what a click on its row does, as on the main panel. Holding one
    // down must not flip a tunnel back and forth. Every list moves Vim-style, and h and
    // l move a slider. Enter acts on the row with the cursor, if there is one.
    function pressKey(event) {
        const letter = event.text.toLowerCase();
        const enter = event.key === Qt.Key_Return || event.key === Qt.Key_Enter;
        const step = letter === "j" || event.key === Qt.Key_Down ? 1 : letter === "k" || event.key === Qt.Key_Up ? -1 : 0;
        if (kind === "vpn") {
            const rows = { t: () => Sys.toggleTailscale(), m: () => Sys.toggleMullvad() };
            if (Sys.has("vpn"))
                rows.l = () => Ui.detail = "mullvad";
            if (rows[letter]) {
                if (!event.isAutoRepeat)
                    rows[letter]();
                return true;
            }
        }
        if (kind !== "mullvad") {
            // In the theme grid, h and l move across and j and k a whole row.
            if (kind === "theme" && Ui.detailCursor.startsWith("theme ")) {
                const across = letter === "h" || event.key === Qt.Key_Left ? -1 : letter === "l" || event.key === Qt.Key_Right ? 1 : 0;
                if (across || step) {
                    moveCursor(across || step * themeGrid.columns);
                    return true;
                }
            }
            if (step) {
                moveCursor(step);
                return true;
            }
            const stop = cursorStops(body, []).find(s => s.cursorKey === Ui.detailCursor);
            if (!stop)
                return false;
            const nudge = letter === "h" || event.key === Qt.Key_Left ? -5 : letter === "l" || event.key === Qt.Key_Right ? 5 : 0;
            if (nudge && stop.nudge) {
                stop.nudge(nudge);
                return true;
            }
            if (enter && !stop.nudge && !event.isAutoRepeat) {
                stop.clicked();
                return true;
            }
            return false;
        }
        if (enter) {
            const row = Sys.countries[locations.currentIndex];
            if (row && !event.isAutoRepeat)
                Sys.setMullvadCountry(row.code);
            return true;
        }
        if (!step)
            return false;
        locations.currentIndex = Math.max(0, Math.min(locations.count - 1, locations.currentIndex + step));
        locations.positionViewAtIndex(locations.currentIndex, ListView.Contain);
        // Enter belongs to the cursor now, not to a row reached with Tab.
        Ui.refocus();
        return true;
    }

    Glass { anchors.fill: parent; radius: 26 }
    ColumnLayout {
        id: body
        x: 8
        y: 8
        width: parent.width - 16
        spacing: 0

        RowLayout {
            Layout.fillWidth: true
            Layout.preferredHeight: 34
            spacing: 6
            Press {
                implicitWidth: 28
                implicitHeight: 28
                radius: 14
                name: "Back"
                onClicked: Ui.back()
                Icon { anchors.centerIn: parent; name: "chevron-left"; size: 15 }
            }
            Label { Layout.fillWidth: true; text: root.title; font.weight: Font.DemiBold; font.pixelSize: 14 }
            KeyHint { Layout.rightMargin: 9; text: root.kind === "" ? "" : root.kind === "sound" || root.kind === "theme" ? "J K  H L  Enter" : "J K  Enter" }
            Spinner {
                Layout.rightMargin: 9
                visible: Sys.scanning && (root.kind === "wifi" || root.kind === "bluetooth") || root.kind === "spotify" && Sys.spotifyBusy
            }
        }

        // Wi-Fi
        Repeater {
            // Keyed by name, so a new signal reading updates a row instead of rebuilding
            // it, which would throw away a half-typed password.
            model: ScriptModel { values: root.networks.map(n => n.name) }
            ColumnLayout {
                id: network
                required property string modelData
                readonly property var info: root.networks.find(n => n.name === modelData)
                    ?? { name: modelData, active: false, signal: 0, security: "", known: false }
                readonly property bool enterprise: info.security.includes("802.1X")
                readonly property bool joining: Sys.joining === info.name
                readonly property bool needsPassword: !info.known && info.security !== ""
                Layout.fillWidth: true
                spacing: 0
                DetailRow {
                    Layout.fillWidth: true
                    name: network.info.name
                    title: network.info.name
                    note: network.joining ? "Joining…"
                        : network.info.active ? "Connected"
                        : network.needsPassword && network.enterprise ? "Needs setup"
                        : network.info.signal + "%"
                    locked: network.needsPassword
                    selected: network.info.active
                    busy: network.joining
                    // One join at a time, so the rest wait for it to finish.
                    opacity: Sys.joining === "" || network.joining ? 1 : 0.5
                    onClicked: {
                        if (network.info.active || Sys.joining !== "") return;
                        if (network.needsPassword && network.enterprise) {
                            Sys.openNetworkSettings();
                        } else if (network.needsPassword) {
                            root.asked = network.info;
                            password.ask();
                        } else {
                            Sys.joinWifi(network.info.name);
                        }
                    }
                }
                PasswordRow {
                    id: password
                    visible: root.asked !== null && root.asked.name === network.info.name
                    Layout.fillWidth: true
                    network: network.info.name
                    onCancelled: { root.asked = null; Ui.refocus(); }
                    onSubmitted: value => { root.asked = null; Ui.refocus(); Sys.joinWifi(network.info.name, value); }
                }
            }
        }
        FailRow { Layout.fillWidth: true; writeKey: "wifi-net" }
        DetailRow {
            visible: root.kind === "wifi"
            Layout.fillWidth: true
            Layout.topMargin: 4
            name: "Other networks"
            title: "Other Networks…"
            note: "Hidden, enterprise"
            onClicked: Sys.openNetworkSettings()
        }

        // Bluetooth
        Repeater {
            model: root.kind === "bluetooth" ? Sys.btDevices : []
            DetailRow {
                required property var modelData
                Layout.fillWidth: true
                name: modelData.name
                title: modelData.name
                note: modelData.connected ? "Connected" : "Paired"
                selected: modelData.connected
                busy: Sys.pending("bt-" + modelData.addr)
                onClicked: Sys.toggleDevice(modelData)
            }
        }
        Label {
            visible: root.kind === "bluetooth" && Sys.btNearby.length > 0
            Layout.leftMargin: 10
            Layout.topMargin: 6
            text: "Nearby"
            font.pixelSize: 12
            color: Theme.dim
        }
        Repeater {
            model: root.kind === "bluetooth" ? Sys.btNearby : []
            DetailRow {
                required property var modelData
                Layout.fillWidth: true
                name: "Pair " + modelData.name
                title: modelData.name
                note: "Pair"
                busy: Sys.pending("bt-" + modelData.addr)
                onClicked: Sys.pairDevice(modelData)
            }
        }
        Repeater {
            model: root.kind === "bluetooth" ? Object.keys(Sys.writes).filter(k => k.startsWith("bt-") && Sys.failed(k)) : []
            FailRow { required property string modelData; Layout.fillWidth: true; writeKey: modelData }
        }

        // VPN
        DetailRow {
            visible: root.kind === "vpn"
            Layout.fillWidth: true
            name: "Tailscale"
            title: "Tailscale"
            hint: "T"
            note: Sys.tailscaleOn ? "Connected" : "Off"
            selected: Sys.tailscaleOn
            busy: Sys.pending("tailscale")
            onClicked: Sys.toggleTailscale()
        }
        DetailRow {
            visible: root.kind === "vpn"
            Layout.fillWidth: true
            name: "Mullvad"
            title: "Mullvad"
            hint: "M"
            note: Sys.mullvadOn ? "Connected" : "Off"
            selected: Sys.mullvadOn
            busy: Sys.pending("mullvad")
            onClicked: Sys.toggleMullvad()
        }
        FailRow { Layout.fillWidth: true; writeKey: "mullvad" }
        DetailRow {
            visible: root.kind === "vpn" && Sys.has("vpn")
            Layout.fillWidth: true
            name: "Mullvad location"
            title: "Mullvad location"
            hint: "L"
            note: (Sys.state.vpn && Sys.state.vpn.country || "").toUpperCase()
            onClicked: Ui.detail = "mullvad"
        }
        Label {
            visible: root.kind === "vpn" && root.exitNodes.length > 0
            Layout.leftMargin: 10
            Layout.topMargin: 6
            text: "Exit node"
            font.pixelSize: 12
            color: Theme.dim
        }
        Repeater {
            model: root.kind === "vpn" && root.exitNodes.length > 0 ? [""].concat(root.exitNodes) : []
            DetailRow {
                required property string modelData
                Layout.fillWidth: true
                name: "Exit node " + (modelData || "none")
                title: modelData || "None"
                selected: Sys.state.vpn.exitNode === modelData
                busy: Sys.pendingFor("exit-node", modelData)
                onClicked: Sys.setExitNode(modelData)
            }
        }
        FailRow { Layout.fillWidth: true; writeKey: "exit-node" }

        // Mullvad location. There are about fifty countries, so this one scrolls.
        ListView {
            id: locations
            visible: root.kind === "mullvad"
            Layout.fillWidth: true
            Layout.preferredHeight: 300
            clip: true
            model: root.kind === "mullvad" ? Sys.countries : []
            boundsBehavior: Flickable.StopAtBounds
            onModelChanged: {
                currentIndex = Math.max(0, Sys.countries.findIndex(c => Sys.state.vpn && Sys.state.vpn.country === c.code));
                positionViewAtIndex(currentIndex, ListView.Contain);
            }
            delegate: DetailRow {
                required property var modelData
                width: ListView.view.width
                marked: ListView.isCurrentItem
                name: modelData.name
                title: modelData.name
                selected: Sys.state.vpn && Sys.state.vpn.country === modelData.code
                busy: Sys.pendingFor("mullvad-location", modelData.code)
                onClicked: Sys.setMullvadCountry(modelData.code)
            }
        }
        FailRow { Layout.fillWidth: true; writeKey: "mullvad-location" }

        // Sound
        Label { visible: root.kind === "sound"; Layout.leftMargin: 10; Layout.topMargin: 4; text: "Output"; font.pixelSize: 12; color: Theme.dim }
        Repeater {
            model: root.kind === "sound" && Sys.state.devices ? Sys.state.devices.sinks : []
            DetailRow {
                required property var modelData
                Layout.fillWidth: true
                name: modelData.desc
                title: modelData.desc
                selected: modelData.active
                busy: Sys.pendingFor("device-sink", modelData.name)
                onClicked: if (!modelData.active) Sys.setDefaultDevice("sink", modelData.name)
            }
        }
        FailRow { Layout.fillWidth: true; writeKey: "device-sink" }

        // Each playing app's own level. PipeWire applies these directly, so there is
        // nothing to confirm or retry, and the list follows streams as they come and go.
        // Volume is only readable while tracked, so track them while the view is open.
        readonly property var appStreams: root.kind === "sound" ? Sys.appStreams : []
        PwObjectTracker { objects: body.appStreams }
        Label { visible: body.appStreams.length > 0; Layout.leftMargin: 10; Layout.topMargin: 6; text: "Apps"; font.pixelSize: 12; color: Theme.dim }
        Repeater {
            model: body.appStreams
            RowLayout {
                id: app
                required property PwNode modelData
                readonly property string title: Sys.streamName(modelData)
                Layout.fillWidth: true
                Layout.leftMargin: 4
                Layout.rightMargin: 8
                spacing: 2
                Press {
                    implicitWidth: 28
                    implicitHeight: 28
                    radius: 14
                    name: (app.modelData.audio.muted ? "Unmute " : "Mute ") + app.title
                    onClicked: app.modelData.audio.muted = !app.modelData.audio.muted
                    Icon { anchors.centerIn: parent; name: app.modelData.audio.muted ? "volume-x" : "volume-2"; size: 14; color: app.modelData.audio.muted ? Theme.dim : Theme.text }
                }
                Label { Layout.preferredWidth: 92; text: app.title; elide: Text.ElideRight; font.pixelSize: 12; color: app.modelData.audio.muted ? Theme.dim : Theme.text }
                ThinSlider {
                    Layout.fillWidth: true
                    name: app.title + " volume"
                    cursorKey: "stream " + app.modelData.id
                    level: Math.round(app.modelData.audio.volume * 100)
                    onChanged: value => app.modelData.audio.volume = value / 100
                }
            }
        }
        Label { visible: root.kind === "sound"; Layout.leftMargin: 10; Layout.topMargin: 6; text: "Microphone"; font.pixelSize: 12; color: Theme.dim }
        ThinSlider {
            visible: root.kind === "sound"
            Layout.fillWidth: true
            Layout.leftMargin: 8
            Layout.rightMargin: 8
            name: "Microphone level"
            level: Sys.micLevel
            onChanged: value => Sys.setLevel("source", value)
        }
        Repeater {
            model: root.kind === "sound" && Sys.state.devices ? Sys.state.devices.sources : []
            DetailRow {
                required property var modelData
                Layout.fillWidth: true
                name: modelData.desc
                cursorKey: "mic " + modelData.desc
                title: modelData.desc
                selected: modelData.active
                busy: Sys.pendingFor("device-source", modelData.name)
                onClicked: if (!modelData.active) Sys.setDefaultDevice("source", modelData.name)
            }
        }
        FailRow { Layout.fillWidth: true; writeKey: "device-source" }

        // Spotify's devices
        Repeater {
            model: root.kind === "spotify" && Sys.spotify ? Sys.spotify.devices : []
            DetailRow {
                required property var modelData
                Layout.fillWidth: true
                name: "Play on " + modelData.name
                cursorKey: root.spotifyKey(modelData)
                title: modelData.name
                icon: ({ computer: "monitor", smartphone: "smartphone", tablet: "tablet", tv: "tv", stb: "tv", cast_video: "tv", game_console: "tv" })[modelData.type] || "speaker"
                note: modelData.restricted ? "Can't switch" : busy ? "Switching…" : modelData.active ? "Active" : ""
                selected: modelData.active
                busy: modelData.id !== "" && Sys.spotifyTarget === modelData.id
                // One switch at a time, so the rest wait for it to finish.
                opacity: modelData.restricted || Sys.spotifyTarget !== "" && !busy ? 0.5 : 1
                onClicked: Sys.playOn(modelData)
            }
        }
        Label {
            visible: root.kind === "spotify" && text !== ""
            Layout.fillWidth: true
            Layout.margins: 10
            text: Sys.spotify ? Sys.spotify.message : "Looking for devices…"
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            font.pixelSize: 12
            color: Theme.dim
        }
        DetailRow {
            visible: root.kind === "spotify" && Sys.spotify !== null && Sys.spotify.message !== "" && !Sys.spotifyBusy
            Layout.fillWidth: true
            name: "Try again"
            title: "Try again"
            onClicked: Sys.loadSpotify()
        }

        // Theme
        GridLayout {
            id: themeGrid
            visible: root.kind === "theme"
            Layout.fillWidth: true
            Layout.topMargin: 2
            columns: 3
            columnSpacing: 0
            rowSpacing: 0
            Repeater {
                model: root.kind === "theme" ? Theme.themes : []
                ThemeTile {
                    required property var modelData
                    Layout.fillWidth: true
                    Layout.preferredWidth: 1
                    entry: modelData
                    selected: modelData.name === Theme.name
                    busy: Sys.pendingFor("theme", modelData.name) || Sys.queuedTheme === modelData.name
                    onClicked: Sys.setTheme(modelData.name)
                }
            }
        }
        FailRow { Layout.fillWidth: true; writeKey: "theme" }
        Label {
            visible: root.kind === "theme"
            Layout.leftMargin: 10
            Layout.topMargin: 10
            Layout.bottomMargin: 2
            text: "App icons"
            font.pixelSize: 11
            font.weight: Font.DemiBold
            color: Theme.dim
        }
        Repeater {
            model: root.kind === "theme" ? [{ mono: false, title: "Colour" }, { mono: true, title: "Monochrome", note: "Colour on hover" }] : []
            DetailRow {
                required property var modelData
                Layout.fillWidth: true
                name: modelData.title + " app icons"
                title: modelData.title
                note: modelData.note || ""
                selected: Theme.monoIcons === modelData.mono
                onClicked: Theme.monoIcons = modelData.mono
            }
        }
    }
}
