#!/bin/sh
# sg_wineserver_stale: whether an update must restart the machine's wineserver
# -- only when the installed Wine cannot talk to it (a stand-in runuser says
# what the Wine client would).
# sg-prefix-init's exit stops its transient wineserver -- never the machine's
# running one (it stopped that at every update, ending every Windows program).
# sg_wineserver_clear_strays: a wineserver of another account in the prefix's
# server directory is ended before the machine's starts (a renamed sleep
# stands in; the machine's account here is one that is not this one). It gets
# INT first: after TERM the programs waiting on it, the shell too, wait for good.
# sg_wait_machine_wineserver: the shell is not started while the machine's
# wineserver is stopped or starts, is when it runs, and at once when it failed.
# sg_wineserver_wait: no wait on the machine's persistent wineserver
# (sg-wineserver.service), which never exits -- waiting hung every update that
# brought new defaults for systemd's 10 minutes (David 2026-10-03) -- and a
# bounded one on a prefix's own. Stand-ins: a wineserver whose -w never
# returns, a systemctl that says the service is (or is not) active.
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
RC=0
mkdir -p "$T/bin"
printf '#!/bin/sh\n[ "$1" = -w ] && exec sleep 600\n' > "$T/bin/wineserver"
printf '#!/bin/sh\n[ -e "%s/active" ]\n' "$T" > "$T/bin/systemctl"
chmod +x "$T/bin/wineserver" "$T/bin/systemctl"
w() {   # lib seconds -> how long sg_wineserver_wait took, in whole seconds
    s=$(date +%s)
    PATH="$T/bin:$PATH" sh -c '. "$1" >/dev/null 2>&1; sg_wineserver_wait "$2"' x "$1" "$2"
    echo $(( $(date +%s) - s ))
}
touch "$T/active"
a=$(w "$HERE/lib/sg-common.sh" 20)
[ "$a" -le 1 ] && echo "PASS  the machine's wineserver running: no wait ($a s)" || { echo "FAIL  waited $a s on the persistent wineserver"; RC=1; }
rm -f "$T/active"
b=$(w "$HERE/lib/sg-common.sh" 3)
[ "$b" -ge 2 ] && [ "$b" -le 5 ] && echo "PASS  a prefix's own wineserver: waited for, but bounded ($b s of 3)" || { echo "FAIL  own wineserver: $b s"; RC=1; }
# mutant: always wait (the hang)
sed '/^sg_wineserver_wait() {/,/^}/c\sg_wineserver_wait() { timeout "${1:-120}" wineserver -w 2>/dev/null || true; }' "$HERE/lib/sg-common.sh" > "$T/mut.sh"
touch "$T/active"
m=$(w "$T/mut.sh" 4)
[ "$m" -ge 3 ] && echo "PASS  MUTANT ALWAYS_WAIT waits on the persistent one (the test catches it)" || { echo "FAIL  mutant not caught ($m s)"; RC=1; }
# sg_wineserver_stale
st() { PATH="$T/bin:$PATH" sh -c '. "$1" >/dev/null 2>&1; sg_wineserver_stale && echo stale || echo fine' x "$HERE/lib/sg-common.sh"; }
touch "$T/active"
printf '#!/bin/sh\necho "wine client error:0: version mismatch 863/864.  Your wineserver binary was not upgraded correctly"\nexit 1\n' > "$T/bin/runuser"; chmod +x "$T/bin/runuser"
[ "$(st)" = stale ] && echo "PASS  the new Wine cannot talk to the running server: restart it" || { echo "FAIL  mismatch not seen: $(st)"; RC=1; }
printf '#!/bin/sh\nexit 0\n' > "$T/bin/runuser"
[ "$(st)" = fine ] && echo "PASS  it can: the server (and every Windows program) is left running" || { echo "FAIL  restart without need: $(st)"; RC=1; }
rm -f "$T/active"
printf '#!/bin/sh\necho "version mismatch"\n' > "$T/bin/runuser"
[ "$(st)" = fine ] && echo "PASS  no machine server running: nothing to restart" || { echo "FAIL  not running: $(st)"; RC=1; }
# sg-prefix-init's stop_transient_server, run with a wineserver that records -k
printf '#!/bin/sh\n[ "$1" = -k ] && echo killed >> "%s/kills"\nexit 0\n' "$T" > "$T/bin/wineserver"; chmod +x "$T/bin/wineserver"
sed -n '/^stop_transient_server() {/,/^}/p' "$HERE/bin/sg-prefix-init" > "$T/stop.sh"
stop() { rm -f "$T/kills"; PATH="$T/bin:$PATH" sh -c '. "$1" >/dev/null 2>&1; . "$2"; stop_transient_server' x "$HERE/lib/sg-common.sh" "$1"; [ -e "$T/kills" ] && echo killed || echo left; }
touch "$T/active"
[ "$(stop "$T/stop.sh")" = left ] && echo "PASS  sg-prefix-init's exit leaves the machine's running wineserver" || { echo "FAIL  it stopped the machine's wineserver"; RC=1; }
rm -f "$T/active"
[ "$(stop "$T/stop.sh")" = killed ] && echo "PASS  and stops its own transient one (at boot)" || { echo "FAIL  the transient server was left"; RC=1; }
printf 'stop_transient_server() { timeout 30 wineserver -k 2>/dev/null || true; }\n' > "$T/stop-mut.sh"
touch "$T/active"
[ "$(stop "$T/stop-mut.sh")" = killed ] && echo "PASS  MUTANT ALWAYS_STOP stops it (the test catches it)" || { echo "FAIL  mutant not caught"; RC=1; }
# sg_wineserver_clear_strays
mkdir -p "$T/prefix"
dir="/tmp/.wine-sg-$(stat -c %D "$T/prefix")-$(printf %x "$(stat -c %i "$T/prefix")")"
mkdir -p "$dir/server-x" "$T/elsewhere"
cp "$(command -v sleep)" "$T/wineserver"
( cd "$dir/server-x" && exec "$T/wineserver" 300 ) & S1=$!
( cd "$T/elsewhere" && exec "$T/wineserver" 300 ) & S2=$!
sleep 0.5
SG_PREFIX="$T/prefix" SG_SYSTEM_USER=nobody-here sh -c '. "$1" >/dev/null 2>&1; sg_wineserver_clear_strays' x "$HERE/lib/sg-common.sh" >/dev/null 2>&1
sleep 0.5
alive() { [ -d "/proc/$1" ] && ! grep -q '^[0-9]* (.*) Z' "/proc/$1/stat" 2>/dev/null; }
! alive $S1 && echo "PASS  a stray wineserver on the machine's prefix is ended" || { echo "FAIL  the stray was left"; RC=1; }
alive $S2 && echo "PASS  one on another prefix is left alone" || { echo "FAIL  another prefix's server was ended"; RC=1; }
kill $S1 $S2 2>/dev/null; wait 2>/dev/null
# which signal it gets: a stand-in that says so (python: a program sh starts with & has INT ignored; it sets its own)
cat > "$T/bin/wineserver" <<'PY'
#!/usr/bin/python3
import os, signal, sys
def got(n, f):
    with open(os.environ["SAYS"], "a") as o: o.write(signal.Signals(n).name + "\n")
    if n == signal.SIGTERM or not os.environ.get("DEAF"): os._exit(0)
