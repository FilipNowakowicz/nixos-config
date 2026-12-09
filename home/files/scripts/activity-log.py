"""Append what the computer is doing to ~/.local/state/activity as JSON lines.

One object per line, one file per local month (events-YYYY-MM.jsonl), never
rotated or deleted. Every object has "t" (unix seconds, float) and "kind"; the
fields of each kind are documented in docs/activity-log.md, which is the
contract fintrack's importer reads. Change a field only by adding one.

Each source runs in its own thread and survives its own failures: an error is
logged once as {"kind": "error"} and the source retries. Each line goes out in
a single O_APPEND write, so a crash never leaves half a line.

`activity-log mark idle|active` appends one presence line and exits; hypridle
calls it.
"""

import json
import os
import re
import signal
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path

SCHEMA = 1
STATE_DIR = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state") / "activity"
RUNTIME_DIR = Path(os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}")
CLK_TCK = os.sysconf("SC_CLK_TCK")
PAGE_SIZE = os.sysconf("SC_PAGE_SIZE")


# --- output ------------------------------------------------------------------


class Log:
    def __init__(self, state_dir=STATE_DIR):
        self.dir = Path(state_dir)
        self.lock = threading.Lock()
        self.last_error = {}

    def emit(self, kind, **fields):
        now = time.time()
        record = {"t": round(now, 3), "kind": kind, **fields}
        data = (json.dumps(record, ensure_ascii=False, separators=(",", ":")) + "\n").encode()
        name = time.strftime("events-%Y-%m.jsonl", time.localtime(now))
        with self.lock:
            self.dir.mkdir(mode=0o700, parents=True, exist_ok=True)
            fd = os.open(self.dir / name, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_CLOEXEC, 0o600)
            try:
                os.write(fd, data)
            finally:
                os.close(fd)

    def error(self, source, message):
        """Log an error once until the source reports something different."""
        message = str(message)[:500]
        if self.last_error.get(source) != message:
            self.last_error[source] = message
            self.emit("error", source=source, message=message)

    def ok(self, source):
        self.last_error.pop(source, None)


def run_forever(log, source, body, retry=10):
    """Run body() for ever; log and retry after each failure."""
    while True:
        try:
            body()
            log.ok(source)
        except Exception as exc:  # noqa: BLE001 - one source must never stop the rest
            log.error(source, f"{type(exc).__name__}: {exc}")
        time.sleep(retry)


def poll(log, source, interval, step):
    """Call step() every interval seconds, logging (deduplicated) failures."""
    while True:
        try:
            step()
            log.ok(source)
        except Exception as exc:  # noqa: BLE001
            log.error(source, f"{type(exc).__name__}: {exc}")
        time.sleep(interval)


def run(*cmd, timeout=5):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, check=True).stdout


def read(path):
    return Path(path).read_text().strip()


# --- windows (Hyprland) --------------------------------------------------------


def scrub_title(title):
    """Firefox private windows keep their class but lose their title."""
    if title is not None and title.rstrip().endswith("Private Browsing"):
        return None
    return title


def hypr_dir():
    """The newest Hyprland instance: the environment goes stale on a restart."""
    socks = list((RUNTIME_DIR / "hypr").glob("*/.socket2.sock"))
    if not socks:
        raise RuntimeError("no Hyprland socket")
    return max(socks, key=lambda p: p.stat().st_mtime).parent


def hyprctl(directory, request):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(5)
        s.connect(str(directory / ".socket.sock"))
        s.sendall(f"j/{request}".encode())
        chunks = []
        while chunk := s.recv(65536):
            chunks.append(chunk)
    return json.loads(b"".join(chunks) or b"null")


def window_fields(w, monitors):
    """The fields every focus event and snapshot client carries."""
    if not w:
        return {"address": None, "class": None, "title": None, "workspace": None,
                "monitor": None, "fullscreen": None, "pid": None}
    return {
        "address": w.get("address"),
        "class": w.get("class"),
        "title": scrub_title(w.get("title")),
        "workspace": (w.get("workspace") or {}).get("name"),
        "monitor": monitors.get(w.get("monitor"), w.get("monitor")),
        "fullscreen": w.get("fullscreen"),
        "pid": w.get("pid"),
    }


