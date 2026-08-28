#!/bin/bash
# ═══════════════════════════════════════════════════════════════════
# bm3-kiosk-remote-update.sh
#
# Updates a deployed BM3 kiosk to v7 over MeshCentral (or any remote
# shell that runs as root). Paste into MeshCentral → Run Commands.
#
# ┌─ EDIT THESE TWO LINES BEFORE USE ─────────────────────────────┐
PACKAGE_URL="https://REPLACE-ME.example.com/bm3-kiosk-v7.zip"
EXPECTED_SHA256=""      # paste the checksum; leave empty to skip (not advised)
# └───────────────────────────────────────────────────────────────┘
#
# Optional overrides, settable as environment variables:
#   FORCE=1        re-install even if this kiosk already reports v7
#   NO_REBOOT=1    install but do not reboot (hotspot stays inactive)
#   REBOOT_DELAY=15   seconds before reboot (lets MeshCentral capture output)
#
# WHAT IT DOES
#   1. Refuses to run on anything that is not a BM3 kiosk.
#   2. Checks disk space and that the package URL is reachable.
#   3. Backs up the current config and kiosk files.
#   4. Downloads the package, verifies the checksum, extracts it.
#   5. Runs install.sh (which preserves the client's saved website).
#   6. Verifies the install actually landed.
#   7. Writes a status file, prints a one-line RESULT, and reboots.
#
# WHY IT REBOOTS
#   The corner-tap setup hotspot loads with the kiosk user's desktop
#   session, not with the service. Without a reboot the display comes
#   back on v7 but the client still cannot open the setup screen.
#
# SAFE TO RE-RUN. Nothing is destructive: the previous version is kept
# in the backup directory and bm3-kiosk-rollback.sh restores it.
# ═══════════════════════════════════════════════════════════════════

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export DEBIAN_FRONTEND=noninteractive

KIOSK_HOME="/home/kiosk"
WORK_ROOT="/opt/bm3-updates"
STAMP="$(date '+%Y%m%d-%H%M%S')"
WORK_DIR="${WORK_ROOT}/${STAMP}"
BACKUP_DIR="${WORK_ROOT}/backup-${STAMP}"
STATUS_FILE="${WORK_ROOT}/last-update-status"
LOG_FILE="${WORK_ROOT}/update-${STAMP}.log"
TARGET_VERSION=7
REBOOT_DELAY="${REBOOT_DELAY:-15}"

mkdir -p "$WORK_ROOT"

# Everything this script prints also goes to a log we can read back later.
exec > >(tee -a "$LOG_FILE") 2>&1

HOSTNAME_NOW="$(hostname 2>/dev/null || echo unknown)"

say()  { echo "[$(date '+%H:%M:%S')] $*"; }
line() { echo "-------------------------------------------------------"; }

# Single machine-readable line. Grep this in MeshCentral output.
finish() {
    local code="$1" msg="$2"
    {
        echo "host=${HOSTNAME_NOW}"
        echo "result=${code}"
        echo "message=${msg}"
        echo "when=$(date '+%Y-%m-%dT%H:%M:%S%z')"
        echo "log=${LOG_FILE}"
    } > "$STATUS_FILE"
    line
    echo "RESULT: ${code} | ${HOSTNAME_NOW} | ${msg}"
    line
    if [ "$code" = "OK" ] || [ "$code" = "SKIPPED" ]; then
        exit 0
    fi
    exit 1
}

line
say "BM3 kiosk update starting on ${HOSTNAME_NOW}"
line

# ── 0. Must be root ────────────────────────────────────────────────
if [ "$(id -u)" -ne 0 ]; then
    finish "FAILED" "not running as root (MeshCentral should run as root)"
fi

# ── 1. Is this actually a BM3 kiosk? ───────────────────────────────
# Guards against the script being fired at a non-kiosk machine that
# happens to be in the same MeshCentral device group.
say "Checking this is a BM3 kiosk..."
if ! id kiosk >/dev/null 2>&1; then
    finish "SKIPPED" "no 'kiosk' user — this is not a BM3 kiosk, nothing done"
fi
if [ ! -f "${KIOSK_HOME}/kiosk_config.cfg" ]; then
    finish "SKIPPED" "no kiosk_config.cfg — this is not a BM3 kiosk, nothing done"
fi

CURRENT_VERSION="unknown(v6 or earlier)"
if [ -f "${KIOSK_HOME}/.bm3-kiosk-version" ]; then
    CURRENT_VERSION="$(sed -n 's/^BM3_KIOSK_VERSION=//p' "${KIOSK_HOME}/.bm3-kiosk-version" | head -1)"
    CURRENT_VERSION="${CURRENT_VERSION:-unknown}"
fi
say "  Current version: ${CURRENT_VERSION}"

