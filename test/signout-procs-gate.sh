#!/bin/sh
# Signing out ends every process of the session (ledger i1292), as Windows
# does. After a sign-out the session's helpers stayed: sg-linuxapp64.exe
# --watch, sg-settingsctl device-sounds-run and its udevadm monitor, and any
# daemon a program had forked -- kept in the signed-out session's scope until
# the next sign-in, or for ever. Proven, with a signed-in session of SG_GATE_USER
# (default sguser) whose explorer runs:
#   1. a daemon of the user's in the session (a stand-in, setsid sleep, moved
#      into the session's scope) is gone after the sign-out
#   2. no process of the user's is left in the session's scope
#   3. sg-linuxapp64.exe --watch, sg-settingsctl device-sounds-run and udevadm
#      monitor of the user's are gone
#   4. nothing else is touched: the user's process outside the session (here
#      in root's ssh session) and another account's process in the session's
#      scope (root's) still run
# Sign-out is Start's: ExitWindowsEx(EWX_LOGOFF) from signout-probe.exe
# (SG_SIGNOUT_EXE, default beside this script; make signout-probe).
# Runs INSIDE a QA VM, as root, with the user signed in. 77: not so.
# Mutant: SG_MUTANT_SIGNOUT_LEAVES_PROCESSES=1 in the session's environment
# (/etc/environment before signing in) must fail 1-3.
# shellcheck disable=SC2015,SC2317  # pass/fail one-liners; cleanup runs from the trap
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
U=${SG_GATE_USER:-sguser}
EXE=${SG_SIGNOUT_EXE:-$HERE/signout-probe.exe}
RC=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; RC=1; }
[ "$(id -u)" = 0 ] || { echo "SKIP: needs root (QA VM)"; exit 77; }
[ -f "$EXE" ] || { echo "SKIP: no $EXE (make signout-probe)"; exit 77; }
UID_=$(id -u "$U" 2>/dev/null) || { echo "SKIP: no account $U"; exit 77; }
EP=$(pgrep -u "$U" -f 'explorer.exe /desktop' | head -1)
[ -n "$EP" ] || { echo "SKIP: $U is not signed in (no explorer)"; exit 77; }
CG=$(sed -n 's/^0:://p' "/proc/$EP/cgroup")
case "$CG" in */session-*.scope) ;; *) echo "SKIP: explorer is not in a session scope ($CG)"; exit 77; esac
SCOPE=/sys/fs/cgroup$CG
M1=""; M2=""; M3=""
cleanup() {
    for p in $M1 $M2 $M3; do kill "$p" 2>/dev/null; done
}
trap cleanup EXIT INT TERM

# the stand-ins
runuser -u "$U" -- setsid sleep 100000 </dev/null >/dev/null 2>&1 &
python3 -c "import time; time.sleep(0.5)"
M1=$(pgrep -u "$U" -f 'sleep 100000' | head -1)
echo "$M1" > "$SCOPE/cgroup.procs"
runuser -u "$U" -- setsid sleep 100001 </dev/null >/dev/null 2>&1 &
python3 -c "import time; time.sleep(0.5)"
M2=$(pgrep -u "$U" -f 'sleep 100001' | head -1)
setsid sleep 100002 </dev/null >/dev/null 2>&1 &
python3 -c "import time; time.sleep(0.5)"
M3=$(pgrep -u root -f 'sleep 100002' | head -1)
echo "$M3" > "$SCOPE/cgroup.procs"
grep -qx "$M1" "$SCOPE/cgroup.procs" && grep -qx "$M3" "$SCOPE/cgroup.procs" ||
    { echo "SKIP: could not put the stand-ins in $CG"; exit 77; }
# the session's own helpers (a leftover of an earlier session is not this one's)
helpers=""
for p in $(pgrep -u "$U" -f 'sg-linuxapp64.exe --watch|sg-settingsctl device-sounds-run|udevadm monitor'); do
    grep -qx "$p" "$SCOPE/cgroup.procs" && helpers="$helpers $p"
done
before=$(echo "$helpers" | wc -w)
echo "INFO  session $CG: $(wc -l < "$SCOPE/cgroup.procs") processes, $before of the known helpers"

ENVF=$(mktemp)
tr '\0' '\n' < "/proc/$EP/environ" | grep -E '^(DISPLAY|WAYLAND_DISPLAY|XDG_RUNTIME_DIR|DBUS_SESSION_BUS_ADDRESS|XAUTHORITY|HOME|USER|PATH|WINE[A-Z]*|SG_[A-Z_]*)=' > "$ENVF"
cp "$EXE" /tmp/signout-probe-gate.exe && chmod 755 /tmp/signout-probe-gate.exe
# shellcheck disable=SC2046 # the session's environment, one VAR=value per word
runuser -u "$U" -- env $(cat "$ENVF") wine /tmp/signout-probe-gate.exe
rm -f "$ENVF"
i=0
while [ $i -lt 120 ] && kill -0 "$EP" 2>/dev/null; do python3 -c "import time; time.sleep(1)"; i=$((i + 1)); done
kill -0 "$EP" 2>/dev/null && { fail "the shell was still running 120 s after the sign-out began"; exit 1; }
python3 -c "import time; time.sleep(8)"
rm -f /tmp/signout-probe-gate.exe

if kill -0 "$M1" 2>/dev/null; then fail "1. the user's daemon in the session still runs after the sign-out (pid $M1)"
else pass "1. the user's daemon in the session ended with the sign-out"; fi
left=""
if [ -r "$SCOPE/cgroup.procs" ]; then
    while read -r p; do
        [ "$(stat -c %u "/proc/$p" 2>/dev/null)" = "$UID_" ] && left="$left $p:$(tr '\0' ' ' < "/proc/$p/cmdline" | cut -c1-50)"
    done < "$SCOPE/cgroup.procs"
fi
if [ -n "$left" ]; then fail "2. the user's processes left in the signed-out session:$left"
else pass "2. nothing of the user's is left in the session's scope"; fi
still=""
for p in $helpers; do kill -0 "$p" 2>/dev/null && still="$still $p:$(tr '\0' ' ' < "/proc/$p/cmdline" | cut -c1-50)"; done
if [ "$before" -eq 0 ]; then fail "3. the session had none of sg-linuxapp64 --watch, device-sounds-run, udevadm monitor to watch"
elif [ -n "$still" ]; then fail "3. the session's helpers still run:$still"
else pass "3. the session's sg-linuxapp64 --watch, device-sounds-run and udevadm monitor ended ($before)"; fi
if kill -0 "$M2" 2>/dev/null && kill -0 "$M3" 2>/dev/null; then
    pass "4. the user's process outside the session and root's inside it still run"
else
    fail "4. something outside the user's session was ended (user's other: $(kill -0 "$M2" 2>/dev/null && echo alive || echo gone), root's: $(kill -0 "$M3" 2>/dev/null && echo alive || echo gone))"
fi
[ $RC -eq 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit $RC
