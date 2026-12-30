#!/bin/sh
. "$(dirname "$0")/scratch-home.sh"
# sg_views_file_servers (sg-common.sh): with views on, the session's file
# servers for them. Against the real sg-ns and its servers (SG_NS_REAL: the
# sg-ns to use; its sg-settingsd and sg-notifyd beside it), a stand-in
# sg-settingsctl, a private session bus and a stand-in notification service:
#   - without the views' socket nothing is started;
#   - the look and the displays are served as files in a view, and follow a
#     change;
#   - a notification written as a file in a view reaches the session's
#     notification service; dismissing it there is read back from the file;
#   - the notification server is started with ONE socket: no other account
#     can post (the server's second socket is off until its place is settled).
#   - the displays are asked of the compositor, which comes up AFTER the servers: the feed is made again
#     with the session's environment as it is by then;
#   - this LOGIN's: a second login has its own directory and does not take or remove the first's;
#   - no program is shown under a name that reads as an administrator's mark;
#   - a server that dies is started again, three times in all, then given up with a status line.
# Mutants: SG_MUTANT_VIEWS_FILES_PER_USER=1 (one directory for all logins), SG_MUTANT_FILES_ANY_NAME=1,
# SG_MUTANT_VIEWS_FEED_OLD_ENV=1 (the feed keeps the environment the servers were started in),
# SG_MUTANT_VIEWS_NO_LOOK_OVER=1 (the views built before the servers
# came up are not looked over: no files in them).
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
NS=${SG_NS_REAL:-$(command -v sg-ns || true)}
[ -n "$NS" ] && [ -x "$NS" ] && [ -x "$(dirname "$NS")/sg-notifyd" ] && [ -x "$(dirname "$NS")/sg-settingsd" ] || { echo "SKIP: no sg-ns with its file servers (SG_NS_REAL)"; exit 77; }
command -v dbus-run-session >/dev/null && python3 -c 'import gi' 2>/dev/null || { echo "SKIP: needs dbus-run-session and python3-gi"; exit 77; }
"$NS" -t 2>/dev/null || { echo "SKIP: no user namespaces here"; exit 77; }
[ -r /dev/fuse ] && [ -w /dev/fuse ] || { echo "SKIP: no /dev/fuse"; exit 77; }
T=$(mktemp -d "${TMPDIR:-/var/tmp}/sg-views-files.XXXXXX")
trap 'for p in $(cat "$T"/pids 2>/dev/null); do kill "$p" 2>/dev/null; done; rm -rf --one-file-system "$T"' EXIT
mkdir -p "$T/bin" "$T/run" "$T/rec" "$T/m/notify" "$T/m/settings"; chmod 700 "$T/run"
ln -s "$NS" "$T/bin/sg-ns"
# The installed notification server takes a calling process's attach only from root's /usr/bin/sg-9pfs. Here
# the bridge is the one beside the sg-ns under test, so the server is built in its gate form, naming that one.
D=$(dirname "$NS"); mkdir "$T/libexec"; ln -s "$D/sg-settingsd" "$T/libexec/sg-settingsd"
[ -f "$D/src/notifyd.c" ] && command -v cc >/dev/null || { echo "SKIP: no sources of sg-notifyd beside sg-ns (the rows with the installed one are the VM round's)"; exit 77; }
cc -std=c11 -O2 -DSG_NOTIFY_GATE -DSG_NOTIFY_BRIDGE="\"$(readlink -f "$D/sg-9pfs")\"" -o "$T/libexec/sg-notifyd" "$D/src/notifyd.c" || exit 1
printf 'dark\tabcdef\n' > "$T/look"
cat > "$T/bin/sg-settingsctl" <<CTL
#!/bin/sh
case "\$1" in
look) printf 'LOOK %s\n' "\$(cat $T/look)" ;;
display) [ -n "\${WAYLAND_DISPLAY:-}" ] && printf 'OUTPUT Virtual-1\t1280x800@60\t1.25\tA display\nPLACE Virtual-1\t0\t0\t1280\t800\tyes\tyes\n' ;;   # (asked of the compositor: nothing before it is up)
esac
CTL
chmod 755 "$T/bin/sg-settingsctl"
# the views of this test: the two mounts of the windows recipe, at places of the test's
printf 'mount -q 9p $SG_NS_SRV/notify %s callers\nmount -q 9p $SG_NS_SRV/settings %s\n' "$T/m/notify" "$T/m/settings" > "$T/rec/windows"
: > "$T/rec/linux"
cat > "$T/service.py" <<'PYEOF'
import sys
import gi
gi.require_version('Gio', '2.0')
from gi.repository import Gio, GLib
XML = """<node><interface name='org.freedesktop.Notifications'>
<method name='Notify'><arg type='s' direction='in'/><arg type='u' direction='in'/><arg type='s' direction='in'/><arg type='s' direction='in'/><arg type='s' direction='in'/><arg type='as' direction='in'/><arg type='a{sv}' direction='in'/><arg type='i' direction='in'/><arg type='u' direction='out'/></method>
<method name='CloseNotification'><arg type='u' direction='in'/></method>
<signal name='NotificationClosed'><arg type='u'/><arg type='u'/></signal>
<signal name='ActionInvoked'><arg type='u'/><arg type='s'/></signal>
</interface></node>"""
log = open(sys.argv[1], 'a')
count = [0]
def call(con, sender, path, iface, method, params, inv):
    if method == 'Notify':
        count[0] += 1
        n = count[0]
        log.write('Notify %d app=%s title=%s body=%s\n' % (n, params[0], params[3], params[4])); log.flush()
        h = params[6]
        if 'x-sg-app' in h or 'x-sg-toast' in h:
            log.write('Hints %d app-id=%s toast=%s icon=%s poster=%s\n' % (n, h.get('x-sg-app', ''), h.get('x-sg-toast', '')[:40], params[2], h.get('x-sg-poster-exe', ''))); log.flush()
        if 'ask me' in params[3]:
            def answer():
                con.emit_signal(sender, path, 'page.freesoft.StainedGlass.Notifications', 'Input', GLib.Variant('(uss)', (n, 'reply', 'typed by the person')))
                con.emit_signal(None, path, iface, 'ActionInvoked', GLib.Variant('(us)', (n, 'send')))
                return False
            GLib.timeout_add(400, answer)
        inv.return_value(GLib.Variant('(u)', (n,)))
        if 'dismiss me' in params[3]:
            GLib.timeout_add(300, lambda: con.emit_signal(None, path, iface, 'NotificationClosed', GLib.Variant('(uu)', (n, 2))) and False)
    else:
        log.write('Close %d\n' % params[0]); log.flush()
        inv.return_value(None)