if [ "$CURRENT_VERSION" = "$TARGET_VERSION" ] && [ "${FORCE:-0}" != "1" ]; then
    finish "SKIPPED" "already on v${TARGET_VERSION} — set FORCE=1 to re-install"
fi

CURRENT_URL="$(grep -E '^main_page=' "${KIOSK_HOME}/kiosk_config.cfg" 2>/dev/null | head -1 | cut -d'"' -f2)"
say "  Client's saved website: ${CURRENT_URL:-<none>}"

# ── 2. Preflight: config, disk, network ────────────────────────────
say "Preflight checks..."

case "$PACKAGE_URL" in
    *REPLACE-ME*|"")
        finish "FAILED" "PACKAGE_URL has not been set — edit the top of this script"
        ;;
esac

AVAIL_KB="$(df -Pk "$WORK_ROOT" | awk 'NR==2 {print $4}')"
if [ -z "$AVAIL_KB" ] || [ "$AVAIL_KB" -lt 204800 ]; then
    finish "FAILED" "not enough free disk space (need ~200MB, have ${AVAIL_KB:-0}KB)"
fi
say "  Disk space: ${AVAIL_KB}KB free — OK"

if ! command -v curl >/dev/null 2>&1; then
    say "  curl missing — installing"
    apt-get update -qq >/dev/null 2>&1
    apt-get install -y -qq curl >/dev/null 2>&1 \
        || finish "FAILED" "curl is not installed and could not be installed"
fi
if ! command -v unzip >/dev/null 2>&1; then
    say "  unzip missing — installing"
    apt-get install -y -qq unzip >/dev/null 2>&1 \
        || finish "FAILED" "unzip is not installed and could not be installed"
fi

if ! curl -fsSI --max-time 20 "$PACKAGE_URL" >/dev/null 2>&1; then
    # Some hosts refuse HEAD; fall back to a ranged GET before giving up.
    if ! curl -fsS --max-time 20 -r 0-0 -o /dev/null "$PACKAGE_URL" 2>/dev/null; then
        finish "FAILED" "cannot reach the package URL from this kiosk: ${PACKAGE_URL}"
    fi
fi
say "  Package URL reachable — OK"

# ── 3. Back up what is there now ───────────────────────────────────
say "Backing up current kiosk files to ${BACKUP_DIR}..."
mkdir -p "$BACKUP_DIR"
cp -a "${KIOSK_HOME}/kiosk_config.cfg" "${BACKUP_DIR}/" 2>/dev/null || true
cp -a "${KIOSK_HOME}/kiosk-shell"      "${BACKUP_DIR}/" 2>/dev/null || true
cp -a "${KIOSK_HOME}"/start-kiosk-v*.sh "${BACKUP_DIR}/" 2>/dev/null || true
cp -a /etc/systemd/system/kiosk.service "${BACKUP_DIR}/" 2>/dev/null || true
cp -a "${KIOSK_HOME}/.bm3-kiosk-version" "${BACKUP_DIR}/" 2>/dev/null || true
echo "$CURRENT_VERSION" > "${BACKUP_DIR}/previous-version"

# "backup-latest" always points at the most recent snapshot — handy for
# undoing whatever we just did.
ln -sfn "$BACKUP_DIR" "${WORK_ROOT}/backup-latest"

# "backup-pre-v7" is different and important: it is written ONCE, the
# first time this kiosk is upgraded from something older than v7, and
# never overwritten afterwards. Without it, running the update twice
# (e.g. with FORCE=1) would replace the only pre-upgrade snapshot with a
# v7 one, and there would be no way back to the previous version.
PRE_LINK="${WORK_ROOT}/backup-pre-v${TARGET_VERSION}"
if [ "$CURRENT_VERSION" != "$TARGET_VERSION" ] && [ ! -e "$PRE_LINK" ]; then
    ln -sfn "$BACKUP_DIR" "$PRE_LINK"
    say "  Pre-upgrade snapshot preserved as ${PRE_LINK}"
fi
say "  Backup complete (also linked as ${WORK_ROOT}/backup-latest)"

# ── 4. Download and verify ─────────────────────────────────────────
say "Downloading package..."
mkdir -p "$WORK_DIR"
ZIP_PATH="${WORK_DIR}/bm3-kiosk-v7.zip"

DL_OK=0
for attempt in 1 2 3; do
    if curl -fsSL --max-time 300 --retry 2 -o "$ZIP_PATH" "$PACKAGE_URL"; then
        DL_OK=1
        break
    fi
    say "  Attempt ${attempt} failed, retrying..."
    sleep 5
done
[ "$DL_OK" -eq 1 ] || finish "FAILED" "download failed after 3 attempts"

DL_BYTES="$(stat -c '%s' "$ZIP_PATH" 2>/dev/null || echo 0)"
say "  Downloaded ${DL_BYTES} bytes"
if [ "$DL_BYTES" -lt 100000 ]; then
    finish "FAILED" "downloaded file is too small (${DL_BYTES} bytes) — wrong URL or an error page?"
