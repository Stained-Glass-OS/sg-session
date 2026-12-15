#!/bin/sh
. "$(dirname "$0")/scratch-home.sh"
# The login and lock screens' power button offers Sleep (GitHub #48), as Windows'
# do: Sleep, Shut down, Restart (greeter/sg-greeter.c power_menu).
#   1. polkit (config/polkit/50-stained-glass-power.rules, run by node as polkitd
#      runs it): the login and lock screens' accounts may suspend and hibernate;
#      anyone else is left to logind's defaults; shutting down is unchanged
#   2. the greeter, in a Wine virtual desktop on Xvfb, with a stand-in
#      sg-settingsctl (SG_SETTINGSCTL) that says the machine can suspend: the
#      menu is Sleep, Shut down, Restart, and Sleep runs `sleep suspend`
#   3. machine policy ShowSleepOption=0 takes Sleep off the menu
#   4. logind's "challenge" (a password would be asked) is no Sleep
# Items are read from SG_GREETER_DUMP; Return is pressed only when Sleep is the
# first item (Shut down must never be chosen: SG_POWERCTL is a dead path anyway).
# Mutants: SG_MUTANT=GREETER_NO_SLEEP (the greeter, -D) and SG_MUTANT=NO_SCREEN_SLEEP
# (the rule without its Sleep part) must fail.
#   SG_WINE_DIR=/opt/wine-sg sh test/greeter-sleep-test.sh
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
WINE_DIR="${SG_WINE_DIR:-/opt/wine-sg}"
MINGW="${MINGW64:-x86_64-w64-mingw32-gcc}"
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
T=$(mktemp -d /var/tmp/sg-greeter-sleep.XXXXXX); XP=
trap 'wineserver -k 2>/dev/null; [ -n "$XP" ] && kill "$XP" 2>/dev/null; type sg_kill_prefix >/dev/null 2>&1 && sg_kill_prefix "$T/pfx"; rm -rf "$T"' EXIT INT TERM

# ---- 1. polkit ----------------------------------------------------------------------------------
R="$HERE/config/polkit/50-stained-glass-power.rules"
if command -v node >/dev/null; then
    cp "$R" "$T/power.rules"
    # the mutant: the rule as it was, without its Sleep part
    [ "${SG_MUTANT:-}" = NO_SCREEN_SLEEP ] && sed -i '/var sleep = /,/polkit.Result.NOT_HANDLED;$/{/var ids = /!d}' "$T/power.rules" \
        && sed -i '/^    \/\/ Sleep and Hibernate/,/^    \/\/ own defaults/d' "$T/power.rules"
    ans() {   # action user active
        node -e '
const fs = require("fs"); const rules = [];
const polkit = { addRule: f => rules.push(f), addAdminRule: () => {}, Result: { YES: "yes", NO: "no", NOT_HANDLED: "nothandled" }, log: () => {} };
new Function("polkit", fs.readFileSync(process.argv[1], "utf8"))(polkit);
const subject = { user: process.argv[3], local: true, active: process.argv[4] === "1", isInGroup: () => false };
let r = "nothandled";
for (const f of rules) { const x = f({ id: process.argv[2] }, subject); if (x && x !== "nothandled") { r = x; break; } }
console.log(r);' "$T/power.rules" "org.freedesktop.login1.$1" "$2" "$3"
    }
    for who in sgsystem sggreet; do
        for a in suspend suspend-multiple-sessions hibernate; do
            r=$(ans $a $who 0)
            [ "$r" = yes ] && pass "polkit: $who (the lock and login screens) may $a" || fail "polkit: $who $a: $r"
        done
    done
    r=$(ans suspend bob 0); [ "$r" = nothandled ] && pass "polkit: anyone else's suspend is logind's default" || fail "polkit: bob suspend: $r"
    r=$(ans power-off sgsystem 0); [ "$r" = yes ] && pass "polkit: the lock screen still shuts down" || fail "polkit: power-off: $r"
    r=$(ans reboot bob 0); [ "$r" = nothandled ] && pass "polkit: an inactive person's reboot is logind's default" || fail "polkit: bob reboot: $r"
else
    echo "SKIP  polkit part: node missing"
