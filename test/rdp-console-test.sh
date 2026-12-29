#!/bin/sh
# Remote Desktop to a computer nobody is signed in to: one person has one session (ledger i1881), as on Windows. The
# login starts the ordinary console session, through greetd with the password PAM just accepted, and takes it over at
# the client's size. A headless session of its own beside a later one at the console shared the one Windows desktop:
# the console came up without a taskbar. sg-rdp-authd for real, a FreeRDP client, PAM under pam_wrapper, and
# test/rdp-console-standin.py for greetd, the sign-in screen and the console's compositor.
#   - greetd is asked for that person, given that password (quotes and all) once, and told to start sg-session-start,
#     locked (nobody at the computer has signed in); the session is taken over at the client's size, and no other session is started; a compositor from before the
#     size gets REMOTE alone
#   - greetd refuses, does not answer, or asks for something else: the login is refused, nothing is started
#   - somebody else has an account here, the computer is in a domain, or no sign-in screen is up (somebody is signed
#     in at the console): a session of its own, as before, and greetd is not asked
#   - the two processes a password passes through are closed to the account's other programs (PR_SET_DUMPABLE)
#   - a wrong password never reaches greetd; no password is in the log
# Mutants (build defines, sg-rdp-authd.c): SG_MUTANT_GREETD_OTHER_NAME, SG_MUTANT_GREETD_FALLBACK.
# shellcheck disable=SC2015,SC2016,SC2317,SC2162,SC2086,SC2329
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
AUTHD="${SG_RDP_AUTHD:-$HERE/build/sg-rdp-authd}"
PAMCHECK="$HERE/build/sg-rdp-pamcheck"
PW=/usr/lib/x86_64-linux-gnu/libpam_wrapper.so
PMDIR=/usr/lib/x86_64-linux-gnu/pam_wrapper
PORT="${SG_RDP_TEST_PORT:-33898}"
RC=0; DPID=; XPID=; PIDS=
[ "$(id -u)" != 0 ] || { echo "SKIP: run as an ordinary user"; exit 77; }
for t in xfreerdp3 Xvfb openssl python3; do command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not installed"; exit 77; }; done
[ -x "$AUTHD" ] && [ -x "$PAMCHECK" ] || { echo "SKIP: sg-rdp-authd not built"; exit 77; }
[ -f "$PW" ] && [ -f "$PMDIR/pam_matrix.so" ] || { echo "SKIP: libpam-wrapper not installed"; exit 77; }
T=$(mktemp -d /var/tmp/sg-rdpcon.XXXXXX)
stop() { for p in $DPID $PIDS; do kill "$p" 2>/dev/null; done; for p in $DPID $PIDS; do wait "$p" 2>/dev/null; done; DPID=; PIDS=; }
# shellcheck disable=SC2317  # invoked via trap
cleanup() { stop; [ -n "$XPID" ] && kill "$XPID" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT INT TERM
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
ME=$(id -un); U=$(id -u); PASS='corr"ect\horse'
mkdir -p "$T/pam.d"
for svc in stained-glass-remote other; do
    printf 'auth required %s passdb=%s\naccount required %s passdb=%s\n' \
        "$PMDIR/pam_matrix.so" "$T/passdb" "$PMDIR/pam_matrix.so" "$T/passdb" > "$T/pam.d/$svc"
done
printf 'alice:%s:stained-glass-remote\n' "$PASS" > "$T/passdb"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$T/key.pem" -out "$T/cert.pem" -days 1 -subj /CN=sg-rdp-console >/dev/null 2>&1
printf '#!/bin/sh\necho "headless $SG_OUTPUT_SIZE" >> %s\nexit 1\n' "$T/headless" > "$T/session.sh"; chmod +x "$T/session.sh"
Xvfb -displayfd 3 -screen 0 1100x800x24 -nolisten tcp 3>"$T/dpy" >/dev/null 2>&1 & XPID=$!
i=0; while [ ! -s "$T/dpy" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
S="python3 $HERE/test/rdp-console-standin.py"
people() { # the accounts of this computer: mine, a service's, and those named
    printf '%s:x:%s:%s::/home/x:/bin/bash\nsgsystem:x:107:107::/:/usr/sbin/nologin\n' "$ME" "$U" "$U" > "$T/passwd"
    n=20001; for p in "$@"; do printf '%s:x:%s:%s::/home/x:/bin/bash\n' "$p" $n $n >> "$T/passwd"; n=$((n + 1)); done
}
# attempt GREETD-ANSWER [noscreen] [old] [domain] [wrong]: one login; what came of it is in $T/greetd, console, headless, log
attempt() {
    how=$1; shift; PORT=$((PORT + 1))
    rm -rf "$T/run" "$T/seat"; rm -f "$T/greetd" "$T/console" "$T/headless" "$T/log" "$T/screen" "$T/keytab"
    mkdir -p "$T/run" "$T/seat/greeter/$U" "$T/seat/seat0/$U"; : > "$T/greetd"; : > "$T/console"; : > "$T/headless"
    old=""; p=$PASS; case " $* " in *" old "*) old=old ;; esac
    case " $* " in *" wrong "*) p=nonsense ;; esac
    case " $* " in *" domain "*) : > "$T/keytab" ;; esac
    $S greetd "$T/run" "$T/greetd" "$how" 2>/dev/null & PIDS="$PIDS $!"
    case " $* " in *" noscreen "*) ;; *) $S compositor "$T/seat/greeter/$U/control.sock" "$T/screen" 2>/dev/null & PIDS="$PIDS $!" ;; esac
    $S compositor "$T/seat/seat0/$U/control.sock" "$T/console" "$T/run/started" $old 2>/dev/null & PIDS="$PIDS $!"
    PAM_WRAPPER=1 PAM_WRAPPER_SERVICE_DIR="$T/pam.d" LD_PRELOAD="$PW" SG_RDP_PAMCHECK="$PAMCHECK" \
    SG_RDP_CERT="$T/cert.pem" SG_RDP_KEY="$T/key.pem" SG_RDP_BIND=127.0.0.1 SG_RDP_LOG="$T/log" SG_RDP_SEAT_ROOT="$T/seat" \
    SG_RDP_SESSION_CMD="$T/session.sh" SG_RDP_CONSOLE_TEST=1 SG_RDP_GREETD_DIR="$T/run" SG_RDP_GREETER_USER="$ME" \
    SG_RDP_PASSWD_FILE="$T/passwd" SG_RDP_DOMAIN_FILE="$T/keytab" SG_RDP_GREETD_SECONDS=3 \
        "$AUTHD" "$PORT" >/dev/null 2>&1 & DPID=$!
    i=0; while ! grep -q LISTENING "$T/log" 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
    sleep 0.5
    READ=; for q in $DPID $(pgrep -P "$DPID"); do head -c 1 "/proc/$q/environ" >/dev/null 2>&1 && READ="$READ $q"; done; N=$(pgrep -P "$DPID" | wc -l)
    DISPLAY=":$(cat "$T/dpy")" timeout 12 xfreerdp3 "/v:127.0.0.1:$PORT" /u:alice "/p:$p" /size:1024x700 /sec:tls /cert:ignore \
        /log-level:OFF </dev/null >/dev/null 2>&1
    stop
    G=$(tr '\n' ',' < "$T/greetd"); C=$(tr '\n' ',' < "$T/console"); H=$(tr '\n' ',' < "$T/headless")
}
people
attempt accept
[ "$G" = "cancel,create $ME,PASSWORD-OK,start /usr/bin/sg-session-start env ['SG_START_LOCKED=1']," ] \
    && pass "greetd signs that person in, with that password, and starts the ordinary session" || fail "greetd was asked: $G"
