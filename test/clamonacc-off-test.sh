#!/bin/sh
# ClamAV's own on-access scanner (clamav-clamonacc.service) is not enabled:
# as Debian ships it, it failed at every boot (i1748), and SG Defender is the
# real-time protection. On a scratch root, a machine as clamav-daemon left it:
# by our preset (images) and by the package's upgrade step (sg_clamonacc_off);
# an administrator's configured one stays. With a stand-in for systemctl's
# preset and disable, which reads the preset and the unit files (a build
# container has no systemctl), and with the real one where there is one.
# Mutant: --mutant (sg_clamonacc_off does nothing).
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
U=clamav-clamonacc.service
mkdir "$T/bin"
cat > "$T/bin/systemctl" <<'STUB'
#!/bin/sh
# systemctl --root=DIR preset|disable UNIT, as systemd has them: disable takes
# the links of the unit's [Install] section away, preset does what the first
# matching line of the preset files says (none: enable)
case "$1" in --root=/*) R=${1#--root=} ;; *) exit 1 ;; esac
unit="$R/usr/lib/systemd/system/$3"
[ $# = 3 ] && [ -f "$unit" ] || exit 1
want=$(sed -n 's/^WantedBy=//p' "$unit")
off() { for w in $want; do rm -f "$R/etc/systemd/system/$w.wants/$3"; done; }
case "$2" in
    disable) off "$@" ;;
    preset)
        said=$(cat "$R"/usr/lib/systemd/system-preset/*.preset 2>/dev/null | while read -r verb pat _; do
            case "$verb" in enable|disable) ;; *) continue ;; esac
            # shellcheck disable=SC2254
            case "$3" in $pat) echo "$verb"; break ;; esac
        done)
        if [ "$said" = disable ]; then off "$@"
        else for w in $want; do mkdir -p "$R/etc/systemd/system/$w.wants"; ln -sf "/usr/lib/systemd/system/$3" "$R/etc/systemd/system/$w.wants/$3"; done; fi ;;
    *) exit 1 ;;
esac
STUB
chmod 755 "$T/bin/systemctl"
machine() {   # NAME: a root with the unit enabled, as after clamav-daemon's postinst
    R="$T/$1"; W="$R/etc/systemd/system/multi-user.target.wants"
    mkdir -p "$R/usr/lib/systemd/system" "$R/usr/lib/systemd/system-preset" "$R/etc/clamav" "$W"
    printf '[Service]\nExecStart=/usr/sbin/clamonacc -F\n[Install]\nWantedBy=multi-user.target\n' > "$R/usr/lib/systemd/system/$U"
    printf 'User clamav\nOnAccessMaxFileSize 5M\n' > "$R/etc/clamav/clamd.conf"
    ln -s "/usr/lib/systemd/system/$U" "$W/$U"
}
enabled() { [ -L "$W/$U" ]; }
# the function alone: sg-common.sh as a whole is for an installed machine
sed -n '/^sg_clamonacc_off() {/,/^}/p' "$HERE/lib/sg-common.sh" > "$T/fn.sh"
[ "${1:-}" = --mutant ] && echo 'sg_clamonacc_off() { :; }' > "$T/fn.sh"
grep -q sg_clamonacc_off "$T/fn.sh" || { fail "no sg_clamonacc_off in sg-common.sh"; echo 'sg_clamonacc_off() { :; }' > "$T/fn.sh"; }
. "$T/fn.sh"

rounds() {   # NAME
    machine "$1-image"; cp "$HERE/config/preset/50-stained-glass.preset" "$R/usr/lib/systemd/system-preset/"
    systemctl --root="$R" preset "$U" >/dev/null 2>&1
    enabled && fail "a new image enables $U" || pass "a new image does not enable it (preset; $1)"
    machine "$1-upgraded"; enabled || fail "the scratch machine does not have it enabled"
    sg_clamonacc_off "$R"
    enabled && fail "an upgraded machine still starts it" || pass "an installed machine stops starting it ($1)"
    machine "$1-admin"; echo 'OnAccessExcludeUname clamav' >> "$R/etc/clamav/clamd.conf"
    sg_clamonacc_off "$R"
    enabled && pass "one an administrator configured stays ($1)" || fail "an administrator's on-access scanner was turned off"
}
( PATH="$T/bin:$PATH"; rounds "stand-in"; exit $RC ) || RC=1
if command -v systemctl >/dev/null; then rounds systemctl; fi
P="$HERE/debian/sg-session.postinst"
grep -q 'sg_clamonacc_off /' "$P" && pass "the package's upgrade runs it" || fail "sg-session.postinst does not run it"
exit $RC
