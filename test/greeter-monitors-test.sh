#!/bin/sh
. "$(dirname "$0")/scratch-home.sh"
# The lock screen over several monitors (GitHub #49): its X server is one screen over all of
# them, and the sign-in goes on the main display, as Windows' LogonUI puts it, with the picture
# on every display. sg-lock-ui writes the monitors (SG_LOCK_MONITORS: "x y w h name"), sg-lockd
# names the user's main display (SG_LOCK_MAIN); the greeter follows a change of either file
# content within a second or two (a monitor unplugged or back while locked).
#   1. a 1600x600 screen: A 0,0 600x600 (main), B 600,0 1000x600 -- the password box and the
#      power button on A (centred on the whole screen the box was on B)
#   2. the same file rewritten: B 0,0 1000x600, A 1000,0 600x600 -- they follow A to the right
#   3. no file: the whole screen, as before
#   4. as 1 at a 125% display scale (SG_LOGPIXELS=120): on A, in the scaled screen's units
# Mutant SG_MUTANT=LOCK_MONITORS_UNSCALED (the file's pixels against the scaled screen) fails 4.
# Mutant SG_MUTANT=LOCK_ONE_SCREEN (-DSG_MUTANT_LOCK_ONE_SCREEN: the file never read) fails 1, 2.
#   SG_WINE_DIR=/opt/wine-sg sh test/greeter-monitors-test.sh
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
WINE_DIR="${SG_WINE_DIR:-/opt/wine-sg}"
MINGW="${MINGW64:-x86_64-w64-mingw32-gcc}"
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
T=$(mktemp -d /var/tmp/sg-greeter-monitors.XXXXXX); XP=
trap 'wineserver -k 2>/dev/null; [ -n "$XP" ] && kill "$XP" 2>/dev/null; type sg_kill_prefix >/dev/null 2>&1 && sg_kill_prefix "$T/pfx"; rm -rf "$T"' EXIT INT TERM
command -v Xvfb >/dev/null || { echo "SKIP: Xvfb missing"; exit 77; }
command -v "$MINGW" >/dev/null || { echo "SKIP: no mingw"; exit 77; }
[ -x "$WINE_DIR/bin/wine" ] || { echo "SKIP: no wine at $WINE_DIR"; exit 77; }
unset DISPLAY WAYLAND_DISPLAY
export WINEPREFIX="$T/pfx" WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml=;winemenubuilder.exe=d" PATH="$WINE_DIR/bin:$PATH"
L="-lole32 -luuid -lgdi32 -luser32"
DEF=; case "${SG_MUTANT:-}" in ?*) DEF=-DSG_MUTANT_$SG_MUTANT ;; esac
# shellcheck disable=SC2086
"$MINGW" -O2 -mwindows $DEF -o "$T/greeter.exe" "$HERE/greeter/sg-greeter.c" $L 2>"$T/cc.log" \
    || { echo "FAIL  build"; cat "$T/cc.log"; exit 1; }
cat > "$T/probe.c" <<'EOC'
#include <windows.h>
#include <stdio.h>
/* the password box's and the power button's rectangles */
int main( void )
{
    HWND h = FindWindowA( "SgGreeter", NULL ), c;
    int ids[2] = { 102, 106 }, i;
    if (!h) { printf( "none\n" ); return 1; }
    for (i = 0; i < 2; i++)
    {
        RECT r;
        if (!(c = GetDlgItem( h, ids[i] )) || !GetWindowRect( c, &r )) { printf( "%d none\n", ids[i] ); continue; }
        printf( "%d %ld %ld %ld %ld\n", ids[i], r.left, r.top, r.right, r.bottom );
    }
    return 0;
}
EOC
"$MINGW" -O2 -o "$T/probe.exe" "$T/probe.c" -luser32 2>>"$T/cc.log" || { echo "FAIL  probe build"; cat "$T/cc.log"; exit 1; }
cat > "$T/settingsctl" <<EOS
#!/bin/sh
out=; prev=
for a in "\$@"; do [ "\$prev" = --out ] && out=\$a; prev=\$a; done
[ -n "\$out" ] && { printf 'CAN suspend no\n' > "\$out.tmp"; mv "\$out.tmp" "\$out"; }
EOS
chmod 755 "$T/settingsctl"
export SG_SETTINGSCTL="$T/settingsctl" SG_GREETER_CURTAIN=0
Xvfb -displayfd 3 -screen 0 1600x600x24 -nolisten tcp 3>"$T/xvfb.display" >/dev/null 2>&1 & XP=$!
_x=0; while [ ! -s "$T/xvfb.display" ] && [ $_x -lt 100 ]; do sleep 0.1; _x=$((_x + 1)); done
[ -s "$T/xvfb.display" ] || { echo "FAIL  Xvfb did not start"; exit 1; }
export DISPLAY=":$(cat "$T/xvfb.display")"
timeout -s KILL 300 wine wineboot -i >/dev/null 2>&1; wineserver -w
wine reg add 'HKCU\Software\Wine\Explorer' /v Desktop /d Default /f >/dev/null 2>&1
wine reg add 'HKCU\Software\Wine\Explorer\Desktops' /v Default /d 1600x600 /f >/dev/null 2>&1
wineserver -w

