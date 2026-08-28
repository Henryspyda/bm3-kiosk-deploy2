#!/bin/bash
# ═══════════════════════════════════════════════════════════════════
# install.sh — Deploy BM3 Kiosk v7
# Usage: sudo bash install.sh
#
# For a brand-new Ubuntu machine, run bm3-kiosk-bootstrap.sh instead —
# it installs prerequisites and sets up auto-login, then calls this.
# ═══════════════════════════════════════════════════════════════════

set -e

KIOSK_HOME="/home/kiosk"
SHELL_DIR="$KIOSK_HOME/kiosk-shell"
AUTOSTART_DIR="$KIOSK_HOME/.config/autostart"
DESKTOP_DIR="$KIOSK_HOME/Desktop"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

echo ""
echo "═══════════════════════════════════════════"
echo " BM3 Kiosk v7 — Installing"
echo "═══════════════════════════════════════════"
echo ""

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Run as root → sudo bash install.sh"
    exit 1
fi

if ! id "kiosk" >/dev/null 2>&1; then
    echo "ERROR: User 'kiosk' does not exist"
    echo "  Create it: sudo useradd -m -s /bin/bash kiosk"
    echo "  Or run bm3-kiosk-bootstrap.sh, which creates it for you."
    exit 1
fi

# Remember whether the kiosk was running, so we can put it back the way we
# found it. Without this, installing remotely (e.g. via MeshCentral) leaves
# every screen black until someone reboots the machine by hand.
KIOSK_WAS_RUNNING=0
if systemctl is-active --quiet kiosk 2>/dev/null; then
    KIOSK_WAS_RUNNING=1
fi
systemctl stop kiosk 2>/dev/null || true

echo "1/8  Creating directories..."
mkdir -p "$SHELL_DIR/media" "$AUTOSTART_DIR" "$DESKTOP_DIR"

echo "2/8  Copying the kiosk manager..."
cp -v "$SCRIPT_DIR/start-kiosk-v7.sh" "$KIOSK_HOME/"
chmod +x "$KIOSK_HOME/start-kiosk-v7.sh"
# Retire the v6 script so nothing can start the old one by mistake.
if [ -f "$KIOSK_HOME/start-kiosk-v6.sh" ]; then
    mv -f "$KIOSK_HOME/start-kiosk-v6.sh" "$KIOSK_HOME/start-kiosk-v6.sh.replaced-by-v7"
    echo "  → Retired the old v6 script"
fi

echo "3/8  Copying kiosk files..."
for f in kiosk-server.py kiosk-navigate.py kiosk-setup-gui.py kiosk-hotspot.py \
         offline.html media-player.html BM3_Screen_Saver.gif bm3-kiosk-setup-icon.png; do
    cp -v "$SCRIPT_DIR/kiosk-shell/$f" "$SHELL_DIR/"
done
if [ -d "$SCRIPT_DIR/kiosk-shell/media" ]; then
    echo "  Copying packaged media files..."
    cp -av "$SCRIPT_DIR/kiosk-shell/media/." "$SHELL_DIR/media/" 2>/dev/null || true
fi
chmod +x "$SHELL_DIR/kiosk-server.py" "$SHELL_DIR/kiosk-navigate.py" \
         "$SHELL_DIR/kiosk-setup-gui.py" "$SHELL_DIR/kiosk-hotspot.py"

echo "4/8  Setting up config..."
CFG="$KIOSK_HOME/kiosk_config.cfg"
if [ ! -f "$CFG" ]; then
    cp -v "$SCRIPT_DIR/kiosk_config.cfg" "$CFG"
    echo "  → Fresh config installed"
else
    echo "  → Config already exists — keeping your settings"
    # Add any keys this version introduced, without touching existing ones.
    add_key_if_missing() {
        local key="$1" value="$2"
        if ! grep -qE "^${key}=" "$CFG"; then
            printf '\n%s="%s"\n' "$key" "$value" >> "$CFG"
            echo "  → Added missing ${key}=\"${value}\""
        fi
    }
    add_key_if_missing auto_boot "true"
    add_key_if_missing setup_pin ""
    add_key_if_missing force_software_rendering "false"

    # v6 shipped configs whose fallback pointed at the media player, which
    # shows a black "No media files" screen unless media was added. The
    # branded screensaver is the correct default.
    if grep -qE '^offline_video_page=.*media-player\.html' "$CFG"; then
        if [ ! -d "$SHELL_DIR/media" ] || [ -z "$(ls -A "$SHELL_DIR/media" 2>/dev/null)" ]; then
            sed -i 's#^offline_video_page=.*#offline_video_page="http://127.0.0.1:8080/offline.html"#' "$CFG"
            echo "  → Fallback page switched to the BM3 screensaver (media folder is empty)"
        fi
    fi
