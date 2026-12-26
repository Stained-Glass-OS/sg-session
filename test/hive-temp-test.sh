#!/bin/sh
# sg_hive_temp_repair (lib/sg-common.sh, sg-prefix-init at boot): a user's TEMP and TMP name the
# user's own profile (multi-user debt D15, security). Images from 2026-11-16 seeded userdef.reg
# with the SYSTEM account's literal C:\users\sgsystem\AppData\Local\Temp, so every account and
# every elevated program shared one group-writable temporary folder (qa4, 2026-11-22).
# Checks: the Default User template's and a user's TEMP/TMP that name another account become
# %USERPROFILE%\AppData\Local\Temp; the user's own literal path stays; values outside
# [Environment] stay; a hive with nothing to repair is not rewritten (same bytes, same mtime);
# the file keeps its mode. And sg-prefix-init's seed replaces paths under USER as well as id -un.
#   sh test/hive-temp-test.sh            SG_MUTANT_TEMP_REPAIR_OFF=1, SG_MUTANT_SEED_NO_SYSTEMPROFILE=1: the mutants (must FAIL)
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
T=$(mktemp -d "${TMPDIR:-/tmp}/sg-hivetemp.XXXXXX")
trap 'rm -rf "$T"' EXIT INT TERM
ME=$(id -un); UID_=$(id -u)
# user-0.reg below is the hive with nothing to repair. Run as root (the package build in CI), the
# user's own hive would be user-0.reg too and one overwrote the other: the user's hive is then
# another account's that exists (any non-root one: the function looks the owner up by uid).
if [ "$UID_" = 0 ]; then
    UID_=$(getent passwd | awk -F: '$3 > 0 { print $3; exit }')
    ME=$(getent passwd "$UID_" | cut -d: -f1)
fi
cat > "$T/userdef.reg" <<'R'
WINE REGISTRY Version 2

[Environment] 1794899258
#time=1dd7662547f0a9c
"TEMP"="C:\\users\\sgsystem\\AppData\\Local\\Temp"
"TMP"="C:\\users\\sgsystem\\AppData\\Local\\Temp"

