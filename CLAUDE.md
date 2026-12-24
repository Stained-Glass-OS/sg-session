# sg-session — session glue

Brings up a Stained Glass desktop session: a compositor hosting Wine's
`explorer` as the shell, against a **system-wide** Wine prefix rather than a
per-user one.

Project brief: [`stained-glass/docs/BRIEF.md`](https://github.com/Stained-Glass-OS/stained-glass/blob/main/docs/BRIEF.md).

## Trademark: we never call ourselves Windows

"Windows" is Microsoft's trademark; no user-visible text of ours uses it as
our product's or a feature's name. `make lint` runs `tools/trademark-check.py`
(the same checker as sg-shell's and wine-sg's) over the greeter, Setup, the
OOBE and the tools: string literals in C, the Python and shell tools'
messages (not comments, docstrings or test/). Paths, dotted identifiers and
the `.reg` header pass; other exceptions are in `tools/trademark-allow.txt`,
each with its reason (describing compatibility, or Setup naming Microsoft's
operating system already on the disk).

## Build, test, gate

```sh
make lint    # sh -n + shellcheck on every script
make test    # lint, then the real session gate (below)
make deb     # build the .deb
make install DESTDIR=... PREFIX=/usr
```

`make test` is the gate. It stands up a **complete headless session on this
machine** — wlroots headless backend, XWayland, a scratch Wine prefix, Wine
explorer as the shell — and runs `sg-session-check` against it. No VM and no
root required, so it runs in CI and on a developer box the same way.

It exits 77 (skip) if `cage`, `Xwayland`, `wine` or `xwininfo` is missing.

This is deliberately the same check the `sg-image` boot gate runs inside the
guest. **If `make test` passes here and the image boot gate fails, the fault is
in the image, not in this repo.** That split is the main reason this gate exists
separately.

## What the pieces are

| File | Role |
|---|---|
| `bin/sg-session-start` | session entry point; greetd exec's this |
| `bin/sg-prefix-init` | builds the system prefix, or unpacks the one the image baked (`/usr/lib/stained-glass/prefix-seed.tar.zst`); idempotent, stamp-guarded |
| `bin/sg-session-check` | **the Phase 0 gate**: is a Windows shell really running? |
| `bin/sg-multiuser-check` | **the S2 gate**: expected red until S2 lands |
| `lib/sg-common.sh` | shared paths and the Wine environment, in one place |
| `lib/sg-run-explorer` | runs inside the compositor; starts explorer |
| `config/greetd-config.toml` | autologin placeholder for `sg-greeter` |
| `bin/sg-install-apps` | installs PowerShell 7 and Python into the prefix (see below) |
| `bin/sg-apps-check` | **the bundled-apps gate** |
| `bin/sg-update-prepare` | downloads updates for the next reboot to install (see below) |
| `bin/sg-wineserver` | **the machine-level wineserver**: the Windows system itself |
| `bin/sg-services-start` | starts the SCM inside it, as SYSTEM |
| `systemd/sg-prefix-init.service` | first-boot fallback if the image didn't bake a prefix |
| `systemd/sg-wineserver.service` | runs the machine-level server before greetd |
| `bin/sg-install` | installs the live system onto a disk (see below) |
| `power/sg-screensaverd` | the session's `org.freedesktop.ScreenSaver` service (D-Bus activated): Inhibit holds the compositor's idle off (INHIBIT on its control socket), so the screen and sleep timers wait -- for Linux programs and Wine's power requests; `test/screensaver-test.sh` |
| `setup/` | Setup: the wizard, its bridge, and `sg-installd`; the first-run setup (OOBE): `sg-oobe`, `sg-oobed` |
| `bin/sg-netctl` | network settings: the CLI, sg-netd, and the bridge for Windows programs (see below) |
| `bin/sg-firewall` | Stained Glass Firewall: the daemon (sg-firewall.service), its nftables table, its commands (see below) |
| `bin/sg-wam-msal`, `bin/sg-wam-redirect` | Office's work-account sign-in: the program wine-sg's Web Account Manager runs, and the browser's handler for its final redirect (see below) |
| `bin/sg-settingsctl` | Settings' native half: sound, Bluetooth, display modes, night light, idle timers, pending updates (see below) |
| `bin/sg-sysinfo` | the administrative tools' Linux side: devices, disks, units, the journal, accounts, shares (see below) |
| `bin/sg-pdf` | SG PDF's Linux half: MuPDF renders, reports and edits (text, pictures, comments, forms, redaction, pages, security, export) over the program's bridge (see below) |
| `speech/sg-dictate`, `speech/sgspeech.py` | voice typing's engine, its bridge, and sg-speechd, the model download (see below) |

Paths default to `/var/lib/stained-glass` and are overridable via `SG_*`
environment variables — `SG_LIB`, `SG_BIN`, `SG_ROOT`, `SG_PREFIX`, `SG_STATE`,
`SG_LOG_DIR`. That overridability exists so the gate can run against a staged
tree; keep it working.

## The machine-level wineserver

`sg-wineserver.service` runs a persistent wineserver as root, before `greetd`,
and `sg-services-start` starts `services.exe` inside it. That is what makes a
Windows service exist from boot, survive every logout, and be visible to every
logged-in user through one SCM — none of which a session-scoped server can do.
It is debt item `D5`, and the hardest clause of the S2 gate.

**It runs unprivileged**, as `sgsystem` — the account that owns the prefix,
which `wine-sg` therefore maps to the SYSTEM SID. It is deliberately not root.

Hosting the Windows system needs no Unix root, including for driver work:

- `winebus.sys` reaches devices through **udev**, not privileged syscalls
- `winedevice` has no uid or capability checks
- printing goes through **CUPS**, which is a socket and a group

Driver install needs two things, and neither is root. **Permission to touch the
device** comes from `udev/70-stained-glass-devices.rules` plus `sgsystem`'s
membership of `lp`, `scanner`, `plugdev` and `dialout`. **NT administrator**, to
write HKLM, comes from `wine-sg` reading who owns the prefix.

Running it as root would put a root process on a socket every desktop user can
reach and buy no capability an ordinary account lacks.

## Scanners, and other USB devices a Windows driver drives

Two paths, and `wine-sg` has both:

- **`sane.ds`** — Wine's TWAIN data source over SANE. Present only because
  `wine-sg` builds `--with-sane`; **Debian's Wine is `--without-sane` and cannot
  do TWAIN at all**, which would be a baffling thing to discover in the middle
  of S3.
- **`wineusb.sys`** — raw USB, for a real Windows vendor driver talking to the
  device itself. This is the one S3 is actually about.

Both need the device readable and writable by the `sgwine` group, which is what
the udev rules do. There is deliberately **no blanket "all USB to sgwine"
rule** — that would hand every desktop user raw access to every USB device on
the machine. A device the class rules do not match gets its own line; the rules
file shows the form.

## The machine's server must own the prefix

Any Wine command run before `sg-wineserver` starts (sg-prefix-init's, at
boot) runs on a transient server of its own. It used to exit when idle, but
auto-start services -- Microsoft Edge installs three -- keep it alive, and the
machine's server then found the prefix taken, exited with status 2, and the
greeter ended up on the transient one. sg-prefix-init now stops its server on
exit (a trap; its `wineserver -w` is bounded, since services never exit), and
sg-wineserver stops any server holding the prefix before it starts. **The
tell:** `sg-wineserver.service: Main process exited, status=2` at boot, and a
second `wineserver` without `-p -f` in `pgrep -a wineserver`.

**The second way into the same trap (release next15):** the unit is
`Type=exec`, so `ExecStartPost=sg-services-start` starts while sg-wineserver's
script is still stopping and waiting out an old server, before it execs the
machine's own; sg-services-start's first `wine reg` then started a transient
server, the machine's exited 2, the failed unit's stop waited out its timeout on
the services' processes, and the restart ~35 s later cut off the first-run setup,
which had connected meanwhile (zombie main thread, a reader thread in
`pipe_read`). sg-services-start now runs no Wine command until `$MAINPID` holds
the prefix's server lock and the socket exists (bounded, `SG_SERVER_WAIT`,
default 120 s; it gives up at once, with a log line, if the main process ends),
and the stop timeout is 15 s. Gate: `test/wineserver-race-test.sh` (`make
test-wineserver-start`, in `make test`; a main process slow to become the
server; mutant NOWAIT).

## The shared system prefix

`sg-prefix-init` marks the prefix with `.sg-system-prefix`, which puts `wine-sg`
into shared mode: one wineserver for several Unix users, a SID and an HKCU hive
each. On a stock Wine the marker is simply ignored, so this repo still works
against a distribution Wine — without the sharing.

**`SG_WINE_GROUP` (default `sgwine`) is the access policy.** `wine-sg` decides
who may connect to a shared wineserver by membership of the group owning its
directory, which it takes from the prefix. Adding a Unix user to that group is
how you give them a Windows session; there is no separate policy file.

`sg-prefix-init` also creates `HKLM\Software\Policies` as the prefix owner, so
it carries an administrator-owned descriptor. That is deliberately *policy*
rather than Wine behaviour: which branches a machine protects is the operating
system's business, the same way Windows ships those ACLs in its image.

Set `SG_SYSTEM_PREFIX=0` to build an ordinary single-user prefix instead.

**The image bakes the prefix (QA B4).** sg-image's `mkosi.postinst.chroot`
runs `sg-prefix-init` at build time (as root: the unprivileged build maps only
uid 0), strips what is root's or machine-specific (`drive_c/users/root`,
`user-0.reg`, root's ProfileList entry, `MachineGuid`, which advapi32 then
creates per machine) and packs it into
`/usr/lib/stained-glass/prefix-seed.tar.zst`. `sg-prefix-init` unpacks that
into an *empty* prefix before its stamp check (as sgsystem, `--no-same-owner`),
then does the every-boot work as for any initialised prefix. Building a prefix
took 77 s of every live boot (the live prefix is a tmpfs) and of an installed
machine's first; unpacking takes seconds. No seed (a distribution install, or
`SG_PREFIX_SEED=/nonexistent`) means the old full build.

## Things that will bite you

- **Wine's driver must be pinned.** Wine prefers `winewayland` whenever a
  Wayland socket is present, and cage always provides one. Without the explicit
  `HKCU\Software\Wine\Drivers\Graphics = x11`, the x11 path silently becomes the
  wayland path, and the virtual desktop — and therefore the taskbar — vanishes.
  See ADR 0003.
- **The desktop is sized to the output.** `sg-run-explorer` measures the X root
  window, which is the compositor's output, and runs `/desktop=shell,WxH` at
  that size. A fixed default would leave a larger screen unfilled, or ask for a
  mode the output cannot show. `SG_DESKTOP_AUTO=0` keeps `SG_DESKTOP_W`x`_H`.
  Wine clamps a larger request to the output anyway.
