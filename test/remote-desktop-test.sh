#!/bin/sh
# Remote Desktop's switch is the registry's (ledger i1428, David 2026-12-13): sg-remote-desktop reads
# fDenyTSConnections from system.reg (Wine keeps CurrentControlSet as a link: the value is under
# ControlSet001), Group Policy's value wins, and it turns sg-rdpd on or off -- and the firewall's
# Remote Desktop group with it, on a change only. Settings' value is pushed (applied at once) and
# lapses once system.reg, written after it, says something itself. A fake systemctl and sg-firewall;
# nothing on the machine is touched.
#   sh test/remote-desktop-test.sh [--mutant RD_NO_POLICY|RD_PUSH_FOREVER|RD_NO_FIREWALL|RD_CCS_ONLY|RD_NO_SETTLE]
# SPDX-License-Identifier: AGPL-3.0-or-later
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
SRC="$HERE/bin/sg-remote-desktop"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
case "${2:-}" in
    "") ;;
    RD_NO_POLICY) sed 's/    if POLICY_KEY in reg:/    if False:/' "$SRC" > "$T/rd" ;;
    RD_PUSH_FOREVER) sed 's/if "pushed" in st and st\["pushed"\]\[0\] > mtime:/if "pushed" in st:/' "$SRC" > "$T/rd" ;;
    RD_NO_FIREWALL) sed 's/        if firewall_group(on):/        if True:/' "$SRC" > "$T/rd" ;;
    RD_CCS_ONLY) sed '/^TS_KEYS = ("system\\\\\\\\controlset001/s/controlset001/controlset009/' "$SRC" > "$T/rd" ;;
    RD_NO_SETTLE) sed 's/^                settle()$/                pass/' "$SRC" > "$T/rd" ;;
    *) echo "unknown mutant $2"; exit 2 ;;
esac
if [ -f "$T/rd" ]; then cmp -s "$SRC" "$T/rd" && { echo "FAIL  mutant changed nothing"; exit 1; }; SRC="$T/rd"; fi

RC=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; RC=1; }

# systemctl: is-enabled / is-active from $T/svc, enable/disable --now change it; every call logged
cat > "$T/systemctl" <<EOF
#!/bin/sh
echo "\$*" >> "$T/calls"
. "$T/svc"
case "\$1" in
    is-enabled) [ "\$en" = 1 ] && echo enabled || echo disabled ;;
    is-active) [ "\$ac" = 1 ] && echo active || echo inactive ;;
    enable) printf 'en=1\nac=1\n' > "$T/svc" ;;
    disable) printf 'en=0\nac=0\n' > "$T/svc" ;;
esac
EOF
cat > "$T/sg-firewall" <<EOF
#!/bin/sh
echo "firewall \$*" >> "$T/calls"
echo OK
EOF
chmod 755 "$T/systemctl" "$T/sg-firewall"
printf 'en=0\nac=0\n' > "$T/svc"

export SG_RD_TEST=1 SG_RD_SYSTEM_REG="$T/system.reg" SG_RD_STATE="$T/state" SG_RD_SYSTEMCTL="$T/systemctl" SG_RD_FIREWALL="$T/sg-firewall"
rd() { python3 "$SRC" "$@"; }
# reg VALUE [POLICY]: a system.reg as Wine writes it (VALUE "-": no value), its mtime moved on
reg() {
    {
        printf 'WINE REGISTRY Version 2\n;; All keys relative to \\\\Machine\n\n'
        printf '[System\\\\CurrentControlSet] 1794760725\n#time=1dd751fc8678afe\n#link\n"SymbolicLinkValue"=hex(6):5c,00\n\n'
        printf '[System\\\\ControlSet001\\\\Control\\\\Terminal Server] 1794760725\n#time=1dd751fc8678afe\n'
        [ "$1" = - ] || printf '"fDenyTSConnections"=dword:%08x\n' "$1"
        printf '"TSUserEnabled"=dword:00000000\n\n'
        if [ -n "${2:-}" ]; then
            printf '[Software\\\\Policies\\\\Microsoft\\\\Windows NT\\\\Terminal Services] 1794760725\n'
            printf '"fDenyTSConnections"=dword:%08x\n\n' "$2"
        fi
    } > "$T/system.reg.new"
    mv "$T/system.reg.new" "$T/system.reg"
    touch -d "@$(($(date +%s) + ${3:-0}))" "$T/system.reg"
}
calls() { cat "$T/calls" 2>/dev/null | tr '\n' ';'; }
clear() { : > "$T/calls"; }

