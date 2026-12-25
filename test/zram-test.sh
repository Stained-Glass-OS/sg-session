#!/bin/sh
# lib/sg-zram (compressed memory, ledger i1822) on made-up machines (SG_ZRAM_ROOT, a stand-in systemctl):
# an ordinary one gets the device at once; one with zram of its own, by the generator's configuration or by
# any other way, is left as it is. No zram device of this machine is touched.
#   sh test/zram-test.sh [mutants]
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
T=$(mktemp -d "${TMPDIR:-/tmp}/sg-zram.XXXXXX"); trap 'rm -rf "$T"' EXIT INT TERM
if [ "${1:-}" = mutants ]; then
    for e in 's/^    if own_zram; then/    if false; then/' 's/^    own_generator_conf .. exit 0/    :/' \
             's/^    systemctl start dev-zram0.swap .*/    :/' \
             's/!= 0 \] \&\& return 0/!= x ] \&\& return 0/' 's/^        active|activating) return 1/        active) return 1/'; do
        sed "$e" "$HERE/lib/sg-zram" > "$T/m"
        cmp -s "$T/m" "$HERE/lib/sg-zram" && { fail "the mutant changes nothing: $e"; continue; }
        SG_ZRAM="$T/m" sh "$0" >/dev/null 2>&1 && fail "not caught: $e" || pass "caught: $e"
    done
    for e in 's/^ln -sf .*/:/' 's/^\[ -e "$R.sys.class.*/:/'; do
        sed "$e" "$HERE/systemd/sg-zram-generator" > "$T/m"
        cmp -s "$T/m" "$HERE/systemd/sg-zram-generator" && { fail "the mutant changes nothing: $e"; continue; }
        SG_ZRAM_GEN="$T/m" sh "$0" >/dev/null 2>&1 && fail "not caught: $e" || pass "caught: $e"
    done
    exit $RC
fi
Z="${SG_ZRAM:-$HERE/lib/sg-zram}"
mkdir -p "$T/bin"
cat > "$T/bin/systemctl" <<'S'
#!/bin/sh
echo "$*" >> "$SG_ZRAM_ROOT/systemctl.log"
case "$*" in *ActiveState*) cat "$SG_ZRAM_ROOT/generated" 2>/dev/null || echo inactive ;; esac
S
chmod 755 "$T/bin/systemctl"
machine() { # NAME: an ordinary running machine with the generator installed and the module loaded
    M="$T/$1"; mkdir -p "$M/usr/lib/systemd/system-generators" "$M/run/systemd/system" "$M/proc" "$M/sys/block/zram0"
    : > "$M/usr/lib/systemd/system-generators/zram-generator"; chmod 755 "$M/usr/lib/systemd/system-generators/zram-generator"
    printf 'Filename Type Size Used Priority\n' > "$M/proc/swaps"; echo 0 > "$M/sys/block/zram0/disksize"
    : > "$M/systemctl.log"
}
run() { PATH="$T/bin:$PATH" SG_ZRAM_ROOT="$M" sh "$Z" "$1" 2>/dev/null; }
started() { grep -q '^start dev-zram0.swap' "$M/systemctl.log"; }

