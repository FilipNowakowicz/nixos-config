"""Label the controls on the screen with wl-kbptr, one label for each.

Apps describe their controls to screen readers over AT-SPI: what each one is, where
it is, and whether it can be used now. This reads that list for the focused window
and hands the clickable ones to wl-kbptr. On an empty desktop it reads the shell's
bar and panels instead. With --all it reads every window in view and the shell.

In an app that describes nothing, wl-kbptr looks for things to click in an image of
the window instead. That also labels plain text, so it is only the fallback, and never
used on a wallpaper. In a terminal it finds next to nothing, since lines of text run
together, so kitty labels its own links.

Usage: click-hints [left|right|middle] [--all] [--print]
"""

import fcntl
import json
import os
import re
import subprocess
import sys
import tempfile
import time

from jeepney import DBusAddress, HeaderFields, MessageType, new_method_call
from jeepney.io.blocking import open_dbus_connection

ACCESSIBLE = "org.a11y.atspi.Accessible"
COMPONENT = "org.a11y.atspi.Component"
PROPERTIES = "org.freedesktop.DBus.Properties"
ROOT = ("org.a11y.atspi.Registry", "/org/a11y/atspi/accessible/root")

# Bits of AT-SPI's state set (AtspiStateType).
ACTIVE, EDITABLE, ENABLED, FOCUSABLE = 1, 7, 8, 11
SELECTABLE, SENSITIVE, SHOWING = 22, 24, 25

# Roles that are there to be clicked. Toolkits spell some of them differently. Not
# sliders: a click would throw the volume or the song to wherever the label is.
CONTROLS = {
    "button",
    "check box",
    "check menu item",
    "combo box",
    "entry",
    "link",
    "menu",
    "menu item",
    "page tab",
    "password text",
    "push button",
    "push button menu",
    "radio button",
    "radio menu item",
    "spin button",
    "switch",
    "toggle button",
}
# Roles that are often plain layout: they count when the user can pick or focus them.
ITEMS = {
    "directory pane",
    "grid cell",
    "icon",
    "list item",
    "table cell",
    "table row",
    "tree item",
}
WINDOWS = {"frame", "window", "dialog", "alert", "file chooser"}

# Past this the labels found so far are shown.
DEADLINE = 2
MOST_NODES = 20000
SMALLEST = 5
# What kitty's own link hints look for, near enough.
LINK = re.compile(
    r"(?:ftps?|gemini|file|git|gopher|https?|ircs?|sftp|ssh|kitty|mailto|news)://\S{3}"
)
SHELL = "quiet-shell"
# A little over cursor:inactive_timeout in home/files/hypr/hyprland.lua, in seconds.
CURSOR_TIMEOUT = 3.2

# The label's size. The click lands in its middle.
TAG = (26, 20)


def overlap(a, b):
    """The part two (x, y, w, h) rectangles share, or None."""
    x, y = max(a[0], b[0]), max(a[1], b[1])
    w = min(a[0] + a[2], b[0] + b[2]) - x
    h = min(a[1] + a[3], b[1] + b[3]) - y
    return (x, y, w, h) if w > 0 and h > 0 else None


def same_place(a, b):
    """Whether two rectangles are one control to the eye, such as a link and the
    button that fills it."""
    shared = overlap(a, b)
    if not shared:
        return False
    both = a[2] * a[3] + b[2] * b[3] - shared[2] * shared[3]
    return shared[2] * shared[3] > 0.6 * both


def tag(area):
    """Where the label goes: at the start of a line of text or a button, so the rest
    stays readable, and in the middle of anything bigger."""
    x, y, w, h = area
    wide, high = min(w, TAG[0]), min(h, TAG[1])
    left = (w - wide) // 2 if h > 3 * TAG[1] or w < 2 * TAG[0] else 0
    return x + left, y + (h - high) // 2, wide, high


def clickable(node):
    state = node["state"]
    if not state >> SHOWING & 1 or not (state >> ENABLED & 1 or state >> SENSITIVE & 1):
        return False
    if node["role"] in CONTROLS:
        return True
    if node["role"] in ITEMS:
        return bool(state >> FOCUSABLE & 1 or state >> SELECTABLE & 1)
    return node["role"] in {"text", "terminal"} and bool(state >> EDITABLE & 1)


