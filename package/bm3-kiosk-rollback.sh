#!/bin/bash
# ═══════════════════════════════════════════════════════════════════
# bm3-kiosk-rollback.sh
#
# Puts a kiosk back to whatever it was running before the last
# bm3-kiosk-remote-update.sh run. Paste into MeshCentral → Run Commands.
#
# It restores from /opt/bm3-updates/backup-latest, which the update
# script creates before it changes anything.
#
# Optional:
#   BACKUP=/opt/bm3-updates/backup-20260826-143000   pick a specific one
#   NO_REBOOT=1                                      don't reboot after
#   KEEP_CONFIG=1   keep the CURRENT website settings instead of the
#                   backed-up ones (use if the client changed their URL
#                   after the update and you want to keep that change)
# ═══════════════════════════════════════════════════════════════════

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

KIOSK_HOME="/home/kiosk"
WORK_ROOT="/opt/bm3-updates"
REBOOT_DELAY="${REBOOT_DELAY:-15}"

# Default to the PRE-UPGRADE snapshot, not merely the most recent one.
# The most recent backup can itself be a v7 snapshot (if the update was
# re-run), and rolling back to that would be a no-op that looks like a
# success. backup-pre-v7 is written once and never overwritten.
if [ -z "${BACKUP:-}" ]; then
    if [ -e "${WORK_ROOT}/backup-pre-v7" ]; then
        BACKUP="${WORK_ROOT}/backup-pre-v7"
    else
        BACKUP="${WORK_ROOT}/backup-latest"
    fi
fi
HOSTNAME_NOW="$(hostname 2>/dev/null || echo unknown)"

say()  { echo "[$(date '+%H:%M:%S')] $*"; }
line() { echo "-------------------------------------------------------"; }
finish() {
    line
    echo "RESULT: $1 | ${HOSTNAME_NOW} | $2"
    line
    [ "$1" = "OK" ] && exit 0
    exit 1
}

line
say "BM3 kiosk ROLLBACK on ${HOSTNAME_NOW}"
line

[ "$(id -u)" -eq 0 ] || finish "FAILED" "must run as root"

if [ ! -d "$BACKUP" ]; then
    echo "Available backups:"
    ls -1d "${WORK_ROOT}"/backup-* 2>/dev/null || echo "  (none)"
    finish "FAILED" "no backup found at ${BACKUP}"
fi

PREV_VERSION="$(cat "${BACKUP}/previous-version" 2>/dev/null || echo unknown)"
say "Restoring from ${BACKUP} (was version: ${PREV_VERSION})"

systemctl stop kiosk 2>/dev/null || true

# Keep a copy of the current state, so a rollback is itself reversible.
SAFETY="${WORK_ROOT}/pre-rollback-$(date '+%Y%m%d-%H%M%S')"
mkdir -p "$SAFETY"
cp -a "${KIOSK_HOME}/kiosk_config.cfg"  "${SAFETY}/" 2>/dev/null || true
cp -a "${KIOSK_HOME}/kiosk-shell"       "${SAFETY}/" 2>/dev/null || true
cp -a "${KIOSK_HOME}"/start-kiosk-v*.sh "${SAFETY}/" 2>/dev/null || true
say "  Current state saved to ${SAFETY}"

# Restore kiosk-shell wholesale
if [ -d "${BACKUP}/kiosk-shell" ]; then
    rm -rf "${KIOSK_HOME}/kiosk-shell"
    cp -a "${BACKUP}/kiosk-shell" "${KIOSK_HOME}/"
    say "  Restored kiosk-shell/"
fi

# Restore the startup script(s) and remove v7's if rolling back to v6
for f in "${BACKUP}"/start-kiosk-v*.sh; do
    [ -e "$f" ] || continue
    cp -a "$f" "${KIOSK_HOME}/"
    chmod +x "${KIOSK_HOME}/$(basename "$f")"
    say "  Restored $(basename "$f")"
done
if [ "$PREV_VERSION" != "7" ] && [ -f "${KIOSK_HOME}/start-kiosk-v7.sh" ] \
   && [ ! -e "${BACKUP}/start-kiosk-v7.sh" ]; then
    mv -f "${KIOSK_HOME}/start-kiosk-v7.sh" "${KIOSK_HOME}/start-kiosk-v7.sh.rolled-back"
    say "  Set aside start-kiosk-v7.sh"
fi
# v6's installer renamed its own script; put it back if it's still there
if [ -f "${KIOSK_HOME}/start-kiosk-v6.sh.replaced-by-v7" ] \
   && [ ! -f "${KIOSK_HOME}/start-kiosk-v6.sh" ]; then
    mv -f "${KIOSK_HOME}/start-kiosk-v6.sh.replaced-by-v7" "${KIOSK_HOME}/start-kiosk-v6.sh"
    chmod +x "${KIOSK_HOME}/start-kiosk-v6.sh"
    say "  Reinstated start-kiosk-v6.sh"
fi

# Config
if [ "${KEEP_CONFIG:-0}" = "1" ]; then
    say "  KEEP_CONFIG set — leaving the current website settings alone"
elif [ -f "${BACKUP}/kiosk_config.cfg" ]; then
    cp -a "${BACKUP}/kiosk_config.cfg" "${KIOSK_HOME}/"
    say "  Restored kiosk_config.cfg"
fi

# systemd unit
if [ -f "${BACKUP}/kiosk.service" ]; then
    cp -a "${BACKUP}/kiosk.service" /etc/systemd/system/
    say "  Restored kiosk.service"
fi

# Version marker
if [ -f "${BACKUP}/.bm3-kiosk-version" ]; then
    cp -a "${BACKUP}/.bm3-kiosk-version" "${KIOSK_HOME}/"
else
    rm -f "${KIOSK_HOME}/.bm3-kiosk-version"
fi

# v7-only additions that should not linger after a rollback to v6
rm -f "${KIOSK_HOME}/.config/autostart/bm3-kiosk-hotspot.desktop" 2>/dev/null || true

chown -R kiosk:kiosk "${KIOSK_HOME}" 2>/dev/null || true
systemctl daemon-reload
systemctl enable kiosk >/dev/null 2>&1 || true

RESTORED_URL="$(grep -E '^main_page=' "${KIOSK_HOME}/kiosk_config.cfg" 2>/dev/null | head -1 | cut -d'"' -f2)"
say "  Website setting now: ${RESTORED_URL:-<none>}"

# Bring the display back up now, whether or not we reboot. If a reboot
# were to fail for any reason, the kiosk must not be left on a black
# screen waiting for a human.
systemctl start kiosk 2>/dev/null || true

if [ "${NO_REBOOT:-0}" = "1" ]; then
    finish "OK" "rolled back to version ${PREV_VERSION}; service restarted, no reboot"
fi

line
echo "RESULT: OK | ${HOSTNAME_NOW} | rolled back to version ${PREV_VERSION}, rebooting in ${REBOOT_DELAY}s"
line
nohup bash -c "sleep ${REBOOT_DELAY}; systemctl reboot || reboot" >/dev/null 2>&1 &
disown 2>/dev/null || true
exit 0
