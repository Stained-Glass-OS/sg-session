#!/bin/sh
# Unit test for sg-update-prepare's progress (Settings > Updates shows each
# update's download): stand-in pkcon and apt-get; while the download runs the
# published progress must show a file partly here, and at the end every file
# whole and the state "ready" (a restart installs them).
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/archives/partial" "$T/state"
cat > "$T/bin/apt-get" <<'W'
#!/bin/sh
echo "'http://x/a.deb' alpha_1.0_amd64.deb 3000 SHA256:0"
echo "'http://x/b.deb' beta_2%3a1.0_all.deb 5000 SHA256:0"
W
cat > "$T/bin/pkcon" <<'W'
#!/bin/sh
case "$*" in
*"update --only-download"*)
    head -c 3000 /dev/zero > "$SG_APT_ARCHIVES/alpha_1.0_amd64.deb"
    head -c 2000 /dev/zero > "$SG_APT_ARCHIVES/partial/beta_2%3a1.0_all.deb"
    sleep 2.5
    head -c 5000 /dev/zero > "$SG_APT_ARCHIVES/beta_2%3a1.0_all.deb"; rm "$SG_APT_ARCHIVES/partial/beta_2%3a1.0_all.deb"
    echo "downloaded" ;;
*offline-trigger*) touch "$SG_SYSTEM_UPDATE" ;;
esac
exit 0
W
# NetworkManager's Metered property (never the host's): "u 4", not metered, unless $T/metered says
cat > "$T/bin/busctl" <<'W'
#!/bin/sh
cat "$SG_TEST_METERED" 2>/dev/null || echo "u 4"
W
chmod +x "$T/bin/apt-get" "$T/bin/pkcon" "$T/bin/busctl"
export SG_TEST_METERED="$T/metered"
export SG_APT_SOURCES_TOOL=/nonexistent PATH="$T/bin:$PATH" SG_UPDATE_STATE="$T/state" SG_APT_ARCHIVES="$T/archives" SG_SYSTEM_UPDATE="$T/system-update" SG_UPDATE_LASTCHECK="$T/lastcheck/last-check"
sh "$HERE/bin/sg-update-prepare" >/dev/null 2>&1 & P=$!
sleep 1.8
MID=$(cat "$T/state/progress" 2>/dev/null); MIDSTATE=$(cat "$T/state/state" 2>/dev/null)
wait "$P"; RC=0
if [ "$MIDSTATE" = downloading ] && printf '%s\n' "$MID" | grep -qx 'beta_2%3a1.0_all.deb 5000 2000' &&
   printf '%s\n' "$MID" | grep -qx 'alpha_1.0_amd64.deb 3000 3000'; then
    echo "PASS  while downloading: each file's bytes, a partial one counted"
else echo "FAIL  while downloading: state '$MIDSTATE', progress '$MID'"; RC=1; fi
END=$(cat "$T/state/progress"); ENDSTATE=$(cat "$T/state/state")
if [ "$ENDSTATE" = ready ] && printf '%s\n' "$END" | grep -qx 'beta_2%3a1.0_all.deb 5000 5000'; then
    echo "PASS  when done: every file whole, ready for a restart"
else echo "FAIL  when done: state '$ENDSTATE', progress '$END'"; RC=1; fi

# a check whose time cannot be recorded (a full disk) goes on: it ended there
rm -rf "$T/state" "$T/system-update"; mkdir -p "$T/state" "$T/lastdir/last-check"
SG_UPDATE_LASTCHECK="$T/lastdir/last-check" sh "$HERE/bin/sg-update-prepare" > "$T/norecord" 2>&1; rc=$?
if [ $rc = 0 ] && grep -q 'could not record the time' "$T/norecord" && [ "$(cat "$T/state/state" 2>/dev/null)" = ready ]; then
    echo "PASS  a check whose time cannot be recorded goes on"
else echo "FAIL  time not recorded: rc $rc, state '$(cat "$T/state/state" 2>/dev/null)': $(tail -3 "$T/norecord")"; RC=1; fi

