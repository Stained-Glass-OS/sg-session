#!/bin/sh
# shellcheck disable=SC2015,SC2317,SC2086
# Network discovery in a real kernel (ledger i0979, David 2026-11-28): two network namespaces joined
# by a veth pair -- "this PC" (B) with sg-firewall's daemon, and another computer (A).
#   - the answers to this PC's own discovery questions come in for 3 seconds after each question
#     (WS-Discovery to 239.255.255.250:3702, NetBIOS broadcast to port 137, an LLMNR name question to
#     224.0.0.252:5355 -- i1429), on a Private network
#     where Network Discovery is on: sg-wsd-probe finds A's name (A runs sg-wsd-publish);
#   - nothing else comes in: the same port before the question, and after the 3 seconds, is dropped;
#     on a Public network discovery's answers are dropped too, but the answers to this PC's own name
#     lookups (LLMNR, NetBIOS) come in, as Windows lets them (i1429 batch 2), while other computers'
#     lookups to this PC go unanswered there;
#   - this PC publishes itself (sg-wsd-publish under the daemon's status) on the Private network:
#     A's probe finds it; made Public, it says Bye and A finds nothing.
# Needs root (sudo -n): exits 77 without it, or without nft/ip.
#
#   discovery-netns-test.sh [--mutant FW_NO_DISCOVERY_WINDOW|FW_DISCOVERY_PUBLIC|WSD_PUBLISH_PUBLIC|FW_NO_LLMNR_WINDOW|FW_NAME_NOT_PUBLIC]
#
# SPDX-License-Identifier: AGPL-3.0-or-later
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
MUTANT=""
[ "${1:-}" = --mutant ] && MUTANT=${2:-}
if [ "$(id -u)" = 0 ]; then SUDO=""; else SUDO="sudo -n"; fi
$SUDO true 2>/dev/null || { echo "SKIP  needs root (sudo -n)"; exit 77; }
NFT=$(PATH=/usr/sbin:/sbin:$PATH command -v nft) || { echo "SKIP  no nft"; exit 77; }
IP=$(PATH=/usr/sbin:/sbin:$PATH command -v ip) || { echo "SKIP  no ip"; exit 77; }
PY=/usr/bin/python3

RC=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; RC=1; }

T=$(mktemp -d /var/tmp/sgdisc-netns.XXXXXX)
chmod 755 "$T"
A=sgdsa$$
B=sgdsb$$
PIDS=""
stop_bg() { $SUDO pkill -TERM -P "$1" 2>/dev/null; $SUDO kill "$1" 2>/dev/null; }
cleanup() {
    for p in $PIDS; do stop_bg "$p"; done
    sleep 0.5
    $SUDO "$IP" netns del "$A" 2>/dev/null
    $SUDO "$IP" netns del "$B" 2>/dev/null
    $SUDO rm -rf "$T"
}
trap cleanup EXIT INT TERM

FW="$HERE/bin/sg-firewall"
PUB="$HERE/bin/sg-wsd-publish"
PROBE="$HERE/bin/sg-wsd-probe"
case "$MUTANT" in
    "") ;;
    FW_NO_DISCOVERY_WINDOW) sed 's/            if p in discovery:/            if False:/' "$FW" > "$T/sg-firewall"; ;;
    FW_DISCOVERY_PUBLIC) sed 's/if p != "public" and p in conf.groups/if p in conf.groups/; s/"network-discovery": ("Network Discovery", {"domain", "private"}/"network-discovery": ("Network Discovery", {"domain", "private", "public"}/' "$FW" > "$T/sg-firewall" ;;
    FW_NO_LLMNR_WINDOW) sed '/224.0.0.252 udp dport 5355 update/d' "$FW" > "$T/sg-firewall" ;;
    FW_NAME_NOT_PUBLIC) sed 's/return \[p for p in PROFILES if not setting(conf, p, "DisableUnicastResponsesToMulticastBroadcast")\]/return [p for p in PROFILES if p != "public" and not setting(conf, p, "DisableUnicastResponsesToMulticastBroadcast")]/' "$FW" > "$T/sg-firewall" ;;
    WSD_PUBLISH_PUBLIC) sed 's/groups = listed \& {"domain", "private"}/groups = listed | {"public"}/' "$PUB" > "$T/sg-wsd-publish" ;;
    *) echo "unknown mutant $MUTANT"; exit 2 ;;
