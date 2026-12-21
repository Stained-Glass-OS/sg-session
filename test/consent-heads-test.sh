#!/bin/sh
. "$(dirname "$0")/scratch-home.sh"
# The consent prompt over several monitors (ledger i1631). Its X server is one screen over all of
# them, and the panel was centred on the whole: across the seam between two monitors. As Windows'
# consent prompt, it goes on the display the requesting window is on (SG_CONSENT_WINDOW, "X Y" in
# ten-thousandths of the requester's screen: wine-sg 8941 -> sg-elevate --window -> the broker),
# else on the requester's main display (SG_LOCK_MAIN); sg-consent-ui writes the monitors
# (SG_LOCK_MONITORS: "x y w h name", as the lock screen's). A 1600x600 screen, A 0,0 600x600 and
# B 600,0 1000x600; the panel's centre comes from its No button:
#   1. main display B, no window: on B (centre 1100)
#   2. main display B, the window on A ("1875 5000"): on A (centre 300)
#   3. no main display named, no window: the top-left one, A (300)
#   4. no monitors file: the whole screen, as before (800)
#   5. sg-elevate --window "X Y" puts SG_REQUEST_WINDOW=X Y in its request; a malformed one nothing
# Mutants: SG_MUTANT=CONSENT_ACROSS_SEAM fails 1-3, SG_MUTANT=CONSENT_IGNORES_WINDOW fails 2.
#   SG_WINE_DIR=/opt/wine-sg sh test/consent-heads-test.sh   (an AF_UNIX socket: inside netns-run / unshare -rn)
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
WINE_DIR="${SG_WINE_DIR:-/opt/wine-sg}"
MINGW="${MINGW64:-x86_64-w64-mingw32-gcc}"
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
T=$(mktemp -d /var/tmp/sg-consent-heads.XXXXXX); XP=
trap 'wineserver -k 2>/dev/null; [ -n "$XP" ] && kill "$XP" 2>/dev/null; type sg_kill_prefix >/dev/null 2>&1 && sg_kill_prefix "$T/pfx"; rm -rf "$T"' EXIT
trap 'exit 1' INT TERM
command -v Xvfb >/dev/null || { echo "SKIP: Xvfb missing"; exit 77; }
command -v "$MINGW" >/dev/null || { echo "SKIP: no mingw"; exit 77; }
command -v python3 >/dev/null || { echo "SKIP: no python3"; exit 77; }
[ -x "$WINE_DIR/bin/wine" ] || { echo "SKIP: no wine at $WINE_DIR"; exit 77; }
unset DISPLAY WAYLAND_DISPLAY SG_LOCK_CONTROL SG_LOCK_MAIN SG_LOCK_MONITORS SG_CONSENT_WINDOW
export WINEPREFIX="$T/pfx" WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml=;winemenubuilder.exe=d" PATH="$WINE_DIR/bin:$PATH"

# 5 first (no Wine): what sg-elevate sends the broker
${CC:-cc} -O2 -o "$T/sg-elevate" "$HERE/broker/sg-elevate.c" 2>"$T/cc.log" || { echo "FAIL  sg-elevate build"; cat "$T/cc.log"; exit 1; }
cat > "$T/broker.py" <<'EOP'
import socket, struct, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1]); s.listen(1); s.settimeout(20)
c, _ = s.accept(); c.settimeout(20)
n = struct.unpack('I', c.recv(4, socket.MSG_WAITALL))[0]
blob = b''
while len(blob) < n:
    blob += c.recv(n - len(blob))
c.sendall(b'\x01')
c.close()
print('\n'.join(x.decode() for x in blob.split(b'\0') if x.startswith(b'SG_REQUEST_WINDOW=')) or 'none')
EOP
elev() {   # WINDOW: the SG_REQUEST_WINDOW the broker got
    rm -f "$T/broker.sock"
    python3 -I "$T/broker.py" "$T/broker.sock" > "$T/broker.out" 2>&1 & bp=$!
    i=0; while [ ! -S "$T/broker.sock" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
    SG_BROKER_SOCK="$T/broker.sock" timeout 20 "$T/sg-elevate" --window "$1" -- /bin/true >/dev/null 2>&1
    wait "$bp"; cat "$T/broker.out"
}
got=$(elev "1875 5000")
[ "$got" = "SG_REQUEST_WINDOW=1875 5000" ] && pass "sg-elevate --window \"1875 5000\": $got" || fail "sg-elevate --window: '$got'"
got=$(elev "1875 5000; rm -rf /")
[ "$got" = none ] && pass "a malformed --window is not sent" || fail "malformed --window: '$got'"

DEF=
case "${SG_MUTANT:-}" in ?*) DEF=-DSG_MUTANT_$SG_MUTANT ;; esac
"$MINGW" -O2 -mwindows $DEF -o "$T/consent.exe" "$HERE/greeter/sg-consent.c" \
    -lgdi32 -luser32 -lwintrust -lcrypt32 -lversion -lshlwapi -lshell32 2>"$T/cc.log" \
    || { echo "FAIL  build"; cat "$T/cc.log"; exit 1; }