[Software\\Some App] 1794899258
"TEMP"="C:\\users\\sgsystem\\cache"
R
printf 'WINE REGISTRY Version 2\n\n[Environment] 1\n"OneDrive"=str(2):"C:\\\\users\\\\%s\\\\OneDrive"\n"TEMP"="C:\\\\users\\\\%s\\\\AppData\\\\Local\\\\Temp"\n"TMP"=str(2):"C:\\\\users\\\\sgsystem\\\\AppData\\\\Local\\\\Temp"\n' "$ME" "$ME" > "$T/user-$UID_.reg"
# a hive that is already right: untouched
printf 'WINE REGISTRY Version 2\n\n[Environment] 1\n"TEMP"=str(2):"%%USERPROFILE%%\\\\AppData\\\\Local\\\\Temp"\n' > "$T/user-0.reg"
chmod 0644 "$T"/*.reg
touch -d '2020-01-01' "$T/user-0.reg"
before0=$(cksum < "$T/user-0.reg"); m0=$(stat -c %Y "$T/user-0.reg")
# set -e, as sg-prefix-init runs it: a hive with nothing to repair (user-0, first in the list)
# must not end the loop before the others
out=$(sh -ec '. "$1/lib/sg-common.sh"; sg_hive_temp_repair "$2"' x "$HERE" "$T" 2>&1)
want='"TEMP"=str(2):"%USERPROFILE%\\AppData\\Local\\Temp"'
wtmp='"TMP"=str(2):"%USERPROFILE%\\AppData\\Local\\Temp"'
grep -qxF "$want" "$T/userdef.reg" && grep -qxF "$wtmp" "$T/userdef.reg" \
    && pass "the Default User template's TEMP and TMP name %USERPROFILE%" || fail "userdef.reg: $(grep -E '^"(TEMP|TMP)"' "$T/userdef.reg" | tr '\n' ' ')"
grep -qF '"TEMP"="C:\\users\\sgsystem\\cache"' "$T/userdef.reg" && pass "a TEMP outside [Environment] is left alone" \
    || fail "a value outside [Environment] changed"
grep -qF "\"TEMP\"=\"C:\\\\users\\\\$ME\\\\AppData\\\\Local\\\\Temp\"" "$T/user-$UID_.reg" && pass "a user's own literal TEMP is kept" \
    || fail "the user's own TEMP changed: $(grep '^"TEMP"' "$T/user-$UID_.reg")"
grep -qxF "$wtmp" "$T/user-$UID_.reg" && pass "a user's TMP that named sgsystem's profile is the user's own" \
    || fail "user TMP: $(grep '^"TMP"' "$T/user-$UID_.reg")"
grep -qF 'OneDrive' "$T/user-$UID_.reg" && pass "the rest of the user's Environment is kept" || fail "OneDrive value lost"
[ "$(cksum < "$T/user-0.reg")" = "$before0" ] && [ "$(stat -c %Y "$T/user-0.reg")" = "$m0" ] \
    && pass "a hive with nothing to repair is not rewritten" || fail "user-0.reg was rewritten"
[ "$(stat -c %a "$T/userdef.reg")" = 644 ] && pass "the repaired file keeps its mode" || fail "mode now $(stat -c %a "$T/userdef.reg")"
case "$out" in *userdef.reg*) pass "it names the files it changed" ;; *) fail "output: '$out'" ;; esac
# idempotent
out2=$(sh -c '. "$1/lib/sg-common.sh"; sg_hive_temp_repair "$2"' x "$HERE" "$T" 2>&1)
[ -z "$out2" ] && pass "a second run changes nothing" || fail "second run: '$out2'"
# Wine 12: SYSTEM's profile is C:\windows\system32\config\systemprofile (i1852)
mkdir "$T/w12"
printf 'WINE REGISTRY Version 2\n\n[Environment] 1\n"TEMP"="C:\\\\windows\\\\system32\\\\config\\\\systemprofile\\\\AppData\\\\Local\\\\Temp"\n"TMP"="C:\\\\Windows\\\\SysWOW64\\\\config\\\\systemprofile\\\\AppData\\\\Local\\\\Temp"\n' > "$T/w12/userdef.reg"
cp "$T/w12/userdef.reg" "$T/w12/user-$UID_.reg"
sh -c '. "$1/lib/sg-common.sh"; SG_SYSTEM_USER=nobody-here; sg_hive_temp_repair "$2"' x "$HERE" "$T/w12" >/dev/null 2>&1
if grep -qxF "$want" "$T/w12/userdef.reg" && grep -qxF "$wtmp" "$T/w12/userdef.reg" && grep -qxF "$want" "$T/w12/user-$UID_.reg"; then
    pass "a TEMP in Wine 12's system profile is the user's own again, in the template and a person's hive"
else fail "Wine 12's system profile: $(grep -hE '^"(TEMP|TMP)"' "$T/w12/"*.reg | tr '\n' ' ')"; fi
printf 'WINE REGISTRY Version 2\n\n[Environment] 1\n"TEMP"="C:\\\\windows\\\\system32\\\\config\\\\systemprofile\\\\AppData\\\\Local\\\\Temp"\n' > "$T/w12/user-$UID_.reg"
b=$(cksum < "$T/w12/user-$UID_.reg")
sh -c '. "$1/lib/sg-common.sh"; SG_SYSTEM_USER=$3; sg_hive_temp_repair "$2"' x "$HERE" "$T/w12" "$ME" >/dev/null 2>&1
[ "$(cksum < "$T/w12/user-$UID_.reg")" = "$b" ] && pass "SYSTEM's own hive keeps it" || fail "SYSTEM's own TEMP changed: $(grep TEMP "$T/w12/user-$UID_.reg")"
# the seed itself, taken from sg-prefix-init, over a hive as Wine 12 writes SYSTEM's
sed -n '/^        _me=\${USER:-/,/userdef\.reg\.new"$/p' "$HERE/bin/sg-prefix-init" > "$T/seed.sh"
[ "${SG_MUTANT_SEED_NO_SYSTEMPROFILE:-}" = 1 ] && sed -i '/systemprofile/d' "$T/seed.sh"
printf 'WINE REGISTRY Version 2\n\n[Environment] 1\n"PATH"=str(2):"C:\\\\windows\\\\system32\\\\config\\\\systemprofile\\\\bin"\n"TEMP"="C:\\\\windows\\\\system32\\\\config\\\\systemprofile\\\\AppData\\\\Local\\\\Temp"\n"TMP"="C:\\\\users\\\\sgsystem\\\\AppData\\\\Local\\\\Temp"\n"X"="C:\\\\windows\\\\system32\\\\config\\\\other"\n' > "$T/w12/sys.reg"
USER=sgsystem SG_PREFIX="$T/w12" _hive="$T/w12/sys.reg" sh -c '. "$1"' x "$T/seed.sh"
if grep -qxF "$want" "$T/w12/userdef.reg.new" && grep -qxF "$wtmp" "$T/w12/userdef.reg.new" \
    && grep -qxF '"PATH"=str(2):"%USERPROFILE%\\bin"' "$T/w12/userdef.reg.new" && grep -qF '"X"="C:\\windows\\system32\\config\\other"' "$T/w12/userdef.reg.new"; then
    pass "a new prefix's Default User template names no path in SYSTEM's profile, old place or Wine 12's"
else fail "the seeded template: $(grep '^"' "$T/w12/userdef.reg.new" | tr '\n' ' ')"; fi
# the seed step replaces USER's profile too (the image build: root with USER=sgsystem)
grep -q '_me=${USER:-$(id -un)}' "$HERE/bin/sg-prefix-init" && pass "sg-prefix-init's seed names the profile after USER" \
    || fail "sg-prefix-init's seed still replaces only id -un"
grep -q 'sg_hive_temp_repair "$SG_PREFIX"' "$HERE/bin/sg-prefix-init" && pass "sg-prefix-init repairs the hives at boot" \
    || fail "sg-prefix-init does not call sg_hive_temp_repair"
exit $RC
