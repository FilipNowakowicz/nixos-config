//@ pragma UseQApplication
//@ pragma IconTheme Adwaita
// IconTheme: named icons (notification icons such as network-server) resolve in the
// same theme as GTK apps (gtk.iconTheme in home/profiles/desktop.nix); without it
// Qt looks only in hicolor and shows a checkerboard for anything else.
import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland
import Quickshell.Services.Polkit
import Quickshell.Services.SystemTray

ShellRoot {
    id: root

    // Starts following Agent Desktop's events with the shell (see Agents.qml).
    readonly property int agentRequests: Agents.requests

    // Hyprland's binds reach these directly (`hl.dsp.global("quiet-shell:spotlight")`).
    // Spawning `quiet-shell-ipc` instead took long enough that the first letter typed
    // after SUPER+Space could land in the window underneath.
    GlobalShortcut { appid: "quiet-shell"; name: "system"; onPressed: Ui.open("system") }
    GlobalShortcut { appid: "quiet-shell"; name: "notes"; onPressed: { Ui.close(); Sys.openNotes(); } }
    GlobalShortcut { appid: "quiet-shell"; name: "controls"; onPressed: Ui.open("controls") }
    GlobalShortcut { appid: "quiet-shell"; name: "pin"; onPressed: Ui.pinned = !Ui.pinned }
    GlobalShortcut { appid: "quiet-shell"; name: "spotlight"; onPressed: Ui.toggleSpotlight() }
    GlobalShortcut { appid: "quiet-shell"; name: "notifications"; onPressed: Ui.open("notifications") }
    GlobalShortcut { appid: "quiet-shell"; name: "agents"; onPressed: Ui.open("agents") }
    GlobalShortcut { appid: "quiet-shell"; name: "overview"; onPressed: Ui.toggleOverview() }
    GlobalShortcut { appid: "quiet-shell"; name: "screenshot"; onPressed: Ui.toggleScreenshot() }
    GlobalShortcut { appid: "quiet-shell"; name: "shortcuts"; onPressed: Ui.toggleCheatSheet() }
    GlobalShortcut { appid: "quiet-shell"; name: "clipboard"; onPressed: Ui.openClipboard() }
    GlobalShortcut { appid: "quiet-shell"; name: "dock"; onPressed: Ui.toggleDockKeys() }
    // SUPER+ALT+1 to 9: the dock's apps, counted from the left.
    GlobalShortcut { appid: "quiet-shell"; name: "dock1"; onPressed: Ui.dockApp(1) }
    GlobalShortcut { appid: "quiet-shell"; name: "dock2"; onPressed: Ui.dockApp(2) }
    GlobalShortcut { appid: "quiet-shell"; name: "dock3"; onPressed: Ui.dockApp(3) }
    GlobalShortcut { appid: "quiet-shell"; name: "dock4"; onPressed: Ui.dockApp(4) }
    GlobalShortcut { appid: "quiet-shell"; name: "dock5"; onPressed: Ui.dockApp(5) }
    GlobalShortcut { appid: "quiet-shell"; name: "dock6"; onPressed: Ui.dockApp(6) }
    GlobalShortcut { appid: "quiet-shell"; name: "dock7"; onPressed: Ui.dockApp(7) }
    GlobalShortcut { appid: "quiet-shell"; name: "dock8"; onPressed: Ui.dockApp(8) }
    GlobalShortcut { appid: "quiet-shell"; name: "dock9"; onPressed: Ui.dockApp(9) }
    GlobalShortcut { appid: "quiet-shell"; name: "timerStop"; onPressed: Sys.stopFirstRing() }
    GlobalShortcut { appid: "quiet-shell"; name: "timerRestart"; onPressed: Sys.restartFirstRing() }
    GlobalShortcut { appid: "quiet-shell"; name: "brightnessUp"; onPressed: Sys.nudgeBrightness(5) }
    GlobalShortcut { appid: "quiet-shell"; name: "brightnessDown"; onPressed: Sys.nudgeBrightness(-5) }
    GlobalShortcut { appid: "quiet-shell"; name: "volumeUp"; onPressed: Sys.nudgeVolume(5) }
    GlobalShortcut { appid: "quiet-shell"; name: "volumeDown"; onPressed: Sys.nudgeVolume(-5) }
    GlobalShortcut { appid: "quiet-shell"; name: "mute"; onPressed: Sys.nudgeMute() }
    // The media keys, which the Buds' buttons send when they are connected.
    GlobalShortcut { appid: "quiet-shell"; name: "mediaPlayPause"; onPressed: Sys.mediaCommand("play-pause") }
    GlobalShortcut { appid: "quiet-shell"; name: "mediaNext"; onPressed: Sys.mediaCommand("next") }
    GlobalShortcut { appid: "quiet-shell"; name: "mediaPrevious"; onPressed: Sys.mediaCommand("previous") }
    GlobalShortcut { appid: "quiet-shell"; name: "micMute"; onPressed: Sys.toggleMic() }
    GlobalShortcut { appid: "quiet-shell"; name: "touchpad"; onPressed: Sys.toggleTouchpad() }

    IpcHandler {
        target: "shell"
        function controls(): void { Ui.open("controls"); }
        function system(): void { Ui.open("system"); }
        function notes(): void { Ui.close(); Sys.openNotes(); }
        // Opens one control's details directly, e.g. `detail sound`.
        function detail(kind: string): void {
            if (Ui.panel !== "controls")
                Ui.open("controls");
            Ui.detail = kind;
        }
        function notifications(): void { Ui.open("notifications"); }
        function agents(): void { Ui.open("agents"); }
        // From Claude Code's hooks: a turn ended ("finished"), it needs you
        // ("waiting"), or you were looking at it already ("seen").
        function agentEvent(event: string, session: string, cwd: string, text: string): void { AgentStatus.hook(event, session, cwd, text); }
        function spotlight(): void { Ui.toggleSpotlight(); }
        function overview(): void { Ui.toggleOverview(); }
        function volume(step: int): void { Sys.nudgeVolume(step); }
        function mute(): void { Sys.nudgeMute(); }
        function brightness(step: int): void { Sys.nudgeBrightness(step); }
        function micMute(): void { Sys.toggleMic(); }
        function touchpad(): void { Sys.toggleTouchpad(); }
        // From hyprland.lua (SUPER+M and SUPER+D): shown on the HUD, not kept as notifications.
        function layout(name: string): void {
            const icons = { dwindle: "layout-grid", master: "panel-left", scrolling: "columns-3" };
            Ui.showLabel(icons[name] || "layout-grid", name.charAt(0).toUpperCase() + name.slice(1));
        }
        function desktopMode(on: bool): void { Ui.showLabel(on ? "app-window" : "layout-grid", on ? "Windows float" : "Tiling"); }
        // Runs a capture as the picker's buttons do: area, window, screen or text.
        function capture(mode: string): void { Sys.screenshot(mode); }
        // An area capture of "x,y wxh", as dragging it out in the picker does.
        function captureArea(region: string): void { Sys.screenshot("area", region); }
        function switcher(step: int): void { Ui.stepSwitcher(step); }
        function switcherDone(): void { Ui.commitSwitcher(); }
        function clipboard(): void { Ui.openClipboard(); }
        function dock(): void { Ui.toggleDockKeys(); }
        function dockApp(n: int): void { Ui.dockApp(n); }
        function timerStop(): void { Sys.stopFirstRing(); }
        function timerRestart(): void { Sys.restartFirstRing(); }
        function screenshot(): void { Ui.toggleScreenshot(); }
        function shortcuts(): void { Ui.toggleCheatSheet(); }
        function pin(): void { Ui.pinned = !Ui.pinned; }
        function close(): void { Ui.close(); }
        function testAuth(): void { testAuth.active = true; }
        function reloadTheme(): void { Theme.reload(); }
        function state(): string {
            return JSON.stringify({ panel: Ui.panel, detail: Ui.detail, cursor: Ui.detailCursor, spotlight: Ui.spotlight, overview: Ui.overview, top: Ui.topShown, dock: Ui.dockRevealed, writes: Object.keys(Sys.writes), clipboard: Ui.clipboard, results: Ui.spotlightResults, query: Ui.spotlightQuery, noticeScroll: Ui.noticeScroll, place: Sys.place, clock: Sys.clock("HH:mm"), joining: Sys.joining, auth: Ui.auth ? Ui.auth.message : "", authFailed: !!Ui.auth && Ui.auth.failed, failed: Sys.failedCount, theme: Theme.name, monoIcons: Theme.monoIcons, notices: Notify.items.length, noticeList: Notify.items.map(i => [i.app, i.title]), banner: !!Notify.shown, bannerBody: Notify.shown ? Notify.shown.body : "", focus: Sys.focusMode, deskHud: Ui.deskHud, screenshot: Ui.screenshot, cheatSheet: Ui.cheatSheet, shortcuts: Ui.shortcuts.reduce((all, column) => all.concat(column), []).filter(r => r.length > 1).map(r => r[0]), weather: Sys.weather, agenda: Sys.agenda, confirm: Ui.confirm ? Ui.confirm.action : "", hud: Ui.hud, media: Sys.media, touchpadOn: Sys.touchpadOn, switcher: Ui.switcher ? Ui.switcherIndex : -1, active: Hyprland.activeToplevel ? Hyprland.activeToplevel.title : "", recent: Dockable.recentWindows.map(t => t.address), apps: Dockable.apps.map(a => ({ name: a.name, windows: a.windows.length, hidden: a.windows.filter(Dockable.isHidden).length })), tray: SystemTray.items.values.map(i => i.id), trayOpen: Ui.trayOpen, dockCursor: Ui.panel === "dock" ? Ui.dockCursor : -1, dockMenu: Ui.dockMenu ? Ui.dockMenu.app.name : "", screen: Ui.focusedScreen, sys: Sys.state, countries: Sys.countries.map(c => c.code), streams: Sys.appStreams.map(Sys.streamName), agentRequests: Agents.requests, caption: { phase: Caption.phase, title: Caption.title, words: Caption.words, doing: Caption.doing, collapsed: Caption.collapsed }, agents: AgentStatus.all.map(s => [AgentStatus.title(s), s.state]), timers: Sys.timers.map(t => t.label), ringing: Sys.ringing.map(t => t.label) });
        }
    }

    // Focus moves around while monitors come and go, and the events can leave the shell
    // on the wrong screen. Read the settled answer from Hyprland afterwards.
    Connections {
        target: Quickshell
        function onScreensChanged() { resync.left = 2; resync.restart(); }
    }
    Connections {
        target: Hyprland
        function onRawEvent(event) {
            if (event.name.startsWith("monitor")) {
                resync.left = 2;
                resync.restart();
            }
        }
    }
    Timer {
        id: resync
        interval: 400
        property int left: 0
        onTriggered: {
            Hyprland.refreshMonitors();
            if (left-- > 0)
                restart();
        }
    }

    // Fresh state while someone is looking closely; pinned capsules alone only show
    // the clock, battery and connections, which a slower refresh keeps current.
    Binding { target: Sys; property: "live"; value: Ui.blocking || Ui.topRevealed || Ui.panel !== "" }
    Binding { target: Sys; property: "glance"; value: Ui.pinned }

    // Both ends of SUPER+Tab arrive here in order. As separate processes, a quick tap's
    // release could overtake its press and leave the switcher open.
    GlobalShortcut { appid: "quiet-shell"; name: "switcher"; onPressed: Ui.stepSwitcher(1) }
    GlobalShortcut { appid: "quiet-shell"; name: "switcher-back"; onPressed: Ui.stepSwitcher(-1) }
    GlobalShortcut {
        appid: "quiet-shell"
        name: "switcher-done"
        onPressed: Ui.commitSwitcher()
        onReleased: Ui.commitSwitcher()
    }
    // The switcher leaves the keyboard with Hyprland, so Escape arrives this way.
    GlobalShortcut { appid: "quiet-shell"; name: "switcher-cancel"; onPressed: Ui.switcher = false }

    // Asks for passwords on behalf of apps. Tests load a stand-in, because polkit needs the system bus.
    PolkitAgent { id: polkit }
    Loader { id: testAuth; active: false; source: Quickshell.env("QUIET_TEST_AUTH") ?? "" }
    Connections {
        target: testAuth.item
        function onClosed() { testAuth.active = false; }
    }
    Binding {
        target: Ui
        property: "auth"
        value: testAuth.item ?? (polkit.flow && !polkit.flow.isCompleted ? polkit.flow : null)
    }

    Variants {
        model: Quickshell.screens
        ShellWindow {
            required property var modelData
            screen: modelData
        }
    }
    Variants {
        model: Quickshell.screens
        CaptionWindow {
            required property var modelData
            screen: modelData
        }
    }
}