# 1. never set: nothing changes
reg -; clear
out=$(rd apply)
case "$(calls)" in *"able --now"*|*firewall*) fail "unset: something changed ($(calls))" ;;
    *) pass "unset: sg-rdpd and the firewall are left as they are" ;; esac
case "$out" in *"enabled	unset"*) ;; *) fail "unset: status said $out" ;; esac

# 2. fDenyTSConnections 0 (ControlSet001, where Wine keeps it): on
reg 0; clear
rd apply >/dev/null
case "$(calls)" in *"enable --now sg-rdpd.service"*"firewall group remote-desktop all"*) pass "0: sg-rdpd enabled and started, the Remote Desktop group on every network" ;;
    *) fail "0: calls were $(calls)" ;; esac
clear; rd apply >/dev/null
case "$(calls)" in *"enable --now"*|*firewall*) fail "0 again: changed again ($(calls))" ;;
    *) pass "0 again: nothing to do (the firewall group follows changes only)" ;; esac
[ "$(rd status | sed -n 's/^enabled\t//p')" = 1 ] && pass "status: enabled 1" || fail "status: $(rd status | tr '\n' ' ')"

# 3. 1: off
reg 1; clear
rd apply >/dev/null
case "$(calls)" in *"disable --now sg-rdpd.service"*"firewall group remote-desktop none"*) pass "1: sg-rdpd stopped and disabled, the group off" ;;
    *) fail "1: calls were $(calls)" ;; esac

# 4. Group Policy wins, and Settings may not change it
reg 1 0; clear
rd apply >/dev/null
case "$(calls)" in *"enable --now sg-rdpd.service"*) pass "policy 0 over a local 1: on" ;; *) fail "policy: calls were $(calls)" ;; esac
out=$(rd set off); code=$?
[ $code = 4 ] && pass "set under a policy: refused (managed by your organization)" || fail "set under a policy: exit $code ($out)"
[ "$(rd status | sed -n 's/^policy\t//p')" = on ] && pass "status: policy on" || fail "status: $(rd status | tr '\n' ' ')"

# 5. Settings' push: at once, until system.reg is written after it
reg 1 "" -60; rd apply >/dev/null; clear
rd set on >/dev/null
case "$(calls)" in *"enable --now sg-rdpd.service"*) pass "set on: applied before Wine writes system.reg" ;; *) fail "set on: calls were $(calls)" ;; esac
clear; rd apply >/dev/null
case "$(calls)" in *disable*) fail "set on: a stale system.reg turned it off again" ;; *) pass "set on: a system.reg older than the push does not undo it" ;; esac
reg 0 "" 5; clear; rd apply >/dev/null
case "$(calls)" in *disable*) fail "system.reg agrees: turned off ($(calls))" ;; *) pass "system.reg written with the value: still on" ;; esac
reg 1 "" 10; clear; rd apply >/dev/null
case "$(calls)" in *"disable --now sg-rdpd.service"*) pass "regedit's 1 after the push: off (the push has lapsed)" ;; *) fail "the push outlived system.reg: $(calls)" ;; esac

# 6. woken by Wine's open-and-close of system.reg (before its new contents are renamed in): --settle
#    waits for the write to end, and applies what it wrote
rm -f "$T/state/state"; reg 1; rd apply >/dev/null; clear
: > "$T/reg1234abcd0001.tmp"
( sleep 2; reg 0; rm -f "$T/reg1234abcd0001.tmp" ) &
rd apply --settle >/dev/null
wait
case "$(calls)" in *"enable --now sg-rdpd.service"*) pass "--settle: waited for Wine's write, then applied its 0" ;; *) fail "--settle applied the old contents: $(calls)" ;; esac

[ $RC = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit $RC