class Focus:
    """The focused window, shared with the terminal sampler."""

    def __init__(self):
        self.cond = threading.Condition()
        self.window = {}
        self.serial = 0

    def set(self, window):
        with self.cond:
            self.window = window
            self.serial += 1
            self.cond.notify_all()


def parse_event(line):
    event, _, data = line.partition(">>")
    return event, data


def hyprland(log, focus):
    directory = hypr_dir()
    monitors = {m["id"]: m["name"] for m in hyprctl(directory, "monitors")}

    def refresh_monitors():
        monitors.clear()
        monitors.update({m["id"]: m["name"] for m in hyprctl(directory, "monitors")})

    last = {}

    def emit_focus(reason):
        w = hyprctl(directory, "activewindow")
        fields = window_fields(w, monitors)
        if fields["address"] != last.get("address"):
            focus.set(w or {})
        # A tab switch sends both activewindowv2 and windowtitlev2.
        if reason != "snapshot" and fields == last:
            return
        last.clear()
        last.update(fields)
        log.emit("focus", reason=reason, **fields)

    log.emit(
        "snapshot",
        monitors=[{"id": m["id"], "name": m["name"], "description": m.get("description"),
                   "focused": m.get("focused"), "workspace": (m.get("activeWorkspace") or {}).get("name")}
                  for m in hyprctl(directory, "monitors")],
        clients=[window_fields(c, monitors) for c in hyprctl(directory, "clients")],
    )
    emit_focus("snapshot")
    log.ok("hyprland")

    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.connect(str(directory / ".socket2.sock"))
        for raw in s.makefile("r", encoding="utf-8", errors="replace"):
            event, data = parse_event(raw.rstrip("\n"))
            if event == "activewindowv2":
                emit_focus("focus")
            elif event == "windowtitlev2":
                address = "0x" + data.split(",", 1)[0]
                if address == last.get("address"):
                    emit_focus("title")
            elif event == "fullscreen":
                emit_focus("fullscreen")
            elif event == "openwindow":
                address, workspace, cls, title = (data.split(",", 3) + ["", "", ""])[:4]
                log.emit("window_open", address="0x" + address, workspace=workspace,
                         **{"class": cls}, title=scrub_title(title))
            elif event == "closewindow":
                log.emit("window_close", address="0x" + data)
            elif event == "workspacev2":
                ws_id, _, name = data.partition(",")
                log.emit("workspace", id=int(ws_id) if ws_id.lstrip("-").isdigit() else ws_id, name=name)
            elif event == "focusedmonv2":
                name, _, ws_id = data.partition(",")
                log.emit("monitor_focus", monitor=name,
                         workspace_id=int(ws_id) if ws_id.lstrip("-").isdigit() else ws_id)
            elif event in ("monitoraddedv2", "monitorremovedv2"):
                mon_id, name, description = (data.split(",", 2) + ["", ""])[:3]
                refresh_monitors()
                log.emit("monitor_added" if event == "monitoraddedv2" else "monitor_removed",
                         id=int(mon_id) if mon_id.isdigit() else mon_id, name=name, description=description)
    raise RuntimeError("Hyprland closed the event socket")


# --- terminal (kitty) ----------------------------------------------------------


def kitty_focused(tree):
    """The focused kitty window from `kitty @ ls`."""
    os_windows = [w for w in tree if w.get("is_focused")] or [w for w in tree if w.get("is_active")] or tree
    for os_window in os_windows:
        for tab in os_window.get("tabs", []):
            if not tab.get("is_active"):
                continue
            for window in tab.get("windows", []):
                if window.get("is_active"):
                    return window
    return None


def kitty_sample(log, pid):
    sock = RUNTIME_DIR / f"kitty-{pid}"
    if not sock.exists():
        raise RuntimeError(f"no kitty socket {sock}")
    window = kitty_focused(json.loads(run("kitty", "@", "--to", f"unix:{sock}", "ls")))
    if window is None:
        return
    log.emit(
        "terminal",
        kitty_pid=pid,
        window_id=window.get("id"),
        cwd=window.get("cwd"),
        foreground=[{"pid": p.get("pid"), "cmdline": p.get("cmdline"), "cwd": p.get("cwd")}
                    for p in window.get("foreground_processes", [])],
        last_cmd_exit_status=window.get("last_cmd_exit_status"),
        at_prompt=window.get("at_prompt"),
    )


