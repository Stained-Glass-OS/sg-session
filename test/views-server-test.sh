#!/bin/sh
. "$(dirname "$0")/scratch-home.sh"
# sg_views_server (sg-common.sh): the views' server at sign-in. The socket's
# name reaches the session only when views work for this login.
# Against a stand-in sg-ns on PATH (it notes each call; "-t" says whether
# views can be built; "-s" listens on $SG_NS_SOCKET, or not, or binds it and
# dies; "-o VIEW command" runs the command, with SG_NS_FAILED set when
# nobody listens or the view is marked broken):
#   - without the switch file nothing is started and SG_NS_SOCKET is unset,
#     even if the caller's environment had one; the default switch file is
#     /etc/sg-ns/views;
#   - with it the server is started once, on a socket named after this login
#     (spawn-<XDG_SESSION_ID>), and the name is exported after a trial start
#     in the windows and the linux view;
#   - views cannot be built (user namespaces off), a server that does not
#     come up, one that binds its socket and dies, a view that cannot be had
#     (a broken drop-in): no variable, and no server is left running;
#   - without a runtime directory nothing is started.
# With the real sg-ns (SG_NS_REAL, or one on PATH) the same against it: a
# broken drop-in, a stale socket.
# The function is run as the session's script runs it: under "set -eu" (a status taken with "; rc=$?" after a
# failing command ended the whole sign-in once, the greeter's included: found in the VM round).
# Mutants: SG_MUTANT_VIEWS_ALWAYS=1 (the switch file is not asked),
# SG_MUTANT_VIEWS_NO_TRIAL=1 (no trial start).
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
command -v python3 >/dev/null || { echo "SKIP: no python3"; exit 77; }
T=$(mktemp -d)
trap 'for p in $(cat "$T"/pids 2>/dev/null); do kill "$p" 2>/dev/null; done; rm -rf "$T"' EXIT INT TERM
mkdir -p "$T/bin" "$T/run"
cat > "$T/bin/sg-ns" <<X
#!/bin/sh
echo "\$*" >> "$T/calls"
case "\$1" in
-t) [ ! -e "$T/nouserns" ]; exit ;;
-s) echo \$\$ >> "$T/pids"; exec > /dev/null 2>&1
    [ -e "$T/dead" ] && exec sleep 30
    mkdir -p "\$(dirname "\$SG_NS_SOCKET")"
    [ -e "$T/dies" ] && exec python3 -c "import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])" "\$SG_NS_SOCKET"
    exec python3 -c "import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(8); time.sleep(30)" "\$SG_NS_SOCKET" ;;
-o) v=\$2; shift 2
    [ -e "$T/slow-\$v" ] && sleep 60
    python3 -c "import socket,sys; socket.socket(socket.AF_UNIX).connect(sys.argv[1])" "\$SG_NS_SOCKET" 2>/dev/null && [ ! -e "$T/broken-\$v" ] || export SG_NS_FAILED=\$v
    exec "\$@" ;;