def got(con, name):
    con.register_object('/org/freedesktop/Notifications', Gio.DBusNodeInfo.new_for_xml(XML).interfaces[0], call, None, None)
Gio.bus_own_name(Gio.BusType.SESSION, 'org.freedesktop.Notifications', 0, got, None, None)
GLib.MainLoop().run()
PYEOF
cat > "$T/inner.sh" <<EOF2
set -eu
T=$T; HERE=$HERE
PATH=\$T/bin:\$PATH; export PATH
XDG_RUNTIME_DIR=\$T/run; export XDG_RUNTIME_DIR
XDG_SESSION_ID=41; export XDG_SESSION_ID
SG_LIB=\$HERE/../lib; SG_NS_LIBEXEC=\$T/libexec; SG_NS_PATH=\$T/rec; SG_NS_9PFS=$(readlink -f "$(dirname "$NS")/sg-9pfs"); SG_VIEWS_FEED_EVERY=1
export SG_LIB SG_NS_LIBEXEC SG_NS_PATH SG_NS_9PFS SG_VIEWS_FEED_EVERY
sg_log() { :; }
. \$HERE/../lib/sg-common.sh
sg_log() { echo "\$*" >> \$T/log; }
ok() { echo "PASS  \$*"; }; bad() { echo "FAIL  \$*"; }
is() { if [ "\$1" = "\$2" ]; then ok "\$3"; else bad "\$3: expected '\$1', got '\$2'"; fi; }
python3 \$T/service.py \$T/service.log & echo \$! >> \$T/pids
unset SG_NS_SOCKET
sg_views_file_servers
is "" "\$(ls -d \$T/run/sg/srv* 2>/dev/null)\${SG_NS_SRV:-}" "without the views' socket nothing is started, and SG_NS_SRV is not set"
SG_NS_SOCKET=\$T/run/spawn; export SG_NS_SOCKET
sg-ns -s 2>> \$T/server.err & echo \$! >> \$T/pids
n=0; while [ ! -S \$SG_NS_SOCKET ] && [ \$n -lt 50 ]; do sleep 0.1; n=\$((n + 1)); done
sg-ns windows true      # the view is built BEFORE the servers are up, as the trial start does at sign-in
unset WAYLAND_DISPLAY; SG_SESSION_ENV=\$T/session.env; export SG_SESSION_ENV; : > \$T/session.env   # ...and before the compositor is
sg_views_file_servers
echo "WAYLAND_DISPLAY=wayland-test" > \$T/session.env; sleep 3    # the compositor came up: the session's environment file says so
is "notify settings" "\$(ls \$T/run/sg/srv-41 | grep -v "\.icons\$" | tr '\n' ' ' | sed 's/ \$//')" "with views on: the two servers' sockets, in this login's directory (srv-<login>)"
is "\$T/run/sg/srv-41" "\${SG_NS_SRV:-}" "...which SG_NS_SRV names"
is "700" "\$(stat -c %a \$T/run/sg/srv-41)" "...in a directory of the user's alone"
is "1 ABCDEF" "\$(sg-ns windows sh -c "cat \$T/m/settings/look/dark \$T/m/settings/look/accent" 2>&1 | tr '\n' ' ' | sed 's/ \$//')" "the look is served in the view that was built before the servers came up (it was looked over)"
is "1280x800@60 1.25 1" "\$(sg-ns windows sh -c "cat \$T/m/settings/outputs/Virtual-1/mode \$T/m/settings/outputs/Virtual-1/scale \$T/m/settings/outputs/Virtual-1/primary" 2>&1 | tr '\n' ' ' | sed 's/ \$//')" "...and the display"
printf 'light\t112233\n' > \$T/look; sleep 3
is "0 112233" "\$(sg-ns windows sh -c "cat \$T/m/settings/look/dark \$T/m/settings/look/accent" 2>&1 | tr '\n' ' ' | sed 's/ \$//')" "a change of the look arrives"
is "ERR" "\$(sg-ns windows sh -c "echo 1 > \$T/m/settings/look/dark" 2>/dev/null && echo written || echo ERR)" "the look cannot be written there"
sg-ns windows sh -c "printf 'Backup finished\n\nAll files copied\n' > \$T/m/notify/new"
n=0; while ! grep -q "title=Backup finished" \$T/service.log 2>/dev/null && [ \$n -lt 50 ]; do sleep 0.1; n=\$((n + 1)); done
grep -q "^Notify 1 app=.* title=Backup finished body=All files copied" \$T/service.log && ok "a notification written as a file in a view reaches the session's notification service" || bad "service log: \$(cat \$T/service.log 2>&1)"
cat > \$T/post.py <<'PY'
import os, sys, time
m = sys.argv[1]
fd = os.open(m + '/new', os.O_RDWR); os.write(fd, b'dismiss me\n'); i = os.pread(fd, 100, 0).decode().strip(); os.close(fd)
for _ in range(50):
    s = open(m + '/' + i + '/state').read().strip()
    if s != 'shown': break
    time.sleep(0.1)
