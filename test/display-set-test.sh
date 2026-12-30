#!/bin/sh
. "$(dirname "$0")/scratch-home.sh"
# A separate Remote Desktop session has a record of the displays of its own in Wine (ledger i1883; win32u 8920): the
# programs of the person at the computer were told the size of the other's session.
#   - its name is made from the uid number, at most eight letters and digits, no two alike, the same in the session's
#     scripts and in the broker's programs (broker/sg-display-set.h)
#   - sg-session-start gives it to a session in its remote mode, and to no other: the console's session, and one taken
#     over by Remote Desktop, have the machine's record as ever
#   - a program started by the broker in somebody's own session has it when that session's file says exactly that name;
#     anything else in the file, which is the person's to write, is not used, and nothing is taken from the environment
#   - an administrator's program (sg-elevated-run, run whole, with stand-ins for the compositor and its X server) has it
#     when the compositor is that person's Remote Desktop seat, whatever its environment says, and else none
#   - the record is deleted at the session's start and end, by a program that has the same set
# The displays themselves are checked in the QA VM (two people, one by Remote Desktop).
# Mutants: SG_MUTANT_DISPLAY_SET_SHARED (environment), SG_MUTANT_DISPLAY_SET_FROM_FILE (sg-brokerd.c),
# SG_MUTANT_ELEVATED_NO_DISPLAY_SET (sg-elevated-run.c), run here too.
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
command -v python3 >/dev/null || { echo "SKIP: no python3"; exit 77; }
T=$(mktemp -d /var/tmp/sg-dispset.XXXXXX); RC=0
trap 'rm -rf "$T"' EXIT INT TERM
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
U=$(id -u); mkdir -p "$T/bin" "$T/prefix" "$T/state"; mkdir -m 700 "$T/run"; touch "$T/prefix/.sg-initialized"
# shellcheck disable=SC2016
name() { sh -c '. "$1" >/dev/null 2>&1; shift; for u in "$@"; do sg_display_set_name "$u"; done' sh "$HERE/lib/sg-common.sh" "$@"; }
SET=$(name "$U")

# --- the name
cat > "$T/name.c" <<EOC
#include "$HERE/broker/sg-display-set.h"
int main(int c, char **v) { char n[SG_DISPLAY_SET_LEN]; for (int i = 1; i < c; i++) { sg_display_set_name(strtoul(v[i], 0, 10), n); puts(n); } return 0; }
EOC
cc -Wall -o "$T/name" "$T/name.c" 2>"$T/cc.log" || { echo "SKIP: no compiler"; cat "$T/cc.log"; exit 77; }
L="0 9 10 35 36 999 1000 1001 1295 1296 59999 60000 1000000500 2147483648 4294967294 4294967295"
# shellcheck disable=SC2086,SC2086
{ name $L > "$T/n1"; "$T/name" $L > "$T/n2"; }
if cmp -s "$T/n1" "$T/n2" && ! grep -qvE '^r[0-9a-z]{1,7}$' "$T/n1" && [ "$(sort -u "$T/n1" | wc -l)" = 16 ]; then pass "the same names in both, eight letters and digits at most, none twice ($(tr '\n' ' ' < "$T/n1"))"
else fail "names: $(paste "$T/n1" "$T/n2" | tr '\n' ' ')"; fi
# back to the number: two uids can have no name in common
# shellcheck disable=SC2086
if python3 - "$T/n1" $L <<'EOS'
import sys
sys.exit([int(l[1:], 36) for l in open(sys.argv[1])] != [int(x) for x in sys.argv[2:]])
EOS
then pass "each name says its uid, so no two uids share one"; else fail "a name does not give its uid back"; fi

