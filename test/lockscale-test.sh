#!/bin/sh
# The lock screen at the user's display scale (David 2026-10-06: "lock screen
# honours the user's chosen scale"). The session publishes its scale
# (sg-common.sh sg_publish_scale, run by sg_linux_scale at sign-in and on a
# change) as <user>.scale in the lock screen's drop directory, beside the
# lock picture; sg-lockd, as the machine account, trusts it no more than the
# picture and hands it to the lock UI (SG_LOCK_SCALE), which draws at it
# (sg_lock_scale; test/display-scale-test.sh checks that part):
#   - published 150: sg-lockd stages SCALE 150 for the user
#   - a symlink under the user's name, a number out of range, junk: SCALE 0
#     (the lock UI then takes the screen's recommended scale)
#   - none published: SCALE 0
# Mutant: SG_MUTANT_LOCK_SCALE_IGNORED (greeter/sg-lockd.c): SCALE 0 always.
# No Wine, no X: cc only.
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
CC="${CC:-cc}"
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
command -v "$CC" >/dev/null || { echo "SKIP: no C compiler"; exit 77; }
T=$(mktemp -d "${TMPDIR:-/tmp}/sg-lockscale.XXXXXX")
trap 'rm -rf "$T"' EXIT INT TERM
"$CC" -O2 -o "$T/lockd" "$HERE/greeter/sg-lockd.c" 2>"$T/cc.log" || { echo "FAIL  sg-lockd did not build"; cat "$T/cc.log"; exit 1; }
"$CC" -O2 -DSG_MUTANT_LOCK_SCALE_IGNORED -o "$T/lockd-mut" "$HERE/greeter/sg-lockd.c" 2>/dev/null || { echo "FAIL  the mutant did not build"; exit 1; }
mkdir -m 1733 "$T/drop"
export SG_LOCKSCREEN_DIR="$T/drop" TMPDIR="$T"
USER_NAME=$(id -un)
scale() { "${1:-$T/lockd}" --stage-picture "$USER_NAME" 2>/dev/null | sed -n 's/^SCALE //p'; }

[ "$(scale)" = 0 ] && pass "nothing published: SCALE 0 (the screen's recommended scale)" || fail "nothing published: SCALE $(scale)"
# as the session publishes it (sg_linux_scale -> sg_publish_scale)
env -i PATH=/usr/bin:/bin HOME="$T" SG_LOCKSCREEN_DIR="$T/drop" sh -c ". \"$HERE/lib/sg-common.sh\" >/dev/null 2>&1; sg_publish_scale 150"
[ "$(stat -c %u "$T/drop/$USER_NAME.scale" 2>/dev/null)" = "$(id -u)" ] && [ "$(scale)" = 150 ] \
    && pass "the session's 150% published as the user's own file, staged: SCALE 150" \
    || fail "published 150: file owner $(stat -c %u "$T/drop/$USER_NAME.scale" 2>/dev/null), SCALE $(scale)"
[ "$(scale "$T/lockd-mut")" = 0 ] && pass "MUTANT LOCK_SCALE_IGNORED caught (SCALE 0)" || fail "MUTANT LOCK_SCALE_IGNORED not caught"
cp "$T/drop/$USER_NAME.scale" "$T/keep"
rm -f "$T/drop/$USER_NAME.scale"; ln -s "$T/keep" "$T/drop/$USER_NAME.scale"
[ "$(scale)" = 0 ] && pass "a symlink under the user's name is not followed" || fail "a symlink was followed: SCALE $(scale)"
rm -f "$T/drop/$USER_NAME.scale"; echo 900 > "$T/drop/$USER_NAME.scale"
[ "$(scale)" = 0 ] && pass "900% (out of range) is not taken" || fail "900: SCALE $(scale)"
echo "rm -rf /" > "$T/drop/$USER_NAME.scale"
[ "$(scale)" = 0 ] && pass "junk is not taken" || fail "junk: SCALE $(scale)"
env -i PATH=/usr/bin:/bin HOME="$T" SG_LOCKSCREEN_DIR="$T/drop" sh -c ". \"$HERE/lib/sg-common.sh\" >/dev/null 2>&1; sg_publish_scale 125"
[ "$(scale)" = 125 ] && pass "a new scale replaces it: SCALE 125" || fail "125: SCALE $(scale)"
# the main display (GitHub #49): published by the session (sg_publish_main) as <user>.main,
# handed to the lock UI (SG_LOCK_MAIN), which puts the sign-in on it; a name that is not an
# output's is not taken
main() { "$T/lockd" --stage-picture "$USER_NAME" 2>/dev/null | sed -n 's/^MAIN //p'; }
[ "$(main)" = - ] && pass "no main display published: MAIN -" || fail "nothing published: MAIN $(main)"
env -i PATH=/usr/bin:/bin HOME="$T" SG_LOCKSCREEN_DIR="$T/drop" sh -c ". \"$HERE/lib/sg-common.sh\" >/dev/null 2>&1; sg_publish_main DP-2"
[ "$(stat -c %u "$T/drop/$USER_NAME.main" 2>/dev/null)" = "$(id -u)" ] && [ "$(main)" = DP-2 ] \
    && pass "the session's main display published as the user's own file, staged: MAIN DP-2" \
    || fail "published DP-2: MAIN $(main)"
echo 'DP-1; rm -rf /' > "$T/drop/$USER_NAME.main"
[ "$(main)" = - ] && pass "a main display that is not an output's name is not taken" || fail "junk main: MAIN $(main)"
# the monitors the lock screen's X screen spans (sg-lock-ui's sg_lock_monitors): from the
# compositor's outputs, logical sizes (scale, rotation), from the layout's top-left corner
mkdir -p "$T/bin" "$T/xdir"
cat > "$T/bin/wlr-randr" <<'W'
#!/bin/sh
[ "$WAYLAND_DISPLAY" = "$EXPECT_SOCK" ] || exit 1
cat <<'J'
[{"name": "DP-1", "enabled": true, "scale": 1.25, "transform": "normal", "position": {"x": 0, "y": 360},
  "modes": [{"width": 2400, "height": 1350, "current": true}]},
 {"name": "HDMI-A-1", "enabled": true, "scale": 1.0, "transform": "90", "position": {"x": 1920, "y": 0},
  "modes": [{"width": 1920, "height": 1080, "current": true}]},
 {"name": "DP-2", "enabled": false, "position": {"x": 0, "y": 0}, "modes": [{"width": 800, "height": 600, "current": true}]}]
J
W
chmod 755 "$T/bin/wlr-randr"
( PATH="$T/bin:$PATH" EXPECT_SOCK="$T/priv"; export PATH EXPECT_SOCK
  . "$HERE/lib/sg-common.sh" >/dev/null 2>&1; sg_lock_monitors "$T/xdir/monitors" "$T/priv" ) &
LM=$!
i=0; while [ $i -lt 30 ] && [ ! -s "$T/xdir/monitors" ]; do sleep 0.2; i=$((i + 1)); done
kill "$LM" 2>/dev/null; wait "$LM" 2>/dev/null
got=$(tr '\n' ';' < "$T/xdir/monitors" 2>/dev/null)
[ "$got" = "0 360 1920 1080 DP-1;1920 0 1080 1920 HDMI-A-1;" ] \
    && pass "the lock screen's monitors: logical places and sizes from the layout's corner, the ones on only" \
    || fail "lock monitors: '$got'"
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
