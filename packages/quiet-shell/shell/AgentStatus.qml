pragma Singleton
import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io

// Every running agent session and the tools' usage limits, from scripts/agents.py,
// for the overview's card, the bar's agents panel and its face, and the
// notification when one finishes or needs you. While a view is open it asks for
// everything every few seconds; otherwise it asks for the brief version (states,
// titles, and what a busy one is doing; no transcripts or terminals) now and then.
//
// The notifications come from Claude Code's hooks (home/files/agents/
// claude-notify-hook.sh, through `quiet-shell-ipc agentEvent`), the moment it
// happens, instead of from polling.
Singleton {
    id: root

    property var info: null
    property real now: Date.now() / 1000
    // Views on screen that want the full detail.
    property int viewers: 0
    function watch(on) { viewers = Math.max(0, viewers + (on ? 1 : -1)); if (on) refresh(); }

    // ---- what the views read ----------------------------------------------
    readonly property var all: info ? info.sessions : []
    // A background job that finished shows for a few minutes (agents.py), then goes.
    readonly property var sessions: all
    readonly property var waitingSessions: all.filter(s => s.state === "waiting")
    readonly property int working: all.filter(s => s.state === "working").length
    readonly property int live: all.filter(s => s.state !== "done").length
    // The one the bar speaks for: one waiting on you, else one working, else any.
    readonly property var top: all.find(s => s.state === "waiting") ?? all.find(s => s.state === "working") ?? all.find(s => s.state !== "done") ?? null
    readonly property var tools: info ? [["Claude", "claude"], ["Codex", "codex"]].filter(t => hasLimits(info[t[1]])) : []
    function hasLimits(tool) { return !!tool && tool.paid !== false && (tool.five_hour !== null || tool.week !== null); }

    // ---- notifications ------------------------------------------------------
    // Session -> the notice up for it now, at most one each.
    property var notices: ({})
    // The session a hook names: by its transcript id, else the one in that folder.
    function bySid(sid, cwd) {
        return all.find(s => s.sid === sid || s.id === sid) ?? (cwd ? all.find(s => s.cwd === cwd && s.tool === "claude") : null) ?? null;
    }
    function settle(sid) {
        const n = notices[sid];
        if (!n)
            return;
        Notify.remove(n.entry);
        const next = Object.assign({}, notices);
        delete next[sid];
        notices = next;
    }
    // `event` is "finished", "waiting", or "seen": the hook found you looking at
    // that terminal, so there is nothing to say and what was said can go.
    function hook(event, sid, cwd, text) {
        const s = bySid(sid, cwd);
        settle(sid);
        // Background jobs finish turns all the time on their own; only say when one needs you.
        if (event !== "finished" && event !== "waiting" || event === "finished" && s && s.background)
            return;
        const name = s ? title(s) : (cwd.split("/").filter(x => x).pop() || "An agent");
        const go = { text: "Go to terminal", invoke: () => root.jumpTo(sid, cwd) };
        const entry = event === "waiting"
            ? Notify.post(name + " needs you", text || "", true, "", [go], "Agents")
            : Notify.post(name + " finished", text || "", false, "", [go], "Agents");
        // A question stays up until it is answered; a finished turn goes like any banner.
        if (event === "waiting")
            Notify.stick(entry);
        const next = Object.assign({}, notices);
        next[sid] = { entry, event, cwd, at: Date.now() };
        notices = next;
        refresh();
    }
    // Once the question is answered (the session is working again, or gone),
    // its notice has done its job. The registry can lag the hook by a moment.
    onAllChanged: {
        for (const sid of Object.keys(notices)) {
            const n = notices[sid];
            if (n.event !== "waiting" || Date.now() - n.at < 8000)
                continue;
            const s = bySid(sid, n.cwd);
            if (!s || s.state !== "waiting")
                settle(sid);
        }
    }
    // The brief answers know no terminals, so a click asks for the full one first.
    property var jumpWanted: null
    function jumpTo(sid, cwd) {
        const s = bySid(sid, cwd);
        if (s && s.terminal)
            return jump(s);
        jumpWanted = { sid, cwd };
        refresh();
    }
    // Runs on every full answer, also one that repeats the last: waiting for the
    // info to change would leave the click pending (and the polling full) forever
    // when the session has no terminal to find.
    function settleJump() {
        if (!jumpWanted || !probeFull)
            return;
        const s = bySid(jumpWanted.sid, jumpWanted.cwd);
        jumpWanted = null;
        if (s)
            jump(s);
    }

    // ---- polling -----------------------------------------------------------
    readonly property bool full: viewers > 0 || jumpWanted !== null
    readonly property var command: {
        const custom = Quickshell.env("QUIET_AGENTS");
        if (custom)
            return ["sh", "-c", custom + (full ? "" : " --brief")];
        const script = Qt.resolvedUrl("scripts/agents.py").toString().replace("file://", "");
        return full ? ["python3", script] : ["python3", script, "--brief"];
    }
    property string lastText: ""
    property real polled: 0
    // Asked while an answer is on its way: ask again once it lands, since what
    // is wanted (the full answer, say) may have changed meanwhile.
    property bool again: false
    property bool probeFull: false
    function refresh() {
        polled = Date.now();
        now = polled / 1000;
        if (probe.running) {
            again = true;
            return;
        }
        probeFull = full;
        probe.running = true;
    }
    Process {
        id: probe
        command: root.command
        onRunningChanged: if (!running && root.again) { root.again = false; Qt.callLater(root.refresh); }
        stdout: StdioCollector {
            onStreamFinished: {
                root.take(text);
                root.settleJump();
            }
        }
    }
    // Takes in one answer from scripts/agents.py.
    function take(text) {
        // The same answer again changes nothing, so nothing is redrawn.
        if (text === root.lastText)
            return;
        root.lastText = text;
        try {
            const next = JSON.parse(text);
            // A brief answer knows nothing of activity; keep what the last
            // full one said for each session rather than blanking it.
            if (!root.probeFull && root.info) {
                const old = {};
                for (const s of root.info.sessions) old[s.id] = s;
                next.sessions = next.sessions.map(s => old[s.id] ? Object.assign({}, old[s.id], s, {
                    subagents: old[s.id].subagents, terminal: old[s.id].terminal }) : s);
            }
            root.info = next;
        } catch (e) {
            console.warn("quiet-shell: bad agents output", e);
        }
    }
    // One steady tick that asks when an answer is due: every 4 seconds while a
    // view is open, every 10 otherwise. A Timer whose interval and running both
    // followed the views stopped firing once they had changed a few times.
    Timer {
        interval: 2000
        running: true
        repeat: true
        onTriggered: if (Date.now() - root.polled >= (root.full ? 3900 : 9900)) root.refresh()
    }
    Component.onCompleted: refresh()
    // The bar's face blinks and fidgets while it works; its clock runs only while
    // the bar shows it, so the shell sleeps otherwise.
    property int frame: 0
    readonly property bool animating: !Theme.reducedMotion && Ui.topShown && live > 0
    Timer {
        interval: 700
        running: root.animating
        repeat: true
        onTriggered: { root.frame++; root.now = Date.now() / 1000; }
    }

    // ---- actions -------------------------------------------------------------
    // The kitty window first (the right tab inside kitty), then the desktop window
    // that kitty process owns, once the shell is out of the way.
    function jump(session) {
        const t = session ? session.terminal : null;
        if (!t)
            return;
        Quickshell.execDetached(["kitty", "@", "--to", "unix:" + t.socket, "focus-window", "--match", "id:" + t.window]);
        // One kitty can own several desktop windows: the one showing this session's title.
        const owned = Hyprland.toplevels.values.filter(x => x.lastIpcObject && x.lastIpcObject.pid === t.kitty);
        const owner = owned.find(x => x.title === t.title) ?? owned[0];
        Ui.close();
        if (owner)
            Dockable.revealAfterClose(owner);
    }
    // The switch is a file named for the session's process, which scripts/resume.py
    // looks for and removes once that process is gone.
    function setResume(session, on) {
        if (!session.key)
            return;
        Quickshell.execDetached(["sh", "-c",
            'dir="${XDG_STATE_HOME:-$HOME/.local/state}/agent-usage/resume"; '
            + 'if [ "$2" = on ]; then mkdir -p "$dir" && : >"$dir/$1"; else rm -f "$dir/$1"; fi',
            "sh", session.key, on ? "on" : "off"]);
        soon.restart();
    }
    Timer { id: soon; interval: 1500; onTriggered: root.refresh() }

    // ---- words ---------------------------------------------------------------
    // Claude Code's registry says why a session waits in its own words.
    readonly property var waitReasons: ({
        "dialog open": "a prompt is open", "input needed": "a question for you",
        "sandbox request": "sandbox access", "worker request": "a helper's request",
        "goal proposal": "a proposed goal"
    })
    function waitText(s) { return s.waiting ? (waitReasons[s.waiting] || s.waiting) : ""; }
    function until(at) {
        if (!at)
            return "";
        return span(at - now);
    }
    function ago(at) { return at ? span(now - at) : ""; }
    function span(seconds) {
        const minutes = Math.max(0, Math.round(seconds / 60));
        if (minutes < 1)
            return "now";
        if (minutes < 60)
            return minutes + "m";
        if (minutes < 24 * 60)
            return Math.floor(minutes / 60) + "h " + (minutes % 60) + "m";
        return Math.floor(minutes / 1440) + "d " + Math.floor(minutes % 1440 / 60) + "h";
    }
    function clock(at) { return at ? Qt.formatTime(new Date(at * 1000), "HH:mm") : ""; }
    function tokens(n) {
        if (n === null || n === undefined)
            return "";
        if (n >= 1e6)
            return (n / 1e6).toFixed(n >= 1e7 ? 0 : 1).replace(/\.0$/, "") + "M";
        if (n >= 1000)
            return Math.round(n / 1000) + "k";
        return String(n);
    }
    function money(usd) {
        if (usd === null || usd === undefined)
            return "";
        return "$" + (usd >= 100 ? Math.round(usd) : usd.toFixed(2));
    }
    function title(s) {
        return s.name || s.project || "~";
    }
    function contextText(s) {
        if (s.context === null || s.context === undefined)
            return "";
        const parts = Math.round(s.context) + "%";
        return s.tokens && s.context_size ? parts + " · " + tokens(s.tokens) + "/" + tokens(s.context_size) : "ctx " + parts;
    }
    // A few words for how a session stands, for the end of its row.
    function stateText(s) {
        if (s.limited !== null && s.limited !== undefined)
            return (s.resume ? "resumes " : "limit · back ") + (s.limited ? "in " + until(s.limited) : "now");
        switch (s.state) {
        case "waiting": return "needs you";
        case "working": return "working" + (s.asked ? " " + ago(s.asked) : "");
        case "done": return s.job && s.job.state && s.job.state !== "done" ? s.job.state : "finished";
        default: return "idle " + ago(s.since || s.at);
        }
    }
    // What it is doing, as one line: "Edit Top.qml", "nix build .#main-ci".
    readonly property var verbs: ({
        read: "Reading", edit: "Editing", run: "Running", web: "Browsing", delegate: "Delegating",
        plan: "Planning", ask: "Asking", skill: "Using skill", tool: "Using", think: "Thinking", write: "Wrote"
    })
    function doingText(s) {
        if (s.state === "waiting")
            return s.waiting ? "Waiting on " + waitText(s) : "Waiting for you";
        if (s.background && s.job && s.job.detail && s.state !== "working")
            return s.job.detail;
        if (s.behind)
            return "Done · a background task still runs";
        const d = s.doing;
        if (!d)
            return "";
        if (d.kind === "write")
            return s.state === "working" ? "Writing" : d.text;
        if (d.kind === "think")
            return s.state === "working" ? "Thinking" : "";
        const what = d.text || d.tool;
        if (d.kind === "tool" || d.kind === "skill")
            return d.tool.replace(/^mcp__[^_]+(_[^_]+)*__/, "") + (d.text ? " · " + d.text : "");
        return verbs[d.kind] + " " + what;
    }
    readonly property var kindIcons: ({
        read: "search", edit: "notebook-pen", run: "terminal", web: "globe", delegate: "rocket",
        plan: "layout-grid", ask: "bell-ring", skill: "zap", tool: "hammer", think: "clock", write: "check"
    })
    function kindIcon(s) {
        if (s.state === "waiting")
            return "bell-ring";
        return s.doing ? (kindIcons[s.doing.kind] || "hammer") : "terminal";
    }

    // ---- faces ---------------------------------------------------------------
    // Each session gets a creature of its own (from its id, so it keeps it), whose
    // face says what it is up to. Plain text, so it sits in a line of words.
    readonly property var creatures: [["ʕ", "ʔ"], ["(=", "=)"], ["(", ")"], ["{", "}"], ["[", "]"], ["<", ">"]]
    readonly property var faces: ({
        think: ["•_•", "•_•", "-_•", "•_•"],
        read: ["◔_◔", "◑_◑", "◕_◕", "◑_◑"],
        edit: ["ᵔᴗᵔ", "ᵔᴗᵔ", "-ᴗᵔ", "ᵔᴗᵔ"],
        run: ["ò_ó", "ó_ò", "ò_ó", "ó_ò"],
        web: ["⊙_⊙", "⊙.⊙", "⊙_⊙", "⊙ˍ⊙"],
        delegate: ["•ᴗ•", "•ᴗ•", "•ᴗ-", "•ᴗ•"],
        plan: ["¬_¬", "¬‿¬", "¬_¬", "¬‿¬"],
        ask: ["°o°", "°O°", "°o°", "°O°"],
        skill: ["✧ᴗ✧", "•ᴗ•", "✧ᴗ✧", "•ᴗ•"],
        tool: ["•_•", "•-•", "•_•", "•-•"],
        write: ["•‿•", "•‿•", "-‿-", "•‿•"],
        waiting: ["°□°", "°□°", "°o°", "°□°"],
        idle: ["•‿•", "•‿•", "•‿•", "-‿-", "•‿•", "•‿•"],
        sleep: ["-_-", "-_-", "-ω-", "-_-"],
        done: ["^ᴗ^", "^ᴗ^", "^‿^", "^ᴗ^"],
        limited: ["×_×", "×_×", "x_x", "×_×"],
        full: ["@_@", "@_@", "@.@", "@_@"]
    })
    function hash(text) {
        let h = 0;
        for (let i = 0; i < text.length; i++)
            h = (h * 31 + text.charCodeAt(i)) | 0;
        return Math.abs(h);
    }
    function mood(s) {
        if (s.limited !== null && s.limited !== undefined)
            return "limited";
        if (s.state === "waiting")
            return "waiting";
        if (s.state === "done")
            return "done";
        if (s.state === "working") {
            if (s.context !== null && s.context !== undefined && s.context >= 85)
                return "full";
            return s.doing ? s.doing.kind : "think";
        }
        return now - (s.since || s.at) > 1800 ? "sleep" : "idle";
    }
    function face(s) {
        const c = creatures[hash(s.id || "") % creatures.length];
        const frames = faces[mood(s)] || faces.idle;
        // Each creature on its own beat, so a row of them doesn't move in step.
        const f = Theme.reducedMotion ? 0 : (frame + hash(s.id || "")) % frames.length;
        return c[0] + frames[f] + c[1];
    }
}
