#!/bin/sh
# shellcheck disable=SC2015,SC2016
# sg-netbrowse's share lists (File Explorer's Network folder, wine-sg 0469 and
# 1471), with a stand-in smbclient: "shares" names a computer's shared
# folders, hidden ones ($) left out; "shares2" adds each one's comment after
# a tab -- a comment holding a | or a tab kept whole on its line.
# A computer that lists its shares to no guest (a Windows 10/11 PC) exits 5,
# and an AUTHFILE (smbclient credentials file) lists them as that user
# (wine-sg 8332 asks for a name and password on 5).
#   sh test/netbrowse-test.sh [--mutant|--mutant-refused]
# --mutant runs a copy whose shares2 drops the comment, --mutant-refused one
# that never says a list was refused (each must fail).
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
T=$(mktemp -d /var/tmp/sg-netbrowse.XXXXXX)
trap 'rm -rf "$T"' EXIT INT TERM
RC=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; RC=1; }
HELPER=$HERE/../bin/sg-netbrowse
if [ "${1:-}" = --mutant ]; then
    sed 's/print \$2 "\\t" c/print $2 "\\t"/' "$HELPER" > "$T/sg-netbrowse"
    cmp -s "$HELPER" "$T/sg-netbrowse" && { echo "mutant: no change made"; exit 0; }
    HELPER=$T/sg-netbrowse
elif [ "${1:-}" = --mutant-refused ]; then
    sed 's/mv "\$tmp" "\$out"; exit 5$/mv "$tmp" "$out"; exit 0/' "$HELPER" > "$T/sg-netbrowse"
    cmp -s "$HELPER" "$T/sg-netbrowse" && { echo "mutant: no change made"; exit 0; }
    HELPER=$T/sg-netbrowse
fi
mkdir "$T/bin"
cat > "$T/bin/smbclient" <<'EOS'
#!/bin/sh
printf 'Disk|Public|Shared files for everyone\n'
printf 'Disk|Music|\n'
printf 'Disk|ADMIN$|Remote Admin\n'
printf 'IPC|IPC$|IPC Service\n'
printf 'Disk|Odd|a | in it\tand a tab\n'
printf 'Printer|Laser|Office printer\n'
EOS
chmod 755 "$T/bin/smbclient"
PATH="$T/bin:$PATH" sh "$HELPER" shares "$T/plain" SERVER1
printf 'Public\nMusic\nOdd\n' | cmp -s - "$T/plain" && pass "shares: the disk shares' names, hidden ones left out" \
    || fail "shares: $(tr '\n' '/' < "$T/plain")"
PATH="$T/bin:$PATH" sh "$HELPER" shares2 "$T/full" SERVER1
printf 'Public\tShared files for everyone\nMusic\t\nOdd\ta | in it and a tab\n' | cmp -s - "$T/full" \
    && pass "shares2: each name, a tab, its comment" || fail "shares2: $(od -c "$T/full" | head -5 | tr -s ' ')"
PATH="$T/bin:$PATH" sh "$HELPER" shares2 "$T/bad" 'bad name'
[ -f "$T/bad" ] && [ ! -s "$T/bad" ] && pass "shares2: a server name not a name gives an empty list" || fail "shares2 with a bad name"
# a Windows PC: no list for a guest; as winuser with the right password, its shares
mkdir "$T/win"
cat > "$T/win/smbclient" <<'EOS'
#!/bin/sh
af=""
for a in "$@"; do case "$a" in --authentication-file=*) af=${a#--authentication-file=} ;; esac; done
if [ -n "$af" ] && grep -qx 'username=winuser' "$af" && grep -qx 'password=Win pass|1!' "$af"; then
    printf 'Disk|Shared|Shared folder\nDisk|Users$|\nIPC|IPC$|IPC Service (WINPC)\n'; exit 0
fi
if [ -n "$af" ]; then echo "session setup failed: NT_STATUS_LOGON_FAILURE"; exit 1; fi
echo "Anonymous login successful"; echo "tree connect failed: NT_STATUS_ACCESS_DENIED"; exit 1
EOS
chmod 755 "$T/win/smbclient"
PATH="$T/win:$PATH" sh "$HELPER" shares2 "$T/anon" WINPC; rc=$?
[ $rc = 5 ] && [ ! -s "$T/anon" ] && pass "shares2: a list refused to a guest exits 5, empty" || fail "a refused list: exit $rc"
printf 'username=winuser\npassword=Win pass|1!\ndomain=WINPC\n' > "$T/good"
printf 'username=winuser\npassword=nope\ndomain=WINPC\n' > "$T/badpw"
PATH="$T/win:$PATH" sh "$HELPER" shares2 "$T/as" WINPC "$T/good"; rc=$?
[ $rc = 0 ] && printf 'Shared\tShared folder\n' | cmp -s - "$T/as" && pass "shares2 with an AUTHFILE: the list as that user" \
    || fail "with an AUTHFILE: exit $rc $(tr '\n\t' '/ ' < "$T/as")"
PATH="$T/win:$PATH" sh "$HELPER" shares2 "$T/asbad" WINPC "$T/badpw"; rc=$?
[ $rc = 5 ] && [ ! -s "$T/asbad" ] && pass "shares2: a wrong password exits 5" || fail "a wrong password: exit $rc"
PATH="$T/win:$PATH" sh "$HELPER" shares2 "$T/asnone" WINPC "$T/no-such-file"; rc=$?
[ $rc = 5 ] && pass "shares2: an AUTHFILE that is not there exits 5" || fail "a missing AUTHFILE: exit $rc"
PATH="$T/bin:$PATH" sh "$HELPER" shares2 "$T/open" SERVER1; rc=$?
[ $rc = 0 ] && pass "shares2: a list given to a guest still exits 0" || fail "an open server: exit $rc"
[ $RC = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit $RC
