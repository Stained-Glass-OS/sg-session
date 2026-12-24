#!/bin/sh
# ClamAV's own on-access scanner (clamav-clamonacc.service) is not enabled:
# as Debian ships it, it failed at every boot (i1748), and SG Defender is the
# real-time protection. Real systemctl on a scratch root: a machine as
# clamav-daemon left it, by our preset (images) and by the package's upgrade
# step (sg_clamonacc_off); an administrator's configured one stays.
# Mutant: --mutant (sg_clamonacc_off does nothing).
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
command -v systemctl >/dev/null || { echo "SKIP: no systemctl"; exit 77; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
U=clamav-clamonacc.service
machine() {   # NAME: a root with the unit enabled, as after clamav-daemon's postinst
    R="$T/$1"; W="$R/etc/systemd/system/multi-user.target.wants"
    mkdir -p "$R/usr/lib/systemd/system" "$R/usr/lib/systemd/system-preset" "$R/etc/clamav" "$W"
    printf '[Service]\nExecStart=/usr/sbin/clamonacc -F\n[Install]\nWantedBy=multi-user.target\n' > "$R/usr/lib/systemd/system/$U"
    printf 'User clamav\nOnAccessMaxFileSize 5M\n' > "$R/etc/clamav/clamd.conf"
    ln -s "/usr/lib/systemd/system/$U" "$W/$U"
}
enabled() { [ -L "$W/$U" ]; }
# the function alone: sg-common.sh as a whole is for an installed machine
sed -n '/^sg_clamonacc_off() {/,/^}/p' "$HERE/lib/sg-common.sh" > "$T/fn.sh"
[ "${1:-}" = --mutant ] && echo 'sg_clamonacc_off() { :; }' > "$T/fn.sh"
grep -q sg_clamonacc_off "$T/fn.sh" || { fail "no sg_clamonacc_off in sg-common.sh"; echo 'sg_clamonacc_off() { :; }' > "$T/fn.sh"; }
. "$T/fn.sh"

machine image; cp "$HERE/config/preset/50-stained-glass.preset" "$R/usr/lib/systemd/system-preset/"
systemctl --root="$R" preset "$U" >/dev/null 2>&1
enabled && fail "a new image enables $U" || pass "a new image does not enable it (preset)"
machine upgraded; enabled || fail "the scratch machine does not have it enabled"
sg_clamonacc_off "$R"
enabled && fail "an upgraded machine still starts it" || pass "an installed machine stops starting it"
machine admin; echo 'OnAccessExcludeUname clamav' >> "$R/etc/clamav/clamd.conf"
sg_clamonacc_off "$R"
enabled && pass "one an administrator configured stays" || fail "an administrator's on-access scanner was turned off"
P="$HERE/debian/sg-session.postinst"
grep -q 'sg_clamonacc_off /' "$P" && pass "the package's upgrade runs it" || fail "sg-session.postinst does not run it"
exit $RC
