#!/usr/bin/env python3
"""
kiosk-setup-gui.py — BM3 Kiosk Setup screen.

Opened by tapping the hidden corner spot 5 times on the kiosk (see
kiosk-hotspot.py), or from the "BM3 Kiosk Setup" desktop icon when a
technician has a keyboard and mouse.

Designed for someone with no technical background, on a touch-only
screen:

  * Floats on top of the full-screen browser. The kiosk is never
    closed or interrupted, so there is nothing to "get back to".
  * Has its own on-screen keyboard, so no physical keyboard is needed.
  * Checks that the website actually answers before saying "Saved",
    and says so in plain English if it doesn't.
  * Shows what the kiosk is displaying RIGHT NOW, so the person can
    see their change take effect without guessing.

Saving writes kiosk_config.cfg. The kiosk watchdog re-reads that file
on its own within a few seconds — nothing else to press.
"""

import json
import os
import re
import socket
import sys
import threading
import tkinter as tk
import urllib.error
import urllib.request

# ── Where things live ──────────────────────────────────────────────
_env_override = os.environ.get("KIOSK_CONFIG_FILE", "").strip()
if _env_override:
    CONFIG_FILE = _env_override
else:
    _candidates = [
        "/home/kiosk/kiosk_config.cfg",
        os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "kiosk_config.cfg"),
    ]
    CONFIG_FILE = next((p for p in _candidates if os.path.isfile(p)), _candidates[0])

LOCK_FILE = "/tmp/bm3-kiosk-setup.lock"
CDP_URL = "http://127.0.0.1:9222/json"
HEALTH_URL = "http://127.0.0.1:8080/api/health"
OFFLINE_PAGE_DEFAULT = "http://127.0.0.1:8080/offline.html"
BROWSER_UA = ("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
              "(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36")

# ── Palette (matches the kiosk's own screensaver styling) ──────────
BG = "#0b0b0f"
PANEL = "#15151b"
KEY_BG = "#242430"
KEY_ACTIVE = "#33333f"
ACCENT = "#d97706"
GREEN = "#22c55e"
RED = "#ef4444"
TEXT = "#f5f5f5"
SUBTEXT = "#9a9aa3"
ENTRY_BG = "#1f1f27"


# ═══════════════════════════════════════════════════════════════════
# Config file read/write — only touches keys it owns, keeps comments
# ═══════════════════════════════════════════════════════════════════
CONFIG_KEYS = ("main_page", "offline_video_page", "auto_boot",
               "setup_pin", "force_software_rendering")


def read_config(path):
    if not os.path.isfile(path):
        return "", {}
    with open(path, "r", encoding="utf-8") as f:
        text = f.read()
    values = {}
    for key in CONFIG_KEYS:
        m = re.search(rf'^{key}="([^"]*)"', text, re.MULTILINE)
        if m:
            values[key] = m.group(1)
            continue
        # Tolerate an unquoted hand-edit, e.g. auto_boot=true
        m = re.search(rf'^{key}=([^\s"#]+)', text, re.MULTILINE)
        if m:
            values[key] = m.group(1)
    return text, values


def write_config(path, text, updates):
    """Replace each key's line in place, or append it. Everything else
    in the file — comments, ordering, unknown keys — is left alone."""
    new_text = text
    for key, value in updates.items():
        line = f'{key}="{value}"'
        quoted = re.compile(rf'^{key}="[^"]*"', re.MULTILINE)
        unquoted = re.compile(rf'^{key}=[^\s"#]*', re.MULTILINE)
        if quoted.search(new_text):
            new_text = quoted.sub(line, new_text, count=1)
        elif unquoted.search(new_text):
            new_text = unquoted.sub(line, new_text, count=1)
        else:
            if new_text and not new_text.endswith("\n"):
                new_text += "\n"
            new_text += line + "\n"

    tmp_path = path + ".tmp"
    parent = os.path.dirname(path) or "."
    os.makedirs(parent, exist_ok=True)
    with open(tmp_path, "w", encoding="utf-8") as f:
        f.write(new_text)
    os.replace(tmp_path, path)   # atomic — the kiosk never reads a half file


# ═══════════════════════════════════════════════════════════════════
# Network helpers
# ═══════════════════════════════════════════════════════════════════
def normalise_url(raw):
    """Be forgiving: 'mysite.com' becomes 'https://mysite.com'."""
    url = raw.strip()
    if not url:
        return url
    if not re.match(r"^[a-zA-Z][a-zA-Z0-9+.-]*://", url):
        url = "https://" + url
    return url


