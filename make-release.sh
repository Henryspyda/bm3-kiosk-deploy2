#!/bin/bash
# ═══════════════════════════════════════════════════════════════════
# make-release.sh — build the release zip that the fleet downloads.
#
#   ./make-release.sh            build from package/ as-is
#   ./make-release.sh v7.0.1     also stamp a version into the name
#
# Output lands in dist/ along with a .sha256 file. The printed checksum
# is what you paste into the release notes and into the top of
# bm3-kiosk-remote-update.sh — the kiosks verify it before installing.
# ═══════════════════════════════════════════════════════════════════

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACKAGE_DIR="${REPO_ROOT}/package"
DIST_DIR="${REPO_ROOT}/dist"
STAGE_DIR="${DIST_DIR}/.stage"
PKG_NAME="bm3-kiosk-v7"
ZIP_NAME="${PKG_NAME}.zip"

echo ""
echo "═══════════════════════════════════════════"
echo " Building BM3 Kiosk release"
echo "═══════════════════════════════════════════"
echo ""

[ -d "$PACKAGE_DIR" ] || { echo "ERROR: package/ not found"; exit 1; }
command -v zip >/dev/null 2>&1 || { echo "ERROR: 'zip' is not installed (sudo apt install zip)"; exit 1; }

# ── Sanity checks: refuse to ship something obviously broken ───────
echo "Checking the package..."
missing=0
for f in install.sh bm3-kiosk-bootstrap.sh start-kiosk-v7.sh kiosk.service \
         kiosk_config.cfg kiosk-shell/kiosk-server.py kiosk-shell/kiosk-navigate.py \
         kiosk-shell/kiosk-setup-gui.py kiosk-shell/kiosk-hotspot.py \
         kiosk-shell/offline.html kiosk-shell/media-player.html \
         kiosk-shell/BM3_Screen_Saver.gif kiosk-shell/bm3-kiosk-setup-icon.png \
         kiosk-shell/BM3-Kiosk-Setup.desktop kiosk-shell/bm3-kiosk-hotspot.desktop; do
    if [ ! -e "${PACKAGE_DIR}/${f}" ]; then
        echo "  MISSING: ${f}"
        missing=1
    fi
done
[ "$missing" -eq 0 ] || { echo ""; echo "ERROR: package is incomplete — not building"; exit 1; }
echo "  All required files present"

echo "Syntax-checking shell scripts..."
for s in "${PACKAGE_DIR}"/*.sh; do
    bash -n "$s" || { echo "ERROR: syntax error in $(basename "$s")"; exit 1; }
done
echo "  OK"

echo "Compile-checking Python..."
if command -v python3 >/dev/null 2>&1; then
    for p in "${PACKAGE_DIR}"/kiosk-shell/*.py; do
        python3 -m py_compile "$p" 2>/dev/null \
            || { echo "ERROR: $(basename "$p") does not compile"; exit 1; }
    done
    find "$PACKAGE_DIR" -name '__pycache__' -type d -exec rm -rf {} + 2>/dev/null || true
    echo "  OK"
else
    echo "  SKIPPED (python3 not found)"
fi

# ── Stage a clean copy ─────────────────────────────────────────────
echo "Staging..."
rm -rf "$STAGE_DIR"
mkdir -p "${STAGE_DIR}/${PKG_NAME}"
cp -a "${PACKAGE_DIR}/." "${STAGE_DIR}/${PKG_NAME}/"

# Strip anything that should never ship
find "${STAGE_DIR}" \( -name '__pycache__' -o -name '*.pyc' -o -name '.DS_Store' \
     -o -name '*.swp' -o -name '*.orig' -o -name '*.rej' \) -exec rm -rf {} + 2>/dev/null || true

chmod +x "${STAGE_DIR}/${PKG_NAME}"/*.sh
chmod +x "${STAGE_DIR}/${PKG_NAME}"/kiosk-shell/*.py
mkdir -p "${STAGE_DIR}/${PKG_NAME}/kiosk-shell/media"

# ── Zip ────────────────────────────────────────────────────────────
echo "Packing..."
rm -f "${DIST_DIR}/${ZIP_NAME}" "${DIST_DIR}/${ZIP_NAME}.sha256"
( cd "$STAGE_DIR" && zip -r -q "../${ZIP_NAME}" "$PKG_NAME" )
rm -rf "$STAGE_DIR"

# ── Verify what we just built ──────────────────────────────────────
echo "Verifying the zip..."
unzip -tq "${DIST_DIR}/${ZIP_NAME}" >/dev/null || { echo "ERROR: built zip is corrupt"; exit 1; }
unzip -l "${DIST_DIR}/${ZIP_NAME}" | grep -q "${PKG_NAME}/install.sh" \
    || { echo "ERROR: install.sh missing from the zip"; exit 1; }
echo "  OK"

SHA="$(sha256sum "${DIST_DIR}/${ZIP_NAME}" | awk '{print $1}')"
BYTES="$(stat -c '%s' "${DIST_DIR}/${ZIP_NAME}")"
printf '%s  %s\n' "$SHA" "$ZIP_NAME" > "${DIST_DIR}/${ZIP_NAME}.sha256"

VERSION_LABEL="${1:-v7.0.0}"

echo ""
echo "═══════════════════════════════════════════"
echo " Release built"
echo "═══════════════════════════════════════════"
echo ""
echo "  file    : dist/${ZIP_NAME}"
echo "  size    : ${BYTES} bytes"
echo "  sha256  : ${SHA}"
echo ""
echo " ⚠ The checksum above belongs to THIS build only. Zip files embed"
echo "   timestamps, so building again produces a different checksum for"
echo "   identical content. Upload the zip you just built, and use the"
echo "   checksum printed here. If you rebuild, re-read the new checksum."
echo "   (It is also saved in dist/${ZIP_NAME}.sha256.)"
echo ""
echo " NEXT STEPS"
echo "  1. GitHub → Releases → Draft a new release"
echo "  2. Tag: ${VERSION_LABEL}"
echo "  3. Attach dist/${ZIP_NAME}"
echo "  4. Put this line in the release notes:"
echo "        SHA256: ${SHA}"
echo "  5. Publish, then set these two lines at the top of"
echo "     package/bm3-kiosk-remote-update.sh before pushing to the fleet:"
echo ""
echo "        PACKAGE_URL=\"https://github.com/<OWNER>/<REPO>/releases/download/${VERSION_LABEL}/${ZIP_NAME}\""
echo "        EXPECTED_SHA256=\"${SHA}\""
echo ""