# Settings > Updates' "Last checked" (i1295): every check records its time where the page reads it,
# a check Settings started by hand included (the timer's own stamp is only touched by the timer)
for mutant in "" NO_LASTCHECK; do
    rm -rf "$T/lastcheck" "$T/state" "$T/system-update"; mkdir -p "$T/state"
    SG_MUTANT="$mutant" sh "$HERE/bin/sg-update-prepare" >/dev/null 2>&1
    ok=0; [ -f "$T/lastcheck/last-check" ] && ok=1
    if [ -z "$mutant" ]; then
        [ $ok = 1 ] && echo "PASS  a check records its time for Settings' Last checked" \
            || { echo "FAIL  no last-check stamp after a check"; RC=1; }
    else
        [ $ok = 0 ] && echo "PASS  MUTANT $mutant is caught" || { echo "FAIL  MUTANT $mutant survives"; RC=1; }
    fi
done

# A metered network (vpn2): the updates are looked for (the plan) but not downloaded, as
# Windows Update waits; Settings' Download (--even-metered) downloads anyway
for mutant in "" NO_METERED_WAIT; do
    rm -rf "$T/archives" "$T/state" "$T/system-update"; mkdir -p "$T/archives/partial" "$T/state"
    echo "u 1" > "$T/metered"
    SG_MUTANT="$mutant" sh "$HERE/bin/sg-update-prepare" >/dev/null 2>&1; rc=$?
    ok=0
    [ $rc = 0 ] && [ "$(cat "$T/state/state")" = metered ] && [ ! -e "$T/archives/alpha_1.0_amd64.deb" ] &&
        grep -q '^alpha_1.0_amd64.deb 3000$' "$T/state/plan" && ok=1
    if [ -z "$mutant" ]; then
        [ $ok = 1 ] && echo "PASS  a metered network: updates found (the plan) but not downloaded, state metered" \
            || { echo "FAIL  metered: rc $rc, state $(cat "$T/state/state" 2>/dev/null)"; RC=1; }
    else
        [ $ok = 0 ] && echo "PASS  MUTANT $mutant is caught" || { echo "FAIL  MUTANT $mutant survives"; RC=1; }
    fi
done
echo "u 3" > "$T/metered"
rm -rf "$T/archives" "$T/state" "$T/system-update"; mkdir -p "$T/archives/partial" "$T/state"
sh "$HERE/bin/sg-update-prepare" --even-metered >/dev/null 2>&1
[ "$(cat "$T/state/state")" = ready ] && [ -e "$T/archives/alpha_1.0_amd64.deb" ] \
    && echo "PASS  ...a guessed-metered one with --even-metered (Settings' Download): downloaded, ready" \
    || { echo "FAIL  --even-metered: state $(cat "$T/state/state" 2>/dev/null)"; RC=1; }
echo "u 4" > "$T/metered"

# Install now (GitHub #25, sg-update-install.service): an update staged for the next restart is
# cancelled, the updates are installed on the running system, the state goes installing -> idle
# with the result "done", and a new version of a part that takes effect only at the next start
# (here wine-sg) asks for a restart through /run/reboot-required.
cat > "$T/bin/pkcon" <<'W'
#!/bin/sh
case "$*" in
*offline-cancel*) rm -f "$SG_SYSTEM_UPDATE"; echo cancel >> "$T/inst-order" ;;
*"update --only-download"*) echo only-download >> "$T/inst-order" ;;
*" update"*|update) cat "$SG_UPDATE_STATE/state" > "$T/inst-midstate"; touch "$T/inst-done"; echo update >> "$T/inst-order" ;;
esac
exit 0
W
cat > "$T/bin/dpkg-query" <<'W'
#!/bin/sh
case "$*" in
*Status-Abbrev*) ;;
*'${Package} ${Version}'*) [ -e "$T/inst-done" ] && echo "wine-sg 10.0-1274" || echo "wine-sg 10.0-1273" ;;
esac
W
chmod +x "$T/bin/pkcon" "$T/bin/dpkg-query"
for mutant in "" INSTALL_NOW_NO_RESTART; do
    rm -rf "$T/archives" "$T/state" "$T/inst-"* "$T/reboot-required"; mkdir -p "$T/archives/partial" "$T/state"
    touch "$T/system-update"
    T="$T" SG_REBOOT_REQUIRED="$T/reboot-required" SG_MUTANT="$mutant" sh "$HERE/bin/sg-update-prepare" --install-now >/dev/null 2>&1; rc=$?
    ok=0
    [ $rc = 0 ] && [ "$(cat "$T/inst-midstate" 2>/dev/null)" = installing ] && [ "$(cat "$T/state/state")" = idle ] &&
        [ "$(cat "$T/state/installed")" = done ] && [ ! -e "$T/system-update" ] &&
        [ "$(tr '\n' ' ' < "$T/inst-order")" = "cancel update " ] && [ -e "$T/reboot-required" ] && ok=1
    if [ -z "$mutant" ]; then
        [ $ok = 1 ] && echo "PASS  install now: the staged update cancelled, installed while running, state idle/done, a restart asked for the new Wine" \
            || { echo "FAIL  install now: rc $rc, mid '$(cat "$T/inst-midstate" 2>/dev/null)', state '$(cat "$T/state/state")', result '$(cat "$T/state/installed" 2>/dev/null)', order '$(cat "$T/inst-order" 2>/dev/null)', reboot $([ -e "$T/reboot-required" ] && echo yes || echo no)"; RC=1; }
    else
        [ $ok = 0 ] && echo "PASS  MUTANT $mutant is caught" || { echo "FAIL  MUTANT $mutant survives"; RC=1; }
    fi
