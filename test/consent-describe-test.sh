#!/bin/sh
. "$(dirname "$0")/scratch-home.sh"
# What the permission prompt says about the program (greeter/sg-consent.c), as Windows' does:
#  1. a program signed by a publisher whose chain ends in a root trusted for code signing:
#     its own description in bold, "Verified publisher: <the signer>"
#  2. an unsigned program: its file name -- not the description it gives itself -- and
#     "Publisher: Unknown"
#  3. signed, but by a CA no root vouches for: as unsigned
#  4. an unquoted path with spaces and arguments is read as CreateProcess reads it
#  5. one of the system's own programs: "Publisher: Stained Glass (part of the system)"
#  6. msiexec /i <package>: the package is what is checked
#  7. a Linux program (pkexec): no publisher line
#  8. the command line as sg-brokerd shows it (broker/sg-describe.h) and the prompt then shows it:
#     wine-sg 8400's /sg-raw-args: marker is not shown, quotes are quotes (they were "?"), a
#     program path with blanks is quoted (and still checked), a quote in the program's name is not
#     taken. Mutants SG_MUTANT_DESCRIBE_MARKER, SG_MUTANT_DESCRIBE_QUOTES (broker) and
#     SG_MUTANT_CONSENT_RAW_PROGRAM (prompt: Wine's \" shown) must fail 8.
#  9. one of Stained Glass's own programs in /usr/libexec/stained-glass (SG Store's elevated uninstall
#     step): "Publisher: Stained Glass (part of the system)"; mutant SG_MUTANT_CONSENT_LIBEXEC_UNKNOWN.
#     Only where the machine has one (sg-shell's sg-store64.exe).
# 10. a long "Program location" fits its box by losing the middle of its path, never the file name (as
#     Windows' prompt); mutant SG_MUTANT_CONSENT_NO_ELIDE.
# Mutant SG_MUTANT_CONSENT_TRUSTS_UNSIGNED (an unsigned program shown as verified) must fail 2.
# A check that takes 6 s (SG_CONSENT_TEST_VERIFY_DELAY_MS) still ends verified; mutant
# SG_MUTANT_CONSENT_SHORT_WAIT (the old 4 s limit) must not.
#   SG_WINE_DIR=/opt/wine-sg sh test/consent-describe-test.sh
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
WD="${SG_WINE_DIR:-/opt/wine-sg}"
WINE="$WD/bin/wine"; WINESERVER="$WD/bin/wineserver"
MINGW="${MINGW64:-x86_64-w64-mingw32-gcc}"
command -v "$MINGW" >/dev/null && command -v x86_64-w64-mingw32-windres >/dev/null || { echo "SKIP: no mingw"; exit 77; }
command -v openssl >/dev/null && command -v osslsigncode >/dev/null || { echo "SKIP: no openssl/osslsigncode"; exit 77; }
[ -x "$WINE" ] || { echo "SKIP: no wine at $WINE"; exit 77; }
T=$(mktemp -d /var/tmp/sg-consent-describe.XXXXXX)
unset DISPLAY WAYLAND_DISPLAY
export HOME="$T/home" WINEPREFIX="$T/prefix" WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml=;winemenubuilder.exe=d" WINESERVER
mkdir -p "$HOME"
cleanup() { "$WINESERVER" -k 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT INT TERM
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
cd "$T" || exit 1
L="-lgdi32 -luser32 -lwintrust -lcrypt32 -lversion -lshlwapi -lshell32"
"$MINGW" -O2 -mwindows -Wall -o consent.exe "$HERE/greeter/sg-consent.c" $L || { echo "FAIL  build"; exit 1; }
"$MINGW" -O2 -mwindows -Wall -DSG_MUTANT_CONSENT_TRUSTS_UNSIGNED -o mutant.exe "$HERE/greeter/sg-consent.c" $L || exit 1
"$MINGW" -O2 -mwindows -Wall -DSG_MUTANT_CONSENT_SHORT_WAIT -o mutant-wait.exe "$HERE/greeter/sg-consent.c" $L || exit 1

# a small program that says it is "SG Gate Tool"
printf 'int main(void){return 0;}\n' > tool.c
cat > tool.rc <<'EOR'
1 VERSIONINFO
FILEVERSION 1,0,0,0
BEGIN
  BLOCK "StringFileInfo"
  BEGIN
    BLOCK "040904b0"
    BEGIN
      VALUE "FileDescription", "SG Gate Tool"
      VALUE "ProductName", "SG Gate Tool"
    END
  END
  BLOCK "VarFileInfo"
  BEGIN
    VALUE "Translation", 0x409, 1200
  END
END
EOR
x86_64-w64-mingw32-windres tool.rc -O coff -o tool.res && "$MINGW" -O2 -o tool.exe tool.c tool.res || { echo "FAIL  tool"; exit 1; }
# a root for code signing, a publisher it vouches for, and a stranger no root vouches for
mk_ca() { openssl req -x509 -newkey rsa:2048 -nodes -keyout "$1.key" -out "$1.pem" -days 3650 -subj "/CN=$2" \
          -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1; }
mk_leaf() { openssl req -newkey rsa:2048 -nodes -keyout "$1.key" -out "$1.csr" -subj "/CN=$3" >/dev/null 2>&1 &&
            printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=codeSigning\n' > "$1.ext" &&
            openssl x509 -req -in "$1.csr" -CA "$2.pem" -CAkey "$2.key" -CAcreateserial -days 3650 -extfile "$1.ext" -out "$1.pem" >/dev/null 2>&1; }
sign() { osslsigncode sign -certs "$1.pem" -key "$1.key" -n "SG Gate Tool" -in tool.exe -out "$2" >/dev/null 2>&1; }
mk_ca root "SG Gate Code Root" && mk_leaf pub root "SG Gate Publisher" && mk_ca other "SG Gate Other Root" && mk_leaf stranger other "SG Gate Stranger" \
    || { echo "FAIL  certificates"; exit 1; }
sign pub signed.exe && sign stranger stranger.exe || { echo "FAIL  signing"; exit 1; }
cp tool.exe unsigned.exe
openssl x509 -in root.pem -outform DER -out root.der
cat > addroot.c <<'EOC'
#include <windows.h>
#include <wincrypt.h>
#include <stdio.h>
int wmain(int argc, WCHAR **argv)
{
    BYTE buf[8192]; DWORD n = 0; HANDLE f; HCERTSTORE s;
    if (argc < 2) return 2;
    f = CreateFileW(argv[1], GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
    if (f == INVALID_HANDLE_VALUE || !ReadFile(f, buf, sizeof(buf), &n, NULL)) return 3;
    CloseHandle(f);
    if (!(s = CertOpenStore(CERT_STORE_PROV_SYSTEM_W, 0, 0, CERT_SYSTEM_STORE_LOCAL_MACHINE, L"Root"))) return 4;
    if (!CertAddEncodedCertificateToStore(s, X509_ASN_ENCODING, buf, n, CERT_STORE_ADD_REPLACE_EXISTING, NULL)) return 5;
    return CertCloseStore(s, 0) ? 0 : 6;   /* the registry store writes on close */
}
EOC
"$MINGW" -O2 -municode -o addroot.exe addroot.c -lcrypt32 || { echo "FAIL  addroot"; exit 1; }

timeout -s KILL 300 "$WINE" wineboot -i >/dev/null 2>&1
"$WINESERVER" -w
w() { timeout -s KILL 60 "$WINE" "$@" 2>/dev/null | tr -d '\r'; }
timeout -s KILL 60 "$WINE" addroot.exe 'Z:'"$T/root.der" >/dev/null 2>&1 || { echo "FAIL  the gate's root was not added"; exit 1; }
D="$WINEPREFIX/drive_c/gate"
mkdir -p "$D" "$WINEPREFIX/drive_c/Program Files/Gate Tool"
cp signed.exe unsigned.exe stranger.exe "$D/"
cp signed.exe "$WINEPREFIX/drive_c/Program Files/Gate Tool/gate tool.exe"
printf 'not a real package' > "$D/pkg.msi"
v() { printf '%s\n' "$1" | sed -n "s/^$2 //p" | head -1; }
desc() { w "$1" /describe "$2"; }

out=$(desc consent.exe 'C:\gate\signed.exe /S')
[ "$(v "$out" name)" = "SG Gate Tool" ] && [ "$(v "$out" publisher)" = "Verified publisher: SG Gate Publisher" ] \
    && pass "signed, trusted: its description, \"Verified publisher: SG Gate Publisher\"" || fail "signed: $out"
out=$(desc consent.exe 'C:\gate\unsigned.exe')
[ "$(v "$out" name)" = "unsigned.exe" ] && [ "$(v "$out" publisher)" = "Publisher: Unknown" ] \
    && pass "unsigned: its file name, not what it says it is; \"Publisher: Unknown\"" || fail "unsigned: $out"
out=$(desc consent.exe 'C:\gate\stranger.exe')
[ "$(v "$out" name)" = "stranger.exe" ] && [ "$(v "$out" publisher)" = "Publisher: Unknown" ] \
    && pass "signed by a CA no root vouches for: as unsigned" || fail "stranger: $out"
out=$(desc consent.exe 'C:\Program Files\Gate Tool\gate tool.exe /quiet')
[ "$(v "$out" publisher)" = "Verified publisher: SG Gate Publisher" ] \
    && pass "an unquoted path with spaces and arguments is read as CreateProcess reads it" || fail "spaces: $out"
out=$(desc consent.exe 'C:\windows\system32\cmd.exe /c echo')
[ "$(v "$out" name)" = "cmd.exe" ] && [ "$(v "$out" publisher)" = "Publisher: Stained Glass (part of the system)" ] \
    && pass "one of the system's own programs: the system's" || fail "system: $out"
out=$(desc consent.exe 'msiexec.exe /i C:\gate\pkg.msi /qn')
[ "$(v "$out" publisher)" = "Publisher: Unknown" ] \
    && pass "msiexec /i: the (unsigned) package is checked, not msiexec" || fail "msiexec: $out"
out=$(desc consent.exe '/usr/sbin/gsmartcontrol')
[ "$(v "$out" name)" = "gsmartcontrol" ] && [ -z "$(v "$out" publisher)" ] \
    && pass "a Linux program: no publisher line" || fail "linux: $out"
# 8. the command line, from sg-brokerd's text to the prompt's "Program location"
printf '#include <stdio.h>\n#include "sg-describe.h"\nint main(int c, char **v){char o[256];(void)c;describe_program(v + 1, o, sizeof(o));puts(o);return 0;}\n' > describe.c
for m in "" DESCRIBE_MARKER DESCRIBE_QUOTES; do
    cc -O2 -Wall -I"$HERE/broker" ${m:+-DSG_MUTANT_$m} -o "describe$m" describe.c || { echo "FAIL  build describe$m"; exit 1; }
done
"$MINGW" -O2 -mwindows -Wall -DSG_MUTANT_CONSENT_RAW_PROGRAM -o mutant-raw.exe "$HERE/greeter/sg-consent.c" $L || exit 1
RAWPROG='Z:\usr\libexec\stained-glass\sg-control64.exe'
RAWARGS='/admin firewall-allow public "Z:\home\a b\WinBox.exe" "RouterOS management tool"'
WANT="$RAWPROG $RAWARGS"
shown() { "./describe${1:-}" wine "$RAWPROG" "/sg-raw-args:$RAWARGS"; }
loc() { w "$1" /describe "$2" | sed -n 's/^location //p' | head -1; }
[ "$(shown)" = "$WANT" ] && [ "$(loc consent.exe "$(shown)")" = "$WANT" ] \
    && pass "the real command line: no /sg-raw-args: marker, quotes as written" || fail "raw args: broker '$(shown)' prompt '$(loc consent.exe "$(shown)")'"
out=$("./describe" wine 'C:\Program Files\Gate Tool\gate tool.exe' '/D=C:\x y' /S)
WANT2='"C:\Program Files\Gate Tool\gate tool.exe" "/D=C:\x y" /S'
[ "$out" = "$WANT2" ] && [ "$(v "$(desc consent.exe "$out")" publisher)" = "Verified publisher: SG Gate Publisher" ] \
    && pass "a program path with blanks: quoted, and still the file that is checked" || fail "quoted path: '$out'"
out=$("./describe" wine 'C:\gate\signed.exe" C:\gate\unsigned.exe' /S)
[ "$out" = '"C:\gate\signed.exe? C:\gate\unsigned.exe" /S' ] \
    && pass "a quote in the program's name is not taken for one" || fail "quote in name: '$out'"
[ "$(shown DESCRIBE_MARKER)" != "$WANT" ] && pass "MUTANT DESCRIBE_MARKER: marker shown (gate catches it)" || fail "mutant marker"
[ "$(shown DESCRIBE_QUOTES)" != "$WANT" ] && pass "MUTANT DESCRIBE_QUOTES: quotes as ? (gate catches it)" || fail "mutant quotes"
[ "$(loc mutant-raw.exe "$WANT")" != "$WANT" ] && pass "MUTANT CONSENT_RAW_PROGRAM: Wine's quoting shown (gate catches it)" || fail "mutant raw"

# 9. Stained Glass's own programs
SGSTORE=/usr/libexec/stained-glass/shell/sg-store64.exe
if [ -f "$SGSTORE" ]; then
    "$MINGW" -O2 -mwindows -Wall -DSG_MUTANT_CONSENT_LIBEXEC_UNKNOWN -o mutant-libexec.exe "$HERE/greeter/sg-consent.c" $L || exit 1
    ZSTORE='Z:\usr\libexec\stained-glass\shell\sg-store64.exe'
    out=$(desc consent.exe "\"$ZSTORE\" --elevated-uninstall-run \"C:\\Program Files\\X\" \"C:\\Program Files\\X\\u.exe\" /S")
    [ "$(v "$out" publisher)" = "Publisher: Stained Glass (part of the system)" ] \
        && pass "Stained Glass's own program (SG Store's elevated step): the system's" || fail "libexec: $out"
    out=$(desc mutant-libexec.exe "\"$ZSTORE\" --elevated-uninstall-run")
    [ "$(v "$out" publisher)" != "Publisher: Stained Glass (part of the system)" ] \
        && pass "MUTANT CONSENT_LIBEXEC_UNKNOWN: not the system's (gate catches it)" || fail "mutant libexec: $out"
    out=$(desc consent.exe 'Z:\var\tmp\sg-store64.exe')
    [ "$(v "$out" publisher)" != "Publisher: Stained Glass (part of the system)" ] \
        && pass "a program of that name elsewhere is not the system's" || fail "elsewhere: $out"
else
    echo "SKIP  9: no $SGSTORE on this machine"
fi

# 10. a long "Program location" gives way in the middle of its path, never at the file name
#     (Notepad++'s installer from Temp showed "...005a389a\np"); mutant SG_MUTANT_CONSENT_NO_ELIDE
"$MINGW" -O2 -mwindows -Wall -DSG_MUTANT_CONSENT_NO_ELIDE -o mutant-noelide.exe "$HERE/greeter/sg-consent.c" $L || exit 1
NPP='C:\users\gate\AppData\Local\Temp\nsu7F3A.tmp\9b1f8a7c-2d3e-4f5a-8b6c-7d8e9f0a1b2c\Installer Cache\extracted\x64\8d4c2b1a-0e9f-4a3b-b2c1-d0e9f8a7b6c5\005a389a\npp.8.6.9.Installer.x64.exe'
shownloc() { w "$1" /describe "$2" | sed -n 's/^shown //p' | head -1; }
out=$(shownloc consent.exe "$NPP")
case "$out" in
    'Program location: C:\'*'\...\'*'\npp.8.6.9.Installer.x64.exe') pass "a long path: its middle gives way, the file name stays" ;;
    *) fail "long path shown as '$out'" ;;
esac
[ ${#out} -lt ${#NPP} ] && pass "  ... and it is shorter than the path" || fail "long path not shortened"
out=$(shownloc consent.exe "\"$NPP\" /S")
case "$out" in
    'Program location: "C:\'*'\...\'*'\npp.8.6.9.Installer.x64.exe" /S') pass "quoted, with an argument: the argument stays too" ;;
    *) fail "quoted long path shown as '$out'" ;;
esac
out=$(shownloc consent.exe "msiexec.exe /i ${NPP%.exe}.msi /qn")
case "$out" in
    'Program location: msiexec.exe /i C:\'*'\...\'*'\npp.8.6.9.Installer.x64.msi /qn') pass "msiexec /i: the package's path gives way, msiexec and the package's name stay" ;;
    *) fail "msiexec long path shown as '$out'" ;;
esac
out=$(shownloc consent.exe 'C:\gate\signed.exe /S')
[ "$out" = 'Program location: C:\gate\signed.exe /S' ] && pass "a short one: as it is" || fail "short shown as '$out'"
out=$(shownloc consent.exe 'C:\a&b\x.exe')
[ "$out" = 'Program location: C:\a&b\x.exe' ] && pass "an & in a path: shown as it is" || fail "ampersand shown as '$out'"
out=$(shownloc mutant-noelide.exe "$NPP")
case "$out" in *'\...\'*) fail "mutant no-elide not caught: '$out'" ;; *) pass "MUTANT CONSENT_NO_ELIDE: whole path, cut by the box (gate catches it)" ;; esac

# a slow check (a large installer's first read: Dropbox's 300 MB, 5.5 s on
# qa5) still ends "Verified publisher", as Windows' prompt waits for it
slow() { env SG_CONSENT_TEST_VERIFY_DELAY_MS=6000 timeout -s KILL 60 "$WINE" "$1" /describe "$2" 2>/dev/null | tr -d '\r'; }
out=$(slow consent.exe 'C:\gate\signed.exe')
[ "$(v "$out" publisher)" = "Verified publisher: SG Gate Publisher" ] \
    && pass "a check that takes 6 s: still \"Verified publisher\"" || fail "slow: $out"
out=$(slow mutant-wait.exe 'C:\gate\signed.exe')
[ "$(v "$out" publisher)" = "Publisher: Unknown" ] \
    && pass "MUTANT CONSENT_SHORT_WAIT: 4 s, \"Publisher: Unknown\" (gate catches it)" || fail "mutant-wait: $out"
# 11. a file the SYSTEM account cannot read (i1099 c): the broker copied it before the prompt and names
#     the copy (SG_CONSENT_COPYn for SG_CONSENT_COPYn_OF); its signer is shown, as Windows shows the
#     signer of the file it runs. Mutant SG_MUTANT_CONSENT_NO_COPY ("Publisher: Unknown", as before).
"$MINGW" -O2 -mwindows -Wall -DSG_MUTANT_CONSENT_NO_COPY -o mutant-copy.exe "$HERE/greeter/sg-consent.c" $L || exit 1
copied() { SG_CONSENT_COPY1_OF="$2" SG_CONSENT_COPY1="$3" w "$1" /describe "$2 /S"; }
out=$(copied consent.exe 'C:\closed\Setup.exe' 'C:\gate\signed.exe')
[ "$(v "$out" name)" = "SG Gate Tool" ] && [ "$(v "$out" publisher)" = "Verified publisher: SG Gate Publisher" ] \
    && pass "a closed program: the signer of the broker's copy of it" || fail "closed program's copy: $out"
out=$(copied mutant-copy.exe 'C:\closed\Setup.exe' 'C:\gate\signed.exe')
[ "$(v "$out" publisher)" = "Verified publisher: SG Gate Publisher" ] && fail "mutant CONSENT_NO_COPY not caught" \
    || pass "mutant SG_MUTANT_CONSENT_NO_COPY caught"
out=$(copied consent.exe 'C:\closed\Setup.exe' 'C:\gate\unsigned.exe')
[ "$(v "$out" name)" = "Setup.exe" ] && [ "$(v "$out" publisher)" = "Publisher: Unknown" ] \
    && pass "an unsigned copy: as unsigned, by the name asked for" || fail "unsigned copy: $out"
out=$(SG_CONSENT_COPY2_OF='C:\closed\pkg.msi' SG_CONSENT_COPY2='C:\gate\signed.exe' w consent.exe /describe 'msiexec.exe /i C:\closed\pkg.msi /qn')
[ "$(v "$out" publisher)" = "Verified publisher: SG Gate Publisher" ] \
    && pass "msiexec /i a closed package: the copy of the package is what is checked" || fail "closed package's copy: $out"
out=$(SG_CONSENT_COPY1_OF='C:\closed\other.exe' SG_CONSENT_COPY1='C:\gate\signed.exe' w consent.exe /describe 'C:\gate\unsigned.exe')
[ "$(v "$out" publisher)" = "Publisher: Unknown" ] && pass "a copy stands only for the name it was made for" \
    || fail "copy for another name: $out"
out=$(desc mutant.exe 'C:\gate\unsigned.exe')
[ "$(v "$out" publisher)" != "Publisher: Unknown" ] \
    && pass "MUTANT CONSENT_TRUSTS_UNSIGNED: unsigned shown as verified (gate catches it)" || fail "mutant: $out"
[ $RC = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit $RC