for n in (signal.SIGINT, signal.SIGTERM): signal.signal(n, got)
open(os.environ["SAYS"] + ".up", "w").close()
while True: signal.pause()
PY
chmod +x "$T/bin/wineserver"
stray() {   # ENV...: the signals a stray gets, and how many lines are logged of it
    mkdir -p "$dir/server-x"; rm -f "$T/says" "$T/says.up"
    ( cd "$dir/server-x" && exec env SAYS="$T/says" "$@" "$T/bin/wineserver" ) & _s=$!
    _i=0; while [ ! -e "$T/says.up" ] && [ $_i -lt 50 ]; do sleep 0.1; _i=$((_i + 1)); done
    env "$@" SG_PREFIX="$T/prefix" SG_SYSTEM_USER=nobody-here SG_STRAY_INT_TRIES=3 \
        sh -c '. "$1" >/dev/null 2>&1; sg_wineserver_clear_strays' x "$HERE/lib/sg-common.sh" > "$T/strays.log" 2>&1
    alive $_s && { echo "left"; kill -9 $_s; }
    wait $_s 2>/dev/null
    echo "$(tr '\n' ' ' < "$T/says" 2>/dev/null)lines=$(grep -c 'stray wineserver' "$T/strays.log")"
}
o=$(stray A=1)
[ "$o" = "SIGINT lines=1" ] && echo "PASS  a stray gets INT, ends its programs, and is logged once" || { echo "FAIL  a stray: $o"; RC=1; }
o=$(stray DEAF=1)
[ "$o" = "SIGINT SIGTERM lines=2" ] && echo "PASS  one that does not end on INT gets TERM" || { echo "FAIL  a deaf stray: $o"; RC=1; }
o=$(stray SG_MUTANT_STRAY_TERM_FIRST=1)
case "$o" in SIGTERM*) echo "PASS  MUTANT STRAY_TERM_FIRST sends TERM (the test catches it)" ;; *) echo "FAIL  mutant not caught: $o"; RC=1 ;; esac
rm -rf "$dir"
# the shell and the machine's wineserver: a systemctl that says what "$T/unit" holds, a wine that notes when it starts
printf '#!/bin/sh\n[ "$1" = show ] && { cat "%s/unit"; exit 0; }\nexit 1\n' "$T" > "$T/bin/systemctl"
printf '#!/bin/sh\ndate +%%s > "%s/shell"\nexit 0\n' "$T" > "$T/bin/wine"
chmod +x "$T/bin/systemctl" "$T/bin/wine"
unit() { printf 'MainPID=%s\nActiveState=%s\nUnitFileState=%s\n' "$2" "$1" "${3-enabled}" > "$T/unit.n"; mv "$T/unit.n" "$T/unit"; }
shell() { rm -f "$T/shell"; env "$@" PATH="$T/bin:$PATH" sh -c '. "$1" >/dev/null 2>&1; sg_supervise_shell 800x600' x "$HERE/lib/sg-common.sh" > "$T/shell.log" 2>&1 & SP=$!; }
for state in inactive deactivating activating; do
    unit $state 0; shell A=1; sleep 2.5
    [ ! -e "$T/shell" ] && echo "PASS  the machine's wineserver $state: the shell is not started" || { echo "FAIL  the shell started while the wineserver was $state"; RC=1; }
    unit active $$; sleep 2
    [ -e "$T/shell" ] && echo "PASS  ... and is when it runs" || { echo "FAIL  the shell did not start with the wineserver ($state before)"; RC=1; }
    kill $SP 2>/dev/null; wait $SP 2>/dev/null
