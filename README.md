# BM3 Kiosk

Digital-signage kiosk software for Brand M3dia. An Ubuntu machine boots
straight into a full-screen browser showing a client's website, with a
branded BM3 screensaver whenever that website can't be shown.

The client sets their own website from the kiosk itself — no keyboard, no
mouse, no terminal.

---

## What's in here

```
package/                  the kiosk software (this is what ships)
  bm3-kiosk-bootstrap.sh    provision a blank Ubuntu machine (one command)
  install.sh                install/upgrade on a machine that's already set up
  start-kiosk-v7.sh         the watchdog that runs the display
  kiosk.service             systemd unit
  kiosk_config.cfg          settings template
  kiosk-shell/              the browser-side pieces + setup screen
  bm3-kiosk-remote-update.sh  push an update to a fleet via MeshCentral
  bm3-kiosk-rollback.sh       undo an update on one kiosk
  bm3-kiosk-status.sh         read-only health report, safe to run fleet-wide
  README_DEPLOY.md          full install + troubleshooting reference

docs/
  MESHCENTRAL.md            fleet rollout runbook

make-release.sh           builds the release zip and prints its checksum
CHANGELOG.md              what changed, and why
```

---

## Installing on a single machine

Fresh Ubuntu Desktop machine:

```bash
cd package
sudo bash bm3-kiosk-bootstrap.sh
sudo reboot
```

Machine that already runs BM3 Kiosk:

```bash
cd package
sudo bash install.sh
sudo reboot
```

Full detail, including troubleshooting: [`package/README_DEPLOY.md`](package/README_DEPLOY.md).

---

## How a client changes their website

**Tap the top-left corner of the kiosk screen 5 times.** The setup screen
opens on top of the browser with its own on-screen keyboard. Type the
address, press Save, press Close.

A countdown appears from the third tap, so someone who knows the gesture
can see it working. Anyone who doesn't will never see anything.

---

## Cutting a release

Releases are what the fleet actually downloads, so the zip is built from a
tagged commit rather than kept in the repo.

```bash
./make-release.sh
```

That produces `dist/bm3-kiosk-v7.zip` and prints its SHA256. Then:

1. GitHub → **Releases** → **Draft a new release**
2. Tag: `v7.0.0` (create it if it doesn't exist)
3. Attach `dist/bm3-kiosk-v7.zip`
4. Paste the SHA256 into the release notes — the fleet update script pins it
5. Publish

The download URL is then:

```
https://github.com/<OWNER>/<REPO>/releases/download/v7.0.0/bm3-kiosk-v7.zip
```

**Never replace a file at an existing release URL.** Kiosks pin the
checksum; changing the file behind a URL makes every update fail. New
version → new tag → new URL → new checksum.

**The checksum is per-build, not per-version.** Zip files embed timestamps,
so running `make-release.sh` twice on identical source gives two different
checksums. Always upload the zip you just built and use the checksum that
same run printed — don't reuse one from an earlier build. It's also written
to `dist/bm3-kiosk-v7.zip.sha256` so you can check it later:

```bash
cd dist && sha256sum -c bm3-kiosk-v7.zip.sha256
```

---

## Rolling out to the fleet

See [`docs/MESHCENTRAL.md`](docs/MESHCENTRAL.md). Short version: survey with
`bm3-kiosk-status.sh`, pilot on one kiosk, then push to the device group.

---

## Repository visibility — read this before you push

The fleet update script downloads the release asset with a plain
unauthenticated request. That's deliberate: it keeps the script simple and
avoids putting a credential into MeshCentral.

That works **only if the repository is public.** Two options:

**Public repo.** Simplest. Anyone can read the kiosk source. For shell and
Python glue around Chrome this is usually an acceptable trade.

**Private repo.** Source stays private, but release downloads then need a
token. Use `package/bm3-kiosk-remote-update-private.sh` instead — it takes a
fine-grained, read-only GitHub token. Instructions are in the header of that
file.

Either way the pinned SHA256 means nobody can feed your kiosks a tampered
package, even if they find the URL.

---

## Requirements

- Ubuntu Desktop 22.04 or 24.04 (needs a graphical session; Server won't work)
- Internet during install (to fetch Google Chrome)
- A dedicated `kiosk` user — the bootstrap script creates it

---

© Brand M3dia. All rights reserved. See [NOTICE](NOTICE).
