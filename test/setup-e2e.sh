#!/bin/sh
. "$(dirname "$0")/scratch-home.sh"
# The setup wizard, end to end on this machine: the real wizard under Wine on
# a private X server, the real bridge, the real sg-installd -- and a stand-in
# for sg-install that records what it was asked to do, since erasing a disk is
# the image gate's job (sg-image: make install-test).
#
# Driven from the keyboard, as remote support and the image gate drive it.
#
#   - Next on the license page does nothing until the terms are accepted
#   - Tab and Shift+Tab move in and out of the license text (it kept Tab;
#     mutant SG_MUTANT_LICENSE_TAB_TRAP)
#   - a password typed twice differently is refused, and nothing is installed
#   - the partitioner preselects the largest unallocated space Stained Glass
#     OS fits in -- never a partition that holds anything, though a Windows
#     drive's C: is larger (mutant SG_MUTANT_PRESELECT_ANY); with no such
#     space nothing is selected and Next waits; a partition with a file
#     system is installed to only after a warning that names it -- as
#     Windows when it looks like Windows -- is answered Yes (it opens on No;
#     mutant SG_MUTANT_NO_ERASE_CONFIRM); New
#     makes a partition of the size typed in the space chosen, and selects it;
#     Delete, confirmed, deletes the selected partition; nothing else is touched
#   - Enter on the "Ready to install" page presses Back, where the focus is
#   - the right place, account, full name, PC name, keyboard and password
#     reach sg-install, with the password on its stdin and nowhere on its
#     command line
#   - progress is shown, then "Restart now" asks for a restart
#   - "Try Stained Glass OS" closes Setup and leaves the answer for the
#     login screen; the Welcome page's keyboard (Danish) is then the live
#     system's: /etc/default/keyboard (the session's compositor) and the live
#     account's HKCU Preload (sg-oobe-user) -- GitHub #23, mutants
#     SG_MUTANT_LIVE_KEYBOARD_NOT_SENT (sg-setup.c), SG_MUTANT_LIVE_KEYBOARD_IGNORED
#     (sg-installd)
#   - the installation type page names what the drivers survey found: on a
#     Surface (fake DMI, the real sg-drivers) its touch screen and pen,
#     installed as an update after installation; on a ThinkPad nothing new
#
# Needs xvfb-run, xdotool, python3, wine and the built wizard and bridge.
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
BUILD="$HERE/build"
RC=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; RC=1; }

for t in xvfb-run xdotool python3 wine; do
    command -v "$t" >/dev/null || { echo "SKIP: $t not installed"; exit 77; }
done
if [ ! -f "$BUILD/sg-setup64.exe" ] || [ ! -x "$BUILD/sg-setup-bridge" ]; then echo "SKIP: run 'make greeter' first"; exit 77; fi

T=$(mktemp -d /var/tmp/sg-setup-e2e.XXXXXX)
export WINEPREFIX="$T/prefix" WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml="
# shellcheck disable=SC2317  # invoked via trap
cleanup() {
    [ -n "${SRV:-}" ] && kill "$SRV" 2>/dev/null
    wineserver -k 2>/dev/null
    command -v sg_kill_prefix >/dev/null 2>&1 && sg_kill_prefix "$WINEPREFIX"
    rm -rf "$T"
}
trap cleanup EXIT INT TERM

