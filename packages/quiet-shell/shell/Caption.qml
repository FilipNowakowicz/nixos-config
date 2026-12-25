pragma Singleton
import QtQuick
import Quickshell
import Quickshell.Io

// What an agent says while it uses your screen, for the caption (CaptionWindow.qml).
// Agent Desktop's events (Agents.qml) say when a session on this screen starts and
// ends and which processes asked for it; scripts/caption.py follows that chat.
//
// It goes when the agent hands the screen back or its turn ends, which the usual
// notification says (AgentStatus.qml), so nothing is left to close. Until that turn
// ends it returns for a question.
Singleton {
    id: root

    // The session using the screen: { session, reason, expires, stop, carryOn }, or null.
    property var host: null
    // What caption.py last said of its chat, or null.
    property var chat: null
    property var pids: []
    property bool collapsed: false
    // A question that was closed, by its words.
    property string dismissed: ""
    property real now: Date.now() / 1000
    property real released: 0

    readonly property bool known: chat !== null && chat.state !== "gone"
    readonly property string key: known ? [chat.sid, chat.state, chat.question].join("|") : ""
    // "working", "waiting" (on you), or "" with nothing to show.
    readonly property string phase: {
        if (known && chat.state === "idle")
            return "";
        if (known && chat.state === "waiting")
            return key === dismissed ? "" : "waiting";
        return host ? "working" : "";
    }
    readonly property string title: known && chat.name ? chat.name : host && host.reason ? host.reason : "An agent"
    readonly property string words: {
        if (phase === "waiting")
            return chat.question || (chat.waiting ? "Waiting on " + AgentStatus.waitText(chat) : "It needs you to answer.");
        if (known && chat.said)
            return chat.said;
        return chat && !known ? "Its chat has closed, but it can still use the screen."
            : host && host.reason && host.reason !== title ? host.reason : "";
    }
    readonly property string options: phase === "waiting" && chat.options ? chat.options.join("  ·  ") : ""
    readonly property var actions: ({
        desktop_click: "Clicking", desktop_type: "Typing", desktop_key: "Pressing keys",
        desktop_screenshot: "Looking at the screen", desktop_actions: "Using the screen",
        desktop_windows: "Checking the windows", desktop_launch: "Opening an app",
        desktop_wait: "Waiting for the screen", desktop_browser: "Using the browser",
        desktop_destroy: "Handing back the screen"
    })
    readonly property string doing: {
        if (phase === "waiting")
            return "Needs you";
        const d = known ? chat.doing : null;
        if (!d)
            return "Using your screen";
        // The command itself says little; its description, when it has one, does.
        if (d.kind === "run")
            return d.text || "Running a command";
        return actions[d.tool.replace(/^mcp__.*__/, "")] || AgentStatus.doingText(chat) || "Thinking";
    }
    readonly property string left: {
        if (!host || !host.expires)
            return "";
        const minutes = Math.ceil((host.expires - now) / 60);
        return minutes > 0 ? minutes + " min left" : "";
    }

    // ---- from Agents.qml ------------------------------------------------------
    function begin(event) {
        const same = host && host.session === event.session;
        host = { session: event.session, reason: event.reason || "", expires: event.expires_at || 0, stop: event.stop_command || "", carryOn: event.continue_command || "" };
        now = Date.now() / 1000;
        if (same)
            return;
        collapsed = false;
        dismissed = "";
        // Afresh even for the same chat, whose last turn may still be remembered.
        forget();
        pids = event.client_pids || [];
        follow.running = pids.length > 0;
    }
    function end(session) {
        if (!host || host.session !== session)
            return;
        host = null;
        released = Date.now() / 1000;
        // Nothing more to hear from a chat that closed or finished.
        if (!known || chat.state === "idle")
            forget();
    }
    // The event stream went away; it starts again with what is live.
    function lost() { if (host) end(host.session); }
    function forget() {
        follow.running = false;
        chat = null;
        pids = [];
    }

    // ---- the buttons ------------------------------------------------------------
    // Using the mouse pauses the agent. A click on the caption itself was not for
    // the windows it works in, so tell it to carry on.
    function carryOn() { if (host) Agents.run(host.carryOn); }
    function resize() { collapsed = !collapsed; carryOn(); }
    function dismiss() { dismissed = key; carryOn(); }
    function open() { if (known) AgentStatus.jumpTo(chat.sid, chat.cwd); }
    function stop() { if (host) Agents.run(host.stop); }

    // Whether the caption shows this chat's questions, so no notification has to.
    function speaksFor(sid) { return known && chat.sid === sid; }

    onPhaseChanged: if (phase === "waiting") collapsed = false
    onChatChanged: {
        // The next turn, or an answered question: what follows is news again.
        if (chat && chat.state === "working")
            dismissed = "";
        if (chat && (chat.state === "gone" || chat.state === "idle") && !host)
            forget();
    }

    Process {
        id: follow
        command: {
            const custom = Quickshell.env("QUIET_CAPTION");
            return (custom ? ["sh", "-c", custom] : ["python3", Qt.resolvedUrl("scripts/caption.py").toString().replace("file://", "")].concat(root.pids.map(String)));
        }
        stdout: SplitParser {
            onRead: line => {
                try {
                    root.chat = JSON.parse(line);
                } catch (e) {
                    console.warn("quiet-shell: bad caption output", e);
                }
            }
        }
    }
    Timer {
        interval: 5000
        running: root.host !== null || follow.running
        repeat: true
        onTriggered: {
            root.now = Date.now() / 1000;
            // A session that died without saying so still runs out.
            if (root.host && root.host.expires && root.now > root.host.expires + 5)
                root.end(root.host.session);
            // Long after the screen was handed back, the chat's news is ordinary
            // again and goes to the notifications.
            if (!root.host && root.phase === "" && root.now - root.released > 600)
                root.forget();
        }
    }
}
