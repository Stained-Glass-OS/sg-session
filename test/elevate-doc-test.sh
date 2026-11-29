#!/bin/sh
. "$(dirname "$0")/scratch-home.sh"
# A document the SYSTEM account cannot read still opens in the elevated program (i1099 b).
#
# An elevated program runs as the SYSTEM account on disk; on Windows it is the same user and
# reads what that user reads. elev2's i1099 hand-over covered the program; the document it
# opens did not: "msiexec /i C:\users\p\closed\x.msi" elevated failed with 1619 for a chmod-600
# package. Now sg-elevate, as the person, also opens the document Windows elevation commonly
# gets -- msiexec's package, regedit's .reg (an import, never an export), cmd's /c or /k script,
# powershell's or pwsh's -File -- and sends it (SG_REQUEST_DOC); the broker, when it cannot
# read that file by its name, uses it only if the kernel's own name for it is the file the
# request names (and the prompt shows), copies it into a folder of its own and opens the copy.
# Nothing of the person's is opened up; only that one file is read, through their handle.
# Drivers built from the sources: sg_doc_arg() (both sides' rule), check_doc() + stage_doc(),
# request_fds() (which descriptor is which), and sg-elevate against a stand-in broker.
# Mutants: SG_MUTANT_BROKER_NO_DOC_CHECK (a closed document goes on as before),
# SG_MUTANT_BROKER_DOC_ANY_FILE (any file sent is opened in its place).
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
RC=0; T=$(mktemp -d /var/tmp/sg-elevdoc.XXXXXX)
trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT INT TERM
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; RC=1; }
[ "$(id -u)" = 0 ] && { echo "SKIP: as root every folder can be read"; exit 77; }

P="$T/prefix"
mkdir -p "$P/dosdevices" "$P/drive_c/windows/system32" "$P/drive_c/users/p/open" "$P/drive_c/users/p/closed" "$T/stage"
ln -s ../drive_c "$P/dosdevices/c:"; ln -s / "$P/dosdevices/z:"
echo msi > "$P/drive_c/windows/system32/msiexec.exe"
echo "open package" > "$P/drive_c/users/p/open/Tool.msi"
echo "closed package" > "$P/drive_c/users/p/closed/Tool.msi"
echo "private reg" > "$P/drive_c/users/p/open/Private.reg"
chmod 700 "$T/stage"