def terminal(log, focus):
    while True:
        with focus.cond:
            serial = focus.serial
            window = focus.window
        if window.get("class") == "kitty" and window.get("pid"):
            try:
                kitty_sample(log, window["pid"])
                log.ok("kitty")
            except Exception as exc:  # noqa: BLE001
                log.error("kitty", f"{type(exc).__name__}: {exc}")
            wait = 30
        else:
            wait = None
        with focus.cond:
            focus.cond.wait_for(lambda: focus.serial != serial, timeout=wait)


# --- presence ------------------------------------------------------------------


def hyprlock_running():
    for entry in os.scandir("/proc"):
        if entry.name.isdigit():
            try:
                if read(f"/proc/{entry.name}/comm") == "hyprlock":
                    return True
            except OSError:
                pass
    return False


def lock_watch(log):
    state = {"locked": None}

    def step():
        locked = hyprlock_running()
        if locked != state["locked"]:
            if state["locked"] is not None or locked:
                log.emit("presence", state="locked" if locked else "unlocked")
            state["locked"] = locked

    poll(log, "lock", 5, step)


def system_bus(log, network_changed):
    """logind sleep, UPower lid and BlueZ connections, from the system bus.

    NetworkManager signals only wake the network source, which reads the state.
    """
    import asyncio

    from dbus_next import BusType, Message, MessageType
    from dbus_next.aio import MessageBus

    async def main():
        bus = await MessageBus(bus_type=BusType.SYSTEM).connect()

        async def call(destination, path, interface, member, signature="", body=()):
            reply = await bus.call(Message(destination=destination, path=path, interface=interface,
                                           member=member, signature=signature, body=list(body)))
            if reply.message_type == MessageType.ERROR:
                raise RuntimeError(f"{member}: {reply.error_name} {reply.body}")
            return reply.body

        for rule in (
            "type='signal',sender='org.freedesktop.login1',member='PrepareForSleep'",
            "type='signal',sender='org.freedesktop.UPower',path='/org/freedesktop/UPower',"
            "interface='org.freedesktop.DBus.Properties',member='PropertiesChanged'",
            "type='signal',sender='org.bluez',interface='org.freedesktop.DBus.Properties',"
            "member='PropertiesChanged',arg0='org.bluez.Device1'",
            "type='signal',sender='org.freedesktop.NetworkManager',path='/org/freedesktop/NetworkManager'",
        ):
            await call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                       "AddMatch", "s", [rule])

        names = {}

        async def device(path):
            if path not in names:
                props = (await call("org.bluez", path, "org.freedesktop.DBus.Properties", "GetAll",
                                    "s", ["org.bluez.Device1"]))[0]
                name = props.get("Alias") or props.get("Name")
                address = props.get("Address")
                names[path] = (name and name.value, address and address.value)
            return names[path]

        try:
            objects = (await call("org.bluez", "/", "org.freedesktop.DBus.ObjectManager",
                                  "GetManagedObjects"))[0]
            for path, ifaces in objects.items():
                dev = ifaces.get("org.bluez.Device1")
                if dev and dev["Connected"].value:
                    name = dev.get("Alias") or dev.get("Name")
                    address = dev.get("Address")
                    names[path] = (name and name.value, address and address.value)
                    log.emit("bluetooth", connected=True, name=names[path][0], address=names[path][1],
                             initial=True)
        except Exception as exc:  # noqa: BLE001 - Bluetooth may be off
            log.error("bluetooth", f"{type(exc).__name__}: {exc}")

        pending = set()

        def handler(msg):
            if msg.message_type != MessageType.SIGNAL:
                return
            if msg.path == "/org/freedesktop/NetworkManager":
                network_changed.set()
            elif msg.member == "PrepareForSleep":
                log.emit("presence", state="suspend" if msg.body[0] else "resume")
            elif msg.member == "PropertiesChanged" and msg.path == "/org/freedesktop/UPower":
                changed = msg.body[1]
                if "LidIsClosed" in changed:
                    log.emit("presence", state="lid_close" if changed["LidIsClosed"].value else "lid_open")
            elif msg.member == "PropertiesChanged" and msg.body and msg.body[0] == "org.bluez.Device1":
                changed = msg.body[1]
                if "Connected" in changed:
                    task = asyncio.ensure_future(bluetooth_change(msg.path, changed["Connected"].value))
                    pending.add(task)
                    task.add_done_callback(pending.discard)

        async def bluetooth_change(path, connected):
            try:
                name, address = await device(path)
            except Exception:  # noqa: BLE001 - a vanished device still gets a line
                name, address = None, path.rsplit("/dev_", 1)[-1].replace("_", ":")
            log.emit("bluetooth", connected=connected, name=name, address=address, initial=False)

        bus.add_message_handler(handler)
        log.ok("dbus")
        await bus.wait_for_disconnect()
        raise RuntimeError("system bus disconnected")

    asyncio.run(main())


