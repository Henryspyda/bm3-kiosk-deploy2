# BM3 Kiosk v7

Digital-signage kiosk: a Linux box that boots straight into a full-screen
browser showing a client's website, with a branded screensaver whenever
that website can't be shown.

**v7's headline change:** the client can now set the website themselves,
from the kiosk itself, with no keyboard, no mouse, and no terminal.

---

## Install on a brand-new Ubuntu machine

Copy the `bm3-kiosk-v7` folder (or its `.zip`) onto the machine — Desktop,
Downloads, home folder, anywhere — then:

```bash
sudo bash bm3-kiosk-bootstrap.sh
sudo reboot
```

That one command finds the folder itself (unzipping it if needed), installs
Chrome and the other prerequisites, creates the `kiosk` user, sets the
machine to log into it automatically on a classic Xorg session, stops the
desktop from ever blanking or locking, and then runs `install.sh`.

Every system file it edits is backed up first as
`<file>.bm3-kiosk-backup-<timestamp>`. It only touches the `kiosk` account
and its own files, and it is safe to run more than once.

## Install where a kiosk user already exists

```bash
cd bm3-kiosk-v7
sudo bash install.sh
sudo reboot
```

---

## How the client sets the website

**Tap the top-left corner of the kiosk screen 5 times.**

The setup screen opens on top of the browser. From the 3rd tap a small
countdown appears in the corner, so someone who knows the gesture can see
it working; anyone who doesn't will never see anything.

The setup screen has:

- a **Website address** box, with its own on-screen keyboard (including
  `https://`, `.com`, `/` and `:` shortcut keys) — no physical keyboard
  needed anywhere in the flow;
- a **Show this website on the kiosk** toggle — on shows the website, off
  parks the kiosk on the BM3 screensaver while keeping the saved address;
- an **On screen right now** strip showing what the kiosk is actually
  displaying at this moment, so the client can watch their change take
  effect instead of guessing;
- a **Save** button that first checks the website actually answers, and
  says so in plain English if it doesn't.

The browser is never closed or interrupted — the setup screen simply floats
above it. The kiosk picks up a saved change within a few seconds.

Technicians with a keyboard and mouse can also use the **BM3 Kiosk Setup**
desktop icon. It opens the same screen.

### Locking the setup screen (optional)

Setup opens with no PIN by default. To require one, set it in
`/home/kiosk/kiosk_config.cfg`:

```ini
setup_pin="2580"
```

An on-screen number pad then appears before the settings. Leave it empty
for no PIN.

---

## Config reference

`/home/kiosk/kiosk_config.cfg` — you normally never edit this by hand.

| Key | What it does |
|---|---|
| `main_page` | The website the kiosk displays. |
| `offline_video_page` | What to show when `main_page` can't be displayed. Default is the BM3 screensaver (`offline.html`); use `media-player.html` to loop videos/images from `kiosk-shell/media/`. |
| `auto_boot` | `true` shows `main_page`; `false` parks on the screensaver without losing the saved address. |
| `setup_pin` | Empty for no PIN, or digits to lock the setup screen. |
| `force_software_rendering` | Leave `false`. Set `true` only on hardware that shows a blank page with working audio (an old Intel GPU bug) — it fixes that but makes video much heavier on the CPU. |

Examples:

```ini
# Live website, screensaver as fallback
main_page="https://your-event-site.com/display"
offline_video_page="http://127.0.0.1:8080/offline.html"

# Website hosted on this machine
main_page="http://localhost/wordpress"

# Offline video loop only (put files in kiosk-shell/media/)
main_page="http://127.0.0.1:8080/media-player.html"
```

---

## What changed from v6, and why

v6 was audited before release and had a set of failures that would each
have surfaced at a live customer event. All are fixed here.

**The setup feature was unreachable.** v6 put the settings on a desktop
icon. A kiosk runs a full-screen browser with no desktop, no taskbar and no
title bar, so the icon could never be seen or clicked — and on a touch-only
kiosk there was no way to type a URL at all. v7 replaces this with the
corner-tap hotspot and an on-screen keyboard.