cat > "$T/doc.c" <<EOC
#define main brokerd_main
#include "$HERE/broker/sg-brokerd.c"
#undef main
static void rule(const char *what, const char *a0, const char *a1, const char *a2, const char *a3)
{
    char *a[5] = { (char *)a0, (char *)a1, (char *)a2, (char *)a3, NULL };
    int n = 0;
    while (n < 4 && a[n]) n++;
    printf("rule-%s %d\n", what, sg_doc_arg(a, n));
}
static void check(const char *what, const char *prog, const char *opt, const char *file, int fd)
{
    char *a[5] = { "wine", (char *)prog, (char *)opt, (char *)file, NULL };
    printf("%s %d\n", what, check_doc(a, 4, fd));
}
int main(void)
{
    char dir[PATH_MAX], file[PATH_MAX], buf[64];
    char *a[5] = { "wine", "C:\\\\windows\\\\system32\\\\msiexec.exe", "/i", "C:\\\\users\\\\p\\\\closed\\\\Tool.msi", NULL };
    int closedfd = open("$P/drive_c/users/p/closed/Tool.msi", O_RDONLY);
    int openfd = open("$P/drive_c/users/p/open/Tool.msi", O_RDONLY);
    int privfd = open("$P/drive_c/users/p/open/Private.reg", O_RDONLY);
    int e, s2, s3, img, doc, p[2];
    char e1[] = "SG_REQUEST_IMAGE=1", e2[] = "SG_REQUEST_DOC=2", *env[3] = { e1, e2, NULL };
    ssize_t n;
    FILE *f;

    g_log = stdout;
    g_launch_prefix = "$P";
    rule("msi", "msiexec.exe", "/i", "C:\\\\x.msi", NULL);
    rule("msi-upper", "C:\\\\WINDOWS\\\\SYSTEM32\\\\MSIEXEC.EXE", "-I", "c:/x.msi", NULL);
    rule("msi-repair", "msiexec", "/fvomus", "C:\\\\x.msi", NULL);
    rule("msi-product", "msiexec", "/x", "{12345678-1234-1234-1234-123456789012}", NULL);
    rule("reg", "regedit.exe", "/s", "C:\\\\x.reg", NULL);
    rule("reg-export", "regedit.exe", "/e", "C:\\\\x.reg", "HKEY_CURRENT_USER");
    rule("reg-notreg", "regedit.exe", "C:\\\\x.exe", NULL, NULL);
    rule("cmd", "cmd.exe", "/c", "C:\\\\x.bat", NULL);
    rule("cmd-cmd", "cmd.exe", "/K", "C:\\\\x.CMD", NULL);
    rule("cmd-exe", "cmd.exe", "/c", "C:\\\\x.exe", NULL);
    rule("ps", "powershell.exe", "-File", "C:\\\\x.ps1", NULL);
    rule("pwsh", "pwsh", "-f", "C:\\\\x.ps1", NULL);
    rule("other", "setup.exe", "/i", "C:\\\\x.msi", NULL);
    /* the folder and the file closed to this account, after the person opened them */
    chmod("$P/drive_c/users/p/closed", 0);
    chmod("$P/drive_c/users/p/open/Private.reg", 0);
    check("open", "msiexec.exe", "/i", "C:\\\\users\\\\p\\\\open\\\\Tool.msi", openfd);
    check("closed-itsfile", "msiexec.exe", "/i", "C:\\\\users\\\\p\\\\closed\\\\Tool.msi", closedfd);
    check("closed-wrongcase", "msiexec.exe", "/I", "C:\\\\Users\\\\P\\\\closed\\\\TOOL.MSI", closedfd);
    check("closed-nofile", "msiexec.exe", "/i", "C:\\\\users\\\\p\\\\closed\\\\Tool.msi", -1);
    check("closed-otherfile", "msiexec.exe", "/i", "C:\\\\users\\\\p\\\\closed\\\\Tool.msi", openfd);
    check("private-itsfile", "regedit.exe", "/s", "C:\\\\users\\\\p\\\\open\\\\Private.reg", privfd);
    check("export", "regedit.exe", "/e", "C:\\\\users\\\\p\\\\open\\\\Private.reg", privfd);
    if (!stage_doc(a, 3, closedfd, dir, sizeof(dir), file, sizeof(file)) && (f = fopen(file, "r"))) {
        n = (ssize_t)fread(buf, 1, sizeof(buf) - 1, f); fclose(f);
        buf[n > 0 ? n : 0] = 0; if (n > 0 && buf[n - 1] == '\n') buf[n - 1] = 0;
        printf("staged %s|%s|%s|%s\n", a[1], a[3], buf, file);
    } else printf("staged none\n");
    /* which descriptor is which: standard error, the program, the document */
    if (pipe(p) < 0) return 1;
    e = dup(p[0]); s2 = dup(p[0]); s3 = dup(p[0]);
    request_fds(env, 2, &e, &s2, &s3, &img, &doc);
    printf("fds-all %d %d %d\n", e >= 0, img >= 0, doc >= 0);
    e1[17] = '0'; e2[15] = '1';
    e = dup(p[0]); s2 = dup(p[0]); s3 = -1;
    request_fds(env, 2, &e, &s2, &s3, &img, &doc);
    printf("fds-nostderr %d %d %d\n", e >= 0, img >= 0, doc >= 0);
    e2[15] = '0';
    e = dup(p[0]); s2 = -1; s3 = -1;
    request_fds(env + 1, 1, &e, &s2, &s3, &img, &doc);
    printf("fds-doconly %d %d %d\n", e >= 0, img >= 0, doc >= 0);
    {   /* i1099 (c): the prompt is told the copies, for the names the command gives them */
        struct staged st;
        struct surface sf;
        struct consent_ui ui = { 0, -1, -1 };
        memset(&st, 0, sizeof(st)); memset(&sf, 0, sizeof(sf));
        strcpy(st.file[1], file); strcpy(st.win[1], "Z:\\\\copy\\\\Tool.msi"); st.of[1] = "C:\\\\users\\\\p\\\\closed\\\\Tool.msi";
        strcpy(sf.priv, "priv");
        g_consent_ui = "$T/fake-ui";
        if (consent_ui_start(&ui, &sf, "admin", "p", "msiexec", &st) == 0) { waitpid(ui.pid, NULL, 0); printf("ui ran\n"); }
        unstage(&st);
        printf("unstaged %d\n", access(file, F_OK) == 0);
    }
    return 0;
}
EOC
printf '#!/bin/sh\nenv | grep "^SG_CONSENT_COPY" | LC_ALL=C sort > "%s/ui-env"\n' "$T" > "$T/fake-ui"; chmod 755 "$T/fake-ui"
build() { cc -O1 ${MUT:+-D$MUT} -o "$T/doc$1" "$T/doc.c" -lpam 2>"$T/cc.log" || { echo "SKIP: cannot build the driver"; cat "$T/cc.log"; exit 77; }; }
build ""
MUT=SG_MUTANT_BROKER_NO_DOC_CHECK build -nocheck
MUT=SG_MUTANT_BROKER_DOC_ANY_FILE build -anyfile
cc -O1 -o "$T/sg-elevate" "$HERE/broker/sg-elevate.c" 2>"$T/cc.log" || { echo "SKIP: cannot build sg-elevate"; cat "$T/cc.log"; exit 77; }
run() { chmod -R u+rwx "$P/drive_c/users/p"; rm -rf "$T/stage"/*; SG_ELEVATE_STAGING="$T/stage" "$T/doc$1"; }
out=$(run ""); printf '%s\n' "$out" | sed 's/^/      /'
v() { printf '%s\n' "$out" | sed -n "s/^$1 //p"; }

[ "$(v rule-msi)" = 2 ] && [ "$(v rule-msi-upper)" = 2 ] && [ "$(v rule-msi-repair)" = 2 ] \
    && pass "msiexec's package (/i, -I, /f... repair), whatever the program's spelling" \
    || fail "msiexec rule: $(v rule-msi) $(v rule-msi-upper) $(v rule-msi-repair)"
[ "$(v rule-msi-product)" = 0 ] && pass "a product code is not a file" || fail "product code: $(v rule-msi-product)"
[ "$(v rule-reg)" = 2 ] && [ "$(v rule-reg-export)" = 0 ] && [ "$(v rule-reg-notreg)" = 0 ] \
    && pass "regedit: the .reg it imports, never an export's file" \
    || fail "regedit rule: $(v rule-reg) $(v rule-reg-export) $(v rule-reg-notreg)"
[ "$(v rule-cmd)" = 2 ] && [ "$(v rule-cmd-cmd)" = 2 ] && [ "$(v rule-cmd-exe)" = 0 ] \
    && pass "cmd: the .bat or .cmd after /c or /k" || fail "cmd rule: $(v rule-cmd) $(v rule-cmd-cmd) $(v rule-cmd-exe)"
[ "$(v rule-ps)" = 2 ] && [ "$(v rule-pwsh)" = 2 ] && pass "powershell and pwsh: the -File script" \
    || fail "powershell rule: $(v rule-ps) $(v rule-pwsh)"
[ "$(v rule-other)" = 0 ] && pass "no other program's arguments" || fail "other program: $(v rule-other)"
[ "$(v open)" = 0 ] && pass "a document the SYSTEM account can read is opened by its name, as before" || fail "readable: $(v open)"
[ "$(v closed-itsfile)" = 3 ] && pass "a closed package with the person's own open file is opened from a copy" \
    || fail "closed package with its own file: $(v closed-itsfile)"
[ "$(v private-itsfile)" = 3 ] && pass "so is a .reg closed by its own mode (an empty ACL mask)" \
    || fail "closed by its mode: $(v private-itsfile)"
[ "$(v closed-wrongcase)" = 3 ] && pass "a name past the closed folder in another case is the same file" \
    || fail "case past the closed folder: $(v closed-wrongcase)"
[ "$(v closed-nofile)" = 0 ] && pass "with nothing sent the program gets the name, as before (it fails its own way)" \
    || fail "nothing sent: $(v closed-nofile)"
[ "$(v closed-otherfile)" = 0 ] && pass "another file sent in its place is not used (the prompt shows the one asked for)" \
    || fail "another file sent: $(v closed-otherfile)"
[ "$(v export)" = 0 ] && pass "an export's file is never taken from the person" || fail "export: $(v export)"
st=$(v staged)
case "$st" in
"C:\\windows\\system32\\msiexec.exe|Z:"*"\\Tool.msi|closed package|$T/stage/"*/Tool.msi)
    pass "the copy is the person's package, in the SYSTEM account's folder, opened as a Z: path; the program is unchanged" ;;
