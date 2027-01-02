pragma Singleton
import QtQuick
import Quickshell
import Quickshell.Hyprland

// Which surfaces are open. One owner, so nothing can fight over visibility.
Singleton {
    id: root

    property string panel: ""            // "", controls, notifications, agents, system, battery
    property string detail: ""           // "", wifi, bluetooth, vpn, sound, theme, spotify
    property string detailCursor: ""     // Which row or slider j and k are on.
    property bool spotlight: false
    property bool overview: false
    property bool topRevealed: false
    property bool dockRevealed: false
    property bool pinned: false
    property bool dragging: false
    property var confirm: null           // { title, body, action, command }
    property var auth: null              // polkit's request for a password
    onAuthChanged: refocus()
    property var hud: null               // { kind, level, muted }, { kind, on, toggle } or { kind: "label", icon, text, toggle }
    property var dockMenu: null          // { app, x, keys }
    // Closing the menu takes its focused row with it; the dock keys need the keyboard back.
    onDockMenuChanged: refocus()
    property int dockCursor: -1          // The dock app the keyboard is on (SUPER+E), or -1.
    property int deskHud: 0
    Timer { id: deskTimer; interval: 900; onTriggered: root.deskHud = 0 }
    Connections {
        target: Hyprland
        function onFocusedWorkspaceChanged() {
            const ws = Hyprland.focusedWorkspace;
            // Startup isn't a change, and the bar or overview already shows it.
            if (ws && ws.id > 0 && root.deskSeen && !root.topShown && !root.overview) {
                root.deskHud = ws.id;
                deskTimer.restart();
            }
            root.deskSeen = true;
        }
    }
    property bool deskSeen: false
    property bool screenshot: false
    property bool cheatSheet: false
    // Each list is a column. A one-item row is a heading.
    readonly property var shortcuts: [
        [
            ["Windows"],
            ["SUPER + Return", "Terminal"],
            ["SUPER + b", "Browser"],
            ["SUPER + apostrophe", "Close window"],
            ["SUPER + minus", "Minimise window"],
            ["SUPER + T", "Float window"],
            ["SUPER + F", "Maximise"],
            ["SUPER + SHIFT + F", "Fullscreen"],
            ["SUPER + D", "Desktop mode: float all"],
            ["SUPER + M", "Layout of this desktop"],
            ["SUPER + ALT + period", "Wider column (scrolling)"],
            ["SUPER + ALT + Return", "Swap into master"],
            ["SUPER + Tab", "Switch window"],
            ["SUPER + h", "Focus left"],
            ["SUPER + l", "Focus right"],
            ["Click hints"],
            ["SUPER + g", "Click in this window"],
            ["SUPER + SHIFT + g", "Click anywhere"],
            ["SUPER + CTRL + g", "Right-click"],
            ["Desktops"],
            ["SUPER + 1", "Go to desktop 1"],
            ["SUPER + SHIFT + 1", "Move window to desktop 1"],
            ["Dock"],
            ["SUPER + e", "Dock: ←→ ⏎ ↑ n q"],
            ["SUPER + ALT + 1", "Go to dock app 1"]
        ],
        [
            ["Shell"],
            ["SUPER + Space", "Spotlight"],
            ["SUPER + c", "Control centre"],
            ["SUPER + n", "Notifications"],
            ["SUPER + a", "Agents"],
            ["SUPER + o", "Overview"],
            ["SUPER + V", "Clipboard history"],
            ["SUPER + W", "Keep the bar open"],
            ["SUPER + slash", "Shortcuts"],
            ["SUPER + SHIFT + n", "Notes"],
            ["SUPER + grave", "Scratch terminal"],
            ["SUPER + x", "Stop a ringing timer"],
            ["SUPER + r", "Restart timer, snooze alarm"],
            ["Capture"],
            ["SUPER + SHIFT + s", "Screenshot or copy text"],
            ["System"],
            ["SUPER + Escape", "Power menu"],
            ["SUPER + BackSpace", "Lock"]
        ]
    ]
    property bool switcher: false
    property int switcherIndex: 0

    // Hyprland sends no focus event when the focused monitor is unplugged, so it can
    // name a screen that's gone. Then every remaining screen counts, or nothing shows.
    // Quickshell can also lose its answer if a refresh overlaps a new monitor, so the
    // last focus event, which arrives in order, comes first.
    property string lastFocusEvent: ""
    Connections {
        target: Hyprland
        function onRawEvent(event) {
            if (event.name === "focusedmon")
                root.lastFocusEvent = event.data.split(",")[0];
            else if (event.name === "monitorremoved" && event.data === root.lastFocusEvent)
                root.lastFocusEvent = "";
        }
    }
    readonly property string focusedScreen: {
        const m = Hyprland.focusedMonitor;
        const candidates = [lastFocusEvent, m ? m.name : ""];
        return candidates.find(name => Quickshell.screens.some(s => s.name === name)) ?? "";
    }
    // The dock and its menu sit at the bottom; the bar has nothing to add to them.
    readonly property bool topShown: topRevealed || pinned || (panel !== "" && panel !== "dock")
    // The bar's app icons, unfolded; they fold again when the bar hides.
    property bool trayOpen: false
    onTopShownChanged: if (!topShown) trayOpen = false
    readonly property bool blocking: panel !== "" || spotlight || overview || confirm !== null || switcher || screenshot || cheatSheet || auth !== null

    // A focused field can disappear, which would leave the keyboard with nowhere to go.
    signal refocus
    onPanelChanged: refocus()
    // Its field keeps the keyboard when hidden, so the next surface would hear nothing.
    onSpotlightChanged: if (!spotlight) refocus()
    onDetailChanged: { detailCursor = ""; refocus(); }

    property bool clipboard: false       // Spotlight is showing clipboard history
    property var spotlightResults: []    // "Group: Title" of each row, for tests
    property var noticeScroll: null      // Where the notification panel's cards are scrolled to, for tests
    property string spotlightQuery: ""   // what is typed, for tests

    // One path for these, so nothing can reach them without being asked.
    function session(name) {
        const lost = "Open apps will close, and anything unsaved will be lost.";
        const asks = {
            restart: { title: "Restart now?", body: lost, action: "Restart", command: ["systemctl", "reboot"] },
            shutdown: { title: "Shut down now?", body: lost, action: "Shut Down", command: ["systemctl", "poweroff"] },
            logout: { title: "Log out now?", body: lost, action: "Log Out", command: ["hyprctl", "dispatch", "hl.dsp.exit()"] }
        };
        close();
        if (name === "sleep") Quickshell.execDetached(["systemctl", "suspend"]);
        else if (name === "lock") Quickshell.execDetached(["hyprlock"]);
        else confirm = asks[name];
    }

    function showHud(kind, level, muted) {
        hud = { kind, level, muted };
        hudTimer.restart();
    }
    // A switch flipped by its own key, such as mic mute: an icon and a word, no level.
    function showToggle(kind, on) {
        hud = { kind, on, toggle: true };
        hudTimer.restart();
    }
    // A change worth a glance and nothing more, such as a desktop's new layout.
    function showLabel(icon, text) {
        hud = { kind: "label", icon, text, toggle: true };
        hudTimer.restart();
    }
    Timer { id: hudTimer; interval: 1400; onTriggered: root.hud = null }

    // Repeated presses arrive here too, because Hyprland's bind wins over the panel.
    function stepSwitcher(by) {
        const count = Dockable.recentWindows.length;
        if (count < 2)
            return;
        if (!switcher) {
            close();
            switcherIndex = by > 0 ? 1 : count - 1;
            switcher = true;
        } else {
            switcherIndex = (switcherIndex + by + count) % count;
        }
    }
    function commitSwitcher() {
        if (!switcher)
            return;
        const target = Dockable.recentWindows[switcherIndex];
        switcher = false;
        if (target)
            Dockable.revealAfterClose(target);
    }

    // From the keyboard the menu keeps the dock's cursor, so Escape goes back to it.
    function openDockMenu(app, x, keys) {
        const cursor = dockCursor;
        close();
        dockCursor = keys ? cursor : -1;
        dockMenu = { app, x, keys: !!keys };
        panel = "dock";
    }
    // SUPER+E: the keyboard walks the dock, starting on the app in front.
    function toggleDockKeys() {
        const apps = Dockable.apps;
        if (panel === "dock" || !apps.length) {
            close();
            return;
        }
        close();
        const at = apps.findIndex(a => a.windows.some(Dockable.isActive));
        dockCursor = Math.max(0, at);
        panel = "dock";
    }
    // SUPER+ALT+n, or n while the dock has the keyboard: what a click on it does.
    function dockApp(n) {
        const app = Dockable.apps[n - 1];
        if (!app)
            return;
        close();
        Dockable.clickAfterClose(app);
    }
    Connections {
        target: Dockable
        // The last app closed with the keyboard on the dock: nothing is left to hold it.
        function onAppsChanged() {
            if (root.panel === "dock" && !Dockable.apps.length)
                root.close();
        }
    }

    // The picker opens over whatever is showing, so the control centre, the
    // notifications, the overview or the cheat sheet can be captured too. Only
    // what would take the keyboard from the picker goes away.
    function toggleScreenshot() {
        if (screenshot) {
            cancelScreenshot();
            return;
        }
        confirm = null;
        dockMenu = null;
        switcher = false;
        spotlight = false;
        clipboard = false;
        screenshot = true;
    }
    // Back to what was showing before the picker, or to nothing.
    function cancelScreenshot() {
        screenshot = false;
        if (panel === "" && !overview && !cheatSheet)
            topRevealed = false;
    }
    function toggleCheatSheet() {
        const want = !cheatSheet;
        close();
        cheatSheet = want;
    }

    function close() {
        confirm = null;
        screenshot = false;
        cheatSheet = false;
        dockMenu = null;
        dockCursor = -1;
        switcher = false;
        panel = "";
        detail = "";
        spotlight = false;
        clipboard = false;
        overview = false;
        topRevealed = false;
    }
    function open(name) {
        spotlight = false;
        overview = false;
        detail = "";
        panel = panel === name ? "" : name;
        if (panel === "")
            topRevealed = false;
    }
    // One control's details, from anywhere.
    function showDetail(kind) {
        if (panel !== "controls")
            open("controls");
        detail = kind;
    }
    function toggleSpotlight() {
        const want = !spotlight;
        close();
        spotlight = want;
    }
    // Spotlight opened with something already typed, like "timers" from the bar.
    property string spotlightSeed: ""
    function openSpotlight(seed) {
        close();
        spotlightSeed = seed;
        spotlight = true;
    }
    function openClipboard() {
        close();
        clipboard = true;
        spotlight = true;
    }
    function toggleOverview() {
        const want = !overview;
        close();
        overview = want;
    }
    function back() {
        if (auth)
            auth.cancelAuthenticationRequest();
        else if (screenshot)
            cancelScreenshot();
        else if (dockMenu && dockMenu.keys)
            dockMenu = null;
        else if (detail === "mullvad")
            detail = "vpn";
        else if (detail !== "")
            detail = "";
        else
            close();
    }
}
