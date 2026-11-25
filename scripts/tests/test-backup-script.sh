#!/usr/bin/env bash
# Full run of backup-nextcloud.sh with docker stubbed and temp dirs: it must exit 0
# and print its summary both with and without a rotation, hold the backup lock while
# it runs, and refuse to run twice. Needs root (the script does): sudo $0
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "run with sudo (docker is stubbed)"; exit 2; }
SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir "$T/bin" "$T/run" "$T/data" "$T/backups"
echo HARNESS >"$T/data/file"
echo "chat HARNESS_chat HARNESS_chatkey" >"$T/keys"

cat >"$T/bin/docker" <<'STUB'
#!/bin/bash
case "$*" in
ps*--filter*) echo nextcloud-aio-nextcloud ;;
ps*) echo nextcloud-aio-nextcloud ;;
*pg_dump*)
    # Mid-backup: someone else must not be able to take the lock.
    flock -n "$NC_BACKUP_LOCK" true && echo free >"$STUB_DIR/lockstate" || echo held >"$STUB_DIR/lockstate"
    echo "-- HARNESS dump" ;;
run*)
    for a in "$@"; do [[ $a == *:/backup ]] && dir=${a%:/backup}; [[ $a == /backup/* ]] && name=${a#/backup/}; done
    echo HARNESS | gzip >"$dir/$name" ;;
*group:list*) echo '{"admin":[]}' ;;
*app:list*) printf 'Enabled:\n  - assistant: 1\n  - integration_openai: 1\n' ;;
esac
STUB
printf '#!/bin/sh\nexit 0\n' >"$T/bin/sleep"
chmod +x "$T/bin/docker" "$T/bin/sleep"

export PATH="$T/bin:$PATH" STUB_DIR="$T" NC_RUN_DIR="$T/run" NC_BACKUP_LOCK="$T/lock" \
    NC_SHIM_KEY_FILE="$T/keys" NC_ALERT_NOTIFY=/bin/true NC_ALERT_USER=root \
    BACKUP_DIR="$T/backups" NC_DATA_DIR="$T/data" REQUIRE_MOUNT='' SKIP_DATA=false \
    BACKUP_RETENTION_DAYS=7 ASSISTANT_BACKEND=shim
# Safety: never run the real script against a real docker.
[[ "$(command -v docker)" == "$T/bin/docker" ]] || { echo "FAIL: docker stub not in effect"; exit 1; }

fail() { echo "FAIL: $*"; echo "$out"; exit 1; }
backup() { rc=0; out=$(bash "$SCRIPTS/backup-nextcloud.sh" "$@" 2>&1) || rc=$?; }
make_old() { mkdir "$T/backups/HARNESS_old" && touch -d '20 days ago' "$T/backups/HARNESS_old"; }

backup
[[ $rc -eq 0 && $out == *"Nothing to rotate"* && $out == *"Backup complete"* ]] || fail "no-rotation run (rc=$rc)"
[[ $(cat "$T/lockstate") == held ]] || fail "lock not held during backup"
flock -n "$T/lock" true || fail "lock not released after backup"
echo "PASS: nothing to rotate -> exit 0 + summary; lock held, then released"

sleep 1; /bin/sleep 1 # distinct timestamp directory
make_old
backup
[[ $rc -eq 0 && $out == *"Removed: "*HARNESS_old* && $out == *"Backup complete"* ]] || fail "rotation run (rc=$rc)"
[[ ! -e "$T/backups/HARNESS_old" ]] || fail "old backup not removed"
echo "PASS: rotation -> exit 0 + summary"

make_old
backup --dry-run
[[ $rc -eq 0 && -d "$T/backups/HARNESS_old" ]] || fail "dry run (rc=$rc)"
echo "PASS: dry run deletes nothing"

exec 8>"$T/lock"
flock -n 8
backup
[[ $rc -ne 0 && $out == *"Another backup is already running"* && -d "$T/backups/HARNESS_old" ]] || fail "concurrent run (rc=$rc)"
echo "PASS: second backup refused, nothing touched"
