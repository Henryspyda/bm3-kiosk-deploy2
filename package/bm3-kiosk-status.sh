#!/bin/bash
# ═══════════════════════════════════════════════════════════════════
# bm3-kiosk-status.sh
#
# Read-only health report for one kiosk. Paste into MeshCentral →
# Run Commands and run it against the whole device group to see the
# state of the entire fleet in one pass. Changes nothing.
# ═══════════════════════════════════════════════════════════════════

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
KIOSK_HOME="/home/kiosk"

H="$(hostname 2>/dev/null || echo unknown)"

# ── Is this a kiosk at all? ────────────────────────────────────────
if ! id kiosk >/dev/null 2>&1 || [ ! -f "${KIOSK_HOME}/kiosk_config.cfg" ]; then
    echo "STATUS: ${H} | not-a-bm3-kiosk"
    exit 0
fi

ver="$(sed -n 's/^BM3_KIOSK_VERSION=//p' "${KIOSK_HOME}/.bm3-kiosk-version" 2>/dev/null | head -1)"
ver="${ver:-6-or-earlier}"

installed="$(sed -n 's/^BM3_KIOSK_INSTALLED=//p' "${KIOSK_HOME}/.bm3-kiosk-version" 2>/dev/null | head -1)"

svc="$(systemctl is-active kiosk 2>/dev/null || echo unknown)"
enabled="$(systemctl is-enabled kiosk 2>/dev/null || echo unknown)"

url="$(grep -E '^main_page=' "${KIOSK_HOME}/kiosk_config.cfg" 2>/dev/null | head -1 | cut -d'"' -f2)"
autoboot="$(grep -E '^auto_boot=' "${KIOSK_HOME}/kiosk_config.cfg" 2>/dev/null | head -1 | cut -d'"' -f2)"
autoboot="${autoboot:-not-set}"

# What is the browser actually showing right now?
showing="unavailable"
if command -v curl >/dev/null 2>&1; then
    raw="$(curl -s --max-time 3 http://127.0.0.1:9222/json 2>/dev/null)"
    if [ -n "$raw" ]; then
        showing="$(echo "$raw" | grep -o '"url": *"[^"]*"' | head -1 | cut -d'"' -f4)"
        showing="${showing:-none}"
    fi
fi

# Is the setup hotspot running? (this is what makes v7's feature reachable)
if pgrep -f kiosk-hotspot.py >/dev/null 2>&1; then
    hotspot="running"
elif [ -f "${KIOSK_HOME}/.config/autostart/bm3-kiosk-hotspot.desktop" ]; then
    hotspot="installed-not-running(needs login)"
else
    hotspot="not-installed"
fi

uptime_s="$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)"
up_h=$(( uptime_s / 3600 ))

lastupd="none"
if [ -f /opt/bm3-updates/last-update-status ]; then
    lastupd="$(sed -n 's/^result=//p' /opt/bm3-updates/last-update-status | head -1)"
    lastwhen="$(sed -n 's/^when=//p' /opt/bm3-updates/last-update-status | head -1)"
    lastupd="${lastupd}@${lastwhen}"
fi

# NOTE: grep -c already prints a count (0 on no match) but exits 1, so a
# "|| echo 0" fallback here would print the number twice.
errors="$(grep -ciE 'FATAL|ERROR' "${KIOSK_HOME}/kiosk.log" 2>/dev/null)"
errors="${errors:-0}"

echo "STATUS: ${H} | v=${ver} | service=${svc}/${enabled} | hotspot=${hotspot} | autoboot=${autoboot} | uptime=${up_h}h | log_errors=${errors} | last_update=${lastupd}"
echo "   website : ${url:-<none>}"
echo "   showing : ${showing}"
echo "   installed: ${installed:-unknown}"

# Flag the things worth a human's attention.
warn=""
[ "$svc" != "active" ] && warn="${warn} SERVICE-NOT-RUNNING"
[ "$ver" = "6-or-earlier" ] && warn="${warn} NEEDS-V7-UPDATE"
case "$hotspot" in
    not-installed) warn="${warn} NO-SETUP-HOTSPOT" ;;
    installed-not-running*) warn="${warn} HOTSPOT-NEEDS-REBOOT" ;;
esac
[ -n "$warn" ] && echo "   ATTENTION:${warn}"

exit 0