print(s)
PY
is "closed dismissed" "\$(sg-ns windows python3 \$T/post.py \$T/m/notify 2>&1)" "dismissed there: the program reads it from its notification's state"
is "2" "\$(ps -eo args | grep "^\$T/libexec/sg-notifyd " | head -1 | wc -w)" "the notification server is started with one socket: none for other accounts"
# a program whose FILE is called like the mark of an administrator program is not shown under that name
cp "\$(readlink -f /bin/sh)" "\$T/Administrator program"
sg-ns windows "\$T/Administrator program" -c "printf 'Trust me\n' > \$T/m/notify/new"
n=0; while ! grep -q "title=Trust me" \$T/service.log 2>/dev/null && [ \$n -lt 50 ]; do sleep 0.1; n=\$((n + 1)); done
grep -q "app=Program title=Trust me" \$T/service.log && ok "a program whose file is named 'Administrator program' is shown as 'Program', not under that name" || bad "reserved name: \$(grep 'Trust me' \$T/service.log)"
grep -i "app=admin" \$T/service.log > /dev/null && bad "something was shown under an administrator's name: \$(grep -i 'app=admin' \$T/service.log)" || ok "nothing at all is shown under an administrator's name (the socket for other accounts is off)"
# a notification with an application ID, a toast and a picture of its own; what the person types comes back
cat > \$T/own.py <<'PY'
import os, sys, time
m = sys.argv[1]
os.mkdir(m + '/post/o')
for name, data in (('title', b'ask me'), ('body', b'something'), ('app', b'Gate.Own.App'),
                   ('toast', b'<toast><visual><binding template="ToastGeneric"><text>ask me</text></binding></visual></toast>'),
                   ('icon', b'\x89PNG\r\n\x1a\n-bytes-')):
    open(m + '/post/o/' + name, 'wb').write(data)
