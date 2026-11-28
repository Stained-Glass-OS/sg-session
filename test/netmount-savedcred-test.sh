#!/bin/sh
# shellcheck disable=SC2015,SC2317  # pass/fail one-liners; cleanup runs from the trap
# A program that opens \\server\share\file directly -- no drive mapped, not
# File Explorer -- is connected with the name and password Credential Manager
# keeps for the server, as Windows' redirector does (i0976). It was mounted as
# a guest only, and a share that refuses a guest could not be opened. Credential
# Manager hands sg-netmountd the server's credential (CRED); MOUNT, refused as a
# guest, then connects with it, for that user alone. The credential is kept in
# root's kernel keyring (no file, nothing the user can read back), and UNCRED
# and FORGET (sign-out) drop it. Needs root, a running smbd and cifs-utils: run
# it on a Stained Glass machine (or the QA VM); it makes a throwaway account
# and share and removes them.
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
[ "$(id -u)" = 0 ] || { echo "SKIP: needs root"; exit 77; }
command -v smbd >/dev/null && command -v smbpasswd >/dev/null && [ -x /usr/sbin/mount.cifs ] && systemctl -q is-active smbd \
    || { echo "SKIP: needs a running smbd, smbpasswd and cifs-utils"; exit 77; }
ND="${SG_NETMOUNTD:-$HERE/build/sg-netmountd}"; [ -x "$ND" ] || ND=/usr/libexec/stained-glass/sg-netmountd
[ -x "$ND" ] || { echo "SKIP: no sg-netmountd"; exit 77; }
[ -f /etc/stained-glass/role ] && grep -q '^realm=.' /etc/stained-glass/role && { echo "SKIP: domain-joined (Kerberos path)"; exit 77; }
ME=$(awk -F: '$3 >= 1000 && $3 < 60000 { print $3; exit }' /etc/passwd)
[ -n "$ME" ] || { echo "SKIP: no ordinary user to act for"; exit 77; }

S=sgcredtest$$; A=sgsmb$$; PW='Pw 1,2=3!x'
D=$(mktemp -d); echo secret > "$D/readme.txt"
useradd -M -s /usr/sbin/nologin "$A" || { echo "SKIP: cannot add an account"; exit 77; }
chown -R "$A" "$D"
printf '%s\n%s\n' "$PW" "$PW" | smbpasswd -a -s "$A" >/dev/null
C=/etc/samba/smb.conf; cp "$C" "$D.conf"
printf '\n[%s]\n   path = %s\n   guest ok = no\n   valid users = %s\n   read only = no\n' "$S" "$D" "$A" >> "$C"
smbcontrol smbd reload-config >/dev/null 2>&1; sleep 1
U=/run/stained-glass-net/users/$ME/unc/localhost/$S
cleanup() {
    umount "$U" "/run/stained-glass-net/unc/localhost/$S" 2>/dev/null
    "$ND" --uid "$ME" UNCRED localhost >/dev/null 2>&1
    cp "$D.conf" "$C"; smbcontrol smbd reload-config >/dev/null 2>&1
    smbpasswd -x "$A" >/dev/null 2>&1; userdel "$A" 2>/dev/null; rm -rf "$D" "$D.conf"
}
trap cleanup EXIT INT TERM
"$ND" --uid "$ME" UNCRED localhost >/dev/null 2>&1

out=$("$ND" --uid "$ME" MOUNT localhost "$S" 2>&1)
case "$out" in "ERR 13 "*) pass "with nothing saved the share refuses a guest ($out)" ;; *) fail "no credential: $out" ;; esac
out=$("$ND" --uid "$ME" CRED localhost "LOCALHOST\\$A" "wrong" 2>&1)
[ "$out" = OK ] && pass "a credential is handed over" || fail "CRED: $out"
out=$("$ND" --uid "$ME" MOUNT localhost "$S" 2>&1)
case "$out" in "ERR 13 "*) pass "a wrong saved password is refused: access denied" ;; *) fail "wrong saved password: $out" ;; esac
out=$("$ND" --uid "$ME" CRED localhost "LOCALHOST\\$A" "$PW" 2>&1)
[ "$out" = OK ] && pass "a credential saved again replaces the old one" || fail "CRED again: $out"
out=$("$ND" --uid "$ME" MOUNT localhost "$S" 2>&1)
[ "$out" = "OK $U" ] && pass "MOUNT, refused as a guest, connects with the saved name and password, for the user alone" || fail "MOUNT with a saved credential: $out"
[ "$(setpriv --reuid "$ME" --regid "$(id -g "$ME")" --clear-groups cat "$U/readme.txt" 2>/dev/null)" = secret ] \
    && pass "the user reads the files" || fail "the user cannot read the files"
