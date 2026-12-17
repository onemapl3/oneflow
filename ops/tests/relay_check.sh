#!/bin/bash
# Every check of the relay (ops/relay/) in one go, with a table of what passed: run after a batch of changes, and before
# putting a new relay.py / space.py / model_proxy.py / traffic_guard.py on a server.
#   ops/tests/relay_check.sh            from the repo root
cd "$(dirname "$0")/../.." || exit 1
fail=0
rows=()
for t in relay_tenants_test relay_signup_test relay_official_local_test relay_limits_test relay_pairing_test relay_space_test relay_lan_test relay_jobs_test; do
  log=$(mktemp)
  start=$(date +%s)
  if python3 "ops/tests/$t.py" . >"$log" 2>&1; then r=PASS; else r=FAIL; fail=1; fi
  rows+=("$(printf '%-26s %s  %3ss' "$t" "$r" $(( $(date +%s) - start )))")
  [ "$r" = FAIL ] && { echo "== $t"; grep -E "FAIL|Error|assert" "$log" | head -20; }
  rm -f "$log"
done
printf '%s\n' "${rows[@]}"
exit $fail
