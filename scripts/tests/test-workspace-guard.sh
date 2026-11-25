#!/usr/bin/env bash
# The AI Workspace warning must be silent while the backup lock is held, and fire
# otherwise. Runs the real heal script with docker/python3 stubbed; no root needed.
set -euo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir "$T/bin" "$T/run"

cat >"$T/bin/docker" <<'STUB'
#!/bin/bash
case "$*" in
ps*) echo nextcloud-aio-nextcloud ;;
*group:list*) echo '{"admin":["HARNESS_admin"]}' ;;
*user:setting*) echo HARNESS_userkey ;;
*app:list*) printf 'Enabled:\n  - assistant: 1\n  - integration_openai: 1\n' ;;
*"config:app:get integration_openai url"*) echo http://stale.invalid ;;
*config:app:set*) echo "$*" >>"$STUB_DIR/sets" ;;
esac
STUB
# The workspace check fails (exit 1); the admin-list JSON parse uses the real python3.
cat >"$T/bin/python3" <<STUB
#!/bin/bash
[ "\$1" = "-B" ] && exit 1
exec $(command -v python3) "\$@"
STUB
printf '#!/bin/bash\necho "$*" >>"%s/alerts"\n' "$T" >"$T/notify"
chmod +x "$T/bin/docker" "$T/bin/python3" "$T/notify"
echo "chat HARNESS_chat HARNESS_chatkey" >"$T/keys"

heal() {
    env PATH="$T/bin:$PATH" STUB_DIR="$T" ASSISTANT_BACKEND=shim NC_RUN_DIR="$T/run" \
        NC_BACKUP_LOCK="$T/lock" NC_SHIM_KEY_FILE="$T/keys" NC_ALERT_NOTIFY="$T/notify" \
        NC_ALERT_USER="$(id -un)" bash "$SCRIPTS/patch-assistant-litellm-url.sh" --quiet
}
fail() { echo "FAIL: $*"; exit 1; }

# Backup running: no warning, no alert, routing still repaired.
exec 8>"$T/lock"
flock -n 8
out=$(heal)
[[ "$out" != *"AI Workspace"* ]] || fail "warned during backup"
[[ ! -e "$T/alerts" ]] || fail "alerted during backup"
grep -q 'integration_openai url' "$T/sets" || fail "routing not repaired during backup"
echo "PASS: backup running -> quiet, routing repaired"

# An existing marker must survive a skipped check.
echo HARNESS_admin >"$T/run/nc-assistant-workspaces.alerted"
heal >/dev/null
[[ -e "$T/run/nc-assistant-workspaces.alerted" ]] || fail "marker cleared during backup"
rm "$T/run/nc-assistant-workspaces.alerted"
echo "PASS: backup running -> marker preserved"

# Lock released: a real failure warns and alerts.
exec 8>&-
out=$(heal)
[[ "$out" == *"no working AI Workspace"* ]] || fail "no warning without backup"
grep -q 'AI Workspace' "$T/alerts" || fail "no alert without backup"
echo "PASS: no backup -> warns and alerts"