fi
[ "${SG_MUTANT:-}" = NO_SCREEN_SLEEP ] && { [ $RC = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"; exit $RC; }

# ---- 2-4. the greeter ---------------------------------------------------------------------------
command -v Xvfb >/dev/null && command -v xdotool >/dev/null || { echo "SKIP: Xvfb or xdotool missing"; exit 77; }
command -v "$MINGW" >/dev/null || { echo "SKIP: no mingw"; exit 77; }
[ -x "$WINE_DIR/bin/wine" ] || { echo "SKIP: no wine at $WINE_DIR"; exit 77; }
unset DISPLAY WAYLAND_DISPLAY
export WINEPREFIX="$T/pfx" WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml=;winemenubuilder.exe=d" PATH="$WINE_DIR/bin:$PATH"
L="-lole32 -luuid -lgdi32 -luser32"
DEF=; [ "${SG_MUTANT:-}" = GREETER_NO_SLEEP ] && DEF=-DSG_MUTANT_GREETER_NO_SLEEP
# shellcheck disable=SC2086
"$MINGW" -O2 -mwindows $DEF -o "$T/greeter.exe" "$HERE/greeter/sg-greeter.c" $L 2>"$T/cc.log" \
    || { echo "FAIL  build"; cat "$T/cc.log"; exit 1; }
cat > "$T/probe.c" <<'EOC'
#include <windows.h>
#include <stdio.h>
int main( void )
{
    HWND h = FindWindowA( "SgGreeter", NULL );
    if (!h) { printf( "none\n" ); return 1; }
    SetForegroundWindow( h );
    PostMessageA( h, WM_COMMAND, MAKEWPARAM( 106, BN_CLICKED ), 0 );   /* ID_POWER */
    printf( "posted\n" );
    return 0;
}
EOC
"$MINGW" -O2 -o "$T/probe.exe" "$T/probe.c" -luser32 2>>"$T/cc.log" || { echo "FAIL  probe build"; cat "$T/cc.log"; exit 1; }
# the stand-in sg-settingsctl: answers sleep-caps from $T/caps, logs every call
cat > "$T/settingsctl" <<EOS
#!/bin/sh
echo "\$*" >> "$T/calls"
out=; prev=
for a in "\$@"; do [ "\$prev" = --out ] && out=\$a; prev=\$a; done
case "\$1" in sleep-caps) cat "$T/caps" > "\$out.tmp";; *) : > "\$out.tmp";; esac
mv "\$out.tmp" "\$out"
EOS
chmod 755 "$T/settingsctl"
export SG_SETTINGSCTL="$T/settingsctl" SG_GREETER_CURTAIN=0
Xvfb -displayfd 3 -screen 0 1280x800x24 -nolisten tcp 3>"$T/xvfb.display" >/dev/null 2>&1 & XP=$!
_x=0; while [ ! -s "$T/xvfb.display" ] && [ $_x -lt 100 ]; do sleep 0.1; _x=$((_x + 1)); done
[ -s "$T/xvfb.display" ] || { echo "FAIL  Xvfb did not start"; exit 1; }
export DISPLAY=":$(cat "$T/xvfb.display")"
timeout -s KILL 300 wine wineboot -i >/dev/null 2>&1; wineserver -w
wine reg add 'HKCU\Software\Wine\Explorer' /v Desktop /d Default /f >/dev/null 2>&1
wine reg add 'HKCU\Software\Wine\Explorer\Desktops' /v Default /d 1280x800 /f >/dev/null 2>&1
wineserver -w

# menu CAPS-FILE-CONTENT [press]: start the greeter, open its power menu, print the items; with
# "press", choose the first item when it is Sleep
menu() {
    printf '%b' "$1" > "$T/caps"; rm -f "$T/dump" "$T/calls"; : > "$T/calls"
    # its bridge pipe stays open (at its end the greeter closes)
    rm -f "$T/in"; mkfifo "$T/in"
    SG_GREETER_DUMP=$(wine winepath -w "$T/dump" 2>/dev/null | tr -d '\r') wine "$T/greeter.exe" /lock someone \
        <"$T/in" >/dev/null 2>&1 &
    exec 4>"$T/in"
    printf 'READY\n' >&4
    i=0; while [ $i -lt 60 ] && ! grep -q '^sleep-caps' "$T/calls"; do sleep 0.5; i=$((i + 1)); done
    sleep 2
    wine "$T/probe.exe" > "$T/probe.out" 2>&1; [ -n "${SG_GATE_DEBUG:-}" ] && cat "$T/probe.out" >&2
    i=0; while [ $i -lt 40 ] && [ ! -s "$T/dump" ]; do sleep 0.25; i=$((i + 1)); done
    items=$(tr -d '\r' < "$T/dump" 2>/dev/null | sed -n 's/^power: //p' | tail -1)
    if [ "${2:-}" = press ] && [ "${items#\[Sleep\]}" != "$items" ]; then
        sleep 0.5; xdotool key Down; sleep 0.3; xdotool key Return
        i=0; while [ $i -lt 40 ] && ! grep -q '^sleep suspend' "$T/calls"; do sleep 0.25; i=$((i + 1)); done
    else
        sleep 0.5; xdotool key Escape
    fi
    sleep 0.5
    exec 4>&-
    wineserver -k 2>/dev/null; wineserver -w 2>/dev/null
}

menu 'CAN suspend yes\nCAN hibernate no\n' press
[ "$items" = "[Sleep] [Shut down] [Restart]" ] && pass "the power menu is Sleep, Shut down, Restart (GitHub #48)" \
    || fail "the power menu: '$items' (GitHub #48: Sleep missing)"
grep -q '^sleep suspend --out ' "$T/calls" && pass "Sleep asks sg-settingsctl to suspend" \
    || fail "Sleep did not suspend: $(tr '\n' ';' < "$T/calls")"
[ "${SG_MUTANT:-}" = GREETER_NO_SLEEP ] && { [ $RC = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"; exit $RC; }

wine reg add 'HKLM\Software\Policies\Microsoft\Windows\Explorer' /v ShowSleepOption /t REG_DWORD /d 0 /f >/dev/null 2>&1
wineserver -w
menu 'CAN suspend yes\nCAN hibernate yes\n'
[ "$items" = "[Hibernate] [Shut down] [Restart]" ] && pass "machine policy ShowSleepOption=0 takes Sleep off it ($items)" \
    || fail "with ShowSleepOption=0: '$items'"
wine reg delete 'HKLM\Software\Policies\Microsoft\Windows\Explorer' /v ShowSleepOption /f >/dev/null 2>&1
wineserver -w

menu 'CAN suspend challenge\nCAN hibernate na\n'
[ "$items" = "[Shut down] [Restart]" ] && pass "logind would ask a password: no Sleep ($items)" \
    || fail "with suspend 'challenge': '$items'"

[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
