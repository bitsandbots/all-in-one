#!/usr/bin/env bash
# Trusted-proxy updater with docker/curl stubbed; no root or network needed.
set -euo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"

cat >"$T/bin/docker" <<'STUB'
#!/bin/bash
case "$*" in
ps*) echo nextcloud-aio-nextcloud ;;
*"config:system:get trusted_proxies 11") echo "$SLOT_VALUE" ;;
*"config:system:get trusted_proxies") printf '127.0.0.1\n%s\n' "$SLOT_VALUE" ;;
*config:system:set*) echo "$*" >>"$STUB_DIR/sets" ;;
*notify_push:self-test) exit "${SELFTEST_RC:-0}" ;;
esac
STUB
cat >"$T/bin/curl" <<'STUB'
#!/bin/bash
case "$*" in
*ipify*) echo "$IP_A" ;;
*amazonaws*) echo "$IP_B" ;;
*) echo "$IP_C" ;;
esac
STUB
printf '#!/bin/bash\necho "$*" >>"%s/alerts"\n' "$T" >"$T/notify"
chmod +x "$T/bin/docker" "$T/bin/curl" "$T/notify"

run() { # slot-value ip-a ip-b ip-c [selftest-rc]
    rm -f "$T/sets"
    env PATH="$T/bin:$PATH" STUB_DIR="$T" SLOT_VALUE="$1" IP_A="$2" IP_B="$3" IP_C="$4" \
        SELFTEST_RC="${5:-0}" NC_BACKUP_LOCK="$T/lock" NC_ALERT_NOTIFY="$T/notify" \
        NC_ALERT_USER="$(id -un)" NC_RETEST_MARKER="$T/retest" bash "$SCRIPTS/patch-trusted-proxy-wan-ip.sh" --quiet >"$T/out" 2>&1
}
fail() { echo "FAIL: $*"; cat "$T/out"; exit 1; }
unchanged() { [ ! -f "$T/sets" ] || fail "$1: config was written"; }

run 8.8.8.8 1.1.1.1 1.1.1.1 1.1.1.1 || fail "update exit"
grep -q 'trusted_proxies 11 --value=1.1.1.1' "$T/sets" || fail "update not written"
run 1.1.1.1 1.1.1.1 1.1.1.1 1.1.1.1 || fail "no-op exit"
unchanged no-op
[ ! -s "$T/out" ] || fail "no-op not quiet"
run 8.8.8.8 9.9.9.9 1.1.1.1 1.1.1.1 || fail "2-of-3 exit"
grep -q 'value=1.1.1.1' "$T/sets" || fail "2-of-3 picked wrong IP"
run 8.8.8.8 9.9.9.9 1.1.1.1 8.8.4.4 && fail "disagreement should fail"
unchanged disagreement
run 8.8.8.8 192.168.0.1 192.168.0.1 '<html>' && fail "private/garbage should fail"
unchanged private
run 172.19.0.0/16 1.1.1.1 1.1.1.1 1.1.1.1 && fail "foreign slot should fail"
unchanged foreign-slot
run 8.8.8.8 1.1.1.1 1.1.1.1 1.1.1.1 2 && fail "self-test failure should exit non-zero"
[ -e "$T/retest" ] || fail "no retest marker"
rm -f "$T/alerts"
run 1.1.1.1 1.1.1.1 1.1.1.1 1.1.1.1 2 && fail "persistent failure should stay non-zero"
[ ! -f "$T/alerts" ] || fail "repeat failure alerted again"
run 1.1.1.1 1.1.1.1 1.1.1.1 1.1.1.1 || fail "recovery exit"
grep -q recovered "$T/alerts" || fail "no recovery alert"
[ ! -e "$T/retest" ] || fail "marker not cleared"
exec 8>"$T/lock"
flock -n 8
run 8.8.8.8 1.1.1.1 1.1.1.1 1.1.1.1 || fail "backup skip exit"
unchanged backup-lock
echo "PASS: trusted-proxy updater"
