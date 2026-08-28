#!/usr/bin/env python3
"""
kiosk-hotspot.py — the way into the BM3 Kiosk Setup screen.

WHY THIS EXISTS
---------------
A kiosk shows one thing: a full-screen browser. There is no desktop,
no taskbar, no window title bar — so a desktop icon is unreachable by
the person actually standing at the kiosk.

This process solves that. It puts a small, invisible, always-on-top
window in one corner of the screen. Tap that corner 5 times quickly
and the setup screen opens on top of the browser. The browser is never
closed and never interrupted, so nothing on screen flickers and the
kiosk watchdog has nothing to react to.

It is invisible to the public and needs no keyboard, so it works on a
touch-only kiosk. After the 3rd tap a small hint appears so a person
who knows the gesture can see it is working; someone who doesn't know
it will never see anything.

Runs from the kiosk user's own graphical session (see the autostart
entry installed by install.sh), not from systemd, because it needs the
session's display.
"""

import os
import subprocess
import sys
import time
import tkinter as tk

# ── Tunables ───────────────────────────────────────────────────────
TAPS_REQUIRED = 5          # taps needed to open setup
TAP_WINDOW_S = 4.0         # they must all land within this many seconds
HOTSPOT_PX = 72            # size of the invisible corner target
CORNER = "top-left"        # top-left | top-right | bottom-left | bottom-right
HINT_AFTER_TAP = 3         # show the faint hint from this tap onward

SHELL_DIR = os.path.dirname(os.path.abspath(__file__))
SETUP_GUI = os.path.join(SHELL_DIR, "kiosk-setup-gui.py")
LOCK_FILE = "/tmp/bm3-kiosk-setup.lock"


def setup_already_open():
    """True if a setup window is already running (avoid stacking them)."""
    if os.path.exists(LOCK_FILE):
        try:
            with open(LOCK_FILE) as f:
                pid = int(f.read().strip())
            os.kill(pid, 0)          # raises if that pid is gone
            return True
        except (ValueError, OSError):
            # Stale lock from a setup window that died — clear it.
            try:
                os.unlink(LOCK_FILE)
            except OSError:
                pass
    return False


class Hotspot:
    def __init__(self, root):
        self.root = root
        self.taps = []

        root.overrideredirect(True)          # no border, no title bar
        root.attributes("-topmost", True)    # sits above full-screen Chrome
        try:
            # Effectively invisible. Ubuntu Desktop always runs a
            # compositor, so this renders as fully transparent.
            root.attributes("-alpha", 0.01)
        except tk.TclError:
            pass
        root.configure(bg="black")
        root.geometry(self._corner_geometry())

        self.hint = tk.Label(
            root, text="", bg="black", fg="#d97706",
            font=("Helvetica", 11, "bold"),
        )
        self.hint.pack(expand=True)

        # Bind the whole window plus the label, so a tap anywhere in
        # the corner target counts.
        for widget in (root, self.hint):
            widget.bind("<Button-1>", self.on_tap)

        # Keep ourselves on top even if something else grabs focus.
        root.after(3000, self._reassert_topmost)

    def _corner_geometry(self):
        self.root.update_idletasks()
        sw = self.root.winfo_screenwidth()
        sh = self.root.winfo_screenheight()
        x = 0 if "left" in CORNER else sw - HOTSPOT_PX
        y = 0 if "top" in CORNER else sh - HOTSPOT_PX
        return f"{HOTSPOT_PX}x{HOTSPOT_PX}+{x}+{y}"

    def _reassert_topmost(self):
        try:
            self.root.attributes("-topmost", True)
        except tk.TclError:
            pass
        self.root.after(3000, self._reassert_topmost)

    # ── Tap handling ───────────────────────────────────────────────
    def on_tap(self, _event=None):
        now = time.monotonic()
        # Keep only taps inside the rolling window.
        self.taps = [t for t in self.taps if now - t <= TAP_WINDOW_S]
        self.taps.append(now)

        if len(self.taps) >= TAPS_REQUIRED:
            self.taps = []
            self._show_hint("")
            self.launch_setup()
            return

        if len(self.taps) >= HINT_AFTER_TAP:
            remaining = TAPS_REQUIRED - len(self.taps)
            self._show_hint(str(remaining))

    def _show_hint(self, text):
        """Briefly make the corner faintly visible with a countdown."""
        self.hint.configure(text=text)
        try:
            self.root.attributes("-alpha", 0.55 if text else 0.01)
        except tk.TclError:
            pass
        if text:
            self.root.after(1200, lambda: self._show_hint(""))

    # ── Launching the setup screen ─────────────────────────────────
    def launch_setup(self):
        if setup_already_open():
            return
        if not os.path.isfile(SETUP_GUI):
            return
        try:
            subprocess.Popen(
                [sys.executable, SETUP_GUI],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except OSError:
            pass


def main():
    root = tk.Tk()
    root.title("BM3 Kiosk Hotspot")
    Hotspot(root)
    root.mainloop()


if __name__ == "__main__":
    main()