def mark(state):
    if state not in ("idle", "active"):
        sys.exit("usage: activity-log mark idle|active")
    Log().emit("presence", state=state)


# --- power ---------------------------------------------------------------------

POWER = Path("/sys/class/power_supply")


def battery():
    bat = next(iter(sorted(POWER.glob("BAT*"))), None)
    if bat is None:
        return None
    watts = None
    if (bat / "power_now").exists():
        watts = int(read(bat / "power_now")) / 1e6
    elif (bat / "current_now").exists() and (bat / "voltage_now").exists():
        watts = int(read(bat / "current_now")) * int(read(bat / "voltage_now")) / 1e12
    return {
        "percent": int(read(bat / "capacity")),
        "status": read(bat / "status"),
        "watts": None if watts is None else round(watts, 2),
    }


def on_ac():
    for supply in POWER.iterdir():
        if (supply / "type").exists() and read(supply / "type") == "Mains":
            return read(supply / "online") == "1"
    return None


def power(log):
    state = {"ac": None, "sampled": 0.0}

    def step():
        ac = on_ac()
        if ac != state["ac"]:
            log.emit("charger", connected=ac, initial=state["ac"] is None)
            state["ac"] = ac
        if time.monotonic() - state["sampled"] >= 60:
            state["sampled"] = time.monotonic()
            bat = battery()
            if bat is not None:
                log.emit("power", on_ac=ac, **bat)

    poll(log, "power", 5, step)


# --- network -------------------------------------------------------------------


def nmcli_fields(line):
    """Split one terse nmcli line on unescaped colons."""
    return [f.replace("\\:", ":").replace("\\\\", "\\") for f in re.split(r"(?<!\\):", line)]


def wifi_ssid():
    for line in run("nmcli", "-t", "-f", "ACTIVE,SSID", "device", "wifi", "list", "--rescan", "no").splitlines():
        active, ssid = (nmcli_fields(line) + [""])[:2]
        if active == "yes":
            return ssid
    return None


VPN_TYPES = {"vpn", "wireguard", "tun"}


def vpn_connections():
    """Active NetworkManager VPN, WireGuard and tun connections; Mullvad apart."""
    up = {}
    for line in run("nmcli", "-t", "-f", "NAME,TYPE", "connection", "show", "--active").splitlines():
        name, ctype = (nmcli_fields(line) + [""])[:2]
        if ctype in VPN_TYPES and "mullvad" not in name:
            up[name] = {"type": ctype}
    return up


def mullvad_state(status):
    """One line of `mullvad status -j listen`, in the words of `mullvad status`."""
    location = (status.get("details") or {}).get("location") or {}
    state = status.get("state") or ""
    return {"type": "mullvad", "state": state[:1].upper() + state[1:], "relay": location.get("hostname")}