esac
exit 0
X
chmod 755 "$T/bin/sg-ns"
RC=0; SK=0
pass() { echo "PASS  $1"; }; fail() { echo "FAIL  $1"; RC=1; }; skip() { echo "SKIP  $1"; SK=1; }
# run sg_views_server in a shell of its own; print what the session would inherit
run() { # extra environment as VAR=VALUE...
    rm -f "$T/calls" "$T/pids.now"
    env PATH="$T/bin:$PATH" SG_VIEWS_SWITCH="$T/views" XDG_RUNTIME_DIR="$T/run" XDG_SESSION_ID=7 "$@" \
        sh -c ". '$HERE/lib/sg-common.sh'; set -eu; sg_views_server 2>/dev/null; echo \"socket=\${SG_NS_SOCKET:-}\"; env | grep -c '^SG_NS_SOCKET=' | sed 's/^/exported=/'" 2>/dev/null
}
alive() { n=0; for p in $(cat "$T/pids" 2>/dev/null); do kill -0 "$p" 2>/dev/null && n=$((n + 1)); done; echo $n; }
reset() { for p in $(cat "$T/pids" 2>/dev/null); do kill "$p" 2>/dev/null; done; sleep 0.2; rm -f "$T/pids" "$T/run/sg-ns"/spawn-*; }
none="socket= exported=0 "
out=$(run SG_NS_SOCKET=/stale/socket | tr '\n' ' ')
[ "$out" = "$none" ] && [ ! -e "$T/calls" ] && pass "no switch file: nothing is started, no variable (a stale one is dropped)" || fail "no switch file: '$out' calls: $(cat "$T/calls" 2>/dev/null)"
# the default switch file: nothing but /etc/sg-ns/views switches on
out=$(rm -f "$T/calls"; env PATH="$T/bin:$PATH" XDG_RUNTIME_DIR="$T/run" XDG_SESSION_ID=7 \
    sh -c "unset SG_VIEWS_SWITCH; . '$HERE/lib/sg-common.sh'; set -eu; sg_views_server 2>/dev/null; echo \"socket=\${SG_NS_SOCKET:-}\"; env | grep -c '^SG_NS_SOCKET=' | sed 's/^/exported=/'" 2>/dev/null | tr '\n' ' ')
if [ -e /etc/sg-ns/views ]; then
    [ "$out" != "$none" ] && pass "the default switch file (/etc/sg-ns/views, present here): on" || fail "default switch present but: '$out'"
else
    [ "$out" = "$none" ] && [ ! -e "$T/calls" ] && pass "the default switch file (/etc/sg-ns/views, absent here): nothing is started" || fail "default switch absent but: '$out'"
