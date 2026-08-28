#!/bin/bash
# ═══════════════════════════════════════════════════════════════════
# bm3-kiosk-bootstrap.sh — One command, blank Ubuntu box to live kiosk.
#
# Usage:
#   1. Get the bm3-kiosk-v7 folder (or its .zip) onto the machine any
#      way you like — USB stick, scp, browser download. It can sit
#      anywhere reasonable: Desktop, Downloads, home folder.
#   2. sudo bash bm3-kiosk-bootstrap.sh
#   3. sudo reboot
#
# What it does that install.sh alone does not:
#   - Finds the bm3-kiosk-v7 folder itself (unzipping it if needed).
#   - Installs Chrome and everything else a fresh Ubuntu lacks.
#   - Creates the dedicated "kiosk" user.
#   - Makes the machine log straight into that user with no login
#     screen, on a classic Xorg session.
#   - Stops the desktop from ever blanking, locking, sleeping, or
#     showing setup wizards and notification popups over the signage.
#     (v6 skipped this: kiosks would blank ~5 minutes into an event and
#     come back to a lock screen asking for a password nobody had.)
#   - Then runs install.sh, so there is exactly one place that knows
#     how to lay out the kiosk files.
#
# Safe by design:
#   - Every system file it edits is backed up first as
#     <file>.bm3-kiosk-backup-<timestamp>.
#   - It only ever touches the "kiosk" account and its own files.
#   - Re-running it is fine; every step skips cleanly if already done.
# ═══════════════════════════════════════════════════════════════════

set -e

echo ""
echo "═══════════════════════════════════════════"
echo " BM3 Kiosk v7 — Fresh Ubuntu Bootstrap"
echo "═══════════════════════════════════════════"

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: run with sudo → sudo bash bm3-kiosk-bootstrap.sh"
    exit 1
fi

TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
KIOSK_HOME="/home/kiosk"

backup_once() {
    local f="$1"
    if [ -f "$f" ] && ! ls "${f}".bm3-kiosk-backup-* >/dev/null 2>&1; then
        cp -a "$f" "${f}.bm3-kiosk-backup-${TIMESTAMP}"
        echo "  (backed up $(basename "$f") → $(basename "$f").bm3-kiosk-backup-${TIMESTAMP})"
    fi
}

# ── 1. Locate the package ──────────────────────────────────────────
echo ""
echo "1/7  Locating the bm3-kiosk-v7 package..."

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

is_valid_package_dir() {
    [ -f "$1/install.sh" ] && [ -f "$1/kiosk_config.cfg" ] && [ -d "$1/kiosk-shell" ] \
        && [ -f "$1/start-kiosk-v7.sh" ]
}

find_package_dir() {
    local candidates=("$SELF_DIR" "$SELF_DIR/bm3-kiosk-v7")
    local base
    for base in "$HOME" "$HOME/Desktop" "$HOME/Downloads" "/root" "/opt" "/tmp"; do
        candidates+=("$base/bm3-kiosk-v7")
    done
    if [ -n "$SUDO_USER" ]; then
        local sudo_home
        sudo_home="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
        if [ -n "$sudo_home" ]; then
            candidates+=(
                "$sudo_home/bm3-kiosk-v7"
                "$sudo_home/Desktop/bm3-kiosk-v7"
                "$sudo_home/Downloads/bm3-kiosk-v7"
            )
        fi
    fi
    local c
    for c in "${candidates[@]}"; do
        if is_valid_package_dir "$c"; then echo "$c"; return 0; fi
    done
    local found
    found="$(find "$HOME" /root /home /opt /tmp /media /mnt -maxdepth 6 \
                  -type f -name "start-kiosk-v7.sh" 2>/dev/null | head -1)"
    if [ -n "$found" ]; then dirname "$found"; return 0; fi
    return 1
}

maybe_unzip_package() {
    local zip_path search_roots=("$HOME" /root "$HOME/Desktop" "$HOME/Downloads" /opt /tmp)
    if [ -n "$SUDO_USER" ]; then
        local sudo_home
        sudo_home="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
        [ -n "$sudo_home" ] && search_roots+=("$sudo_home" "$sudo_home/Desktop" "$sudo_home/Downloads")
    fi
    zip_path="$(find "${search_roots[@]}" -maxdepth 3 -type f \
                     -iname "*bm3-kiosk-v7*.zip" 2>/dev/null | head -1)"
    if [ -n "$zip_path" ]; then
        echo "  Found $(basename "$zip_path") — extracting..."
        command -v unzip >/dev/null 2>&1 || apt-get install -y unzip >/dev/null 2>&1
        unzip -o -q "$zip_path" -d "$(dirname "$zip_path")"
    fi
}

PACKAGE_DIR="$(find_package_dir || true)"
if [ -z "$PACKAGE_DIR" ]; then
    maybe_unzip_package
    PACKAGE_DIR="$(find_package_dir || true)"
