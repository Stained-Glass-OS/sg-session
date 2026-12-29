#!/bin/sh
. "$(dirname "$0")/scratch-home.sh"
# One person has one session (ledger i1881): sg-session-start does not start a second one beside it, however it was
# started -- by hand in its remote mode, which is how the fault was found, or at the console. Two shared the one
# Windows desktop, and the second one's end took the first one's shell along. The lock is the kernel's on an open file
# (sg_one_session, lib/sg-common.sh):
#   - a second start is refused and says so in the journal (logger); the first one stays
#   - a file left there says nothing: no session, no lock
#   - none of the session's programs holds it: one that outlives the session does not keep the person out
#   - a session that is ending is waited for
# Mutant (environment): SG_MUTANT_TWO_SESSIONS.
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
command -v flock >/dev/null || { echo "SKIP: no flock"; exit 77; }
T=$(mktemp -d /var/tmp/sg-onesession.XXXXXX); RC=0; PIDS=
# shellcheck disable=SC2317
cleanup() { for p in $PIDS $(cat "$T"/left 2>/dev/null); do kill "$p" 2>/dev/null; done; rm -rf "$T"; }
trap cleanup EXIT INT TERM
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
mkdir -m 700 "$T/run"; mkdir -p "$T/prefix" "$T/bin" "$T/state"; touch "$T/prefix/.sg-initialized"
# the "compositor": lives until told to end, with a program that outlives it
cat > "$T/bin/comp" <<EOS
#!/bin/sh
echo "\$\$ \${SG_REMOTE:-0}" >> "$T/started"
sleep 300 & echo \$! >> "$T/left"
while [ ! -e "$T/end" ]; do sleep 0.1; done
EOS
printf '#!/bin/sh\nshift; echo "$@" >> %s\n' "$T/journal" > "$T/bin/logger"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/systemctl"
cp "$T/bin/systemctl" "$T/bin/dbus-update-activation-environment"
chmod +x "$T/bin"/*
start() { # start NAME=VALUE...
    env PATH="$T/bin:$PATH" XDG_RUNTIME_DIR="$T/run" SG_LIB="$HERE/lib" SG_PREFIX="$T/prefix" SG_STATE="$T/state" SG_LOG_DIR="$T/state" \
        SG_COMPOSITOR="$T/bin/comp" SG_LIBEXEC="$T/none" SG_LOG_TO_JOURNAL=0 SG_ONE_SESSION_WAIT="${WAIT:-1}" "$@" \
        timeout "${LIMIT:-60}" sh "$HERE/bin/sg-session-start" > "$T/out" 2>&1
}
n() { wc -l < "$T/started" 2>/dev/null || echo 0; }
upto() { i=0; while [ "$(n)" -lt "$1" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done; }
: > "$T/started"; : > "$T/journal"
echo 4242 > "$T/run/sg-session.lock"
start & FIRST=$!; PIDS="$PIDS $FIRST"; upto 1
# shellcheck disable=SC2015
[ "$(n)" = 1 ] && pass "a lock file left there does not keep anybody out" || { fail "the first session did not start: $(tail -3 "$T/out")"; echo "RESULT: FAIL"; exit 1; }
sleep 0.5
LIMIT=6 start SG_REMOTE=1 SG_OUTPUT_SIZE=800x600 SG_SEAT_DIR="$T/seat9"; rc=$?
# shellcheck disable=SC2015
[ $rc = 1 ] && [ "$(n)" = 1 ] && pass "a remote session started by hand beside it is refused" || fail "second session, remote: rc $rc, $(n) started"
# shellcheck disable=SC2015
grep -q 'is signed in already: a second session is not started' "$T/journal" && pass "and the journal says so" || fail "journal: $(cat "$T/journal")"
LIMIT=6 start; rc=$?
# shellcheck disable=SC2015
[ $rc = 1 ] && [ "$(n)" = 1 ] && grep -q 'already on a remote connection' "$T/journal" && pass "nor a second one at the console" || fail "second session: rc $rc, $(n) started"
# shellcheck disable=SC2015
kill -0 "$FIRST" 2>/dev/null && pass "the first one is still there" || fail "the first session ended"
( sleep 2; touch "$T/end" ) &
WAIT=8 start & PIDS="$PIDS $!"; i=0; while [ ! -e "$T/end" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
sleep 0.3; rm -f "$T/end"; upto 2
# shellcheck disable=SC2015
[ "$(n)" = 2 ] && kill -0 "$(head -1 "$T/left")" 2>/dev/null && pass "the next one starts as soon as that has ended, though a program of it runs on" \
    || fail "after the end: $(n) started, $(tail -3 "$T/out")"
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