done
sleep 0 & gone=$!; wait $gone
unit active $gone; shell A=1; sleep 2.5
[ ! -e "$T/shell" ] && echo "PASS  active, but its process gone (it crashed): not started" || { echo "FAIL  the shell started beside a crashed wineserver"; RC=1; }
kill $SP 2>/dev/null; wait $SP 2>/dev/null
# the server is up, the services' start hangs: the desktop does not wait for them (the stand-in and a socket for it)
mkdir -p "$dir/server-${dir##*/.wine-sg-}"; rm -f "$T/says.up"
SAYS="$T/says" "$T/bin/wineserver" & SRV=$!
_i=0; while [ ! -e "$T/says.up" ] && [ $_i -lt 50 ]; do sleep 0.1; _i=$((_i + 1)); done
unit activating $SRV; shell SG_PREFIX="$T/prefix"; sleep 2
[ ! -e "$T/shell" ] && echo "PASS  activating, the server not listening yet: not started" || { echo "FAIL  the shell started before the server listens"; RC=1; }
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$dir/server-${dir##*/.wine-sg-}/socket"; sleep 1.5
[ -e "$T/shell" ] && echo "PASS  it listens, the services still start: the shell is started" || { echo "FAIL  the shell waited for the services"; RC=1; }
kill $SP 2>/dev/null; wait $SP 2>/dev/null
shell SG_PREFIX="$T/prefix" SG_MUTANT_WAIT_FOR_SERVICES=1; sleep 2
[ ! -e "$T/shell" ] && echo "PASS  MUTANT WAIT_FOR_SERVICES waits (the test catches it)" || { echo "FAIL  mutant WAIT_FOR_SERVICES not caught"; RC=1; }
kill $SP 2>/dev/null; wait $SP 2>/dev/null
unit deactivating $SRV; shell SG_PREFIX="$T/prefix"; sleep 1.5
[ ! -e "$T/shell" ] && echo "PASS  the old server still there while it ends: not started" || { echo "FAIL  the shell started on a server that ends"; RC=1; }
kill $SP $SRV 2>/dev/null; wait $SP $SRV 2>/dev/null; rm -rf "$dir"
unit failed 0; shell A=1; sleep 1
[ -e "$T/shell" ] && echo "PASS  failed: no wait, nobody starts it" || { echo "FAIL  the shell waited for a failed wineserver"; RC=1; }
kill $SP 2>/dev/null; wait $SP 2>/dev/null
unit inactive 0 ""; shell A=1; sleep 1
[ -e "$T/shell" ] && echo "PASS  no machine's wineserver on this system: no wait" || { echo "FAIL  the shell waited for a wineserver there is not"; RC=1; }
kill $SP 2>/dev/null; wait $SP 2>/dev/null
unit inactive 0; shell SG_MUTANT_SHELL_NO_WAIT=1; sleep 1
[ -e "$T/shell" ] && echo "PASS  MUTANT SHELL_NO_WAIT starts it (the test catches it)" || { echo "FAIL  mutant SHELL_NO_WAIT not caught"; RC=1; }
kill $SP 2>/dev/null; wait $SP 2>/dev/null
unit failed 0; shell SG_MUTANT_WAIT_ON_FAILED=1; sleep 2.5
[ ! -e "$T/shell" ] && echo "PASS  MUTANT WAIT_ON_FAILED waits (the test catches it)" || { echo "FAIL  mutant WAIT_ON_FAILED not caught"; RC=1; }
kill $SP 2>/dev/null; wait $SP 2>/dev/null
exit $RC