done
# nothing of the system's own changed (only an app): no restart asked for
cat > "$T/bin/dpkg-query" <<'W'
#!/bin/sh
case "$*" in *'${Package} ${Version}'*) echo "wine-sg 10.0-1273" ;; esac
W
rm -rf "$T/state" "$T/inst-"* "$T/reboot-required"; mkdir -p "$T/state"
T="$T" SG_REBOOT_REQUIRED="$T/reboot-required" sh "$HERE/bin/sg-update-prepare" --install-now >/dev/null 2>&1
[ "$(cat "$T/state/installed")" = done ] && [ ! -e "$T/reboot-required" ] \
    && echo "PASS  install now: only apps updated, no restart asked for" \
    || { echo "FAIL  install now without system parts: result $(cat "$T/state/installed" 2>/dev/null), reboot $([ -e "$T/reboot-required" ] && echo yes || echo no)"; RC=1; }
rm -f "$T/bin/dpkg-query"

# A cut-short installation (dpkg "interrupted"): the stuck packages are
# replaced by newer versions, the rest configured, before PackageKit runs.
R="$T/repair"; mkdir -p "$R"
cat > "$T/bin/dpkg-query" <<'W'
#!/bin/sh
case "$*" in
*Status-Abbrev*) if [ -e "$R/fixed" ]; then printf 'ii  sg-session\nii  sg-shell\n'
                 else printf 'iF  sg-session\niU  sg-shell\nii  bash\n'; fi ;;
