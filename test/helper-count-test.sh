#!/bin/sh
# The shell's helpers (Start, the tray icons, sg-deskcomp) come back however often
# the desktop restarts in a session: the limit on starts (SG_HELPER_RESTARTS) counts
# for one shell. Counted over the session, they stayed away after the tenth restart
# and Wine's own gray Start menu came up (David 2026-12-23). A helper that cannot
# run is still given up on.
#   SG_MUTANT_HELPER_COUNT_KEPT=1  the count kept through restarts (must FAIL)
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
F="$HERE/lib/sg-run-explorer"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
# every counter the keeper uses is reset with the others
u=$(sed -n 's/.*sg_helper [^ ]* \(_n_[a-z]*\).*/\1/p' "$F" | sort -u)
r=$(grep -o '_n_[a-z]*=0' "$F" | sed 's/=0//' | sort -u)
[ -n "$u" ] && [ "$u" = "$r" ] && pass "every helper's count starts anew with the shell" || fail "counted: $(echo $u); reset: $(echo $r)"
# the keeper itself, on a stand-in desktop: nothing real is looked at or killed
sed -n '/^sg_helper()/,/^}/p; /^sg_shell_helpers()/,/^}/p' "$F" > "$T/keeper"
cat > "$T/run" <<'EOF2'
T=$1; MODE=$2
SG_HELPER_INTERVAL=0 SG_HELPER_RESTARTS=3 SG_DESKCOMP=0 SG_LIBEXEC=$T/none SG_LIB=$T/none SG_SYSTEM_USER=no-such-user-here
_sgstart=$T/start _sgnet= _sgbattery= _sgvolume= _sgnotify= _sgcalendar= _sgsni= _sgdictate= _sgtoasthost= _sgshelldir=$T/none
: > "$T/start"; : > "$T/starts"
xwininfo() { echo '     0x400007 "shell - Wine Desktop": ("explorer.exe" "explorer.exe")'; }
xprop() { echo "_NET_WM_PID(CARDINAL) = $(cat "$T/shell")"; }
pgrep() { return 1; }
pkill() { rm -f "$T/up"; }
sg_log() { :; }
sg_keep_running() { [ "$MODE" = dies ] || { [ -e "$T/up" ] && return 0; : > "$T/up"; }; echo x >> "$T/starts"; return 1; }
sleep() { command sleep 0.02; }
. "$T/keeper"
echo 100 > "$T/shell"
sg_shell_helpers; K=$!
if [ "$MODE" = dies ]; then command sleep 1.5
else
    n=1
    while [ $n -le 9 ]; do
        i=0; while [ "$(wc -l < "$T/starts" 2>/dev/null || echo 0)" -lt $n ] && [ $i -lt 40 ]; do command sleep 0.05; i=$((i + 1)); done
        echo $((100 + n)) > "$T/shell.new"; mv "$T/shell.new" "$T/shell"; n=$((n + 1))
    done
    i=0; while [ "$(wc -l < "$T/starts")" -lt 10 ] && [ $i -lt 40 ]; do command sleep 0.05; i=$((i + 1)); done
fi
kill $K 2>/dev/null; wait $K 2>/dev/null
EOF2
timeout 60 sh "$T/run" "$T" restarts; n=$(wc -l < "$T/starts")
[ "$n" -eq 10 ] && pass "the desktop restarted 9 times, the limit 3: Start is back each time" || fail "9 restarts of the desktop: Start was started $n times, not 10"
rm -f "$T/starts" "$T/up"
timeout 60 sh "$T/run" "$T" dies; n=$(wc -l < "$T/starts")
[ "$n" -eq 4 ] && pass "a helper that cannot run: given up on after its limit ($n starts)" || fail "a helper that cannot run was started $n times, not 4"
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
