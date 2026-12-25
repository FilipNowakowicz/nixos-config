pragma Singleton
import QtQuick
import Quickshell
import Quickshell.Io

// What an agent says while it uses your screen, for the caption (CaptionWindow.qml).
// Agent Desktop's events (Agents.qml) say when a session on this screen starts and
// ends and which processes asked for it; scripts/caption.py follows that chat.
//
// The caption stays with the chat a little longer than the screen does: it hides
// when the agent hands the screen back, and returns when that turn ends or asks
// something, since this is what you were waiting to hear.
Singleton {
    id: root

    // The session using the screen: { session, reason, expires, stop }, or null.
    property var host: null
    // What caption.py last said of its chat, or null.
    property var chat: null
    property var pids: []
    property bool collapsed: false
    // A finished turn or a question that was closed, by its words.
    property string dismissed: ""
    property real now: Date.now() / 1000
    property real released: 0

    readonly property bool known: chat !== null && chat.state !== "gone"
    readonly property string key: known ? [chat.sid, chat.state, chat.question, chat.said].join("|") : ""
    // "working", "waiting" (on you), "finished", or "" with nothing to show.
    readonly property string phase: {
        if (known && chat.state !== "working")
            return key === dismissed ? "" : chat.state === "waiting" ? "waiting" : "finished";
        return host ? "working" : "";
    }
    readonly property string title: known && chat.name ? chat.name : host && host.reason ? host.reason : "An agent"
    readonly property string words: {
        if (phase === "waiting")
            return chat.question || (chat.waiting ? "Waiting on " + AgentStatus.waitText(chat) : "It needs you to answer.");
        if (known && chat.said)
            return chat.said;
        if (phase === "finished")
            return "It has finished.";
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
        if (phase === "finished")
            return "Finished";
        const d = known ? chat.doing : null;
        if (!d)
            return "Using your screen";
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
        host = { session: event.session, reason: event.reason || "", expires: event.expires_at || 0, stop: event.stop_command || "" };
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
        // Nothing more to hear from a chat that closed, or whose end you have seen.
        if (!known || chat.state === "idle" && phase === "")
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
    function dismiss() {
        dismissed = key;
        if (!host && known && chat.state === "idle")
            forget();
    }
    function open() {
        if (!known)
            return;
        AgentStatus.jumpTo(chat.sid, chat.cwd);
        if (phase === "finished")
            dismiss();
    }
    function stop() { if (host) Agents.run(host.stop); }

    // Whether the caption already says this chat's news, so no notification has to.
    function speaksFor(sid) { return known && chat.sid === sid; }
    // The hook found you looking at the chat: its last words need no caption.
    function seen(sid) { if (speaksFor(sid) && phase === "finished") dismiss(); }

    onPhaseChanged: if (phase === "waiting" || phase === "finished") collapsed = false
    onChatChanged: {
        // The next turn, or an answered question: what follows is news again.
        if (chat && chat.state === "working")
            dismissed = "";
        if (chat && chat.state === "gone" && !host)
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
