#!/bin/sh
# At a slow sign-in each of the shell's helpers is started once (ledger i1770): a
# Windows program is a process called "wine" until Wine has loaded it, and the
# network icon goes through a bridge of its own (sg-netctl) before it is itself.
# The keeper (lib/sg-run-explorer, sg_keep_running) looked for the program's name
# only, and started all of them again each round: five sets of tray icons.
# The real keeper runs here on a stand-in desktop, with a stand-in wine that takes
# several rounds to load a program (a copy of sleep under the program's name); the
# programs' names are the test's own, so a real session's are neither seen nor hurt.
#   SG_MUTANT_HELPER_NAME_ONLY=1  the name only, as before (must FAIL)
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
F="$HERE/lib/sg-run-explorer"
T=$(mktemp -d); K=
# shellcheck disable=SC2317  # invoked via trap
cleanup() {
    [ -n "$K" ] && kill "$K" 2>/dev/null
    for p in $(cat "$T/pids" 2>/dev/null); do kill "$p" 2>/dev/null; done
    rm -rf "$T"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
sed -n '/^sg_helper()/,/^}/p; /^sg_shell_helpers()/,/^}/p' "$F" | sed 's/sg-\(start\|netflyout\|volume\)64/gt-\1/g' > "$T/keeper"
sed -n '/^sg_keep_running()/,/^}/p' "$HERE/lib/sg-common.sh" >> "$T/keeper"
mkdir "$T/bin" "$T/shell" "$T/named"
for n in start netflyout volume; do : > "$T/shell/gt-$n.exe"; cp "$(command -v sleep)" "$T/named/gt-$n.exe"; done
: > "$T/starts"; : > "$T/pids"
# loading takes LOAD s, then the process has the program's name (as Wine's loader does)
cat > "$T/bin/wine" <<EOS
#!/bin/sh
echo \$\$ >> "$T/pids"
n=\${1##*/}
[ "\${2:-}" = --bridged ] || echo "\$n" >> "$T/starts"
sleep "\$(cat "$T/load")"
if [ "\$n" = gt-netflyout.exe ] && [ "\${2:-}" != --bridged ]; then
    # asks sg-netctl to run it again with pipes, and ends
    "$T/bin/sg-netctl" --bridge wine "\$1" --bridged &
    exit 0
fi
exec "$T/named/\$n" 300
EOS
cat > "$T/bin/sg-netctl" <<EOS
#!/bin/sh
echo \$\$ >> "$T/pids"
[ "\${1:-}" = --bridge ] || exit 0
shift
sleep "\$(cat "$T/load")"
"\$@" &
wait
EOS
printf '#!/bin/sh\n' > "$T/bin/sg-settingsctl"
chmod 755 "$T/bin/"*
echo 3 > "$T/load"
cat > "$T/run" <<'EOF2'
T=$1
PATH="$T/bin:$PATH"
SG_HELPER_INTERVAL=1 SG_DESKCOMP=0 SG_LIBEXEC=$T/none SG_LIB=$T/none SG_SYSTEM_USER=no-such-user-here
_sgstart=$T/shell/gt-start.exe _sgnet=$T/shell/gt-netflyout.exe _sgvolume=$T/shell/gt-volume.exe
_sgbattery= _sgnotify= _sgcalendar= _sgsni= _sgdictate= _sgtoasthost= _sgshelldir=$T/none
xwininfo() { echo '     0x400007 "shell - Wine Desktop": ("explorer.exe" "explorer.exe")'; }
xprop() { echo "_NET_WM_PID(CARDINAL) = 100"; }
sg_log() { echo "$*" >> "$T/log"; }
. "$T/keeper"
sg_shell_helpers
wait
EOF2
sh "$T/run" "$T" >/dev/null 2>&1 & K=$!
named() { pgrep -r R,S,D,T,t,I,P,W -u "$(id -u)" -x "$(printf '%.15s' "$1")" | wc -l; }
count() { grep -c "^$1\$" "$T/starts"; }
waitfor() { _n=0; while [ $_n -lt "$2" ]; do eval "$1" && return 0; sleep 0.2; _n=$((_n + 1)); done; eval "$1"; }
# several rounds of the keeper, longer than the slowest (the network icon: 3 + 3 + 3 s)
sleep 15
for n in start netflyout volume; do
    s=$(count "gt-$n.exe"); r=$(named "gt-$n.exe")
    [ "$s" -eq 1 ] && [ "$r" -eq 1 ] && pass "$n, slow to load: started once, one running" || fail "$n, slow to load: started $s times, $r running"
done
# and one that ends is still started again, once
for n in start netflyout; do
    s=$(count "gt-$n.exe")
    for p in $(pgrep -u "$(id -u)" -x "$(printf '%.15s' "gt-$n.exe")"); do kill "$p"; done
    waitfor "[ \$(count gt-$n.exe) -gt $s ]" 50; sleep 11
    s=$(($(count "gt-$n.exe") - s)); r=$(named "gt-$n.exe")
    [ "$s" -eq 1 ] && [ "$r" -eq 1 ] && pass "$n ended: started again, once" || fail "$n ended: started $s times more, $r running"
done
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
