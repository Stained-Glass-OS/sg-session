#!/bin/sh
# sg-boot-splash: an installed machine's boot becomes the quiet one (the
# splash, no Linux text) and each boot entry gets a "(recovery mode)" twin
# that shows it all; live entries are left alone; a twin whose kernel went
# goes; Plymouth's theme is ours, its other settings kept; twice is once; the
# kernel-install plugin makes a new kernel's twin. On a stand-in ESP.
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
RC=0; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT INT TERM
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
E="$T/esp"; mkdir -p "$E/loader/entries" "$T/theme"
touch "$T/theme/stained-glass.plymouth" "$T/theme/stained-glass.script"
export SG_ESP="$E" SG_KERNEL_CMDLINE="$T/cmdline" SG_PLYMOUTHD_CONF="$T/plymouthd.conf" SG_THEME_DIR="$T/theme" SG_NO_INITRD=1
OLD="root=PARTUUID=abc rw console=ttyS0 console=tty0 systemd.show_status=yes loglevel=7"
echo "$OLD" > "$T/cmdline"
printf '[Daemon]\nTheme=spinner\nDeviceTimeout=5\n' > "$T/plymouthd.conf"
cat > "$E/loader/entries/debian-6.12.1.conf" <<EOF
title      Stained Glass OS 0.1
version    6.12.1
sort-key   stained-glass
options    $OLD
linux      /debian/6.12.1/linux
initrd     /debian/6.12.1/initrd.img-6.12.1
EOF
printf 'title Stained Glass OS (live)\noptions %s systemd.volatile=overlay\nlinux /x\n' "$OLD" > "$E/loader/entries/sg-live.conf"
printf 'title Old (recovery mode)\noptions x\n' > "$E/loader/entries/debian-6.11.9-recovery.conf"
# sg-snapshot's own: the conversion's entry is deliberately not quiet
printf 'title Stained Glass OS -- converting the system drive\nlinux /c/vmlinuz\noptions root=PARTUUID=abc rw console=ttyS0 sg.convert=btrfs panic=30\n' > "$E/loader/entries/Sg-convert.conf"
cp "$E/loader/entries/Sg-convert.conf" "$T/sg-convert.orig"

sh "$HERE/bin/sg-boot-splash" apply
c=$(cat "$T/cmdline")
{ echo " $c " | grep -q ' quiet splash ' && echo " $c " | grep -q ' loglevel=3 ' && ! echo " $c " | grep -q 'loglevel=7\|show_status=yes' \
  && echo " $c " | grep -q ' root=PARTUUID=abc rw console=ttyS0 console=tty0 '; } \
    && pass "kernels to come boot quietly (loud values replaced, the rest kept)" || fail "cmdline: $c"
o=$(sed -n 's/^options *//p' "$E/loader/entries/debian-6.12.1.conf")
[ "$o" = "$c" ] && pass "the boot entry too" || fail "entry options: $o"
r="$E/loader/entries/debian-6.12.1-recovery.conf"
ro=$(sed -n 's/^options *//p' "$r" 2>/dev/null)
{ grep -qx 'title      Stained Glass OS 0.1 (recovery mode)' "$r" && grep -q '^linux      /debian/6.12.1/linux$' "$r" \
  && grep -q '^initrd     /debian/6.12.1/initrd.img-6.12.1$' "$r" && ! echo " $ro " | grep -q ' quiet \| splash ' \
  && echo " $ro " | grep -q ' plymouth.enable=0 ' && echo " $ro " | grep -q ' root=PARTUUID=abc rw '; } \
    && pass "a recovery-mode twin shows Linux's messages (no quiet, no splash), same kernel" || fail "recovery: $(cat "$r" 2>&1)"
grep -q 'loglevel=7$' "$E/loader/entries/sg-live.conf" || grep -q 'loglevel=7 systemd.volatile' "$E/loader/entries/sg-live.conf" \
    && [ ! -e "$E/loader/entries/sg-live-recovery.conf" ] && pass "live entries are left alone" || fail "live: $(ls "$E/loader/entries")"
[ ! -e "$E/loader/entries/debian-6.11.9-recovery.conf" ] && pass "a twin whose kernel is gone goes" || fail "orphan twin kept"
cmp -s "$E/loader/entries/Sg-convert.conf" "$T/sg-convert.orig" && [ ! -e "$E/loader/entries/Sg-convert-recovery.conf" ] \
    && pass "sg-snapshot's entries (restore points, undo, the conversion) are left as they are: no twin, not made quiet" || fail "Sg- entry touched: $(ls "$E/loader/entries")"
{ grep -qx 'Theme=stained-glass' "$T/plymouthd.conf" && grep -qx 'ShowDelay=0' "$T/plymouthd.conf" && grep -qx 'DeviceTimeout=8' "$T/plymouthd.conf" \
  && [ "$(grep -c '^Theme=' "$T/plymouthd.conf")" = 1 ]; } && pass "Plymouth's theme is ours, shown at once" || fail "conf: $(cat "$T/plymouthd.conf")"