setpriv --reuid 65534 --regid 65534 --clear-groups cat "$U/readme.txt" >/dev/null 2>&1 \
    && fail "another user read through someone else's connection" || pass "another user cannot read through it"
out=$("$ND" --uid 65534 MOUNT localhost "$S" 2>&1)
case "$out" in "ERR 13 "*) pass "another user's MOUNT does not get the credential" ;; *) fail "another user: $out" ;; esac
grep -rqF "$PW" /run /tmp /var/tmp /etc/samba 2>/dev/null && fail "the password was left in a file" || pass "the password is in no file"
# a fresh service context as the user (setpriv or runuser would keep this shell's keyring, root's)
systemd-run -q --wait --pipe --uid="$ME" cat /proc/keys 2>/dev/null | grep -q sg-netcred \
    && fail "the user can see the kept credential" || pass "the user cannot see the kept credential"
grep "sg-netcred:$ME:localhost" /proc/keys | awk '$2 !~ /[iDR]/' | grep -q . && pass "root's keyring keeps it" || fail "no key in root's keyring"
umount "$U"; rmdir "$U" 2>/dev/null
out=$("$ND" --uid "$ME" UNCRED localhost 2>&1)
out2=$("$ND" --uid "$ME" MOUNT localhost "$S" 2>&1)
[ "$out" = OK ] && case "$out2" in "ERR 13 "*) true ;; *) false ;; esac && pass "UNCRED forgets it (CredDelete)" || fail "UNCRED: $out / $out2"
"$ND" --uid "$ME" CRED localhost "LOCALHOST\\$A" "$PW" >/dev/null 2>&1
"$ND" --uid "$ME" CRED otherhost "x" "y" >/dev/null 2>&1
out=$("$ND" --uid "$ME" FORGET 2>&1)
# live keys only: an invalidated one (flag i) stays listed until the collector runs
live() { awk -v d="sg-netcred:$1" '$2 !~ /[iDR]/ && index($0, d)' /proc/keys; }
[ -n "$(live "$ME:")" ] && fail "FORGET left keys: $(live "$ME:")" || pass "FORGET (sign-out) forgets all of the user's"
# the same through the socket, as a program's request comes: the service (sg-netmountd@) must
# reach root's keyring (KeyringMode=shared)
if [ -S /run/stained-glass-net/netmount.sock ] && command -v python3 >/dev/null; then
    sock() { systemd-run -q --wait --pipe --uid="$ME" python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.connect("/run/stained-glass-net/netmount.sock"); s.sendall(sys.argv[1].encode()+b"\n"); print(s.recv(300).decode().strip())' "$1" 2>&1; }
    out=$(sock "CRED	localhost	LOCALHOST\\$A	$PW")
    out2=$(sock "MOUNT	localhost	$S")
    [ "$out" = OK ] && [ "$out2" = "OK $U" ] && pass "through the socket a credential handed over is used for the user's MOUNT" \
        || fail "socket: $out / $out2"
    grep "sg-netcred:$ME:localhost" /proc/keys | awk '$2 !~ /[iDR]/' | grep -q ' perm 3f3f0000 ' && pass "the key is root's alone (possessor and owner)" \
        || fail "key permissions: $(grep "sg-netcred:$ME:localhost" /proc/keys)"
    umount "$U" 2>/dev/null; sock "UNCRED	localhost" >/dev/null
fi
[ $RC = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit $RC
