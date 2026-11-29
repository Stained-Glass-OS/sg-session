#!/bin/sh
. "$(dirname "$0")/scratch-home.sh"
# A program the SYSTEM account cannot read still runs when the person consents (i1099).
#
# An elevated program runs as the SYSTEM account on disk; on Windows it is the same user and
# reads what that user reads. An installer whose file (or folder) is closed to the SYSTEM account
# -- an empty ACL mask after chmod 600, a file moved in from elsewhere, a converted Debian home --
# asked for consent and then did nothing (console1 2026-11-28, Git for Windows). sg-elevate, as
# the person, opens the program and sends the open file with the request (SG_REQUEST_IMAGE); the
# broker, when it cannot read the program by its name, uses that file only if the kernel's own
# name for it is the program asked for, copies it into a folder of its own and runs the copy.
# With nothing it may use the request fails as access denied ('3' for Wine, exit 5), before any
# prompt. Nothing of the person's is opened up. Drivers built from the sources:
#   sg-brokerd: check_image() and stage_image() on a prefix with an open and a closed folder
#   sg-elevate: against a stand-in broker -- the open file goes with the request, named, and
#     the broker's '3' becomes the ready file's '3' and exit 5
# Mutants: SG_MUTANT_BROKER_NO_IMAGE_CHECK (a closed program goes on to Wine as before),
# SG_MUTANT_BROKER_IMAGE_ANY_FILE (any file sent is run in its place).
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
RC=0; T=$(mktemp -d /var/tmp/sg-elevimg.XXXXXX)
trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT INT TERM
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
[ "$(id -u)" = 0 ] && { echo "SKIP: as root every folder can be read"; exit 77; }

P="$T/prefix"
mkdir -p "$P/dosdevices" "$P/drive_c/users/p/open" "$P/drive_c/users/p/closed" "$T/stage"
ln -s ../drive_c "$P/dosdevices/c:"; ln -s / "$P/dosdevices/z:"
echo "open program" > "$P/drive_c/users/p/open/Setup.exe"
echo "closed program" > "$P/drive_c/users/p/closed/Setup.exe"
echo "private program" > "$P/drive_c/users/p/open/Private.exe"
chmod 700 "$T/stage"

cat > "$T/brk.c" <<EOC
#define main brokerd_main
#include "$HERE/broker/sg-brokerd.c"
#undef main
static const char *name[] = { "readable", "stage", "denied" };
int main(int argc, char **argv)
{
    char *env[] = { "WINEPREFIX=$P", NULL };
    char *a[4] = { "wine", NULL, NULL, NULL };
    char dir[PATH_MAX], file[PATH_MAX], buf[64];
    int closedfd = open("$P/drive_c/users/p/closed/Setup.exe", O_RDONLY);
    int otherfd = open("$P/drive_c/users/p/open/Setup.exe", O_RDONLY);
    int privfd = open("$P/drive_c/users/p/open/Private.exe", O_RDONLY);
    ssize_t n;
    FILE *f;

    g_log = stdout;
    g_launch_prefix = "$P";   /* the machine's prefix (i1153) */
    /* the folder and the file closed to this account, after the person opened them */
    chmod("$P/drive_c/users/p/closed", 0);
    chmod("$P/drive_c/users/p/open/Private.exe", 0);
    a[1] = "C:\\\\users\\\\p\\\\open\\\\Setup.exe";
    printf("open %s\n", name[check_image(a, 2, env, -1)]);
    a[1] = "C:\\\\Users\\\\P\\\\closed\\\\SETUP.EXE";
    printf("closed-wrongcase %s\n", name[check_image(a, 2, env, closedfd)]);
    a[1] = "C:\\\\users\\\\p\\\\closed\\\\Setup.exe";
    printf("closed-nofile %s\n", name[check_image(a, 2, env, -1)]);
    printf("closed-otherfile %s\n", name[check_image(a, 2, env, otherfd)]);
    printf("closed-itsfile %s\n", name[check_image(a, 2, env, closedfd)]);
    a[1] = "C:\\\\users\\\\p\\\\open\\\\Private.exe";
    printf("private-itsfile %s\n", name[check_image(a, 2, env, privfd)]);
    a[1] = "C:\\\\users\\\\p\\\\closed\\\\Setup.exe";
    if (!stage_image(a, env, closedfd, dir, sizeof(dir), file, sizeof(file)) && (f = fopen(file, "r"))) {
        n = (ssize_t)fread(buf, 1, sizeof(buf) - 1, f); fclose(f);
        buf[n > 0 ? n : 0] = 0; if (n > 0 && buf[n - 1] == '\n') buf[n - 1] = 0;
        printf("staged %s|%s|%s\n", a[1], buf, file);
    } else printf("staged none\n");
    (void)argc; (void)argv;
    return 0;
}
EOC
build() { cc -O1 ${MUT:+-D$MUT} -o "$T/$1$2" "$T/$1.c" ${3:-} 2>"$T/cc.log" || { echo "SKIP: cannot build the $1 driver"; cat "$T/cc.log"; exit 77; }; }
build brk "" -lpam
MUT=SG_MUTANT_BROKER_NO_IMAGE_CHECK build brk -nocheck -lpam
MUT=SG_MUTANT_BROKER_IMAGE_ANY_FILE build brk -anyfile -lpam
cc -O1 -o "$T/sg-elevate" "$HERE/broker/sg-elevate.c" 2>"$T/cc.log" || { echo "SKIP: cannot build sg-elevate"; cat "$T/cc.log"; exit 77; }