# The stand-in for sg-install, and for systemctl. It keeps a layout -- a
# "Windows" disk (system, MSR and data partitions, then unallocated space) and
# a blank one -- that New and Delete change, as the real one would.
printf 'DISK /dev/vdz\t26843545600\tQEMU HARDDISK\tgpt
PART /dev/vdz1\t/dev/vdz\t1\t104857600\t-\tsystem\tvfat\tSYSTEM
PART /dev/vdz2\t/dev/vdz\t2\t16777216\t-\tmsr\t-\t-
PART /dev/vdz3\t/dev/vdz\t3\t4294967296\t4000000000\tprimary\tntfs\tWindows
FREE /dev/vdz\t8628224\t43800576\t22425894912
DISK /dev/vdy\t32212254720\tQEMU HARDDISK\tnone
FREE /dev/vdy\t2048\t62910464\t32210157568
DISK /dev/vdx\t128849018880\tQEMU HARDDISK\tgpt
PART /dev/vdx1\t/dev/vdx\t1\t104857600\t-\tsystem\tvfat\tSYSTEM
PART /dev/vdx2\t/dev/vdx\t2\t128000000000\t60000000000\tprimary\tntfs\tOS
' > "$T/layout"
# A Windows PC's only drive: its system partition and C:, no unallocated space
printf 'DISK /dev/vdx\t128849018880\tQEMU HARDDISK\tgpt
PART /dev/vdx1\t/dev/vdx\t1\t104857600\t-\tsystem\tvfat\tSYSTEM
PART /dev/vdx2\t/dev/vdx\t2\t128000000000\t60000000000\tprimary\tntfs\tOS
' > "$T/layout-windows-only"
cat > "$T/sg-install" <<'EOS'
#!/bin/sh
case "$1" in
--list) printf '/dev/vdz\t26843545600\tQEMU HARDDISK\n'; exit 0 ;;
--layout) cat "$SG_T/layout"; exit 0 ;;
--new)   # --new DISK --start S --bytes B --yes
    echo "new $2 $4 $6" >> "$SG_T/ops"
    sectors=$(( $6 / 512 ))
    awk -F'\t' -v d="$2" -v s="$4" -v n="$sectors" -v b="$6" 'BEGIN { OFS = "\t" }
        $1 == "FREE " d && $2 == s {
            num = 0
            while ((getline l < ARGV[1]) > 0) if (l ~ "^PART " d) num++
            printf "PART %s%d\t%s\t%d\t%s\t-\tprimary\t-\t-\n", d, num + 1, d, num + 1, b
            if ($3 - n > 32768) printf "FREE %s\t%s\t%s\t%s\n", d, s + n, $3 - n, ($3 - n) * 512
            next
        }
        { print }' "$SG_T/layout" > "$SG_T/layout.new" && mv "$SG_T/layout.new" "$SG_T/layout"
    exit 0 ;;
--delete)
    echo "delete $2" >> "$SG_T/ops"
    awk -F'\t' -v p="$2" '$1 == "PART " p { printf "FREE %s\t1000000\t%d\t%s\n", $2, $4 / 512, $4; next } { print }' \
        "$SG_T/layout" > "$SG_T/layout.new" && mv "$SG_T/layout.new" "$SG_T/layout"
    exit 0 ;;