fi
if [ -z "$PACKAGE_DIR" ]; then
    echo ""
    echo "ERROR: Couldn't find the bm3-kiosk-v7 folder (checked Desktop,"
    echo "  Downloads, home directories, /opt, /tmp). Copy the folder or"
    echo "  its .zip onto this machine and re-run, or install manually:"
    echo "    cd /path/to/bm3-kiosk-v7 && sudo bash install.sh"
    exit 1
fi
echo "  → Found: $PACKAGE_DIR"

# ── 2. Prerequisites ───────────────────────────────────────────────
echo ""
echo "2/7  Installing prerequisites (this can take a minute)..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
# xdotool + x11-xserver-utils: used to detect a crashed browser and to
# stop the screen blanking. unclutter: hides the mouse pointer.
# python3-tk: the setup screen. dconf-cli: desktop lock-down below.
apt-get install -y -qq \
    curl wget gnupg ca-certificates unzip \
    python3 python3-tk \
    unclutter xdotool x11-xserver-utils \
    dconf-cli \
    >/dev/null
echo "  → Base packages installed"

if command -v google-chrome >/dev/null 2>&1 || command -v google-chrome-stable >/dev/null 2>&1; then
    echo "  → Google Chrome already installed"
else
    echo "  → Installing Google Chrome..."
    install -d -m 0755 /usr/share/keyrings
    if wget -q -O - https://dl.google.com/linux/linux_signing_key.pub \
        | gpg --dearmor -o /usr/share/keyrings/google-chrome.gpg 2>/dev/null; then
        echo "deb [arch=amd64 signed-by=/usr/share/keyrings/google-chrome.gpg] http://dl.google.com/linux/chrome/deb/ stable main" \
            > /etc/apt/sources.list.d/google-chrome.list
        apt-get update -qq
        if apt-get install -y -qq google-chrome-stable >/dev/null; then
            echo "  → Google Chrome installed"
        else
            echo "  ⚠ Chrome install failed — trying Chromium instead"
            apt-get install -y -qq chromium-browser >/dev/null 2>&1 \
                || echo "  ⚠ Install a browser manually, then re-run this script"
        fi
    else
        echo "  ⚠ Could not reach Google's servers. Check the internet"
        echo "    connection, or install Chrome manually and re-run."
    fi
fi

# ── 3. The kiosk user ──────────────────────────────────────────────
echo ""
echo "3/7  Setting up the 'kiosk' user..."
if id "kiosk" >/dev/null 2>&1; then
    echo "  → 'kiosk' user already exists"
else
    useradd -m -s /bin/bash kiosk
    echo "  → Created user 'kiosk' (no password — it signs in automatically)"
fi
# v6 had this inside the else branch, so a kiosk user created by hand —
# exactly what the old install.sh told technicians to do — never got
# video or audio group access.
usermod -a -G video,audio,plugdev kiosk 2>/dev/null || true
echo "  → Group access: video, audio, plugdev"

# ── 4. Auto-login ──────────────────────────────────────────────────
echo ""
echo "4/7  Configuring auto-login for 'kiosk'..."

configure_gdm3() {
    local conf="/etc/gdm3/custom.conf"
    backup_once "$conf"
    python3 - "$conf" << 'PYEOF'
import re, sys

def ensure(text, section, key, value):
    """Set key=value under [section], preserving everything else.
    Handles a missing section, a commented-out key, and a file with no
    trailing newline. Idempotent."""
    hdr = re.compile(rf'^\[{re.escape(section)}\][ \t]*\r?\n?', re.IGNORECASE | re.MULTILINE)
    m = hdr.search(text)
    if not m:
        if text and not text.endswith("\n"):
            text += "\n"
        return text + f"\n[{section}]\n{key}={value}\n"

    start = m.end()
    if not m.group(0).endswith("\n"):
        text = text[:start] + "\n" + text[start:]
        start += 1

    nxt = re.compile(r'^\[[^\]]+\][ \t]*\r?$', re.MULTILINE).search(text, start)
    end = nxt.start() if nxt else len(text)
    body = text[start:end]

    key_re = re.compile(rf'^[ \t]*#?[ \t]*{re.escape(key)}[ \t]*=.*$', re.MULTILINE)
    if key_re.search(body):
        body = key_re.sub(f'{key}={value}', body, count=1)
    else:
        if body and not body.endswith("\n"):
            body += "\n"
        body += f"{key}={value}\n"
    return text[:start] + body + text[end:]

path = sys.argv[1]
with open(path) as f:
    text = f.read()
text = ensure(text, "daemon", "AutomaticLoginEnable", "true")
text = ensure(text, "daemon", "AutomaticLogin", "kiosk")
# This stack is X11: xset, xdotool, unclutter and the always-on-top
# setup window all assume Xorg. Ubuntu defaults to Wayland.
text = ensure(text, "daemon", "WaylandEnable", "false")
with open(path, "w") as f:
    f.write(text)
PYEOF
    echo "  → GDM3: auto-login as 'kiosk', Xorg session forced"
}

