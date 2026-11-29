#!/bin/sh
. "$(dirname "$0")/scratch-home.sh"
# An elevated program runs in the machine's prefix, and the prompt shows the file that runs (i1153).
#
# On Windows an elevated program runs against the one machine. sg-brokerd honoured the
# requester's WINEPREFIX: a requester could name a prefix of its own -- marked shared and open
# to the SYSTEM account, which wine-sg 0001 admits -- whose C:\windows\system32\cmd.exe (and
# registry, DLL overrides, wineserver) were its own, while the consent prompt showed
# "C:\windows\system32\cmd.exe". Now the program always runs in the machine's prefix; a drive
# path the requester names in another prefix is shown and run as the file sg-elevate opened
# there as the person (its true name, on Z:), or refused when nothing was sent; a bare or
# relative name gets its full name, as CreateProcess finds it (current folder, System32,
# Windows), before the prompt. Drivers built from the sources, with a hostile requester's prefix:
#   pin_program() + describe_program() -- what the prompt shows, and what runs;
#   request_env() -- the environment the elevated program gets.
# Mutants: SG_MUTANT_BROKER_REQUESTER_PREFIX (the requester's WINEPREFIX honoured, as before),
# SG_MUTANT_BROKER_FOREIGN_AS_WRITTEN (another prefix's drive path shown as written),
# SG_MUTANT_BROKER_BARE_NAME_AS_WRITTEN (a bare name shown bare, found by Wine in the requester's folder).
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
RC=0; T=$(mktemp -d /var/tmp/sg-elevpfx.XXXXXX)
trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT INT TERM
pass() { printf "PASS  %s\n" "$*"; }
fail() { printf "FAIL  %s\n" "$*"; RC=1; }
[ "$(id -u)" = 0 ] && { echo "SKIP: as root every folder can be read"; exit 77; }

M="$T/machine"; H="$T/home/mallory/pfx"; W="$T/home/mallory/work"
for p in "$M" "$H"; do
    mkdir -p "$p/dosdevices" "$p/drive_c/windows/system32"
    ln -s ../drive_c "$p/dosdevices/c:"; ln -s / "$p/dosdevices/z:"
done
echo machine > "$M/drive_c/windows/system32/cmd.exe"
echo machine > "$M/drive_c/windows/regedit.exe"
echo payload > "$H/drive_c/windows/system32/cmd.exe"
touch "$H/.sg-system-prefix"; chmod -R a+rwX "$H"
mkdir -p "$W/sub" "$H/drive_c/closed"
echo payload > "$W/regedit.exe"; echo payload > "$W/sub/Tool.exe"
echo closed > "$H/drive_c/closed/Setup.exe"
echo machine > "$M/drive_c/windows/system32/msiexec.exe"; echo payload > "$H/drive_c/pkg.msi"
ln -s "$M" "$T/machine-link"
# a prefix of the requester's inside the machine's C: (a home under C:\users, as on an installed machine)
I="$M/drive_c/users/mallory/pfx"
mkdir -p "$I/dosdevices" "$I/drive_c/windows/system32"; ln -s ../drive_c "$I/dosdevices/c:"
echo payload > "$I/drive_c/windows/system32/cmd.exe"; touch "$I/.sg-system-prefix"

