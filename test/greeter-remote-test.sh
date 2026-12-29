#!/bin/sh
# Somebody whose session runs on a remote connection signs in at the console (ledger i1881): told how to get back to
# it, not given a second session on the one Windows desktop. Natively, against greetd-stub and a stand-in systemctl.
#   - after the right password: the sentence, the sign-in ended, no session started
#   - asked for that person's own unit only; with no such session they are signed in as ever
#   - a wrong password says nothing about it
# Mutant (build define, sg-greet-bridge.c): SG_MUTANT_CONSOLE_SECOND_SESSION.
# shellcheck disable=SC2015,SC2016,SC2317,SC2162,SC2086,SC2329
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
BRIDGE="${SG_BRIDGE:-$HERE/build/sg-greet-bridge}"
for f in "$BRIDGE" "$HERE/build/greetd-stub"; do [ -x "$f" ] || { echo "SKIP: $f not built"; exit 77; }; done
T=$(mktemp -d); SP=; RC=0
trap '[ -n "$SP" ] && kill "$SP" 2>/dev/null; rm -rf "$T"' EXIT INT TERM
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
ME=$(id -un)
export SG_GREETER_LAST_USER="$T/last-user" SG_GREETER_SYSTEMCTL="$T/systemctl"
run() {   # PASSWORD EXIT-STATUS-OF-SYSTEMCTL -> the lines the greeter got
    printf '#!/bin/sh\necho "$@" >> %s\nexit %s\n' "$T/asked" "$2" > "$T/systemctl"; chmod +x "$T/systemctl"
    cat > "$T/greeter.sh" <<EOS
#!/bin/sh
printf 'HELLO\n'
while IFS= read -r line; do
    printf '%s\n' "\$line" >> "$T/got"
    case "\$line" in
        READY) printf 'USER %s\n' "$ME" ;;
        PROMPT_*) printf 'REPLY %s\n' "$1" ;;
        SUCCESS|FAILURE*) exit 0 ;;
    esac
done
EOS
    chmod +x "$T/greeter.sh"; rm -f "$T/greetd.sock"; : > "$T/got"; : > "$T/asked"
    "$HERE/build/greetd-stub" "$T/greetd.sock" PASS >"$T/stub.out" 2>&1 & SP=$!
    i=0; while [ ! -S "$T/greetd.sock" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
    GREETD_SOCK="$T/greetd.sock" timeout 20 "$BRIDGE" /bin/true "$T/greeter.sh" >/dev/null 2>&1
    kill "$SP" 2>/dev/null; wait "$SP" 2>/dev/null; SP=
}
run PASS 0
grep -q '^FAILURE You are already signed in on a remote connection. Connect with Remote Desktop and sign out there first' "$T/got" \
    && pass "told where the session is, and how to get back to it" || fail "the sign-in screen got: $(tr '\n' '|' < "$T/got")"
grep -q STARTED "$T/stub.out" && fail "a second session was started" || pass "no second session"
grep -q 'stub: cancel_session' "$T/stub.out" && pass "the sign-in is ended" || fail "not cancelled: $(tail -2 "$T/stub.out")"
[ "$(cat "$T/asked")" = "is-active --quiet sg-rdp-session-$(id -u).service" ] && pass "asked about that person's session only" || fail "asked: $(cat "$T/asked")"
run nonsense 0
grep -q 'remote connection' "$T/got" && fail "a wrong password is told about the session" || pass "a wrong password is told nothing about it"
run PASS 3
grep -q '^SUCCESS' "$T/got" && grep -q STARTED "$T/stub.out" && pass "without one, signed in as ever" || fail "no sign-in: $(tr '\n' '|' < "$T/got")"
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