# where NAME: the password box's centre x and the power button's left, from the probe
where() { wine "$T/probe.exe" 2>/dev/null | tr -d '\r' > "$T/probe.out"
    bx=$(awk '$1 == 102 {print int(($2 + $4) / 2)}' "$T/probe.out"); px=$(awk '$1 == 106 {print $2}' "$T/probe.out"); }
printf '0 0 600 600 A\n600 0 1000 600 B\n' > "$T/monitors"
rm -f "$T/in"; mkfifo "$T/in"
SG_LOCK_MONITORS=$(wine winepath -w "$T/monitors" 2>/dev/null | tr -d '\r') SG_LOCK_MAIN=A \
    wine "$T/greeter.exe" /lock someone <"$T/in" >/dev/null 2>&1 &
exec 4>"$T/in"
printf 'READY\n' >&4
i=0; while [ $i -lt 60 ]; do where; [ -n "$bx" ] && break; sleep 0.5; i=$((i + 1)); done
sleep 2; where
[ "${bx:-0}" = 300 ] && [ "${px:-0}" = $((600 - 72)) ] \
    && pass "the sign-in on the main display A (box centre $bx, power button at $px)" \
    || fail "main display A: box centre ${bx:-none} (want 300), power button ${px:-none} (want 528): $(tr '\n' ';' < "$T/probe.out")"
printf '0 0 1000 600 B\n1000 0 600 600 A\n' > "$T/monitors.new"; mv -f "$T/monitors.new" "$T/monitors"
i=0; while [ $i -lt 20 ]; do sleep 0.5; where; [ "${bx:-0}" = 1300 ] && break; i=$((i + 1)); done
[ "${bx:-0}" = 1300 ] && [ "${px:-0}" = $((1600 - 72)) ] \
    && pass "the monitors rearranged while it is up: it follows the main display (box centre $bx, power at $px)" \
    || fail "after the change: box centre ${bx:-none} (want 1300), power ${px:-none} (want 1528)"
exec 4>&-
wineserver -k 2>/dev/null; wineserver -w 2>/dev/null
[ "${SG_MUTANT:-}" = LOCK_ONE_SCREEN ] && { [ $RC = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"; exit $RC; }

# no file: the whole screen
rm -f "$T/in"; mkfifo "$T/in"
wine "$T/greeter.exe" /lock someone <"$T/in" >/dev/null 2>&1 &
exec 4>"$T/in"
printf 'READY\n' >&4
i=0; while [ $i -lt 60 ]; do where; [ -n "$bx" ] && break; sleep 0.5; i=$((i + 1)); done
sleep 2; where
[ "${bx:-0}" = 800 ] && pass "no monitors given: the whole screen (box centre $bx)" || fail "no file: box centre ${bx:-none} (want 800)"
exec 4>&-
wineserver -k 2>/dev/null; wineserver -w 2>/dev/null

# 125%: Wine scales the greeter, whose screen is then 1280x480
printf '0 0 600 600 A\n600 0 1000 600 B\n' > "$T/monitors"
rm -f "$T/in"; mkfifo "$T/in"; export SG_LOGPIXELS=120
SG_LOCK_MONITORS=$(wine winepath -w "$T/monitors" 2>/dev/null | tr -d '\r') SG_LOCK_MAIN=A \
    wine "$T/greeter.exe" /lock someone <"$T/in" >/dev/null 2>&1 &
exec 4>"$T/in"
printf 'READY\n' >&4
i=0; while [ $i -lt 60 ]; do where; [ -n "$bx" ] && break; sleep 0.5; i=$((i + 1)); done
sleep 2; where
[ "${bx:-0}" = 240 ] && [ "${px:-0}" = $((480 - 72)) ] \
    && pass "at a 125% display scale: on the main display A too (box centre $bx, power button at $px)" \
    || fail "125%: box centre ${bx:-none} (want 240), power button ${px:-none} (want 408): $(tr '\n' ';' < "$T/probe.out")"
exec 4>&-
wineserver -k 2>/dev/null; wineserver -w 2>/dev/null
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
