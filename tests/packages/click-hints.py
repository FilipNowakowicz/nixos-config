"""What the click hints put a label on: each control once, where it can be seen.

The trees are cut down from what the toolkits really describe.
"""

import fcntl
import importlib.util
import os
import sys
import tempfile

spec = importlib.util.spec_from_file_location("click_hints", sys.argv[1])
hints = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hints)

ON = 1 << hints.ENABLED | 1 << hints.SENSITIVE | 1 << hints.SHOWING
FOCUS = ON | 1 << hints.FOCUSABLE
WINDOW = (0, 0, 800, 600)


def labels(*nodes, window=WINDOW):
    tree = [{"role": "frame", "state": ON, "rect": (0, 0, 800, 600), "parent": None}]
    for role, rect, *rest in nodes:
        parent, state = (rest + [0, FOCUS][len(rest) :])[:2]
        tree.append({"role": role, "state": state, "rect": rect, "parent": parent})
    return hints.targets(tree, window)


def check(name, got, want):
    assert got == want, f"{name}: {got} instead of {want}"


BUTTON = (10, 10, 100, 30)

check("a button, not its text", labels(("button", BUTTON), ("label", (20, 15, 60, 20), 1)), [BUTTON])
check("a link filled by a button", labels(("link", BUTTON), ("button", (12, 11, 96, 28), 1)), [BUTTON])
check("a tab and its close button", len(labels(("page tab", (0, 0, 200, 40)), ("button", (170, 8, 24, 24), 1))), 2)
check("a disabled button", labels(("button", BUTTON, 0, 1 << hints.SHOWING)), [])
check("a hidden button", labels(("button", BUTTON, 0, FOCUS & ~(1 << hints.SHOWING))), [])
check("a slider", labels(("slider", BUTTON)), [])
check("a list item that is only layout", labels(("list item", BUTTON, 0, ON)), [])

# GTK's list views: columns side by side, or inside a cell for the row.
columns = [("table cell", (x, y, 90, 25), 1) for y in (50, 75) for x in (0, 100, 200)]
check("rows of columns", labels(("tree table", (0, 50, 800, 400)), *columns), [(0, 50, 90, 25), (0, 75, 90, 25)])
row = [("table cell", (0, 50, 300, 25)), ("table cell", (0, 50, 90, 25), 1), ("table cell", (100, 50, 90, 25), 1)]
check("a row holding its columns", labels(*row), [(0, 50, 300, 25)])

# GTK says rows scrolled out of view are showing; web content leaves its parents.
check("scrolled out of a list", labels(("scroll pane", (0, 0, 200, 100)), ("button", (0, 300, 100, 30), 1)), [])
check("half scrolled out", labels(("scroll pane", (0, 0, 200, 100)), ("button", (0, 90, 100, 30), 1)), [(0, 90, 100, 10)])
web = [("document web", (0, 0, 800, 600)), ("section", (0, 0, 10, 10), 1), ("button", (50, 50, 100, 30), 2)]
check("a web menu outside its parent", labels(*web), [(50, 50, 100, 30)])
check("a parent without a size", labels(("panel", (0, 0, 0, 0)), ("button", BUTTON, 1)), [BUTTON])

# A floating window that hangs off the left of the screen.
check("off the screen", labels(("button", BUTTON), ("button", (300, 10, 100, 30)), window=(200, 0, 600, 600)), [(300, 10, 100, 30)])

# Thunar's icon view names no files, so its pane is the target; its list view does.
pane = ("directory pane", (200, 50, 600, 500))
check("a pane without files", labels(pane), [pane[1]])
check("a pane with files", labels(pane, ("table cell", (210, 60, 300, 25), 1)), [(210, 60, 300, 25)])

check("a tag on a line", hints.tag((100, 100, 300, 30)), (100, 105, 26, 20))
check("a tag on a tile", hints.tag((100, 100, 120, 200)), (147, 190, 26, 20))
check("a tag on an icon", hints.tag((100, 100, 16, 16)), (100, 100, 16, 16))

# Which surfaces are read, topmost first.
monitor = {"name": "A", "activeWorkspace": {"id": 1, "name": "1"}, "specialWorkspace": {"name": ""}}
layers = {"A": {"levels": {"0": [{"namespace": "wallpaper", "x": 0, "y": 0, "w": 800, "h": 600, "pid": 1}], "3": [{"namespace": "quiet-shell", "x": 0, "y": 0, "w": 800, "h": 600, "pid": 2}]}}}


def client(name, space="1", floating=False, focus=0, **more):
    # As Hyprland answers: only a normal workspace has an id.
    where = {"name": space} if space.startswith("special:") else {"id": int(space), "name": space}
    return {"class": name, "workspace": where, "floating": floating, "focusHistoryID": focus, "mapped": True, "hidden": False, "fullscreen": 0, **more}


def order(*clients, **changes):
    return [s["class"] for s in hints.surfaces({**monitor, **changes}, clients, layers)]


check("an empty desktop has the shell and no wallpaper", order(), ["quiet-shell"])
check("another workspace", order(client("far", "2")), ["quiet-shell"])
check("floating over tiled", order(client("tiled"), client("float", floating=True, focus=1)), ["quiet-shell", "float", "tiled"])
check("the last used first", order(client("old", focus=1), client("new")), ["quiet-shell", "new", "old"])
check("a minimised window", order(client("here"), client("minimised", "special:minimized")), ["quiet-shell", "here"])
special = {"specialWorkspace": {"name": "special:scratch"}}
check("the scratchpad over a floating window", order(client("float", floating=True), client("scratch", "special:scratch", focus=1), **special), ["quiet-shell", "scratch", "float"])

check("a control under a window", hints.uncovered(BUTTON, [(0, 0, 60, 60)]), False)
check("a control beside a window", hints.uncovered(BUTTON, [(60, 0, 60, 60)]), True)

# The cursor stays hidden after a click until the mouse moves, and always comes back.
os.environ["XDG_RUNTIME_DIR"] = tempfile.mkdtemp()
hints.CURSOR_TIMEOUT = 0.3
shown, positions = [], []
hints.show_cursor = shown.append
hints.hyprland = lambda what: positions.pop(0) if len(positions) > 1 else positions[0]
sys.argv = ["click-hints"]


def run(places, command="true"):
    shown.clear()
    positions[:] = places

    hints.hint = lambda button, everything, lock: hints.click([command], lock)
    hints.main()
    return list(shown)


check("the mouse moves", run([1, 1, 1, 2]), [False, True])
check("the mouse moving is noticed", positions, [2])
check("the mouse stays", run([1]), [False, True])
check("Escape", run([1], "false"), [False, True])

other = os.open(f"{os.environ['XDG_RUNTIME_DIR']}/click-hints", os.O_RDWR)
real_sleep = hints.time.sleep


def next_hints(seconds):
    fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)
    hints.time.sleep = real_sleep


hints.time.sleep = next_hints
check("the next hints are up", run([1]), [False])
fcntl.flock(other, fcntl.LOCK_UN)
shown.clear()
hints.hint = lambda *_: None
hints.main()
check("nothing to click after that", shown, [True])
print("ok")
