#!/bin/sh
# sg-lockctl SECURERECT (GitHub #37): the consent prompt's windows go to the compositor as numbers
# only -- "SECURERECT x y w h ..." (at most eight rectangles), nothing else; a stand-in control
# socket records the line. Needs cc and python3.
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d); RC=0; SP=""
trap '[ -n "$SP" ] && kill "$SP" 2>/dev/null; rm -rf "$T"' EXIT INT TERM
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
command -v cc >/dev/null && command -v python3 >/dev/null || { echo "SKIP: cc, python3"; exit 77; }
cc -O2 -o "$T/sg-lockctl" "$HERE/greeter/sg-lockctl.c" || { fail "sg-lockctl did not build"; exit 1; }
python3 - "$T/ctl.sock" "$T/lines" <<'PY' &
import socket, sys
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(8)
while True:
    c, _ = s.accept(); d = c.recv(1024); open(sys.argv[2], "ab").write(d); c.sendall(b"OK\n"); c.close()
PY
SP=$!
i=0; while [ ! -S "$T/ctl.sock" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
export SG_LOCK_CONTROL="$T/ctl.sock"
"$T/sg-lockctl" SECURERECT 440 280 720 340 >/dev/null; sleep 0.2
grep -qx 'SECURERECT 440 280 720 340' "$T/lines" && pass "one rectangle reaches the compositor" || fail "sent: $(cat "$T/lines")"
: > "$T/lines"
"$T/sg-lockctl" SECURERECT 440 280 720 340 -8 700 400 160 >/dev/null; sleep 0.2
grep -qx 'SECURERECT 440 280 720 340 -8 700 400 160' "$T/lines" && pass "two, one off the screen's left edge" || fail "sent: $(cat "$T/lines")"
: > "$T/lines"
for bad in "1 2 3" "1 2 3 4 5" "1 2 3 x" "1 2 3 4;LOCK" "1 2 3 9999999"; do
    # shellcheck disable=SC2086
    "$T/sg-lockctl" SECURERECT $bad >/dev/null 2>&1 && fail "SECURERECT $bad accepted" || pass "SECURERECT $bad refused"
done
[ -s "$T/lines" ] && fail "a refused SECURERECT reached the socket: $(cat "$T/lines")" || pass "nothing refused reached the socket"
[ $RC = 0 ] && echo "lockctl-securerect-test: PASS" || echo "lockctl-securerect-test: FAIL"
exit $RC
