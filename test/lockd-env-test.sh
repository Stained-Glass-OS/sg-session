#!/bin/sh
# The lock screen runs as the machine account with that account's environment:
# sg-lockd starts as root and drops to SG_SYSTEM_USER (sgsystem), and only the
# ids changed -- USER, LOGNAME and HOME stayed root's, so the lock screen's
# Wine took C:\users\root for its profile, which does not exist, nor its Temp
# folder. drop_privileges sets them from the account's passwd entry, as a
# login does. The gate's hook (--account-env ACCOUNT) prints what the lock UI
# would be started with, without becoming the account.
# Mutant: SG_MUTANT_LOCKD_ROOT_ENV (greeter/sg-lockd.c): the root environment kept.
# No Wine, no X: cc only.
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
CC="${CC:-cc}"
RC=0
command -v "$CC" >/dev/null || { echo "SKIP: no C compiler"; exit 77; }
T=$(mktemp -d "${TMPDIR:-/tmp}/sg-lockd-env.XXXXXX")
trap 'rm -rf "$T"' EXIT INT TERM
"$CC" -O2 -o "$T/lockd" "$HERE/greeter/sg-lockd.c" 2>"$T/cc.log" || { echo "FAIL  sg-lockd did not build"; cat "$T/cc.log"; exit 1; }
"$CC" -O2 -DSG_MUTANT_LOCKD_ROOT_ENV -o "$T/lockd-mut" "$HERE/greeter/sg-lockd.c" 2>/dev/null || { echo "FAIL  the mutant did not build"; exit 1; }
# An account other than root, so the test means the same when run as root (CI).
ME=nobody
getent passwd "$ME" >/dev/null || ME=daemon
getent passwd "$ME" >/dev/null || { echo "SKIP: no nobody/daemon account"; exit 77; }
HOMEDIR=$(getent passwd "$ME" | cut -d: -f6)
want=$(printf 'USER=%s\nLOGNAME=%s\nHOME=%s' "$ME" "$ME" "$HOMEDIR")
env() { USER=root LOGNAME=root HOME=/root "$1" --account-env "$ME" 2>/dev/null; }
got=$(env "$T/lockd")
if [ "$got" = "$want" ]; then echo "PASS  the lock screen gets the account's own USER, LOGNAME and HOME, not root's"
else echo "FAIL  account env: '$got' (want '$want')"; RC=1; fi
got=$(env "$T/lockd-mut")
if [ "$got" != "$want" ]; then echo "PASS  MUTANT LOCKD_ROOT_ENV (root's environment kept) is caught"
else echo "FAIL  MUTANT LOCKD_ROOT_ENV not caught"; RC=1; fi
exit $RC