--format) echo "format $2" >> "$SG_T/ops"; exit 0 ;;
esac
printf '%s\n' "$@" > "$SG_T/install-args"
IFS= read -r pw; printf '%s' "$pw" > "$SG_T/install-password"
for p in 6 30 59 60 75; do echo "PROGRESS $p step $p"; sleep 0.3; done
case " $* " in *" --drivers "*) echo "MOKPASSWORD 12345678" ;; esac
for p in 85 95; do echo "PROGRESS $p step $p"; sleep 0.3; done
echo "PROGRESS 100 Installed."
EOS
# The drivers survey: an NVIDIA card (stood in), and the real sg-drivers'
# PC-model row from fake DMI tables -- a Surface Pro 7 for the installation,
# a ThinkPad for a second look at the type page (nothing new there).
cat > "$T/sg-drivers" <<'EOS'
#!/bin/sh
[ "$1" = --list ] || exit 0
printf 'DEVICE 0000:01:00.0\t10de:1c82\tNVIDIA graphics\tnvidia-driver firmware-misc-nonfree\tNVIDIA driver\n'
: > "$SG_T/no-pci"
SG_DRIVERS_DMI="$SG_T/dmi" SG_DRIVERS_PCI="$SG_T/no-pci" sh "$SG_HERE/bin/sg-drivers" --list
EOS
chmod +x "$T/sg-drivers"
for m in surface:"Microsoft Corporation":"Surface Pro 7" thinkpad:LENOVO:20XWCTO1WW; do
    d="$T/dmi-${m%%:*}"; mkdir -p "$d"; rest=${m#*:}
    printf '%s\n' "${rest%%:*}" > "$d/sys_vendor"; printf '%s\n' "${rest#*:}" > "$d/product_name"; : > "$d/product_family"
done
ln -sfn "$T/dmi-surface" "$T/dmi"
cat > "$T/systemctl" <<'EOS'
#!/bin/sh
echo "$@" >> "$SG_T/systemctl.log"
EOS
chmod +x "$T/sg-install" "$T/systemctl"

# sg-installd behind a socket, one instance per connection, as systemd would.
SOCK="$T/installd.sock"
mkdir -p "$T/etc/default"
printf 'XKBMODEL="pc105"\nXKBLAYOUT="us"\nXKBVARIANT=""\nXKBOPTIONS=""\n' > "$T/etc/default/keyboard"
SG_ETC="$T/etc" SG_T=$T SG_HERE=$HERE SG_INSTALL="$T/sg-install" SG_DRIVERS="$T/sg-drivers" SG_SYSTEMCTL="$T/systemctl" SG_INSTALLD_TEST=1 SG_INSTALLD_LOCK="$T/lock" \
python3 - "$SOCK" "$HERE/setup/sg-installd" 2>"$T/installd.log" <<'EOS' &
import os, socket, subprocess, sys
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(4)
while True:
    c, _ = s.accept()
    subprocess.Popen([sys.argv[2]], stdin=c.fileno(), stdout=c.fileno()); c.close()
EOS
SRV=$!
export SG_T="$T"

wineboot -i >/dev/null 2>&1
wineserver -w

cat > "$T/drive.sh" <<'EOS'
#!/bin/sh
# Runs inside xvfb-run.
set -u
SG_INSTALLD_SOCK="$SOCK" "$BRIDGE" "wine $EXE" 2>"$T/bridge.log" &
B=$!
w=0; until grep -q 'setup ready' "$T/bridge.log" 2>/dev/null; do
    sleep 0.5; w=$((w + 1)); [ "$w" -lt 120 ] || { echo "the wizard did not come up"; exit 1; }
done
sleep 1
k() { xdotool key --delay 80 "$@"; sleep 0.4; }
ty() { xdotool type --delay 60 "$1"; sleep 0.3; }
shot() { import -window root "$T/$1.png" 2>/dev/null; }
# Wait for the Nth time the wizard reports page $1.
page() {
    w=0; until [ "$(grep -c "page $1\$" "$T/bridge.log")" -ge "${2:-1}" ]; do
        sleep 0.3; w=$((w + 1)); [ "$w" -lt 100 ] || { echo "never reached page $1 (#${2:-1})"; shot "stuck-$1"; exit 1; }
    done
    sleep 0.5
}
page welcome; shot welcome
k Return                         # Next
page start; shot start
k Return                         # Install now
page license; shot license
k Return                         # not accepted: Next is disabled, nothing happens
sleep 1
grep -c 'page type$' "$T/bridge.log" > "$T/type-before-accept"
k shift+Tab; k Tab               # into the license text and out again (it kept Tab: David 2026-10-05)
k space; k Return                # accept, Next
page type
w=0; until grep -q 'sg-setup: drivers' "$T/bridge.log" || [ "$w" -gt 30 ]; do sleep 0.3; w=$((w + 1)); done
sleep 0.5; shot type
k Return                         # Custom
page account
ty 'Alice Owner'; k Tab; ty alice; k Tab; ty 'right4pass'; k Tab; ty 'wrong4pass'; k Tab; ty sg-installed
k Return                         # the passwords differ: refused, focus on the cleared confirm field
sleep 1; shot mismatch
grep -c 'page disk$' "$T/bridge.log" > "$T/disk-after-mismatch"
ty 'right4pass'; shot account
k Return                         # Next
page disk
w=0; until grep -q 'sg-setup: selected' "$T/bridge.log" || [ "$w" -gt 40 ]; do sleep 0.3; w=$((w + 1)); done
sleep 1; shot disk
# The largest place is preselected: the blank drive. Up to the Windows drive's
# unallocated space, then New, 15000 MB, Apply.
k Up; sleep 0.5
k Tab; k Tab                     # Refresh, New (Delete and Format are off for unallocated space)
k Return; sleep 0.5; shot new-size
k ctrl+a; ty 15000
k Return                         # Apply
w=0; until grep -q 'selected Drive 0 Partition 4' "$T/bridge.log" || [ "$w" -gt 40 ]; do sleep 0.3; w=$((w + 1)); done
sleep 1; shot after-new
k Return                         # Next, with the new partition
page ready; shot ready-partition
k Return                         # focus is on Back
page disk 2
echo "after-back $(test -e "$T/install-args" && echo installed || echo nothing)" > "$T/after-back"
w=0; until [ "$(grep -c 'sg-setup: layout' "$T/bridge.log")" -ge 3 ] || [ "$w" -gt 40 ]; do sleep 0.3; w=$((w + 1)); done
sleep 1
# Delete the new partition: Home, Down to Partition 4, Tab to Delete, and the
# warning's OK (it opens on Cancel).
k Home; k Down; k Down; k Down; sleep 0.5
k Tab; k Tab                     # Refresh, Delete
k Return; sleep 1; shot delete-warning
k Tab; k Return                  # OK
w=0; until grep -q '^delete' "$T/ops" 2>/dev/null || [ "$w" -gt 40 ]; do sleep 0.3; w=$((w + 1)); done
w=0; until [ "$(grep -c 'sg-setup: layout' "$T/bridge.log")" -ge 4 ] || [ "$w" -gt 40 ]; do sleep 0.3; w=$((w + 1)); done
sleep 1; shot after-delete
k Return                         # Next, with the preselected blank drive
page ready 2; shot ready-free
k Tab; k Return                  # from Back to Install
page installing; sleep 1; shot installing
page done; shot done
sleep 17                         # a Secure Boot password is on the page: no countdown
cp "$T/systemctl.log" "$T/systemctl-before" 2>/dev/null || : > "$T/systemctl-before"
k Return                         # Restart now
sleep 2
kill $B 2>/dev/null
wait $B 2>/dev/null
# "Try Stained Glass OS": the wizard closes and the bridge leaves the answer
# for the login screen, which signs in the live session.
mv "$T/bridge.log" "$T/bridge-install.log"
SG_SETUP_RESULT="$T/result" SG_INSTALLD_SOCK="$SOCK" "$BRIDGE" "wine $EXE" 2>"$T/bridge.log" &
B=$!
page welcome
k shift+Tab                      # the keyboard list: Danish (the 14th)
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13; do xdotool key Down; sleep 0.1; done
sleep 0.5; shot try-danish
k Tab; k Return; page start
k Tab; sleep 0.5; shot try
k Return                         # Try Stained Glass OS without installing it
w=0; while kill -0 $B 2>/dev/null && [ "$w" -lt 60 ]; do sleep 0.5; w=$((w + 1)); done
kill -0 $B 2>/dev/null && { echo "the wizard did not close for Try"; kill $B; }
cp "$T/etc/default/keyboard" "$T/try-keyboard" 2>/dev/null
cp "$T/etc/stained-glass/oobe.conf" "$T/try-oobe.conf" 2>/dev/null
# Dark app mode (a live session whose user chose it): the page is dark too,
# not white under dark controls (QA B34).
wine reg add 'HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' /v AppsUseLightTheme /t REG_DWORD /d 0 /f >/dev/null 2>&1
mv "$T/bridge.log" "$T/bridge-try.log"
SG_SETUP_RESULT="$T/result2" SG_INSTALLD_SOCK="$SOCK" "$BRIDGE" "wine $EXE" 2>"$T/bridge.log" &
B=$!
page welcome; sleep 1; shot dark-welcome
kill $B 2>/dev/null; wait $B 2>/dev/null
# A PC that is not a Surface: the type page as before, nothing new.
mv "$T/bridge.log" "$T/bridge-dark.log"
ln -sfn "$T/dmi-thinkpad" "$T/dmi"
SG_SETUP_RESULT="$T/result3" SG_INSTALLD_SOCK="$SOCK" "$BRIDGE" "wine $EXE" 2>"$T/bridge.log" &
B=$!
page welcome; k Return
page start; k Return
page license; k shift+Tab; k Tab; k space; k Return
page type
w=0; until grep -q 'sg-setup: drivers' "$T/bridge.log" || [ "$w" -gt 30 ]; do sleep 0.3; w=$((w + 1)); done
sleep 0.5; shot type-thinkpad
kill $B 2>/dev/null; wait $B 2>/dev/null
mv "$T/bridge.log" "$T/bridge-thinkpad.log"
# A Windows PC with no unallocated space: nothing preselected, Next does
# nothing; C: chosen by hand asks first (No stays, Yes goes on)
cp "$T/layout-windows-only" "$T/layout"
SG_SETUP_RESULT="$T/result4" SG_INSTALLD_SOCK="$SOCK" "$BRIDGE" "wine $EXE" 2>"$T/bridge.log" &
B=$!
page welcome; k Return
page start; k Return
page license; k shift+Tab; k Tab; k space; k Return
page type; k Return
page account
ty 'Bob Owner'; k Tab; ty bob; k Tab; ty 'right4pass'; k Tab; ty 'right4pass'; k Tab; ty sg-bob
k Return
page disk
w=0; until grep -q 'sg-setup: nothing preselected\|sg-setup: selected' "$T/bridge.log" || [ "$w" -gt 40 ]; do sleep 0.3; w=$((w + 1)); done
sleep 1; shot disk-windows-only
k Return; sleep 1                # Next: nothing chosen, nothing happens
grep -c 'page ready$\|confirm erase' "$T/bridge.log" > "$T/next-without-choice"
k End                            # C: (Drive 0 Partition 2), by hand
w=0; until grep -q 'selected Drive 0 Partition 2' "$T/bridge.log" || [ "$w" -gt 40 ]; do sleep 0.3; w=$((w + 1)); done
sleep 0.5
k Return                         # Next: the warning
w=0; until grep -q 'confirm erase' "$T/bridge.log" || [ "$w" -gt 40 ]; do sleep 0.3; w=$((w + 1)); done
sleep 1; shot erase-warning
k Return                         # it opens on No
sleep 1
grep -c 'page ready$' "$T/bridge.log" > "$T/ready-after-no"
k Return                         # Next again: the warning again
w=0; until [ "$(grep -c 'confirm erase' "$T/bridge.log")" -ge 2 ] || [ "$w" -gt 40 ]; do sleep 0.3; w=$((w + 1)); done
sleep 1; k y                     # Yes
page ready; shot ready-windows
kill $B 2>/dev/null; wait $B 2>/dev/null
mv "$T/bridge.log" "$T/bridge-windows.log"
EOS
chmod +x "$T/drive.sh"
export T SOCK BRIDGE="$BUILD/sg-setup-bridge" EXE="${SG_SETUP_EXE:-$BUILD/sg-setup64.exe}"
timeout 300 xvfb-run -a -s "-screen 0 1280x800x24" "$T/drive.sh"
rm -rf "$BUILD/artifacts-setup"; mkdir -p "$BUILD/artifacts-setup"; cp "$T"/*.png "$BUILD/artifacts-setup/" 2>/dev/null

# the page's background, a point left of the text, in both modes
lum() { convert "$T/$1.png" -format "%[fx:int(255*(0.299*p{$2,$3}.r+0.587*p{$2,$3}.g+0.114*p{$2,$3}.b))]" info: 2>/dev/null; }
PX=${SG_SETUP_PAGE_X:-400}; PY=${SG_SETUP_PAGE_Y:-600}
if command -v convert >/dev/null && [ -f "$T/welcome.png" ] && [ -f "$T/dark-welcome.png" ]; then
    lw=$(lum welcome "$PX" "$PY"); dw=$(lum dark-welcome "$PX" "$PY")
    if [ "${lw:-0}" -gt 200 ] && [ "${dw:-255}" -lt 60 ]; then pass "dark app mode: the page is dark ($dw), as its controls are; light mode light ($lw)"
    else fail "the page in dark mode: $dw (light: $lw) at $PX,$PY"; fi
else fail "no screenshots for the dark-mode check"; fi
if [ "$(cat "$T/type-before-accept" 2>/dev/null)" = 0 ]; then pass "the license terms must be accepted before Next"
else fail "Next worked without accepting the license terms"; fi
if [ "$(cat "$T/disk-after-mismatch" 2>/dev/null)" = 0 ]; then pass "a password typed twice differently is refused"
else fail "mismatched passwords reached the disk page"; fi
if grep -m1 'sg-setup: selected' "$T/bridge-install.log" | grep -q 'selected Drive 1 Unallocated Space$'; then
    pass "the largest place Stained Glass OS fits is preselected"
else fail "preselection: $(grep 'selected' "$T/bridge-install.log" | head -1)"; fi
if grep -q 'sg-setup: nothing preselected$' "$T/bridge-windows.log" 2>/dev/null && [ "$(cat "$T/next-without-choice" 2>/dev/null)" = 0 ]; then
    pass "a Windows PC with no unallocated space: nothing preselected, and Next does nothing until a place is chosen"
else fail "no unallocated space: $(grep 'selected\|preselected' "$T/bridge-windows.log" 2>/dev/null | head -2) next=$(cat "$T/next-without-choice" 2>/dev/null)"; fi
if grep -q 'sg-setup: confirm erase Drive 0 Partition 2: OS (Windows)$' "$T/bridge-windows.log" 2>/dev/null \
        && grep -q 'sg-setup: erase Drive 0 Partition 2: OS: no$' "$T/bridge-windows.log" && [ "$(cat "$T/ready-after-no" 2>/dev/null)" = 0 ]; then
    pass "C: chosen by hand: a warning that it holds Windows, opening on No -- No stays on the partitioner"
else fail "erase warning (No): $(grep 'erase' "$T/bridge-windows.log" 2>/dev/null | tr '\n' ' ') ready=$(cat "$T/ready-after-no" 2>/dev/null)"; fi
if grep -q 'sg-setup: erase Drive 0 Partition 2: OS: yes$' "$T/bridge-windows.log" 2>/dev/null && grep -q 'page ready$' "$T/bridge-windows.log"; then
    pass "...and Yes goes on to 'Ready to install'"
else fail "erase warning (Yes): $(grep 'erase\|page ready' "$T/bridge-windows.log" 2>/dev/null | tr '\n' ' ')"; fi
if grep -qx 'new /dev/vdz 8628224 15728640000' "$T/ops" 2>/dev/null; then pass "New made a 15000 MB partition in the unallocated space it was given"
else fail "New: $(cat "$T/ops" 2>/dev/null)"; fi
if grep -q 'selected Drive 0 Partition 4$' "$T/bridge-install.log"; then pass "the new partition is selected after New"
else fail "the new partition was not selected"; fi
if grep -qx 'delete /dev/vdz4' "$T/ops" 2>/dev/null; then pass "Delete, confirmed, deleted the selected partition"
else fail "Delete: $(cat "$T/ops" 2>/dev/null)"; fi
if ! grep -q 'vdz[123]' "$T/ops" 2>/dev/null; then pass "nothing was done to the partitions that were not chosen"
else fail "other partitions touched: $(cat "$T/ops")"; fi
if grep -q '^after-back nothing' "$T/after-back" 2>/dev/null; then pass "Enter on 'Ready to install' presses Back and installs nothing"
else fail "the ready page installed on Enter: $(cat "$T/after-back" 2>/dev/null)"; fi
if [ -f "$T/install-args" ]; then
    args=$(tr '\n' ' ' < "$T/install-args")
    case "$args" in
        *"--free /dev/vdy:2048:62910464 --user alice --hostname sg-installed --full-name Alice Owner --keyboard us --drivers --password-stdin --yes"*)
            pass "sg-install got the place, account, PC name, full name, keyboard and third-party drivers" ;;
        *) fail "sg-install arguments: $args" ;;
    esac
    case "$args" in *right4pass*|*wrong4pass*) fail "the password is on sg-install's command line" ;;
        *) pass "the password is not on the command line" ;; esac
    if [ "$(cat "$T/install-password")" = right4pass ]; then pass "the password reached sg-install on stdin"
    else fail "password on stdin: '$(cat "$T/install-password")'"; fi
else
    fail "sg-install was never run"
fi
if [ "$(cat "$T/result" 2>/dev/null)" = try ]; then pass "'Try Stained Glass OS' closes Setup and asks for the live session"
else fail "Try: '$(cat "$T/result" 2>/dev/null)'"; fi
if grep -qx 'XKBLAYOUT="dk"' "$T/try-keyboard" 2>/dev/null; then
    pass "the Welcome page's keyboard (Danish) is the live system's (/etc/default/keyboard: the session's compositor)"
else fail "live keyboard file: $(tr '\n' ' ' < "$T/try-keyboard" 2>/dev/null); wizard: $(grep 'keyboard' "$T/bridge-try.log" | tr '\n' ' ')"; fi
# the live account's Windows programs: sg-oobe-user at its sign-in, from oobe.conf
SG_OOBE_CONF="$T/try-oobe.conf" SG_LIB="$HERE/lib" SG_PREFIX="$WINEPREFIX" SG_WINE_DIR=/nonexistent XDG_RUNTIME_DIR="$T" sh "$HERE/lib/sg-oobe-user" >/dev/null 2>&1
pre=$(wine reg query 'HKCU\Keyboard Layout\Preload' /v 1 2>/dev/null | tr -d '\r' | awk '$1 == "1" { print $3 }')
if [ "$pre" = 00000406 ]; then pass "...and the live account's Windows programs' (HKCU Preload 1 = 00000406, Danish)"
else fail "live account's Preload 1: '$pre' (oobe.conf: $(tr '\n' ' ' < "$T/try-oobe.conf" 2>/dev/null))"; fi
if grep -q 'sg-setup: drivers NVIDIA graphics (the manufacturer.s driver), Microsoft Surface Pro 7 touch screen and pen (installed as an update after installation)$' "$T/bridge-install.log"; then
    pass "the installation type page shows what the drivers survey found, a Surface's touch screen and pen too"
else fail "drivers survey: $(grep 'sg-setup: drivers' "$T/bridge-install.log")"; fi
if grep -q 'sg-setup: drivers NVIDIA graphics (the manufacturer.s driver)$' "$T/bridge-thinkpad.log"; then
    pass "on a PC that is not a Surface the type page shows nothing new"
else fail "the ThinkPad's type page: $(grep 'sg-setup: drivers' "$T/bridge-thinkpad.log" 2>/dev/null)"; fi
if ! grep -q reboot "$T/systemctl-before" 2>/dev/null; then pass "with a Secure Boot password to note, Setup does not restart by itself"
else fail "Setup restarted by itself while showing the Secure Boot password"; fi
if grep -q 12345678 "$T/bridge-install.log" "$T/installd.log"; then fail "the Secure Boot password was logged"
else pass "the Secure Boot password is not logged"; fi
if grep -qx reboot "$T/systemctl.log" 2>/dev/null; then pass "'Restart now' restarts"
else fail "no restart: $(cat "$T/systemctl.log" 2>/dev/null)"; fi
if grep -q 'right4pass\|wrong4pass' "$T/bridge-install.log" "$T/bridge.log" "$T/installd.log"; then fail "a password was logged"
else pass "no password in the logs"; fi

echo
if [ "$RC" -eq 0 ]; then echo "RESULT: PASS"; else echo "RESULT: FAIL"; cat "$T/bridge.log" "$T/installd.log"; fi
exit "$RC"
