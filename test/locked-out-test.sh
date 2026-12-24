#!/bin/sh
# sg_locked_out_repair (lib/sg-common.sh, at sign-in): a person's own files that a failed save had
# closed to them (mode 000 under the ACL their folder gave them) are theirs to open again (GitHub
# #38: ShareX's *.json.temp). Files as that save leaves them are made with setfacl and chmod.
# Checks: such a file opens again, SYSTEM's entry works again, the group and others get nothing;
# a chmod 000 file without the folder's ACL, one whose ACL does not name the person, an empty one, a
# read-only one and one behind a symbolic link are left as they are; once per version of Wine; in a
# profile that is a home only the folders Windows programs work in; the session runs it.
#   sh test/locked-out-test.sh [mutants]     (mutants: each change to the function must be caught)
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
for t in setfacl getfacl; do command -v $t >/dev/null || { echo "SKIP: no $t"; exit 0; }; done
if [ "${1:-}" = mutants ]; then
    M=$(mktemp "${TMPDIR:-/tmp}/sg-lockout-mutant.XXXXXX"); trap 'rm -f "$M"' EXIT INT TERM
    # NOTHING, CHMOD, NOSYSTEM, NOPERSON, EVERYTIME, WHOLEHOME, EMPTY
    for e in 's/setfacl -m u::rw-,g::---,o::---,m::rw- -- "$f" 2>.dev.null .. echo x/:/' \
             's/setfacl -m u::rw-,g::---,o::---,m::rw- -- "$f"/chmod 660 "$f"/' \
             '/grep -qxF "user:$sys:rwx"/d' '/grep -qxF "user:$me:rwx"/d' \
             's/!= "$_ver" \] || return 0/= x ] || :/' 's#set -- "$1/AppData".*#:#' 's/ -size +0c / /'; do
        sed "$e" "$HERE/lib/sg-common.sh" > "$M"
        cmp -s "$HERE/lib/sg-common.sh" "$M" && { fail "the mutant changes nothing: $e"; continue; }
        SG_LOCKOUT_LIB="$M" sh "$0" >/dev/null 2>&1 && fail "not caught: $e" || pass "caught: $e"
    done
    exit $RC
fi
T=$(mktemp -d "${SG_LOCKOUT_TMP:-/var/tmp}/sg-lockout.XXXXXX")
trap 'rm -rf "$T"' EXIT INT TERM
ME=$(id -un); SYS=nobody
setfacl -m "u:$SYS:rwx" "$T" 2>/dev/null || { echo "SKIP: no POSIX ACLs in $T"; exit 0; }
mkdir -p "$T/bin" "$T/out"
printf '#!/bin/sh\ncat "%s/version"\n' "$T" > "$T/bin/dpkg-query"; chmod 755 "$T/bin/dpkg-query"; echo 1 > "$T/version"
LIB="${SG_LOCKOUT_LIB:-$HERE/lib/sg-common.sh}"
run() { PATH="$T/bin:$PATH" SG_SYSTEM_USER=$SYS SG_LOCKED_OUT_ANY_UID=1 SG_PROFILE_IN_HOME="$T/inhome" \
        sh -ec '. "$1"; sg_locked_out_repair "$2"' x "$LIB" "$1" 2>&1; }
# stuck FILE [ACL]: a file as the failed save leaves it
stuck() { mkdir -p "$(dirname "$1")"; echo '{"kept":1}' > "$1"
          setfacl -m "${2:-u:$SYS:rwx,u:$ME:rwx,g::---}" "$1"; chmod 000 "$1"; }
mode() { stat -c %a "$1"; }
P="$T/profile"; D="$P/Documents/ShareX"
stuck "$D/A pp.json.temp"; stuck "$D/group.temp" "u:$SYS:rwx,u:$ME:rwx,g::rwx"
stuck "$D/others.temp" "u:$SYS:rwx,g::---"; stuck "$D/nosystem.temp" "u:$ME:rwx,g::---"
echo x > "$D/plain000"; chmod 000 "$D/plain000"
stuck "$D/empty"; chmod 600 "$D/empty"; : > "$D/empty"; chmod 000 "$D/empty"
stuck "$D/readonly"; chmod 400 "$D/readonly"
stuck "$T/out/linked"; ln -s "$T/out/linked" "$D/link"; ln -s "$T/out" "$D/linkdir"
out=$(run "$P")
f="$D/A pp.json.temp"
acl=$(getfacl -cpE -- "$f")
[ "$(mode "$f")" = 660 ] && [ "$(dd if="$f" bs=1 count=9 2>/dev/null)" = '{"kept":1' ] \
    && pass "the person's file opens again, its content kept" || fail "still closed: mode $(mode "$f")"
echo "$acl" | grep -qx "user:$SYS:rwx" && echo "$acl" | grep -qx 'mask::rw-' && pass "SYSTEM reads and writes it again" || fail "ACL: $acl"
getfacl -cpE -- "$D/group.temp" | grep -qx 'group::---' && [ "$(mode "$D/group.temp")" = 660 ] \
    && pass "a group entry the mask had hidden does not come to life" || fail "group: $(getfacl -cpE -- "$D/group.temp" | tr '\n' ' ')"
[ "$(mode "$D/others.temp")$(mode "$D/nosystem.temp")" = 00 ] && pass "a file whose ACL does not name both the person and SYSTEM is left alone" \
    || fail "others.temp: $(mode "$D/others.temp"), nosystem.temp: $(mode "$D/nosystem.temp")"
[ "$(mode "$D/plain000")" = 0 ] && pass "a chmod 000 file without the folder's ACL is left alone" || fail "plain000: $(mode "$D/plain000")"
[ "$(mode "$D/empty")" = 0 ] && pass "an empty file is left alone" || fail "empty: $(mode "$D/empty")"
[ "$(mode "$D/readonly")" = 400 ] && pass "a read-only file stays read-only" || fail "readonly: $(mode "$D/readonly")"
[ "$(mode "$T/out/linked")" = 0 ] && pass "nothing behind a symbolic link is touched" || fail "linked: $(mode "$T/out/linked")"
case "$out" in *"2 file(s)"*) pass "it says how many" ;; *) fail "output: '$out'" ;; esac
stuck "$D/later.temp"; run "$P" >/dev/null
[ "$(mode "$D/later.temp")" = 0 ] && pass "not again at the next sign-in" || fail "a second run looked again"
echo 2 > "$T/version"; run "$P" >/dev/null
[ "$(mode "$D/later.temp")" = 660 ] && pass "again after an update of Wine" || fail "later.temp after an update: $(mode "$D/later.temp")"
# a profile that is a home
: > "$T/inhome"; H="$T/home"; stuck "$H/Documents/a.temp"; stuck "$H/src/a.temp"; run "$H" >/dev/null
[ "$(mode "$H/Documents/a.temp")" = 660 ] && [ "$(mode "$H/src/a.temp")" = 0 ] \
    && pass "in a home only the folders Windows programs work in" || fail "home: $(mode "$H/Documents/a.temp") $(mode "$H/src/a.temp")"
grep -q 'sg_locked_out_repair "\$2"' "$HERE/bin/sg-session-start" && pass "the session runs it" || fail "sg-session-start does not call it"
exit $RC
