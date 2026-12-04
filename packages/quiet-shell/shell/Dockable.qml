pragma Singleton
import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Wayland

// What's running, by app. Identity is the desktop entry.
// Hyprland has no minimise, so a minimised window lives on a hidden special workspace.
Singleton {
    id: root
    readonly property string hiddenWorkspace: "special:minimized"
    // The scratch terminal (SUPER+grave) drops in on its own workspace; it has its
    // own key, so the dock and the switcher leave it out.
    readonly property string scratchWorkspace: "special:scratch"
    function isScratch(t) {
        return !!t.workspace && t.workspace.name === scratchWorkspace;
    }

    // Windows the shell opens itself have no desktop entry to take these from.
    readonly property var own: ({
        "quiet-notes": { name: "Notes", glyph: "notebook-pen" },
        "scratch": { name: "Scratch terminal", glyph: "terminal" }
    })

    function entry(id) {
        return DesktopEntries.heuristicLookup(id);
    }
    function nameOf(id) {
        if (own[id])
            return own[id].name;
        const e = entry(id);
        return e ? e.name : id.charAt(0).toUpperCase() + id.slice(1);
    }
    // Reads the entries so these update once they load, which happens after startup.
    function names(toplevels) {
        DesktopEntries.applications.values;
        const out = [];
        for (const t of toplevels) {
            const id = t.wayland ? t.wayland.appId : "";
            const name = id ? nameOf(id) : "";
            if (name && !out.includes(name))
                out.push(name);
        }
        return out;
    }
    function iconOf(id) {
        const e = entry(id);
        return e ? e.icon : id;
    }

    function glyphOf(id) {
        return own[id] ? own[id].glyph : "";
    }

    // Windows, last focused first. Hyprland doesn't expose this order.
    property var recent: []
    Connections {
        target: ToplevelManager
        function onActiveToplevelChanged() {
            const t = ToplevelManager.activeToplevel;
            if (t)
                root.recent = [t].concat(root.recent.filter(x => x !== t && ToplevelManager.toplevels.values.includes(x)));
        }
    }
    readonly property var recentWindows: {
        const rank = t => {
            const at = recent.indexOf(t.wayland);
            return at < 0 ? recent.length : at;
        };
        return Hyprland.toplevels.values.filter(t => !isScratch(t)).sort((a, b) => rank(a) - rank(b));
    }

    // Always ten, in the order of SUPER+1 to SUPER+0, so a dot's place means something.
    readonly property var desks: {
        const named = {};
        for (const ws of Hyprland.workspaces.values)
            named[ws.id] = ws;
        return [1, 2, 3, 4, 5, 6, 7, 8, 9, 10].map(id => {
            const ws = named[id];
            return { id, apps: ws ? names(ws.toplevels.values) : [] };
        });
    }

    function isHidden(t) {
        return !!t.workspace && t.workspace.name === hiddenWorkspace;
    }
    function isActive(t) {
        return !!t.wayland && t.wayland === ToplevelManager.activeToplevel;
    }
    function here(t) {
        return !!t.workspace && t.workspace === Hyprland.focusedWorkspace;
    }
    function move(t, workspace, follow) {
        Hyprland.dispatch("hl.dsp.window.move({workspace=" + workspace + ",window=\"address:0x" + t.address + "\",follow=" + follow + "})");
    }
    function minimize(t) {
        move(t, "\"" + hiddenWorkspace + "\"", false);
    }
    // Comes back to the desktop you are on, not the one it left.
    function restore(t) {
        move(t, Hyprland.focusedWorkspace.id, true);
    }
    function reveal(t) {
        if (isHidden(t)) restore(t);
        // Hyprland ignores a toplevel activate request from a shell without the keyboard.
        else Hyprland.dispatch("hl.dsp.focus({window=\"address:0x" + t.address + "\"})");
    }
    // While a surface holds the keyboard, closing it hands focus back to the old window
    // and undoes the switch. So surfaces close first, and the switch follows.
    property var pendingReveal: null
    property var pendingClick: null
    function revealAfterClose(t) {
        pendingClick = null;
        pendingReveal = t;
        revealTimer.restart();
    }
    // A click on a dock app made from the keyboard, so after its surface closes.
    function clickAfterClose(app) {
        pendingReveal = null;
        pendingClick = app;
        revealTimer.restart();
    }
    Timer {
        id: revealTimer
        interval: 60
        onTriggered: {
            if (root.pendingReveal)
                root.reveal(root.pendingReveal);
            else if (root.pendingClick)
                root.click(root.pendingClick, true);
            root.pendingReveal = null;
            root.pendingClick = null;
        }
    }
    function revealWayland(toplevel) {
        const t = Hyprland.toplevels.values.find(x => x.wayland === toplevel);
        if (t) revealAfterClose(t);
        else toplevel.activate();
    }
    // The window to bring back when an application is asked for and all of its
    // windows are minimised: the last focused one. Otherwise null.
    function minimisedWindow(application) {
        const own = recentWindows.filter(t => {
            const e = t.wayland ? entry(t.wayland.appId) : null;
            return !!e && e.id === application.id;
        });
        return own.length && own.every(isHidden) ? own[0] : null;
    }
    function launch(app) {
        const e = entry(app.id);
        if (e) e.execute();
    }
    function closeAll(app) {
        for (const t of app.windows)
            Hyprland.dispatch("hl.dsp.window.close({window=\"address:0x" + t.address + "\"})");
    }
    // `focus` asks Hyprland to focus the window rather than the window to activate,
    // which Hyprland ignores from a shell that has just given the keyboard away.
    function click(app, focus) {
        const hidden = app.windows.find(isHidden);
        if (hidden) {
            restore(hidden);
            return;
        }
        const at = app.windows.findIndex(isActive);
        if (at >= 0 && app.windows.length === 1)
            minimize(app.windows[0]);
        else if (focus)
            reveal(app.windows[(at + 1) % app.windows.length]);
        else
            app.windows[(at + 1) % app.windows.length].wayland.activate();
    }

    readonly property var apps: {
        DesktopEntries.applications.values;
        const out = [];
        for (const t of Hyprland.toplevels.values) {
            const id = t.wayland ? t.wayland.appId : "";
            if (!id || isScratch(t)) continue;
            let app = out.find(a => a.id === id.toLowerCase());
            if (!app) {
                const e = entry(id);
                app = { id: id.toLowerCase(), name: nameOf(id), icon: e ? e.icon : id, glyph: glyphOf(id), windows: [] };
                out.push(app);
            }
            app.windows.push(t);
        }
        return out;
    }
}
