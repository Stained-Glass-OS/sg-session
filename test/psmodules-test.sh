#!/bin/sh
# sg_powershell_modules (lib/sg-common.sh): our PowerShell modules (Storage's
# Get-Disk and the rest, for wine-sg's storage classes) are linked into the
# prefix's C:\Program Files\PowerShell\Modules; an update's copy is what the
# link names; a module of the same name someone installed there is left alone.
#   sh test/psmodules-test.sh [--mutant]   (--mutant: SG_MUTANT_NO_PSMODULES; must fail)
set -u
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d /var/tmp/sg-psmodules-test.XXXXXX)
trap 'rm -rf "$T"' EXIT INT TERM
[ "${1:-}" = --mutant ] && export SG_MUTANT_NO_PSMODULES=1
SG_LOG_DIR="$T/log"; export SG_LOG_DIR
# shellcheck source=lib/sg-common.sh
. lib/sg-common.sh
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
SRC="$T/share"; C="$T/drive_c"
mkdir -p "$SRC" "$C/Program Files"
cp -r powershell/Modules/Storage "$SRC/Storage"
mkdir -p "$SRC/Other"
sg_powershell_modules "$C" "$SRC"
D="$C/Program Files/PowerShell/Modules"
[ "$(readlink "$D/Storage")" = "$SRC/Storage" ] && pass "Storage is linked into Program Files\\PowerShell\\Modules" || fail "Storage link: '$(readlink "$D/Storage")'"
[ -f "$D/Storage/Storage.psd1" ] && pass "... the manifest is there through it" || fail "no Storage.psd1"
grep -q "'Get-Disk', 'Get-Partition', 'Get-Volume', 'Get-PhysicalDisk', 'Get-StorageReliabilityCounter'" "$D/Storage/Storage.psd1" &&
    pass "... it exports the five cmdlets" || fail "exports"
rm "$D/Other"; ln -s "$T/old/Other" "$D/Other"
sg_powershell_modules "$C" "$SRC"
[ "$(readlink "$D/Other")" = "$SRC/Other" ] && pass "a stale link is pointed at the current copy" || fail "stale link: '$(readlink "$D/Other")'"
rm "$D/Other"; mkdir "$D/Other"; echo mine > "$D/Other/x"
sg_powershell_modules "$C" "$SRC"
[ -d "$D/Other" ] && [ ! -L "$D/Other" ] && [ -f "$D/Other/x" ] && pass "a module someone installed is left alone" || fail "installed module replaced"
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
