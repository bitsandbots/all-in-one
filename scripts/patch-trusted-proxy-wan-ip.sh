#!/bin/bash
# Nextcloud AIO — keep this host's public IP in trusted_proxies.
#
# Why: LAN clients using the public hostname can arrive with the router's WAN IP as
# source (NAT hairpin), so notify_push needs that IP trusted. The ISP can change it.
#
# Usage: patch-trusted-proxy-wan-ip.sh [--quiet]
#   Without --quiet the notify_push self-test always runs.
#   --quiet (cron): silent unless the IP changed or something failed; self-test
#   runs only after a change, then on every run until it passes.

set -euo pipefail

QUIET=false
[ "${1:-}" = "--quiet" ] && QUIET=true

NC_CONTAINER="nextcloud-aio-nextcloud"
SLOT=11 # owned by this script; AIO's entrypoint writes only 0, 1, 2 and 10
BACKUP_LOCK="${NC_BACKUP_LOCK:-/run/nextcloud-backup.lock}"
RETEST="${NC_RETEST_MARKER:-/var/lib/nextcloud-trusted-proxy.retest}"
# shellcheck source=lib-alert.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-alert.sh"

log() { echo "$(date -u '+%Y-%m-%d %H:%M:%S UTC') $*"; }
OCC=(docker exec --user www-data "$NC_CONTAINER" php occ)

is_public_ipv4() {
    python3 -I -c 'import sys,ipaddress; a=ipaddress.IPv4Address(sys.argv[1]); sys.exit(not a.is_global or a.is_multicast)' "$1" 2>/dev/null
}

if ! flock -n "$BACKUP_LOCK" true; then
    $QUIET || log "SKIP: backup running"
    exit 0
fi
if ! docker ps --format '{{.Names}}' | grep -qx "$NC_CONTAINER"; then
    $QUIET && exit 0
    log "ERROR: $NC_CONTAINER not running"
    exit 1
fi

# The value becomes a *trusted* proxy, so one lookup service is not enough: need two to agree.
declare -A VOTES=()
WAN=""
for src in https://api.ipify.org https://checkip.amazonaws.com https://icanhazip.com; do
    ip=$(curl -4 -fsS -m 10 "$src" 2>/dev/null | tr -d '[:space:]') || continue
    is_public_ipv4 "$ip" || continue
    VOTES[$ip]=$((${VOTES[$ip]:-0} + 1))
    if [ "${VOTES[$ip]}" -ge 2 ]; then
        WAN=$ip
        break
    fi
done
if [ -z "$WAN" ]; then
    # Usually a brief internet outage; the next run retries.
    log "ERROR: no two lookup services agreed on a public IPv4, nothing changed"
    exit 1
fi

# A failed read must abort (set -e): an empty list would look like a free slot.
PROXIES=$("${OCC[@]}" config:system:get trusted_proxies)
OLD=$("${OCC[@]}" config:system:get trusted_proxies "$SLOT" 2>/dev/null || true)

CHANGED=false
if ! grep -qxF "$WAN" <<<"$PROXIES"; then
    if [ -n "$OLD" ] && ! is_public_ipv4 "$OLD"; then
        log "ERROR: trusted_proxies $SLOT holds '$OLD', not a public IPv4; refusing to overwrite"
        nc_alert medium "Nextcloud public IP is $WAN but trusted_proxies $SLOT is in use by '$OLD'; fix by hand"
        exit 1
    fi
    log "DRIFT DETECTED: public IP $WAN not trusted (slot $SLOT was '${OLD:-empty}'), updating"
    "${OCC[@]}" config:system:set trusted_proxies "$SLOT" --value="$WAN"
    CHANGED=true
    touch "$RETEST"
elif $QUIET && [ ! -e "$RETEST" ]; then
    exit 0
else
    log "ALREADY CORRECT: $WAN is trusted"
fi

if "${OCC[@]}" notify_push:self-test; then
    log "OK: notify_push self-test passed"
    if $CHANGED; then
        nc_alert low "Nextcloud trusted proxy updated to new public IP $WAN (was ${OLD:-empty}); notify_push self-test passed"
    elif [ -e "$RETEST" ]; then
        nc_alert low "Nextcloud notify_push self-test recovered (public IP $WAN)"
    fi
    rm -f "$RETEST"
else
    log "ERROR: notify_push self-test failed"
    # Alert once per failure streak; the marker makes later quiet runs retest.
    if $CHANGED || [ ! -e "$RETEST" ]; then
        nc_alert medium "Nextcloud notify_push self-test failed (public IP $WAN, changed=$CHANGED)"
    fi
    touch "$RETEST"
    exit 1
fi