cat > "$T/pin.c" <<EOC
#define main brokerd_main
#include "$HERE/broker/sg-brokerd.c"
#undef main
static void show(const char *what, const char *prefix, const char *cwd, const char *prog, int fd)
{
    char kv[PATH_MAX + 16], desc[512], *env[2] = { kv, NULL }, *a[4] = { "wine", (char *)prog, "/k", NULL };
    snprintf(kv, sizeof(kv), "WINEPREFIX=%s", prefix ? prefix : "");
    if (!prefix) env[0] = NULL;
    if (!pin_program(a, 3, env, cwd, fd, -1)) { printf("%s refused\n", what); return; }
    describe_program(a, desc, sizeof(desc));
    printf("%s %s|%s\n", what, desc, request_prefix(env));
}
int main(void)
{
    char kv[PATH_MAX + 16], *env[2] = { kv, NULL };
    int hostile = open("$H/drive_c/windows/system32/cmd.exe", O_RDONLY);
    int inner = open("$I/drive_c/windows/system32/cmd.exe", O_RDONLY);
    int closed = open("$H/drive_c/closed/Setup.exe", O_RDONLY);
    int gone = open("$T/gone.exe", O_RDWR | O_CREAT, 0600);
    g_log = stderr;
    g_launch_prefix = "$M";
    unlink("$T/gone.exe");
    chmod("$H/drive_c/closed", 0);
    show("machine", "$M", "/", "C:\\\\windows\\\\system32\\\\cmd.exe", -1);
    show("unset", NULL, "/", "C:\\\\windows\\\\system32\\\\cmd.exe", -1);
    show("machine-link", "$T/machine-link", "/", "C:\\\\windows\\\\system32\\\\cmd.exe", -1);
    show("hostile", "$H", "/", "C:\\\\windows\\\\system32\\\\cmd.exe", hostile);
    show("hostile-inner", "$I", "/", "C:\\\\windows\\\\system32\\\\cmd.exe", inner);
    show("hostile-nofd", "$H", "/", "C:\\\\windows\\\\system32\\\\cmd.exe", -1);
    show("hostile-closed", "$H", "/", "C:\\\\closed\\\\Setup.exe", closed);
    show("hostile-deleted", "$H", "/", "C:\\\\windows\\\\system32\\\\cmd.exe", gone);
    show("bare-cwd", "$M", "$W", "regedit", -1);
    show("bare-sys32", "$M", "/", "CMD", -1);
    show("bare-windows", "$M", "/", "regedit", -1);
    show("relative", "$M", "$W", "sub\\\\tool.exe", -1);
    show("missing", "$M", "/", "nosuch", -1);
    {   /* the document it opens, named in the other prefix */
        char kv2[PATH_MAX + 16], desc[512], *env2[2] = { kv2, NULL };
        char *a[5] = { "wine", "msiexec", "/i", "C:\\\\pkg.msi", NULL };
        int pkg = open("$H/drive_c/pkg.msi", O_RDONLY);
        snprintf(kv2, sizeof(kv2), "WINEPREFIX=$H");
        if (pin_program(a, 4, env2, "/", -1, pkg)) { describe_program(a, desc, sizeof(desc)); printf("hostile-doc %s\n", desc); }
        else printf("hostile-doc refused\n");
    }
    /* the environment the elevated program gets */
    clearenv();
    snprintf(kv, sizeof(kv), "WINEPREFIX=$H");
    request_env(env, -1);
    printf("env %s\n", getenv("WINEPREFIX") ? getenv("WINEPREFIX") : "(none)");
    return 0;
}
EOC
build() { cc -O1 ${MUT:+-D$MUT} -o "$T/pin$1" "$T/pin.c" -lpam 2>"$T/cc.log" || { echo "SKIP: cannot build the driver"; cat "$T/cc.log"; exit 77; }; }
build ""
MUT=SG_MUTANT_BROKER_REQUESTER_PREFIX build -reqpfx
MUT=SG_MUTANT_BROKER_FOREIGN_AS_WRITTEN build -foreign
MUT=SG_MUTANT_BROKER_BARE_NAME_AS_WRITTEN build -bare
run() { chmod -R u+rwx "$T/home" 2>/dev/null; "$T/pin$1" 2>"$T/log$1"; }
out=$(run ""); printf '%s\n' "$out" | sed 's/^/      /'; sed 's/^/      log: /' "$T/log"
v() { printf '%s\n' "$out" | sed -n "s/^$1 //p"; }
zp() { printf 'Z:%s' "$1" | tr / '\\'; }

[ "$(v machine)" = "C:\\windows\\system32\\cmd.exe /k|$M" ] && pass "the machine's own program is shown and run as asked" \
    || fail "machine: $(v machine)"
