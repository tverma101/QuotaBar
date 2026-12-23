#!/usr/bin/env python3
"""Check the Linux tray icon's actions against a built QuotaBar.

    xvfb-run -a dbus-run-session -- python3 windows/scripts/linux-tray-smoke.py [/usr/bin/quotabar]

The script stands in for the desktop panel: it hosts the tray service the app registers with, then
sends the same D-Bus messages a panel sends for clicks. It uses a throwaway home folder, so it reads
no real accounts or settings. It needs openbox, xdotool, and python3-gi.
"""
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

from gi.repository import Gio, GLib

ITEM = "org.kde.StatusNotifierItem"
MENU = "com.canonical.dbusmenu"
WATCHER = "org.kde.StatusNotifierWatcher"
WATCHER_XML = f"""<node><interface name="{WATCHER}">
<method name="RegisterStatusNotifierItem"><arg type="s" direction="in"/></method>
<method name="RegisterStatusNotifierHost"><arg type="s" direction="in"/></method>
<property name="RegisteredStatusNotifierItems" type="as" access="read"/>
<property name="IsStatusNotifierHostRegistered" type="b" access="read"/>
<property name="ProtocolVersion" type="i" access="read"/>
<signal name="StatusNotifierItemRegistered"><arg type="s"/></signal>
<signal name="StatusNotifierHostRegistered"/>
</interface></node>"""

bus = Gio.bus_get_sync(Gio.BusType.SESSION)
tray_items: list[tuple[str, str]] = []


def host_tray() -> None:
    def on_call(_bus, sender, _path, _iface, method, args, invocation):
        if method == "RegisterStatusNotifierItem":
            target = args.unpack()[0]
            tray_items.append((sender, target) if target.startswith("/") else (target, "/StatusNotifierItem"))
        invocation.return_value(None)

    def on_get(_bus, _sender, _path, _iface, name):
        return {
            "RegisteredStatusNotifierItems": GLib.Variant("as", [n + p for n, p in tray_items]),
            "IsStatusNotifierHostRegistered": GLib.Variant("b", True),
            "ProtocolVersion": GLib.Variant("i", 0),
        }[name]

    interface = Gio.DBusNodeInfo.new_for_xml(WATCHER_XML).interfaces[0]
    bus.register_object("/StatusNotifierWatcher", interface, on_call, on_get, None)
    reply = bus.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
                          GLib.Variant("(su)", (WATCHER, 4)), None, 0, 5000, None).unpack()[0]
    if reply != 1:
        sys.exit("Another tray is running on this D-Bus session; use dbus-run-session.")
    threading.Thread(target=GLib.MainLoop().run, daemon=True).start()


def call(path: str, interface: str, method: str, args: GLib.Variant):
    return bus.call_sync(tray_items[-1][0], path, interface, method, args, None, 0, 5000, None).unpack()


def menu_path() -> str:
    return call(tray_items[-1][1], "org.freedesktop.DBus.Properties", "Get", GLib.Variant("(ss)", (ITEM, "Menu")))[0]


def menu() -> list[tuple[int, str]]:
    """Top-level (id, label) pairs; separators have an empty label."""
    root = call(menu_path(), MENU, "GetLayout", GLib.Variant("(iias)", (0, 1, [])))[1]
    return [(item, props.get("label", "").replace("_", "")) for item, props, _ in root[2]]


def pick(label: str) -> None:
    item = next(i for i, text in menu() if text == label)
    call(menu_path(), MENU, "Event", GLib.Variant("(isvu)", (item, "clicked", GLib.Variant("i", 0), 0)))


def middle_click() -> None:
    call(tray_items[-1][1], ITEM, "SecondaryActivate", GLib.Variant("(ii)", (10, 10)))


def windows() -> list[str]:
    found = subprocess.run(["xdotool", "search", "--onlyvisible", "--name", "^QuotaBar$"], capture_output=True, text=True)
    return found.stdout.split()


def wait_for(what: str, condition, seconds: float = 10):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if result := condition():
            return result
        time.sleep(0.2)
    raise AssertionError(f"timed out after {seconds:g}s: {what}")


def close_window() -> None:
    def closed() -> bool:
        # A key pressed while the window manager is still focusing a new window is lost, so press again.
        for window in windows():
            subprocess.run(["xdotool", "windowactivate", "--sync", window, "key", "--clearmodifiers", "alt+F4"],
                           check=False, timeout=5)
        time.sleep(0.5)
        return not windows()

    wait_for("the window closes to the tray", closed)


def usage_lines() -> int:
    """Usage rows sit above Show Stats. Their number changes when the app rebuilds its menu."""
    labels = [text for _, text in menu()]
    return len([text for text in labels[: labels.index("Show Stats")] if text])


def check(app: subprocess.Popen) -> None:
    wait_for("the tray icon registers", lambda: tray_items, 30)
    wait_for("the app replaces its first menu with one row per provider", lambda: usage_lines() > 1, 40)
    time.sleep(3)
    assert not windows(), "the window opened by itself although the app is set to start hidden"
    print("ok: the window stays hidden until asked for")

    middle_click()
    wait_for("middle-click opens the window after the menu was replaced", windows)
    close_window()
    print("ok: middle-click opens the window after the menu was replaced")

    pick("Show Stats")
    wait_for("Show Stats opens the window", windows)
    close_window()
    print("ok: Show Stats opens the window")

    pick("Quit")
    assert app.wait(10) == 0, f"Quit exited with {app.returncode}"
    print("ok: Quit exits cleanly")


def main() -> int:
    binary = sys.argv[1] if len(sys.argv) > 1 else "/usr/bin/quotabar"
    host_tray()
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as home:
        data = Path(home, ".local/share/com.tverma101.quotabar")
        data.mkdir(parents=True)
        Path(data, "settings.json").write_text(json.dumps({
            "onboardingCompleteV1": True,
            "startHidden": True,
            "plugins": {"order": ["claude", "codex", "freebuff"], "disabled": []},
        }))
        env = {k: v for k, v in os.environ.items() if not k.startswith("XDG_") and k != "WAYLAND_DISPLAY"}
        env |= {"HOME": home, "GDK_BACKEND": "x11", "LIBGL_ALWAYS_SOFTWARE": "1"}
        manager = subprocess.Popen(["openbox"], env=env, stderr=subprocess.DEVNULL)
        log = Path(home, "app.log")
        with log.open("w") as output:
            app = subprocess.Popen([binary], env=env, stdout=output, stderr=subprocess.STDOUT)
        try:
            check(app)
            return 0
        except (AssertionError, GLib.Error, subprocess.SubprocessError) as error:
            print(f"FAILED: {error}")
            if tray_items and app.poll() is None:
                print("tray menu:", menu())
            print("app output:", log.read_text(errors="replace")[-3000:], sep="\n")
            return 1
        finally:
            for process in (app, manager):
                if process.poll() is None:
                    process.kill()
                    process.wait()


if __name__ == "__main__":
    sys.exit(main())
