#!/usr/bin/env python3
"""Print the paired phones and tablets as JSON: reachable or not, battery, signal
and the notifications waiting on them.

Everything comes from KDE Connect's daemon on the session bus (see
home/profiles/phone.nix), asked through busctl so tests can fake it like any
other command. Without the daemon the list is simply empty.

With --resync, print nothing: drop the daemon's notification lists and have the
phones send theirs again.
"""

import json
import subprocess
import sys

SERVICE = "org.kde.kdeconnect"
DEVICE = "org.kde.kdeconnect.device"
NOTIFICATIONS = "kdeconnect_notifications"
# The overview shows a few; the rest are counted.
SHOWN = 4


def call(path, interface, method, *args):
    try:
        out = subprocess.run(
            ["busctl", "--user", "-j", "call", SERVICE, path, interface, method, *args],
            capture_output=True, text=True, timeout=3,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if out.returncode != 0:
        return None
    try:
        return json.loads(out.stdout)["data"][0]
    except (ValueError, KeyError, IndexError, TypeError):
        return None


def properties(path, interface):
    """Every property of one interface, unwrapped from busctl's typed values."""
    found = call(path, "org.freedesktop.DBus.Properties", "GetAll", "s", interface)
    if not isinstance(found, dict):
        return {}
    return {k: v.get("data") for k, v in found.items() if isinstance(v, dict)}


def device(id_):
    path = f"/modules/kdeconnect/devices/{id_}"
    info = properties(path, DEVICE)
    if not info:
        return None
    reachable = bool(info.get("isReachable"))
    phone = {
        "id": id_,
        "name": info.get("name") or "Phone",
        "type": info.get("type") or "",
        "reachable": reachable,
        "battery": None,
        "signal": None,
        "notifications": [],
        "more": 0,
    }
    if not reachable:
        return phone
    battery = properties(f"{path}/battery", f"{DEVICE}.battery")
    if battery.get("hasBattery"):
        phone["battery"] = {"charge": battery.get("charge"), "charging": bool(battery.get("isCharging"))}
    cellular = properties(f"{path}/connectivity_report", f"{DEVICE}.connectivity_report")
    if cellular:
        phone["signal"] = {"strength": cellular.get("cellularNetworkStrength"), "type": cellular.get("cellularNetworkType") or ""}
    ids = call(f"{path}/notifications", f"{DEVICE}.notifications", "activeNotifications") or []
    notes = []
    for nid in ids:
        n = properties(f"{path}/notifications/{nid}", f"{DEVICE}.notifications.notification")
        # Silent ones (ongoing, no alert on the phone) are not worth a line here.
        if not n or n.get("silent"):
            continue
        notes.append({
            "id": nid,
            "app": n.get("appName") or "",
            "title": one_line(n.get("title")),
            "text": one_line(n.get("text")),
            "reply": bool(n.get("replyId")),
        })
    # Newest last on the phone, newest first here.
    notes.reverse()
    phone["notifications"] = notes[:SHOWN]
    phone["more"] = max(0, len(notes) - SHOWN)
    return phone


def one_line(value):
    # Expanded notifications (a whole Gmail body) arrive with newlines; the card
    # shows one line per notification, so fold the whitespace and cap the length.
    text = " ".join((value or "").split())
    return text if len(text) <= 200 else text[:199] + "…"


def paired():
    """Ids of the paired phones, whether or not they are in reach right now."""
    ids = call("/modules/kdeconnect", "org.kde.kdeconnect.daemon", "devices", "bb", "false", "true") or []
    return [i for i in ids if isinstance(i, str)]


def resync(id_):
    """Replace the daemon's notification list with what the phone has now.

    A dismissal on the phone is sent once. If the connection is silently dead at
    that moment (the phone asleep, off the tailnet), it is lost, and reconnecting
    only adds to the daemon's list, so the notification stays for good. KDE
    Connect has no call to refresh the list, but switching its plugin off drops it
    and switching it on asks the phone again, which answers without alerting.
    """
    path = f"/modules/kdeconnect/devices/{id_}"
    if not properties(path, DEVICE).get("isReachable"):
        return
    # Switched off by hand stays off.
    if call(path, DEVICE, "isPluginEnabled", "s", NOTIFICATIONS) is not True:
        return
    call(path, DEVICE, "setPluginEnabled", "sb", NOTIFICATIONS, "false")
    # The setting is saved to disk, so make sure it does not stay off.
    for _ in range(3):
        call(path, DEVICE, "setPluginEnabled", "sb", NOTIFICATIONS, "true")
        if call(path, DEVICE, "isPluginEnabled", "s", NOTIFICATIONS) is True:
            break


def main():
    if sys.argv[1:] == ["--resync"]:
        for id_ in paired():
            resync(id_)
        return
    phones = [p for p in (device(i) for i in paired()) if p]
    # A phone out of reach is worth saying; a tablet is mostly asleep.
    phones = [p for p in phones if p["reachable"] or p["type"] != "tablet"]
    phones.sort(key=lambda p: (not p["reachable"], p["type"] != "phone", p["name"]))
    print(json.dumps({"phones": phones}))


if __name__ == "__main__":
    main()