configure_lightdm() {
    mkdir -p /etc/lightdm/lightdm.conf.d
    local conf="/etc/lightdm/lightdm.conf.d/60-bm3-kiosk-autologin.conf"
    backup_once "$conf"     # v6 never backed up this path
    # Pick an Xorg session that actually exists on this box.
    local session=""
    local s
    for s in ubuntu-xorg ubuntu xfce lxde mate openbox; do
        if [ -f "/usr/share/xsessions/${s}.desktop" ]; then session="$s"; break; fi
    done
    {
        echo "[Seat:*]"
        echo "autologin-user=kiosk"
        echo "autologin-user-timeout=0"
        # v6 omitted the session type entirely, so a LightDM box could
        # auto-login straight into Wayland where DISPLAY=:0 doesn't exist.
        [ -n "$session" ] && echo "autologin-session=${session}"
        [ -n "$session" ] && echo "user-session=${session}"
    } > "$conf"
    if [ -n "$session" ]; then
        echo "  → LightDM: auto-login as 'kiosk', session '${session}'"
    else
        echo "  → LightDM: auto-login as 'kiosk'"
        echo "  ⚠ No Xorg session found in /usr/share/xsessions — verify manually"
    fi
}

if [ -f /etc/gdm3/custom.conf ]; then
    configure_gdm3
elif command -v lightdm >/dev/null 2>&1 || [ -d /etc/lightdm ]; then
    configure_lightdm
else
    echo "  ⚠ No supported display manager found (checked GDM3, LightDM)."
    echo "    Set up auto-login for the 'kiosk' user manually, then reboot."
fi

# ── 5. Stop the desktop interfering with the signage ───────────────
echo ""
echo "5/7  Locking down screen blanking, sleep, and popups..."
# This is the fix for the single worst v6 field failure: xset alone
# cannot hold a GNOME session — the desktop re-applies its own idle and
# lock settings, so kiosks blanked mid-event and came back to a lock
# screen for an account with no password. A system dconf database
# applies these without needing a live session to write into.
mkdir -p /etc/dconf/profile /etc/dconf/db/local.d

if [ ! -f /etc/dconf/profile/user ]; then
    printf 'user-db:user\nsystem-db:local\n' > /etc/dconf/profile/user
    echo "  → Created /etc/dconf/profile/user"
else
    backup_once /etc/dconf/profile/user
    grep -q '^system-db:local$' /etc/dconf/profile/user \
        || echo 'system-db:local' >> /etc/dconf/profile/user
fi

cat > /etc/dconf/db/local.d/00-bm3-kiosk << 'EOF'
# BM3 Kiosk — keep the display awake and free of interruptions.
[org/gnome/desktop/session]
idle-delay=uint32 0

[org/gnome/desktop/screensaver]
lock-enabled=false
idle-activation-enabled=false

[org/gnome/settings-daemon/plugins/power]
sleep-inactive-ac-type='nothing'
sleep-inactive-battery-type='nothing'
idle-dim=false

[org/gnome/desktop/notifications]
show-banners=false
show-in-lock-screen=false

[org/gnome/desktop/interface]
enable-animations=false

[com/ubuntu/update-notifier]
no-show-notifications=true
EOF
dconf update 2>/dev/null && echo "  → Desktop idle/lock/sleep/popups disabled" \
    || echo "  ⚠ 'dconf update' failed — check dconf-cli is installed"

# Skip GNOME's first-run wizard, which otherwise appears over the
# signage on the very first boot at the venue.
mkdir -p "$KIOSK_HOME/.config"
touch "$KIOSK_HOME/.config/gnome-initial-setup-done"
echo "  → GNOME first-run wizard suppressed"

# Stop "System program problem detected" crash dialogs.
if [ -f /etc/default/apport ]; then
    backup_once /etc/default/apport
    sed -i 's/^enabled=.*/enabled=0/' /etc/default/apport
    echo "  → Apport crash dialogs disabled"
fi

# ── 6. Install the kiosk software ──────────────────────────────────
echo ""
echo "6/7  Running install.sh from $PACKAGE_DIR ..."
(cd "$PACKAGE_DIR" && bash install.sh)

# ── 7. Done ────────────────────────────────────────────────────────
echo ""
echo "7/7  Finishing up..."
chown -R kiosk:kiosk "$KIOSK_HOME" 2>/dev/null || true

echo ""
echo "═══════════════════════════════════════════"
echo " DONE — reboot to go live"
echo "═══════════════════════════════════════════"
echo ""
echo " On reboot this machine will:"
echo "   1. Skip the login screen, signing in as 'kiosk'"
echo "   2. Open the kiosk display full-screen"
echo "   3. Load the setup hotspot in the corner"
echo ""
echo " TO SET THE CLIENT'S WEBSITE:"
echo "   Tap the TOP-LEFT CORNER of the kiosk screen 5 times."
echo "   The setup screen opens over the browser with its own"
echo "   on-screen keyboard — no keyboard or mouse required."
echo ""
echo " Reboot now:   sudo reboot"
echo " Check later:  sudo systemctl status kiosk"
echo "               tail -f $KIOSK_HOME/kiosk.log"
echo ""