def targets(nodes, window):
    """The rectangles to label, from nodes listed parents first.

    Each node has role, state, rect (relative to the window) and parent (an index, or
    None for the window itself), and window is the part of it on the screen.
    """
    found, panes, rows = [], [], set()
    clips, web, cell = [], [], []
    for node in nodes:
        up = node["parent"]
        clip = window if up is None else clips[up]
        in_web = up is not None and web[up]
        in_cell = up is not None and cell[up]
        seen = overlap(node["rect"], clip) if clip else None
        # What a scrolled list has out of view still counts as showing in GTK, so
        # its parents cut it off. Web pages say so themselves, and place things
        # outside their parents.
        has_size = node["rect"][2] > 0 and node["rect"][3] > 0
        clips.append(seen if has_size and not in_web else clip)
        web.append(in_web or node["role"].startswith("document"))
        cell.append(in_cell or node["role"] in {"table cell", "table row"})
        if not seen or not clickable(node):
            continue
        if seen[2] < SMALLEST or seen[3] < SMALLEST:
            continue
        if node["role"] == "table cell":
            # One label for a row. GTK describes its columns as cells side by side,
            # or inside a cell for the row.
            row = (up, node["rect"][1])
            if in_cell or row in rows:
                continue
            rows.add(row)
        if node["role"] == "directory pane":
            panes.append(seen)
        elif not any(same_place(seen, other) for other in found):
            found.append(seen)
    # Thunar's icon view describes no files, so its pane gets a label to focus it.
    return found + [p for p in panes if not any(overlap(p, other) for other in found)]


class Apps:
    def __init__(self):
        self.end = time.monotonic() + DEADLINE
        session = open_dbus_connection("SESSION")
        launcher = DBusAddress("/org/a11y/bus", "org.a11y.Bus", "org.a11y.Bus")
        reply = session.send_and_get_reply(
            new_method_call(launcher, "GetAddress"), timeout=DEADLINE
        )
        if reply.header.message_type == MessageType.error:
            raise LookupError("no accessibility bus")
        self.bus = open_dbus_connection(reply.body[0])

    def ask(self, calls):
        """Send many calls at once and return their replies, None for a failed one."""
        answers = []
        for start in range(0, len(calls), 250):
            waiting = {}
            for node, interface, method, signature, body in calls[start : start + 250]:
                serial = next(self.bus.outgoing_serial)
                address = DBusAddress(node[1], node[0], interface)
                message = new_method_call(address, method, signature, body)
                self.bus.send(message, serial=serial)
                waiting[serial] = len(answers)
                answers.append(None)
            while waiting:
                left = self.end - time.monotonic()
                if left <= 0:
                    raise TimeoutError
                reply = self.bus.receive(timeout=left)
                place = waiting.pop(reply.header.fields.get(HeaderFields.reply_serial), None)
                if place is not None and reply.header.message_type != MessageType.error:
                    answers[place] = reply.body
        return answers

    def children(self, nodes):
        replies = self.ask([(n, ACCESSIBLE, "GetChildren", None, ()) for n in nodes])
        return [
            [c for c in (r[0] if r else []) if not c[1].endswith("/null")]
            for r in replies
        ]

    def running(self):
        """Whether the registry answers: without it every app seems to have no controls."""
        return self.ask([(ROOT, ACCESSIBLE, "GetChildren", None, ())])[0] is not None

    def window(self, pid, title, size):
        """The accessible window that is this one, among those of its process."""
        apps = self.children([ROOT])[0]
        bus = ("org.freedesktop.DBus", "/org/freedesktop/DBus")
        ask = "GetConnectionUnixProcessID"
        pids = self.ask([(bus, bus[0], ask, "s", (app[0],)) for app in apps])
        mine = [app for app, reply in zip(apps, pids) if reply and reply[0] == pid]
        windows = [w for group in self.children(mine) for w in group]
        names = self.ask([(w, PROPERTIES, "Get", "ss", (ACCESSIBLE, "Name")) for w in windows])
        best = None
        for node, window, name in zip(self.describe(windows), windows, names):
            if node["role"] not in WINDOWS or not node["state"] >> SHOWING & 1:
                continue
            score = (
                abs(node["rect"][2] - size[0]) + abs(node["rect"][3] - size[1]) < 8,
                bool(name) and name[0][1] == title,
                node["state"] >> ACTIVE & 1,
            )
            if best is None or score > best[0]:
                best = (score, window)
        # One that differs in size and name is another window, such as a tooltip.
        return best[1] if best and (best[0][0] or best[0][1]) else None

    def describe(self, nodes, web=None):
        """Each node's role, state and rectangle. Inside a web page (web is true for
        the node) only controls get a rectangle: nothing else there needs one, and a
        long page has many more nodes."""
        calls = []
        for n in nodes:
            calls += [
                (n, ACCESSIBLE, "GetRoleName", None, ()),
                (n, ACCESSIBLE, "GetState", None, ()),
            ]
        replies = self.ask(calls)
        found = []
        for role, state in zip(replies[::2], replies[1::2]):
            low, high = state[0] if state else (0, 0)
            found.append(
                {
                    "role": role[0] if role else "",
                    "state": low | high << 32,
                    "rect": (0, 0, 0, 0),
                }
            )
        placed = [i for i, d in enumerate(found) if not web or not web[i] or clickable(d)]
        # 1: relative to the window. Wayland apps do not know where it is.
        calls = [(nodes[i], COMPONENT, "GetExtents", "u", (1,)) for i in placed]
        for i, rect in zip(placed, self.ask(calls)):
            if rect:
                found[i]["rect"] = rect[0]
        return found

    def tree(self, window):
        """The nodes in view, parents first; those reached before the deadline."""
        nodes, web = [], []
        level = [(window, None)]
        try:
            while level and len(nodes) < MOST_NODES:
                first = len(nodes)
                inside = [parent is not None and web[parent] for _, parent in level]
                described = self.describe([n for n, _ in level], inside)
                for node, (_, parent), within in zip(described, level, inside):
                    nodes.append({**node, "parent": parent})
                    web.append(within or node["role"].startswith("document"))
                shown = [
                    (first + i, level[i][0])
                    for i, node in enumerate(nodes[first:])
                    if node["state"] >> SHOWING & 1
                ]
                below = self.children([ref for _, ref in shown])
                level = [(c, at) for (at, _), group in zip(shown, below) for c in group]
        except TimeoutError:
            pass
        return nodes