# --- the session
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "${SG_DISPLAY_SET:-none} ${SG_DISPLAY_SERVER:-none}" > %s\n' "$T/session" > "$T/bin/comp"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/systemctl"; cp "$T/bin/systemctl" "$T/bin/logger"; cp "$T/bin/systemctl" "$T/bin/dbus-update-activation-environment"
chmod +x "$T"/bin/*
start() {
    rm -f "$T/session"
    env -u SG_DISPLAY_SET -u SG_DISPLAY_SERVER PATH="$T/bin:$PATH" XDG_RUNTIME_DIR="$T/run" SG_LIB="$HERE/lib" SG_PREFIX="$T/prefix" SG_STATE="$T/state" \
        SG_LOG_DIR="$T/state" SG_COMPOSITOR="$T/bin/comp" SG_LIBEXEC="$T/none" SG_LOG_TO_JOURNAL=0 "$@" sh "$HERE/bin/sg-session-start" >/dev/null 2>&1
    cat "$T/session" 2>/dev/null
}
remote() { start SG_REMOTE=1 SG_OUTPUT_SIZE=800x600 SG_SEAT_DIR="$T/seat" "$@"; }
o=$(remote A=1); if [ "$o" = "$SET $SET" ]; then pass "a separate Remote Desktop session has the set of its person ($SET)"; else fail "remote session: $o, want $SET $SET"; fi
o=$(start A=1); if [ "$o" = "none none" ]; then pass "the console's session has none: the machine's record, as ever"; else fail "console session: $o"; fi
o=$(remote SG_MUTANT_DISPLAY_SET_SHARED=1); if [ "$o" = "none none" ]; then pass "MUTANT DISPLAY_SET_SHARED: no set (caught)"; else fail "mutant SHARED: $o"; fi

# --- its record is deleted, by a program with the same set
cat > "$T/bin/wine" <<EOS
#!/bin/sh
printf '%s\n' "\${SG_DISPLAY_SET:-none} \$*" >> "$T/wine.log"
EOS
chmod +x "$T/bin/wine"
# shellcheck disable=SC2016
forget() { : > "$T/wine.log"; env -u SG_DISPLAY_SET PATH="$T/bin:$PATH" ${1:+SG_DISPLAY_SET="$1"} sh -c '. "$1" >/dev/null 2>&1; sg_display_set_forget' sh "$HERE/lib/sg-common.sh"; cat "$T/wine.log"; }
o=$(forget "$SET"); w="$SET reg delete HKCU\\Software\\Wine\\WorkArea\\$SET /f
$SET reg delete HKLM\\System\\CurrentControlSet\\Control\\GraphicsDrivers\\SgSets\\$SET\\Map /f"
if [ "$o" = "$w" ]; then pass "the session's record is deleted, and nothing else, its mark last"; else fail "deleted: $o"; fi
if [ -z "$(forget '')" ]; then pass "a session without a set deletes nothing"; else fail "without a set: $(forget '')"; fi
n=$(grep -o '^sg_display_set_forget\|^sg_supervise_shell\|^sg_end_session_processes' "$HERE/lib/sg-run-explorer" | tr '\n' ' ')
if [ "$n" = "sg_display_set_forget sg_supervise_shell sg_end_session_processes sg_display_set_forget " ]; then pass "before the shell starts, and when the session's last program has ended: one that runs writes it again"; else fail "sg-run-explorer: $n"; fi

# --- the broker, in somebody's own session
cat > "$T/brk.c" <<EOC
#define main brokerd_main
#include "$HERE/broker/sg-brokerd.c"
#undef main
#undef snprintf
int main(void)
{
    session_display_env(getuid());
    printf("%s %s %s\n", getenv("SG_DISPLAY_SET") ? getenv("SG_DISPLAY_SET") : "none", getenv("SG_DISPLAY_SERVER") ? getenv("SG_DISPLAY_SERVER") : "none",
           getenv("DISPLAY") ? getenv("DISPLAY") : "-");
    return 0;
}
EOC
# the session's file is /run/user/UID's: another place for the test
sed "s,\"/run/user/%u,\"$T/user/%u,g" "$HERE/broker/sg-brokerd.c" > "$T/sg-brokerd.c"; cp "$HERE/broker/sg-display-set.h" "$T/"
sed -i "s,$HERE/broker/sg-brokerd.c,$T/sg-brokerd.c," "$T/brk.c"
mkdir -p "$T/user/$U"
for m in "" SG_MUTANT_DISPLAY_SET_FROM_FILE; do cc -O1 -I"$HERE/broker" ${m:+-D$m} -o "$T/brk$m" "$T/brk.c" -lpam 2>"$T/cc.log" || { echo "SKIP: cannot build the broker's driver"; tail -3 "$T/cc.log"; exit 77; }; done
broker() { # DRIVER LINE...: the file has these
    d=$1; shift; printf 'DISPLAY=:7\n' > "$T/user/$U/sg-session.env"; for l in "$@"; do echo "$l" >> "$T/user/$U/sg-session.env"; done
    env SG_DISPLAY_SET=evil SG_DISPLAY_SERVER=evil "$T/$d"
}
o=$(broker brk "SG_DISPLAY_SET=$SET"); if [ "$o" = "$SET $SET :7" ]; then pass "the broker gives a program in such a session its set"; else fail "broker: $o"; fi
bad=; for l in A=1 "SG_DISPLAY_SET=" SG_DISPLAY_SET=lock "SG_DISPLAY_SET=${SET}x" "SG_DISPLAY_SET=$(name $((U + 1)))" "SG_DISPLAY_SET=../../x" "SG_DISPLAY_SERVER=$SET"; do
    o=$(broker brk "$l"); [ "$o" = "none none :7" ] || bad="$bad [$l: $o]"; done
if [ -z "$bad" ]; then pass "any other name in that file, the lock screen's or another person's, is not used; nor the caller's environment"; else fail "broker:$bad"; fi
o=$(broker brkSG_MUTANT_DISPLAY_SET_FROM_FILE SG_DISPLAY_SET=lock); case "$o" in "none none"*) fail "mutant FROM_FILE: $o" ;; *) pass "MUTANT DISPLAY_SET_FROM_FILE: takes what the file says (caught)" ;; esac

# --- an administrator's program, sg-elevated-run whole
cat > "$T/comp.py" <<'EOS'
# the compositor's control socket: takes ELEVATED's three descriptors, and lets go of the last (it manages the display)
import os, socket, sys
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(5); held = []
while True:
    c, _ = s.accept(); b, f, _, _ = socket.recv_fds(c, 256, 3)
    if f: os.close(f[-1]); held += f[:-1]
    c.sendall(b"OK elevated\n"); c.close()
EOS
cat > "$T/bin/Xwayland" <<'EOS'
#!/usr/bin/python3
# says its display number and stays
import os, sys, time
a = sys.argv; fd = int(a[a.index("-displayfd") + 1]); os.write(fd, b"77\n"); os.close(fd); time.sleep(20)
EOS
chmod +x "$T/bin/Xwayland"
for m in "" SG_MUTANT_ELEVATED_NO_DISPLAY_SET; do cc -O1 ${m:+-D$m} -o "$T/erun$m" "$HERE/broker/sg-elevated-run.c" 2>"$T/cc.log" || { fail "sg-elevated-run does not build"; exit 1; }; done
elev() { # BINARY SEAT-FOLDER: the set its program has
    d="$T/s/$2/$U"; rm -rf "$T/s"; mkdir -p "$d"; python3 "$T/comp.py" "$d/control.sock" & cp=$!
    i=0; while [ ! -S "$d/control.sock" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
# shellcheck disable=SC2016
    env PATH="$T/bin:$PATH" SG_XWAYLAND="$T/bin/Xwayland" SG_DISPLAY_SET=evil SG_DISPLAY_SERVER=evil timeout 20 "$T/$1" --control "$d/control.sock" --uid "$U" -- \
        /bin/sh -c 'echo "${SG_DISPLAY_SET:-none} ${SG_DISPLAY_SERVER:-none} $DISPLAY"' 2>"$T/elev.log" | tail -1
    kill "$cp" 2>/dev/null; wait "$cp" 2>/dev/null
}
o=$(elev erun "rdp-$U"); if [ "$o" = "$SET $SET :77" ]; then pass "an administrator's program in such a session has its set"; else fail "elevated, remote seat: [$o] $(tail -2 "$T/elev.log")"; fi
bad=; for s in seat0 "rdp-$((U + 1))" "rdp-${U}0"; do o=$(elev erun "$s"); [ "$o" = "none none :77" ] || bad="$bad [$s: $o]"; done
if [ -z "$bad" ]; then pass "at the console, or a seat that is not that person's own, none -- whatever its environment said"; else fail "elevated:$bad"; fi
o=$(elev erunSG_MUTANT_ELEVATED_NO_DISPLAY_SET "rdp-$U"); if [ "$o" != "$SET $SET :77" ]; then pass "MUTANT ELEVATED_NO_DISPLAY_SET (caught)"; else fail "mutant ELEVATED: $o"; fi
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