def mullvad(log):
    """Mullvad's own event stream; it prints the current state first."""
    last = None
    with subprocess.Popen(["mullvad", "status", "-j", "listen"], stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, text=True) as proc:
        for line in proc.stdout:
            try:
                now = mullvad_state(json.loads(line))
            except (ValueError, AttributeError):
                continue
            if now != last:
                log.emit("vpn", name="mullvad", up=now["state"] == "Connected", initial=last is None, **now)
                last = now
            log.ok("mullvad")
    raise RuntimeError(f"mullvad status listen exited ({proc.returncode})")


def network(log, changed):
    """Read Wi-Fi and VPN state when NetworkManager signals, and every 5 min."""
    state = {"ssid": (), "vpn": None}

    def step():
        ssid = wifi_ssid()
        if ssid != state["ssid"]:
            log.emit("wifi", ssid=ssid, initial=state["ssid"] == ())
            state["ssid"] = ssid
        vpn = vpn_connections()
        initial = state["vpn"] is None
        old = state["vpn"] or {}
        for name in sorted(vpn.keys() - old.keys()):
            log.emit("vpn", name=name, up=True, initial=initial, **vpn[name])
        for name in sorted(old.keys() - vpn.keys()):
            log.emit("vpn", name=name, up=False, initial=False, **old[name])
        state["vpn"] = vpn

    while True:
        try:
            step()
            log.ok("network")
        except Exception as exc:  # noqa: BLE001
            log.error("network", f"{type(exc).__name__}: {exc}")
        changed.wait(300)
        if changed.is_set():
            time.sleep(2)  # NetworkManager signals in bursts while a connection settles
            changed.clear()


# --- sound and screen ----------------------------------------------------------


def default_sink(status):
    """The default sink's id, volume and mute from `wpctl status`."""
    section = sub = None
    for line in status.splitlines():
        if line and line[0].isalpha():
            section = line.strip()
            continue
        header = re.match(r"^[\s│├└─]*(\w+):\s*$", line)
        if header:
            sub = header.group(1)
            continue
        if section == "Audio" and sub == "Sinks":
            match = re.search(r"\*\s+(\d+)\.\s.*\[vol:\s*([0-9.]+)(\s+MUTED)?\]", line)
            if match:
                return int(match.group(1)), float(match.group(2)), bool(match.group(3))
    return None, None, None


def sink_names(sink_id):
    props = dict(re.findall(r'^\s*\*?\s*(node\.(?:description|name)) = "(.*)"$',
                            run("wpctl", "inspect", str(sink_id)), re.M))
    return props.get("node.description"), props.get("node.name")


def audio(log):
    """One `wpctl status` every 5 s; `wpctl inspect` only when the sink changes.

    PipeWire's own monitor (pw-dump -m) is no cheaper here: EasyEffects'
    spectrum filters update it several times a second.
    """
    state = {"last": None, "sink": None, "names": (None, None)}

    def step():
        sink_id, volume, muted = default_sink(run("wpctl", "status"))
        if sink_id != state["sink"]:
            state["names"] = sink_names(sink_id) if sink_id is not None else (None, None)
            state["sink"] = sink_id
        device, device_id = state["names"]
        now = {"device": device, "device_id": device_id, "volume": volume, "muted": muted}
        if now != state["last"]:
            log.emit("audio", initial=state["last"] is None, **now)
            state["last"] = now

    poll(log, "audio", 5, step)


def brightness_percent():
    lights = sorted(Path("/sys/class/backlight").iterdir())
    if not lights:
        return None
    light = lights[0]
    return round(100 * int(read(light / "brightness")) / int(read(light / "max_brightness")), 1)


def brightness(log):
    state = {"last": ()}

    def step():
        now = brightness_percent()
        if now != state["last"]:
            log.emit("brightness", percent=now, initial=state["last"] == ())
            state["last"] = now

    poll(log, "brightness", 2, step)


# --- processes -----------------------------------------------------------------


def parse_proc_stat(text):
    """utime + stime ticks and the start time from /proc/<pid>/stat."""
    fields = text[text.rindex(")") + 2:].split()
    return int(fields[11]) + int(fields[12]), int(fields[19])


def cpu_times():
    fields = [int(x) for x in read("/proc/stat").splitlines()[0].split()[1:]]
    return sum(fields), fields[3] + fields[4]  # total, idle + iowait