cat > "$T/probe.c" <<'EOC'
#include <windows.h>
#include <stdio.h>
#include <string.h>
/* the prompt's No button, on its own desktop (sg-consent-<pid>) */
static char found[64];
static BOOL CALLBACK desk( LPSTR name, LPARAM lp ) { if (!strncmp( name, "sg-consent-", 11 )) lstrcpynA( found, name, 64 ); return TRUE; }
int main( void )
{
    HDESK d;
    HWND h, no;
    RECT r;
    EnumDesktopsA( GetProcessWindowStation(), desk, 0 );
    if (!found[0] || !(d = OpenDesktopA( found, 0, FALSE, GENERIC_ALL )) || !SetThreadDesktop( d )) { printf( "none\n" ); return 1; }
    if (!(h = FindWindowA( "SgConsent", NULL )) || !(no = GetDlgItem( h, 202 )) || !GetWindowRect( no, &r )) { printf( "none\n" ); return 1; }
    printf( "%ld %ld\n", r.left, r.top );
    return 0;
}
EOC
"$MINGW" -O2 -o "$T/probe.exe" "$T/probe.c" -luser32 2>>"$T/cc.log" || { echo "FAIL  probe build"; cat "$T/cc.log"; exit 1; }
Xvfb -displayfd 3 -screen 0 1600x600x24 -nolisten tcp 3>"$T/xvfb.display" >/dev/null 2>&1 & XP=$!
_x=0; while [ ! -s "$T/xvfb.display" ] && [ $_x -lt 100 ]; do sleep 0.1; _x=$((_x + 1)); done
[ -s "$T/xvfb.display" ] || { echo "FAIL  Xvfb did not start"; exit 1; }
export DISPLAY=":$(cat "$T/xvfb.display")"
timeout -s KILL 300 wine wineboot -i >/dev/null 2>&1; wineserver -w
printf '0 0 600 600 A\n600 0 1000 600 B\n' > "$T/monitors"
MON=$(wine winepath -w "$T/monitors" 2>/dev/null | tr -d '\r')

# centre MAIN WINDOW MONITORS: the panel's centre x (its No button is at 416 from the panel's left,
# the panel 560 wide: the centre is 136 left of the button)
centre() {
    rm -f "$T/in"; mkfifo "$T/in"
    env ${1:+SG_LOCK_MAIN=$1} ${2:+SG_CONSENT_WINDOW="$2"} ${3:+SG_LOCK_MONITORS="$3"} \
        wine "$T/consent.exe" /consent admin someone 'C:\windows\notepad.exe' <"$T/in" >/dev/null 2>&1 &
    exec 4>"$T/in"
    cx=; i=0
    while [ $i -lt 60 ]; do
        set -- $(wine "$T/probe.exe" 2>/dev/null | tr -d '\r')
        [ $# = 2 ] && { cx=$(($1 - 136)); break; }
        sleep 0.5; i=$((i + 1))
    done
    exec 4>&-
    wineserver -k 2>/dev/null; wineserver -w 2>/dev/null
}
centre B "" "$MON"
[ "${cx:-0}" = 1100 ] && pass "main display B, no window: on B (centre $cx)" || fail "main B: centre ${cx:-none} (want 1100)"
centre B "1875 5000" "$MON"
[ "${cx:-0}" = 300 ] && pass "the requesting window on A: on A (centre $cx)" || fail "window on A: centre ${cx:-none} (want 300)"
centre "" "" "$MON"
[ "${cx:-0}" = 300 ] && pass "no main display named: the top-left one, A (centre $cx)" || fail "no main: centre ${cx:-none} (want 300)"
centre "" "" ""
[ "${cx:-0}" = 800 ] && pass "no monitors given: the whole screen (centre $cx)" || fail "no file: centre ${cx:-none} (want 800)"
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
