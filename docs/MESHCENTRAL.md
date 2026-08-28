# Fleet rollout via MeshCentral

How to push a kiosk update to every deployed machine, and how to get out of
it if something goes wrong.

Three scripts do the work. All are in `package/` and all are pasted into
MeshCentral → **Run Commands** (shell type: **bash**).

| Script | What it does | Changes anything? |
|---|---|---|
| `bm3-kiosk-status.sh` | Reports version, service state, hotspot, current website | No — read only |
| `bm3-kiosk-remote-update.sh` | Downloads, verifies, installs, reboots | Yes |
| `bm3-kiosk-rollback.sh` | Restores the pre-update state | Yes |

---

## Why an update needs a reboot

The corner-tap setup hotspot loads with the kiosk user's **desktop session**,
not with the systemd service. Restarting the service brings the display back
on the new version, but the client still cannot open the setup screen until
that machine logs in again. The update script therefore reboots by default.

It reboots on a short delay (15s) so MeshCentral captures the script's full
output before the machine drops off.

---

## Step 1 — Publish the release

```bash
./make-release.sh
```

Attach `dist/bm3-kiosk-v7.zip` to a GitHub Release, then note the URL and the
SHA256 the script printed.

---

## Step 2 — Prepare the update script

Edit the two lines at the top of `package/bm3-kiosk-remote-update.sh`:

```bash
PACKAGE_URL="https://github.com/<OWNER>/<REPO>/releases/download/v7.0.0/bm3-kiosk-v7.zip"
EXPECTED_SHA256="<the checksum make-release.sh printed>"
```

The checksum is not optional in practice. Without it, a truncated download or
an HTML error page saved as `.zip` could be half-installed. With it, the
script refuses and the kiosk is untouched.

*Private repository?* Use `bm3-kiosk-remote-update-private.sh` instead — see
its header.

---

## Step 3 — Survey the fleet

Select the kiosk device group → **Run Commands** → paste
`bm3-kiosk-status.sh` → **bash** → Run.

One line per kiosk:

```
STATUS: kiosk-04 | v=6-or-earlier | service=active/enabled | hotspot=not-installed | autoboot=true | uptime=71h | log_errors=0 | last_update=none
   website : https://acme-corp-event.com/display
   showing : https://acme-corp-event.com/display
   ATTENTION: NEEDS-V7-UPDATE
```

Flags worth acting on:

| Flag | Meaning |
|---|---|
| `NEEDS-V7-UPDATE` | Still on v6 or earlier |
| `SERVICE-NOT-RUNNING` | Display is down right now |
| `HOTSPOT-NEEDS-REBOOT` | v7 installed but not rebooted yet — setup unreachable |
| `NO-SETUP-HOTSPOT` | v7 files missing the hotspot; re-run the update |
| `not-a-bm3-kiosk` | Not a kiosk — the update script will skip it safely |

Do this before you change anything. It tells you what you're about to touch.

---

## Step 4 — Verify the download works from a kiosk

Pick one device → **Terminal**:

```bash
curl -fsSL -o /tmp/t.zip "<YOUR PACKAGE_URL>" && \
  sha256sum /tmp/t.zip && unzip -tq /tmp/t.zip && echo "DOWNLOAD OK" ; rm -f /tmp/t.zip
```

The checksum must match, and `DOWNLOAD OK` must appear. If this fails, the
rollout will fail on every kiosk — fix the hosting first.

---

## Step 5 — Pilot on one kiosk

Pick a kiosk that is **not** at a live event. Device → **Run Commands** →
paste the edited update script → **bash** → Run.

Look for the final line:

```
RESULT: OK | kiosk-04 | v7 installed, website preserved (https://acme.com/display), rebooting in 15s
```

Possible results:

| Result | Meaning |
|---|---|
| `OK` | Installed, rebooting |
| `SKIPPED` | Already v7, or not a kiosk — nothing changed |
| `FAILED` | Nothing installed; message says why; kiosk left as it was |

Wait ~90 seconds, re-run the status script, and expect `v=7`,
`service=active`, `hotspot=running`.

**Then physically check that kiosk:** tap the top-left corner five times and
confirm the setup screen opens. This is the part that cannot be verified
remotely.

---

## Step 6 — The rest of the fleet

Same paste, device **group** selected instead of one device. MeshCentral runs
it in parallel.

For a large fleet, prefer batches — it limits the blast radius and avoids
every kiosk hitting the download at once.

---

## If a kiosk goes wrong

Paste `bm3-kiosk-rollback.sh` at that device.

```
RESULT: OK | kiosk-04 | rolled back to version unknown(v6 or earlier), rebooting in 15s
```

It restores from `/opt/bm3-updates/backup-pre-v7`, which the update script
writes **once** and never overwrites — so a rollback still works even if the
update was run more than once. Rollback also saves the current state first,
so it is itself reversible.

The rollback starts the display before rebooting, so a failed reboot cannot
leave a kiosk on a black screen.

---

## Options

Set these as environment variables ahead of the script in Run Commands, e.g.
`NO_REBOOT=1 bash ...` — or just edit the values in the file.

| Variable | Effect |
|---|---|
| `NO_REBOOT=1` | Install without rebooting. Display returns; setup stays unreachable until next reboot. |
| `FORCE=1` | Re-install even if the kiosk already reports v7 |
| `REBOOT_DELAY=60` | Longer pause before rebooting |
| `KEEP_CONFIG=1` | *(rollback only)* keep the current website setting instead of the backed-up one — use if the client changed their URL after the update |
| `BACKUP=/opt/bm3-updates/backup-20260826-143000` | *(rollback only)* restore a specific snapshot |

---

## Where things are on a kiosk

```
/home/kiosk/kiosk_config.cfg          the client's settings
/home/kiosk/kiosk.log                 kiosk activity log
/home/kiosk/.bm3-kiosk-version        version marker
/opt/bm3-updates/last-update-status   result of the last update
/opt/bm3-updates/update-<stamp>.log   full log of that update
/opt/bm3-updates/backup-pre-v7        pre-upgrade snapshot (for rollback)
/opt/bm3-updates/backup-latest        most recent snapshot
```

If an update failed and you want detail:

```bash
cat /opt/bm3-updates/last-update-status
tail -60 "$(sed -n 's/^log=//p' /opt/bm3-updates/last-update-status)"
```

---

## Notes and cautions

- **MeshCentral agents run as root** on Linux, which is what these scripts
  need. Confirm on your setup with a `whoami` in Run Commands before the
  pilot.
- **The update is safe to re-run.** It skips a kiosk already on v7 unless
  `FORCE=1`, and it refuses to touch a machine that isn't a BM3 kiosk.
- **Don't push to a kiosk that's live at an event.** The reboot takes it
  down for around a minute.
- **Disk space:** the script needs ~200 MB free and checks first.
- **Old update folders** accumulate under `/opt/bm3-updates/`. Each is a few
  MB. Clear out ones you no longer need for rollback:
  `rm -rf /opt/bm3-updates/20*` (leave the `backup-*` directories alone).
