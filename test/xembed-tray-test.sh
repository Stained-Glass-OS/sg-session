#!/bin/sh
. "$(dirname "$0")/scratch-home.sh"
# xembed-tray-test.sh -- Linux programs' old X tray icons in the taskbar (tray/sg-xembed-tray).
#
# Under Xvfb, on a private session bus: sg-xembed-tray owns the freedesktop system tray
# (_NET_SYSTEM_TRAY_S0), the real sg-sni-bridge is the session's StatusNotifierWatcher, its icon
# program a stand-in recording what it is told. A stand-in Linux program (test/xembed-icon.c) docks
# a green icon as GtkStatusIcon does. Checked:
#   - the icon reaches the taskbar as its own item: the icon program is told ADD with the program's
#     name as the tooltip and a picture of the icon (green, from the icon's own pixels);
#   - a left click in the taskbar (the icon program's ACT) is a press of button 1 on the program's
#     icon, a right click (CTX) button 3 -- the program opens its window or its menu;
#   - the program quitting takes its icon away (DEL).
# Mutants (built with -D): SG_MUTANT_XEMBED_NO_DOCK, SG_MUTANT_XEMBED_NO_CLICK -- each must fail it.
#   SG_XEMBED_EXE  the tray to test (default build/sg-xembed-tray)
# Its sockets (X, the bus) are private ones: run it in a network namespace of its own (the
# Makefile does, through SG_NETNS when given).
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
EXE=${SG_XEMBED_EXE:-$HERE/build/sg-xembed-tray}
T=$(mktemp -d /var/tmp/xembed-tray-test.XXXXXX)
fails=0
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }
for t in Xvfb dbus-run-session cc; do command -v $t >/dev/null || { echo "SKIP: needs $t"; exit 77; }; done
python3 -c 'import gi; gi.require_version("GdkPixbuf", "2.0"); from gi.repository import GdkPixbuf' 2>/dev/null || { echo "SKIP: needs python3-gi with GdkPixbuf"; exit 77; }
[ -x "$EXE" ] || { echo "FAIL  no tray at $EXE"; exit 1; }
unset DISPLAY WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS
trap 'kill $(cat "$T/pids" 2>/dev/null) 2>/dev/null; rm -rf "$T"' EXIT INT TERM
export HOME="$T/home" WINEPREFIX="$T/pfx" USER=gate
mkdir -p "$HOME"
cc -O2 -o "$T/icon" "$HERE/test/xembed-icon.c" -lX11 || { echo "FAIL  stand-in did not build"; exit 1; }
# the stand-in icon program: what it is told to host.in; lines written to inj are its own (clicks)
cat > "$T/host.py" <<'PY'
import os, select, sys
inj = os.open(sys.argv[2], os.O_RDWR)
out = open(sys.argv[1], "a", buffering=1)
sys.stdout.write("READY\n"); sys.stdout.flush()
while True:
    r, _, _ = select.select([0, inj], [], [])
    if 0 in r:
        line = sys.stdin.readline()
        if not line:
            break
        out.write(line)
    if inj in r:
        sys.stdout.write(os.read(inj, 4096).decode()); sys.stdout.flush()
PY
mkfifo "$T/inj" "$T/quit"
Xvfb -displayfd 3 -screen 0 1024x768x24 -nolisten tcp 3>"$T/display" >/dev/null 2>&1 & echo $! >> "$T/pids"
i=0; while [ ! -s "$T/display" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
export DISPLAY=":$(cat "$T/display")"
cat > "$T/inner.sh" <<EOF
SG_SNI_BRIDGE_LOG="$T/bridge.log" python3 "$HERE/lib/sg-sni-bridge" python3 "$T/host.py" "$T/host.in" "$T/inj" &
echo \$! >> "$T/pids"
sleep 2
SG_XEMBED_LOG="$T/tray.log" "$EXE" & echo \$! >> "$T/pids"
sleep 1
"$T/icon" "$T/icon.log" < "$T/quit" & echo \$! >> "$T/pids"
exec 9>"$T/quit"
i=0; while [ \$i -lt 40 ] && ! grep -q '^ADD ' "$T/host.in" 2>/dev/null; do sleep 0.25; i=\$((i + 1)); done
K=\$(sed -n 's/^ADD \([^\t]*\)\t.*/\1/p' "$T/host.in" | head -1)
echo "ACT \$K 900 750" > "$T/inj"; sleep 1.5
echo "CTX \$K 900 750" > "$T/inj"; sleep 1.5
echo q >&9; exec 9>&-
i=0; while [ \$i -lt 40 ] && ! grep -q '^DEL ' "$T/host.in" 2>/dev/null; do sleep 0.25; i=\$((i + 1)); done
EOF
timeout 60 dbus-run-session -- sh "$T/inner.sh" >/dev/null 2>&1
add=$(grep '^ADD ' "$T/host.in" 2>/dev/null | head -1)
tip=$(printf '%s' "$add" | cut -f2)
png=$(printf '%s' "$add" | cut -f3 | sed 's/.*\\//')
green=0
[ -n "$png" ] && green=$(python3 - "$WINEPREFIX/drive_c/users/gate/AppData/Local/Temp/sg-sni/$png" <<'PY'
import sys
import gi
gi.require_version("GdkPixbuf", "2.0")
from gi.repository import GdkPixbuf
try:
    pb = GdkPixbuf.Pixbuf.new_from_file(sys.argv[1])
except Exception:
    print(0); sys.exit()
d, n, st = pb.get_pixels(), pb.get_n_channels(), pb.get_rowstride()
c = 0
for y in range(pb.get_height()):
    for x in range(pb.get_width()):
        p = d[y * st + x * n: y * st + x * n + n]
        if p[0] == 0x20 and p[1] == 0xc0 and p[2] == 0x40 and (n < 4 or p[3] == 255):
            c += 1
print(c)
PY
)
[ "$tip" = "Gate Tray" ] && [ "${green:-0}" -ge 100 ] \
    && pass "a docked X tray icon is in the taskbar as its own item: its name, its own picture ($green green pixels)" \
    || fail "the X tray icon in the taskbar: '$add' ($green green pixels); tray: $(tail -3 "$T/tray.log" 2>/dev/null | tr '\n' '|')"
grep -qx 'press 1' "$T/icon.log" 2>/dev/null && pass "a left click on it in the taskbar is a click of button 1 on the program's icon" \
    || fail "left click: $(tr '\n' '|' < "$T/icon.log" 2>/dev/null)"
grep -qx 'press 3' "$T/icon.log" 2>/dev/null && pass "a right click, button 3 (the program opens its menu)" \
    || fail "right click: $(tr '\n' '|' < "$T/icon.log" 2>/dev/null)"
grep -q '^DEL ' "$T/host.in" 2>/dev/null && pass "the program quitting takes its icon away" \
    || fail "after the program quit: $(tr '\n' '|' < "$T/host.in" 2>/dev/null)"
[ "$fails" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
[ "$fails" = 0 ]
