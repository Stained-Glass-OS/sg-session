#!/bin/sh
# shellcheck disable=SC2015,SC2317  # pass/fail one-liners; cleanup runs from the trap
# A share the file server does not have (sg-netmountd): mount.cifs fails with
# "mount error(2): No such file or directory" (STATUS_BAD_NETWORK_NAME), and
# sg-netmountd answered "ERR 13" (access denied) for it as for a share that
# refuses a guest. File Explorer then asked for a name and password for a
# misspelt share, and NET USE said "Access is denied." Windows says "The
# network name cannot be found." (67). Now MOUNT and LOGON answer ERR 2
# (ENOENT; ntlanman: ERROR_BAD_NET_NAME, ntdll: STATUS_BAD_NETWORK_NAME) for a
# missing share and keep ERR 13 for a share that refuses the user.
# A Samba of its own on 127.0.0.1 (a temporary smb.conf, port 445): run it as
# root on the QA VM, where nothing else serves SMB.
#   test/netmount-noshare-test.sh [SG_NETMOUNTD]
#   (mutant: built with -DSG_MUTANT_NO_MOUNT_ERROR, it must fail)
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
RC=0; SP=
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
[ "$(id -u)" = 0 ] || { echo "SKIP: needs root"; exit 77; }
[ -x /usr/sbin/mount.cifs ] || [ -x /sbin/mount.cifs ] || { echo "SKIP: needs cifs-utils"; exit 77; }
command -v smbd >/dev/null || [ -x /usr/sbin/smbd ] || { echo "SKIP: needs samba (smbd)"; exit 77; }
ss -ltn 'sport = :445' | grep -q LISTEN && { echo "SKIP: something serves SMB here already"; exit 77; }
ND="${1:-${SG_NETMOUNTD:-$HERE/build/sg-netmountd}}"; [ -x "$ND" ] || ND=/usr/libexec/stained-glass/sg-netmountd
[ -x "$ND" ] || { echo "SKIP: no sg-netmountd"; exit 77; }
T=$(mktemp -d /var/tmp/sg-noshare.XXXXXX); chmod 755 "$T"
cleanup() {
    for m in /run/stained-glass-net/unc/127.0.0.1/*; do mountpoint -q "$m" 2>/dev/null && umount -l "$m"; done
    [ -n "$SP" ] && kill "$SP" 2>/dev/null
    rm -rf "$T"
}
trap cleanup EXIT INT TERM
mkdir -p "$T/open" "$T/locked" "$T/run" "$T/lock" "$T/state" "$T/cache" "$T/priv"
cat > "$T/smb.conf" <<EOC
[global]
   server role = standalone server
   map to guest = bad user
   interfaces = lo
   bind interfaces only = yes
   smb ports = 445
   disable netbios = yes
   pid directory = $T/run
   lock directory = $T/lock
   state directory = $T/state
   cache directory = $T/cache
   private dir = $T/priv
   log file = $T/log
[open]
   path = $T/open
   guest ok = yes
[locked]
   path = $T/locked
   valid users = nosuchuser
EOC
setsid /usr/sbin/smbd -F --no-process-group --configfile="$T/smb.conf" > "$T/smbd.out" 2>&1 & SP=$!
i=0; while ! ss -ltn 'sport = :445' | grep -q LISTEN && [ $i -lt 50 ]; do sleep 0.2; i=$((i + 1)); done
ss -ltn 'sport = :445' | grep -q LISTEN || { echo "FAIL  smbd did not start"; cat "$T/smbd.out"; exit 1; }

out=$("$ND" --uid 65534 MOUNT 127.0.0.1 open 2>&1)
case "$out" in "OK "*) pass "an open share mounts ($out)" ;; *) fail "MOUNT open: $out" ;; esac
out=$("$ND" --uid 65534 MOUNT 127.0.0.1 nosuchshare 2>&1)
case "$out" in "ERR 2 "*) pass "a share the server does not have: the network name cannot be found ($out)" ;; *) fail "MOUNT nosuchshare: $out (want ERR 2)" ;; esac
out=$("$ND" --uid 65534 MOUNT 127.0.0.1 locked 2>&1)
case "$out" in "ERR 13 "*) pass "a share that refuses a guest is still access denied ($out)" ;; *) fail "MOUNT locked: $out (want ERR 13)" ;; esac
out=$("$ND" --uid 65534 LOGON 127.0.0.1 nosuchshare someone secret 2>&1)
case "$out" in *"ERR 2 "*) pass "nor with a name and password ($out)" ;; *) fail "LOGON nosuchshare: $out (want ERR 2)" ;; esac
[ $RC = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit $RC
