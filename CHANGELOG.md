# Changelog

## v7.0.0

The client-facing setup feature from v6 could not be reached on a real
kiosk. A pre-release audit found that plus a set of faults that would each
have surfaced at a live customer event. This release fixes all of them.

### The headline problem

**v6's setup feature was unreachable.** It lived on an icon on the Linux
desktop. A kiosk runs a full-screen browser with no desktop, no taskbar and
no title bar, so the icon could never be seen or clicked — and on a
touch-only kiosk there was no way to type a URL at all.

**v7** puts the settings inside the kiosk. Five taps on a hidden corner
target open a settings window that floats above the browser, with its own
on-screen keyboard. The browser is never closed, so nothing flickers and the
watchdog has nothing to react to.

### Added

- `kiosk-hotspot.py` — invisible, always-on-top corner target. Five taps
  within four seconds open the setup screen; a countdown appears from the
  third tap.
- On-screen keyboard in the setup screen, with `https://`, `.com`, `/` and
  `:` shortcut keys. No physical keyboard needed anywhere in the flow.
- Live "on screen right now" strip in the setup screen, read from Chrome's
  debug port, so the client can watch their change take effect.
- Real reachability check on Save, reported in plain English.
- Optional PIN lock on the setup screen (`setup_pin`, off by default).
- `force_software_rendering` config option, replacing v6's blanket
  `--disable-gpu`.
- `/home/kiosk/.bm3-kiosk-version` marker so a fleet tool can audit what is
  actually deployed.
- `bm3-kiosk-remote-update.sh`, `bm3-kiosk-rollback.sh`,
  `bm3-kiosk-status.sh` for MeshCentral fleet management.

### Fixed

- **Kiosk could silently never start.** The service unit hardcoded
  `XAUTHORITY=/home/kiosk/.Xauthority`, which modern GDM3 does not create.
  Chrome could not open the display, so the machine sat on a plain desktop
  while `systemctl status` reported "running". The path is now discovered at
  runtime and the kiosk waits for the display to accept connections.
- **Screen blanked mid-event and locked.** `xset` alone cannot hold a GNOME
  session; kiosks blanked after ~5 minutes and returned to a lock screen
  demanding a password the account did not have. Provisioning now installs a
  system dconf policy disabling idle, blanking, sleep and locking.
- **"Saved" was not true.** v6 only checked that a URL started with
  `https://`. A typo produced a black screen with no explanation.
- **The BM3 screensaver never appeared.** Both the main and fallback pages
  defaulted to the media player, which shows a black "No media files" screen
  unless media is added. `offline.html` — the page with the BM3 animation —
  was referenced nowhere. It is now the default fallback, and `install.sh`
  corrects existing v6 configs.
- **Valid websites rejected forever.** The health check pasted the port into
  the hostname then always probed 443, so `http://` sites, custom ports and
  bare IPs were permanently "unreachable". It also used a bare `curl` with no
  browser User-Agent, so Cloudflare/Wix/Squarespace sites returned 403 and
  were vetoed even though Chrome rendered them fine. Now probes the real port
  and treats any HTTP answer as "host is up".
- **Venue guest WiFi killed it.** v6 refused to display anything when it
  detected a captive portal. Now advisory only — the portal loads on screen
  where someone can accept the terms.
- **Clients logged out of their own site overnight.** The 4am restart deleted
  the Chrome profile. It now reloads the page and keeps the session, and the
  profile moved off tmpfs.
- **A page titled "Error 404" rebooted the display every 5 seconds.** Crash
  detection matched `Error|Crash|Aw, Snap!` against every window title on the
  display. Now scoped to Chrome and its real crash window.
- **Offline media player froze on its first frame.** It drove transitions
  with `requestAnimationFrame`, which Chrome does not run in background tabs
  — and the kiosk deliberately loads every page as a background tab first.
  Replaced, with a stuck-transition watchdog behind it.
- **Log grew without bound.** `/var/log/kiosk.log` was un-rotatable under the
  unit's own sandbox, and `wc -l` ran over the whole file on every log line.
  Moved to `/home/kiosk/kiosk.log` and checked far less often.
- **Recovery blocked the control loop** for up to two minutes, so saved
  changes were ignored and `systemctl stop` hung. Now a deadline check.
- **A busy port 8080 caused a permanent visible restart loop** — the server
  starter called `exit` from inside the main loop.
- **Hand-edited config values were misread.** `cut -d'"' -f2` returned the
  whole line when a technician typed `auto_boot=true` without quotes,
  silently disabling Auto-Boot.
- **`install.sh` left the display black on a remote install.** It stopped the
  service and never started it. It now restores the previous state — this
  matters for MeshCentral pushes.
- LightDM auto-login omitted the session type and was never backed up.
- `usermod -aG video,audio` was skipped whenever the `kiosk` user already
  existed — including the path the old docs told technicians to use.
- GNOME first-run wizard and apport crash dialogs could appear over the
  signage on first boot.
- Polling backed off: the client's website is no longer contacted ~17,000
  times a day once healthy.
- Memory ceiling raised from 2 GB, and `MemoryHigh` throttling removed.

### Known limitations

Not yet validated on physical BM3 kiosk hardware. Three items can only be
confirmed there: that the corner target is genuinely invisible on the real
display (it relies on compositor transparency), that auto-login behaves on
the exact Ubuntu build shipped, and that the Chrome download completes on a
venue network. Pilot on one kiosk before a wider rollout.

## v6

No-iframe architecture using Chrome DevTools Protocol tab swapping. Added a
desktop-icon settings tool (superseded — see above).