def hyprland(what):
    reply = subprocess.run(
        ["hyprctl", "-j", what], capture_output=True, text=True, check=True
    )
    return json.loads(reply.stdout)


def screen_of(monitor):
    wide, high = monitor["width"], monitor["height"]
    if monitor["transform"] % 2:
        wide, high = high, wide
    scale = monitor["scale"]
    return monitor["x"], monitor["y"], int(wide / scale), int(high / scale)


def surfaces(monitor, clients, layers):
    """The shell and the windows in view on this screen, topmost first."""
    shell = [
        {
            "at": (layer["x"], layer["y"]),
            "size": (layer["w"], layer["h"]),
            "pid": layer["pid"],
            "title": "",
            "class": SHELL,
        }
        for level in layers.get(monitor["name"], {}).get("levels", {}).values()
        for layer in level
        if layer["namespace"] == SHELL
    ]
    # By name: a special workspace has no id. The name is empty when none is shown.
    special = monitor["specialWorkspace"]["name"]
    spaces = {monitor["activeWorkspace"]["name"], special}
    seen = [
        c
        for c in clients
        if c["mapped"] and not c["hidden"] and c["workspace"]["name"] in spaces
    ]
    # A special workspace is over the others, and floating windows over tiled ones.
    seen.sort(
        key=lambda c: (
            c["workspace"]["name"] != special,
            not c["fullscreen"],
            not c["floating"],
            c["focusHistoryID"],
        )
    )
    return shell + seen


def uncovered(area, above):
    """Whether the middle of the label, where the click lands, is under no window."""
    x, y, w, h = tag(area)
    x, y = x + w // 2, y + h // 2
    return not any(a <= x < a + c and b <= y < b + d for a, b, c, d in above)


def described(apps, surface, screen):
    """The areas to label in a window or the shell, on the desktop's coordinates."""
    (x, y), size = surface["at"], surface["size"]
    # A floating window can hang off the edge; this is its part on the screen.
    seen = overlap((x, y, *size), screen)
    found = seen and apps.window(surface["pid"], surface["title"], size)
    if not found:
        return []
    part = (seen[0] - x, seen[1] - y, seen[2], seen[3])
    return [(x + a, y + b, w, h) for a, b, w, h in targets(apps.tree(found), part)]


def kitty_links(pid):
    """Label the links in the focused kitty; it shows an error page if it has none."""
    kitty = ["kitten", "@", "--to", f"unix:{os.environ['XDG_RUNTIME_DIR']}/kitty-{pid}"]
    try:
        reply = subprocess.run(
            [*kitty, "get-text"], capture_output=True, text=True, check=True, timeout=3
        )
        if not LINK.search(reply.stdout):
            return tell("Nothing here to click")
    except (OSError, subprocess.SubprocessError) as error:
        print(f"click-hints: {error!r}", file=sys.stderr)
    keys = 'hl.dsp.send_shortcut({ mods = "CTRL SHIFT", key = "e" })'
    subprocess.run(["hyprctl", "dispatch", keys], capture_output=True)


