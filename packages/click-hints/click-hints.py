"""Label the focused window's controls with wl-kbptr, one label for each.

Apps describe their controls to screen readers over AT-SPI: what each one is, where
it is, and whether it can be used now. This reads that list for the focused window
and hands the clickable ones to wl-kbptr. An app that describes nothing (a terminal,
a video) gets wl-kbptr's own guesses from an image of the window instead.

Usage: click-hints [left|right|middle] [--print]
"""

import fcntl
import json
import os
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

# Past this the app is too slow to wait for, so the image is used.
DEADLINE = 0.8
MOST_NODES = 20000
SMALLEST = 5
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

    def describe(self, nodes):
        calls = []
        for n in nodes:
            calls += [
                (n, ACCESSIBLE, "GetRoleName", None, ()),
                (n, ACCESSIBLE, "GetState", None, ()),
                # 1: relative to the window. Wayland apps do not know where it is.
                (n, COMPONENT, "GetExtents", "u", (1,)),
            ]
        replies = self.ask(calls)
        for i in range(0, len(replies), 3):
            role, state, rect = replies[i : i + 3]
            low, high = state[0] if state else (0, 0)
            yield {
                "role": role[0] if role else "",
                "state": low | high << 32,
                "rect": rect[0] if rect else (0, 0, 0, 0),
            }

    def tree(self, window):
        nodes = []
        level = [(window, None)]
        while level:
            first = len(nodes)
            for node, (_, parent) in zip(self.describe([n for n, _ in level]), level):
                nodes.append({**node, "parent": parent})
            if len(nodes) > MOST_NODES:
                raise TimeoutError
            shown = [
                (first + i, level[i][0])
                for i, node in enumerate(nodes[first:])
                if node["state"] >> SHOWING & 1
            ]
            below = self.children([ref for _, ref in shown])
            level = [(c, at) for (at, _), group in zip(shown, below) for c in group]
        return nodes


def hyprland(what):
    reply = subprocess.run(
        ["hyprctl", "-j", what], capture_output=True, text=True, check=True
    )
    return json.loads(reply.stdout)


def main():
    button = next((a for a in sys.argv[1:] if not a.startswith("-")), "left")
    if "--print" not in sys.argv:
        # Held until wl-kbptr exits, so pressing the keys again cannot start a second.
        lock = os.open(f"{os.environ['XDG_RUNTIME_DIR']}/click-hints", os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        os.set_inheritable(lock, True)
    window = hyprland("activewindow")
    command = ["wl-kbptr", "-o", f"mode_click.button={button}"]
    areas = []
    if window.get("address"):
        (x, y), size = window["at"], window["size"]
        screen = next(m for m in hyprland("monitors") if m["id"] == window["monitor"])
        wide, high = screen["width"], screen["height"]
        if screen["transform"] % 2:
            wide, high = high, wide
        wide, high = int(wide / screen["scale"]), int(high / screen["scale"])
        # A floating window can hang off the edge; this is its part on the screen.
        seen = overlap((x, y, *size), (screen["x"], screen["y"], wide, high))
        if seen:
            command += ["-r", "{2}x{3}+{0}+{1}".format(*seen)]
            seen = (seen[0] - x, seen[1] - y, seen[2], seen[3])
            try:
                apps = Apps()
                found = apps.window(window["pid"], window["title"], size)
                areas = targets(apps.tree(found), seen) if found else []
            except (OSError, LookupError, TimeoutError) as error:
                print(f"click-hints: {error!r}; using the image", file=sys.stderr)
    if "--print" in sys.argv:
        print("\n".join("{2}x{3}+{0}+{1}".format(*a) for a in areas))
        return
    if areas:
        # wl-kbptr takes these relative to the screen, not to the desktop.
        x, y = x - screen["x"], y - screen["y"]
        listed = tempfile.TemporaryFile()
        for left, top, w, h in map(tag, areas):
            listed.write(f"{w}x{h}+{x + left}+{y + top}\n".encode())
        listed.seek(0)
        os.dup2(listed.fileno(), 0)
        command += ["-o", "mode_floating.source=stdin"]
    os.execvp(command[0], command)


if __name__ == "__main__":
    main()
