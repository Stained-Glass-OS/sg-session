#!/bin/sh
# sg_old_install_now_restart (lib/sg-common.sh, the package's install step): an Install now run by the
# script of a version before 0.1.0-360 ends before it asks for the restart when the update brings a new
# package (i1816); this version's install step asks. Not for a newer script (it asks itself), not outside
# Install now (apt by hand, an update at the restart), and never over what is written already.
#   sh test/old-install-now-test.sh [mutants]
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
T=$(mktemp -d "${TMPDIR:-/tmp}/sg-oldinst.XXXXXX"); trap 'rm -rf "$T"' EXIT INT TERM
if [ "${1:-}" = mutants ]; then
    for e in 's/^    \[ -n "$1" \] .. dpkg --compare-versions .*/    :/' 's/^    \[ "$(cat "${SG_UPDATE_STATE.*= installing \] || return 0$/    :/' \
             's/^    \[ -e "$_rr" \] || printf .*/    :/'; do
        sed "/^sg_old_install_now_restart()/,/^}/$e" "$HERE/lib/sg-common.sh" > "$T/m"
        cmp -s "$T/m" "$HERE/lib/sg-common.sh" && { fail "the mutant changes nothing: $e"; continue; }
        SG_OLDINST_LIB="$T/m" sh "$0" >/dev/null 2>&1 && fail "not caught: $e" || pass "caught: $e"
    done
    exit $RC
fi
# asks OLD-VERSION STATE: whether the restart is asked for
asks() {
    rm -f "$T/rr"; echo "$2" > "$T/state"
    SG_UPDATE_STATE="$T" SG_REBOOT_REQUIRED="$T/rr" sh -ec '. "$1"; sg_old_install_now_restart "$2"' x "${SG_OLDINST_LIB:-$HERE/lib/sg-common.sh}" "$1" 2>/dev/null
    [ -s "$T/rr" ]
}
asks 0.1.0-352 installing && pass "next92's Install now: the restart is asked for" || fail "no restart asked for"
asks 0.1.0-360 installing && fail "asked for beside a script that asks itself" || pass "a script that asks itself is left to it"
asks 0.1.0-352 idle && fail "asked for outside Install now" || pass "nothing outside Install now"
asks "" installing && fail "asked for at a first installation" || pass "nothing at a first installation"
echo installing > "$T/state"; echo kernel > "$T/rr"
SG_UPDATE_STATE="$T" SG_REBOOT_REQUIRED="$T/rr" sh -ec '. "$1"; sg_old_install_now_restart 0.1.0-352' x "${SG_OLDINST_LIB:-$HERE/lib/sg-common.sh}"
[ "$(cat "$T/rr")" = kernel ] && pass "a restart asked for already keeps its reason" || fail "the reason was overwritten"
grep -q 'sg_old_install_now_restart "${2:-}"' "$HERE/debian/sg-session.postinst" && pass "the package's install step runs it" || fail "the postinst does not call it"
exit $RC