# (the theme scales itself to the screen's display scale: Plymouth's own
# device scale off -- it doubled the 100% pictures, soft)
grep -qx 'DeviceScale=1' "$T/plymouthd.conf" && pass "Plymouth's device scale is 1: the theme scales itself, crisp" \
    || fail "no DeviceScale=1: $(cat "$T/plymouthd.conf")"
# the theme as Debian's plymouth-set-default-theme reads it (its awk: only the
# section's first key) -- what update-initramfs puts in a kernel update's initrd
pst=$(grep -v '^#' "$T/plymouthd.conf" | awk 'BEGIN { RS="[[][[:blank:]]*[^[:space:]]+[:blank:]*[]\n]"; FS="[=[:space:]]+"; OFS=""; ORS="" } $1 ~/Theme/ { print $2 }')
[ "$pst" = stained-glass ] && pass "plymouth-set-default-theme reads our theme (the initrds get it)" \
    || fail "plymouth-set-default-theme would read '$pst': $(tr '\n' ' ' < "$T/plymouthd.conf")"
before=$(cat "$T/cmdline" "$E"/loader/entries/*.conf "$T/plymouthd.conf" | md5sum)
sh "$HERE/bin/sg-boot-splash" apply
[ "$(cat "$T/cmdline" "$E"/loader/entries/*.conf "$T/plymouthd.conf" | md5sum)" = "$before" ] && pass "a second run changes nothing" || fail "not idempotent"

# kernel-install: a new kernel's entry gets its twin; a removed one's goes
sed 's/6\.12\.1/6.12.2/g' "$E/loader/entries/debian-6.12.1.conf" > "$E/loader/entries/debian-6.12.2.conf"
mkdir -p "$T/bin"; ln -s "$HERE/bin/sg-boot-splash" "$T/bin/sg-boot-splash"
sed "s#/usr/bin/sg-boot-splash#$T/bin/sg-boot-splash#" "$HERE/kernel/91-sg-recovery.install" > "$T/plugin"
KERNEL_INSTALL_LAYOUT=bls KERNEL_INSTALL_BOOT_ROOT="$E" KERNEL_INSTALL_ENTRY_TOKEN=debian sh "$T/plugin" add 6.12.2 /x
grep -q '(recovery mode)' "$E/loader/entries/debian-6.12.2-recovery.conf" 2>/dev/null && pass "kernel-install: a new kernel gets its recovery twin" || fail "plugin add"
KERNEL_INSTALL_LAYOUT=bls KERNEL_INSTALL_BOOT_ROOT="$E" KERNEL_INSTALL_ENTRY_TOKEN=debian sh "$T/plugin" remove 6.12.2 /x
[ ! -e "$E/loader/entries/debian-6.12.2-recovery.conf" ] && pass "and loses it when the kernel goes" || fail "plugin remove"

# a twin that cannot be written (the boot partition full: the write or its
# flush fails) leaves nothing behind -- no .tmp, no half twin
sed 's/6\.12\.1/6.12.3/g' "$E/loader/entries/debian-6.12.1.conf" > "$E/loader/entries/debian-6.12.3.conf"
mkdir -p "$T/failbin"; printf '#!/bin/sh\nexit 1\n' > "$T/failbin/sync"; chmod 755 "$T/failbin/sync"
PATH="$T/failbin:$PATH" sh "$HERE/bin/sg-boot-splash" recovery-entry "$E/loader/entries/debian-6.12.3.conf"
if ls "$E"/loader/entries/ | grep -q '\.tmp$' || [ -e "$E/loader/entries/debian-6.12.3-recovery.conf" ]; then
    fail "a failed twin left files behind: $(ls "$E/loader/entries" | tr '\n' ' ')"
else pass "a twin that cannot be written leaves nothing behind (no .tmp)"; fi
sh "$HERE/bin/sg-boot-splash" recovery-entry "$E/loader/entries/debian-6.12.3.conf"
[ -f "$E/loader/entries/debian-6.12.3-recovery.conf" ] && ! ls "$E"/loader/entries/ | grep -q '\.tmp$' \
    && pass "a twin written normally leaves no .tmp" || fail "after a normal write: $(ls "$E/loader/entries" | tr '\n' ' ')"
rm -f "$E/loader/entries/debian-6.12.3.conf" "$E/loader/entries/debian-6.12.3-recovery.conf"

# GitHub #51: Setup's entry for the kernel it installed was TOKEN-TOKEN-VERSION.conf, titled
# "Stained Glass OS"; kernel-install made TOKEN-VERSION.conf ("Stained Glass OS 0.1") for the same
# kernel later, and the old one stayed: the same kernel twice in the boot menu. On upgrade
# (apply): the doubled one goes where the other is, else takes its name; our kernels' entries are
# all "Stained Glass OS"; a new kernel's entry (kernel-install's plugin) is too.
echo stained-glass > "$T/token"; export SG_ENTRY_TOKEN_FILE="$T/token"
dup_setup() {
    rm -f "$E"/loader/entries/stained-glass-*
    for v in 6.12.50 6.12.40; do
        printf 'title Stained Glass OS
version %s
linux /stained-glass/%s/vmlinuz
options %s
' "$v" "$v" "$OLD" \
            > "$E/loader/entries/stained-glass-stained-glass-$v.conf"
    done
    printf 'title Stained Glass OS (recovery mode)
options x
' > "$E/loader/entries/stained-glass-stained-glass-6.12.50-recovery.conf"
    printf 'title      Stained Glass OS 0.1
version    6.12.50
linux      /stained-glass/6.12.50/linux
options    %s
' "$OLD" \
        > "$E/loader/entries/stained-glass-6.12.50.conf"
}
ours() { ls "$E/loader/entries" | grep '^stained-glass-' | LC_ALL=C sort | tr '\n' ' '; }
dup_setup; sh "$HERE/bin/sg-boot-splash" apply
[ "$(ours)" = "stained-glass-6.12.40-recovery.conf stained-glass-6.12.40.conf stained-glass-6.12.50-recovery.conf stained-glass-6.12.50.conf " ] \
    && pass "Setup's doubled entry: gone where kernel-install's is for the same kernel, renamed where not; twins follow" \
    || fail "entries after the upgrade: $(ours)"
grep -q '^linux /stained-glass/6.12.40/vmlinuz$' "$E/loader/entries/stained-glass-6.12.40.conf" 2>/dev/null \
    && pass "...the renamed one still starts its kernel" || fail "6.12.40: $(cat "$E/loader/entries/stained-glass-6.12.40.conf" 2>&1)"
t=$(for f in "$E"/loader/entries/stained-glass-*.conf; do sed -n 's/^title[[:space:]]*//p' "$f"; done | sort -u | tr '\n' ';')
[ "$t" = "Stained Glass OS;Stained Glass OS (recovery mode);" ] && pass "every entry of ours is \"Stained Glass OS\" (and its recovery twin)" \
    || fail "titles: $t"
grep -qx 'title      Stained Glass OS 0.1 (recovery mode)' "$E/loader/entries/debian-6.12.1-recovery.conf" \
    && pass "another token's entries keep their titles" || fail "debian-6.12.1: $(grep title "$E/loader/entries/debian-6.12.1-recovery.conf")"
printf 'title      Stained Glass OS 0.1
version    6.12.60
linux      /stained-glass/6.12.60/linux
options    %s
' "$c" \
    > "$E/loader/entries/stained-glass-6.12.60.conf"
KERNEL_INSTALL_LAYOUT=bls KERNEL_INSTALL_BOOT_ROOT="$E" KERNEL_INSTALL_ENTRY_TOKEN=stained-glass sh "$T/plugin" add 6.12.60 /x
grep -qx 'title      Stained Glass OS' "$E/loader/entries/stained-glass-6.12.60.conf" \
    && grep -qx 'title      Stained Glass OS (recovery mode)' "$E/loader/entries/stained-glass-6.12.60-recovery.conf" \
    && pass "kernel-install: a new kernel's entry is \"Stained Glass OS\" too" || fail "new kernel: $(grep -h title "$E"/loader/entries/stained-glass-6.12.60*.conf | tr '\n' ';')"
rm -f "$E"/loader/entries/stained-glass-6.12.60*
for m in ENTRY_DUPLICATES ENTRY_TITLES; do
    dup_setup; SG_MUTANT=$m sh "$HERE/bin/sg-boot-splash" apply
    t=$(for f in "$E"/loader/entries/stained-glass-*.conf; do sed -n 's/^title[[:space:]]*//p' "$f"; done | sort -u | tr '\n' ';')
    if [ "$(ours)" = "stained-glass-6.12.40-recovery.conf stained-glass-6.12.40.conf stained-glass-6.12.50-recovery.conf stained-glass-6.12.50.conf " ] \
        && [ "$t" = "Stained Glass OS;Stained Glass OS (recovery mode);" ]; then fail "MUTANT $m not caught"
    else pass "MUTANT $m caught"; fi
done
rm -f "$E"/loader/entries/stained-glass-*; unset SG_ENTRY_TOKEN_FILE

# The image's own theme initrd (/TOKEN/sg-theme.initrd, the kernel Setup installed): made again
# when the installed theme is another, else left alone; a failed write keeps the old one.
mkdir -p "$E/tok" "$T/image/usr/share/plymouth/themes/stained-glass"
echo old > "$T/image/usr/share/plymouth/themes/stained-glass/stained-glass.script"
printf 'title x\nversion 1\nlinux /tok/1/vmlinuz\ninitrd /tok/initrd\ninitrd /tok/sg-theme.initrd\noptions x\n' > "$E/loader/entries/tok-1.conf"
theme_old() { (cd "$T/image" && find . -mindepth 1 | cpio -o -H newc --quiet) > "$E/tok/sg-theme.initrd"; }
theme_in() { rm -rf "$T/x"; mkdir "$T/x"; (cd "$T/x" && cpio -idm --quiet) < "$E/tok/sg-theme.initrd"; cat "$T/x/usr/share/plymouth/themes/stained-glass/stained-glass.script"; }
echo mended > "$T/theme/stained-glass.script"
theme_old; sh "$HERE/bin/sg-boot-splash" apply
[ "$(theme_in)" = mended ] && [ "$(readlink "$T/x/usr/share/plymouth/themes/default.plymouth")" = stained-glass/stained-glass.plymouth ] \
    && cmp -s "$T/x/etc/plymouth/plymouthd.conf" "$T/plymouthd.conf" \
    && pass "a mended theme reaches the image's own theme initrd" || fail "sg-theme.initrd: $(theme_in)"
i=$(stat -c %i "$E/tok/sg-theme.initrd"); sh "$HERE/bin/sg-boot-splash" apply
[ "$(stat -c %i "$E/tok/sg-theme.initrd")" = "$i" ] && pass "...and is not written again when it is the same" || fail "sg-theme.initrd written again"
theme_old; PATH="$T/failbin:$PATH" sh "$HERE/bin/sg-boot-splash" apply 2>/dev/null
[ "$(theme_in)" = old ] && [ ! -e "$E/tok/sg-theme.initrd.tmp" ] && pass "...a write that fails keeps the old one" || fail "failed write: $(theme_in)"
theme_old; SG_MUTANT=THEME_INITRD_STALE sh "$HERE/bin/sg-boot-splash" apply
[ "$(theme_in)" = mended ] && fail "MUTANT THEME_INITRD_STALE not caught" || pass "MUTANT THEME_INITRD_STALE caught"
rm -f "$E/loader/entries/tok-1.conf" "$E/loader/entries/tok-1-recovery.conf"

# mutant: without the quiet arguments added, the gate must fail
sed 's/^        line="\$line \$a "$/        :/' "$HERE/bin/sg-boot-splash" > "$T/mut"
grep -q '^        :$' "$T/mut" || fail "the mutant did not apply"
echo "$OLD" > "$T/cmdline"; sh "$T/mut" apply
echo " $(cat "$T/cmdline") " | grep -q ' splash ' && fail "MUTANT NOQUIET not detected" || pass "MUTANT NOQUIET leaves the text boot (gate catches it)"
# MUTANT NO_DEVICE_SCALE: Plymouth's own scale left on
sed 's/ DeviceTimeout=8 DeviceScale=1; do$/ DeviceTimeout=8; do/' "$HERE/bin/sg-boot-splash" > "$T/mut2"
cmp -s "$T/mut2" "$HERE/bin/sg-boot-splash" && fail "the mutant NO_DEVICE_SCALE did not apply"
printf '[Daemon]\nTheme=spinner\n' > "$T/plymouthd.conf"; sh "$T/mut2" apply
grep -qx 'DeviceScale=1' "$T/plymouthd.conf" && fail "MUTANT NO_DEVICE_SCALE not detected" || pass "MUTANT NO_DEVICE_SCALE caught (no DeviceScale=1)"
# MUTANT THEME_NOT_FIRST: keys added before Theme= (qa3: DeviceScale=1 first,
# plymouth-set-default-theme read no theme, initrds got the text one)
sed '/^        sed -i .\/\^Theme=\/d. "\$CONF" && sed -i/d' "$HERE/bin/sg-boot-splash" > "$T/mut3"
cmp -s "$T/mut3" "$HERE/bin/sg-boot-splash" && fail "the mutant THEME_NOT_FIRST did not apply"
printf '[Daemon]\nTheme=spinner\n' > "$T/plymouthd.conf"; sh "$T/mut3" apply
[ "$(sed -n '2p' "$T/plymouthd.conf")" = Theme=stained-glass ] && fail "MUTANT THEME_NOT_FIRST not detected" \
    || pass "MUTANT THEME_NOT_FIRST caught (Theme= not first)"
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