[ "$(v unset)" = "C:\\windows\\system32\\cmd.exe /k|$M" ] && pass "with no prefix named: the machine's" || fail "unset: $(v unset)"
[ "$(v machine-link)" = "C:\\windows\\system32\\cmd.exe /k|$M" ] && pass "the machine's prefix by another name is the machine's" \
    || fail "machine by a link: $(v machine-link)"
[ "$(v hostile)" = "$(zp "$H/drive_c/windows/system32/cmd.exe") /k|$M" ] \
    && pass "another prefix's C:\\windows\\system32\\cmd.exe is shown by its true name, and runs in the machine's prefix" \
    || fail "hostile prefix: $(v hostile)"
[ "$(v hostile-inner)" = "C:\\users\\mallory\\pfx\\drive_c\\windows\\system32\\cmd.exe /k|$M" ] \
    && pass "one inside the machine's C: is shown on C:, as Wine names it" || fail "inner prefix: $(v hostile-inner)"
[ "$(v hostile-nofd)" = refused ] && pass "another prefix's drive path with nothing sent for it is refused" \
    || fail "hostile prefix, nothing sent: $(v hostile-nofd)"
[ "$(v hostile-closed)" = "$(zp "$H/drive_c/closed/Setup.exe") /k|$M" ] \
    && pass "a file there behind a folder closed to this account: by the name the kernel gives the person's open file" \
    || fail "hostile prefix, closed folder: $(v hostile-closed)"
[ "$(v hostile-deleted)" = refused ] && pass "a file no longer there by its name is refused" || fail "deleted file: $(v hostile-deleted)"
[ "$(v bare-cwd)" = "$(zp "$W")\\regedit.exe /k|$M" ] \
    && pass "a bare name found in the requester's folder is shown with that folder (as CreateProcess finds it)" \
    || fail "bare name in the folder: $(v bare-cwd)"
[ "$(v bare-sys32)" = "C:\\windows\\system32\\CMD.exe /k|$M" ] && pass "a bare name in System32 is shown as the System32 file" \
    || fail "bare name in System32: $(v bare-sys32)"
[ "$(v bare-windows)" = "C:\\windows\\regedit.exe /k|$M" ] && pass "and in the Windows folder" || fail "bare name in Windows: $(v bare-windows)"
[ "$(v relative)" = "$(zp "$W")\\sub\\tool.exe /k|$M" ] && pass "a relative name: from the requester's folder" \
    || fail "relative name: $(v relative)"
[ "$(v missing)" = "nosuch /k|$M" ] && pass "a name found nowhere is left as written" || fail "missing: $(v missing)"
[ "$(v hostile-doc)" = "C:\\windows\\system32\\msiexec.exe /i $(zp "$H/drive_c/pkg.msi")" ] \
    && pass "a package named in another prefix is shown by its true name too" || fail "hostile package: $(v hostile-doc)"
[ "$(v env)" = "$M" ] && pass "the elevated program's WINEPREFIX is the machine's, whatever the requester named" \
    || fail "elevated WINEPREFIX: $(v env)"

o=$(run -reqpfx)
[ "$(printf '%s\n' "$o" | sed -n 's/^env //p')" = "$M" ] && fail "mutant REQUESTER_PREFIX not caught" \
    || pass "mutant SG_MUTANT_BROKER_REQUESTER_PREFIX caught"
o=$(run -foreign)
[ "$(printf '%s\n' "$o" | sed -n 's/^hostile //p')" = "$(v hostile)" ] && fail "mutant FOREIGN_AS_WRITTEN not caught" \
    || pass "mutant SG_MUTANT_BROKER_FOREIGN_AS_WRITTEN caught"
o=$(run -bare)
[ "$(printf '%s\n' "$o" | sed -n 's/^bare-cwd //p')" = "$(v bare-cwd)" ] && fail "mutant BARE_NAME_AS_WRITTEN not caught" \
    || pass "mutant SG_MUTANT_BROKER_BARE_NAME_AS_WRITTEN caught"
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