*sg-session*) printf '0.1.0-95' ;;
*sg-shell*) printf '0.1.0-99' ;;
esac
W
cat > "$T/bin/apt-get" <<'W'
#!/bin/sh
case "$*" in
*download*) for p in "$@"; do case $p in -*|download) ;; *) echo "$p" > "${p}_new.deb" ;; esac; done ;;
*print-uris*) ;;
esac
exit 0
W
cat > "$T/bin/dpkg-deb" <<'W'
#!/bin/sh
p=$(cat "$2"); case "$3" in Package) echo "$p" ;; Version) [ "$p" = sg-session ] && echo 0.1.0-98 || echo 0.1.0-99 ;; esac
W
cat > "$T/bin/dpkg" <<'W'
#!/bin/sh
case "$*" in
--compare-versions*) [ "$2" != "$4" ]; exit ;;   # the stand-in's versions only ever go up
*" -i "*) for a in "$@"; do case $a in *.deb) cat "$a" >> "$R/installed" ;; esac; done ;;
*--configure*) [ "${SG_MUTANT:-}" = NO_CONFIGURE ] || touch "$R/fixed"; echo configure >> "$R/order" ;;
esac
exit 0
W
cat > "$T/bin/pkcon" <<'W'
#!/bin/sh
[ -e "$R/fixed" ] || { echo "E: dpkg was interrupted"; exit 7; }
echo pkcon >> "$R/order"; exit 5
W
chmod +x "$T"/bin/*
for mutant in "" NO_CONFIGURE; do
    rm -f "$R"/*
    out=$(R="$R" SG_MUTANT="$mutant" sh "$HERE/bin/sg-update-prepare" 2>&1); rc=$?
    ok=0
    [ $rc = 0 ] && [ "$(cat "$R/installed" 2>/dev/null)" = sg-session ] && [ "$(head -1 "$R/order")" = configure ] &&
        grep -q "sg-session 0.1.0-95 is superseded by 0.1.0-98" <<OUT && ok=1
$out
OUT
    if [ -z "$mutant" ]; then
        [ $ok = 1 ] && echo "PASS  an interrupted installation: the superseded package replaced, the rest configured, then updates" \
            || { echo "FAIL  interrupted dpkg not repaired (rc $rc): $out"; RC=1; }
    else
        [ $ok = 0 ] && echo "PASS  MUTANT $mutant is caught" || { echo "FAIL  MUTANT $mutant survives"; RC=1; }
    fi
done
# A package that never unpacked (a full disk) leaves those that depend on it
# unpacked: dpkg --configure -a cannot finish them; apt-get -f install
# fetches what they lack, before PackageKit runs.
cat > "$T/bin/dpkg-query" <<'W'
#!/bin/sh
case "$*" in
*Status-Abbrev*) if [ -e "$R/fixed" ]; then printf 'ii  liblistserialsj1\n'
                 else printf 'iU  liblistserialsj1\nii  bash\n'; fi ;;
*) printf '1.4.0' ;;
esac
W
cat > "$T/bin/apt-get" <<'W'
#!/bin/sh
case "$*" in
*" -f install"*) touch "$R/fixed"; echo fix >> "$R/order" ;;
esac
exit 0
W
cat > "$T/bin/dpkg" <<'W'
#!/bin/sh
case "$*" in
--compare-versions*) exit 1 ;;
*--configure*) echo configure >> "$R/order"; echo "dpkg: dependency problems prevent configuration of liblistserialsj1" >&2; exit 1 ;;
esac
exit 0
W
chmod +x "$T"/bin/*
for mutant in "" NO_FIXBROKEN; do
    rm -f "$R"/*
    out=$(R="$R" SG_MUTANT="$mutant" sh "$HERE/bin/sg-update-prepare" 2>&1); rc=$?
    ok=0
    [ $rc = 0 ] && [ "$(sed -n 2p "$R/order" 2>/dev/null)" = fix ] && [ "$(sed -n 3p "$R/order")" = pkcon ] &&
        grep -q "the cut-short installation is finished" <<OUT && ok=1
$out
OUT
    if [ -z "$mutant" ]; then
        [ $ok = 1 ] && echo "PASS  a dependency that never unpacked: apt-get -f install fetches it, then updates" \
            || { echo "FAIL  missing dependency not repaired (rc $rc): $out"; RC=1; }
    else
        [ $ok = 0 ] && echo "PASS  MUTANT $mutant is caught" || { echo "FAIL  MUTANT $mutant survives"; RC=1; }
    fi
done
# Install now's progress per update (GitHub #43): while PackageKit installs, each planned update's
# state from dpkg -- "now" while unpacked and not configured, "wait" before, "done" once its
# planned version is installed (beta's version has an epoch: 2%3a1.0 in the file name).
# Mutant SG_MUTANT=INSTALL_NO_PROGRESS publishes none.
cat > "$T/bin/apt-get" <<'W'
#!/bin/sh
echo "'http://x/a.deb' alpha_1.0_amd64.deb 3000 SHA256:0"
echo "'http://x/b.deb' beta_2%3a1.0_all.deb 5000 SHA256:0"
W
cat > "$T/bin/dpkg" <<'W'
#!/bin/sh
[ "$1" = --print-architecture ] && echo amd64
W
cat > "$T/bin/dpkg-query" <<'W'
#!/bin/sh
case "$*" in *Status-Abbrev*) cat "$T/dq" ;; esac
W
cat > "$T/bin/pkcon" <<'W'
#!/bin/sh
case "$*" in
*" update"*|update)
    printf 'alpha\t1.0\tiU \nbeta\t2:0.9\tii \n' > "$T/dq"; sleep 2.2
    cp "$SG_UPDATE_STATE/install" "$T/mid-install" 2>/dev/null
    printf 'alpha\t1.0\tii \nbeta\t2:1.0\tii \n' > "$T/dq" ;;
esac
exit 0
W
chmod +x "$T/bin/apt-get" "$T/bin/dpkg" "$T/bin/dpkg-query" "$T/bin/pkcon"
# An update that brings a package not installed yet (every kernel update): the real dpkg-query then
# exits 1 and lists the others. The progress goes on, and at the end the state is idle and the
# result "done" -- it stayed "installing", and the restart notice never came (i1816).
# Mutant SG_MUTANT=INSTALL_NEW_PACKAGE_STOPS.
cat > "$T/bin/dpkg-query" <<'W'
#!/bin/sh
case "$*" in *Status-Abbrev*) cat "$T/dq"; [ "$(grep -c . "$T/dq")" = 2 ] || exit 1 ;; esac
W
cat > "$T/bin/pkcon" <<'W'
#!/bin/sh
case "$*" in
*" update"*|update)
    sleep 1.5; printf 'beta\t2:1.0\tiU \n' > "$T/dq"; sleep 1.7
    cp "$SG_UPDATE_STATE/install" "$T/mid-install" 2>/dev/null
    printf 'alpha\t1.0\tii \nbeta\t2:1.0\tii \n' > "$T/dq" ;;
esac
exit 0
W
for mutant in "" INSTALL_NEW_PACKAGE_STOPS; do
    rm -rf "$T/state" "$T/mid-install" "$T/reboot-required"; mkdir -p "$T/state"
    printf 'beta\t2:0.9\tii \n' > "$T/dq"
    T="$T" SG_REBOOT_REQUIRED="$T/reboot-required" SG_MUTANT="$mutant" sh "$HERE/bin/sg-update-prepare" --install-now >/dev/null 2>&1; rc=$?
    mid=$(cat "$T/mid-install" 2>/dev/null | tr '\n' ';'); st=$(cat "$T/state/state" 2>/dev/null); res=$(cat "$T/state/installed" 2>/dev/null)
    ok=0; [ $rc = 0 ] && [ "$mid" = "alpha wait;beta now;" ] && [ "$st" = idle ] && [ "$res" = done ] && ok=1
    if [ -z "$mutant" ]; then
        [ $ok = 1 ] && echo "PASS  install now with a package not installed yet (a new kernel): progress all through, then idle and done" \
            || { echo "FAIL  a new package: rc $rc, during '$mid', state '$st', result '$res'"; RC=1; }
    else
        [ $ok = 0 ] && echo "PASS  MUTANT $mutant is caught" || { echo "FAIL  MUTANT $mutant survives"; RC=1; }
    fi
done
cat > "$T/bin/dpkg-query" <<'W'
#!/bin/sh
case "$*" in *Status-Abbrev*) cat "$T/dq" ;; esac
W
cat > "$T/bin/pkcon" <<'W'
#!/bin/sh
case "$*" in
*" update"*|update)
    printf 'alpha\t1.0\tiU \nbeta\t2:0.9\tii \n' > "$T/dq"; sleep 2.2
    cp "$SG_UPDATE_STATE/install" "$T/mid-install" 2>/dev/null
    printf 'alpha\t1.0\tii \nbeta\t2:1.0\tii \n' > "$T/dq" ;;
esac
exit 0
W
for mutant in "" INSTALL_NO_PROGRESS; do
    rm -rf "$T/state" "$T/mid-install" "$T/reboot-required"; mkdir -p "$T/state"
    printf 'alpha\t0.9\tii \nbeta\t2:0.9\tii \n' > "$T/dq"
    T="$T" SG_REBOOT_REQUIRED="$T/reboot-required" SG_MUTANT="$mutant" sh "$HERE/bin/sg-update-prepare" --install-now >/dev/null 2>&1
    mid=$(cat "$T/mid-install" 2>/dev/null | tr '\n' ';'); end=$(cat "$T/state/install" 2>/dev/null | tr '\n' ';')
    ok=0; [ "$mid" = "alpha now;beta wait;" ] && [ "$end" = "alpha done;beta done;" ] && ok=1
    if [ -z "$mutant" ]; then
        [ $ok = 1 ] && echo "PASS  install now publishes each update's state: installing, waiting, then installed (GitHub #43)" \
            || { echo "FAIL  install progress: during '$mid', after '$end'"; RC=1; }
    else
        [ $ok = 0 ] && echo "PASS  MUTANT $mutant is caught" || { echo "FAIL  MUTANT $mutant survives"; RC=1; }
    fi
done
exit $RC