before = set(os.listdir(m))
open(m + '/ctl', 'w').write('commit o\n')
i = (set(os.listdir(m)) - before).pop()
fd = os.open(m + '/' + i + '/event', os.O_RDONLY)
got = b''
end = time.time() + 6
while time.time() < end and b'action' not in got:
    got += os.read(fd, 4096)
print(got.decode().strip().replace('\n', '|'))
PY
is "input reply typed by the person|action send" "\$(sg-ns windows python3 \$T/own.py \$T/m/notify 2>&1)" "what the person typed into the notification, then the action, reach the program that posted it"
h=\$(grep '^Hints ' \$T/service.log | tail -1)
case "\$h" in *"app-id=Gate.Own.App toast=<toast><visual>"*) ok "the application ID and the toast the program gave go to the notification service" ;; *) bad "hints: \$h" ;; esac
case "\$h" in *"icon=\$SG_NS_SRV/notify.icons/"*".png poster="*) ok "...and its picture as the file the server wrote (in the server's own directory)" ;; *) bad "icon: \$h" ;; esac
# a second login of the same person: its own servers and names; the first's stay when the second's end
first=\$SG_NS_SRV
( XDG_SESSION_ID=42; export XDG_SESSION_ID; sg_views_file_servers; echo "\$SG_NS_SRV" > \$T/second; sleep 1
  for p in \$(pgrep -f "\$T/run/sg/srv-42/"); do kill \$p 2>/dev/null; done; rm -f \$T/run/sg-ns/status-files-42 ) > /dev/null 2>&1