- **The machine's Windows system never uses a display.** `sg-prefix-init`,
  `sg-wineserver` and `sg-services-start` unset `DISPLAY`/`WAYLAND_DISPLAY`.
  Whatever screen they were started from (a build host, a developer's desktop)
  must not be recorded as the machine's monitor.
- **`SG_TEST_HOLD`** runs a command against the live gate session after the
  result is taken, e.g. `wine reg query ...`. Note that reg.exe itself runs a
  display update and can perturb display state.
- **The window checks are x11-only,** because cage exposes no toplevel
  enumeration protocol. `sg-session-check` fails loudly rather than skipping if
  pointed at the wayland path. That is intentional.
- **The gate runs the machine-level wineserver too**, because the image does.
  It did not until a bug that needs *two* explorers in one prefix passed here
  and failed in the guest, costing several 25-minute image rebuilds.
  `SG_TEST_MACHINE_SERVER=0` turns it off to isolate a session-only fault.
- **Session 0 must not have a shell.** `sg-wineserver` and `sg-services-start`
  set `SG_WINSTATION=__wineservice_winstation\Default`; `sg-run-explorer`
  unsets it, because the interactive shell belongs on `WinSta0`. See wine-sg
  patch 0007. **Do not detect the shell or a leak by command line.** On the
  image, the process owning the healthy "shell" desktop has been seen with the
  command line `explorer.exe /desktop` and no `/desktop=shell,WxH` process
  alive; under stock Wine both are present. Why is not yet established — but a
  `pgrep` for `/desktop=shell` flaked the boot gate. `sg-session-check` proves
  the shell by its `shell - Wine Desktop` window and guards the leak by
  ownership: no `explorer.exe` may run as `$SG_SYSTEM_USER`.
- **`\\` in a POSIX single-quoted string is two backslashes.** Writing
  `'...\\Default'` produced a desktop named `\Default`, which cannot be
  created, and Wine answered by starting an explorer that did the same thing
  again. Wine now refuses to start a shell for session 0, but the quoting is
  still worth getting right.
- **Scripts are POSIX `sh`, not bash.** They run early, before anything is
  guaranteed present. `make lint` enforces it.
- **`SG_*` variables must be exported** — the session crosses a process boundary
  from `sg-session-start` into `sg-run-explorer` under cage.

## The default user profile

`sg-prefix-init` copies the freshly initialised hive over `userdef.reg`, making
it a real Default User profile.

**Why a second user was short-changed.** `wineboot` applies `wine.inf`'s HKCU
sections to whoever runs it, then stamps `.update-timestamp` in the *prefix*.
The prefix is shared and the hives are not, so every later user's wineboot sees
an up-to-date prefix and skips the per-user install entirely. They were not
seeded badly — they were skipped by design. Before this, the first user had 52
keys and everyone after had 16, and the missing ones were Shell Folders, User
Shell Folders, Internet Settings and the rest of the profile.

Windows fills Default User once at install time; Wine has the same slot
(`\Registry\User\.Default`, stored as `userdef.reg`) and never fills it. Since
`wine-sg` patch 0006 seeds each new hive from that file, filling the template
fixes every future user at the source rather than repairing each copy.

The copy is safe because all the hive files are the same format — server saves
of a user branch — and it is taken immediately after `wineboot --init`, before
anyone has personalised anything. Volatile keys are never written to disk, so
nothing user-specific comes with it. It must stay **after** the `wineserver -w`
that follows `wineboot`, or the hive on disk is incomplete.

Check it with `grep -c '^\[' userdef.reg`: 52-ish means a real profile, 16
means the stub.

**The template must name no one's profile** (debt D15). Wine writes the
owner's -- SYSTEM's -- profile path into the hive as absolute strings, so a
plain copy gave every user SYSTEM's TEMP and Shell Folders, which since ADR
0013 they cannot even write. `sg-prefix-init` therefore rewrites
`C:\users\<owner>` to `%USERPROFILE%` (REG_EXPAND_SZ) and drops the cached
Shell Folders and Volatile Environment. That relies on wine-sg 0018, which
defines `USERPROFILE` before `HKCU\Environment` is expanded. (Also: the
"Volatile keys are never written to disk" above is not true of Volatile
Environment, which is why it is dropped explicitly.)

**The profile directory comes from `sg-profile-create`** -- Windows' profile
service. `pam_exec` runs it as root at every session open (registered through
`pam-auth-update`, `config/pam-configs/stained-glass-profile`, so greetd, ssh
and anything else using `common-session` get it). It creates
`C:\users\<name>` owned by the user, 0700, for members of `sgwine`, then the
standard folders -- **as the user, with `runuser`**: root walking a tree the
user owns can be steered with a symlink. A user cannot do this themselves:
`C:\users` is SYSTEM's. Without it, `%TEMP%` does not exist, csc fails, and
PowerShell falls into ConstrainedLanguage mode (it probes `%TEMP%` for
AppLocker).

It also plants the **Send to** items Windows' Default profile has, as empty
files whose extension says what they do (wine-sg 0156 reads them):
`Compressed (zipped) Folder.ZFSendToTarget` (sg-shell's zip reg gives that
type a `sendto` command), `Desktop (create shortcut).DeskLink`,
`Documents.mydocs` -- **once per profile** (marker
`AppData\Local\Stained Glass\sendto-defaults`), so a profile made before
gets them at its next login and an item the user deleted stays deleted. Gate:
`make test-profile` (root; a second account, default `sgconf`).

## The per-user process agent (sg-procagent)

`sg-procagent` (native C, `procagent/`) runs **as each session user**, launched
by `sg-session-start`. The machine-level wineserver runs as SYSTEM and the
kernel refuses it `ptrace`/`tgkill`/`sched_setaffinity` on an ordinary user's
processes, so the server **delegates** those to this agent (wine-sg patch
0021, ADR 0014): cross-process `ReadProcessMemory`/`WriteProcessMemory`,
`DebugActiveProcess` (PEB write), async-APC thread signals, thread affinity.
The agent performs them on its own user's processes, where the kernel allows
it — it gains **no** privilege.

- It binds `<prefix>/.sg-procagent.<uid>` (0660, group = the prefix group, so
  the SYSTEM-account server can reach it and nothing wider) and serves the
  wireserver's requests. The wire protocol must match `server/ptrace.c` in
  wine-sg (see that repo's CLAUDE.md); if you change one, change both.
- It touches only its own uid's processes (kernel-enforced), so a compromised
  server gains nothing by asking it to.
- Gate: `sg-procagent-check` runs `sg-procmem-probe.exe` and is mutant-proven —
  cross-process memory succeeds with the agent, is refused without it. In the
  image, `make procagent-test`. The gate starts and stops its own agent because
  it runs outside a graphical session.

## Token gate

`sg-token-check` (root, in the image: `make token-test` in sg-image) runs
`sg-token-probe.exe` and its `requireAdministrator` twin as the ordinary user
and as SYSTEM: every attempt to obtain an administrator's token must be denied
to the user (debt D17, wine-sg 0019) and granted to SYSTEM, which proves the
probe can tell.

## Lock-screen isolation (the security gate)

`sg-keylog-adversary` is a keylogger, and `sg-lock-security-check` is the gate
that must defeat it. Together they hold [ADR 0009](https://github.com/Stained-Glass-OS/stained-glass/blob/main/docs/decisions/0009-credential-ui-security-model.md)
to account: a program in the user's session must not observe what is typed into
the lock screen.

**The adversary is a test fixture and is never installed.** `make security`
builds it under `build/`; `install` deliberately omits it. Shipping a keylogger
in the image would be indefensible.

Two findings from running it, both of which changed the design:

- **Freezing the user session is not sufficient on its own.** A frozen
  `GetAsyncKeyState` poller recovers the *distinct characters* of anything typed
  while it was frozen, on its first poll after thaw — the "pressed since last
  call" bits accumulate and are not cleared by the freeze. Proven, not
  supposed. The load-bearing defense is therefore #3 below, not the freeze.
- **Cross-display isolation holds.** A secret typed into a separate display
  server never reached an adversary on the user's display. This is the property
  the compositor must provide: lock input goes to the lock surface's display,
  never the user session's, so there is nothing to accumulate.

The gate models this with two display servers and a distinct-character analysis
(order and repeats are lost to `GetAsyncKeyState`, so a secret "leaks" if any
character unique to it appears). It has a teeth check first — the adversary must
capture what is typed on its *own* display — because a gate that can catch
nothing proves nothing.

**`make test-security` is green, and has been seen to fail.** A mutant that
sends the lock secret to the user's display fails with the leaked characters
named, so the pass means something. Adding a case that runs the adversary as a
capture/inject client is open work until `sg-compositor` exists.

Three things that made this gate report nonsense before it worked:

- **Its cleanup used `pkill -f notepad.exe`**, which matches every process on
  the machine whose command line contains that string — including the shell
  that launched the gate, so it killed its own caller and "printed nothing",
  and in the field it would kill a user's real Notepad. Cleanup is
  `wineserver -k` on the test prefix and nothing else.
- **The adversary writes `\r\n`**, being a Windows program in text mode, so a
  `$`-anchored grep matched nothing and every capture read as empty — which is
  indistinguishable from "the adversary caught nothing". Strip `\r` first.
- **Fixed sleeps lose races with Wine's input processing** under load. The
  gate waits until the control secret is *seen* captured before running the
  real test.

Remote access ([ADR 0010](https://github.com/Stained-Glass-OS/stained-glass/blob/main/docs/decisions/0010-remote-access-and-the-lock-screen.md))
funnels both console-shadow and pre-authenticated RDP through the same bridge,
so the credential always terminates at PAM. That is future work; the design is
recorded.

## The lock screen

`sg-lockd` (a machine-session service) WATCHes sg-compositor's control socket.
When the machine locks — Win+L, Ctrl+Alt+Del, `LockWorkStation()`, idle — it
runs `lib/sg-lock-ui`, which starts **its own X server** on the compositor's
privileged socket and the Windows-style greeter on it in lock mode
(`sg-greeter.exe /lock <user>`). What the greeter collects goes to PAM
(service `stained-glass-lock`) through a root monitor, as in `sg-rdp-authd`;
only a PAM yes sends `UNLOCK`.

- **Whose password** comes from `SO_PEERCRED` on the connection to the
  compositor, which runs as the session user — the kernel's word.
- **A lock UI that dies leaves the machine locked**: the compositor shows only
  privileged clients, so the screen is blank, and `sg-lockd` restarts the UI
  (with a 1s backoff, never a tight loop).
- **The lock screen's X server is separate from the session's on purpose.**
  While locked, the compositor routes input only to it, so the session's X
  server receives nothing for a keylogger in it to see (ADR 0009).

**`make test-lock`** runs it end to end, with keys injected over the privileged
virtual keyboard the way remote access types: teeth first, then Win+L locks,
the lock screen appears, a wrong password is refused, the right one unlocks and
the UI goes away — and not one key typed at the lock screen reaches the user
session. PAM is real, under `pam_wrapper`.

**Keys held when the screen appears are not typing.** The L of Win+L is
often still down when the lock screen comes up (later still with pixman
rendering), and its auto-repeat filled the password box and lifted the
curtain -- then "The password is incorrect". As on Windows, the greeter
ignores a key that was down before it appeared (`GetAsyncKeyState` at
start, or a first message that is already a repeat, lParam bit 30) until it
is released. `make test-lock` locks with Win+L's L held 4 s across the lock
(`sg-vkbd -D l ... -s 4 -U l`) and requires the first password to unlock,
then re-locks for the refusal checks; the old greeter fails it (sg-lockd
refuses the "lll..." password, and the curtain is gone).

**The greeter reads its pipe on a thread.** It used to poll with
`PeekNamedPipe`, which fails with `ERROR_NOT_SUPPORTED` on a Unix pipe
inherited through Wine — so the real greeter never read a byte from the bridge,
at the login screen either. The login-screen gate missed it because it stood a
shell script in for the greeter; `make test-lock` drives the real one.

### The lock screen's picture and clock

Windows 10's lock screen: the picture chosen in Settings > Personalization >
Lock screen fills the screen with the time and date at the bottom left (the
"curtain"); a key, a click or the wheel lifts it to the sign-in pane -- the
same picture shrunk to 1/24 and grown back, dimmed (a cheap acrylic), with
the account's initial in an accent circle, or the plain blue when "Show lock
screen background picture on the sign-in screen" is off. The login screen
has the curtain too, over the system's picture
(`/usr/share/stained-glass/wallpapers/stained-glass.jpg`,
`SG_LOCK_DEFAULT_PICTURE`); `SG_GREETER_CURTAIN=0` turns it off.

- **The key that lifts the curtain is not lost**: it goes on to the box that
  now has the focus (Enter, Escape and Space only lift it). Every gate and
  remote-support tool that just starts typing keeps working -- sg-image's
  login typing ("x", BackSpace, the name) and `make test-lock` unchanged.
- **The machine account draws the lock screen and must not read the user's
  files or a path the user names.** Settings publishes the choice as the
  user (`sg-settingsctl lockscreen picture FILE|default`, `lockscreen signin
  yes|no`) into `/var/lib/stained-glass/lockscreen` (tmpfiles, 1733: anyone
  may create, nobody may list or replace another's file): `<user>` the
  picture (JPEG/PNG/BMP/GIF by magic, at most 32 MB, mode 0644) and
  `<user>.signin`. At every lock, sg-lockd opens `<user>` with `O_NOFOLLOW`,
  requires a regular file owned by the session's uid, at most 32 MB, a
  picture's magic, and copies it **from that descriptor** into a private
  `mkstemp` file (`SG_LOCK_PICTURE` for the UI, deleted when the UI stops).
  Anything else -- a symlink, a planted file owned by someone else, a
  non-picture -- is ignored and the system's picture shows. A user who
  plants a file under another's name only costs that user their picture
  (they fall back to the default). The published pictures are readable by
  other local users (sgwine traverses `/var/lib/stained-glass`), like a
  wallpaper would be.
- **The greeter decodes with WIC** (`\\?\unix\` path, 32bpp BGR) and scales
  it itself: an area average when shrinking, bilinear when growing, "Fill"
  cropping. Statics over the picture erase with a pattern brush of the
  blurred picture aligned to the control, so the old warning about
  transparent statics still holds.
- **Gate: `make test-lockpic`** (`test/lockpic-e2e.sh`, Xvfb, its own
  prefix): sg-settingsctl refuses a non-picture and publishes a picture and
  the switch as the user's own files; `sg-lockd --stage-picture USER` (the
  service's staging, as a hook) stages it, refuses a symlink and a published
  non-picture; the real greeter shows the picture's colours with the clock's
  white at the bottom left and no form; typing "alice" + Enter lifts it and
  arrives whole ("USER alice"), over the dimmed picture with the clock gone;
  ShowOnSignIn off gives the plain colour (a JPEG); lock mode's account
  circle (a BMP); no picture: plain colour with the clock. Mutants: a
  greeter ignoring the picture (`-DSG_MUTANT_NOPIC`, 6 fails), the old
  greeter (9), one that eats the lifting key ("USER lice"), an sg-lockd
  without `O_NOFOLLOW`/owner check -- each red (`SG_GREETER=`, `SG_LOCKD=`).
  **`make test-lock`** now also publishes a picture, requires it staged while
  locked, reads the lock X server's pixels (`xwd -root`), and requires the
  staged copy gone after unlocking. Its first run on a fresh prefix can miss
  the 60 s window for the lock screen (Wine's first start); run it again.
- **Not yet:** the curtain does not come back after a minute idle, no
  slide-up animation, no Windows Spotlight, no notifications on the curtain;
  a picture chosen before this existed is not published until chosen again.

## A keyboard before sign-in: Ease of Access (greeter/sg-ease.h)

A computer without a keyboard (a Surface without its Type Cover) must sign
in, unlock, approve a consent prompt and run Setup. The login and lock
screens (`sg-greeter`), the consent prompt asking for credentials
(`sg-consent`), Setup and the first-run setup have an **Ease of Access
button** beside the power button; its menu turns sg-shell's On-Screen
Keyboard (`sg-osk64.exe`) and touch keyboard (`sg-touchkbd64.exe`) on and
off, and the touch keyboard runs from the start (`/background`) to show
itself when a text box is touched with no keyboard attached. The keyboards
are started from the screen itself: in its own Wine, its own X server (the
lock screen's and the consent prompt's private ones) and its own desktop
(the consent prompt makes one), so their key presses reach that screen
only; they log nothing, use no clipboard, and a job object
(KILL_ON_JOB_CLOSE) ends them with the screen. `SG_SHELL_DIR` (Unix path,
default `/usr/libexec/stained-glass/shell`); without sg-shell, no button.
Gate: `test/greeter-ease-test.sh` (mutants `NO_EASE`, `EASE_OUTLIVES`).

`sg-xtype` (`greeter/sg-xtype.c`, installed in libexec): the touch
keyboard's keys for a Linux program's window, through XTEST on `DISPLAY`
(`u:XXXX`, `k:KeysymName`, `ctrl+`); a character the layout lacks through a
spare key code, mapped back after. Gate: `test/xtype-test.sh`.

## Run as administrator: the consent prompt

`sg-brokerd` (ADR 0012) asks on the **secure surface**. It finds the
requester's compositor (`<seat>/<uid>/control.sock`, and it must be served by
that uid according to `SO_PEERCRED`), sends `SECURE`, and runs `lib/sg-consent-ui`: its own
X server on the privileged socket and `sg-consent64.exe` on it. An
administrator gets Yes/No. Anyone else must give an administrator's name and
password; the root monitor checks the password with PAM (`stained-glass-elevate`)
and the broker checks membership of `sg-admins`. Three wrong tries, a closed
prompt or 120s of silence all deny, and so does everything else. `RELEASE`
follows in every case. In SECURE mode the compositor tells watchers `secure`,
not `locked`, so `sg-lockd` puts no lock screen over the prompt.

**`make test-consent`** runs the whole thing with PAM under `pam_wrapper`. It
checks that Escape declines, that Yes allows, that there is no prompt over a
locked machine, that a standard user's own password is refused, that a wrong
administrator password is refused and the right one accepted, and that no key
typed at a prompt reaches the session. It fails when the broker skips the
administrator check, and when it skips `SECURE`.

Things that bit:

- **Drive Wine prompts with `build/sg-vkbd`, not `wtype`.** wtype makes up a
  keymap per call and puts its first key on keycode 9. Until Wine notices the
  keymap change it reads that key as **Escape**. The first key of each call
  declined the prompt. That included the "warm-up" key, and an Escape test that
  "passed" did so by accident. sg-vkbd uploads the ordinary evdev/us keymap,
  so there is no change to race. `lock-e2e.sh` uses it too.
- **The prompt acts on key release, and only for a key whose press it saw.**
  It has no bare-letter shortcuts, only Alt+Y and Alt+N. Focus starts on No. A
  stray key must never answer an elevation prompt.
- **A control client that hangs up early used to kill the compositor**
  (SIGPIPE on the reply). This is fixed in sg-compositor. The broker still
  sends `STATUS` on its probe connection rather than connecting bare.

## polkit: the session's agent (sg-polkit-agent)

Linux programs that want root ask polkit (pkexec: GParted, Timeshift; udisks,
NetworkManager for what our rules do not already allow), and polkit asks the
session's authentication agent. `sg-polkit-agent` (broker/, GIO only) runs as
the user from sg-session-start and registers for `$XDG_SESSION_ID` (polkit
refuses an agent for a session the caller is not in). Its BeginAuthentication
goes to sg-brokerd as a request with cwd `@polkit` and POLKIT_COOKIE,
POLKIT_ACTION, POLKIT_IDENTITIES (the unix-user uids polkit would accept --
polkitd expands admin groups); the program shown is pkexec's `program`
detail or the path quoted in its message. The broker runs the same consent
(admin Yes/No, else an administrator's credentials); the one who consented
must be in the identity list. Then the **root monitor** answers polkitd
(`AuthenticationAgentResponse2`, root only) through `sg-polkit-respond` --
only for an administrator identity, and never for an agent of root's or of the
SYSTEM account's. SYSTEM could already reach root (sg-admind adds
administrators), so this widens nothing. The agent's reply comes after
polkitd has the answer. Gate: `make test-polkit` (private bus, stand-in
polkitd in test/polkit-fixture.c). Testing in the VM from ssh: the agent and
pkexec must be in the graphical session -- move a shell into
`/sys/fs/cgroup/user.slice/user-1000.slice/session-N.scope/cgroup.procs`
first. The monitor ignored SIGCHLD (inherited from the broker), so waitpid
failed: it now restores the default.

## Elevated programs' displays: sg-elevated-run (B56)

**Status (2026-09-26): shipped (0.1.0-40). sg-image `make elevated-test` passes 13/13 in a VM; `make test` and `make test-consent` pass.**

After consent the broker does not run the program itself: it execs
**`sg-elevated-run --control <the requester's control.sock> --uid <requester>
-- PROGRAM...`** (as SYSTEM; `SG_ELEVATED_RUN` overrides the path). An
elevated program on the session's X server could be typed into (XTEST,
XSendEvent) or read (XGetImage) by any program in the session -- UIPI's
hole -- and SYSTEM could not even connect to it ("Authorization required",
so the launch hung). So it gets an X server of its own:

- a random MIT-MAGIC-COOKIE-1 (FamilyWild) in a 0700 `/tmp/sg-elevated-*`
  directory; `Xwayland -rootless -wm FD -displayfd FD -auth COOKIE -nolisten
  tcp`, as SYSTEM, with `WAYLAND_SOCKET` one end of a socketpair;
- `ELEVATED` + the other ends (Wayland, window manager, readiness pipe) to
  the requester's compositor, which it checks is served by `--uid`
  (SO_PEERCRED): sg-compositor becomes the X server's window manager and
  composites its windows into the desktop (sg-compositor's CLAUDE.md);
- the program with `DISPLAY`, `XAUTHORITY` and **`SG_WINSTATION=WinSta0\
  sg-elevated-<display>`**: a Wine desktop of its own, so the desktop process
  Wine starts for it (explorer, root mode -- SYSTEM's HKCU has no
  `Explorer\Desktop`) lives on this display and ends with it; children
  inherit the desktop. SYSTEM's HKCU gets `X11 Driver\Decorated=N`
  (sg-prefix-init) so Wine draws its own title bars;
- it is the **subreaper**: the display stays while the program or anything
  it started (Wine double-forks) runs, then Xwayland is stopped and the
  cookie removed. Exit status: the program's, 125 if the display could not
  be made -- the program is then not run: **never falls back to the
  session's display**.

The broker passes the elevated program only `WINEPREFIX` from the requester
(no DISPLAY, WAYLAND_DISPLAY, XAUTHORITY or runtime directory); in test mode
(`SG_BROKER_TEST`, no compositor) it runs the program with no display.

**The consent prompt's and lock screen's X servers need a cookie too**
(`sg_x_cookie` in sg-common.sh, `-auth`). Measured: an Xwayland started
without `-auth` admits *every* local account -- any program in any session
could XTEST "Alt+Y" into a consent prompt, or poll a lock screen's key state
(the session's own Xwayland, started by wlroots with `-listenfd`, does get
`SI:localuser:<owner>`; a hand-started one does not). `make test-consent`
checks another account cannot connect to the prompt's display.

Gates: sg-compositor's `make test-elevated` (runs this helper as sgsystem
against a headless compositor, with a session adversary); sg-image's
`make elevated-test` (a real NSIS installer through consent in the VM).

## Installing: sg-install and Setup

`bin/sg-install` installs the running **live** system. The live system is the
stick booted through its `-live` boot entry (`systemd.volatile=overlay`, added
by sg-image's `mkosi.postoutput`): `/` is an overlay on a tmpfs, and the
stick's root partition underneath is mounted read-only. sg-install mounts that
partition read-only again and **copies its files** into a fresh btrfs on the
target (a file copy, so any partition big enough works and nothing else on
the disk moves) -- since 0.1.0-180 with the restore points' subvolumes (`@`
the system, homes, logs, caches, temporary files and the Windows programs'
prefix beside it; see "Restore points" below), root mounted by
`rootflags=subvol=@`. The copy is then made a machine of its own: an empty
machine-id, the chosen host name, ssh host keys generated on first boot, the
keyboard layout, the lab account `sguser` removed, and the owner created in
`sgwine`, `sg-admins` and `sudo`. Nothing from the live session reaches the
installed machine: the source is the pristine read-only root, and the Wine
prefix is built on its first boot.

**Where it installs** -- `--layout` lists every disk it may touch with its
partitions and unallocated space; `--new`, `--delete` and `--format` change
them (applied immediately, as in Windows Setup); the install goes to one of:

- `--free DISK:START:SECTORS` -- unallocated space, exactly as `--layout`
  reported it. On a disk with no EFI system partition, a 512 MB one is made
  there first and the kernels go in it; on a disk that has one (Windows'),
  **a 1 GB extended boot loader partition (XBOOTLDR) of our own** is made
  beside the root, and the kernels go there. gpt-auto mounts it at `/boot`
  and the ESP at `/efi`; systemd-boot in the ESP finds it on the same disk.
- `--target PARTITION` -- an existing partition, formatted. The disk must
  have an ESP (else the Windows message: unable to create or locate a system
  partition); the kernels go into it under `stained-glass/` (the entry
  token), so they cannot collide with another Linux's `debian/`.
- `--disk DISK` -- the whole disk, erased: a new GPT, then as `--free`.

**Booting beside another system.** The root is named on the kernel command
line (`root=PARTUUID=... rw`, also in `/etc/kernel/cmdline` with the entry
token in `/etc/kernel/entry-token`, so later kernels match). In a shared ESP,
`EFI/systemd/` is ours; the firmware fallback `EFI/BOOT/BOOTX64.EFI` is written
only where nothing is; `loader/loader.conf` only when absent or ours (`#
Stained Glass OS` first line) -- with `timeout 5` when a Windows boot manager
is there, so the menu shows (systemd-boot lists Windows itself). efibootmgr adds
"Stained Glass OS" first in the firmware boot order, as Windows Setup does.
Nothing else in the ESP, and no partition that was not chosen, is touched.

- **Where the live root is.** systemd 257 does not expose the lower layer at
  `/run/systemd/volatile-root` -- it is `/sysroot` in the initrd's namespace.
  sg-install takes the root-type partition on the ESP's disk (GPT
  auto-discovery, as at boot) and requires the kernel's ext4 state
  (`/proc/fs/ext4/<dev>/options`) not to be `rw`. One superblock, one state.
  The ESP is an automount: sg-install touches `/boot` and `/efi` before
  looking for it.
- **Refused:** the disk it runs from (any operation), MBR disks (UEFI
  installs to GPT, as Windows'), partitions in use, system/MSR/boot/recovery
  partitions as the root, a root under 10 GB, formatting a system partition.
- **The live overlay is small** (under 1 GB on a 4 GB machine) and the Wine
  prefix alone is ~650 MB: sg-image mounts a tmpfs of its own on
  `/var/lib/stained-glass` on live boots.
- **`SG_INSTALL_DISKS`** (tests only) replaces disk discovery with the given
  devices -- loop devices, for trying `--layout`/`--new`/`--delete` on
  scratch files. Never point it at a real disk.
- **`userdel -r` exits non-zero after removing an account** with no home or
  mail spool; sg-install checks that the account is gone instead.
- **After mkfs, `lsblk` is stale until udev re-probes**: sg-install triggers a
  `change` event, or Setup would show a just-formatted partition as empty.

**Setup** is the wizard around it, and looks like Windows Setup: language and
keyboard, Install now, license terms, installation type, account ("Who's going
to use this PC?"), "Where do you want to install Stained Glass OS?" (the
partitioner: Refresh, Delete, Format, New, with Windows-like warnings), Ready,
Installing (the step list and a progress bar under "1 Collecting information /
2 Installing"), then a 15-second restart countdown. Our own drawing: a
stained-glass backdrop, the four-pane mark, and its icon (`setup/make-icon.py`,
generated at build time into the exe's resources).

On a live boot `sg-login-ui` starts `sg-setup64.exe` full screen where the
login screen would be; it asks `sg-setup-bridge`, which asks `sg-installd` --
root, socket-activated, one instance per connection -- to run sg-install.
The socket (`/run/stained-glass-setup/installd.sock`, root:**sgsetup** 0660)
exists **only on a live boot** (`ConditionKernelCommandLine=`). Group
`sgsetup` is the login screen's account and the live session's. The wizard
decides nothing; sg-installd checks each request against sg-install's own
`--layout`, and sg-install validates everything again.

**The live session ("Try Stained Glass OS", the hybrid).** `sg-live.service`
(live boots only) runs `setup/sg-live-setup` before greetd: it creates the
account `live` -- no password, groups sgwine, sgsetup, sg-admins -- in the
volatile overlay, so it is never on the stick's root (sg-install refuses if it
ever is), and puts "Install Stained Glass OS" (`Z:\usr\libexec\stained-glass\sg-setup64.exe`)
on the all-users desktop and Start menu, as SYSTEM through `sg-mklnk.js`.
Setup's Try link sends `TRY`; the bridge writes `try` to `$SG_SETUP_RESULT`;
`sg-login-ui` then runs `sg-greet-bridge` with `SG_GREET_AUTOLOGIN=live`,
which asks greetd for that account's session with no greeter -- **only on a
live boot and only for `live`** (the login gate checks the refusal), and PAM
still decides (`nullok`). Logging out returns to Setup. The shortcut starts
sg-setup64.exe without a bridge; it then starts one itself
(`\\?\unix\usr\bin\systemd-cat -t sg-setup sg-setup-bridge "wine sg-setup64.exe --windowed"`),
which runs it again, windowed (`SG_SETUP_BRIDGED` tells them apart).
Windowed Setup whose framed window (800x568 client) does not fit
SPI_GETWORKAREA (an 800x600 screen less the taskbar, i0555) is laid out full
screen like the sign-in screen's -- foreground and filling the monitor, the
taskbar goes behind it (wine-sg 0597) -- but stays windowed in behaviour:
its own caption's Close, no Try, no Shut down / Ease buttons (`g_framed`
vs `g_windowed`). Gate `make test-setupfit` (test/setup-fit-gate.sh, 800x600
and 1280x800 shell desktops; host: inside netns-run.sh); mutant
`SG_MUTANT_SETUP_ALWAYS_FRAMED`.

- **Never put a socket under `/run/stained-glass`.** It is sg-wineserver's
  `RuntimeDirectory`: systemd chowned the installer's socket to sgsystem, and
  would delete it whenever that service stops. Setup's is in
  `/run/stained-glass-setup`; the install gate checks its owner and mode.
- **The wizard acts on Enter/Escape release, for a press seen on the same
  page**; "Ready to install" opens with focus on Back; destructive warnings
  open on Cancel. A key held on one page must never answer "erase this". It
  logs each page change (`sg-setup: page <name>`), the rows it selects
  (`sg-setup: selected Drive 0 Partition 2`) and layouts, journal tag
  `sg-setup`, which is what the gates wait on.
- **Gates:** `make test-setup` runs the real wizard, bridge and sg-installd on
  this machine under xvfb, with a stand-in sg-install that keeps a Windows-like
  layout: license acceptance, password mismatch, preselection, New, Delete
  through its warning, nothing else touched, Back on Ready, the arguments and
  password on stdin, restart, and Try (screenshots in
  `build/artifacts-setup/`). sg-image's `make install-test` runs two scenarios
  in QEMU: **blank** (Try -> the live desktop's session gate -> Setup from the
  desktop shortcut, windowed -> New on a blank disk -> install) and
  **dualboot** (a Windows-shaped disk; install into its unallocated space; the
  Windows boot manager, MSR and data partitions and their table entries
  byte-identical afterwards), each followed by the full boot gate on the
  installed disk alone.

## The first-run setup (OOBE): sg-oobe and sg-oobed

The installed machine's first boot shows Windows 10's out-of-box experience
**in the login screen's place, before anyone signs in** -- the choice made:
Windows' OOBE runs before any user session too, and here that keeps it off
any user's desktop (nothing of a session exists yet to be observed), reuses
Setup's proven shape (a Windows program the bridge feeds, a root service that
decides), and needs no autologin. sg-install writes
`/etc/stained-glass/oobe.pending` into the machine it installs; `sg-login-ui`
sees it and runs `sg-setup-bridge --oobe "wine sg-oobe64.exe"` in a
compositor; whatever happens it then exits, and greetd starts it again: the
login screen (with the keyboard just chosen), or the first-run setup again if
it did not finish. `SG_OOBE=0` skips it.

**It never keeps the machine from its login screen**: it is not shown
without its service's socket; if its window has not appeared within
`SG_OOBE_TIMEOUT` (300 s; the bridge touches `SG_OOBE_READY` on the
wizard's HELLO) it is stopped; after three runs that did not finish this
boot shows the login screen (a per-boot count in /tmp). The marker stays, so
the next boot offers it again. `test/oobe-fallback-test.sh` (in `make lint`,
stand-ins, no Wine): ready, hang, crash loop, no socket; the version without
these fails three of four.

Pages (`setup/sg-oobe.c`, our own drawing: a stained-glass backdrop, a card
with the page's picture and Basics / Network / Account / Services on the left,
the page on the right, purple buttons): **region** ("Let's start with region.
Is this right?", preselected from Setup's keyboard) -> **keyboard** (Setup's
layout preselected) -> **a second layout?** (Add layout / Skip; two layouts
switch with Windows logo key + Space, `grp:win_space_toggle`) -> **network**
(the wired adapter and Wi-Fi networks from sg-netctl, a key field for a
secured one, Connect; Next when online, "Skip for now" when not) ->
**account** (only when there is no administrator; Setup always makes one) ->
**privacy** (Location, Microphone -- voice typing --, Tailored experiences,
Advertising ID switches; diagnostic data is *none*, stated, not offered) ->
**a web browser** (Firefox, Firefox ESR, or none; offline: none, said so) ->
"Hi. We're setting things up" -> "All set." and it closes.

`setup/sg-oobed` (root, `sg-oobed.socket`, `/run/stained-glass-oobe/oobed.sock`,
root:**sgsetup** 0660 -- the login screen's account; `ConditionPathExists=` the
marker) answers `STATE`, `NETWORKS`, `CONNECT`+`KEY` (sg-netctl, the key on
its stdin), `ACCOUNT`+`PASSWORD` (refused when an administrator exists;
sg-install's name rules; useradd into sgwine/sg-admins/sudo, chpasswd on
stdin) and `FINISH`. It refuses everything once the marker is gone. FINISH
checks each value against a fixed list or pattern (locale `xx-YY`, a numeric
country, known layouts, 0/1 switches, an offered browser) before writing:

- `/etc/default/keyboard` (+ `/etc/vconsole.conf`). **Nothing read that file
  before**: the compositor's keymap came from nowhere, so Setup's keyboard
  choice never reached the desktop. `sg-common.sh` now exports
  `XKB_DEFAULT_LAYOUT/VARIANT/OPTIONS/MODEL` from it for every compositor
  (login screen, session, and so the lock screen too).
  A user's own layouts (Settings > Time & Language > Language: `sg-settingsctl
  keyboard set`, `~/.config/stained-glass/keyboard`) replace the machine's for
  their session (`sg_user_keyboard_env`, sg-session-start), as Windows keeps
  keyboards per user; the change also reaches the running compositor at once
  (KEYMAP on its control socket), no signing out.
- HKLM as SYSTEM (runuser sgsystem, `reg import`): the device's microphone
  and location ConsentStore switches, `Policies\Microsoft\Windows\DataCollection`
  `AllowTelemetry=0`.
- `/etc/stained-glass/oobe.conf`: the region (locale, country), layouts and
  their Windows ids, the per-user switches, a stamp. `lib/sg-oobe-user`
  (sg-run-explorer, before the shell) applies it to each user's HKCU once, at
  their first sign-in: `Control Panel\International` LocaleName and
  `Geo\Nation`/`Name`, `Keyboard Layout\Preload`, ConsentStore (and
  NonPackaged), AdvertisingInfo, Privacy; marked in `HKCU\Software\Stained
  Glass\OOBE\Applied`. **The format only sticks with wine-sg 0168**: Wine
  rewrote `International` to the Unix locale at every process start.
- The browser: `/var/lib/stained-glass/oobe-browser` and
  `sg-oobe-browser.service` (also at each boot while the request is there):
  `lib/sg-oobe-browser`, as SYSTEM, `winget install --scope machine` when
  the user has installed winget, else the publisher's own download link
  (Mozilla's, HTTPS only) run silently. Nothing is shipped in the image.

Keys as in Setup (Enter/Escape on release, for a press seen on the page); a
privacy switch turns with Space, Enter there accepts the page. It logs
`sg-oobe: page <name>`, `selected <row>`, `networks N online=yes|no`,
`toggle <switch> on|off`, `done` (journal tag `sg-oobe`), which the gates
wait on.

**Gates:** `make test-oobe` (`test/oobe-e2e.sh`, xvfb): the real wizard,
bridge and sg-oobed with stand-ins for sg-netctl, nmcli, the account tools,
systemctl and the HKLM import -- region preselection, United Kingdom, US +
German, a Wi-Fi key on sg-netctl's stdin only, no account page with an owner,
the switches, Firefox handed to the service, the marker gone and the window
closed; then no administrator and offline: skip, the account page, a
mismatch refused, the account's groups and password on stdin, no browser;
sg-oobed refusing after done and outside its lists. Screenshots in
`build/artifacts-oobe/`. Mutants seen red: the wizard ignoring `ACCOUNT no`,
sg-oobed without its done check, without the console keymap. sg-image's
`make install-test` walks it in QEMU after the installed disk's first boot
(`test/oobe-walk.sh`) and checks the owner's session got the region
(`en-GB`, dd/MM/yyyy, country 242), layouts and switches;
`SG_MUTANT_NO_OOBE=1` removes the marker before the restart and must fail.

## Third-party drivers: sg-drivers

`bin/sg-drivers` (root) is Windows Update's "optional drivers" / Ubuntu's
"additional drivers": what this PC needs from Debian's **non-free** archive
(sg-image's apt sources carry `main contrib non-free non-free-firmware`), and
installing it. **It is the interface for the Control Panel's future drivers
page** -- call it through the elevation broker, parse its lines:

| Command | Output |
|---|---|
| `sg-drivers --list` | `DEVICE <slot>\t<vendor:device>\t<what>\t<packages or ->\t<note>` per device that wants something |
| `sg-drivers --recommended` | the packages still to install, space separated, one line (empty: none) |
| `sg-drivers --install-recommended [--pending]` | installs them with apt (stderr: progress); exit 0 when done or nothing to do |
| `sg-drivers --status` | `STATUS pending|none`, then `INSTALLED <package>` lines |
| `sg-drivers --secure-boot-enroll [--root DIR]` | with Secure Boot on: `MOKPASSWORD <8 digits>` |

- **NVIDIA: Debian's `nvidia-detect` decides** (in the image; it carries
  Debian's per-driver ID lists and knows the release): `nvidia-driver` for
  Maxwell and newer, the Tesla series where it says so, and *nothing* for a
  card no trixie driver supports (Kepler and older -- 470/390 stopped at
  bookworm), which keeps nouveau. With a driver: `firmware-misc-nonfree`
  and `linux-image-amd64 linux-headers-amd64` (DKMS builds for the headers
  it has; the pair keeps kernel and headers in step), and
  `modprobe.blacklist=nouveau` on this root's boot entries and
  `/etc/kernel/cmdline` (Debian's package blacklists it in modprobe.d; an
  initrd built before it would not). Without the driver nouveau is untouched.
- **Firmware by vendor**: AMD graphics `firmware-amd-graphics`, Intel
  graphics `firmware-intel-graphics`, Wi-Fi `firmware-iwlwifi` (Intel),
  `-realtek`, `-atheros` (Qualcomm too), `-mediatek`, `-brcm80211`, and
  `broadcom-sta-dkms` only for the Broadcom chips only wl runs.
- **When**: Setup's "Install third-party drivers for graphics and Wi-Fi
  (recommended)" (checked by default, on the installation type page, which
  shows what the survey found) makes sg-install write
  `/etc/stained-glass/drivers.pending`; `sg-drivers.service` installs at the
  first boot after `network-online.target` and removes it, and retries every
  10 minutes and at the next boot while the archive is unreachable. **Not
  inside Setup**: DKMS and a kernel upgrade want the running system and its
  real boot partitions, not a chroot of a system that has never booted.
- **Secure Boot**: with it on (the `SecureBoot` EFI variable), sg-install
  runs `--secure-boot-enroll --root` on the new system: an RSA key made on
  the spot (`/var/lib/dkms/mok.key`, 0600; certificate `mok.pub`, DER),
  `/etc/dkms/framework.conf.d/50-stained-glass-mok.conf` pointing DKMS at it,
  and `mokutil --import` with a hash of an 8-digit one-time password.
  Setup's last page shows the password and the MokManager steps, and does
  not restart by itself. Off: nothing is made. **Open:** the image's own
  boot chain is not signed (systemd-boot without shim), so the media does
  not boot with Secure Boot on yet; this path is gated with the state forced.
- **Test inputs**: `SG_DRIVERS_PCI` (a file of `slot vendor device class`
  lines instead of the PCI bus), `SG_DRIVERS_NVIDIA_DETECT`, `SG_SECUREBOOT`,
  `SG_DRIVERS_ENTRIES` (where the boot entries are). Gates:
  `test/drivers-test.sh` (in `make test`'s lint block) and sg-image's
  install gate (the real nvidia-detect with fake devices, `apt-get -s` of the
  NVIDIA set against the archive, the forced Secure Boot enrollment, the
  first-boot service settling).

### Later kernels: boot entries and boot counting (sg-kernel-entries)

kernel-install (run by Debian's kernel packages through systemd-boot's hook)
infers its layout from `loader/entries.srel` or a directory named after the
entry token in the boot partition; a machine Setup installed has neither, so
until 0.1.0-119 **every kernel update got no boot entry** (layout "other"):
installed, never started. `bin/sg-kernel-entries`:

- `--configure [--root DIR]` (sg-install, every new system): `/etc/kernel/
  install.conf` `layout=bls` and `/etc/kernel/tries` `3`.
- `--apply` (the postinst, installed machines): skipped on a live boot
  (`systemd.volatile=`/`sg.live=`), when `install.conf` already names a
  layout, without `/etc/kernel/entry-token` or a systemd-boot entries
  directory. Otherwise the same configuration, then each installed kernel
  (`/boot/vmlinuz-*`) newer than the running one with no entry gets one
  (`kernel-install add`, with its initrd). Nothing is removed.
- Boot counting: a new entry is `ENTRY+3.conf`; systemd-boot takes a try off
  per start, systemd-bless-boot drops the counter at a good boot, and an entry
  with no tries left sorts last -- the previous kernel is the default again.
  A counted entry has no recovery twin (it would sort first); the drop-in
  `systemd-bless-boot.service.d/50-sg-recovery.conf` runs `sg-boot-splash
  entries` after the blessing, which makes it.
- Gate: `test/kernel-entries-test.sh` (lint block; mutants `layout tries
  configured newer platformoff`; the last is sg-install's Surface
  `hwsupport.off` through `sg-drivers --platform-off --root`).

### /boot on the root file system (sg-boot-layout)

Until 0.1.0-121 `/boot` was the FAT boot partition (gpt-auto-generator
mounted the ESP, or our XBOOTLDR beside Windows, there), and dpkg cannot
replace a kernel package's files on FAT ("unable to make backup link": no hard
links). Now:

| | where |
|---|---|
| Debian's `vmlinuz-*`, `initrd.img-*`, `config-*`, `System.map-*` | `/boot`, a directory of the root file system (with `README.stained-glass`, so never empty) |
| the ESP | `/efi` (fstab, automount, `umask=0077,nofail`) |
| our XBOOTLDR (beside another system's ESP) | `/xbootldr` (same) |
| where kernel-install puts kernels and entries | `/etc/kernel/install.conf` `BOOT_ROOT=/efi` or `/xbootldr` |

A non-empty `/boot` and the fstab lines keep gpt-auto-generator from mounting
either partition at `/boot`. bootctl and systemd-bless-boot look for XBOOTLDR
at `/boot` only: `/etc/systemd/system.conf.d/50-sg-xbootldr.conf` gives
services `SYSTEMD_XBOOTLDR_PATH=/xbootldr` (an interactive `bootctl list`
needs it set by hand). Our tools (sg-boot-splash, sg-drivers,
sg-kernel-entries, sg-firmware-initrd) find the boot partition through
`BOOT_ROOT` first. The boot loader reads its partitions itself: none of these
mounts is needed to boot.

- `sg-boot-layout --configure --root R --esp PARTUUID [--xbootldr PARTUUID]`:
  sg-install, every new system (Debian's files from the live ESP go to
  `R/boot`).
- `sg-boot-layout --migrate`: `sg-boot-layout.service`, once
  (`/var/lib/stained-glass/boot-layout`), on a machine Setup installed
  (`root=PARTUUID=` in `/etc/kernel/cmdline`), never live. The partition at
  `/boot` is identified by type; Debian's files are copied to the root file
  system's own `/boot` (a bind mount of `/`) and compared; only then fstab,
  install.conf and the environment are written (old ones kept as
  `*.sg-boot-layout.bak`) and `/boot` is let go (else at the next boot).
  Nothing on the partition changes. Back: restore the two `.bak` files,
  empty the root's `/boot`, remove the marker, restart.
- Gate: `test/boot-layout-test.sh` (lint block; mutants `verify live
  bootroot marker`); sg-image's `make boot-layout-test` in QEMU (a new
  install, and an old disk updated: moved over, a same-name kernel
  reinstalled, its entry boots and is blessed).

### Restart required (sg-restart-notify)

`/run/reboot-required` (Debian's convention) is written by the kernel-install
plugin `93-sg-reboot-required` and `sg-kernel-entries` for a kernel newer than
the running one, and by sg-drivers' Surface install. `lib/sg-restart-notify`,
in the session's helper loop, starts sg-shell's `sg-restart-notice64.exe`
("Restart to finish updating": what, Restart now / Later, kept in the
notification centre) once per boot (`restart-seen` holds the boot id). Gate:
`test/restart-notify-test.sh` (mutant: forgets the boot); sg-shell's
`test/restart-notice-check.sh`.

### This PC model's own support: a Surface's touch screen and pen

Microsoft's Surface PCs (Pro 4-9, Laptop, Book, Go, Studio; x86) drive their
touch screen and pen through Intel IPTS (Precise Touch & Stylus, over the
ME), which Debian's kernel does not support: the linux-surface project's
kernel and its touch daemon (iptsd) do. `sg-drivers --install-platform`
(root; `sg-hwsupport.service` at every boot) installs them **on a Surface
only**:

- **Which PCs**: DMI `sys_vendor` "Microsoft Corporation" and a product name
  or family starting "Surface" (not Hyper-V's "Virtual Machine"). The unit
  has `ConditionFirmware=smbios-field(sys_vendor = "Microsoft Corporation")`,
  so on every other PC it is not even started; nothing is written there.
  Not on live boots. `sg-drivers --list` shows it as
  `DEVICE platform\tdmi:surface\t<model> touch screen and pen\t<packages>\t<note>`;
  Setup names it on the type page ("installed as an update after
  installation"); unchecking Setup's third-party drivers turns it off
  (`/etc/stained-glass/hwsupport.off`, written by sg-install on a Surface only).
- **Their archive, not a mirror**: `pkg.surfacelinux.com/debian release main`,
  in `/etc/apt/sources.list.d/sg-linux-surface.sources` with `Signed-By:` the
  key sg-session ships (`/usr/share/stained-glass/keyrings/linux-surface.gpg`,
  fingerprint `87DE FA4A B94A 99A4 C8C3 1125 56C4 64BA AC42 1453`) -- that
  key vouches for that archive alone -- and
  `/etc/apt/preferences.d/sg-linux-surface.pref`: by Release origin
  `com.github.linux-surface.linux-surface`, only `linux-image|headers-surface`,
  their versioned kernels, `iptsd` and `libwacom*-surface` at 500, everything
  else of it at -1 (never). Kernel updates then come with ordinary apt
  upgrades (PackageKit offline updates read the same sources). Packages:
  `linux-image-surface iptsd libwacom-surface` (+ `linux-headers-surface`
  when DKMS is installed). `libwacom9-surface` replaces Debian's `libwacom9`
  (Provides/Conflicts; libinput is satisfied).
- **Boot**: `/etc/kernel/install.conf` gets `layout=bls` first: kernel-install
  infers the layout from `loader/entries.srel` or a directory named after the
  entry token, and a Setup-installed machine has neither, so a new kernel got
  **no boot entry at all** (layout "other") -- true of Debian's own kernel
  updates on every installed machine too, fixed since 0.1.0-119 (below:
  sg-kernel-entries, which sg-drivers now calls for this).
  `kernel/90-sg-boot-tries.install` renames a `*-surface-*` kernel's entry to
  `ENTRY+3.conf` (boot counting): the newest kernel with a sort key is
  systemd-boot's default (`default debian-*`), and after three failed starts
  the entry sorts last, so the stock kernel boots again by itself;
  systemd-bless-boot drops the counter after a good start. While on trial
  the entry has **no recovery-mode twin** (sg-boot-splash skips counted
  entries): the uncounted twin sorted before it, was the default, and stayed
  the default after its failures. sg-hwsupport makes the twin once the
  kernel has started well. The stock kernel's entries are never removed. Room: 250 MB free in the boot
  partition, else nothing is installed (it says so).
- **Each boot afterwards**: the running and the newest Surface kernels stay,
  older ones are purged. iptsd needs no enabling: its udev rule starts
  `iptsd@<hidraw>.service` for the IPTS device. The new kernel takes effect
  at the next restart (`/run/reboot-required`).
- **Touch reaches programs**: libinput -> sg-compositor (wl_touch, and a
  focus click) -> Xwayland -> Wine with pointer emulation (wine-sg 0783).
- Test inputs: `SG_DRIVERS_DMI`, `SG_DRIVERS_APT`, `SG_DRIVERS_KEYRING`,
  `SG_DRIVERS_BOOT`, `SG_DRIVERS_BOOT_ROOM_MB`, `SG_DRIVERS_KERNEL_ETC`,
  `SG_DRIVERS_UNAME`. Gate: `test/surface-test.sh` (lint block; mutants
  `dmi pin key tries twin`): fake DMI surveys (Surface Pro 7, Surface Go, ThinkPad,
  Hyper-V), the install with apt stood in, the real apt verifying the real
  archive's signed index (`test/fixtures/linux-surface`) with our key and
  the pin, the real kernel-install and bootctl on a scratch ESP (default
  entry, fallback after three failures), the unit's condition. Setup's
  `test/setup-e2e.sh` checks the type page on a fake Surface and a ThinkPad.

## Network settings: sg-netctl and sg-netd

The image runs **NetworkManager** (wired DHCP out of the box, Wi-Fi), feeding
systemd-resolved (which the DC and member roles configure). `bin/sg-netctl`
(Python, `/usr/bin/sg-netctl`) is the one backend for everything Windows-side
that shows or changes network settings: sg-shell's Network Connections
(`ncpa.cpl`) and taskbar network flyout today, `netsh`/`ipconfig` in wine-sg
next.

- **As a user it asks sg-netd**: `sg-netd.socket`
  (`/run/stained-glass-net/netd.sock`, 0666, `Accept=yes`) runs
  `sg-netctl --serve` as root per connection, which takes the caller's uid
  from `SO_PEERCRED` and decides, as Windows does: **anyone with a Windows
  session** (group `sgwine`; sg-admins; root) may list adapters, scan, join,
  disconnect and forget Wi-Fi and switch the Wi-Fi radio; **changing an
  adapter's addresses, DNS, or enabling/disabling/renewing/releasing it needs
  an administrator** (`sg-admins`). System accounts get nothing. As root it
  does the work itself.
- **polkit holds NetworkManager to the same line**
  (`config/polkit/50-stained-glass-network.rules`): sg-admins may do anything
  with nmcli; everyone else may only scan. Letting ordinary users drive NM
  would not keep the line -- a "modify.own" profile can be any type with any
  static address. The VM gate checks both halves.
- **The Wi-Fi key never touches a command line.** It arrives on stdin
  (`--password-stdin`) or in the request's `secret` field, and sg-netd writes
  the profile as a keyfile itself (0600 root,
  `/etc/NetworkManager/system-connections/sg-wifi-<uuid>.nmconnection`, the
  SSID as its exact bytes) and loads it. A network that cannot be joined is
  not remembered.
- **Wine gives a native program started from a GUI process no stdio**
  (`fork_and_exec` closes stdin/stdout when there is no inherited console), and
  Wine has no AF_UNIX. So a Windows program re-launches itself as
  `sg-netctl --bridge wine <itself> --bridged ...`: the bridge starts it with
  pipes as its standard handles and answers each request. sg-shell's
  `src/sg-netclient.h` is the client side.

**Interface** (stable; netsh/ipconfig will be built on it):

```
sg-netctl whoami                                   USER <name> / ADMIN yes|no
sg-netctl adapters [DEVICE]                        per adapter, a block:
    ADAPTER <dev>  TYPE ethernet|wifi|...  STATE connected|disconnected|connecting|unavailable|unmanaged
    MAC <aa:bb:..>  MTU <n>  [SPEED <Mb/s>]  RX-BYTES <n>  TX-BYTES <n>  DRIVER <name>
    [CONNECTION <profile name>  CONNECTION-UUID <uuid>  AUTOCONNECT yes|no
     IPV4-METHOD auto|manual|disabled  IPV4-DNS-AUTO yes|no  IPV6-METHOD auto|manual|disabled|...]
    IPV4-ADDRESS <a.b.c.d/p>*  [IPV4-GATEWAY <a>]  IPV4-DNS <a>*  DNS-SUFFIX <domain>*
    [DHCP4-SERVER <a>  DHCP4-LEASE-TIME <s>  DHCP4-EXPIRES <epoch>  DHCP4-OBTAINED <epoch>]
    IPV6-ADDRESS <addr/p>*  [IPV6-GATEWAY <a>]  IPV6-DNS <a>*  [SSID-HEX <hex>  SSID <text>]
    END
sg-netctl ipv4 DEV dhcp [--dns auto|A[,B,C]]                     (admin)
sg-netctl ipv4 DEV static A.B.C.D/P [--gateway G] [--dns A[,B,C]] (admin; no --dns: none)
sg-netctl ipv6 DEV auto|disabled | static ADDR/P [--gateway G] [--dns ...]   (admin)
sg-netctl dns DEV auto|A[,B,C]                                   (admin)
sg-netctl enable|disable|renew|release DEV                       (admin)
sg-netctl addr add|del DEV ADDR/PREFIX                          (admin; live, ip(8))
sg-netctl route add|del|set DEV DEST/PREFIX [--gateway A] [--metric N]  (admin; live)
sg-netctl neigh add DEV ADDR HWADDR [--permanent] | neigh del DEV ADDR | neigh flush [DEV] [--family 4|6]  (admin; live)
sg-netctl forwarding on|off | ttl N | tcp delete LADDR LPORT RADDR RPORT | proxyarp add|del DEV ADDR MASK  (admin; live: IPv4 forwarding, default TTL, ending a TCP connection (ss -K), proxy ARP; wine-sg 3179 IP Helper)
sg-netctl wifi scan [--rescan]
    WIFI <signal>\t<open|wpa-psk|sae|enterprise|wep>\t<in-use yes|no>\t<saved yes|no>\t<ssid hex>\t<ssid text>
sg-netctl wifi connect (--ssid TEXT | --ssid-hex HEX) [--hidden] [--security open|wpa-psk|sae]
                       [--no-autoconnect] [--password-stdin] [--device DEV]   -> CONNECTED <dev>
sg-netctl wifi disconnect [DEV]                                  -> DISCONNECTED <dev>
sg-netctl wifi forget (--ssid TEXT | --ssid-hex HEX)             -> FORGOTTEN <n>
sg-netctl wifi saved      SAVED <uuid>\t<autoconnect yes|no>\t<ssid hex>\t<ssid text>
sg-netctl wifi radio on|off|status                               -> RADIO enabled|disabled
```

The last line of every answer is `OK` or `ERROR <kind> <message>`, kind one
of `denied` (exit 3), `invalid` (2), `notfound`, `auth` (a wrong Wi-Fi key),
`unsupported` (enterprise/WEP Wi-Fi), `failed` (1). Inputs are validated
before NetworkManager hears of them: adapter names, addresses (no network,
broadcast, multicast or loopback address; the gateway on the subnet), one to
three DNS servers, WPA2 keys of 8-63 printable characters, SSIDs of 1-32
bytes. A fixed address has fixed DNS (or none), as on Windows. Bridge and
socket requests are one JSON line, `{"argv": [...], "secret": "..."}`.

- **nmcli leaves DHCP4 out of `device show`** unless asked by field
  (`-f GENERAL,IP4,DHCP4,IP6`), and puts a `Hint:` line after the `Error:`
  line: the error is the `Error:` line.
- **`sg-dc-provision` pins the DC's address**: if DHCP gave it, the adapter
  gets it as a fixed address (same prefix, gateway, upstream DNS) through
  sg-netctl before provisioning.
- **Gates:** `test/netctl-test.py` (in `make lint`; a stand-in nmcli: who may
  do what over the real socket protocol, validation before NetworkManager, the
  key on no command line and 0600, failed joins not remembered, the bridge);
  sg-image's `make net-test` (real NetworkManager in a VM: DHCP on two NICs,
  static and back as an administrator, refusals for a standard user through
  sg-netd and through nmcli, and Wi-Fi over mac80211_hwsim against an access
  point of the test's own: wrong key, join, a DHCP lease and traffic over the
  air, disconnect, rejoin with the saved key, forget, the radio).

## Stained Glass Firewall: sg-firewall

The inbound firewall, as Windows has one (David 2026-10-07). On by default
(`sg-firewall.service`, preset-enabled, before `network-pre.target`).

- **Its own table, `inet sg_firewall`**, replaced whole in one nft
  transaction (`table ...; delete table ...; table ... {}`) on every change.
  Never `flush ruleset`, never another table: a VPN's kill switch (Eddie's
  Network Lock) lives beside it. If something removes the table, the daemon
  puts it back within ~10 s. Stopping the service removes it
  (`ExecStopPost=sg-firewall --stop`): the administrator's escape hatch.
- **Default**: established/related, loopback, the ICMP/ICMPv6 that IPv4 and
  IPv6 need (neighbour discovery, packet too big...), the DHCP client's
  answers; then each interface goes to its network's chain (`domain`,
  `private`, `public`; an interface NetworkManager does not name: Public),
  which accepts the ports in its allowed sets and drops the rest. Ping is
  answered on Private and Domain only. Outbound is never filtered. This PC's
  own virtual machines' and containers' bridges (virbr*, docker*, br-*,
  lxcbr*, lxdbr*, incusbr*, vboxnet*, vmnet*) are let in: their DHCP and DNS
  come from this PC.
- **Networks**: NetworkManager connection UUID -> Private/Public in
  `/etc/stained-glass/firewall.conf`; a new network is Public. Domain: on a
  domain member, a connection whose DNS search domain is the realm; on a
  DC, every connection.
- **Programs, not ports**: nftables cannot tie a packet to a process, so a
  program rule opens the ports the program listens on, while it listens
  (the daemon scans `/proc/net/{tcp,udp}{,6}` every 2 s and maps socket
  inodes to processes). A Windows program's sockets belong to wineserver:
  Wine tells the daemon whose they are (wine-sg 1500: a datagram to
  `/run/stained-glass-firewall/notify` with the program's Windows path and
  the socket itself, SCM_RIGHTS -- the socket is the proof). A Linux program
  is its executable (a script: the script, not the interpreter).
- **Built-in groups** (Windows' predefined rules), for system services only
  (uid < 1000, not a Wine program): Remote access (SSH, every network -- the
  lab and David's ssh), Remote Desktop (off until Remote Desktop is turned
  on -- sg-remote-desktop turns it on for every network and off with
  fDenyTSConnections, i1428), File and Printer Sharing and Network Discovery
  (Private; Network Discovery is Windows' rule set: NetBIOS name/datagram
  137/138, LLMNR 5355, SSDP 1900, UPnP TCP 2869, WS-Discovery 3702 and
  5357/5358, mDNS 5353 -- i1429), Domain Controller (every network, while
  Samba listens). The answers to this PC's own discovery questions
  (WS-Discovery, SSDP) come in for 3 s on Private/Domain only
  (discovery_reply sets); the answers to its own name lookups (LLMNR, mDNS,
  NetBIOS broadcast) on every network, Public too (name_reply sets), as
  Windows' unicast-response-to-multicast (David: "emulate windows"), unless
  DisableUnicastResponsesToMulticastBroadcast is set for that profile.
  Answering other PCs' lookups stays Network Discovery's inbound rules: never
  on Public. systemd-resolved asks LLMNR from its own port 5355, so on
  Public the window briefly lets datagrams to this PC's 5355 in (3 s after
  each of its own questions).
- **The question**: a person's program (Windows or Linux) listening with no
  rule naming it -> `/run/stained-glass-firewall/ask/<uid>/<id>.ask`
  (0700, the person's); sg-shell's network icon (sg-netflyout) has Settings
  ask it (`sg-control /firewall-prompt`); Allow access -> elevated ->
  sg-admind `firewall rule-add ... prompt`; Cancel -> `<id>.cancel` -> the
  daemon adds a block rule (the app is listed, unticked, as on Windows). A
  UDP socket on an ephemeral port (>= 32768) asks nothing. SYSTEM's
  programs (elevated) ask the person at the console.
- **Rules programs add** (INetFwPolicy2, netsh advfirewall -- wine-sg 0792,
  1501, 1502) are read from the machine prefix's `system.reg`
  (FirewallRules key) and pushed at once through sg-admind
  (`registry-push`); Settings' changes to them are overrides in
  firewall.conf.
- **Upgrades** (postinst, from < 0.1.0-175): `sg-firewall migrate` makes the
  networks in use (and wired ones) Private and gives everything listening
  now a rule, logged in `/var/lib/stained-glass/firewall/upgrade.log`.
- **Status** for Settings and hnetcfg: `/run/stained-glass-firewall/status`
  (tab-separated, world-readable). Changes: root only (`sg-firewall
  rule-add|rule-set|rule-remove|group|profile|network|reset`), which
  sg-admind runs for an elevated program.

Gates: `test/firewall-test.py` (rules, registry, ownership, notice, question,
commands, migration; mutants via `--mutant`, all in `make lint`),
`test/firewall-netns-test.sh` (two network namespaces and a veth, real
packets; needs sudo; mutants FW_ACCEPT_ALL, FW_FLUSH, FW_NO_LISTEN), and the
guest check `bin/sg-firewall-check` (sg-image `make firewall-test`).

## The administrative tools' Linux side: sg-sysinfo and sg-sysinfod

`bin/sg-sysinfo` (Python, stdlib only, `/usr/bin/sg-sysinfo`) is what
sg-shell's administrative tools (Device Manager, Disk Management, Event
Viewer's "Stained Glass" log, Services' Linux view, Computer Management's
Local Users and Groups and Shared Folders, System Information, Resource
Monitor, Disk Cleanup) know about the Linux machine under Wine. Same shape as
sg-netctl: a Windows program re-launches itself as `sg-sysinfo --bridge wine
<itself> --bridged ...` and writes one JSON line per request
(`{"argv": [...]}`); answers are lines, the last `OK` or `ERROR <kind>
<message>` (kinds and exit codes as sg-netctl: `denied` 3, `invalid` 2,
`notfound`, `unsupported`, `failed` 1).

- **Readable things are answered in-process**, as the caller: devices,
  disks, units, users, groups, shares, processes, connections, system,
  the user's own cleanup categories. Only what needs root goes to
  **sg-sysinfod** (`sg-sysinfod.socket`, `/run/stained-glass-sysinfo/sysinfod.sock`,
  0666, `Accept=yes`, `sg-sysinfo --serve` as root per connection), which
  decides from `SO_PEERCRED`: anyone with a Windows session (sgwine,
  sg-admins, SYSTEM, root) may read the journal and the system cleanup sizes;
  `sessions`, `openfiles`, `clean-system`, `mount`, `unmount`, `letter`,
  `format` need an administrator (sg-admins, SYSTEM, root). Other accounts get
  nothing. Root, or a member of `systemd-journal`/`adm`, reads the journal
  directly.
- **The journal shows only Stained Glass**: entries whose unit
  (`_SYSTEMD_UNIT`, or a session's `_SYSTEMD_USER_UNIT`) or
  `SYSLOG_IDENTIFIER` starts `sg-`, filtered in the service whatever the
  caller asked; `--unit` must itself be `sg-*`. Newest first.
- **Disk changes refuse** the system disk (one holding `/`, `/boot`,
  `/boot/efi`, `/efi`, `/usr`, `/var`, `/home`, swap, or the Wine prefix)
  for `format`; a volume that is mounted, has a letter, holds other volumes or
  is an ESP; unmounting a system or swap volume; letters other than D:-Y:,
  a letter in use, a letter for an unmounted volume. **C: and Z: are never
  touched.** Mounts go to `/media/stained-glass/<label>` (FAT/exFAT/NTFS
  group-writable by sgwine, since Windows programs open files as their own
  uid). A letter is a symlink in the prefix's `dosdevices`, owned like the
  directory. The service has no mount namespace (no PrivateTmp) so mounts are
  the machine's.

**Interface** (stable; blocks end with `END`, `*` = repeated):

```
whoami        USER <name>  ADMIN yes|no
system        OS-NAME OS-VERSION OS-BUILD KERNEL HOSTNAME DOMAIN MANUFACTURER MODEL SYSTEM-TYPE
              BIOS-VENDOR BIOS-VERSION BIOS-DATE BOARD-VENDOR BOARD-NAME BOARD-VERSION BOOT-MODE UEFI|Legacy
              SECURE-BOOT on|off|unsupported CPU CPU-CORES CPU-THREADS CPU-MHZ MEMORY-TOTAL MEMORY-AVAILABLE
              SWAP-TOTAL (bytes) TIMEZONE LOCALE UPTIME (s) VIRTUALIZATION GPU* BOOT-DEVICE   (no blocks)
devices       DEVICE <pci:SLOT|usb:N|net:IF|block:N|sound:cardN|input:inputN|monitor:CONN|cpu:N|power:N>
              CLASS display|net|disk|cdrom|sound|usb|hid|keyboard|mouse|camera|bluetooth|processor|system|
                    storage-controller|printer|battery|monitor|other
              NAME [VENDOR] [VENDOR-ID 0x..] [PRODUCT-ID 0x..] [SUBSYSTEM-NAME] BUS SUBSYSTEM SYSFS [DEVNODE]
              [LOCATION] [DRIVER] [MODULE] [MODULE-VERSION|-SRCVERSION|-FILE|-LICENSE|-AUTHOR|-DESCRIPTION]
              IFACE* [MAC] [SIZE] [SPEED] [SOUND-CARD] [CAPACITY] [VIRTUAL yes|no] STATUS ok|nodriver
              [PROBLEM <text>] [SG-DRIVER <packages sg-drivers would install>] [SG-DRIVER-NOTE] [PARENT <id>]  END
disks         DISK <name> PATH TYPE disk|cdrom SIZE [MODEL VENDOR SERIAL TRANSPORT] ROTATIONAL REMOVABLE
                          READONLY PTTYPE gpt|dos|none SYSTEM yes|no  END
              PART <name> PATH DISK NUMBER START SIZE (bytes) [FSTYPE] [INNER-FSTYPE] [LABEL UUID PARTTYPE
                          PARTTYPENAME PARTLABEL] MOUNT* [FSSIZE FSUSED FSAVAIL] [FLAGS esp boot swap system]
                          LETTER <X:>*  END           (after their DISK, in disk order)
              FREE <disk> START SIZE  END            (unallocated, >= 2 MiB)
              MAP <X:>\t<target>                     (a letter on no local volume: network, tmpfs, missing)
units         UNIT <id> DESCRIPTION LOAD ACTIVE SUB UNIT-FILE-STATE MAIN-PID SINCE (epoch) [PATH]  END
              (sg-* plus greetd, NetworkManager, systemd-resolved, cups, samba-ad-dc/smbd/nmbd/winbind if present)
journal [--unit sg-U]* [--since EPOCH] [--until EPOCH] [--priority 0-7] [--lines N<=5000] [--after-cursor C]
              E\t<usec>\t<priority>\t<unit>\t<identifier>\t<pid>\t<cursor>\t<message>   (\\ \t \n \r escaped)
users         USER <name> UID FULL-NAME HOME SHELL GROUPS ADMIN WINDOWS DISABLED yes|no|unknown
                          SYSTEM-ACCOUNT [DESCRIPTION]  END   (uid 1000-59999 and SYSTEM)
groups        GROUP <name> GID MEMBERS [WINDOWS-NAME Administrators|Users] [DESCRIPTION]  END
shares        SHARE <name> PATH COMMENT READONLY GUEST PRINTABLE [USERSHARE yes]  END
              (ERROR unsupported "Samba is not installed" without it)
sessions      SESSION <id> USER MACHINE PROTOCOL ENCRYPTED  END           (admin)
openfiles     OPENFILE <path> USER SHARE MODE  END                        (admin)
processes     PROCESS <pid> PPID NAME [COMMAND] USER CPU-TICKS CLOCK-TICKS RSS THREADS STATE
                          [READ-BYTES WRITE-BYTES]  END
connections   CONN\t<tcp|tcp6|udp|udp6>\t<local>\t<remote>\t<state>\t<pid|->\t<uid>
cleanup       CATEGORY <id> NAME SCOPE user|system SIZE DESCRIPTION  END
              user: recycle-bin thumbnails wine-downloads; system (via the service):
              update-cache old-logs archived-journal crash-reports
clean ID...   CLEANED <id> <bytes>*        (system categories: admin)
mount PART                 MOUNTED <part> <dir>          (admin)
unmount PART               UNMOUNTED <part>              (admin)
letter PART X:|none        REMOVED <X:>* LETTER <X:>     (admin)
format PART ntfs|exfat|fat32|ext4 [--label L]  FORMATTED <part> <fs>   (admin)
create DISK START SIZE [--fs F] [--label L]    CREATED <part> <fs>      (admin; bytes, in a FREE region)
delete PART                DELETED <part>                (admin)
resize-info PART           SIZE MIN-SIZE MAX-SIZE        (admin; NTFS/ext4, unmounted)
resize PART SIZE           RESIZED <part> <bytes>        (admin; extend into the space after it, or shrink)
smart         SMART <disk> HEALTH ok|failing|unsupported|unknown [NOTE] [TEMPERATURE] [POWER-ON-HOURS]
                           [REALLOCATED PENDING UNCORRECTABLE] [WEAR MEDIA-ERRORS] [MODEL]  END   (any session user)
device-disable ID | device-enable ID    DISABLED|ENABLED <id>        (admin; pci:/usb: devices)
```

- **Names**: PCI names from udev's hwdb data (`/run/udev/data`), else
  `pci.ids`; the bracketed marketing name wins ("GA102 [GeForce RTX 3090]"
  is "NVIDIA GeForce RTX 3090"), with the maker in front as Device Manager
  shows it. USB: the device's own strings, then hwdb, then `usb.ids`.
  Monitors: the EDID's name descriptor. Keyboards and mice: udev's
  `ID_INPUT_*`, else the evdev capabilities (containers have no udev data).
- **"No driver"**: a display, network, sound, storage, USB, Bluetooth,
  camera or printer device with no bound kernel driver is `STATUS nodriver`.
  `SG-DRIVER` is what `sg-drivers --list` recommends for that PCI slot and
  is not yet installed (dpkg), so Device Manager can offer it -- also on a
  device that works on the open driver (nouveau, r8169).
- **Drive letters** come from `$WINEPREFIX` (else `SG_PREFIX`, default
  `/var/lib/stained-glass/prefix`) `dosdevices/x:` links, mapped to the
  volume whose mount point is the longest prefix of the target **and** that
  really holds it (same `st_dev`), so C: (drive_c) and Z: (`/`) sit on the
  root partition and a network drive under `/run` is a `MAP` line.
- **Test overrides**: `SG_SYSINFO_SOCKET`, `SG_SYSFS`, `SG_PROCFS`,
  `SG_UDEV_DATA`, `SG_PCI_IDS`, `SG_USB_IDS`, `SG_OS_RELEASE`,
  `SG_PASSWD_FILE`/`SG_GROUP_FILE`/`SG_SHADOW_FILE`, `SG_VAR`, `SG_MEDIA_DIR`,
  and a command per tool, `SG_<TOOL>` (`LSBLK`, `JOURNALCTL`, `SYSTEMCTL`,
  `TESTPARM`, `SMBD`, `SMBSTATUS`, `NET`, `MODINFO`, `DETECT_VIRT`,
  `DPKG_QUERY`, `MOUNT`, `UMOUNT`, `MKFS_NTFS|EXFAT|FAT32|EXT4`, `DRIVERS`);
  an empty value means "not installed". Setting `SG_JOURNALCTL` also reads
  the journal directly (no socket).
- **Gate: `test/sysinfo-test.py`** (in `make lint`): a fake sysfs (a VM's
  bochs display with its module, an NVIDIA card with no driver and
  sg-drivers' recommendation, virtio network with eth0, a disk, a monitor
  with an EDID, a keyboard without udev), fake lsblk/journalctl/systemctl/
  testparm/smbstatus/mount/mkfs, and the real socket protocol: journal only
  sg-*, escaped, newest first, a non-sg unit refused, non-session accounts
  denied; every disk change and system cleanup refused to a standard user;
  format refused on the system disk and a mounted volume; C:/Z: kept; the
  bridge. Seen red against mutants: no journal filter, no admin check, no
  system-disk check, no `st_dev` check. Checked for real on the dev box
  (i7/RTX 3090/Realtek: display, network, disks with sizes) and through a
  real root socket (`systemd-socket-activate --inetd`) with real accounts: a
  non-session account denied, an sgwine member reading the journal and
  refused `format`, SYSTEM refused unmounting `/`.
- **Partitions (Disk Management's New Simple Volume, Delete, Extend,
  Shrink)** follow sg-install's partitioner (sfdisk `--append` in a free
  region, `--delete`, `-N n` to resize; `partx`, `udevadm settle`): a blank
  disk becomes GPT; types Microsoft basic data (NTFS/exFAT/FAT32) or Linux
  file system (ext4), MBR 07/0c/83 and at most four primaries; the new
  volume formatted with its label. Refused: the system disk, a mounted or
  lettered volume, an ESP, anything outside a FREE region. Resizing is NTFS
  and ext4 only (as Windows: not FAT/exFAT), unmounted; shrinking resizes the
  file system first (resize2fs / ntfsresize `-s`), extending after the
  partition. **`SG_SYSINFO_DISKS`** (tests: loop devices) lists the only
  disks anything may change -- and makes those loop devices visible as disks;
  loop/ram devices are otherwise never changed. **Commands never get the
  service's stdin** (the request socket): `ntfsresize` asks "Are you sure"
  there and hung the service; `run_cmd` feeds `y` or nothing.
- **SMART** (`smart`, sg-sysinfod: root reads the disks) is `smartctl -H -A
  -i --json=c` per disk; `SG_SMARTCTL` stands in; without smartmontools the
  health is `unknown`.
- **Disable/Enable device**: a PCI device gets `driver_override` =
  `sg-disabled` (no such driver) and is unbound; enabling clears it and
  writes `drivers_probe`. A USB device's `authorized` goes 0/1. Both show
  `STATUS disabled`, "This device is disabled. (Code 22)". Refused: the
  controller above the system disk, bridges/processors/monitors/batteries,
  USB root hubs. Remembered in `/var/lib/stained-glass-sysinfo/disabled-devices`
  (`SG_SYSINFO_STATE`) and re-applied at boot by `sg-devices-apply.service`
  (`sg-sysinfo --apply-disabled`, root).
- **Gates**: `test/sysinfo-test.py` (fakes: refusals, SMART, disable/enable
  on a made-up sysfs; mutants without the system-disk check, the admin check
  on resize, the controller guard, the Code 22 status, failing SMART, the
  allow-list each turn it red) and **`make test-diskops`** (`test/diskops-test.sh`,
  sudo, a 512 MB **loop device** only): a standard user refused and the disk
  untouched, GPT initialised, ext4 and NTFS volumes created with labels and
  types, both shrunk and extended with e2fsck/ntfsresize confirming the file
  systems, over-extending and mounted volumes refused, both deleted. A mutant
  that shrinks the partition without the file system fails e2fsck.

## The Security log: sg-audit and the audit spool

Signing in and out and elevation happen in PAM and in sg-brokerd, not in
Windows, so they reach Event Viewer's Security log through the **audit
spool** `/var/lib/stained-glass-audit` (tmpfiles `sg-audit.conf`: 0700
sgsystem -- only root and SYSTEM can write it, so no user can forge an
audit event), which wine-sg's Event Log service imports (0187; file format
there and in `bin/sg-audit`'s header).

- **`sg-audit pam`** (pam-configs `stained-glass-audit`, pam_exec at session
  open/close, root): 4624 with Windows' logon type from the PAM service
  (greetd 2 Interactive, `stained-glass-lock` 7 Unlock, `stained-glass-remote`
  10 RemoteInteractive, sshd 3), 4672 for an administrator (sg-admins),
  4634 at close. Files are written under a dot-name, renamed, and chowned to
  the spool's owner (root's 0600 files were unreadable to the service). It
  never fails a login.
- **sg-brokerd** (running as SYSTEM, writes itself): consent = 4672 for the
  administrator with the program; a standard user elevating with an
  administrator's credentials = 4648 + 4672; wrong credentials = 4625 (audit
  failure). The password never reaches the spool.
- **The log files at the Linux level**: sg-services-start makes
  `winevt/Logs` 0700 and its files 0600 before the SCM starts (Wine maps a
  DACL naming SYSTEM to user *and group* bits, so wevtsvc cannot).
- **Not seen**: failed sign-ins at the login screen (a pam_exec in the auth
  stack runs only on success paths).
- **Gate: `make test-audit`** (`test/audit-test.sh`, sudo, `sgconf`):
  sg-audit's events for each PAM service, admin vs standard, modes and owner,
  auth ignored, an unwritable spool not failing; the broker built and run in
  test mode for consent, credentials and a wrong password (no password in the
  spool); the log directory's modes; and with `SG_WINE=<a wine-sg with 0187>`
  the sign-in read back from Wine's Security log, worded. Mutants: no chown,
  4672 for everyone, no 4625 from the broker, no chmod -- each red.

## Settings' native half: sg-settingsctl

`bin/sg-settingsctl` (Python, `/usr/bin/sg-settingsctl`) is what sg-shell's
Settings (`sg-settings`, `ms-settings:`) cannot reach from the Windows side.
It runs **as the signed-in user** and does only the user's own business;
root's (time zone, clock, computer name, fetching updates) stays with
sg-shell's sg-admind.

```
sg-settingsctl sound                          SINK|SOURCE <name>\t<default>\t<vol%>\t<muted>\t<description>
sg-settingsctl sound default sink|source NAME
sg-settingsctl sound volume sink|source NAME PERCENT      (0-150)
sg-settingsctl sound mute sink|source NAME yes|no
sg-settingsctl bluetooth                      BLUETOOTH yes|no, POWERED yes|no, DEVICE <mac>\t<connected>\t<paired>\t<name>
sg-settingsctl bluetooth power on|off | scan [SECONDS] | pair|connect|disconnect|remove MAC
sg-settingsctl display                        OUTPUT <name>\t<WxH@Hz>\t<scale>\t<desc>, MODE <name>\t<WxH@Hz>\t<current>\t<preferred>
sg-settingsctl display mode OUTPUT WxH[@Hz] | scale OUTPUT S
sg-settingsctl nightlight [on|off] [--temp K] NIGHTLIGHT on|off\t<K>\t<available>\t<running>
sg-settingsctl power [--screen MIN] [--sleep MIN]   POWER <screen>\t<sleep>\t<available>\t<running>
sg-settingsctl sleep-caps                     CAN suspend|hibernate <logind: yes|no|challenge|na>
sg-settingsctl sleep [suspend|hibernate]      lock, then systemctl suspend|hibernate (Start's Sleep)
sg-settingsctl shutdown poweroff|reboot       when the session's programs have closed, systemctl poweroff|reboot (ExitWindowsEx)
sg-settingsctl updates                        UPDATE <pkg>\t<installed>\t<new>, STAGED yes|no
sg-settingsctl session-start                  night light and idle timers again (sg-run-explorer)
```

Every answer ends with `OK` or `ERROR <kind> <message>` (invalid 2,
unsupported 4, notfound 5, failed 1). `--out FILE` writes the answer to a file
(renamed into place whole): Wine gives a Windows program no pipes to a native
child, so Settings reads files, as it does sg-dictate's.

- **The tools**: pactl (PipeWire's Pulse server), bluetoothctl, wlr-randr
  (sg-compositor's output management), wlsunset (its gamma control),
  swayidle + wlopm (its idle notifications), `apt list --upgradable`.
  sg-image installs them (`mkosi.conf`, "settings"); each command answers
  `unsupported` without its tool, and display/night light/power without
  `WAYLAND_DISPLAY`. `SG_SETTINGSCTL_TOOLS` puts stand-ins first (the gate).
- **Choices persist** in `~/.config/stained-glass/settings.json`; the
  helpers it starts (wlsunset, swayidle) are detached, their pids in
  `$XDG_RUNTIME_DIR/sg-{nightlight,idle}.pid`, replaced on each change, and
  `sg-run-explorer` runs `session-start` with every session.
- **Inputs are validated** before a tool hears of them: device and output
  names (no leading `-`, so no option smuggling), MAC addresses, numbers in
  range, modes and scales by pattern; an output must exist.
- **Power & sleep**: `swayidle -w` runs for the whole session: the screen
  timeout (`wlopm --off '*'`, resume `--on`; sg-compositor 0.2.0+sg5 has
  wlr-output-power-management and wakes the screen on any input itself),
  the sleep timeout (`systemctl suspend`), and -- whatever the timeouts,
  even never/never -- `before-sleep sg-lockctl LOCK` and `after-resume
  wlopm --on`, so every sleep (lid, Start, timer) wakes to the lock screen,
  as Windows asks for the password on waking. `-w` makes logind wait for
  the lock. sg-lockctl is found in `/usr/libexec/stained-glass` and needs
  the session's `SG_LOCK_CONTROL`.
- **Sleep and Hibernate** (sg-shell's Start): `sleep-caps` asks logind's
  `CanSuspend`/`CanHibernate` (busctl); Start shows an item only for "yes"
  -- "challenge" would need a polkit agent, which our session has none of,
  and logind refuses an inactive or remote session. `sleep` locks first,
  then `systemctl suspend|hibernate`; polkit's refusal comes back as
  `ERROR failed`.
- **Shut down and Restart** (Start's, and any program's `ExitWindowsEx`):
  wine-sg 0241 starts `wineboot --end-session` and then `sg-settingsctl
  shutdown poweroff|reboot`, which waits while this user's
  `wineboot.exe --end-session` runs (the session's programs closing; at most
  `SG_SHUTDOWN_WAIT`, 30 s -- argv[0]'s base name must be wineboot.exe, not
  merely mentioned) and then asks logind. `config/polkit/50-stained-glass-
  power.rules` lets a local active user power off and reboot even though the
  login screen's session always exists (logind's `-multiple-sessions`
  actions would otherwise want an administrator's password, with no agent to
  ask). Before 0241 Shut down did nothing at all (2026-09-26 ISO QA, B44).
- **No Bluetooth adapter** (no `hci*` in `/sys/class/bluetooth`;
  `SG_SETTINGSCTL_BTSYS` for the gate) is answered at once: bluetoothctl
  otherwise waits 15 s for a bluetoothd that cannot start, and Settings'
  Devices page froze that long.
- **Gate: `test/settingsctl-test.py`** (in `make lint`): stand-in tools record
  what they are asked -- the parsed answers Settings reads, the exact
  commands, and every refusal. Seen red: device names that start with `-`
  were accepted before the pattern was tightened.

## SG PDF's Linux half: sg-pdf

`bin/sg-pdf` (Python, `/usr/bin/sg-pdf`) with its engine `pdf/sgpdf.py`
(`/usr/lib/stained-glass/pdf/`, with `sgpdf_content.py` -- a content-stream
tokenizer -- and `sgpdf_docx.py`, our own .docx writer) is what sg-shell's
**SG PDF** (`sg-pdf64.exe`, the `.pdf` association: a viewer and an editor)
draws from and edits through: **MuPDF** via Debian's `python3-pymupdf`
(AGPL, as we are; a Depends since 0.1.0-139 -- machines do not install
Recommends -- and named in sg-image's package list). It
runs as the user, reads and writes only the files the program names, and
touches no network. The program re-launches itself as `sg-pdf --bridge wine
<itself> --bridged <args>` and talks on its standard handles, as
sg-dictate's toolbar does. (Until 0.1.0-63 this was poppler, view-only.)

The viewer's requests (unchanged from the poppler days):

```
open PATH [PASSWORD]     OK pages=N <state> bytes=K   "size W H" a page (points), "title T", "author A", ...
render PAGE SCALE ROT [X Y W H]   OK w=W h=H x=X y=Y bytes=W*H*4   top-down B,G,R,A rows, opaque; X Y W H:
                         only that part of the page's bitmap (a tile: the view draws a page larger than
                         4 Mpx smaller, and its part in view as a tile); pages drawn from cached display lists
text PAGE                OK n=N bytes=18N     N UTF-16LE units, then N boxes (4 x float32 LE: x1 y1 x2 y2)
find NEEDLE [FLAGS]      OK n=N bytes=K       "PAGE X1 Y1 X2 Y2" lines; FLAGS c = match case, w = whole words
links PAGE / outline     as before
```

The editor's (every one that changes the document answers like `open`, its
state in the header: `undo= redo= dirty= perms= encrypted= protect= form=
redactions=`; text fields escape tab, new line, CR and backslash with a
backslash; options are `key=value` fields; PAGES are 0-based lists like
`0,2,4-6`; coordinates are points on the page **as shown** -- its /Rotate
applied, origin top left -- and turned to MuPDF's unrotated page inside):

```
state | undo | redo | save PATH [apply=1] | properties title= author= subject= keywords=
objects PAGE                      text blocks (font, size, colour, style, alignment, text), images, paths
edittext PAGE ID RECT|- TEXT [font= size= color= bold= italic= align=]   replace a block: its glyphs
                                  removed (a private text-only redaction), the new text reflowed in its width
addtext PAGE RECT TEXT [...] | addimage PAGE RECT FILE | replaceimage PAGE ID FILE
moveobj PAGE ID RECT | delobj PAGE ID      images: the one "Do" cut from the stream; paths: redrawn
annot PAGE KIND key=value..       highlight underline strikeout squiggly note freetext rect ellipse line arrow ink
annots [PAGE] | delannot PAGE XREF | moveannot PAGE XREF RECT | setannot PAGE XREF text= color=
fields | setfield PAGE XREF VALUE | flatten [forms=1 annots=0] | signature PAGE RECT ink|text|image DATA
redactmark PAGE rects=.. | redactfind WHAT [FLAGS [MARK]] (WHAT: text or pattern:phone|email|ssn|card|date)
redactapply | sanitize [metadata= attachments= comments= forms= hidden_text= layers= bookmarks= links= thumbnails=]
rotate PAGES DEG | delete PAGES | move PAGES TO | insertblank AT [W H] | insertfile AT FILE [PW]
extract PAGES FILE [DELETE] | split N DIR BASE | combine OUT FILE..
protect mode=aes256 user= owner= perms=print,copy,.. | protect mode=none | unlock OWNERPW
export png|jpeg|txt|html|docx FILE [pages= dpi=]
```

The professional tools (pdf/sgpdf_forms.py, sgpdf_sign.py, sgpdf_create.py):

```
addfield PAGE KIND RECT [name= tooltip= required= readonly= multiline= maxlen= fontsize= align= default=
         options=A\nB format= calc= export= border=]   KIND: text date number checkbox radio combo list signature
fieldprops PAGE XREF | setfieldprops PAGE XREF key=value.. | delfield PAGE XREF | movefield PAGE XREF RECT
formdetect [PAGES] [add=1]        the blanks a flat page suggests -> "PAGE KIND RECT NAME" (add=1 makes them)
resetform | fillmark PAGE check|cross|dot|line|box RECT [color=]
   format= number:DEC[:CURRENCY[:SEPSTYLE]] | percent:DEC | date:PATTERN | zip | zip4 | phone | ssn | none
   calc=   sum|product|avg|min|max:NAME,NAME.. | expr:Qty * Price + Tax | none
certsign OUT PFX PASSWORD field=XREF page=N | page=N rect=.. [name= reason= location= contact= picture=FILE]
signatures                        "PAGE XREF NAME STATUS COVERS RECT SIGNER TIME REASON DETAIL" (unsigned valid unknown invalid)
makeid PFX PASSWORD name= email= org= | idinfo PFX PASSWORD | trustsigner PAGE XREF
new [W H N] | create FILE.. | scanners | scan device= dpi= mode= source= pages= [ocr=LANG] [at=N]   (new: untitled=1)
ocrlangs | ocr lang= [pages=] [deskew=1]
decorate header|footer|pagenumbers|bates|watermark key=value..   (left= center= right= <<page>> <<pages>> <<date>>;
         prefix= start= digits= suffix= where= align=; text= | image= size= rotate= opacity= color= behind=; pages=)
optimize dpi= quality= [metadata=1]   (answers images= before= after=)
attachments | getattachment NAME FILE | addattachment FILE [description=] | delattachment NAME
replacepages PAGES FILE [START [PW]] | addlink PAGE RECT uri=|page= | dellink PAGE RECT | setoutline toc=..
annot PAGE stamp rect= stamp=Approved|Draft|.. | reply PAGE XREF TEXT | setstatus PAGE XREF STATE | thread PAGE XREF
speak [TEXT [rate=]]              read out loud (espeak-ng, else spd-say); no text: stop
```

- **An engine a document.** A request "@N<TAB>..." goes to engine process
  N (`sg-pdf --serve`, started by the bridge when first named, at most 32;
  "@N<TAB>quit" ends it; all end with the bridge). SG PDF gives each tab one,
  so a document's memory goes with its tab and a crash takes only it; an
  idle engine sleeps in read (about 60 MB resident, mostly shared). Without
  "@N" the bridge's own engine answers, as before. Gate: pdf-pro-test.py's
  last section; mutant ENGINES (SG_PDF_MUTANT_ONE_ENGINE=1 routes all to one).
- **Forms.** Fields are standard AcroForm fields; formats and
  calculations are the standard scripts (AFNumber_Format, AFDate_FormatEx,
  AFSpecial_Format, AFSimple_Calculate, simplified field notation between
  BVCALC/EVCALC) with /CO, so other readers format and compute the same.
  MuPDF runs no form JavaScript: `sgpdf_forms` evaluates them -- a value
  typed is checked against the format (letters in a number field, a date
  that is not one: refused), stored as typed (numbers plainly, dates in the
  field's pattern), shown formatted (the appearance; /V keeps the value),
  and every calculated field is computed again after each change. Radio
  buttons of one name are made kids of one field. PyMuPDF takes "" for "no
  change": an emptied field is set by hand (`clear_value`). Auto-detect:
  underscores, rules, empty boxes and table cells (named after their
  column), small squares (check boxes), "Label:" with room after it; a
  label with "date" makes a date field, "signature" a signature field.
- **Signatures** are our own (python3-cryptography + python3-asn1crypto;
  pyHanko is not in Debian): adbe.pkcs7.detached with PAdES's signed
  attributes, appended as an incremental update by hand (objects, an xref
  table or stream as the file has, the trailer), so the file before stays
  byte for byte and earlier signatures stay valid; a dirty document is
  first written whole. Checking: digest, signature against the signer's
  certificate, coverage, then the path to the system's roots or the
  person's trusted certificates (~/.config/sg-pdf/trusted) with
  python3-pyhanko-certvalidator. poppler's pdfsig agrees (the gate).
  Encrypted documents are not signed (yet).
- **OCR**: OCRmyPDF (`--skip-text`, or `--force-ocr --deskew`), languages
  from `tesseract --list-langs` (tesseract-ocr-LANG packages; English is a
  Depends). **Create**: pictures (convert_to_pdf), text files (monospaced),
  PDFs, office documents through SG Office's x2t
  (/usr/lib/sg-office/engine/x2t, fonts by its allfontsgen) else
  LibreOffice if installed. Scanning: SANE's scanimage.
- **Find** checks MuPDF's plain text of a page first; only pages with a hit
  get the per-character pass (600 pages: seconds, not minutes).
- Gate: **`test/pdf-pro-test.py`** (everything above through `--serve`,
  checked with pdftotext, pdfsig, qpdf and a fresh MuPDF) with
  **`test/pdf-pro-mutants.sh`** (calculation, keystroke check, detection,
  radio groups, the signed digest, the incremental append, the checker,
  OCR, decorations, attachments: each mutant must fail it).

- **True redaction.** Marks are Redact annotations (they survive other
  edits and undo). Apply runs MuPDF's redaction with text removed, image
  **pixels** blanked, vector paths touching a mark removed -- form XObjects
  included -- and then draws again, exactly, the parts of touched
  rectangles and straight lines outside the marks (table rules and
  backgrounds survive); a path with curves is not cut but removed whole (its
  outline could carry lettering). Comments, links and fields over a mark go
  too. `save` is always a full rewrite with unreferenced objects collected
  (garbage=3), never incremental, and the in-memory document is reopened
  from the saved file (a garbage-collecting save renumbers objects under
  MuPDF's caches). `sanitize` removes metadata/XMP, attachments,
  JavaScript/OpenAction/AA, links, invisible text (render mode 3, our own
  tokenizer, page streams and forms), hidden layers' marked content and
  XObjects (then /OCProperties), comments, bookmarks, thumbnails.
- **Undo** is whole-document snapshots (`tobytes`, encryption kept), 40
  levels or 512 MB.
- **Fonts for new text**: the block's own font when it is embedded *whole*
  and has every character (a subset's missing glyphs would vanish), else
  fontconfig's match for the family (Arial -> Liberation Sans, Calibri ->
  Carlito, ...), else DejaVu/Noto CJK for the characters, else base-14.
- **Export to Word** is reflowed: paragraphs, runs with font, size,
  bold/italic, colour, pictures and page breaks; tables, columns and exact
  positions are not rebuilt (no reliable open-source converter is in Debian).
- `SG_PDF_TRACE=<file>` logs each request (passwords not logged).
- **Gates: `test/pdf-test.py`** (the viewer's protocol, above) and
  **`test/pdf-edit-test.py`** (every editing request through `--serve`,
  results read from outside: pdftotext, `qpdf --check` on every saved file,
  qpdf's uncompressed dump for raw searches -- literal, hex and UTF-16 -- and
  a fresh MuPDF; poppler's GI too for annotations and fields). Its
  redaction fixture (`test/pdf_fixtures.py`) writes the secrets as literal
  strings, so the raw search is a real test (the positive control finds
  them before). Both in `make lint`; they skip 77 without MuPDF.
  `--thumbnail FILE SIZE OUT` (File Explorer's PDF thumbnails, wine-sg
  0244) and `--info FILE` are as before. sg-shell's `test/pdf-check.sh` and
  `test/pdf-editor-check.sh` are the Windows side.

## Office's work-account sign-in: sg-wam-msal and sg-wam-redirect

Microsoft 365 Apps signs a work or school account in through the Web Account Manager.
wine-sg (patches 1477-1479; its `docs/office-work-account-signin.md` is the full story) answers Office's
token requests by running `/usr/bin/sg-wam-msal` (or the native program `SG_WAM_HELPER` names -- the
test stub): one JSON request on standard input, one `SGWAM-RESULT:<json>` line out. The program asks
Microsoft's own MSAL (`python3-msal`); the sign-in page is the real one, in the person's browser, so
no password ever passes through us. The token cache is `~/.local/share/stained-glass/wam/msal-cache.bin`
(0600).

What had to be exactly right, because Office's MSAL throws the whole sign-in away otherwise:

- **The redirect.** Office's application registration (`d3590ed6-52b3-4102-aeff-aad2292ab01c`) accepts no
  `http://localhost` redirect (`AADSTS50011`), but does accept
  `ms-appx-web://Microsoft.AAD.BrokerPlugin/<client id>`. The browser ends there; `sg-wam-redirect`
  (the handler of `x-scheme-handler/ms-appx-web`, the default in `sg-mimeapps.list`) passes the URL to
  the waiting `sg-wam-msal` over a 0600 socket in `$XDG_RUNTIME_DIR`. Firefox asks "Open link?" the
  first time; "always allow" in that prompt removes it.
- **Every answer carries an id token, client info and scopes**, a cached one too. MSAL returns them only
  for a fresh sign-in, so `fill_from_cache` takes them from its cache (client info is
  `base64url({"uid","utid"})`, which is how the account id is made).
- **Office names its account as `O.<base64 protobuf>`** in the login hint (field 1 the object id, field 2
  the tenant id), not as an e-mail address. An account it names that is not signed in is "no account":
  never another account's token, even when only one is signed in.
- `openid`, `profile` and `offline_access` are MSAL's own; passing them to MSAL is an error.

Not done: a personal Microsoft account (`consumers`) -- silent requests answer "interaction required";
two interactive sign-ins at once share the one socket; two helpers can overwrite each other's *new*
tokens in the cache (the next request refreshes them); a tenant that requires a compliant or joined
device refuses the token (`AADSTS53000`/`53003`). `test/wam-msal-test.py` is the gate (no network;
exit 77 without python3-msal).

## Voice typing: sg-dictate (Win+H)

`speech/sg-dictate` (Python, `/usr/bin/sg-dictate`) and `speech/sgspeech.py`
(`/usr/lib/stained-glass/speech/`) are voice typing's engine: **NVIDIA
Parakeet TDT 0.6B v3** (int8 ONNX, CC BY 4.0 -- the Control Panel page
carries the attribution) on the CPU through Debian's `python3-onnxruntime`,
with **Silero VAD v5** (MIT) finding where speech starts and stops. The
Windows side is sg-shell's `sg-dictate.exe` (the toolbar) and Control Panel >
Speech Recognition. Explorer's Win+H runs `sg-dictate.exe /toggle` (wine-sg
0092), found through App Paths.

- **Our own decoder, not onnx-asr.** Debian does not package onnx-asr, so
  `sgspeech.py` does NeMo's 128-band log-mel (checked against onnx-asr's
  filterbank to 3e-8) and TDT greedy decoding itself; it transcribes exactly
  as onnx-asr does. Debian's onnxruntime prints ~570 lines of "Schema error"
  when it makes its first session: harmless, and `_Quiet` keeps them off
  stderr.
- **The packaged model comes first.** sg-image's `speech-model/build-deb.sh`
  makes `sg-speech-model-parakeet` (the files, `NOTICE` and the `.verified`
  stamp under `/usr/share/stained-glass-speech/parakeet-tdt-0.6b-v3-int8/`).
  When that stamp exists, `model_path()` is there and `model_installed()` is
  true; `--status` adds `SOURCE packaged|downloaded <dir>`; `--download` (and
  sg-speechd's) has nothing to do; `--remove` refuses (exit 4; sg-speechd
  `ERROR unsupported`), naming the package -- dpkg owns it. **`fetch_model`
  skips only when asked** (`skip_if_packaged=True`, as `--download` and
  sg-speechd ask).
  `SG_SPEECH_PACKAGED_DIR` moves it for the gate.
- **Otherwise the model is downloaded.** `sg-speechd.socket`
  (`/run/stained-glass-speech/speechd.sock`, 0666, `Accept=yes`) runs
  `sg-dictate --serve` as root per request: members of `sgwine` (anyone with
  a Windows session) may `download`, an `sg-admins` member may `remove`.
  The model comes out of the package file our repository publishes
  (`sgspeech.PACKAGE_URL`, pinned by size and SHA-256; 467 MB): downloaded,
  resumed with HTTP ranges, and only the files in `sgspeech.FILES` taken out
  of it, each checked by SHA-256. **Nothing is installed and no package script
  runs**: this socket answers any user, and installing packages is an
  administrator's (sg-admind's `apt-install`). The Hugging Face revision the
  files came from is gone (404, 2026-12). Tries end: at once on a 4xx, after
  six that brought nothing otherwise, with a message for the person in
  `status`. A download that was killed or lost its power cannot say so itself:
  its lock is gone, and `sg-dictate --settle` (the service's `ExecStopPost`,
  the socket's `ExecStartPre` at boot) then writes that it was interrupted;
  the next one goes on from `package.deb.part`. `speech/model-info.py` makes
  `/usr/lib/stained-glass/speech/model.info` (sizes) of the pin for sg-shell's
  Speech page. Gate: `test/speech-model-test.py` (in lint, with mutants). Into
  `/var/lib/stained-glass-speech/parakeet-tdt-0.6b-v3-int8/` (`.verified`
  when complete; 642 MB). Progress goes to `status` there (`STATE`, `DONE`,
  `TOTAL`, `MESSAGE`), which the Control Panel reads. **Not under
  `/var/lib/stained-glass`**: that belongs to the SYSTEM account, which could
  swap the directory for a link under root's feet.
- **The bridge.** Wine gives the toolbar no AF_UNIX and no pipes to a native
  program, so it re-launches itself as `sg-dictate --bridge wine <itself>
  --bridged /toggle` (as sg-netctl's bridge). Down: JSON lines, `{"cmd":
  "start", "continuous", "spoken", "auto", "fillers", "numbers", "fresh",
  "mic", "tail", "language", "partials"}`, `stop` (what was said is still
  typed), `cancel`, `preload`, `unload`, `quit`. Up: `STATE
  loading|listening|idle|nomodel|nomic ...|error ...`, `LEVEL 0-100` (10 a
  second), `PARTIAL <JSON string>` (the utterance so far: shown, never typed;
  `""` clears it), `TEXT <JSON string>` (the final, which replaces the
  partial), `CMD delete|undo` (spoken commands the toolbar carries out).
- **Partial results while speaking.** While the VAD is in speech, the
  utterance so far is recognised again every 0.5 s of new speech (the first
  after 0.4 s) -- or every twice what the last partial took, so a slow or busy
  machine gets fewer, never a backlog. Partials share the recogniser thread
  with finals and are one slot deep (only the newest is kept); a partial of
  an utterance that has meanwhile finished (a serial number per utterance)
  is dropped, so none arrives after its final. Cost measured: 0.1 s for 0.4 s
  of speech, ~0.9 s for 11 s. `--listen --partials` prints them on stderr.
- **Audio** is `parec` (PipeWire's Pulse server) at 16 kHz mono, else
  `pw-record --raw`. Audio heard while the model loads is kept (up to a
  minute), so the first words after Win+H are not lost. Utterances end after
  700 ms below the VAD's lower threshold, and are cut at 20 s. Not
  continuous: listening stops after the first utterance, or 8 s of silence;
  continuous: after 120 s of silence.
- **Text rules** (`postprocess`): the model punctuates and capitalises by
  itself; spoken marks ("comma", "period", "question mark", "new line", "new
  paragraph", quotes, brackets...) replace whatever the model put around them;
  fillers (um, uh, er, hmm...) go; spoken numbers of two words or more, or ten
  and over, become digits (English only).
- **Languages**: English, German, French, Spanish tables
  (`SPOKEN_PUNCTUATION_BY_LANG`, `FILLERS_BY_LANG`, `COMMANDS_BY_LANG`),
  chosen by Control Panel's Language (`en-US`, `de-DE`, `fr-FR`, `es-ES`;
  `--language` on the command line); `auto` guesses each utterance's language
  from frequent words, the tables' phrases and letters (`detect_language`,
  English when in doubt). Phrases match with or without accents, hyphens or
  spaces ("linea", "point virgule"). German quotes are „...“ (so “ closes),
  French puts a space before ? ! : ; and inside « », Spanish gets its ¿/¡
  opener added to a sentence that lacks it. "Punkt"/"point"/"punto" are
  marks only as whole words (the model sometimes glues German words:
  "Testpunkt" stays).
- **Spoken commands** (`command()`): an utterance that is *only* "delete
  that"/"scratch that", "undo that", "stop listening" (and "das löschen",
  "rückgängig machen", "Diktat beenden"; "efface ça", "annuler", "arrête
  d'écouter"; "borra eso", "deshacer", "deja de escuchar"...) is a command,
  never text, under the spoken-punctuation setting. `delete` and `undo` go to
  the toolbar (`CMD`); `stop` stops listening (`STATE idle stopped`).
- **espeak-ng for the gates**: its German "Komma" is heard as "Toma" (say
  "Kommar"); its French "point" is rarely heard ("virgule" is). `join` puts a space between utterances, none after
  a line break or before punctuation; the toolbar sends the character before
  the caret (`tail`) when the focus is an Edit or RichEdit.
- **Privacy:** nothing heard is written anywhere or logged (the log says
  "recognised 3.3s of audio in 0.25s", never what); the only network access
  is sg-speechd's download.
- **Other modes:** `--transcribe-file WAV...` (the gate's), `--listen
  [--once] [--seconds N]`, `--mics [--out FILE]`, `--meter FILE` (Test
  microphone: `LEVEL n` in FILE until `FILE.stop`), `--status`,
  `--download`, `--remove`. `SG_SPEECH_DIR`, `SG_SPEECH_MODEL` (a model
  directory, skipping the machine's), `SG_DICTATE_AUDIO_FILE` (a WAV instead
  of the microphone, at real time) exist for the gates.
- **Gates:** `test/dictate-test.py` (in `make lint`: text rules, the mel
  bank, who sg-speechd lets do what -- a mutant that lets everyone download
  fails it) and `make test-dictate` (`test/dictate-e2e.sh`: espeak-ng speech
  through the real model -- words, spoken marks, no fillers, digits, two
  utterances split by a pause, `--once`; skips 77 without the model, which it
  downloads to `~/.cache` when it can) -- plus German/French/Spanish marks
  (and `auto` on German), partial results that grow on a long sentence
  (`--listen --partials`), and "delete that" as a command. dictate-test.py
  also runs the real `Dictation` with a stand-in recogniser and VAD: partials
  before the final and never after it, exactly one final, none when not
  asked, German marks and "Das löschen"/"Diktat beenden" as commands. Seen
  red: German table removed (6), partials sent as TEXT (3), no partials (2),
  no commands (1), language ignored (21). sg-shell's `test/dictate-check.sh`
  is the Windows side, and runs this engine too when a model is at hand.
- **Measured** (i7-8086K, 8 threads): model load 2 s and ~0.7 GB resident
  (1.3 GB with onnxruntime's weight pre-packing, now off); recognition at
  ~0.08 x real time (3.3 s of speech in 0.3 s); the VAD while listening
  0.5% of one core. The engine lives while the bar is open; the hold-to-talk
  listener unloads the model after 5 minutes unused.

## Domain controller role (D2)

One image, two roles. `domain/sg-dc-provision` (installed as
`sg-dc-provision`) turns a machine into an Active Directory domain controller:
Samba AD DC with its internal DNS, `samba-tool domain provision
--use-rfc2307`, the realm's `krb5.conf`, the resolver pointed at itself
(`/etc/systemd/resolved.conf.d/50-sg-dc.conf`, stub listener off so Samba has
port 53), `samba-ad-dc` enabled. The image ships every Samba service disabled
(a preset in sg-image) until a role asks. The gates use the test domain
SGTEST.LAN only.

- **Wipe a workstation's Samba databases before provisioning** (Samba's own
  guide says so). Left in place, the caches of the winbind that ran before
  confused the DC's winbindd.
- **A negative idmap answer is cached for a week.** A lookup of a well-known
  SID (Everyone, S-1-1-0) made while the DC was still starting cached "no
  mapping", and every SMB session setup then failed with
  `NT_STATUS_INVALID_SID`. The provisioner waits until `wbinfo --sid-to-gid
  S-1-1-0` answers, flushing the cache (`net cache flush`) until it does.
- **The Administrator password is on samba-tool's command line** for the
  seconds provisioning takes; samba-tool has no other way to take it.

## Domain member (D1)

`domain/sg-domain-join` (installed as `sg-domain-join`) joins an Active
Directory domain, as "Join a domain" does on Windows: DNS pointed at the DC
(`--dc`), `krb5.conf`, a member `smb.conf` (`security = ADS`, rid idmap for
the domain), `net ads join` with the password in `$PASSWD` (never argv),
winbind on. Then sign-in: `pam_winbind` with `krb5_auth` (a ticket at sign-in,
`FILE:/tmp/krb5cc_<uid>`, which Wine's Kerberos/Negotiate use -- single
sign-on for Windows programs), `pam_mkhomedir`, and `sg-domain-groups`
(pam_exec at session open, as root; pam-configs `stained-glass-domain-groups`,
off until the join) putting a signing-in domain user in the Windows system's
group, and Domain Admins in `sg-admins` and `sudo` -- Windows' "Domain Users
are local Users, Domain Admins local Administrators".

- **Not pam_group.** greetd sets the session's groups with `initgroups()`
  after PAM's setcred, which drops pam_group's additions: the session could not
  reach the prefix and ended at once, silently. The group file is what
  initgroups() reads, so sg-domain-groups writes the membership there before
  the session starts. It records what it granted
  (`/var/lib/stained-glass/domain-groups`) and takes away only that, so a
  demotion in the directory applies at the next sign-in.
- **`winbind use default domain = yes`**: domain users are `alice`, not
  `SGTEST\alice`. A backslash in a Unix user name would become a path
  separator in Wine (`C:\users\SGTEST\alice`).
- **The shell's command line reads as bare `explorer.exe /desktop`** on the
  image (see the note under "Things that will bite you"): gates match
  `explorer.exe`, never `/desktop=shell`.
- **Gate:** sg-image's `make domain-test`: two copies of the image on a private
  segment, one provisioned as the DC, the other joined, a domain user signed in
  at the console by typing, SSPI Kerberos from a Windows program
  (`test/sg-sspi-probe.c`), a Domain Admin who is an administrator and a Domain
  User who is not.

## Network drives, home drives and logon scripts

`domain/sg-netmountd.c` (root, one instance per connection through
`sg-netmountd.socket`, `/run/stained-glass-net/netmount.sock`, 0666) mounts
`\\server\share` for whoever asks. The mount is kernel CIFS with
`multiuser,sec=krb5,cruid=<peer uid>` at
`/run/stained-glass-net/unc/<server>/<share>`, and drive letters are symlinks
in `/run/stained-glass-net/drives/<uid>/<x>:`. **The mount grants nothing:**
every user reaching it is a separate SMB session on their own Kerberos
ticket (cifs.upcall finds `/tmp/krb5cc_<uid>`), so the file server decides.
A user with no ticket gets no mount at all. Names are validated: a server is
DNS, NetBIOS or IPv4; a share or directory name is what Windows allows, and
never `.` or `..`. C: and Z: cannot be mapped. `\\DOMAIN\share` (NETLOGON,
SYSVOL) goes to a domain controller found with DNS SRV. A short name gets the
domain's DNS suffix so Kerberos finds `cifs/<fqdn>`. wine-sg 0056/0057 are
the clients; the tab-separated wire format is in wine-sg's CLAUDE.md.

`domain/sg-domain-logon` (pam_exec as root, with sg-domain-groups) reads a
domain user's homeDirectory, homeDrive and scriptPath with `net ads search -P`
(the machine account) at session open. It maps the home drive and records
`\\DOMAIN\NETLOGON\<script>` in the user's drive directory, and
`lib/sg-run-explorer` runs that script hidden as the desktop starts (Windows
does not wait for it either). It also records the logon variables
(USERDOMAIN, LOGONSERVER, HOMEDRIVE/HOMESHARE/HOMEPATH) as `volatile.reg`,
which the session imports into `HKCU\Volatile Environment` first. Drive
letters go when the user's last session ends: `user-runtime-dir@.service`'s
ExecStop (a drop-in), because a session logind ends leaves no PAM close.
The user service manager's own PAM session (`systemd-user`) is skipped.

**A domain user's Windows identity is the domain's.** Before any of that,
sg-domain-logon writes `/run/stained-glass/domain-sids/<uid>` from winbind:
`user <SID> DOMAIN\name`, `group <SID> DOMAIN\group` lines (the primary
group -- from the uid's gid -- first, then `--user-domgroups`), and `name`
lines for the domain's well-known groups the user is not in (512-520, so
ACLs can name them). Root's, 0644, in a 0755 root directory: **wine-sg's
server (0205, `server/token.c`) reads it and refuses one anyone else could
have written** -- the file is an interface, change both together. The
server then gives the uid that SID (token, files, HKCU) and the groups.
Then, as SYSTEM against the machine's running Windows system,
`ProfileList\<SID>` gets `ProfileImagePath=%SystemDrive%\users\<name>`.
If winbind cannot answer, the account keeps a SID of this machine's.

`domain/sg-gpo-user` (Python, root, from sg-domain-logon) is the Group Policy
client for a user. Samba's `get_gpo_list` (machine account) decides which
GPOs apply: the OU chain, link order, enforced links, and security filtering
on the user's token. The files come from SYSVOL **with the user's ticket**:
SYSVOL is mounted for them and read by a child that has dropped to their uid.
Samba's own SMB client (`check_refresh_gpo_list`) failed with
`STATUS_INVALID_PARAMETER_MIX` on a member. Handled: GPP `Drives.xml` (C/U/R/D;
item-level targeting by security group only, and items with other filters
are skipped), `scripts.ini` [Logon] (appended to the logon scripts) and user
`Registry.pol` (to HKCU through sg-polimport).

**Group Policy de-tattoos** (sg_apply_policy). A value a policy set last
time and no policy sets now is deleted on the next apply -- a policy removed
from a GPO, or a local `.reg` dropped from `policy.d`, stops applying. The set
of values policy set is recorded in `$SG_STATE/policy-applied.list`; the
difference from the previous set is deleted. **Only the exact `(key, value)`
pairs policy set are touched** -- never a branch key and never a descriptor,
so a program's own state under a policy branch survives, and the boot-time
protection (which is not re-stamped mid-refresh) is not disturbed. First run
has no state, so nothing is deleted. The same applies to **user policy**
(`sg_apply_user_policy`, HKCU) at login, with per-user state in the user's
home. The delete loop is `set -e` safe (it runs under `set -eu`). Gate:
`test/detattoo-test.sh` (machine and user).

**Machine Group Policy**: `domain/sg-gpo-machine` (root) asks Samba which
GPOs apply to the computer account. It fetches each one's
`Machine\Registry.pol` from SYSVOL with the machine account (`smbclient -P`)
into the machine policy directory as `60-domain-NN-{GUID}.pol`, in
application order, and removes the file of a GPO that no longer applies.
`sg_apply_policy` imports the files as SYSTEM, at boot (sg-services-start)
and from `sg-gpupdate` (gpupdate, root), which `sg-gpupdate.service` runs at
boot (after the network, winbind and the machine's wineserver -- computer
policy at startup, fetched fresh) and `sg-gpupdate.timer` every 90 minutes.
Values a GPO no longer sets are de-tattooed (above).

**Computer startup scripts**: sg-gpo-machine also fetches each GPO's
`Machine\Scripts\scripts.ini` [Startup] entries and the scripts they name
(relative: the GPO's `Machine\Scripts\Startup`; or a UNC path, fetched from
that share with the machine account) into `/var/lib/stained-glass/gpo-startup`,
listed in order in `startup.list` (path TAB parameters). sg-gpupdate runs them
**once per boot** (`/run/stained-glass/gpo-startup-ran`) as SYSTEM with `wine
cmd /c`, ten minutes each, asynchronously to the login screen. A script runs
from a local copy; what it does on the network, it does as the machine's
Windows system, which has no domain credentials yet. Shutdown scripts: not
yet.

**The Start menu and the logon scripts wait for the shell's desktop window.**
A Wine GUI program started before the shell makes Wine create the desktop
itself (a bare `explorer /desktop`). The shell's explorer then found it taken
and exited 0, and the supervisor logged "shell exited cleanly: ending the
session" while the desktop stayed up with nothing watching it. That was the
cause of the "shell shows as bare /desktop" oddity.

## Remote Desktop (RDP in)

`sg-rdp-authd` is pattern B of ADR 0010: the technician types the username and
password into the RDP client before connecting and lands in an unlocked desktop,
as with `mstsc`. `sg-rdpd.service` runs it; it is installed **disabled**, as
Remote Desktop is on Windows. **The switch is the registry's** (ledger i1428,
David 2026-12-13): `HKLM\SYSTEM\CurrentControlSet\Control\Terminal
Server\fDenyTSConnections` (1 off, the default `sg-prefix-init` writes; 0 on),
or Group Policy's `HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal
Services\fDenyTSConnections`, which wins. `sg-remote-desktop apply` (root) reads
system.reg and enables/disables sg-rdpd; `sg-remote-desktop.path` runs it each
time Wine writes system.reg (about 30 s after a change), and at boot. A change of
the switch also turns the firewall's Remote Desktop group on (every network) or
off -- the group is off by default now, as Windows' is. Settings > System >
Remote Desktop writes the value from its elevated copy and then asks sg-admind
for `remote-desktop on|off` (`sg-remote-desktop set`): applied at once, kept as
"pushed" until system.reg, written later, holds it too (the firewall's
registry-push pattern). Wine's `RegFlushKey` does not write the hive, hence the
push. No NLA (below), so Settings has no NLA box. The TLS
certificate is made on first start (`sg-rdp-cert`, `/etc/stained-glass/rdp/`,
key 0600 root) and never overwritten, so an administrator may install their own.

**After PAM says yes, the root monitor finds that user's session** and hands the
RDP side a connection to its compositor's privileged socket (SCM_RIGHTS): the
worker gains exactly that user's session, and only after that user's password
was accepted. A user with no session gets one: `systemd-run` with
`PAMName=stained-glass-remote` (logind session, profile service) runs
`sg-session-start` with `SG_REMOTE=1` -- sg-compositor on the headless backend
at the client's size (`SG_OUTPUT_SIZE`) -- in a seat of its own,
`/run/stained-glass-seat/rdp-<uid>`, with its own `sg-lockd` bound to it, so
Win+L works remotely and sg-brokerd finds it for consent prompts. Disconnecting
leaves the session running; the next login reconnects to it, as on Windows.

A user **signed in at the console** has that session taken over, as on
Windows (E1b). The monitor sends `REMOTE` to the console compositor's control
socket, with one end of a socketpair as the remote connection. The compositor
moves the user's windows to an output of its own; the console goes dark and
deaf except for Ctrl+Alt+Del. When the connection closes, the session goes
back to the console, locked. The stream always captures the newest output,
and its virtual pointer is created on that output. See sg-compositor's
CLAUDE.md. In the gate, the console phase first stops the prefix's
wineserver: a Wine desktop that belonged to a vanished X server makes the next
Wine process on another one die of BadWindow.

**Console shadow (pattern A, E1)**: the console session viewed where it is,
its user still there, as Windows' shadow. The client asks with its
alternate shell: `shadow [user] [/control]` (`xfreerdp3 /shell:"shadow bob
/control"`, an .rdp file's `alternate shell:s:shadow /control`). The
monitor, after PAM: your own console session needs nothing more; another
user's needs the requester in `sg-admins` (`SG_ADMIN_GROUP`) and the person
at the console to say yes -- the monitor asks sg-brokerd (request `@shadow`,
root only), which puts the console on its secure surface (SECURE) and shows
`sg-consent.exe /consent shadow <requester> view|control` ("bob wants to
view your session remotely. Do you accept?", No focused, 30 s then no). Then
`SHADOW view|control` with a socketpair end to the console compositor (see
its CLAUDE.md): an amber frame shows on the console while it lasts; a view
connection is offered no virtual keyboard or pointer (the stream comes up
view-only, `sg_stream_view_only`); disconnecting or Ctrl+Alt+Del at the
console ends it and nothing else changes (no lock, unlike E1b). Not taken
over, no second session, no keyring step.

- **`make test-rdp-shadow`** (`test/rdp-shadow-e2e.sh`) is the gate:
  own-session view (frame on console and client, pixel-exact, client input
  ignored, console keyboard still works, disconnect leaves it unlocked), a
  non-administrator refused unasked, an administrator's request asked on the
  secure surface (stand-in prompt), no -> refused and console as it was,
  yes + /control -> typing and clicks arrive, Ctrl+Alt+Del ends it, unknown
  user refused. With `SG_PREFIX` (a Wine prefix) it also drives the real
  prompt (picture in `build/rdp-shadow-prompt.png`). Gate-only hooks:
  `SG_RDP_TEST_CONSOLE_USER`, `SG_RDP_TEST_ADMINS` (with
  `SG_RDP_SESSION_CMD`), `SG_RDP_BROKER_SOCK`. Mutants:
  `SG_MUTANT_SHADOW_NO_CONSENT` (sg-rdp-authd), `SG_MUTANT_SHADOW_VIEW_INPUT`
  (sg-compositor).
- The monitor serves one request at a time, so a pending consent (up to
  30 s) holds other logins back that long.
- The stream captures the newest output: with several monitors at the
  console that is the last one plugged in, not all of them.

`rdp/sg-rdp-stream.c` is the stream: screencopy frames (pointer drawn in,
`copy_with_damage` paces it), 64x64 tiles compared with the last frame sent,
changed ones as bitmap updates. Input: RDP
scancodes -> winpr virtual keys -> evdev, on a virtual keyboard carrying the
ordinary evdev/us keymap; absolute pointer, buttons, wheel. Everything runs on
the peer's thread, which polls the Wayland fd beside FreeRDP's handles.

- **The codec is planar, our own encoder** (`rdp/sg-planar.c`, written from
  MS-RDPEGDI 2.2.2.5.1 / 3.1.9): RDP 6.0 bitmap compression, lossless (no
  colour loss, no subsampling, no alpha plane -- the NA bit), every scanline
  after the first a vertical delta, RLE-coded; a tile that does not shrink
  goes as raw planes (3 bytes a pixel). Every client since RDP 6.0 decodes
  it for a compressed 32 bpp bitmap update. It is used only when the client
  advertised `DRAW_ALLOW_SKIP_ALPHA` (Windows' client and FreeRDP do) at
  32 bpp; otherwise, or with `SG_RDP_CODEC=raw`, tiles go uncompressed
  (bottom-up BGRA, as since RDP 4). The log says which (`CODEC ...`).
  Measured (64x64 tiles, `build/planar-test bench A.ppm [B.ppm]`): a desktop
  of Settings windows 3.73 MB -> 0.34 MB (10.9x); the photographic default
  wallpaper with icons and taskbar 4.10 MB -> 1.93 MB (2.1x, lossless can do
  little with a photograph); a scrolled page of text in the gate 1.05 MB ->
  0.14 MB (7.4x). The transport's bulk compression still applies on top.
- **FreeRDP 3.15's own planar encoder is broken**, which is why we have ours:
  its delta step drops the sign (`s2c >= 0` on an unsigned byte is always
  true), so any detail comes back streaked, and with an alpha plane the
  FreeRDP client swaps red and blue when DrawAllowDynamicColorFidelity is on
  (`planar_invert_format`) -- NA avoids that path. The delta is stored as
  2d for d >= 0 and 2|d|-1 for d < 0, d being the difference modulo 256 read
  as a signed byte; the decoder adds it back modulo 256.
  `SG_MUTANT_PLANAR_DELTA` reproduces FreeRDP's mistake; `build/planar-test`
  (our encoder through FreeRDP's decoder, edge cases and fuzz) and the gate's
  lossless checks both fail with it.
- **`make test-rdp-stream`** is the gate: a real FreeRDP client on Xvfb into a
  headless session running a Windows program. A wrong password starts nothing;
  the session is the client's size; the client's screen equals the session's
  captured frame **pixel for pixel** (`SG_RDP_FRAME_DUMP`) -- planar over
  gradients and text, again after F5 scrolls the text, and uncompressed in
  the console phase (`SG_RDP_CODEC=raw`); `SG_RDP_STATS` logs bytes per
  frame, and a scrolled page must cost under half its raw size; typing and clicks
  reach the program; disconnect keeps the session, reconnect finds the same
  one; the session ending disconnects the client. `SG_RDP_SESSION_CMD` and
  `SG_RDP_SEAT_ROOT` exist for this gate only.
- **Privilege separation, as in sshd.** At startup, as root, it forks a
  *monitor* that keeps root and does two things: check a credential with
  `sg-rdp-pamcheck`, and for an accepted one, find or start that user's
  session. The RDP side then drops to `sgrdp` (all four UIDs, no supplementary
  groups -- verified) before the listener opens. The TLS key is read into
  memory before the drop and `mlock`ed. A failed guess costs 2s, enforced in
  the monitor, where reconnecting cannot skip it. One worker process serves
  every connection; one per connection would contain a compromised parser to
  the sessions it was given.

**TLS plus PAM, not NLA, for local accounts.** Server-side NLA has to verify the
client's NTLM exchange, which needs every user's NT hash -- the MD4 hashes
Windows keeps in the SAM and pass-the-hash attacks go after. We store none;
PAM checks the password against the normal store. Domain accounts get NLA via
Kerberos in Phase 2, which needs only the machine keytab. Until then a
`DOMAIN\user` login is refused, so it can never fall through to a local
account of the same name.

Things that will bite you:

- **FreeRDP 3's `Logon` hook is not an authentication point under TLS.** It
  runs during negotiation, *before* the client has sent a credential (empty
  identity, `automatic=FALSE`), and the connection continues whatever it
  returns (`libfreerdp/core/peer.c`, `CONNECTION_STATE_NEGO`). The first build
  here let a refused logon through to the session stage. Authentication is in
  `PostConnect`, from the Client Info packet, and every connection starts
  unauthenticated — default deny.
- **The client sends the password only with `INFO_AUTOLOGON`**, which the
  FreeRDP client sets whenever it has a username and password on a TLS
  connection. A client with no credential is refused; showing it the on-screen
  login instead, as Windows RDP does, is the compositor's half.
- **The gate runs PAM for real** under `pam_wrapper`/`pam_matrix`, so it needs
  `libpam-wrapper`. It has been seen to fail: a build that ignores the PAM
  verdict fails with "a refused logon reached the session stage".

## Remote support: a service's helper sees and unlocks the console (pattern A)

ADR 0010 pattern A for Windows remote-support tools installed as services
(VNC servers, AnyDesk): the service starts a helper in the person's session
"as SYSTEM in that session" -- DuplicateTokenEx of its own token,
SetTokenInformation(TokenSessionId, WTSGetActiveConsoleSessionId()),
CreateProcessAsUser -- and the helper captures the screen (lock and sign-in
screens included) and types into it. The pieces:

- **wine-sg 9624**: TokenSessionId is settable by SeTcbPrivilege (SYSTEM) only.
  **9625**: a process started with a token of another session than its
  starter's is exec'd through `sg-elevated-run --system --control
  <seat>/<uid>/control.sock --uid <uid> --` (the person's seat0 directory, a
  Remote Desktop seat, or the sign-in screen's). **9626**: its screen capture
  and SendInput/SetCursorPos go to the compositor's privileged socket
  (SG_COMPOSITOR_PRIV, checked to be served by SG_SESSION_UID).
- **`sg-elevated-run --system`**: only when run by the SYSTEM account itself;
  the program keeps SYSTEM's identity (no SG_ELEVATED_IDENTITY), gets its own
  Xwayland shown by the person's compositor (as an elevated program), and
  SG_COMPOSITOR_PRIV. Wine's connection for the new process (WINESERVERSOCKET)
  is closed in the X server, in the `wine reg import` of apply_user_look and
  in sg-elevated-run itself after the fork: anyone else holding it kept the
  process alive in the server, or took its place.
- **sg-compositor -R** (`SG_SUPPORT_CGROUPS`, default
  `/system.slice/sg-wineserver.service`, sg-common.sh): capture and injection
  on the privileged socket for root and the SYSTEM account's processes in the
  services' cgroup only -- not the lock screen, the consent prompt or an
  elevated program (sg-brokerd's cgroup), which before could capture the lock
  screen. sg-session-start passes it when `sg-compositor -h` lists -R. While
  remote support captures, the amber frame shows (the console shadow's).
- **The sign-in screen** (sg-login-ui): its compositor gets -L/-C/-U/-R in
  `/run/stained-glass-seat/greeter/<uid>/` (tmpfiles, 1770 root:sgwine) -- not
  seat0, which sg-lockd watches.
- The technician types into the real lock screen; the password goes to PAM
  through sg-lockd as at the console. No new credential path.
- **Elevated programs' own control group** (i0635): sg-brokerd.service has
  Delegate=yes + DelegateSubgroup=broker; the broker (as root, before it
  drops) makes `sg-brokerd.service/elevated` and keeps its cgroup.procs open
  (the kernel checks a move against the opener's credentials); each elevated
  program -- launch(), and the monitor's run-as-another-account -- moves itself
  there before exec (fail closed: exit 126 if the group exists and the move
  fails). sg-session-start and sg-login-ui pass sg-compositor
  `-E $SG_ELEVATED_CGROUPS` (sg-common.sh) when it takes it: such a process is
  refused the privileged socket and the lock's commands. Before, an elevated
  program could connect privileged (its window over the lock screen) and send
  UNLOCK -- unlocking the session with no password. Real session (QA VM):
  the elevated program's priv.sock "refused", UNLOCK "ERR not permitted",
  consent prompt and its display unaffected.
- **winlogon.exe** (i0634, wine-sg 9657): sg-lockd starts the stand-in as the
  SYSTEM account in the session it watches (SG_SESSION_UID; `SG_WINLOGON_CMD`,
  "" turns it off), holding its standard input: it ends when the watch does.
  UltraVNC's and AnyDesk's services duplicate its token for their helper, as on
  Windows. A SYSTEM process's descriptor: the person's program and standard
  users get access denied (only SYSTEM / an elevated program). Gate
  `test/winlogon-gate.sh` (QA VM; `make winlogon-probe`); mutant
  `SG_MUTANT_NO_WINLOGON`.
- **The sign-in screen's winlogon.exe** (i0644): as on Windows, the console's
  session has one before anyone signs in. sg-lockd forks (after its drop to
  the machine account, without the PAM monitor's socket) a watcher of
  `SG_GREETER_SEAT_DIR/<greeter uid>/control.sock` only (`SG_GREETER_USER`,
  default sggreet; `SG_GREETER_SEAT_DIR` defaults to `greeter` beside
  SG_SEAT_DIR, "" turns it off), served -- by
  SO_PEERCRED -- by that account; it follows the compositor with SESSION
  (notifications only: WATCH would make it the sign-in screen's lock service,
  and Ctrl+Alt+Del there would isolate with nobody to draw the security
  screen) and keeps winlogon.exe (SG_SESSION_UID = the greeter account) for
  as long as that connection lasts. Same access as the session's: SYSTEM
  only. Gate `test/winlogon-signin-gate.sh` (QA VM, root, nobody signed in:
  11/11; it also restarts greetd); mutant `SG_MUTANT_NO_GREETER_WINLOGON`.

Gate: `test/remote-support-gate.sh` (in a QA VM, as root, someone signed in;
TightVNC 2.8 GPL's MSI as a service, loopback only, `test/rfb-client.py` as
the viewer): the helper is SYSTEM in the services' cgroup for the person's
session, the viewer sees desktop and lock screen, the frame shows, a wrong
password is refused and the right one unlocks; the person's program and
SYSTEM outside the services' cgroup capture black and their SendInput of the
right password does not unlock; another account cannot connect. Negative
mutants: sg-compositor `SG_MUTANT_SUPPORT_ANY_CGROUP` (the stand-in elevated
program captures and unlocks).

## The login screen

`sg-greeter` is a **Windows program**, deliberately. Remote-support tools —
RMM, RDP, ScreenConnect and friends — are Windows programs that attach to the
console session and expect a Windows login screen there. A Linux greeter is
invisible to every one of them, and a fleet machine that cannot be reached when
logged out is not supportable. See
[ADR 0008](https://github.com/Stained-Glass-OS/stained-glass/blob/main/docs/decisions/0008-wine-side-login-and-lock.md).

**It decides nothing.** `sg-greet-bridge` hands what it collects to greetd, and
PAM stays the only authority, so account expiry, lockout and later domain auth
keep working untouched.

**The transport is a pair of inherited pipes**, not a socket. Wine has no
`AF_UNIX` (`socket()` returns `WSAEAFNOSUPPORT` — tested, not assumed), and a
loopback port would be reachable by every local user and need a shared secret
to close that hole again. The bridge creates the pipes and forks the greeter,
so nothing else can connect to it. It has no listening socket at all.

**`make test-greeter` is the gate.** It drives the bridge against a stub that
speaks greetd's real wire format, because the failures worth catching live
there: a length prefix in the wrong endianness, a password that ends the JSON
string early, replies read out of order. Mocking above the protocol catches
none of them. It checks that a wrong password is refused and that **the session
starts with the bridge's configured command, never one the greeter asked for** —
a tampered greeter must not be able to choose what executes.

Things that caught me out:

- **A transparent static never erases what it drew.** Returning `NULL_BRUSH`
  from `WM_CTLCOLORSTATIC` and then changing a control's font leaves the old
  text underneath the new one — two titles in two sizes, which reads as a font
  bug and is a painting one. Fonts are set once, at creation.
- **The greeter must never block on its pipe.** It polls with
  `PeekNamedPipe` from a timer; a login screen that stops repainting while PAM
  thinks is indistinguishable from a hung machine.

## The session keyring (Secret Service)

Every session has a keyring: **gnome-keyring**'s Secret Service
(`org.freedesktop.secrets`), which Linux programs keep passwords in -- Eddie
(AirVPN; without one it said "Unable to talk with OS keyring" and saved the
password in plain text), Chromium and Chrome, VS Code, Element, Thunderbird,
NetworkManager applets: anything using libsecret or `secret-tool`. It is
opened by the sign-in password, as GNOME does. sg-session Depends on
`gnome-keyring`, `libpam-gnome-keyring` and `libsecret-tools`, so installed
machines get it with apt upgrade.

- **Signing in** opens it: Debian's own `/etc/pam.d/greetd` already has
  `-auth optional pam_gnome_keyring.so` and `-session optional
  pam_gnome_keyring.so auto_start`; they were no-ops because the module was
  not installed. At session open, pam_systemd has started the user manager,
  whose `gnome-keyring-daemon.socket` (enabled by the package) listens at
  `$XDG_RUNTIME_DIR/keyring/control`; the module sends the password there and
  the daemon starts and opens (or, the first time, creates) the login
  keyring. D-Bus activates `org.freedesktop.secrets` on the session bus.
- **The first sign-in** needs `sg-keyring-first`: gnome-keyring 48 does not
  publish on D-Bus a login keyring it *creates* through the control socket
  (gkd-login makes it; only collections present at D-Bus start-up or made
  over D-Bus are registered) -- `Collections` lists it, everything else says
  "Object does not exist", and the first secret stored raises a "choose a
  password for the new keyring" prompt. A keyring that exists when the
  daemon starts is fine. So pam_exec (pam-configs/stained-glass-keyring,
  `Auth-Type: Additional`, expose_authtok), after the password is accepted
  and for greetd only, makes it: no `~/.local/share/keyrings/login.keyring`
  -> a daemon of the person's in a private runtime directory with
  `--unlock` and the password (not `--login`: that delays initialisation
  until a later `--start`), stopped as soon as the file is there. Run
  unprivileged it only acts on `SG_KEYRING_FIRST_HOME` (the gate's), never on
  the account's real home.
- **The lock screen** leaves it open (GNOME does too) and reopens it if it
  was closed -- its daemon restarted, or a program locked it:
  `config/pam/stained-glass-lock` has `-auth optional pam_gnome_keyring.so`
  after the password check, and `sg-rdp-pamcheck`, on the console path only,
  puts the person's `/run/user/UID` into the PAM environment (sg-lockd is a
  system service with no `XDG_RUNTIME_DIR`; without it the module cannot
  find the daemon and silently does nothing).
- **Remote Desktop** opens it too. There the password check and the session
  are separate processes: sg-rdp-authd's root monitor checks the password
  (sg-rdp-pamcheck), then starts the session with systemd-run, which has no
  password. So once the session exists (started, reconnected or taken over)
  the monitor runs the same check a second time with
  `SG_PAMCHECK_KEYRING=1`: sg-rdp-pamcheck names the person's runtime
  directory as for the lock screen, and `-auth optional pam_gnome_keyring.so`
  in `config/pam/stained-glass-remote` hands the password to the session's
  daemon through its control socket -- as PAM does at the console. The
  password never leaves the monitor and the PAM helper. A first sign-in over
  Remote Desktop makes the keyring first (sg-keyring-first acts for
  `stained-glass-remote` too). Gates: keyring-test (the real remote PAM file
  opens a locked keyring; first sign-in), rdp-stream-e2e (the monitor's
  second check happens once, after the session exists, and never for a wrong
  password), mutant SG_MUTANT_RDP_KEYRING; sg-image's rdp-test in a VM.
- **Changing your own password** (Settings, Control Panel: "Change your
  password", which asks for the current one) goes through sg-admind's
  `user-password-own` to `sg-password-change` (root): the PAM service
  `stained-glass-password` is `@include common-password`, run with
  **passwd's identity** -- real uid the person's, effective uid root -- so
  pam_unix asks for and checks the current password and applies the password
  rules, and pam_gnome_keyring (in common-password through its
  pam-auth-update profile) re-encrypts the keyring with old and new. Signed
  in, the session's daemon does it; signed out, there is no runtime
  directory and the module would do nothing, so the helper makes a private
  one in /tmp and runs a daemon there for the change (pam_gnome_keyring
  cannot start one under passwd's identity: it drops to the real uid, then
  cannot set the group -- "couldn't setup credentials").
- **An administrator's reset** (chpasswd: `user-password` on another account,
  Setup, the OOBE) cannot re-encrypt the keyring: there is no
  current password to open it with. The person's next sign-in leaves the old
  keyring locked. Windows behaves the same way (a reset loses
  DPAPI-protected saved passwords), and the reset dialog says so. At the
  next sign-in sg-shell's `sg-control64.exe /keyring-signin` (the machine's
  Run key) asks "Saved passwords are locked": unlock them with the password
  used before, or start over; Control Panel > User Accounts > Credential
  Manager offers the same. Its Linux half is **`sg-keyring`** (libexec, run
  as the person in their session; passwords on stdin only): `status`
  (open/locked/none/unavailable), `recover` (OLD NUL CURRENT NUL: the current
  one checked by PAM, service `stained-glass-keyring`, unprivileged
  pam_unix/unix_chkpwd; then gnome-keyring's internal
  ChangeWithMasterPassword re-encrypts the login keyring with it and
  UnlockWithMasterPassword opens it), `reset` (CURRENT NUL: login.keyring
  kept aside as `login.keyring.before-reset-DATE`, never loaded; a new one
  made over D-Bus with label "login" -- the label names the file and object
  -- then labelled "Login", alias default). Without it, gnome-keyring's own
  prompt (gcr-prompter) would appear only when a Linux program asks, saying
  only "The password you use to log in to your computer no longer matches
  that of your login keyring". Gate: `make test-keyring-recover` (mutant
  KEYRING_NOCHECK).
- **Never make a Secret Service client's first message a collection or item
  property read** (Properties.Get/GetAll on /org/freedesktop/secrets/
  collection/... or aliases/...). gnome-keyring 48 registers a client in a
  high-priority idle queued by a message filter, the call goes to another
  idle, and GLib's main loop checks sources with its lock dropped -- the call
  can run first; the getter then fails without a GError and GLib aborts the
  daemon (`gkd_secret_service_get_pkcs11_session: assertion 'client'
  failed`, `invoke_get_property_in_idle_cb: (error != NULL)`). systemd
  restarts it with the login keyring LOCKED: every saved password gone until
  the next sign-in (next83 iso-test, ledger i1646: sg-keyring status at the
  Run key, ~6 s after sign-in). sg-keyring first reads the service object's
  Collections (answered without the client) and only then the collection.
  libsecret clients (Wine's Credential Manager, secret-tool, browsers) start
  with the service object and are safe; `gdbus call` of a collection
  property is not (tests use `sg-keyring status`). Reproduced on a private
  bus by hammering first-message Gets on aliases/default (crash within
  ~30 s). Gate: `make test-keyring-order` (mutant FIRSTREAD).
- `passwd` in a terminal works natively (common-password). Wine's
  `net.exe` has no `net user`, so that is no path to a password.

**`make test-keyring` is the gate** (`test/keyring-test.sh`): a session-like
bus (dbus-run-session; the first sign-in as above) stores and finds a secret
with secret-tool and no prompt; the real stained-glass-lock file
(its password check stood in for) through sg-rdp-pamcheck, without
`XDG_RUNTIME_DIR`, reopens a locked keyring and a wrong password does not; as
root (sudo -n; a temporary account under /var/tmp, removed) sg-password-change
refuses a wrong current password and re-encrypts the keyring signed out and
signed in. `make test-keyring-mutants`: SG_MUTANT_LOCK_KEYRING,
SG_MUTANT_PWCHANGE_RUID, SG_MUTANT_PWCHANGE_RUNTIME, SG_MUTANT_KEYRING_FIRST
each fail it. Part 1 reproduces the first sign-in exactly (fresh home,
sg-keyring-first, a daemon started as the socket unit starts it, opened
through pam_gnome_keyring): starting the test daemon with `--unlock` instead
hides the D-Bus bug -- the first VM run found it. In the VM,
sg-image's boot-test checks secret-tool in the signed-in session and across
lock/unlock, and `make keyring-test` there changes the password and signs out
and in again.

Traps: PAM resolves `@include` in /etc/pam.d even under `pam_start_confdir`;
an application cannot set `PAM_OLDAUTHTOK`/`PAM_AUTHTOK` (`PAM_BAD_ITEM`) --
only a module (pam_unix) can, hence passwd's identity; pam_gnome_keyring's
auth needs `PAM_AUTHTOK` set by an earlier module (pam_permit sets none).

**Windows programs' Credential Manager** (CredWrite/CredRead/CredEnumerate/
CredDelete) keeps credentials in this keyring (wine-sg 1380): a Unix side of
advapi32 loads libsecret in the person's own Wine process and stores each
credential as an item (schema `org.stainedglass.Credential`, attributes
key = folded target, target, type, user, ...; the secret is the blob). The
registry (`Software\Wine\Credential Manager`, only scrambled) is the
fallback with a warning when there is no keyring to use -- no session bus
(SYSTEM's services), or the keyring locked (never a prompt) -- and keeps
logon-session credentials; what it holds moves to the keyring at the next use
with one. Git Credential Manager, sg-mstsc's "Remember me" (TERMSRV/host) and
mapped drives' saved logons all land there; Control Panel's Credential
Manager lists and removes them.

## Bundled Windows applications: PowerShell 7 and Python

`sg-install-apps` installs what the image stages under `SG_APPS_DIR`
(`/opt/sg-apps`) -- upstream PowerShell 7 and CPython Windows builds -- into
`C:\Program Files\PowerShell\7` and `C:\Program Files\Python3xx`, adds them to
the machine PATH, registers Python under PEP 514
(`HKLM\Software\Python\PythonCore\3.xx`) and writes all-users Start-menu
shortcuts (via Wine's `cscript` and `lib/sg-mklnk.js`; Wine has no command-line
`.lnk` writer). `sg-apps-check` is the gate: both found by bare name through
cmd's PATH lookup, versions, exit codes, pip, the registration, and shortcuts
that point at the right program.

- **Real copies, marked `.sg-bundled`**, replaced wholesale when the payload's
  `VERSION` changes. A directory without the marker is someone else's and is
  left alone.
- **pwsh needs a console.** Without one its ConsoleHost throws a
  NullReferenceException; the gate runs it under `script(1)`. From a
  console-less Windows parent, `CREATE_NO_WINDOW` (the RMM/service way) works,
  but default flags do not: Windows would give the child a new console and Wine
  does not. Measured and tabled in sg-image's `docs/packages.md`.

## Staged updates: download now, install on the next reboot

`sg-update-prepare` (run daily by `sg-update-prepare.timer`, randomised across
an hour so a fleet does not arrive at once) asks PackageKit to refresh and
download updates without installing them, then `pkcon offline-trigger` marks
the next boot. That boot enters `system-update.target`, where PackageKit's own
`packagekit-offline-update.service` installs everything and reboots into the
updated system -- before anyone logs in, so nothing is replaced under a running
program. It is the Windows and PureOS pattern and PackageKit's standard
mechanism, not a new one. Updates come from whatever apt sources are
configured.

- **The package starts the timer, never the service.** A postinst that started
  the service would run a network update check inside dpkg on a live system.
  `debian/rules` handles the two units separately for that reason.
- **Third-party sources never block updates.** One repository configured
  twice with different keyrings (SG Store's `mozilla.list` plus Mozilla's own
  instructions' entry) makes apt refuse *every* source ("Conflicting values
  set for option Signed-By"). `lib/sg-apt-sources heal` runs first: one
  keyring per repository, the repeat turned off, malformed third-party lines
  turned off, files backed up to `/var/backups/sg-apt-sources`, each change
  logged. A repository whose key expired or was replaced is published in
  `/run/sg-update/problems` and shown in Settings > Updates; the others still
  update. SG Store's vendor sources go through `sg-apt-sources adopt`, which
  reuses a repository already configured. Gate: `test/apt-sources-test.sh`
  (real apt, scratch root, local signed repositories; two mutants).
- **The gate is sg-image's `make update-test`**: a canary package upgraded from
  a local test repository, asserted *not* installed before the reboot and
  installed after it, with the machine still reaching its login screen.

## Restore points, going back, and converting the system drive (sg-snapshot)

David 2026-10-08: safe updates with rollback, the whole OS on one partition.

**The layout** (`lib/sg-btrfs-layout.sh`, sourced by sg-install, the
conversion and the gates; `bin/sg-snapshot` keeps the same list and
`test/restore-points-test.sh` checks they agree): new installs are **btrfs**
on the one root partition. `@` is the system (`rootflags=subvol=@` on the
command line and in `/etc/kernel/cmdline`, and the default subvolume);
`@home`, `@var-log`, `@var-cache`, `@var-tmp` and `@prefix`
(`/var/lib/stained-glass/prefix`: the machine's Windows programs AND the
users' Windows profiles, C:\users) are subvolumes of their own in the same
pool, mounted from fstab by UUID -- a restore point never takes them back.
`@snapshots/` is a plain directory of the top level, never mounted.

**Restore points** (`sg-snapshot`, Python, root): before every apt run that
changes packages -- `/etc/apt/apt.conf.d/80stained-glass-restore-points`
(DPkg::Pre-Install-Pkgs, version 3: names and versions on stdin) and
`packagekit-offline-update.service.d/50-sg-restore-point.conf`
(ExecStartPre `pre-offline-update`, labelled from PackageKit's
prepared-update; the APT hook a moment later finds that restore point
under 5 minutes old and leaves it). `@snapshots/<id>/snapshot` is
read-only, `info` says what and when, `boot` is a writable copy the boot
menu's "Stained Glass OS -- before the update of <date>" entry starts
(`rootflags=subvol=@snapshots/<id>/boot sg.snapshot=<id>`, on the newest
kernel both in the restore point and on the boot partition). A copy that was
started is made again from its snapshot at the next ordinary start
(`sg-snapshot.service`, `boot`). **Two counts, apart** (0.1.0-183): the last
three taken for updates (apt, the offline update, by hand) and the last two
taken for SG Store installs and removals -- sg-admind runs the Store's apt
with `SG_SNAP_SOURCE=store`, the hook stores `info.source = "store"` and
labels it "SG Store: ...", boot entries "before the SG Store change of
<date>". A point without a source counts as an update's, and a Store install
never replaces ext4's "undo the last update" set. `surplus()` is the pure
rule; when the drive is low (5% or 2 GB) the Store's go first, then the
oldest, never the newest. Never in an update's way: the hook always exits 0.

**Going back** (`rollback ID`; Settings > Recovery through sg-admind's
`restore-point` verb, or "Keep this version" while a restore point runs):
a restore point "before going back" first, `@` renamed `@old-<id>`
(deleted at the next start), the restore point snapshotted into a new `@`
and made the default subvolume, the update's versions kept from apt
(`/etc/apt/preferences.d/sg-went-back`, Pin-Priority -1: a later version
installs), boot entries of kernels the restore point lacks renamed
`*.conf.sg-hidden` (and shown again by a later going back that has them).
Settings reads `/run/stained-glass-snapshot/status` (PENDING rollback: the
mounted root is not the default subvolume).

**Boot entry names start with a capital** (`Sg-restore-<id>.conf`,
`Sg-undo-update.conf`, `Sg-convert.conf`) and carry **no sort-key**:
systemd-boot puts entries with a sort-key first and the rest by name,
highest first, and a capital sorts below every lower-case name, so ours
come last (checked with `bootctl list`). A sort-key put them at the top.
The kernel-install plugin `94-sg-restore-points.install` remakes them when a
kernel comes or goes.

**ext4 machines** (installed before 0.1.0-180): the same hook keeps the
replaced versions of OUR packages (Maintainer "Stained Glass OS"), repacked
with dpkg-repack (zstd) into `/var/lib/stained-glass-rollback/set`;
`undo-update` marks it, and `sg-undo-update.service` (before greetd and the
Windows side) runs `apt-get install --allow-downgrades` (not `--no-download`: apt then refuses local .debs) of
exactly that set (`SG_SNAP_UNDOING=1`: the hook does not keep it again),
pins the undone versions, and says so in the status. The boot menu has
"Stained Glass OS -- undo the last update (<date>)" (`sg.undo-update=1`)
while a set is kept.

**Converting ext4 to btrfs** (Control Panel > System and Security >
Recovery, shown only on ext4): `convert-schedule` checks (fsck state from
tune2fs, 20% or 5 GB free, mains power when there is a battery, installed by
Setup), makes an initrd of the running kernel with mkinitramfs `-d` and a
copy of `/usr/share/stained-glass/convert-initramfs` (MODULES=most when the
boot partition has room, else dep; only this initrd carries
`sg-convert-root` and btrfs-convert), writes `Sg-convert.conf` and
`bootctl set-oneshot`s it. In the initrd (local-premount),
`sg-convert-root`: e2fsck -f -p, btrfs-convert --uuid copy -L, `@` a snapshot
of the converted top level, the other subvolumes reflink-filled and their
places in `@` emptied, fstab, `@` the default subvolume (so the existing
boot entries need no rootflags), the old copy in the top level removed,
`converted` recorded, restart (sysrq b). `ext2_saved` stays until
`convert-keep` -- or **14 days** (0.1.0-183): `convert-expire` (at each start,
in `boot`, and daily by `sg-snapshot-expire.timer`) deletes it and records
`kept <id> auto`; the status says `CONVERT_DEADLINE <days left>\t<date>` while
it can be undone, `KEPT <when>\tauto|you` after, and the Recovery pages show
both. The date is the one `sg-convert-root` recorded (btrfs-convert leaves the
subvolume's creation time empty). `convert-undo` runs `btrfs-convert -r` the same way (the
rollback works with our subvolumes present: tested on loop devices). After
an undo, the first ext4 start removes restore-point entries and hides
kernels the ext4 system lacks.

- **Gates:** `test/restore-points-test.sh` (lint: the APT hook's set, the
  undo entry and apply, pins, the prepared list, convert-check on battery;
  mutants NO_PIN, ANY_PACKAGE, UNDO_LOCKS, UNDO_ONLINE), `make test-snapshot`
  (`test/snapshot-test.sh`, loop devices only: restore points, keep three,
  low space, going back with homes and prefix untouched, the hidden kernel,
  the next start; a real ext4 converted and undone byte for byte; mutants
  KEEP_ALL, CONVERT_NO_SAVED, CONVERT_KEEP_HOME, and, 0.1.0-183, ONE_POOL
  EXPIRE_NEVER EXPIRE_EARLY: Store points kept apart, 3 days = 11 left, 15
  days = kept by itself). restore-points-test also has `surplus()` and the
  expiry as unit tests (mutants ONE_POOL STORE_UNDO EXPIRE_NEVER EXPIRE_EARLY).
- **A start that did not finish shows the boot menu at the next one**
  (`bin/sg-boot-health`, 0.1.0-183; `sg-boot-health.service` early, before
  sysinit; `sg-boot-ok.service` after multi-user and graphical.target + 15 s
  grace, Type=simple). `begin` runs `bootctl set-timeout-oneshot 10`
  (LoaderConfigTimeoutOneShot: systemd-boot shows the menu for 10 s at the
  NEXT start and forgets the variable itself); `ok` removes it. So a panic, a
  hang, emergency mode, a start with no sign-in screen, or a power-off in the
  middle leaves it set and the next start shows the menu with the restore
  points -- until a start succeeds. Not asked for: live media, containers,
  no UEFI, the offline update's start (`/system-update`). Entries and
  loader.conf are untouched (no renaming, unlike `+N` boot counting, which
  stays for a kernel on trial). Gate `test/boot-health-test.sh` (lint;
  stand-in bootctl that behaves as the loader; mutants NO_BEGIN NO_OK
  UPDATE_ARMS UNIT_ORDER NO_WINDOW); the VM gate checks the real variable
  (sg-image restore-points-test).
- **The boot menu is reachable at every start** (0.1.0-188). systemd-boot
  with `timeout 0` hides the menu and polls for a held key for ~0.1 s, so
  nobody could reach the restore points (David's VM). sg-install now writes
  `timeout 3` (5 with another OS on the disk); `sg-boot-health window`
  (postinst, first arrival of 0.1.0-188) changes our own loader.conf's
  `timeout 0` to 3. The failed-start oneshot (10 s) overrides it. Space
  or an arrow key stops the countdown. **Not Esc**: systemd-boot answers it
  with "Press Enter to reboot into firmware interface" (VM-proven).
- **Going back keeps every package of the point from apt** (0.1.0-188). A
  second apt run of the same kind within 5 minutes of a point (PackageKit's
  transaction brings more than the prepared update listed; a drivers run
  beside an update) joined the point without recording its changes, so the
  pin file (`sg-went-back`) lacked them and the updater brought them
  straight back. `merge_changes` now joins them (oldest `old`, newest `new`,
  label rewritten). Gate: snapshot-test (mutant NO_MERGE) and the VM
  `goback` scenario (sg-image).
- **btrfs subvolume sync waits for ever** on a deleted subvolume that is
  still mounted (the old `@` while it is the running root): sg-snapshot
  bounds it (60 s).
- **`SG_SNAP_*`** make every path a test's (see the header).
- **Undo runs inside the start's own transaction** (before greetd): the
  maintainer scripts' `systemctl restart X` waited for X, which waited for
  the undo -- for ever. apt runs with `SYSTEMD_OFFLINE=1` (systemctl leaves
  PID 1 alone), `daemon-reload` after. undo-apply never holds sg-snapshot's
  lock (the postinst's `sg-snapshot status` and the APT hook run inside it),
  and `dh_installsystemd --no-stop-on-upgrade` for sg-undo-update and
  sg-snapshot: the preinst's stop killed the undo half way. apt is not given
  `--no-download` (it then refuses local .debs: "Pathname to install is not
  absolute"); `dpkg --configure -a` first.
- **The conversion's initrd is initramfs-tools without busybox**: klibc has
  no `mv` or `touch`, and btrfs-convert's pthread_cancel loads libgcc_s at
  run time. The hook's command list is the gate's: test-snapshot runs
  sg-convert-root with only those on PATH (`SG_CONVERT_PATH_TAIL`). Its
  messages go to /dev/console (tty0, the last console=), not the serial log.

## Never disable mscoree/mshtml for more than one command

`sg_wine_env` used to export `WINEDLLOVERRIDES=mscoree,mshtml=` to stop Wine's
Mono and Gecko installer prompts. Everything inherits that environment -- the
desktop, every program started from it, the machine's Windows services -- and
with mscoree disabled Wine cannot load a .NET assembly: PowerShell 7 died with
"Could not load file or assembly System.Runtime.dll", and so would any .NET
service or application. The override now lives only in `sg_wine_unattended`,
used for `wineboot --init`; on later boots `sg-prefix-init` starts one Wine
command under it, so an update after a Wine upgrade happens there rather than
inside a user's desktop.

**Log Windows paths with printf, not echo.** dash's `echo` interprets
backslash escapes: `...PythonCore\3.14` printed as an octal control
character, and `...PowerShell\7\...` lost its `\7`. That second one sent a
diagnosis down a false trail (a "missing path component" that was never
there). `sg_log` and the new gates use `printf '%s\n'`.

## Direct3D

`sg-install-d3d` copies DXVK and VKD3D-Proton into the prefix when the image
staged them at `SG_D3D_DIR` (`/opt/sg-d3d`), and `sg-d3d-check` is the gate.
Absent payload is a supported configuration: the prefix keeps Wine's own D3D
and the gate skips.

**64-bit DLLs go to `system32` and 32-bit to `syswow64`.** That is the Windows
layout and the opposite of what the names suggest. DXVK calls its 32-bit
directory `x32` and VKD3D-Proton calls it `x86`; both mean i386.

**Overrides go in HKLM, not HKCU.** Upstream Wine reads `DllOverrides` from
HKCU only, which in a shared prefix means per user — an administrator would
have to write into every existing hive and every future one. `wine-sg` patch
0009 adds HKLM as a machine-wide default. Without that patch the DLLs are
installed and inert, and **nothing reports an error**: Wine just loads its own
builtins.

**The gate creates a real device.** `test/d3d-probe.c` is built as a Windows PE
for both architectures (`make d3d-probe`, needs mingw) and shipped in the .deb,
because the image has no cross-compiler. File and registry checks cannot
distinguish a working installation from an inert one; `D3D11: OK` and
`D3D12: OK` can.

## The S2 gate

`make test-multiuser` (root) runs `bin/sg-multiuser-check`, which encodes the
five clauses of the S2 gate verbatim from the brief. `sg-image`'s
`make multiuser-test` drives the same check against a booted image.

**It is expected to fail — 4 of 5 today — and that is its job.** Clauses 1, 2,
4 and 5 pass on a Wine with `wine-sg`'s `patches/sg` applied, with
`sg-wineserver.service` running. Only clause 3 is open, and it is blocked on a
design decision rather than on code — see issue #8. Do not "fix" it
by weakening a clause. It is deliberately excluded from `make test` and from CI,
because a known-red gate sitting in CI would mask real regressions.

Each clause reports separately, and clauses that cannot yet be attempted say
what blocks them rather than failing bare.

**Run it against a settled prefix.** The gate starts processes as two users; run
straight after `sg-prefix-init` it can race that prefix's wineserver still
shutting down, and report clause 1 failing for a reason that has nothing to do
with the code.

Background: [`stained-glass/docs/s2-wineserver-analysis.md`](https://github.com/Stained-Glass-OS/stained-glass/blob/main/docs/s2-wineserver-analysis.md).

## Single-user assumptions

This package is full of them, deliberately. Every one is tagged
`MULTIUSER-DEBT: D<n>` in the code and listed in
[`stained-glass/docs/multiuser-debt.md`](https://github.com/Stained-Glass-OS/stained-glass/blob/main/docs/multiuser-debt.md).
**If you add another, add it to that list too.** It is the input to S2.

## License

**AGPL-3.0-or-later.** See [ADR 0004](https://github.com/Stained-Glass-OS/stained-glass/blob/main/docs/decisions/0004-licensing.md).

One consequence worth knowing before you write code here: **AGPL-3.0 cannot be
incorporated into Wine, which is LGPL-2.1+.** If you find yourself fixing
something that really belongs in Wine, it does not belong in this repo — it
belongs in `wine-sg` as an upstreamable patch. Writing it here quietly forecloses
sending it upstream.

## Open: domain identity branch (`domain-identity`, not merged)

Branch `domain-identity` (fbe6146, changelog 0.1.0-32 -- renumber to the next
free version when merging): sg-domain-logon writes
`/run/stained-glass/domain-sids/<uid>` and ProfileList\<SID> (wine-sg 0205
gives domain users their real SID), computer GPO startup scripts
(sg-gpo-machine, sg-gpupdate, sg-gpupdate.service at boot). **Requires
wine-sg 10.0-61 (0211, pushed)**: without it, after a domain user signs out
the greeter spins in win32u's reg_empty_key (display keys owned by the
domain's Domain Users) and no one can sign in -- the branch's
`Breaks: wine-sg (<< 10.0-61)` says so. Status: sg-image `make domain-test`
passed 37 checks on wine 10.0-56 but failed at dave's sign-in (that bug);
the re-run with 10.0-61 was not done. Next: rebase the branch, build debs
from worktrees, run the gate with sg-image's uncommitted-then-branched
`test/domain-test.sh` (branch `domain-identity` in sg-image), merge on pass.

## Raw disks and SMART: sg-diskio (i1439)

David 2026-12-13: elevated programs use the disks as on Windows (CrystalDiskInfo,
disk imagers). wine-sg 8426-8430 make the machine's whole disks
`\\.\PhysicalDriveN` in mountmgr with Windows' disk descriptor (SYSTEM and
Administrators all access; anyone else only READ_CONTROL | SYNCHRONIZE |
FILE_READ_ATTRIBUTES, checked by the server at the open). mountmgr runs in the
machine's winedevice.exe as sgsystem -- which cannot read a disk node, send ATA
PASS-THROUGH (CAP_SYS_RAWIO) or read an NVMe log page (CAP_SYS_ADMIN) -- so it
asks `disk/sg-diskio`:

- `open NAME` hands the whole disk read-only over a unix socket (SCM_RIGHTS);
  mountmgr keeps it for raw sector reads;
- `ata NAME REGS SIZE`, `nvme-identify NAME CNS NSID`, `nvme-log NAME LID NSID SIZE`:
  a fixed, read-only list (see the file's header).
- `open NAME rw` (batch 2, wine-sg 8431): the disk read-write -- wine-sg's mountmgr refuses
  writes to the sectors of a volume Linux has (mounted, swap, under LVM/RAID/LUKS), Windows'
  guard for a mounted volume;
- `unmount PART [force]`: FSCTL_LOCK_VOLUME / FSCTL_DISMOUNT_VOLUME -- only mounts under
  /media, /run/media, /mnt (a system mount, swap or a held device is refused); busy fails
  unless forced (MNT_DETACH, a dismount);
- `rescan NAME`: IOCTL_DISK_UPDATE_PROPERTIES (BLKRRPART; a partition in use is not an error);
- `remount PART` (batch 3, wine-sg 8435): mounts again what `unmount` took away, as it was
  (kept in /run/sg-diskio/PART), once the lock is released or the handle closed -- only at the
  /media, /run/media, /mnt places, file systems from a list, always nosuid,nodev.
USB and removable disks are whole raw disks too (wine-sg 8434); SAT for USB bridges goes
through `ata` (a bridge without SAT fails cleanly).

It refuses any uid but sgsystem's before anything else (the Windows system's
processes run with the sgwine group, which every Windows user is in, so file
permissions cannot single SYSTEM out), then names that are not whole disks,
then commands not on the list -- all before the disk is opened. The postinst
sets `cap_dac_read_search,cap_dac_override,cap_sys_rawio,cap_sys_admin+ep` (dac_override:
the disk node read-write) (a dpkg upgrade
replaces the file, so every configure does it again). No disk node's
permissions change.
Gates: `test/diskio-test.sh` (lint; refusals, mutant SG_MUTANT_DISKIO_ANYONE),
wine-sg's `test/rawdisk-gate.sh` (QA VM with an AHCI SATA and an NVMe disk).

## PowerShell's storage cmdlets: powershell/Modules/Storage (i1501)

Get-Disk, Get-Partition, Get-Volume, Get-PhysicalDisk and
Get-StorageReliabilityCounter are our own script module (Storage.psd1/.psm1,
installed to /usr/share/stained-glass/powershell/Modules, linked into the
prefix's C:\Program Files\PowerShell\Modules by sg-prefix-init's
`sg_powershell_modules`). They read wine-sg's root\Microsoft\Windows\Storage
classes (MSFT_Disk, MSFT_Partition, MSFT_Volume, MSFT_PhysicalDisk,
MSFT_StorageReliabilityCounter; wine-sg 8436/8437) through Get-CimInstance,
i.e. wine-sg's own MI layer (dlls/mi, 8438; i1502), as Windows' module reads
them through CIM. WbemScripting COM is only the fallback for a wine-sg without
mi.dll (Get-CimInstance then throws "The type initializer for
...ApplicationMethods threw"); the module checks for system32\mi.dll once
rather than trying CIM and catching -- a caught error still lands in the
caller's -ErrorVariable (Get-StorageReliabilityCounter's gate counts them).
Why CIM first: wbemprox locks a table to the thread holding any object of it,
and WbemScripting objects in a PowerShell session live until .NET collects
them -- CIM hands back copies and holds nothing. WbemScripting returns a
uint32 0xffffffff as -1, hence ConvertTo-SGUInt32 (harmless on CIM's uint32).
Gates: test/psmodules-test.sh (lint), wine-sg test/storageps-gate.sh (QA VM).

## Packet capture: sg-netcap (i1517)

David 2026-12-14: "match Npcap's admin only" -- Npcap's "Restrict Npcap driver's access
to Administrators only": elevated programs capture, everyone else is refused. On Linux an
AF_PACKET socket takes CAP_NET_RAW, which no account has (nor wine, nor wineserver, nor a
pcap group). `capture/sg-netcap.c` (libexec, file capability `cap_net_raw+ep`, set by the
postinst at every configure) does one thing for the SYSTEM account only -- it refuses any
uid but sgsystem's before anything else:
- `capture IFACE SNAPLEN PROMISC`: stdout must be a socket or a pipe; writes a pcap stream
  (header: Ethernet, or raw IP for an interface without a link layer), then the interface's
  packets, until the reader goes away (it also polls stdout for POLLHUP, so a capture ends
  without traffic); PROMISC 1 is PACKET_MR_PROMISC (the kernel undoes it at close; no
  CAP_NET_ADMIN needed);
- `list`: the interfaces one may capture on.
wine-sg 8464 (wpcap's unix side): when libpcap is refused, an elevated program's capture is
started through sg-netcap and read as a savefile; anyone else gets Npcap's "Error opening
adapter: Access is denied." Live views (Wireshark, tshark reading dumpcap's growing file) also
needed wine-sg 8465 (msvcrt: binary-mode EOF is not sticky).
Gates: `test/netcap-test.sh` (lint; refusals, mutant SG_MUTANT_NETCAP_ANYONE), wine-sg's
`test/netcap-gate.sh` (QA VM).

## Programs' own firewall rules (i1480)

David 2026-12-14: "Windows style". Rules elevated programs add with INetFwPolicy2 / netsh
advfirewall (wine-sg 0792, 1501, 1502, 8463 `set rule`) are filed by Wine under
`System\ControlSet001\Services\SharedAccess\Parameters\FirewallPolicy\FirewallRules` --
Wine's CurrentControlSet is a link key -- and sg-firewall read only the CurrentControlSet
spelling, so a rule was in force only while pushed and vanished when wineserver wrote
system.reg (~30 s). Both spellings are read now (CONTROL_SETS), for the rules and the
FirewallPolicy profile settings. A standard user, or an administrator who has not elevated,
cannot add, change or remove one: the key's descriptor refuses them (netsh: "requires
elevation"; INetFwRules: E_ACCESSDENIED). Gates: firewall-test.py (Wine's ControlSet001 file;
mutant FW_CCS_ONLY), wine-sg's `test/fwrulesusers-gate.sh` (QA VM) and `test/fwnetsh-gate.sh`.
