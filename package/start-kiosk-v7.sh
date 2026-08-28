#!/bin/bash
# =============================================================================
# BM3 KIOSK MANAGER v7
# =============================================================================
#
# What changed from v6 (all of these were real field-failure risks):
#
#  1. X DISPLAY: v6 hardcoded XAUTHORITY=/home/kiosk/.Xauthority in the
#     systemd unit. Modern GDM3 doesn't create that file, so Chrome could
#     never open the display and the box booted to a bare desktop while
#     systemd reported "running". v7 discovers the X authority file at
#     runtime and waits for the display to actually accept clients.
#
#  2. HEALTH CHECKS: v6 pasted the port into the hostname and then always
#     probed 443, so http:// sites, custom ports and bare IPs were declared
#     dead forever. It also used a bare curl with no User-Agent, so any
#     Cloudflare/Wix/Squarespace site (403) was vetoed even though Chrome
#     could render it fine. Both fixed; any HTTP answer now means "host up".
#
#  3. CAPTIVE PORTAL: v6 refused to show anything when a venue's WiFi had a
#     login page. v7 logs it and still loads the page, so the portal appears
#     on screen where someone can accept the terms.
#
#  4. CHROME PROFILE: v6 deleted the whole browser profile on every restart,
#     logging the client out of their own site by morning. v7 keeps it, off
#     tmpfs, and only clears it on an explicit reset.
#
#  5. FALSE CRASH DETECTION: v6 matched the regex "Error|Crash|Aw, Snap!"
#     against every window title, so a client page titled "Error 404" caused
#     an endless 5-second reboot loop. Now scoped to Chrome's real crash UI.
#
#  6. LOGGING: v6 logged to /var/log/kiosk.log, which its own systemd
#     sandbox made un-rotatable, so the file grew forever and re-ran a
#     wc -l over it every 5 seconds. Now under /home/kiosk.
#
#  7. NON-BLOCKING RECOVERY: v6's crash cooldown was a foreground sleep of
#     up to 120s, during which config changes were ignored and systemctl
#     stop would hang. Now a deadline checked each pass.
#
#  8. POLLING: backs off to 30s once healthy instead of hammering the
#     client's website ~17,000 times a day.
#
#  9. GPU: --disable-gpu is now opt-in via force_software_rendering, not
#     forced on every box, so video playback isn't CPU-bound by default.
#
# ARCHITECTURE (unchanged from v6): Chrome runs full-screen in --kiosk with
# remote debugging on. To change pages we open a background tab, wait for it
# to load, activate it, then close the old one — so the outgoing page stays
# visible until the new one is ready and nothing ever flashes.
# =============================================================================

set -o pipefail

# -------------------------------------------------------------------
# PATHS & TUNABLES
# -------------------------------------------------------------------
KIOSK_HOME="/home/kiosk"
CONFIG_FILE="$KIOSK_HOME/kiosk_config.cfg"
LOG_FILE="$KIOSK_HOME/kiosk.log"
CHROME_PROFILE_DIR="$KIOSK_HOME/.kiosk-profile"

KIOSK_DIR="$KIOSK_HOME/kiosk-shell"
KIOSK_SERVER_PORT=8080
SERVER_PID_FILE="/tmp/kiosk-server.pid"
CDP_PORT=9222
CDP_NAVIGATE_TIMEOUT=25

LOG_MAX_LINES=5000
CHECK_INTERVAL_FAST=5          # while something is wrong
CHECK_INTERVAL_IDLE=30         # once healthy — don't hammer the client's site
check_interval=$CHECK_INTERVAL_FAST
offline_timeout=20
failure_threshold=3
localhost_failure_threshold=4  # was 2 — a slow WordPress is not a dead one
localhost_check_timeout=15     # must exceed the loop interval
nightly_restart_hour="04"
graceful_kill_wait=5
X_WAIT_TIMEOUT=90              # seconds to wait for the X display on boot

CRASH_COOLDOWN_BASE=5
CRASH_COOLDOWN_MAX=120
CRASH_WINDOW=300

BROWSER_UA="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

# Runtime state
start_time=$(date +%s)
mode_switch_count=0
last_restart_day=$(date '+%Y-%m-%d')   # don't fire a "nightly" restart at boot
failure_start_time=0
CONN_STATUS="UNKNOWN"
SOURCE_TYPE="unknown"
chrome_launch_time=0
crash_cooldown=$CRASH_COOLDOWN_BASE
crash_retry_after=0
current_url=""
chrome_pid=0
captive_warned=0