fi

echo "5/8  Installing the in-kiosk setup hotspot..."
# This is what makes the setup screen reachable on a real kiosk: the
# browser covers the whole display, so a desktop icon alone is useless.
sed "s#/home/kiosk#${KIOSK_HOME}#g" \
    "$SCRIPT_DIR/kiosk-shell/bm3-kiosk-hotspot.desktop" \
    > "$AUTOSTART_DIR/bm3-kiosk-hotspot.desktop"
echo "  → $AUTOSTART_DIR/bm3-kiosk-hotspot.desktop"
echo "     (tap the top-left corner of the kiosk 5x to open setup)"

echo "6/8  Installing the desktop icon (for technicians)..."
cp -v "$SCRIPT_DIR/kiosk-shell/BM3-Kiosk-Setup.desktop" "$DESKTOP_DIR/"
chmod +x "$DESKTOP_DIR/BM3-Kiosk-Setup.desktop"
# Mark it trusted so the first double-click just works. Without this,
# GNOME demands a right-click → "Allow Launching" first, which is
# impossible to do reliably on a touch-only screen.
if command -v gio >/dev/null 2>&1; then
    sudo -u kiosk gio set "$DESKTOP_DIR/BM3-Kiosk-Setup.desktop" \
        metadata::trusted true 2>/dev/null \
        && echo "  → Marked trusted (no right-click needed)" \
        || echo "  → Could not mark trusted; first launch may need right-click → Allow Launching"
fi

if ! python3 -c "import tkinter" >/dev/null 2>&1; then
    echo "  ⚠ python3-tk is missing — the setup screen cannot open without it."
    if command -v apt-get >/dev/null 2>&1; then
        echo "  → Installing python3-tk..."
        DEBIAN_FRONTEND=noninteractive apt-get install -y python3-tk >/dev/null 2>&1 \
            && echo "  → python3-tk installed" \
            || echo "  ⚠ Failed — run: sudo apt-get install python3-tk"
    fi
fi

echo "7/8  Setting ownership..."
touch "$KIOSK_HOME/kiosk.log"
# Version marker — lets a fleet tool (MeshCentral etc.) audit what is
# actually deployed on each kiosk without guessing from file dates.
printf 'BM3_KIOSK_VERSION=7\nBM3_KIOSK_INSTALLED=%s\n' \
    "$(date '+%Y-%m-%dT%H:%M:%S%z')" > "$KIOSK_HOME/.bm3-kiosk-version"
chown -R kiosk:kiosk "$KIOSK_HOME"
chmod 644 "$KIOSK_HOME/kiosk.log" "$KIOSK_HOME/.bm3-kiosk-version"

echo "8/8  Installing systemd service..."
cp -v "$SCRIPT_DIR/kiosk.service" /etc/systemd/system/
systemctl daemon-reload
systemctl enable kiosk >/dev/null 2>&1 || systemctl enable kiosk

# Put the display back the way we found it. A remote install must never
# leave a kiosk sitting on a black screen waiting for a human.
RESTART_NOTE=""
if [ "$KIOSK_WAS_RUNNING" -eq 1 ]; then
    echo "  → Kiosk was running before this install — starting it again"
    if systemctl start kiosk 2>/dev/null; then
        RESTART_NOTE="restarted"
    else
        RESTART_NOTE="failed-to-restart"
        echo "  ⚠ Could not restart the kiosk service — check: systemctl status kiosk"
    fi
fi

echo ""
echo "═══════════════════════════════════════════"
echo " DONE — BM3 Kiosk v7 installed"
echo "═══════════════════════════════════════════"
echo ""
if [ "$RESTART_NOTE" = "restarted" ]; then
    echo " The kiosk display is running again already."
    echo ""
    echo " REBOOT STILL REQUIRED to finish the update: the corner-tap setup"
    echo " hotspot loads with the kiosk user's desktop session, so it will"
    echo " not be active until this machine logs in again."
    echo "   sudo reboot"
else
    echo " The setup hotspot and desktop icon load with the kiosk user's"
    echo " desktop session, so a reboot is the cleanest way to start:"
    echo "   sudo reboot"
    echo ""
    echo " Or start the display now (hotspot appears after next login):"
    echo "   sudo systemctl start kiosk"
fi
echo ""
echo " Status:  sudo systemctl status kiosk"
echo " Logs:    tail -f $KIOSK_HOME/kiosk.log"
echo " Config:  $CFG"
echo " Media:   $SHELL_DIR/media/"
echo ""
echo " HOW THE CLIENT CHANGES THE WEBSITE:"
echo "   Tap the top-left corner of the kiosk screen 5 times."
echo "   The setup screen opens over the browser, with its own"
echo "   on-screen keyboard. No keyboard or mouse needed."
echo ""