*) fail "copy: $st" ;;
esac
[ -z "$(find "$T/stage" -mindepth 1 -perm /077 2>/dev/null)" ] && pass "the copy and its folder are the SYSTEM account's alone" \
    || fail "the copy is open to others: $(ls -la "$T/stage"/* 2>/dev/null)"
[ "$(v fds-all)" = "1 1 1" ] && [ "$(v fds-nostderr)" = "0 1 1" ] && [ "$(v fds-doconly)" = "0 0 1" ] \
    && pass "standard error, the program and the document are told apart" \
    || fail "descriptors: $(v fds-all) / $(v fds-nostderr) / $(v fds-doconly)"
want="SG_CONSENT_COPY2=Z:\\copy\\Tool.msi SG_CONSENT_COPY2_OF=C:\\users\\p\\closed\\Tool.msi "
[ "$(tr '\n' ' ' < "$T/ui-env" 2>/dev/null)" = "$want" ] && pass "the prompt is told the copy, for the name the command gives it (its signer is shown)" \
    || fail "prompt environment: '$(tr '\n' ' ' < "$T/ui-env" 2>/dev/null)'"
[ "$(v unstaged)" = 0 ] && pass "a copy goes when the request does" || fail "copy left: $(v unstaged)"
MUT=SG_MUTANT_CONSENT_NO_COPY build -nocopy; rm -f "$T/ui-env"; run -nocopy >/dev/null
[ -s "$T/ui-env" ] && fail "mutant CONSENT_NO_COPY (broker) not caught" || pass "mutant SG_MUTANT_CONSENT_NO_COPY (broker) caught"
o=$(run -nocheck); [ "$(printf '%s\n' "$o" | sed -n 's/^closed-itsfile //p')" = 3 ] \
    && fail "mutant NO_DOC_CHECK not caught" || pass "mutant SG_MUTANT_BROKER_NO_DOC_CHECK caught"