fi
reset
: > "$T/views"
out=$(run | tr '\n' ' ')
[ "$out" = "socket=$T/run/sg-ns/spawn-7 exported=1 " ] && pass "switch file: the socket is this login's (spawn-<session>), and exported" || fail "switch file: '$out'"
[ "$(grep -c -x -e -s "$T/calls" 2>/dev/null)" = 1 ] && [ -S "$T/run/sg-ns/spawn-7" ] && pass "...the server was started once, and listens there" || fail "the server: calls '$(cat "$T/calls" 2>/dev/null)'"
[ "$(grep -c -e '^-o windows ' -e '^-o linux ' "$T/calls")" = 2 ] && pass "...after a trial start in the windows and the linux view" || fail "no trial starts: $(tr '\n' ';' < "$T/calls")"
[ "$(cat "$T/run/sg-ns/status" 2>/dev/null | cut -c1-28)" = "views: on in this session (s" ] && pass "...and the login's status file says views are on" || fail "status file: $(cat "$T/run/sg-ns/status" 2>&1)"
is_none() { # LABEL: no variable, and no server left
    [ "$out" = "$none" ] && pass "$1: no variable" || fail "$1: '$out'"
    sleep 0.3; [ "$(alive)" = 0 ] && pass "...and no server is left running" || fail "$1: a server is left running"
}
reset; : > "$T/nouserns"
out=$(run | tr '\n' ' '); [ "$out" = "$none" ] && ! grep -q -x -e -s "$T/calls" && pass "views cannot be built here (sg-ns -t): no server is started, no variable" || fail "no user namespaces: '$out'"
rm -f "$T/nouserns"; reset; : > "$T/dead"
out=$(run XDG_SESSION_ID=8 | tr '\n' ' '); is_none "a server that does not come up"
rm -f "$T/dead"; reset; : > "$T/dies"
out=$(run XDG_SESSION_ID=9 | tr '\n' ' '); is_none "a server that binds its socket and dies (a socket nobody listens on)"
rm -f "$T/dies"; reset; : > "$T/broken-windows"
out=$(run | tr '\n' ' '); is_none "the windows view cannot be had (a broken drop-in)"
grep -q "^views: off in this session (a trial start in the windows view failed)" "$T/run/sg-ns/status" 2>/dev/null && pass "...and the status file says why views are off (where a person can find it)" || fail "status file: $(cat "$T/run/sg-ns/status" 2>&1)"
rm -f "$T/broken-windows"; reset; : > "$T/broken-linux"
out=$(run | tr '\n' ' '); is_none "the linux view cannot be had"
rm -f "$T/broken-linux"; reset; : > "$T/slow-windows"
t0=$(date +%s); out=$(run | tr '\n' ' '); t1=$(date +%s); is_none "a trial start that does not end (a recipe or file server that holds it)"
[ $((t1 - t0)) -lt 12 ] && pass "...given up after 5 s, the sign-in goes on ($((t1 - t0)) s)" || fail "the sign-in waited $((t1 - t0)) s for a trial start"
grep -q "did not end in 5 s" "$T/run/sg-ns/status" 2>/dev/null && pass "...and the status file says so" || fail "status: $(cat "$T/run/sg-ns/status" 2>&1)"
rm -f "$T/slow-windows"; reset
out=$(run XDG_RUNTIME_DIR= | tr '\n' ' ')
[ "$out" = "$none" ] && [ ! -e "$T/calls" ] && pass "no runtime directory: nothing is started" || fail "no runtime directory: '$out'"
# --- the real sg-ns
REAL="${SG_NS_REAL:-$(command -v sg-ns 2>/dev/null)}"
if [ -n "$REAL" ] && [ -x "$REAL" ] && "$REAL" -t 2>/dev/null; then
    mkdir -p "$T/rbin" "$T/rec/windows.d" "$T/m" "$T/rrun"; chmod 700 "$T/rrun"; ln -s "$REAL" "$T/rbin/sg-ns"
    printf 'mount tmpfs %s\n' "$T/m" > "$T/rec/windows"; : > "$T/rec/linux"
    rrun() { env PATH="$T/rbin:$PATH" SG_NS_PATH="$T/rec" SG_VIEWS_SWITCH="$T/views" XDG_RUNTIME_DIR="$T/rrun" XDG_SESSION_ID=7 "$@" \
        sh -c ". '$HERE/lib/sg-common.sh'; set -eu; sg_views_server 2>/dev/null; echo \"socket=\${SG_NS_SOCKET:-}\"; pgrep -P \$\$ -x sg-ns | wc -l | sed 's/^/servers=/'; pkill -P \$\$ -x sg-ns" 2>/dev/null | tr '\n' ' '; }
    out=$(rrun); [ "$out" = "socket=$T/rrun/sg-ns/spawn-7 servers=1 " ] && pass "the real sg-ns: views work, the socket is exported" || fail "real sg-ns: '$out'"
    echo "no-such-statement" > "$T/rec/windows.d/50-broken"
    out=$(rrun); [ "$out" = "socket= servers=0 " ] && pass "the real sg-ns, a broken drop-in of the windows view: no variable, no server left" || fail "real sg-ns, broken drop-in: '$out'"
    rm -f "$T/rec/windows.d/50-broken"
    python3 -c "import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])" "$T/rrun/sg-ns/spawn-7" 2>/dev/null
    out=$(rrun); [ "$out" = "socket=$T/rrun/sg-ns/spawn-7 servers=1 " ] && pass "the real sg-ns, a socket file left by a login that ended badly: the new server takes its place" || fail "real sg-ns, stale socket: '$out'"
else
    skip "no sg-ns that can build views here (SG_NS_REAL): the rows against the real one"
fi
# no test writes to the machine's journal: under the harness the notes are not sent there
( . "$HERE/lib/sg-common.sh"; sg_journal_wanted ) && fail "under the test harness the journal is still written to" || pass "under the test harness nothing is sent to the machine's journal"
( unset SG_GATE_HOME; . "$HERE/lib/sg-common.sh"; sg_journal_wanted ) && pass "...a real session's notes are" || fail "outside the harness the journal is not wanted"
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
[ "$RC" = 0 ] && [ "$SK" = 1 ] && exit 77
exit "$RC"