def tell(*text, urgency="low", passing=True):
    """Say it in a notification: a banner that is not kept, unless it is a failure.
    The shell shows one banner at a time, so pressing the keys again does not stack
    them. (A replaced id would not bring back a banner that has gone.)"""
    command = ["notify-send", "--app-name=Click hints", f"--urgency={urgency}"]
    command += ["--hint=string:x-quiet-shell-glyph:mouse"]
    command += ["--transient"] if passing else []
    try:
        subprocess.run([*command, "--", *text], check=True, timeout=3)
    except (OSError, subprocess.SubprocessError) as error:
        print(f"click-hints: {error!r}", file=sys.stderr)


def show_cursor(shown):
    config = f"hl.config({{ cursor = {{ invisible = {str(not shown).lower()} }} }})"
    subprocess.run(["hyprctl", "eval", config], capture_output=True)


def click(command, lock):
    """Run wl-kbptr without the cursor appearing on what it clicks.

    It clicks by moving the real cursor there, which Hyprland then shows until
    cursor:inactive_timeout. So keep it hidden for that long, or until the mouse moves.
    Returns whether to show it again: not if the next hints are up, which will."""
    show_cursor(False)
    if subprocess.run(command).returncode:
        return True  # nothing was chosen
    at, end = hyprland("cursorpos"), time.monotonic() + CURSOR_TIMEOUT
    fcntl.flock(lock, fcntl.LOCK_UN)  # the next hints need not wait
    while time.monotonic() < end and hyprland("cursorpos") == at:
        time.sleep(0.03)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return False
    return True


def main():
    button = next((a for a in sys.argv[1:] if not a.startswith("-")), "left")
    everything = "--all" in sys.argv
    if "--print" in sys.argv:
        hint(button, everything, None)
        return
    # Held while the hints are up, so pressing the keys again cannot start a second.
    with open(f"{os.environ['XDG_RUNTIME_DIR']}/click-hints", "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        show = True
        try:
            # None if there was nothing to click: the hints before may have left it hidden.
            show = hint(button, everything, lock) is not False
        finally:
            if show:
                show_cursor(True)


def hint(button, everything, lock):
    """Label what is on the screen and click one, or list the places without a lock."""
    focused = hyprland("activewindow")
    monitors = hyprland("monitors")
    monitor = next((m for m in monitors if m["focused"]), monitors[0])
    clients = hyprland("clients") if everything else [focused] if focused else []
    wanted = surfaces(monitor, clients, hyprland("layers"))
    screen = screen_of(monitor)
    areas, above, failed = [], [], False
    nothing_else = everything or not focused  # no window to look for links or shapes in
    try:
        apps = Apps()
        for surface in wanted:
            box = (*surface["at"], *surface["size"])
            if areas and not everything:
                break  # the shell has a panel open over the window
            found = described(apps, surface, screen)
            whole = overlap(box, screen)
            if not found and everything and surface["class"] != SHELL and whole:
                found = [whole]  # it describes nothing: one label, to focus it
            areas += [a for a in found if uncovered(a, above)]
            if surface["class"] == SHELL:
                above += found  # the rest of its surface is see-through
            else:
                above.append(box)
        if not areas and nothing_else and not apps.running():
            raise LookupError("no accessibility registry")
    except (OSError, LookupError, TimeoutError) as error:
        failed = True
        print(f"click-hints: {error!r}", file=sys.stderr)
    if lock is None:
        print("\n".join("{2}x{3}+{0}+{1}".format(*a) for a in areas))
        return
    command = ["wl-kbptr", "-O", monitor["name"], "-o", f"mode_click.button={button}"]
    if areas:
        # wl-kbptr takes these relative to the screen, not to the desktop.
        listed = tempfile.TemporaryFile()
        for left, top, w, h in map(tag, areas):
            listed.write(f"{w}x{h}+{left - screen[0]}+{top - screen[1]}\n".encode())
        listed.seek(0)
        os.dup2(listed.fileno(), 0)
        command += ["-o", "mode_floating.source=stdin"]
    elif nothing_else and failed:
        what = "Could not ask the apps what can be clicked"
        return tell("Click hints failed", what, urgency="normal", passing=False)
    elif nothing_else:
        return tell("Nothing here to click")
    elif focused["class"] == "kitty":
        return kitty_links(focused["pid"])
    else:
        seen = overlap((*focused["at"], *focused["size"]), screen)
        if not seen:
            return
        x, y = seen[0] - screen[0], seen[1] - screen[1]
        command += ["-r", f"{seen[2]}x{seen[3]}+{x}+{y}", "-o", "mode_floating.source=detect"]
    return click(command, lock)


if __name__ == "__main__":
    main()