o=$(run -anyfile); [ "$(printf '%s\n' "$o" | sed -n 's/^closed-otherfile //p')" = 0 ] \
    && fail "mutant DOC_ANY_FILE not caught" || pass "mutant SG_MUTANT_BROKER_DOC_ANY_FILE caught"

# sg-elevate against a stand-in broker: the package goes with the request, named
chmod -R u+rwx "$P/drive_c/users/p"
cat > "$T/fake.py" <<'EOP'
import array, os, socket, sys
path = sys.argv[1]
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
for e in env:
    if e.startswith(b"SG_REQUEST_"): print("mark", e.decode())
for i, fd in enumerate(fds): print("fd%d" % i, os.readlink("/proc/self/fd/%d" % fd))
c.sendall(bytes([1])); c.close()
EOP
python3 -I "$T/fake.py" "$T/sock" > "$T/fake.out" 2>&1 &
FP=$!
i=0; while [ $i -lt 50 ] && ! grep -q ready "$T/fake.out" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
SG_BROKER_SOCK="$T/sock" WINEPREFIX="$P" "$T/sg-elevate" --wine 'C:\windows\system32\msiexec.exe' /i 'C:\USERS\p\closed\tool.msi' /qn \
    > /dev/null 2>"$T/elev.err"
wait $FP 2>/dev/null
sed 's/^/      /' "$T/fake.out"
prog=$(readlink -f "$P/drive_c/windows/system32/msiexec.exe"); pkg=$(readlink -f "$P/drive_c/users/p/closed/Tool.msi")
grep -qx 'mark SG_REQUEST_IMAGE=0' "$T/fake.out" && grep -qx 'mark SG_REQUEST_DOC=1' "$T/fake.out" \
    && grep -qx "fd0 $prog" "$T/fake.out" && grep -qx "fd1 $pkg" "$T/fake.out" \
    && pass "sg-elevate sends the program and the package it opened as the person, each named" \
    || fail "sg-elevate: $(tr '\n' ' ' < "$T/fake.out")"
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