**The kiosk could silently never start.** v6's service file hardcoded
`XAUTHORITY=/home/kiosk/.Xauthority`, a file modern Ubuntu's login manager
does not create. Chrome could not open the display, so the machine sat on a
plain desktop while `systemctl status` reported "running". v7 discovers the
real X authority path at runtime and waits for the display to accept clients
before launching.

**The screen blanked mid-event and locked.** v6 relied on `xset`, which a
GNOME session overrides. Kiosks would blank after about five minutes and
come back to a lock screen asking for a password the account didn't have.
v7 installs a system dconf policy that disables idle, blanking, sleep and
locking outright.

**"Saved" was not true.** v6 only checked that a URL started with `https://`,
then always reported success. A typo produced a black screen with no
explanation. v7 actually contacts the website and reports what happened.

**The screensaver never appeared.** v6 defaulted both the main and fallback
pages to the media player, which shows a black "No media files" screen
unless media has been added. The page that shows the BM3 animation was
referenced nowhere. v7 defaults the fallback to it, and `install.sh`
corrects existing v6 configs.

**Valid websites were rejected forever.** v6 pasted the port into the
hostname and then always probed port 443, so `http://` sites, custom ports
and bare IPs were permanently "unreachable". Its health check also used a
bare `curl` with no browser User-Agent, so any Cloudflare/Wix/Squarespace
site returned 403 and was vetoed even though Chrome could render it fine.
v7 probes the real port and treats any HTTP answer as "host is up".

**Venue guest WiFi killed it.** v6 refused to display anything when it
detected a captive portal, so the kiosk sat blank all day with no URL bar to
accept the terms. v7 logs it and loads the page anyway, so the portal
appears on screen where someone can accept it.

**The client got logged out of their own site nightly.** v6's 4am restart
deleted the whole browser profile. v7 reloads the page and keeps the session.

**A page titled "Error 404" rebooted the display every 5 seconds.** v6
matched the regex `Error|Crash|Aw, Snap!` against every window title on the
display. v7 checks Chrome's debug port and only its real crash window.

**The log grew forever.** v6 wrote to `/var/log/kiosk.log`, which its own
systemd sandbox made un-rotatable, and re-ran `wc -l` over the whole file on
every log line. The log now lives under `/home/kiosk`.

**The offline media player froze on its first frame.** It drove transitions
with `requestAnimationFrame`, which Chrome doesn't run in background tabs —
and the kiosk deliberately loads every page as a background tab first. Fixed,
with a stuck-transition watchdog behind it.

Also fixed: recovery no longer blocks the control loop for up to two minutes
(so a saved change is picked up promptly and `systemctl stop` doesn't hang);
polling backs off to 30s once healthy instead of hitting the client's site
~17,000 times a day; a busy port 8080 no longer causes a permanent visible
restart loop; hand-edited unquoted config values are parsed correctly;
`--disable-gpu` is now opt-in rather than forced on every machine; the
memory cap was raised from 2G; the `video`/`audio` group grant now applies
to a kiosk user created by hand; and GNOME's first-run wizard and crash
dialogs are suppressed.

---

## Checks and troubleshooting

```bash
sudo systemctl status kiosk
tail -f /home/kiosk/kiosk.log

curl http://127.0.0.1:8080/api/health     # local kiosk server
curl http://127.0.0.1:9222/json           # what the browser has open
curl http://127.0.0.1:8080/api/media      # media files detected
```

| Symptom | Where to look |
|---|---|
| Plain Ubuntu desktop, no kiosk | `tail /home/kiosk/kiosk.log` — look for the X authority and display lines near the top |
| Screensaver instead of the website | Same log — the `CONN_STATUS` value says whether it was DNS, the port, or no HTTP answer |
| Corner taps do nothing | `pgrep -af kiosk-hotspot` — it loads with the desktop session, so it needs a login (a reboot) after install |
| Setup screen won't open | `python3 -c "import tkinter"` — if that fails, `sudo apt-get install python3-tk` |
| Black screen, audio plays | Set `force_software_rendering="true"` in the config |

---

## Upgrading a v6 kiosk

Run `sudo bash install.sh` from the v7 folder. It keeps the existing
config, adds the new keys, corrects a fallback page still pointing at the
empty media player, retires the old v6 script, and installs the new service.
The hotspot appears after the next login, so reboot when convenient.