# -------------------------------------------------------------------
# LOGGING
# -------------------------------------------------------------------
_log_raw() {
    local msg
    msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    echo "$msg"
    echo "$msg" >> "$LOG_FILE" 2>/dev/null
}

log_line_counter=0
log() {
    _log_raw "$@"
    # Only stat the log occasionally — v6 ran wc -l on every single line.
    log_line_counter=$(( log_line_counter + 1 ))
    if [ "$((log_line_counter % 200))" -ne 0 ]; then
        return
    fi
    local line_count
    line_count=$(wc -l < "$LOG_FILE" 2>/dev/null || echo 0)
    if [ "$line_count" -gt "$LOG_MAX_LINES" ]; then
        if tail -n $((LOG_MAX_LINES / 2)) "$LOG_FILE" > "${LOG_FILE}.tmp" 2>/dev/null; then
            mv "${LOG_FILE}.tmp" "$LOG_FILE" 2>/dev/null \
                && _log_raw "Log rotated (was $line_count lines)"
        fi
    fi
}

uptime_str() {
    local elapsed=$(( $(date +%s) - start_time ))
    printf "%dd %02dh %02dm %02ds" \
        $((elapsed/86400)) $((elapsed%86400/3600)) \
        $((elapsed%3600/60)) $((elapsed%60))
}

# -------------------------------------------------------------------
# X DISPLAY DISCOVERY  (FIX #1)
# -------------------------------------------------------------------
# GDM3 on Ubuntu 22.04/24.04 puts the X cookie in
# /run/user/<uid>/gdm/Xauthority and never creates ~/.Xauthority.
# The uid is NOT necessarily 1000, so it must be looked up.
discover_x_env() {
    local uid
    uid=$(id -u)
    export DISPLAY="${DISPLAY:-:0}"

    if [ -n "${XAUTHORITY:-}" ] && [ -f "${XAUTHORITY}" ]; then
        log "── X authority (inherited): $XAUTHORITY"
        return 0
    fi

    local candidates=(
        "/run/user/${uid}/gdm/Xauthority"
        "/run/user/${uid}/.mutter-Xwaylandauth"
        "${KIOSK_HOME}/.Xauthority"
        "/run/user/${uid}/X11/Xauthority"
    )
    local c
    for c in "${candidates[@]}"; do
        if [ -f "$c" ]; then
            export XAUTHORITY="$c"
            log "── X authority: $XAUTHORITY"
            return 0
        fi
    done

    # Last resort: the newest Xauthority anywhere under our runtime dir.
    local found
    found=$(find "/run/user/${uid}" -maxdepth 3 -name '*Xauth*' -type f 2>/dev/null | head -1)
    if [ -n "$found" ]; then
        export XAUTHORITY="$found"
        log "── X authority (discovered): $XAUTHORITY"
        return 0
    fi

    log "WARNING: No X authority file found — X clients may fail"
    return 1
}

display_ready() {
    if command -v xdpyinfo >/dev/null 2>&1; then
        xdpyinfo -display "$DISPLAY" >/dev/null 2>&1 && return 0
        return 1
    fi
    if command -v xset >/dev/null 2>&1; then
        xset -display "$DISPLAY" q >/dev/null 2>&1 && return 0
        return 1
    fi
    # No probing tool available — assume ready rather than hang forever.
    return 0
}

wait_for_display() {
    local waited=0
    while ! display_ready; do
        if [ "$waited" -eq 0 ]; then
            log "Waiting for the X display to become available..."
        fi
        sleep 2
        waited=$(( waited + 2 ))
        discover_x_env >/dev/null 2>&1   # cookie may appear late
        if [ "$waited" -ge "$X_WAIT_TIMEOUT" ]; then
            log "WARNING: X display not ready after ${X_WAIT_TIMEOUT}s — continuing anyway"
            return 1
        fi
    done
    [ "$waited" -gt 0 ] && log "── X display ready (waited ${waited}s)"
    return 0
}