fi

ACTUAL_SHA="$(sha256sum "$ZIP_PATH" | awk '{print $1}')"
say "  SHA256: ${ACTUAL_SHA}"
if [ -n "$EXPECTED_SHA256" ]; then
    if [ "$ACTUAL_SHA" != "$EXPECTED_SHA256" ]; then
        finish "FAILED" "checksum mismatch — refusing to install a corrupt or wrong package"
    fi
    say "  Checksum verified — OK"
else
    say "  WARNING: no checksum configured, skipping verification"
fi

if ! unzip -tq "$ZIP_PATH" >/dev/null 2>&1; then
    finish "FAILED" "the downloaded zip is corrupt"
fi

# ── 5. Extract ─────────────────────────────────────────────────────
say "Extracting..."
unzip -oq "$ZIP_PATH" -d "$WORK_DIR" || finish "FAILED" "could not extract the package"

PKG_DIR="$(find "$WORK_DIR" -maxdepth 3 -type f -name 'install.sh' \
             -exec dirname {} \; 2>/dev/null | head -1)"
[ -n "$PKG_DIR" ] || finish "FAILED" "install.sh not found inside the package"
[ -f "${PKG_DIR}/start-kiosk-v7.sh" ] \
    || finish "FAILED" "package does not contain start-kiosk-v7.sh — is this really v7?"
say "  Package: ${PKG_DIR}"

# ── 6. Install ─────────────────────────────────────────────────────
say "Running install.sh..."
line
if ! ( cd "$PKG_DIR" && bash install.sh ); then
    finish "FAILED" "install.sh returned an error — kiosk left as-is, backup at ${BACKUP_DIR}"
fi
line
say "install.sh completed"

# ── 7. Verify the install actually landed ──────────────────────────
say "Verifying..."
PROBLEMS=""
for f in "${KIOSK_HOME}/start-kiosk-v7.sh" \
         "${KIOSK_HOME}/kiosk-shell/kiosk-setup-gui.py" \
         "${KIOSK_HOME}/kiosk-shell/kiosk-hotspot.py" \
         "${KIOSK_HOME}/.config/autostart/bm3-kiosk-hotspot.desktop" \
         "/etc/systemd/system/kiosk.service"; do
    [ -e "$f" ] || PROBLEMS="${PROBLEMS} missing:${f}"
done
if ! systemctl is-enabled --quiet kiosk 2>/dev/null; then
    PROBLEMS="${PROBLEMS} service-not-enabled"
fi
NEW_VERSION="$(sed -n 's/^BM3_KIOSK_VERSION=//p' "${KIOSK_HOME}/.bm3-kiosk-version" 2>/dev/null | head -1)"
[ "$NEW_VERSION" = "$TARGET_VERSION" ] || PROBLEMS="${PROBLEMS} version-marker=${NEW_VERSION:-none}"

# The client's saved website must survive the update.
AFTER_URL="$(grep -E '^main_page=' "${KIOSK_HOME}/kiosk_config.cfg" 2>/dev/null | head -1 | cut -d'"' -f2)"
if [ -n "$CURRENT_URL" ] && [ "$AFTER_URL" != "$CURRENT_URL" ]; then
    PROBLEMS="${PROBLEMS} website-changed(was:${CURRENT_URL} now:${AFTER_URL})"
fi

if [ -n "$PROBLEMS" ]; then
    finish "FAILED" "verification failed:${PROBLEMS} | backup at ${BACKUP_DIR}"
fi
say "  All files present, service enabled, version marker = ${NEW_VERSION}"
say "  Client's website preserved: ${AFTER_URL:-<none>}"

# ── 8. Reboot ──────────────────────────────────────────────────────
if [ "${NO_REBOOT:-0}" = "1" ]; then
    finish "OK" "v${TARGET_VERSION} installed; NO_REBOOT set — corner-tap setup inactive until this kiosk reboots"
fi

{
    echo "host=${HOSTNAME_NOW}"
    echo "result=OK"
    echo "message=v${TARGET_VERSION} installed, rebooting in ${REBOOT_DELAY}s"
    echo "when=$(date '+%Y-%m-%dT%H:%M:%S%z')"
    echo "log=${LOG_FILE}"
} > "$STATUS_FILE"

line
echo "RESULT: OK | ${HOSTNAME_NOW} | v${TARGET_VERSION} installed, website preserved (${AFTER_URL:-none}), rebooting in ${REBOOT_DELAY}s"
line
say "Rebooting in ${REBOOT_DELAY} seconds to activate the corner-tap setup..."

# Detached so this script exits cleanly and MeshCentral captures all the
# output above before the machine goes down.
nohup bash -c "sleep ${REBOOT_DELAY}; systemctl reboot || reboot" >/dev/null 2>&1 &
disown 2>/dev/null || true
exit 0