[ "$C" = "REMOTE 1024x700 fds 1," ] && [ -z "$H" ] && pass "it is taken over at the client's size, and no other session is started" \
    || fail "the console's compositor was asked [$C], a session of its own: [$H]; $(tail -3 "$T/log")"
[ "$N" -ge 1 ] && [ -z "$READ" ] && pass "neither process can be looked into by the account's other programs, nor leaves a core dump" \
    || fail "readable:$READ of $DPID and $N more"
attempt accept old
[ "$C" = "REMOTE 1024x700 fds 1,REMOTE fds 1," ] && [ -z "$H" ] && pass "a compositor that knows no size is asked without" || fail "old compositor: [$C] [$H]"
for how in refuse silent weird; do
    attempt $how
    case "$G" in *start*) s=started ;; *) s= ;; esac
    [ -z "$s$C$H" ] && grep -q 'SESSION refused user=alice' "$T/log" && ! grep -q 'SESSION attached' "$T/log" \
        && pass "greetd $how: the login is refused, and nothing is started another way" || fail "greetd $how: [$G] [$C] [$H] $(tail -3 "$T/log")"
done
attempt accept wrong
[ -z "$G$C$H" ] && grep -q 'LOGON FAIL user=alice' "$T/log" && pass "a wrong password gets as far as PAM only" || fail "wrong password: [$G] [$C] [$H]"
attempt accept noscreen
[ -z "$G" ] && [ "$H" = "headless 1024x700," ] && pass "no sign-in screen up (somebody is signed in): a session of its own, as before" || fail "no sign-in screen: [$G] [$H]"
attempt accept domain
[ -z "$G" ] && [ "$H" = "headless 1024x700," ] && pass "a computer in a domain: a session of its own, as before" || fail "domain: [$G] [$H]"
people ben
attempt accept
[ -z "$G" ] && [ "$H" = "headless 1024x700," ] && pass "somebody else has an account here: a session of its own, the console stays free" || fail "two people: [$G] [$H]"
grep -qF "$PASS" "$T/log" && fail "the password is in the log" || pass "no password in the log"
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