machine plain; printf '/dev/sda3 partition 1000 0 -2\n' >> "$M/proc/swaps"; run setup
started && [ ! -e "$M/etc/systemd/zram-generator.conf" ] && pass "an ordinary machine, a swap partition too: the device starts at once" || fail "plain: $(cat "$M/systemctl.log")"
machine again; echo active > "$M/generated"; echo 4096 > "$M/sys/block/zram0/disksize"; printf '/dev/zram0 partition 1000 0 100\n' >> "$M/proc/swaps"; run setup
[ ! -e "$M/etc/systemd/zram-generator.conf" ] && pass "an upgrade with our device up: not taken for theirs" || fail "our own device was taken for the administrator's"
machine making; echo activating > "$M/generated"; echo 4096 > "$M/sys/block/zram0/disksize"; run setup
[ ! -e "$M/etc/systemd/zram-generator.conf" ] && pass "our device just being made by another unit's start: not taken for theirs" || fail "our device in the making was taken for the administrator's"
machine busy; echo failed > "$M/generated"; printf '/dev/zram0 partition 1000 0 100\n' >> "$M/proc/swaps"; run setup
! started && [ -s "$M/etc/systemd/zram-generator.conf" ] && pass "the generator found their device in use: theirs is left alone" || fail "busy"
machine theirs; printf '/dev/zram0 partition 1000 0 100\n' >> "$M/proc/swaps"; run setup
! started && head -n 1 "$M/etc/systemd/zram-generator.conf" | grep -q 'zram of its own' && ! grep -q '^\[' "$M/etc/systemd/zram-generator.conf" \
    && pass "zram swap of their own: left alone, and the generator makes none at the next start" || fail "their zram swap: $(cat "$M/systemctl.log")"
machine theirfs; echo 1048576 > "$M/sys/block/zram0/disksize"; run setup
! started && [ -s "$M/etc/systemd/zram-generator.conf" ] && pass "a zram device used for something else: left alone" || fail "their zram device was taken"
machine conf; mkdir -p "$M/etc/systemd"; printf '[zram0]\nzram-size = ram / 4\n' > "$M/etc/systemd/zram-generator.conf"; run setup
! started && grep -q 'ram / 4' "$M/etc/systemd/zram-generator.conf" && pass "their configuration of the generator is kept" || fail "their configuration"
machine dropin; mkdir -p "$M/etc/systemd/zram-generator.conf.d"; printf '[zram0]\nhost-memory-limit = 2048\n' > "$M/etc/systemd/zram-generator.conf.d/mine.conf"; run setup
! started && pass "their drop-in for the generator: nothing is started over it" || fail "their drop-in"
machine off; mkdir -p "$M/etc/systemd"; : > "$M/etc/systemd/zram-generator.conf"; run setup
! started && [ ! -s "$M/etc/systemd/zram-generator.conf" ] && pass "switched off with an empty file: stays off" || fail "an empty configuration was overruled"
machine nogen; rm "$M/usr/lib/systemd/system-generators/zram-generator"; run setup
! started && [ ! -e "$M/etc/systemd/zram-generator.conf" ] && pass "without the generator (zram-tools instead): nothing" || fail "nogen"
machine build; rm -r "$M/run/systemd"; run setup; ! started && pass "in an image build: nothing is started" || fail "started in a build"
# the kernel without zram: systemd's generator argument 2 is the directory that wins
G="$HERE/systemd/sg-zram-generator"; [ -n "${SG_ZRAM_GEN:-}" ] && G=$SG_ZRAM_GEN
gen() { mkdir -p "$M/g1" "$M/g2" "$M/g3"; PATH="$T/bin:$PATH" SG_ZRAM_ROOT="$M" sh "$G" "$M/g1" "$M/g2" "$M/g3"; }
printf '#!/bin/sh\nexit 1\n' > "$T/bin/modprobe"; chmod 755 "$T/bin/modprobe"
machine without; rm -r "$M/sys/block/zram0"; gen
[ "$(readlink "$M/g2/dev-zram0.swap")" = /dev/null ] && pass "a kernel without zram: no wait for the device at each start" || fail "the swap unit is not masked"
machine with; gen; [ ! -e "$M/g2/dev-zram0.swap" ] && [ ! -L "$M/g2/dev-zram0.swap" ] && pass "a kernel with it: the unit is left" || fail "masked with zram there"
grep -q 'sg-zram setup' "$HERE/debian/sg-session.postinst" && grep -q 'systemd-zram-generator | zram-tools' "$HERE/debian/control" \
    && pass "the package brings it and sets it up" || fail "the package does not"
exit $RC