run() { chmod -R u+rwx "$P/drive_c/users/p"; rm -rf "$T/stage"/*; SG_ELEVATE_STAGING="$T/stage" "$T/brk$1"; }
out=$(run ""); printf '%s\n' "$out" | sed 's/^/      /'
v() { printf '%s\n' "$out" | sed -n "s/^$1 //p"; }
[ "$(v open)" = readable ] && pass "a program the SYSTEM account can read runs as before" || fail "readable program: $(v open)"
[ "$(v closed-itsfile)" = stage ] && pass "a closed program with the person's own open file is run from a copy" \
    || fail "closed program with its own file: $(v closed-itsfile)"
[ "$(v private-itsfile)" = stage ] && pass "so is a file closed by its own mode (an empty ACL mask)" \
    || fail "file closed by its mode: $(v private-itsfile)"
[ "$(v closed-nofile)" = denied ] && pass "with nothing sent it fails as access denied" || fail "closed, nothing sent: $(v closed-nofile)"
[ "$(v closed-otherfile)" = denied ] && pass "another file sent in its place is refused (the prompt shows the one asked for)" \
    || fail "another file sent: $(v closed-otherfile)"
[ "$(v closed-wrongcase)" = stage ] && pass "a name past the closed folder in another case is the same file (Windows names ignore case)" \
    || fail "case past the closed folder: $(v closed-wrongcase)"
st=$(v staged)
case "$st" in
"Z:"*"\\Setup.exe|closed program|$T/stage/"*/Setup.exe)
    pass "the copy is the person's file, in the SYSTEM account's folder, run as a Z: path" ;;
*) fail "copy: $st" ;;
esac
[ -z "$(find "$T/stage" -mindepth 1 -perm /077 2>/dev/null)" ] && pass "the copy and its folder are the SYSTEM account's alone" \
    || fail "the copy is open to others: $(ls -la "$T/stage"/* 2>/dev/null)"
chmod 750 "$T/stage"
o2=$(chmod -R u+rwx "$P/drive_c/users/p"; SG_ELEVATE_STAGING="$T/stage" "$T/brk" | sed -n 's/^staged //p')
chmod 700 "$T/stage"
[ "$o2" = none ] && pass "a staging folder others may enter is not used" || fail "used a staging folder open to others: $o2"
o=$(run -nocheck); [ "$(printf '%s\n' "$o" | sed -n 's/^closed-nofile //p')" = denied ] \
    && fail "mutant NO_IMAGE_CHECK not caught" || pass "mutant SG_MUTANT_BROKER_NO_IMAGE_CHECK caught"
o=$(run -anyfile); [ "$(printf '%s\n' "$o" | sed -n 's/^closed-otherfile //p')" = denied ] \
    && fail "mutant IMAGE_ANY_FILE not caught" || pass "mutant SG_MUTANT_BROKER_IMAGE_ANY_FILE caught"

# sg-elevate against a stand-in broker
chmod -R u+rwx "$P/drive_c/users/p"
cat > "$T/fake.py" <<'EOP'
import array, os, socket, sys
path, reply = sys.argv[1], int(sys.argv[2])
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(path); s.listen(1)
print("ready", flush=True)
c, _ = s.accept()
fds = array.array("i")
msg, anc, _, _ = c.recvmsg(4, socket.CMSG_LEN(8 * fds.itemsize))
for level, kind, data in anc:
    if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
        fds.frombytes(data[:len(data) - (len(data) % fds.itemsize)])
n = int.from_bytes(msg, "little"); blob = b""
while len(blob) < n: blob += c.recv(n - len(blob))
parts = blob.split(b"\0")
env = parts[1:parts.index(b"", 1)]
mark = [e for e in env if e.startswith(b"SG_REQUEST_IMAGE=")]
print("mark", mark[0].decode() if mark else "none")
for i, fd in enumerate(fds): print("fd%d" % i, os.readlink("/proc/self/fd/%d" % fd))
c.sendall(bytes([reply])); c.close()
EOP
python3 -I "$T/fake.py" "$T/sock" 3 > "$T/fake.out" 2>&1 &
FP=$!
i=0; while [ $i -lt 50 ] && ! grep -q ready "$T/fake.out" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
SG_BROKER_SOCK="$T/sock" WINEPREFIX="$P" "$T/sg-elevate" --ready "$T/ready" --wine 'C:\USERS\p\open\Setup.exe' /S > /dev/null 2>"$T/elev.err"
erc=$?
wait $FP 2>/dev/null
sed 's/^/      /' "$T/fake.out"
real=$(readlink -f "$P/drive_c/users/p/open/Setup.exe")
grep -qx 'mark SG_REQUEST_IMAGE=0' "$T/fake.out" && grep -qx "fd0 $real" "$T/fake.out" \
    && pass "sg-elevate sends the program it opened as the person, named" \
    || fail "sg-elevate did not send the program: $(tr '\n' ' ' < "$T/fake.out")"
[ "$(cat "$T/ready" 2>/dev/null)" = 3 ] && [ "$erc" = 5 ] && pass "the broker's 'cannot read' reaches Wine ('3') and ends as access denied (5)" \
    || fail "ready '$(cat "$T/ready" 2>/dev/null)', exit $erc: $(cat "$T/elev.err")"
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
