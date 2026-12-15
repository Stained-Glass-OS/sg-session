#!/bin/sh
# shellcheck disable=SC2015  # pass/fail one-liners: both only print
# sg-netcap's refusals (capture/sg-netcap.c, ledger i1517: "match Npcap's admin only"): packet
# capture for the SYSTEM account (elevated programs) only. Checked without capturing anything:
#   - anyone but the account it serves is refused first, whatever they ask;
#   - for that account: names that are not interfaces (paths, "any", empty, unknown), bad snap
#     lengths and promiscuous flags, an unknown command, and a capture with nowhere to stream to
#     (stdout not a socket or a pipe) are refused;
#   - a well-formed request gets past every check (here, without the capability, the socket is
#     what fails -- exit 1, not 2).
# The real capture is wine-sg's test/netcap-gate.sh (QA VM: an elevated Wireshark's dumpcap).
#   sh test/netcap-test.sh [--mutant]   (--mutant: built with SG_MUTANT_NETCAP_ANYONE; must fail)
set -u
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d /var/tmp/sg-netcap-test.XXXXXX)
trap 'rm -rf "$T"' EXIT INT TERM
MUT=; [ "${1:-}" = --mutant ] && MUT=-DSG_MUTANT_NETCAP_ANYONE
me=$(id -un)
cc -O2 -Wall -Wextra -Werror $MUT -DSG_NETCAP_USER="\"$me\"" -o "$T/mine" capture/sg-netcap.c || exit 1
cc -O2 -Wall -Wextra -Werror $MUT -DSG_NETCAP_USER="\"sg-netcap-test-nobody\"" -o "$T/other" capture/sg-netcap.c || exit 1
RC=0
run() {   # run BINARY ARGS... -> sets rc, err
    b=$1; shift
    # timeout: run as root (CI containers), a request that gets past the checks really
    # captures, and an idle interface would block forever; a killed run (124) is not a refusal.
    { timeout 10 "$T/$b" "$@" </dev/null 2>"$T/err"; echo $? > "$T/rc"; } | head -c 64 >/dev/null
    rc=$(cat "$T/rc"); err=$(cat "$T/err")
}
want() {   # want RC WHY BINARY ARGS...
    w=$1; why=$2; shift 2
    run "$@"
    if [ "$rc" = "$w" ] && printf '%s' "$err" | grep -q -- "$why"; then echo "PASS  $w ($why): $*"
    else echo "FAIL  $*: exit $rc, '$err' (wanted $w, $why)"; RC=1; fi
}
# someone else: refused before anything, even a well-formed request
want 2 "only the SYSTEM account" other capture lo 65535 0
want 2 "only the SYSTEM account" other capture lo 65535 1
want 2 "only the SYSTEM account" other list
# not interfaces
for n in any "" ../lo lo/x . .. /dev/null "lo lo" no-such-interface-x; do
    want 2 "not an interface" mine capture "$n" 65535 0
done
want 2 "bad arguments" mine capture lo 0 0
want 2 "bad arguments" mine capture lo 300000 0
want 2 "bad arguments" mine capture lo 64k 0
want 2 "bad arguments" mine capture lo 65535 2
want 2 "not a command" mine dump lo
want 2 "not a command" mine capture lo 65535
# nowhere to stream to: a file is not a socket or a pipe
timeout 10 "$T/mine" capture lo 65535 0 </dev/null >"$T/file" 2>"$T/err"; rc=$?
[ "$rc" = 2 ] && grep -q "stdout is not a socket or a pipe" "$T/err" && echo "PASS  refused: capture to a file" || { echo "FAIL  capture to a file: exit $rc, $(cat "$T/err")"; RC=1; }
# a well-formed request gets past the checks: without the capability, the socket fails (exit 1)
if [ "$(id -u)" != 0 ]; then
    want 1 "socket" mine capture lo 65535 0
fi
run mine list
[ "$rc" = 0 ] && echo "PASS  list: the interfaces" || { echo "FAIL  list: $rc $err"; RC=1; }
[ $RC = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit $RC