# -------------------------------------------------------------------
# SOURCE TYPE DETECTION
# -------------------------------------------------------------------
detect_source_type() {
    local url="$main_page"
    if [[ "$url" =~ ^https?://localhost(:[0-9]+)?(/|$) ]] || \
       [[ "$url" =~ ^https?://127\.0\.0\.1(:[0-9]+)?(/|$) ]] || \
       [[ "$url" =~ ^https?://\[::1\](:[0-9]+)?(/|$) ]] || \
       [[ "$url" =~ ^https?://192\.168\.[0-9]+\.[0-9]+(:[0-9]+)?(/|$) ]] || \
       [[ "$url" =~ ^https?://10\.[0-9]+\.[0-9]+\.[0-9]+(:[0-9]+)?(/|$) ]] || \
       [[ "$url" =~ ^https?://172\.(1[6-9]|2[0-9]|3[01])\.[0-9]+\.[0-9]+(:[0-9]+)?(/|$) ]]; then
        SOURCE_TYPE="localhost"
    elif [[ "$url" == file://* ]]; then
        SOURCE_TYPE="local_file"
    elif [[ "$url" =~ ^https?:// ]]; then
        SOURCE_TYPE="remote"
    else
        SOURCE_TYPE="unknown"
    fi
}

# Split a URL into host and port, defaulting the port by scheme. (FIX #2)
url_host() {
    local url="$1" hostport
    hostport=$(echo "$url" | sed -E 's#^[a-zA-Z][a-zA-Z0-9+.-]*://##' | cut -d/ -f1)
    hostport="${hostport##*@}"          # strip any user:pass@
    if [[ "$hostport" == \[* ]]; then   # IPv6 literal
        echo "${hostport%%\]*}]"
        return
    fi
    echo "${hostport%%:*}"
}

url_port() {
    local url="$1" hostport port
    hostport=$(echo "$url" | sed -E 's#^[a-zA-Z][a-zA-Z0-9+.-]*://##' | cut -d/ -f1)
    hostport="${hostport##*@}"
    if [[ "$hostport" == \[*\]:* ]]; then
        echo "${hostport##*]:}"
        return
    fi
    if [[ "$hostport" == \[* ]]; then
        hostport=""
    fi
    port="${hostport##*:}"
    if [ "$port" != "$hostport" ] && [[ "$port" =~ ^[0-9]+$ ]]; then
        echo "$port"
        return
    fi
    if [[ "$url" == https://* ]]; then echo 443; else echo 80; fi
}

# -------------------------------------------------------------------
# HEALTH CHECKS
# -------------------------------------------------------------------
check_source_health() {
    case "$SOURCE_TYPE" in
        remote)     check_remote_health ;;
        localhost)  check_localhost_health ;;
        local_file) check_local_file_health ;;
        *)          CONN_STATUS="UNKNOWN_SOURCE"; return 1 ;;
    esac
}

check_remote_health() {
    local target_url="$main_page" host port
    host=$(url_host "$target_url")
    port=$(url_port "$target_url")

    # Tier 1 — is there any internet at all?
    if ! timeout 3 bash -c "echo > /dev/tcp/1.1.1.1/53" 2>/dev/null && \
       ! timeout 3 bash -c "echo > /dev/tcp/8.8.8.8/53" 2>/dev/null; then
        CONN_STATUS="NO_INTERNET"; return 1
    fi

    # Tier 2 — can we open the site's ACTUAL port? (v6 always tried 443)
    if ! timeout 4 bash -c "echo > /dev/tcp/${host}/${port}" 2>/dev/null; then
        CONN_STATUS="HOST_UNREACHABLE"
        log "Cannot open ${host}:${port}"
        return 1
    fi

    # Tier 3 — captive portal is ADVISORY ONLY. (FIX #3)
    # v6 refused to display anything here. In a venue that means a blank
    # kiosk all day. We log it once and carry on: if the network hijacks
    # the page, the portal appears on screen and someone can accept it.
    local portal_code
    portal_code=$(curl -o /dev/null -s -w "%{http_code}" \
        --connect-timeout 3 --max-time 5 \
        "http://connectivitycheck.gstatic.com/generate_204" 2>/dev/null)
    if [ "$portal_code" != "204" ]; then
        if [ "$captive_warned" -eq 0 ]; then
            log "NOTE: network may have a login/captive portal (probe HTTP $portal_code) — loading the page anyway"
            captive_warned=1
        fi
    else
        captive_warned=0
    fi

    # Tier 4 — ask like a browser, and accept ANY answer as "host is up".
    # A 401/403/404 means the server responded; Chrome may well render it.
    local http_code
    http_code=$(curl -o /dev/null -s -w "%{http_code}" \
        -A "$BROWSER_UA" -L \
        --connect-timeout 4 --max-time 10 \
        "$target_url" 2>/dev/null)
    if [ -n "$http_code" ] && [ "$http_code" != "000" ]; then
        CONN_STATUS="ONLINE_HTTP_${http_code}"
        return 0
    fi

    CONN_STATUS="NO_HTTP_RESPONSE"
    return 1
}

check_localhost_health() {
    local http_code host port
    http_code=$(curl -o /dev/null -s -w "%{http_code}" \
        -A "$BROWSER_UA" -L \
        --connect-timeout "$localhost_check_timeout" \
        --max-time "$localhost_check_timeout" \
        "$main_page" 2>/dev/null)

    if [ -n "$http_code" ] && [ "$http_code" != "000" ]; then
        CONN_STATUS="LOCALHOST_HTTP_${http_code}"; return 0
    fi

    host=$(url_host "$main_page")
    port=$(url_port "$main_page")
    if timeout 3 bash -c "echo > /dev/tcp/${host}/${port}" 2>/dev/null; then
        CONN_STATUS="LOCALHOST_SLOW"
        log "Local server on ${host}:${port} accepted a connection but did not answer HTTP in ${localhost_check_timeout}s"
    else
        CONN_STATUS="LOCALHOST_DOWN"
        log "Local server on ${host}:${port} not responding"
    fi
    return 1
}

check_local_file_health() {
    local file_path="${main_page#file://}"
    if [ -f "$file_path" ]; then
        CONN_STATUS="FILE_OK"; return 0
    fi
    CONN_STATUS="FILE_MISSING"
    log "Local file not found: $file_path"
    return 1
}

# -------------------------------------------------------------------
# PREFLIGHT
# -------------------------------------------------------------------
resolve_chrome() {
    local c
    for c in google-chrome google-chrome-stable chromium chromium-browser; do
        if command -v "$c" >/dev/null 2>&1; then
            CHROME_BIN="$c"
            return 0
        fi
    done
    return 1
}

preflight_checks() {
    local ok=1

    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
    if ! touch "$LOG_FILE" 2>/dev/null; then
        echo "FATAL: Cannot write to log: $LOG_FILE" >&2; ok=0
    fi

    if ! resolve_chrome; then
        echo "FATAL: No Chrome/Chromium found (tried google-chrome, chromium)" >&2; ok=0
    fi

    for tool in curl python3; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            echo "FATAL: Required tool not found: $tool" >&2; ok=0
        fi
    done

    local file
    for file in kiosk-server.py kiosk-navigate.py offline.html; do
        if [ ! -f "$KIOSK_DIR/$file" ]; then
            echo "FATAL: Missing: $KIOSK_DIR/$file" >&2; ok=0
        fi
    done

    [ "$ok" -eq 1 ] || exit 1
}

# -------------------------------------------------------------------
# CLEAN SHUTDOWN
# -------------------------------------------------------------------
cleanup() {
    log "========== SHUTDOWN (uptime: $(uptime_str) | switches: $mode_switch_count) =========="
    kill_chrome keep
    stop_kiosk_server
    pkill -f unclutter 2>/dev/null || true
    exit 0
}
trap cleanup SIGTERM SIGINT SIGHUP

# -------------------------------------------------------------------
# KIOSK MICRO-SERVER
# -------------------------------------------------------------------
start_kiosk_server() {
    stop_kiosk_server

    log "Starting kiosk server on port $KIOSK_SERVER_PORT"
    python3 "$KIOSK_DIR/kiosk-server.py" \
        --port "$KIOSK_SERVER_PORT" \
        --dir "$KIOSK_DIR" &
    local pid=$!
    echo "$pid" > "$SERVER_PID_FILE"
    log "── Server PID: $pid"

    local waited=0
    while ! curl -s --max-time 2 "http://127.0.0.1:${KIOSK_SERVER_PORT}/api/health" >/dev/null 2>&1; do
        sleep 0.5
        waited=$(( waited + 1 ))
        if [ "$waited" -ge 20 ]; then
            # FIX #7: never exit from inside the main loop — that turned a
            # busy port into a permanent 10-second visible crash loop.
            log "ERROR: Kiosk server did not come up on port ${KIOSK_SERVER_PORT}"
            return 1
        fi
    done
    log "── Server ready"
    return 0
}

stop_kiosk_server() {
    if [ -f "$SERVER_PID_FILE" ]; then
        local pid
        pid=$(cat "$SERVER_PID_FILE" 2>/dev/null)
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            sleep 0.5
            if kill -0 "$pid" 2>/dev/null; then
                kill -9 "$pid" 2>/dev/null || true
            fi
        fi
        rm -f "$SERVER_PID_FILE"
    fi
    pkill -f "kiosk-server.py" 2>/dev/null || true
}

# FIX: health-check the server over HTTP, not just "is the pid alive".
# A wedged-but-running Python process used to report perfectly healthy.
check_kiosk_server() {
    curl -s --max-time 3 "http://127.0.0.1:${KIOSK_SERVER_PORT}/api/health" >/dev/null 2>&1
}

# -------------------------------------------------------------------
# NAVIGATION (Chrome DevTools Protocol tab swap)
# -------------------------------------------------------------------
navigate_to() {
    local url="$1"
    [ "$url" = "$current_url" ] && return 0

    log "── Navigate [${SOURCE_TYPE}]: → $url"
    if python3 "$KIOSK_DIR/kiosk-navigate.py" "$url" \
        --port "$CDP_PORT" \
        --timeout "$CDP_NAVIGATE_TIMEOUT" 2>&1 | while read -r line; do
            log "  CDP: $line"
        done; then
        current_url="$url"
        log "── Navigation complete"
        return 0
    fi
    log "── Navigation FAILED for: $url"
    return 1
}

navigate_with_fallback() {
    local url="$1"
    if ! navigate_to "$url"; then
        log "Primary navigation failed — falling back to the screensaver"
        navigate_to "$offline_video_page"
    fi
}

# -------------------------------------------------------------------
# CHROME MANAGEMENT
# -------------------------------------------------------------------
# FIX #4: wipe_profile is now opt-in. v6 deleted the profile on every
# single restart, which signed the client out of their own site nightly.
kill_chrome() {
    # Pass "wipe" to also delete the browser profile (an explicit reset).
    # Anything else — including the default "keep" — preserves it.
    local wipe_profile="${1:-keep}"

    if [ "${chrome_pid:-0}" -gt 0 ]; then
        kill -- -"$chrome_pid" 2>/dev/null || true
        local waited=0
        while kill -0 "$chrome_pid" 2>/dev/null && [ "$waited" -lt "$graceful_kill_wait" ]; do
            sleep 1; waited=$(( waited + 1 ))
        done
        if kill -0 "$chrome_pid" 2>/dev/null; then
            log "Chrome survived SIGTERM — SIGKILL"
            kill -9 -- -"$chrome_pid" 2>/dev/null || true
        fi
    fi
    pkill -9 -f "${CHROME_BIN}.*--kiosk" 2>/dev/null || true

    if [ "$wipe_profile" = "wipe" ] && [ -n "$CHROME_PROFILE_DIR" ]; then
        log "Clearing Chrome profile (explicit reset)"
        rm -rf "$CHROME_PROFILE_DIR" 2>/dev/null || true
    fi
    chrome_pid=0
    current_url=""
}

launch_chrome() {
    local initial_url="${1:-$offline_video_page}"
    log "── Launching Chrome → $initial_url"

    kill_chrome keep
    sleep 1
    mkdir -p "$CHROME_PROFILE_DIR"

    # FIX #9: software rendering is opt-in per machine, not forced on all.
    # Forcing --disable-gpu made video playback entirely CPU-bound.
    local gpu_flags=()
    if [ "${force_software_rendering:-false}" = "true" ]; then
        gpu_flags=(--disable-gpu --disable-gpu-compositing)
        log "── Software rendering forced by config"
    fi

    setsid "$CHROME_BIN" \
        --user-data-dir="$CHROME_PROFILE_DIR" \
        --password-store=basic \
        --kiosk \
        --no-first-run \
        --disable-pinch \
        --disable-infobars \
        --noerrdialogs \
        --disable-session-crashed-bubble \
        --hide-crash-restore-bubble \
        --disable-component-update \
        --check-for-update-interval=31536000 \
        --simulate-outdated-no-au='Tue, 31 Dec 2099 23:59:59 GMT' \
        --autoplay-policy=no-user-gesture-required \
        --disable-features=Translate,BubbleManager,PrivacySandboxSettings4 \
        --disable-background-networking \
        --disable-sync \
        --metrics-recording-only \
        --no-default-browser-check \
        --force-device-scale-factor=1 \
        "${gpu_flags[@]}" \
        --remote-debugging-port="$CDP_PORT" \
        "$initial_url" >/dev/null 2>&1 &

    chrome_pid=$!
    chrome_launch_time=$(date +%s)
    current_url="$initial_url"
    log "── Chrome PID: $chrome_pid (CDP on port $CDP_PORT)"

    local waited=0
    while ! curl -s --max-time 2 "http://127.0.0.1:${CDP_PORT}/json" >/dev/null 2>&1; do
        sleep 0.5
        waited=$(( waited + 1 ))
        if [ "$waited" -ge 30 ]; then
            log "WARNING: CDP not ready after 15s"
            return 1
        fi
    done
    log "── CDP ready (waited $((waited / 2))s)"
    return 0
}

# FIX #5: v6 matched "Error|Crash|Aw, Snap!" against EVERY window title,
# so a client page titled "Error 404" rebooted the display every 5s.
check_chrome_alive() {
    [ "${chrome_pid:-0}" -eq 0 ] && return 1
    kill -0 "$chrome_pid" 2>/dev/null || return 1

    # Authoritative check: is Chrome still answering on its debug port?
    if ! curl -s --max-time 3 "http://127.0.0.1:${CDP_PORT}/json/version" >/dev/null 2>&1; then
        log "Chrome is not answering on the debug port"
        return 1
    fi

    if command -v xdotool >/dev/null 2>&1; then
        local crashed
        crashed=$(xdotool search --onlyvisible --name '^Aw, Snap!' 2>/dev/null | head -1)
        if [ -n "$crashed" ]; then
            log "Chrome crash page detected"
            return 1
        fi
    fi
    return 0
}

handle_chrome_crash() {
    local now
    now=$(date +%s)

    # FIX #7: non-blocking backoff. v6 slept in the foreground for up to
    # 120s, ignoring config changes and hanging systemctl stop.
    if [ "$now" -lt "$crash_retry_after" ]; then
        return 0
    fi

    local alive_duration=$(( now - chrome_launch_time ))
    if [ "$chrome_launch_time" -gt 0 ] && [ "$alive_duration" -gt "$CRASH_WINDOW" ]; then
        crash_cooldown=$CRASH_COOLDOWN_BASE
        log "Chrome stopped after ${alive_duration}s — restarting (cooldown reset)"
    else
        log "Chrome stopped after ${alive_duration}s — next attempt in ${crash_cooldown}s"
        crash_retry_after=$(( now + crash_cooldown ))
        crash_cooldown=$(( crash_cooldown * 2 ))
        [ "$crash_cooldown" -gt "$CRASH_COOLDOWN_MAX" ] && crash_cooldown=$CRASH_COOLDOWN_MAX
        return 0
    fi

    wait_for_display
    if [ "$current_mode" = "offline" ] || [ "${auto_boot:-true}" != "true" ]; then
        launch_chrome "$offline_video_page"
    else
        launch_chrome "$main_page"
    fi
    failure_start_time=0
}

# -------------------------------------------------------------------
# CONFIG LOADING
# -------------------------------------------------------------------
# FIX: tolerate unquoted values. v6's `cut -d'"' -f2` returned the WHOLE
# LINE when a tech hand-typed auto_boot=true, silently disabling Auto-Boot.
cfg_get() {
    local key="$1" line value
    line=$(grep -E "^${key}=" "$CONFIG_FILE" 2>/dev/null | head -1)
    [ -z "$line" ] && return 1
    value="${line#*=}"
    value="${value%%#*}"                       # strip trailing comment
    value="$(echo "$value" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
    value="${value%\"}"; value="${value#\"}"   # strip surrounding quotes
    echo "$value"
}

config_error_logged=0
load_config() {
    if [ ! -f "$CONFIG_FILE" ]; then
        log "ERROR: Config missing: $CONFIG_FILE"; return 1
    fi

    local new_main new_offline new_auto new_sw
    new_main=$(cfg_get main_page)
    new_offline=$(cfg_get offline_video_page)
    new_auto=$(cfg_get auto_boot)
    new_sw=$(cfg_get force_software_rendering)

    new_auto="${new_auto:-true}"
    new_sw="${new_sw:-false}"
    new_offline="${new_offline:-http://127.0.0.1:${KIOSK_SERVER_PORT}/offline.html}"

    if [ -z "$new_main" ]; then
        # Rate-limit this: v6 logged it every 5 seconds forever.
        if [ "$config_error_logged" -eq 0 ]; then
            log "ERROR: main_page is not set in $CONFIG_FILE — keeping previous value"
            config_error_logged=1
        fi
        return 1
    fi
    config_error_logged=0

    if [ "$new_main" != "${main_page:-}" ] || \
       [ "$new_offline" != "${offline_video_page:-}" ] || \
       [ "$new_auto" != "${auto_boot:-}" ]; then
        log "Config → Main: $new_main | Fallback: $new_offline | Auto-Boot: $new_auto"
    fi

    main_page="$new_main"
    offline_video_page="$new_offline"
    auto_boot="$new_auto"
    force_software_rendering="$new_sw"
    detect_source_type
    return 0
}

# -------------------------------------------------------------------
# DISPLAY SETUP
# -------------------------------------------------------------------
init_display() {
    # FIX: v6 logged "OK" unconditionally, even when every call failed.
    local ok=1
    if command -v xset >/dev/null 2>&1; then
        xset s off        2>/dev/null || ok=0
        xset -dpms        2>/dev/null || ok=0
        xset s noblank    2>/dev/null || ok=0
        if [ "$ok" -eq 1 ]; then
            log "Display sleep prevention: OK"
        else
            log "WARNING: xset could not disable blanking (check DISPLAY/XAUTHORITY)"
        fi
    else
        log "WARNING: xset not found — install x11-xserver-utils"
    fi

    # Belt and braces: the desktop's own idle settings override xset, and
    # the bootstrap normally disables them. Re-assert here in case the
    # kiosk user's session was created after provisioning.
    if command -v gsettings >/dev/null 2>&1; then
        gsettings set org.gnome.desktop.session idle-delay 0 2>/dev/null || true
        gsettings set org.gnome.desktop.screensaver lock-enabled false 2>/dev/null || true
        gsettings set org.gnome.desktop.screensaver idle-activation-enabled false 2>/dev/null || true
    fi
}

start_unclutter() {
    if command -v unclutter >/dev/null 2>&1; then
        if ! pgrep -x unclutter >/dev/null 2>&1; then
            # 5s (was 1s) so a technician's cursor doesn't vanish mid-click.
            unclutter -idle 5 &
            log "Cursor hiding: started"
        fi
    fi
}

# -------------------------------------------------------------------
# NIGHTLY REFRESH
# -------------------------------------------------------------------
# FIX #4: this used to kill Chrome and delete its profile, logging the
# client out of their own dashboard. Now it just reloads the page.
check_nightly_restart() {
    local current_hour current_day
    current_hour=$(date '+%H')
    current_day=$(date '+%Y-%m-%d')

    if [ "$current_hour" = "$nightly_restart_hour" ] && \
       [ "$current_day" != "$last_restart_day" ]; then
        log "========== NIGHTLY REFRESH (uptime: $(uptime_str) | switches: $mode_switch_count) =========="
        last_restart_day="$current_day"

        if ! check_kiosk_server; then
            start_kiosk_server || log "Nightly: kiosk server still down"
        fi

        # Re-navigate to whatever should be on screen. Keeps the session.
        local target="$offline_video_page"
        if [ "${auto_boot:-true}" = "true" ] && check_source_health; then
            target="$main_page"
            current_mode="online"
        else
            current_mode="offline"
        fi
        current_url=""              # force the swap even if unchanged
        navigate_with_fallback "$target"

        failure_start_time=0
        consecutive_failures=0
        crash_cooldown=$CRASH_COOLDOWN_BASE
    fi
}

# ===================================================================
# STARTUP
# ===================================================================
preflight_checks

log "=========================================================="
log " BM3 KIOSK v7"
log " PID: $$  |  User: $(whoami)  |  Host: $(hostname)"
log " Chrome: $CHROME_BIN"
log "=========================================================="

discover_x_env
wait_for_display

load_config || {
    log "FATAL: could not load a usable config from $CONFIG_FILE"
    exit 1
}

init_display
start_unclutter

log "Content source: $SOURCE_TYPE (from: $main_page)"

current_mode="booting"
consecutive_failures=0
last_main_page="$main_page"
last_offline_page="$offline_video_page"
last_auto_boot="$auto_boot"

start_kiosk_server || log "WARNING: kiosk server did not start — the screensaver may be unavailable"

log "Checking content availability [${SOURCE_TYPE}]..."
if [ "$auto_boot" != "true" ]; then
    log "Auto-Boot is OFF — showing the BM3 screensaver"
    launch_chrome "$offline_video_page"
    current_mode="offline"
elif check_source_health; then
    log "Content available [$CONN_STATUS] — showing the website"
    launch_chrome "$main_page"
    current_mode="online"
else
    log "Content unavailable [$CONN_STATUS] — showing the BM3 screensaver"
    launch_chrome "$offline_video_page"
    current_mode="offline"
fi

log "Startup complete — entering main loop"
log " Source:    $SOURCE_TYPE"
log " CDP port:  $CDP_PORT"
log " Cadence:   ${CHECK_INTERVAL_FAST}s while recovering, ${CHECK_INTERVAL_IDLE}s when healthy"
log " Nightly:   ${nightly_restart_hour}:00 (page reload, session preserved)"
log " Setup:     tap the hidden corner spot 5x on the kiosk"
log "=========================================================="

# ===================================================================
# MAIN LOOP
# ===================================================================
while true; do

    check_nightly_restart
    load_config || true

    # ── Config change detection ──────────────────────────────────
    if [ "$last_main_page" != "$main_page" ] || \
       [ "$last_offline_page" != "$offline_video_page" ] || \
       [ "$last_auto_boot" != "$auto_boot" ]; then
        log "Settings changed (source: $SOURCE_TYPE, auto_boot: $auto_boot)"
        last_main_page="$main_page"
        last_offline_page="$offline_video_page"
        last_auto_boot="$auto_boot"

        if [ "$auto_boot" != "true" ]; then
            navigate_to "$offline_video_page"
            current_mode="offline"
        elif check_source_health; then
            navigate_with_fallback "$main_page"
            current_mode="online"
        else
            log "New website not reachable yet [$CONN_STATUS] — showing the screensaver"
            navigate_to "$offline_video_page"
            current_mode="offline"
        fi
        failure_start_time=0
        consecutive_failures=0
        check_interval=$CHECK_INTERVAL_FAST
        mode_switch_count=$(( mode_switch_count + 1 ))
    fi

    # ── Chrome health ────────────────────────────────────────────
    if ! check_chrome_alive; then
        handle_chrome_crash
    fi

    # ── Server health ────────────────────────────────────────────
    if ! check_kiosk_server; then
        log "Kiosk server not answering — restarting it"
        start_kiosk_server || log "Kiosk server restart failed — will retry"
    fi

    # ── Auto-Boot gate ───────────────────────────────────────────
    if [ "$auto_boot" != "true" ]; then
        if [ "$current_mode" != "offline" ]; then
            log "Auto-Boot is OFF — showing the BM3 screensaver (uptime: $(uptime_str))"
            navigate_to "$offline_video_page"
            current_mode="offline"
            mode_switch_count=$(( mode_switch_count + 1 ))
        fi
        check_interval=$CHECK_INTERVAL_IDLE
        sleep "$check_interval"
        continue
    fi

    # ── Connectivity state machine ───────────────────────────────
    if check_source_health; then
        consecutive_failures=0
        failure_start_time=0

        if [ "$current_mode" != "online" ]; then
            log "Content available [$CONN_STATUS] — showing the website (uptime: $(uptime_str))"
            navigate_with_fallback "$main_page"
            current_mode="online"
            mode_switch_count=$(( mode_switch_count + 1 ))
        fi
        # FIX #8: healthy means we can stop hammering the client's server.
        check_interval=$CHECK_INTERVAL_IDLE

    else
        consecutive_failures=$(( consecutive_failures + 1 ))
        check_interval=$CHECK_INTERVAL_FAST
        should_switch=0

        case "$SOURCE_TYPE" in
            remote)
                [ "$failure_start_time" -eq 0 ] && failure_start_time=$(date +%s)
                elapsed=$(( $(date +%s) - failure_start_time ))
                log "Unreachable [$CONN_STATUS] — fail $consecutive_failures/$failure_threshold | ${elapsed}s"
                if [ "$consecutive_failures" -ge "$failure_threshold" ] && \
                   [ "$elapsed" -ge "$offline_timeout" ]; then
                    should_switch=1
                fi
                ;;
            localhost)
                log "Local server unhealthy [$CONN_STATUS] — fail $consecutive_failures/$localhost_failure_threshold"
                [ "$consecutive_failures" -ge "$localhost_failure_threshold" ] && should_switch=1
                ;;
            local_file)
                log "Local file unavailable [$CONN_STATUS]"
                should_switch=1
                ;;
            *)
                log "Unknown source [$CONN_STATUS] — fail $consecutive_failures"
                [ "$consecutive_failures" -ge "$failure_threshold" ] && should_switch=1
                ;;
        esac

        if [ "$should_switch" -eq 1 ] && [ "$current_mode" = "online" ]; then
            log "Switching to the BM3 screensaver [$CONN_STATUS] (uptime: $(uptime_str))"
            navigate_to "$offline_video_page"
            current_mode="offline"
            failure_start_time=0
            mode_switch_count=$(( mode_switch_count + 1 ))
        fi
    fi

    sleep "$check_interval"

done