esac
if [ -f "$T/sg-firewall" ]; then cmp -s "$FW" "$T/sg-firewall" && { echo "FAIL  mutant changed nothing"; exit 1; }; FW="$T/sg-firewall"; fi
if [ -f "$T/sg-wsd-publish" ]; then cmp -s "$PUB" "$T/sg-wsd-publish" && { echo "FAIL  mutant changed nothing"; exit 1; }; PUB="$T/sg-wsd-publish"; fi
cp "$PUB" "$T/pub.py"; cp "$PROBE" "$T/probe.py"; cp "$FW" "$T/fw.py"; chmod 755 "$T"/*.py

$SUDO "$IP" netns add "$A" && $SUDO "$IP" netns add "$B" || { echo "SKIP  cannot make network namespaces"; exit 77; }
$SUDO "$IP" link add "da$$" netns "$A" type veth peer name "db$$" netns "$B" || { echo "SKIP  no veth"; exit 77; }
$SUDO "$IP" -n "$A" addr add 10.198.0.1/24 dev "da$$"
$SUDO "$IP" -n "$B" addr add 10.198.0.2/24 dev "db$$"
for n in "$A" "$B"; do $SUDO "$IP" -n "$n" link set lo up; done
$SUDO "$IP" -n "$A" link set "da$$" up
$SUDO "$IP" -n "$B" link set "db$$" up
# multicast leaves through the veth (no default route in a namespace)
$SUDO "$IP" -n "$A" route add 224.0.0.0/4 dev "da$$"
$SUDO "$IP" -n "$B" route add 224.0.0.0/4 dev "db$$"

cat > "$T/nmcli" <<EOF
#!/bin/sh
case "\$*" in *--active*) printf 'u-disc:db$$:802-3-ethernet:Discovery test\\n' ;; esac
EOF
chmod 755 "$T/nmcli"
mkdir -p "$T/etc" "$T/state" "$T/run" "$T/arun"
: > "$T/system.reg"
FWENV="SG_FIREWALL_TEST=1 SG_FIREWALL_CONF=$T/etc/firewall.conf SG_FIREWALL_STATE=$T/state SG_FIREWALL_RUN=$T/run SG_FIREWALL_SYSTEM_REG=$T/system.reg SG_FIREWALL_ROLE=$T/role SG_FIREWALL_NMCLI=$T/nmcli SG_FIREWALL_TABLE=sg_firewall"
inb() { $SUDO env $FWENV "$IP" netns exec "$B" "$@"; }
ina() { $SUDO "$IP" netns exec "$A" "$@"; }
fwcmd() { inb "$PY" "$T/fw.py" "$@" >/dev/null; }

# the other computer: publishes itself (its own "status": a Private network, Network Discovery on)
printf 'state\trunning\nnetwork\tu-a\tda%s\tprivate\t802-3-ethernet\tA\ngroup\tnetwork-discovery\tdomain,private\tNetwork Discovery\n' $$ > "$T/arun/status"
printf '0123456789abcdef0123456789abcdef\n' > "$T/a-machine-id"
ina unshare -u sh -c "hostname winpc1; SG_WSD_STATUS=$T/arun/status SG_WSD_MACHINE_ID=$T/a-machine-id SG_WSD_SMB_CONF=/nonexistent SG_WSD_EVERY=1 exec $PY $T/pub.py" 2>"$T/apub.err" &
PIDS="$PIDS $!"

inb "$PY" "$T/fw.py" --daemon 2>"$T/daemon.err" &
PIDS="$PIDS $!"
i=0; while [ $i -lt 20 ] && ! inb "$NFT" list table inet sg_firewall >/dev/null 2>&1; do sleep 0.3; i=$((i + 1)); done
inb "$NFT" list table inet sg_firewall >/dev/null 2>&1 || { fail "no firewall table"; cat "$T/daemon.err"; exit 1; }
fwcmd network u-disc private 'Discovery test'
# the daemon applies the network's new category within its network poll (5 s)
i=0; while [ $i -lt 30 ] && ! grep -q '^current	private' "$T/run/status" 2>/dev/null; do sleep 0.5; i=$((i + 1)); done
sleep 2.5

probe_b() { inb "$PY" "$T/probe.py" 2.5 2>/dev/null | tr '\n' ' '; }
probe_a() { ina "$PY" "$T/probe.py" 2.5 2>/dev/null | tr '\n' ' '; }

# 1. WS-Discovery from this PC, on Private
got=$(probe_b)
case " $got" in *" WINPC1 "*) pass "Private network: WS-Discovery finds the other computer (WINPC1)";;
    *) fail "Private network: WS-Discovery found \"$got\" (other computer: $(tail -3 "$T/apub.err" | tr '\n' ' '))";; esac

# 2. only the answers: a port before the question, and after the 3 seconds, stays closed
cat > "$T/window.py" <<'EOF'
# window.py MODE: this PC's socket on port 40000; MODE "before" (no question), "ask" (a question
# multicast to 3702 / broadcast to 137 first), "late" (the question, then 4 s); prints got/none
import socket, sys, time
mode, dest = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 1)
s.bind(("0.0.0.0", 40000))
if mode != "before":
    if dest == "wsd":
        s.sendto(b"<probe/>", ("239.255.255.250", 3702))
    elif dest == "llmnr":
        # an LLMNR question for WINPC1, as systemd-resolved asks it for \\WINPC1 (i1429)
        s.sendto(b"\x12\x34\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x06WINPC1\x00\x00\x01\x00\x01",
                 ("224.0.0.252", 5355))
    else:
        s.sendto(b"\x00\x01\x01\x10\x00\x01\x00\x00\x00\x00\x00\x00", ("10.198.0.255", 137))
if mode == "late":
    time.sleep(4)
open(sys.argv[3], "w").write("go")
s.settimeout(3)
try:
    s.recvfrom(100); print("got")
except socket.timeout:
    print("none")
EOF
cat > "$T/answer.py" <<'EOF'
# answer.py FLAG SPORT: when FLAG exists, send a unicast datagram from SPORT to this PC's port 40000
import os, socket, sys, time
for _ in range(200):
    if os.path.exists(sys.argv[1]): break
    time.sleep(0.05)
time.sleep(0.2)
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", int(sys.argv[2])))
for _ in range(3):
    s.sendto(b"answer", ("10.198.0.2", 40000)); time.sleep(0.3)
EOF
window() {   # MODE DEST SPORT -> got/none
    f="$T/flag.$1.$2"; rm -f "$f"
    ina "$PY" "$T/answer.py" "$f" "$3" &
    w=$!
    r=$(inb "$PY" "$T/window.py" "$1" "$2" "$f")
    wait $w 2>/dev/null
    echo "$r"
}
[ "$(window before wsd 3702)" = none ] && pass "an unasked datagram to the port is dropped" || fail "an unasked datagram came in"
[ "$(window ask wsd 3702)" = got ] && pass "the answer to this PC's WS-Discovery question comes in" || fail "the WS-Discovery answer was dropped"
[ "$(window late wsd 3702)" = none ] && pass "after the 3 seconds the port is closed again" || fail "the port stayed open after 3 seconds"
[ "$(window ask nbns 137)" = got ] && pass "the answer to this PC's NetBIOS broadcast comes in" || fail "the NetBIOS answer was dropped"
sleep 3.5   # the NetBIOS question's window (this PC's port 40000) closed first
[ "$(window ask llmnr 5355)" = got ] && pass "the answer to this PC's LLMNR question (name lookup) comes in" || fail "the LLMNR answer was dropped"
[ "$(window late llmnr 5355)" = none ] && pass "...and not after the 3 seconds" || fail "the LLMNR window stayed open"

# 2b. other computers' lookups: this PC's LLMNR responder (root, as systemd-resolved: Network
# Discovery's group) answers on Private; on Public it must not be reached (below)
cat > "$T/responder.py" <<'EOF'
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", 5355))
while True:
    d, a = s.recvfrom(512)
    s.sendto(b"answer:" + d[:12], a)
EOF
cat > "$T/others.py" <<'EOF'
# the other computer asks this PC (10.198.0.2:5355) directly; prints got/none
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("0.0.0.0", 40001))
s.settimeout(1.5)
for _ in range(2):
    s.sendto(b"\x56\x78\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x05SGPC7\x00\x00\x01\x00\x01", ("10.198.0.2", 5355))
    try:
        s.recvfrom(100); print("got"); break
    except socket.timeout:
        pass
else:
    print("none")
EOF
inb "$PY" "$T/responder.py" 2>/dev/null &
PIDS="$PIDS $!"
others() { ina "$PY" "$T/others.py" 2>/dev/null; }
sleep 4    # the firewall sees it listening
[ "$(others)" = got ] && pass "Private network: another computer's LLMNR question is answered (Network Discovery)" || fail "Private network: this PC's responder was not reached"

# 3. this PC publishes itself on Private
printf '1111111111111111aaaaaaaaaaaaaaaa\n' > "$T/b-machine-id"
inb unshare -u sh -c "hostname sgpc7; SG_WSD_STATUS=$T/run/status SG_WSD_MACHINE_ID=$T/b-machine-id SG_WSD_SMB_CONF=/nonexistent SG_WSD_EVERY=1 exec $PY $T/pub.py" 2>"$T/bpub.err" &
PIDS="$PIDS $!"
sleep 5    # the firewall sees it listening (a system service: the Network Discovery group)
got=$(probe_a)
case " $got" in *" SGPC7 "*) pass "Private network: this PC is published (the other computer finds SGPC7)";;
    *) fail "Private network: the other computer found \"$got\" ($(tail -2 "$T/bpub.err" | tr '\n' ' '))";; esac

# 4. Public: nothing published, no answers in
fwcmd network u-disc public 'Discovery test'
sleep 4
got=$(probe_a)
case " $got" in *" SGPC7 "*) fail "Public network: this PC is still published";;
    *) pass "Public network: this PC is not published";; esac
grep -q 'stopped publishing' "$T/bpub.err" && pass "it stopped publishing (Bye) when the network became Public" ||
    fail "no Bye on the network becoming Public"
got=$(probe_b)
case " $got" in *" WINPC1 "*) fail "Public network: WS-Discovery answers came in ($got)";;
    *) pass "Public network: the answers to this PC's questions stay out";; esac
[ "$(window ask wsd 3702)" = none ] && pass "Public network: no 3-second window for discovery (WS-Discovery)" || fail "Public network: the WS-Discovery window opened"
# name lookup on Public, as Windows (i1429 batch 2): the answers to this PC's own lookups come in...
sleep 3.5
[ "$(window ask llmnr 5355)" = got ] && pass "Public network: the answer to this PC's LLMNR question comes in (as Windows)" || fail "Public network: the LLMNR answer was dropped"
sleep 3.5
[ "$(window ask nbns 137)" = got ] && pass "Public network: the answer to this PC's NetBIOS broadcast comes in" || fail "Public network: the NetBIOS answer was dropped"
sleep 3.5
[ "$(window before llmnr 5355)" = none ] && pass "Public network: an unasked datagram to the asking port is still dropped" || fail "Public network: an unasked datagram came in"
# ...but other computers' lookups are not answered (Network Discovery's inbound rules are not on Public)
[ "$(others)" = none ] && pass "Public network: another computer's LLMNR question to this PC goes unanswered" || fail "Public network: this PC answered another computer's lookup"

[ $RC = 0 ] && echo "RESULT: PASS" || { echo "RESULT: FAIL"; sed 's/^/  daemon: /' "$T/daemon.err" | tail -5; }
exit $RC