def meminfo():
    info = {}
    for line in read("/proc/meminfo").splitlines():
        key, value = line.split(":", 1)
        info[key] = int(value.split()[0])
    return info


def cpu_temperature():
    for hwmon in Path("/sys/class/hwmon").glob("hwmon*"):
        try:
            if read(hwmon / "name") in ("coretemp", "k10temp", "zenpower"):
                return int(read(hwmon / "temp1_input")) / 1000
        except OSError:
            continue
    for zone in Path("/sys/class/thermal").glob("thermal_zone*"):
        try:
            if read(zone / "type") in ("x86_pkg_temp", "acpitz"):
                return int(read(zone / "temp")) / 1000
        except OSError:
            continue
    return None


def process_ticks():
    ticks = {}
    for entry in os.scandir("/proc"):
        if entry.name.isdigit():
            try:
                ticks[int(entry.name)] = parse_proc_stat(read(f"/proc/{entry.name}/stat"))
            except (OSError, ValueError):
                pass
    return ticks


def process_info(pid):
    cmdline = Path(f"/proc/{pid}/cmdline").read_bytes().decode(errors="replace").rstrip("\0")
    return {
        "name": read(f"/proc/{pid}/comm"),
        "cmdline": cmdline.split("\0") if cmdline else [],
        "rss_mb": round(int(read(f"/proc/{pid}/statm").split()[1]) * PAGE_SIZE / 2**20, 1),
    }


def processes(log):
    state = {"ticks": None, "cpu": None, "at": None}

    def step():
        ticks, cpu, at = process_ticks(), cpu_times(), time.monotonic()
        if state["ticks"] is not None:
            elapsed = at - state["at"]
            total, idle = cpu[0] - state["cpu"][0], cpu[1] - state["cpu"][1]
            usage = []
            for pid, (used, started) in ticks.items():
                before = state["ticks"].get(pid)
                base = before[0] if before and before[1] == started else 0
                usage.append((used - base, pid))
            top = []
            for used, pid in sorted(usage, reverse=True)[:5]:
                try:
                    top.append({"pid": pid, **process_info(pid),
                                "cpu_percent": round(100 * used / CLK_TCK / elapsed, 1)})
                except OSError:
                    continue
            mem = meminfo()
            log.emit(
                "system",
                cpu_percent=round(100 * (1 - idle / total), 1) if total else None,
                mem_used_mb=round((mem["MemTotal"] - mem["MemAvailable"]) / 1024),
                mem_total_mb=round(mem["MemTotal"] / 1024),
                temp_c=cpu_temperature(),
                top=top,
            )
        state.update(ticks=ticks, cpu=cpu, at=at)

    poll(log, "processes", 60, step)


# --- main ----------------------------------------------------------------------


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "mark":
        mark(sys.argv[2])
        return
    if len(sys.argv) != 1:
        sys.exit("usage: activity-log [mark idle|active]")

    log = Log()
    focus = Focus()
    network_changed = threading.Event()

    def stop(signum, _frame):
        log.emit("stop", signal=signal.Signals(signum).name)
        os._exit(0)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    log.emit("start", schema=SCHEMA, pid=os.getpid(), host=socket.gethostname())

    sources = [
        ("hyprland", lambda: run_forever(log, "hyprland", lambda: hyprland(log, focus), retry=3)),
        ("terminal", lambda: terminal(log, focus)),
        ("lock", lambda: lock_watch(log)),
        ("dbus", lambda: run_forever(log, "dbus", lambda: system_bus(log, network_changed))),
        ("power", lambda: power(log)),
        ("network", lambda: network(log, network_changed)),
        ("mullvad", lambda: run_forever(log, "mullvad", lambda: mullvad(log), retry=30)),
        ("audio", lambda: audio(log)),
        ("brightness", lambda: brightness(log)),
        ("processes", lambda: processes(log)),
    ]
    for name, target in sources:
        threading.Thread(target=target, name=name, daemon=True).start()
    while True:
        signal.pause()


if __name__ == "__main__":
    main()