def looks_like_a_url(url):
    if not re.match(r"^(https?|file)://", url):
        return False
    if url.startswith("file://"):
        return len(url) > len("file://")
    host = url.split("://", 1)[1].split("/")[0]
    host = host.split("@")[-1].split(":")[0]
    if not host:
        return False
    # Accept localhost, IP addresses, and anything with a dot in it.
    return bool(host == "localhost"
                or re.match(r"^[0-9.]+$", host)
                or "." in host)


def check_reachable(url, timeout=6):
    """
    Ask the site the same way a browser would.

    Returns (ok, message). ok=True means 'Chrome will very likely be
    able to load this'. We deliberately treat 401/403/404 as reachable:
    the host answered, so it is up, and Chrome may well render it even
    when a plain script gets refused.
    """
    if url.startswith("file://"):
        path = url[len("file://"):]
        if os.path.isfile(path):
            return True, "File found on this machine."
        return False, "That file doesn't exist on this machine."

    req = urllib.request.Request(url, method="GET",
                                 headers={"User-Agent": BROWSER_UA,
                                          "Accept": "*/*"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return True, f"Website answered (status {resp.status})."
    except urllib.error.HTTPError as e:
        # The server replied — it's up, just guarded or missing a page.
        if e.code in (401, 403):
            return True, (f"Website is online but refused an automated check "
                          f"(status {e.code}). The kiosk will still try to show it.")
        if e.code == 404:
            return True, ("Website is online but that page wasn't found (404). "
                          "Double-check the part after the '/'.")
        return True, f"Website answered (status {e.code})."
    except urllib.error.URLError as e:
        reason = getattr(e, "reason", e)
        if isinstance(reason, socket.timeout):
            return False, "The website took too long to answer. Check this kiosk's internet connection."
        if isinstance(reason, socket.gaierror):
            return False, "That web address wasn't found. Check the spelling."
        # Keep it plain: a non-technical person can't act on a raw
        # socket error, so lead with what to do about it.
        return False, ("Couldn't reach that website. Check the address, and "
                       "check that this kiosk is connected to the internet.")
    except socket.timeout:
        return False, "The website took too long to answer. Check this kiosk's internet connection."
    except Exception:                            # noqa: BLE001 - never crash on Save
        return False, ("Couldn't reach that website. Check the address, and "
                       "check that this kiosk is connected to the internet.")


def fetch_json(url, timeout=2):
    try:
        with urllib.request.urlopen(url, timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8", errors="replace"))
    except Exception:                            # noqa: BLE001
        return None


def current_kiosk_url():
    """What is the browser showing right now, according to Chrome itself."""
    tabs = fetch_json(CDP_URL)
    if not isinstance(tabs, list):
        return None
    pages = [t for t in tabs if t.get("type") == "page"]
    if not pages:
        return None
    return pages[0].get("url") or None


def friendly_page_name(url):
    if not url:
        return "—"
    if "offline.html" in url:
        return "BM3 screensaver"
    if "media-player.html" in url:
        return "Offline media player"
    return url


# ═══════════════════════════════════════════════════════════════════
# On-screen keyboard
# ═══════════════════════════════════════════════════════════════════
class OnScreenKeyboard(tk.Frame):
    """Touch keyboard. No physical keyboard needed anywhere in this tool."""

    ROWS = [
        list("1234567890"),
        list("qwertyuiop"),
        list("asdfghjkl") + ["-"],
        list("zxcvbnm") + [".", "_", "~"],
    ]

    def __init__(self, parent, target_entry, on_submit):
        super().__init__(parent, bg=PANEL)
        self.entry = target_entry
        self.on_submit = on_submit
        self.shifted = False
        self.letter_buttons = []
        self._build()

    def _key(self, parent, label, command, width=4, bg=KEY_BG, fg=TEXT, bold=False):
        btn = tk.Button(
            parent, text=label, command=command,
            font=("Helvetica", 15, "bold" if bold else "normal"),
            bg=bg, fg=fg, activebackground=KEY_ACTIVE, activeforeground=TEXT,
            relief="flat", bd=0, width=width, height=2,
            highlightthickness=0, cursor="hand2",
        )
        return btn

    def _build(self):
        for r, row in enumerate(self.ROWS):
            frame = tk.Frame(self, bg=PANEL)
            frame.pack(pady=3)
            for ch in row:
                btn = self._key(frame, ch, lambda c=ch: self.insert_char(c), width=3)
                btn.pack(side="left", padx=3)
                if ch.isalpha():
                    self.letter_buttons.append((btn, ch))

        # Bottom row: shortcuts + editing keys
        bottom = tk.Frame(self, bg=PANEL)
        bottom.pack(pady=(7, 2))

        self._key(bottom, "ABC", self.toggle_shift, width=4).pack(side="left", padx=3)
        self._key(bottom, "https://", lambda: self.insert_char("https://"), width=7).pack(side="left", padx=3)
        self._key(bottom, ".com", lambda: self.insert_char(".com"), width=5).pack(side="left", padx=3)
        self._key(bottom, "/", lambda: self.insert_char("/"), width=3).pack(side="left", padx=3)
        self._key(bottom, ":", lambda: self.insert_char(":"), width=3).pack(side="left", padx=3)
        self._key(bottom, "space", lambda: self.insert_char(" "), width=6).pack(side="left", padx=3)
        self._key(bottom, "⌫", self.backspace, width=4, bold=True).pack(side="left", padx=3)
        self._key(bottom, "Clear", self.clear, width=5).pack(side="left", padx=3)

    # ── Key actions ────────────────────────────────────────────────
    def insert_char(self, ch):
        if len(ch) == 1 and ch.isalpha() and self.shifted:
            ch = ch.upper()
        self.entry.insert(tk.INSERT, ch)
        if self.shifted and len(ch) == 1:
            self.toggle_shift()          # shift applies to one letter

    def backspace(self):
        pos = self.entry.index(tk.INSERT)
        if pos > 0:
            self.entry.delete(pos - 1, pos)

    def clear(self):
        self.entry.delete(0, tk.END)

    def toggle_shift(self):
        self.shifted = not self.shifted
        for btn, ch in self.letter_buttons:
            btn.configure(text=ch.upper() if self.shifted else ch)


# ═══════════════════════════════════════════════════════════════════
# Main setup window
# ═══════════════════════════════════════════════════════════════════
class SetupApp:
    def __init__(self, root):
        self.root = root
        self.raw_text, self.existing = read_config(CONFIG_FILE)
        self.offline_page = self.existing.get("offline_video_page", OFFLINE_PAGE_DEFAULT)
        self.pin = (self.existing.get("setup_pin") or "").strip()

        root.title("BM3 Kiosk Setup")
        root.configure(bg=BG)
        root.resizable(False, False)
        root.attributes("-topmost", True)       # float above the kiosk browser
        root.protocol("WM_DELETE_WINDOW", self.quit_app)

        self._check_result = None               # set by the reachability thread
        self._checking = False

        self.body = tk.Frame(root, bg=BG)
        self.body.pack(fill="both", expand=True)

        if self.pin:
            self._build_pin_gate()
        else:
            self._build_main()

        self._reassert_topmost()

    # ── Optional PIN gate ──────────────────────────────────────────
    def _build_pin_gate(self):
        self._clear_body()
        wrap = tk.Frame(self.body, bg=BG, padx=48, pady=44)
        wrap.pack()
        tk.Label(wrap, text="Enter PIN", font=("Helvetica", 22, "bold"),
                 fg=TEXT, bg=BG).pack()
        tk.Label(wrap, text="Ask BM3 if you don't have it.",
                 font=("Helvetica", 11), fg=SUBTEXT, bg=BG).pack(pady=(4, 20))

        self.pin_display = tk.Label(wrap, text="", font=("Helvetica", 26, "bold"),
                                     fg=ACCENT, bg=ENTRY_BG, width=12, pady=10)
        self.pin_display.pack(pady=(0, 8))
        self.pin_error = tk.Label(wrap, text="", font=("Helvetica", 11),
                                   fg=RED, bg=BG)
        self.pin_error.pack(pady=(0, 12))

        self.pin_entered = ""
        pad = tk.Frame(wrap, bg=BG)
        pad.pack()
        for i, digit in enumerate("123456789"):
            b = tk.Button(pad, text=digit, command=lambda d=digit: self._pin_press(d),
                          font=("Helvetica", 20), bg=KEY_BG, fg=TEXT,
                          activebackground=KEY_ACTIVE, relief="flat", bd=0,
                          width=4, height=2, cursor="hand2")
            b.grid(row=i // 3, column=i % 3, padx=6, pady=6)
        tk.Button(pad, text="⌫", command=self._pin_back, font=("Helvetica", 20),
                  bg=KEY_BG, fg=TEXT, activebackground=KEY_ACTIVE, relief="flat",
                  bd=0, width=4, height=2, cursor="hand2").grid(row=3, column=0, padx=6, pady=6)
        tk.Button(pad, text="0", command=lambda: self._pin_press("0"),
                  font=("Helvetica", 20), bg=KEY_BG, fg=TEXT,
                  activebackground=KEY_ACTIVE, relief="flat", bd=0,
                  width=4, height=2, cursor="hand2").grid(row=3, column=1, padx=6, pady=6)
        tk.Button(pad, text="✓", command=self._pin_submit, font=("Helvetica", 20, "bold"),
                  bg=ACCENT, fg="#1a1200", activebackground="#f59e0b", relief="flat",
                  bd=0, width=4, height=2, cursor="hand2").grid(row=3, column=2, padx=6, pady=6)

        tk.Button(wrap, text="Cancel", command=self.quit_app, font=("Helvetica", 11),
                  bg=BG, fg=SUBTEXT, activebackground=BG, relief="flat", bd=0,
                  cursor="hand2").pack(pady=(18, 0))
        self._center()

    def _pin_press(self, digit):
        if len(self.pin_entered) < 12:
            self.pin_entered += digit
            self.pin_display.configure(text="•" * len(self.pin_entered))

    def _pin_back(self):
        self.pin_entered = self.pin_entered[:-1]
        self.pin_display.configure(text="•" * len(self.pin_entered))

    def _pin_submit(self):
        if self.pin_entered == self.pin:
            self._build_main()
        else:
            self.pin_entered = ""
            self.pin_display.configure(text="")
            self.pin_error.configure(text="That PIN wasn't right. Try again.")

    # ── Main settings screen ───────────────────────────────────────
    def _clear_body(self):
        for child in self.body.winfo_children():
            child.destroy()

    def _build_main(self):
        self._clear_body()
        outer = tk.Frame(self.body, bg=BG, padx=30, pady=24)
        outer.pack(fill="both", expand=True)

        # Header
        tk.Label(outer, text="BM3 Kiosk Setup", font=("Helvetica", 22, "bold"),
                 fg=TEXT, bg=BG).pack(anchor="w")
        tk.Label(outer, text="Type the website this kiosk should show, then press Save.",
                 font=("Helvetica", 12), fg=SUBTEXT, bg=BG).pack(anchor="w", pady=(3, 0))

        # ── Live status strip ──────────────────────────────────────
        status_panel = tk.Frame(outer, bg=PANEL, padx=16, pady=12)
        status_panel.pack(fill="x", pady=(16, 0))
        tk.Label(status_panel, text="ON SCREEN RIGHT NOW",
                 font=("Helvetica", 8, "bold"), fg=SUBTEXT, bg=PANEL).pack(anchor="w")
        live_row = tk.Frame(status_panel, bg=PANEL)
        live_row.pack(anchor="w", fill="x", pady=(4, 0))
        self.live_dot = tk.Canvas(live_row, width=11, height=11, bg=PANEL,
                                   highlightthickness=0)
        self.live_dot.pack(side="left", pady=(4, 0))
        self.live_label = tk.Label(live_row, text="Checking…", font=("Helvetica", 12, "bold"),
                                    fg=TEXT, bg=PANEL, anchor="w", justify="left",
                                    wraplength=620)
        self.live_label.pack(side="left", padx=(9, 0))

        # ── URL field ──────────────────────────────────────────────
        tk.Label(outer, text="Website address", font=("Helvetica", 13, "bold"),
                 fg=TEXT, bg=BG).pack(anchor="w", pady=(20, 6))
        self.url_var = tk.StringVar(value=self.existing.get("main_page", ""))
        self.url_entry = tk.Entry(
            outer, textvariable=self.url_var, font=("Helvetica", 16),
            bg=ENTRY_BG, fg=TEXT, insertbackground=TEXT, relief="flat",
            highlightthickness=2, highlightbackground="#2a2a33",
            highlightcolor=ACCENT,
        )
        self.url_entry.pack(fill="x", ipady=11)
        self.url_entry.bind("<Return>", lambda _e: self.on_save())
        tk.Label(outer, text="Example:  https://your-event-site.com/display",
                 font=("Helvetica", 10), fg=SUBTEXT, bg=BG).pack(anchor="w", pady=(5, 0))

        # ── Auto-Boot toggle ───────────────────────────────────────
        toggle_wrap = tk.Frame(outer, bg=BG)
        toggle_wrap.pack(fill="x", pady=(18, 0))
        auto_on = (self.existing.get("auto_boot", "true").strip().lower() == "true")
        self.auto_boot_var = tk.BooleanVar(value=auto_on)
        self.toggle_canvas = tk.Canvas(toggle_wrap, width=68, height=36, bg=BG,
                                        highlightthickness=0, cursor="hand2")
        self.toggle_canvas.pack(side="left")
        self.toggle_canvas.bind("<Button-1>", self._flip_toggle)
        label_box = tk.Frame(toggle_wrap, bg=BG)
        label_box.pack(side="left", padx=(14, 0))
        tk.Label(label_box, text="Show this website on the kiosk",
                 font=("Helvetica", 13, "bold"), fg=TEXT, bg=BG).pack(anchor="w")
        self.toggle_hint = tk.Label(label_box, text="", font=("Helvetica", 10),
                                     fg=SUBTEXT, bg=BG, justify="left")
        self.toggle_hint.pack(anchor="w")
        self._draw_toggle()

        # ── Result message ─────────────────────────────────────────
        self.status_label = tk.Label(outer, text="", font=("Helvetica", 12),
                                      bg=BG, fg=SUBTEXT, wraplength=660,
                                      justify="left", anchor="w")
        self.status_label.pack(fill="x", pady=(14, 0))

        # ── Buttons ────────────────────────────────────────────────
        btn_row = tk.Frame(outer, bg=BG)
        btn_row.pack(fill="x", pady=(14, 0))
        self.save_btn = tk.Button(
            btn_row, text="Save", command=self.on_save,
            font=("Helvetica", 16, "bold"), bg=ACCENT, fg="#1a1200",
            activebackground="#f59e0b", activeforeground="#1a1200",
            relief="flat", bd=0, padx=40, pady=13, cursor="hand2",
        )
        self.save_btn.pack(side="left")
        tk.Button(btn_row, text="Close", command=self.quit_app,
                  font=("Helvetica", 13), bg=KEY_BG, fg=TEXT,
                  activebackground=KEY_ACTIVE, activeforeground=TEXT,
                  relief="flat", bd=0, padx=26, pady=13,
                  cursor="hand2").pack(side="right")

        # ── On-screen keyboard ─────────────────────────────────────
        kb_panel = tk.Frame(outer, bg=PANEL, padx=10, pady=10)
        kb_panel.pack(fill="x", pady=(18, 0))
        self.keyboard = OnScreenKeyboard(kb_panel, self.url_entry, self.on_save)
        self.keyboard.pack()

        if not os.path.isfile(CONFIG_FILE):
            self._set_status(f"No settings file yet — it will be created when you "
                             f"press Save.", SUBTEXT)

        self.url_entry.focus_set()
        self._center()
        self._refresh_live_status()
        self._poll_check_result()

    # ── Toggle drawing ─────────────────────────────────────────────
    def _draw_toggle(self):
        c = self.toggle_canvas
        c.delete("all")
        on = self.auto_boot_var.get()
        track = GREEN if on else "#3a3a44"
        c.create_oval(1, 3, 33, 34, fill=track, outline="")
        c.create_oval(34, 3, 66, 34, fill=track, outline="")
        c.create_rectangle(17, 3, 51, 34, fill=track, outline="")
        knob_x = 50 if on else 17
        c.create_oval(knob_x - 15, 4, knob_x + 15, 33, fill="#ffffff", outline="")
        if on:
            self.toggle_hint.configure(text="On — the kiosk shows the website above.")
        else:
            self.toggle_hint.configure(
                text="Off — the kiosk shows the BM3 screensaver instead.\n"
                     "Your website address is saved for next time.")

    def _flip_toggle(self, _event=None):
        self.auto_boot_var.set(not self.auto_boot_var.get())
        self._draw_toggle()

    # ── Live status ────────────────────────────────────────────────
    def _refresh_live_status(self):
        url = current_kiosk_url()
        server_ok = fetch_json(HEALTH_URL) is not None
        self.live_dot.delete("all")

        if url:
            colour = GREEN
            text = friendly_page_name(url)
        elif server_ok:
            colour = ACCENT
            text = "Kiosk display is starting up…"
        else:
            colour = RED
            text = "Can't read the kiosk display yet."
        self.live_dot.create_oval(1, 1, 10, 10, fill=colour, outline="")
        self.live_label.configure(text=text)
        self.root.after(3000, self._refresh_live_status)

    def _reassert_topmost(self):
        try:
            self.root.attributes("-topmost", True)
        except tk.TclError:
            pass
        self.root.after(4000, self._reassert_topmost)

    # ── Helpers ────────────────────────────────────────────────────
    def _set_status(self, message, colour):
        self.status_label.configure(text=message, fg=colour)

    def _center(self):
        self.root.update_idletasks()
        w = self.root.winfo_width()
        h = self.root.winfo_height()
        sw = self.root.winfo_screenwidth()
        sh = self.root.winfo_screenheight()
        x = max(0, (sw - w) // 2)
        y = max(0, (sh - h) // 3)
        self.root.geometry(f"+{x}+{y}")

    # ── Save ───────────────────────────────────────────────────────
    def on_save(self):
        if self._checking:
            return
        raw = self.url_var.get()
        auto_boot = self.auto_boot_var.get()

        if not raw.strip():
            if auto_boot:
                self._set_status("Type a website address first, or switch the "
                                 "toggle off to show the screensaver.", RED)
                return
            # No URL but toggle off is a valid "park this kiosk" state.
            self._commit(None, auto_boot,
                         "Saved. The kiosk will show the BM3 screensaver.")
            return

        url = normalise_url(raw)
        self.url_var.set(url)

        if not looks_like_a_url(url):
            self._set_status("That doesn't look like a website address. It should "
                             "look like  your-site.com  or  https://your-site.com", RED)
            return

        # Check reachability in the background so the window never freezes.
        self._checking = True
        self.save_btn.configure(text="Checking…", state="disabled")
        self._set_status("Checking that the website answers…", SUBTEXT)
        self._pending = (url, auto_boot)
        threading.Thread(target=self._run_check, args=(url,), daemon=True).start()

    def _run_check(self, url):
        ok, message = check_reachable(url)
        self._check_result = (ok, message)

    def _poll_check_result(self):
        if self._check_result is not None:
            ok, message = self._check_result
            self._check_result = None
            self._checking = False
            self.save_btn.configure(text="Save", state="normal")
            url, auto_boot = self._pending
            if ok:
                self._commit(url, auto_boot, f"Saved — {message} "
                                             f"The kiosk will switch over in a few seconds.")
            else:
                # Still let them save deliberately — the venue's network may
                # be the problem, not the address.
                self._commit(url, auto_boot,
                             f"Saved, but: {message}  Until it answers, the "
                             f"kiosk will keep showing the BM3 screensaver.",
                             warn=True)
        self.root.after(250, self._poll_check_result)

    def _commit(self, url, auto_boot, message, warn=False):
        updates = {
            "offline_video_page": self.offline_page or OFFLINE_PAGE_DEFAULT,
            "auto_boot": "true" if auto_boot else "false",
        }
        if url:
            updates["main_page"] = url
        try:
            write_config(CONFIG_FILE, self.raw_text, updates)
            self.raw_text, self.existing = read_config(CONFIG_FILE)
        except OSError as e:
            self._set_status(f"Couldn't save the settings: {e}", RED)
            return
        if not auto_boot:
            message += "  (The toggle is off, so the screensaver stays on screen.)"
        self._set_status(message, ACCENT if warn else GREEN)

    # ── Exit ───────────────────────────────────────────────────────
    def quit_app(self):
        release_lock()
        self.root.destroy()


# ═══════════════════════════════════════════════════════════════════
# Single-instance lock
# ═══════════════════════════════════════════════════════════════════
def acquire_lock():
    if os.path.exists(LOCK_FILE):
        try:
            with open(LOCK_FILE) as f:
                pid = int(f.read().strip())
            os.kill(pid, 0)
            return False          # a live setup window already exists
        except (ValueError, OSError):
            pass                  # stale lock, take it over
    try:
        with open(LOCK_FILE, "w") as f:
            f.write(str(os.getpid()))
    except OSError:
        pass
    return True


def release_lock():
    try:
        with open(LOCK_FILE) as f:
            if int(f.read().strip()) == os.getpid():
                os.unlink(LOCK_FILE)
    except (ValueError, OSError):
        pass


def main():
    if not acquire_lock():
        return 0
    try:
        root = tk.Tk()
        SetupApp(root)
        root.mainloop()
    finally:
        release_lock()
    return 0


if __name__ == "__main__":
    sys.exit(main())