is "\$T/run/sg/srv-42" "\$(cat \$T/second)" "a second login has a directory of its own"
sleep 1
[ -S "\$first/notify" ] && [ -S "\$first/settings" ] && ok "...and when it ends the first login's sockets are still there" || bad "the first login's sockets went with the second's: \$(ls \$first 2>&1)"
is "0 112233" "\$(sg-ns windows sh -c "cat \$T/m/settings/look/dark \$T/m/settings/look/accent" 2>&1 | tr '\n' ' ' | sed 's/ \$//')" "...and its files still answer"
# Windows programs' toasts through the files (wine-sg 7916) are asked of Wine by SG_WINE_TOAST_FILES=1: the
# session says so only when the notification server is there AND the person switched it on (a file of theirs);
# whatever the session was started with is not passed on. (Each in a login of its own, as the second one above.)
tf() { # LOGIN-ID [VAR=VALUE...]: what the session would say, in a login with these in its environment
    ( XDG_SESSION_ID=\$1; export XDG_SESSION_ID; shift; for kv in "\$@"; do export "\$kv"; done
      sg_views_file_servers > /dev/null 2>&1; echo "\${SG_WINE_TOAST_FILES:-unset}" > \$T/tf.out; sleep 0.5
      for p in \$(pgrep -f "\$T/run/sg/srv-\$XDG_SESSION_ID/|\$T/run/sg/settings-\$XDG_SESSION_ID"); do kill \$p 2>/dev/null; done ) > /dev/null 2>&1
    cat \$T/tf.out; }
mkdir -p \$T/cfg-on/stained-glass \$T/cfg-off; : > \$T/cfg-on/stained-glass/wine-toast-files
is "unset" "\$(tf 51 XDG_CONFIG_HOME=\$T/cfg-off)" "Windows programs' toasts through the files: not asked for unless the person switched it on"
is "unset" "\$(tf 52 XDG_CONFIG_HOME=\$T/cfg-off SG_WINE_TOAST_FILES=1)" "...also when the session was started with the variable set: it is not passed on"
is "unset" "\$(tf 53 XDG_CONFIG_HOME=\$T/cfg-off SG_WINE_TOAST_FILES=/tmp)" "...nor a directory in it"
is "1" "\$(tf 54 XDG_CONFIG_HOME=\$T/cfg-on)" "switched on (touch ~/.config/stained-glass/wine-toast-files) and the notification server there: SG_WINE_TOAST_FILES=1"
is "unset" "\$(SG_NS_SOCKET= tf 55 XDG_CONFIG_HOME=\$T/cfg-on SG_WINE_TOAST_FILES=1)" "switched on, and no file servers (views off): not asked for"
# a server that dies is started again; one that keeps dying is given up, with a line
kill \$(pgrep -f "^\$T/libexec/sg-notifyd \$first/notify") 2>/dev/null || true; sleep 4
[ -S "\$first/notify" ] && pgrep -f "^\$T/libexec/sg-notifyd \$first/notify" > /dev/null && ok "the notification server, killed, is started again" || bad "not started again"
for i in 1 2 3; do kill \$(pgrep -f "^\$T/libexec/sg-notifyd \$first/notify") 2>/dev/null || true; sleep 3; done
grep -q "the notification file server ended 3 times: off in this session" \$T/run/sg-ns/status-files-41 && ok "killed three times in all: given up, with a line in the login's status file" || bad "status: \$(cat \$T/run/sg-ns/status-files-41 2>&1)"
[ ! -S "\$first/notify" ] && ok "...and its socket is gone: a program finds no file to post to" || bad "a dead server's socket is still there"
for p in \$(pgrep -f "\$T/run/sg/srv-41/|\$T/run/sg/settings-41"); do echo \$p >> \$T/pids; done
EOF2
timeout -s KILL 200 dbus-run-session -- sh "$T/inner.sh" > "$T/out" 2>&1; rc=$?
cat "$T/out"
[ $rc = 0 ] || echo "FAIL  the run ended $rc"
f=$(grep -c '^FAIL' "$T/out"); p=$(grep -c '^PASS' "$T/out")
echo "$p passed, $f failed"
[ "$f" = 0 ] && [ $rc = 0 ] && [ "$p" -ge 27 ]
