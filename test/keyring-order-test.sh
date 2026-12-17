#!/bin/sh
. "$(dirname "$0")/scratch-home.sh"
# Gate: sg-keyring introduces itself to the keyring daemon before it reads a
# keyring's property (ledger i1646).
#
# gnome-keyring (48) learns of a client in a high-priority idle of its main
# loop that a message filter queues; the call itself goes to another idle,
# and GLib's main loop checks sources with its lock dropped, so the call can
# run first. A first message that reads a collection's property then meets a
# client the daemon does not know: the read fails without an error, GLib
# aborts the daemon (invoke_get_property_in_idle_cb: (error != NULL)) and
# systemd restarts it with the login keyring locked. sg-keyring's status
# check, run at every sign-in, sent exactly that first message (next83's
# installed-disk sign-in: the keyring locked after sign-in).
#
# A stand-in Secret Service on a bus of the gate's (python3-gi) keeps the
# daemon's rule strictly: a client is known once it has had an answer from
# the service object; a collection read from one it does not know is logged
# and refused. sg-keyring status must answer open / locked / none right and
# never read a collection first. --mutant FIRSTREAD builds sg-keyring with
# -DSG_MUTANT_KEYRING_FIRSTREAD (the old order); the gate must then fail.
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
MUTANT=
[ "${1:-}" = --mutant ] && MUTANT=${2:?mutant name}
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
skip() { echo "SKIP: $*"; exit 77; }

for t in dbus-run-session cc pkg-config python3; do
    command -v "$t" >/dev/null || skip "needs $t"
done
pkg-config --exists gio-2.0 || skip "needs libglib2.0-dev"
python3 -I -c 'import gi; gi.require_version("Gio", "2.0"); from gi.repository import Gio' 2>/dev/null \
    || skip "needs python3-gi"

T=$(mktemp -d /var/tmp/sg-keyring-order.XXXXXX) || exit 1
trap 'rm -rf "$T"' EXIT
trap 'exit 1' INT TERM HUP

DEF=
[ -n "$MUTANT" ] && DEF="-DSG_MUTANT_KEYRING_$MUTANT"
# shellcheck disable=SC2086
cc -O2 $DEF -o "$T/sg-keyring" "$HERE/greeter/sg-keyring.c" $(pkg-config --cflags --libs gio-2.0) -lpam \
    || skip "cannot build sg-keyring (libpam0g-dev)"

# the stand-in: LOGIN = locked | open | none; LOG gets one line per
# collection read by a client the service does not know yet
cat > "$T/fake.py" <<'EOF'
import sys
import gi
gi.require_version('Gio', '2.0')
from gi.repository import Gio, GLib
state, log, ready = sys.argv[1], sys.argv[2], sys.argv[3]
SVC = '/org/freedesktop/secrets'
LOGIN = SVC + '/collection/login'
xml = Gio.DBusNodeInfo.new_for_xml('''<node>
 <interface name="org.freedesktop.Secret.Service"><property name="Collections" type="ao" access="read"/></interface>
 <interface name="org.freedesktop.Secret.Collection"><property name="Locked" type="b" access="read"/>
  <property name="Label" type="s" access="read"/></interface></node>''')
known = set()
def note(line):
    with open(log, 'a') as f:
        f.write(line + '\n')
def svc_get(conn, sender, path, iface, prop):
    known.add(sender)   # the reply below is the client's introduction
    return GLib.Variant('ao', [LOGIN] if state != 'none' else [])
def coll_get(conn, sender, path, iface, prop):
    if sender not in known:
        note('UNKNOWN %s read %s %s' % (sender, path, prop))
        raise GLib.Error('a client the keyring daemon does not know yet')
    return GLib.Variant('b', state == 'locked') if prop == 'Locked' else GLib.Variant('s', 'Login')
def acquired(conn, name):
    open(ready, 'w').close()
def bus(conn, name):
    conn.register_object(SVC, xml.interfaces[0], None, svc_get, None)
    if state != 'none':
        conn.register_object(LOGIN, xml.interfaces[1], None, coll_get, None)
Gio.bus_own_name(Gio.BusType.SESSION, 'org.freedesktop.secrets', Gio.BusNameOwnerFlags.NONE, bus, acquired, None)
GLib.timeout_add_seconds(60, lambda: sys.exit(0))
GLib.MainLoop().run()
EOF

cat > "$T/run.sh" <<'EOF'
# on the gate's bus: the stand-in, then sg-keyring status
python3 -I "$1/fake.py" "$2" "$1/log-$2" "$1/ready-$2" 2>/dev/null &
f=$!
i=0; while [ ! -e "$1/ready-$2" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
timeout 30 "$1/sg-keyring" status
kill $f 2>/dev/null; wait $f 2>/dev/null
exit 0
EOF

for st in locked open none; do
    : > "$T/log-$st"
    r=$(env -i PATH=/usr/bin:/bin HOME="$HOME" XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" \
        dbus-run-session -- sh "$T/run.sh" "$T" "$st" 2>/dev/null)
    if [ -s "$T/log-$st" ]; then
        fail "status read the login keyring before the daemon knew it ($st): $(head -1 "$T/log-$st")"
    elif [ "$r" != "$st" ]; then
        fail "status with the login keyring $st said '$r'"
    else
        pass "status ($st): asks the service first, then the keyring -- '$r'"
    fi
done
exit $RC
