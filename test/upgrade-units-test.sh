#!/bin/sh
# A one-shot job the package never starts (debian/rules: dh_installsystemd --no-start) must not be
# stopped by an upgrade either (--no-stop-on-upgrade): Settings > Updates' Install now upgrades
# sg-session from inside sg-update-install.service, and the preinst's "stop" ended that very job half
# way, as it once did sg-undo-update's; and for a unit an older system lacks, the stop only logged
# "Failed to stop ...: Unit ... not loaded" in the upgrade (i1295).
#   sh test/upgrade-units-test.sh [--mutant]   (--mutant: sg-update-install's flag taken away: must fail)
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
RULES="$HERE/debian/rules"
if [ "${1:-}" = --mutant ]; then
    T=$(mktemp); trap 'rm -f "$T"' EXIT
    sed '/sg-update-install.service/s/ --no-stop-on-upgrade//' "$RULES" > "$T"; RULES=$T
fi
RC=0; n=0
for line in $(grep -E '^\s*dh_installsystemd .*--no-start' "$RULES" | tr ' \t' '#'); do
    l=$(printf '%s' "$line" | tr '#' ' ')
    unit=$(printf '%s\n' "$l" | sed -n 's/.*--name=\([^ ]*\).*/\1.service/p')
    [ -n "$unit" ] || unit=$(printf '%s\n' "$l" | awk '{print $NF}')
    f="$HERE/systemd/$unit"
    [ -f "$f" ] || { echo "FAIL  $unit: no systemd/$unit"; RC=1; continue; }
    grep -qx 'Type=oneshot' "$f" || continue
    n=$((n + 1))
    case "$l" in *--no-stop-on-upgrade*) ;; *) echo "FAIL  $unit (a one-shot job, never started by the package) is stopped by an upgrade"; RC=1 ;; esac
done
[ "$n" -ge 10 ] || { echo "FAIL  only $n one-shot units found in debian/rules"; RC=1; }
[ $RC = 0 ] && echo "PASS  $n one-shot jobs the package never starts are not stopped by an upgrade either"
exit $RC
