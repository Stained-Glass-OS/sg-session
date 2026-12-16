#!/usr/bin/python3
# Unit gate for sg-settingsctl, the native half of Settings: stand-in pactl,
# bluetoothctl, wlr-randr, wlsunset, swayidle and apt record what they are
# asked; the checks are the answers Settings parses, the exact commands run,
# and every refusal (bad names, out-of-range numbers, option smuggling).
#
# SPDX-License-Identifier: AGPL-3.0-or-later
import json
import atexit
import os
import re
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
CTL = os.path.join(HERE, "..", "bin", "sg-settingsctl")
FAILS = 0


def check(what, ok, detail=""):
    global FAILS
    print("%s  %s%s" % ("PASS" if ok else "FAIL", what, "" if ok else ": " + str(detail)))
    if not ok:
        FAILS += 1


tmp = tempfile.mkdtemp(prefix="sg-settingsctl-")
tools = os.path.join(tmp, "tools")
os.makedirs(tools)
LOG = os.path.join(tmp, "calls.log")
BTSYS = os.path.join(tmp, "sys-bluetooth")
os.makedirs(os.path.join(BTSYS, "hci0"))
os.environ["SG_SETTINGSCTL_BTSYS"] = BTSYS

SINKS = [
    {"name": "alsa_output.pci-0000_00_1f.3.analog-stereo", "description": "Speakers (Built-in Audio)", "mute": False,
     "volume": {"front-left": {"value_percent": "40%"}, "front-right": {"value_percent": "42%"}}},
    {"name": "bluez_output.AA_BB.1", "description": "Headphones", "mute": True,
     "volume": {"mono": {"value_percent": "100%"}}},
]
SOURCES = [
    {"name": "alsa_input.pci-0000_00_1f.3.analog-stereo", "description": "Microphone (Built-in Audio)", "mute": False,
     "volume": {"front-left": {"value_percent": "65%"}}},
    {"name": "alsa_output.pci-0000_00_1f.3.analog-stereo.monitor", "description": "Monitor of Speakers",
     "mute": False, "volume": {}, "properties": {"device.class": "monitor"}},
]
OUTPUTS = [{"name": "Virtual-1", "description": "QEMU Monitor", "scale": 1.0, "modes": [
    {"width": 1920, "height": 1080, "refresh": 60.0, "preferred": True, "current": True},
    {"width": 1280, "height": 720, "refresh": 59.94, "preferred": False, "current": False}]}]


def stand_in(name, body):
    path = os.path.join(tools, name)
    with open(path, "w") as f:
        f.write("#!/bin/sh\necho \"%s $*\" >> %s\n%s\n" % (name, LOG, body))
    os.chmod(path, 0o755)


with open(os.path.join(tmp, "sinks.json"), "w") as f:
    json.dump(SINKS, f)
with open(os.path.join(tmp, "sources.json"), "w") as f:
    json.dump(SOURCES, f)
# the programs playing: a Windows program (its session at -6 dB, 79%) and a Linux one, muted
SINK_INPUTS = [
    {"index": 86, "mute": False, "volume": {"front-left": {"value_percent": "79%"}, "front-right": {"value_percent": "79%"}},
     "properties": {"application.name": "spotify.exe", "application.process.id": "4242", "media.name": "audio stream #1"}},
    {"index": 91, "mute": True, "volume": {"mono": {"value_percent": "100%"}},
     "properties": {"application.name": "Firefox", "application.process.id": "5151"}},
]
with open(os.path.join(tmp, "sink-inputs.json"), "w") as f:
    json.dump(SINK_INPUTS, f)
with open(os.path.join(tmp, "outputs.json"), "w") as f:
    json.dump(OUTPUTS, f)
stand_in("pactl", """case "$*" in
  "--format=json list sinks") cat %(t)s/sinks.json ;;
  "--format=json list sink-inputs") cat %(t)s/sink-inputs.json ;;
  "--format=json list sources") cat %(t)s/sources.json ;;
  "get-default-sink") echo alsa_output.pci-0000_00_1f.3.analog-stereo ;;
  "get-default-source") echo alsa_input.pci-0000_00_1f.3.analog-stereo ;;
esac""" % {"t": tmp})
stand_in("bluetoothctl", """[ $# -eq 0 ] && while read -r line; do
  echo "bluetoothctl> $line" >> %(log)s
  case "$line" in
    "agent "*) echo "Agent registered" ;;
    pair*) echo "Attempting to pair with ${line#pair }"; printf '[agent] Passkey: 4321\\n'; sleep 2; echo "Pairing successful" ;;
    trust*) echo "Changing ${line#trust } trust succeeded" ;;
    connect*) echo "Connection successful" ;;
    quit) exit 0 ;;
  esac
done
case "$1" in
  show) [ -f %(t)s/no-bt ] && echo "No default controller available" || printf 'Controller 00:11:22:33:44:55 (public)\\n\\tPowered: yes\\n' ;;
  devices) echo "Device AA:BB:CC:DD:EE:01 Travel Mouse"; echo "Device AA:BB:CC:DD:EE:02 Headphones" ;;
  info) [ "$2" = AA:BB:CC:DD:EE:02 ] && printf '\\tPaired: yes\\n\\tConnected: yes\\n' || printf '\\tPaired: yes\\n\\tConnected: no\\n' ;;
esac""" % {"t": tmp, "log": LOG})
stand_in("wlr-randr", "[ \"$1\" = --json ] && cat %s/outputs.json; exit 0" % tmp)
# (the X server's primary output, which Wine takes for the main display)
stand_in("xrandr", """case "$*" in
  --listmonitors) p=$(cat %(t)s/primary 2>/dev/null); echo "Monitors: 3"
    i=0; for n in DP-1 DP-2 HDMI-A-1; do [ "$n" = "$p" ] && s='*' || s=''; echo " $i: +$s$n 1920/530x1080/300+0+0  $n"; i=$((i+1)); done ;;
  "--output "*" --primary") echo "$2" > %(t)s/primary ;;
esac""" % {"t": tmp})
# sg-netctl's client (sg-netd decides): metered DEVICE [yes|no|auto]
stand_in("sg-netctl", """echo "sg-netctl $*" >> %(log)s
case "$1 $2" in
  "metered eth0") echo "METERED-SET ${3:-auto}"; [ "${3:-auto}" = yes ] && echo "METERED yes" || echo "METERED guess-no"; echo OK ;;
  *) echo "ERROR notfound no adapter called $2"; exit 1 ;;
esac""" % {"t": tmp, "log": LOG})
stand_in("wlsunset", "exec sleep 300")
stand_in("swayidle", "exec sleep 300")
stand_in("wlopm", "")
stand_in("sg-lockctl", "echo 'OK locked'")
stand_in("systemctl", "[ -f %s/polkit-no ] && { echo 'Access denied' >&2; exit 1; }; exit 0" % tmp)
stand_in("busctl", """case "$*" in
  *HasAccelerometer) [ -f %(t)s/no-accel ] && echo 'b false' || echo 'b true' ;;
  *CanSuspend) echo 's "yes"' ;;
  *CanHibernate) echo 's "challenge"' ;;
esac""" % {"t": tmp})
# the accelerometer (iio-sensor-proxy's monitor-sensor): held upright, turned to
# its left side up, then upside down
stand_in("monitor-sensor", """echo "    Waiting for iio-sensor-proxy to appear"
echo "=== Has accelerometer (orientation: normal, tilt: vertical)"
sleep 0.3; echo "    Accelerometer orientation changed: left-up"
sleep 0.3; echo "    Accelerometer tilt changed: tilted-down"
sleep 0.3; echo "    Accelerometer orientation changed: bottom-up"
exit 0""")
stand_in("dpkg-query", """case "$*" in
  *libfoo1) printf 1.2-3 ;;
  *wine-sg) printf 10.0-37 ;;
  *wine-sg-data) printf 10.0-37 ;;
esac""")
stand_in("apt", """cat <<EOF
Listing...
libfoo1/stable-security 1.2-3+deb13u1 amd64 [upgradable from: 1.2-3]
wine-sg/trixie 10.0-38 amd64 [upgradable from: 10.0-37]
EOF""")

ENV = dict(os.environ, SG_SETTINGSCTL_TOOLS=tools, XDG_CONFIG_HOME=os.path.join(tmp, "config"),
           XDG_RUNTIME_DIR=os.path.join(tmp, "run"), WAYLAND_DISPLAY="wayland-test",
           SG_SYSTEM_UPDATE=os.path.join(tmp, "system-update"), SG_UPDATE_STATE=os.path.join(tmp, "sg-update"),
           PATH="/usr/bin:/bin")
os.makedirs(ENV["XDG_RUNTIME_DIR"])


# stop everything the test started, whatever happens: each helper is a
# session of its own (start(): start_new_session), so its whole group goes --
# device-sounds-run's udevadm monitor too. Only sg-nightlight and sg-idle
# were stopped, so every run left a real "udevadm monitor" (and the
# device-sounds watcher) running for ever (74 found on the host, 2026-10-09).
def stop_helpers():
    rd = ENV["XDG_RUNTIME_DIR"]
    for name in os.listdir(rd) if os.path.isdir(rd) else []:
        if not name.endswith(".pid"):
            continue
        try:
            with open(os.path.join(rd, name)) as f:
                pid = int(f.read())
            os.killpg(pid, 15)
        except (OSError, ValueError):
            pass


atexit.register(stop_helpers)


def ctl(*args, env=None):
    """(exit code, lines) through --out, as the Windows side reads it."""
    out = os.path.join(tmp, "answer.txt")
    if os.path.exists(out):
        os.unlink(out)
    r = subprocess.run([sys.executable, CTL] + list(args) + ["--out", out], env=env or ENV,
                       capture_output=True, text=True, timeout=60)
    try:
        with open(out, encoding="utf-8") as f:
            return r.returncode, f.read().splitlines()
    except OSError:
        return r.returncode, ["(no answer file) " + r.stderr]


def calls():
    try:
        with open(LOG) as f:
            text = f.read()
        os.unlink(LOG)
        return text.splitlines()
    except OSError:
        return []


# ---- sound
code, lines = ctl("sound")
check("sound: OK", code == 0 and lines[-1] == "OK", lines)
check("sound: default speakers at 42%, not muted",
      "SINK alsa_output.pci-0000_00_1f.3.analog-stereo\tyes\t42\tno\tSpeakers (Built-in Audio)" in lines, lines)
check("sound: headphones muted, not default", "SINK bluez_output.AA_BB.1\tno\t100\tyes\tHeadphones" in lines, lines)
check("sound: the microphone is listed",
      "SOURCE alsa_input.pci-0000_00_1f.3.analog-stereo\tyes\t65\tno\tMicrophone (Built-in Audio)" in lines, lines)
check("sound: an output's monitor is not a microphone", not any(".monitor" in line for line in lines), lines)
calls()
code, lines = ctl("sound", "volume", "sink", "bluez_output.AA_BB.1", "75")
check("sound volume: runs pactl set-sink-volume",
      code == 0 and "pactl set-sink-volume bluez_output.AA_BB.1 75%" in calls(), lines)
# the volume keys and the chime (David 2026-10-02): 42% steps to 44 and 40 (Windows' step of 2, GitHub #29),
# the chime played (not waited for) at the new volume
stand_in("pw-play", "exit 0")
chime_wav = os.path.join(tmp, "chime.wav")
subprocess.run([sys.executable, os.path.join(HERE, "..", "sounds", "make-chime.py"), chime_wav], check=True)
import wave as _wave
with _wave.open(chime_wav) as w:
    secs = w.getnframes() / w.getframerate()
check("chime: a short sound is made (0.1-0.5 s)", 0.1 < secs < 0.5, str(secs))
CHENV = dict(ENV, SG_CHIME=chime_wav)
calls()
code, lines = ctl("sound", "step", "up", "--chime", env=CHENV)
import time as _time
_time.sleep(0.5)
got = calls()
check("sound step up: 42% -> 44%, chimes",
      code == 0 and "VOLUME 44" in lines and "MUTED no" in lines
      and "pactl set-sink-volume alsa_output.pci-0000_00_1f.3.analog-stereo 44%" in got
      and any(c.startswith("pw-play") and chime_wav in c for c in got), (lines, got))
code, lines = ctl("sound", "step", "down", env=CHENV)
_time.sleep(0.3)
got = calls()
check("sound step down: 42% -> 40%, no chime unless asked",
      code == 0 and "VOLUME 40" in lines and not any(c.startswith("pw-play") for c in got), (lines, got))
code, lines = ctl("sound", "mute-toggle", env=CHENV)
check("sound mute-toggle: pactl toggles the default output",
      code == 0 and "pactl set-sink-mute alsa_output.pci-0000_00_1f.3.analog-stereo toggle" in calls(), lines)
# the volume indicator (sg-compositor osd.c, GitHub #29) shows the level with the mute
check("sound mute-toggle: says the level too (VOLUME 42), for the volume indicator",
      "VOLUME 42" in lines and any(l.startswith("MUTED ") for l in lines), lines)
code, lines = ctl("sound", "default", "source", "alsa_input.pci-0000_00_1f.3.analog-stereo")
check("sound default: runs pactl set-default-source",
      code == 0 and "pactl set-default-source alsa_input.pci-0000_00_1f.3.analog-stereo" in calls(), lines)
code, lines = ctl("sound", "mute", "sink", "bluez_output.AA_BB.1", "no")
check("sound mute: runs pactl set-sink-mute 0", code == 0 and "pactl set-sink-mute bluez_output.AA_BB.1 0" in calls(), lines)
# the Volume Mixer's programs (wine-sg 9416: a Windows program's session volume is its stream's)
code, lines = ctl("sound", "apps")
# a program's volume is its session's level, the stream's amplitude: pactl's 79% is 0.49 (media3)
check("sound apps: the programs playing, with their session's volume and mute",
      code == 0 and "APP 86\t49\tno\t4242\tspotify.exe" in lines and "APP 91\t100\tyes\t5151\tFirefox" in lines, lines)
code, lines = ctl("sound", "app-volume", "86", "50")
check("sound app-volume 50: the stream at half amplitude (pactl raw 52016, its 79%)",
      code == 0 and "pactl set-sink-input-volume 86 52016" in calls(), lines)
code, lines = ctl("sound", "app-mute", "91", "no")
check("sound app-mute: runs pactl set-sink-input-mute 0", code == 0 and "pactl set-sink-input-mute 91 0" in calls(), lines)
for bad in (["volume", "sink", "x", "151"], ["volume", "sink", "x", "-5"], ["volume", "sink", "--help", "5"],
            ["volume", "sink", "a b", "5"], ["default", "both", "x"], ["mute", "sink", "x", "maybe"],
            ["app-volume", "86", "151"], ["app-volume", "-1", "5"], ["app-volume", "@DEFAULT_SINK@", "5"],
            ["app-mute", "86", "maybe"], ["app-mute", "--help", "yes"]):
    code, lines = ctl("sound", *bad)
    check("sound refuses %s" % " ".join(bad), code == 2 and lines[-1].startswith("ERROR invalid") and not calls(), lines)

# ---- bluetooth
# a PC with no adapter: answered at once, bluetoothctl never asked (it would
# wait 15 s for a bluetoothd that cannot start, freezing Settings)
os.rmdir(os.path.join(BTSYS, "hci0"))
calls()
t0 = time.time()
code, lines = ctl("bluetooth")
check("bluetooth, no adapter: 'BLUETOOTH no' at once, bluetoothctl not run",
      code == 0 and lines[:2] == ["BLUETOOTH no", "POWERED no"] and not [c for c in calls() if c.startswith("bluetoothctl")]
      and time.time() - t0 < 3, (lines, time.time() - t0))
os.makedirs(os.path.join(BTSYS, "hci0"))
code, lines = ctl("bluetooth")
check("bluetooth: present and powered", lines[:2] == ["BLUETOOTH yes", "POWERED yes"], lines)
check("bluetooth: devices with state", "DEVICE AA:BB:CC:DD:EE:02\tyes\tyes\tHeadphones" in lines and
      "DEVICE AA:BB:CC:DD:EE:01\tno\tyes\tTravel Mouse" in lines, lines)
calls()
code, lines = ctl("bluetooth", "power", "off")
check("bluetooth power off", code == 0 and "bluetoothctl power off" in calls(), lines)
code, lines = ctl("bluetooth", "connect", "AA:BB:CC:DD:EE:01")
check("bluetooth connect", code == 0 and "bluetoothctl connect AA:BB:CC:DD:EE:01" in calls(), lines)
code, lines = ctl("bluetooth", "scan", "3")
c = calls()
check("bluetooth scan: bluetoothctl scans for that long, then lists", code == 0 and "bluetoothctl --timeout 3 scan on" in c
      and "DEVICE AA:BB:CC:DD:EE:01\tno\tyes\tTravel Mouse" in lines, c)
# pairing a keyboard (David 2026-11-13: Bluetooth keyboard and mouse did not
# work): bluetoothctl with an agent, the PIN the keyboard wants typed on it
# published while it waits, then trusted and connected
import threading
res = {}
th = threading.Thread(target=lambda: res.update(r=ctl("bluetooth", "pair", "AA:BB:CC:DD:EE:02")))
th.start()
shown = []
for _ in range(30):
    time.sleep(0.2)
    code2, lines2 = ctl("bluetooth", "pairing")
    if any(l.startswith("PIN") for l in lines2):
        shown = lines2
        break
th.join(30)
code, lines = res.get("r", (1, []))
c = calls()
check("bluetooth pair: the PIN to type on the keyboard is shown while it waits",
      shown[:2] == ["PAIRING AA:BB:CC:DD:EE:02", "PIN 004321"], shown)
check("bluetooth pair: an agent, pair, trust, connect, and done", code == 0 and lines[:1] == ["PAIRED AA:BB:CC:DD:EE:02"]
      and [x for x in c if x.startswith("bluetoothctl>")][:6] == ["bluetoothctl> agent KeyboardDisplay", "bluetoothctl> default-agent",
      "bluetoothctl> pair AA:BB:CC:DD:EE:02", "bluetoothctl> trust AA:BB:CC:DD:EE:02",
      "bluetoothctl> connect AA:BB:CC:DD:EE:02", "bluetoothctl> quit"], (lines, c))
code, lines = ctl("bluetooth", "pairing")
check("bluetooth pairing: nothing once it is done", code == 0 and not [l for l in lines if l != "OK"], lines)
code, lines = ctl("bluetooth", "scan", "999")
check("bluetooth scan refuses 999 seconds", code == 2 and not calls(), lines)
code, lines = ctl("bluetooth", "remove", "AA:BB:CC:DD:EE:0;reboot")
check("bluetooth refuses a bad address", code == 2 and not calls(), lines)
open(os.path.join(tmp, "no-bt"), "w").close()
code, lines = ctl("bluetooth")
check("bluetooth: no controller", code == 0 and lines[:2] == ["BLUETOOTH no", "POWERED no"], lines)
calls()

# ---- display
code, lines = ctl("display")
check("display: the output and its current mode", "OUTPUT Virtual-1\t1920x1080@60\t1.0\tQEMU Monitor" in lines, lines)
check("display: its modes", "MODE Virtual-1\t1280x720@59.94\tno\tno" in lines and
      "MODE Virtual-1\t1920x1080@60\tyes\tyes" in lines, lines)
calls()
code, lines = ctl("display", "mode", "Virtual-1", "1280x720@59.94")
check("display mode: wlr-randr gets the monitor's exact rate (59.940, not the listed 59.94)",
      code == 0 and "wlr-randr --output Virtual-1 --mode 1280x720@59.940" in calls(), lines)
# kept for this monitor and put back at the next session start (David 2026-09-29:
# 1080p set in Settings was gone after a reboot)
try:
    with open(os.path.join(ENV["XDG_CONFIG_HOME"], "stained-glass", "settings.json")) as f:
        cfg = json.load(f)
except (OSError, ValueError):
    cfg = {}
check("display mode: kept for the monitor", cfg.get("display", {}).get("output:Virtual-1", {}).get("mode") == "1280x720@59.94", cfg)
open(LOG, "w").close()
code, lines = ctl("display", "restore")
cl = calls()
check("display restore: the kept mode is set again (the monitor came back at its preferred mode)",
      code == 0 and "wlr-randr --output Virtual-1 --mode 1280x720@59.940" in cl
      and "RESTORED Virtual-1\tmode\t1280x720@59.94" in lines, (lines, cl))
c2 = dict(cfg); c2["display"] = {"output:Virtual-1": {"mode": "2560x1440@60", "scale": "1.5"}}
with open(os.path.join(ENV["XDG_CONFIG_HOME"], "stained-glass", "settings.json"), "w") as f:
    json.dump(c2, f)
open(LOG, "w").close()
code, lines = ctl("display", "restore")
cl = calls()
check("display restore: a mode the monitor no longer offers is left alone; the scale is put back",
      code == 0 and not [c for c in cl if "--mode" in c] and "wlr-randr --output Virtual-1 --scale 1.5" in cl, (lines, cl))
with open(os.path.join(ENV["XDG_CONFIG_HOME"], "stained-glass", "settings.json"), "w") as f:
    json.dump(cfg, f)
code, lines = ctl("display", "mode", "Virtual-9", "1280x720")
check("display mode: an unknown output is refused", code == 5, lines)
calls()
for bad in (["mode", "Virtual-1", "big"], ["mode", "Virtual-1", "1280x720 --off"], ["scale", "Virtual-1", "7"]):
    code, lines = ctl("display", *bad)
    check("display refuses %s" % " ".join(bad), code == 2 and not [c for c in calls() if "--json" not in c], lines)
code, lines = ctl("display", env=dict(ENV, WAYLAND_DISPLAY=""))
check("display: unsupported off the compositor", code == 4 and lines[-1].startswith("ERROR unsupported"), lines)

# (mutants: SG_MUTANT_MODE_NO_RELAYOUT=1 must fail the "display mode/scale/transform" neighbour checks,
#  SG_MUTANT_RESTORE_OVERLAPS=1 the "display restore: a monitor back 3840 wide" one)
# ---- several monitors (David 2026-11-12: "many monitors, more than two even, be able
# to adjust where they are"): three, rearranged, the main display, extend /
# duplicate / only one, kept for this set of monitors and put back
def three(places, enabled=(True, True, True)):
    outs = []
    for i, (n, (x, y)) in enumerate(zip(("DP-1", "DP-2", "HDMI-A-1"), places)):
        outs.append({"name": n, "description": "Monitor %d" % i, "make": "Acme", "model": "M%d" % i, "serial": "S%d" % i,
                     "scale": 1.0, "enabled": enabled[i], "position": {"x": x, "y": y},
                     "modes": [{"width": 1920, "height": 1080, "refresh": 144.0 if i == 1 else 60.0,
                                "preferred": True, "current": True}]})
    with open(os.path.join(tmp, "outputs.json"), "w") as f:
        json.dump(outs, f)


XENV = dict(ENV, DISPLAY=":99")
three([(0, 0), (1920, 0), (3840, 0)])
calls()
code, lines = ctl("display", env=XENV)
check("display: each of three monitors' place, the first the main display (none set: the one at 0,0)",
      "PLACE DP-1\t0\t0\t1920\t1080\tyes\tyes" in lines and "PLACE DP-2\t1920\t0\t1920\t1080\tyes\tno" in lines
      and "PLACE HDMI-A-1\t3840\t0\t1920\t1080\tyes\tno" in lines and "PROJECT extend" in lines, lines)
check("display: each monitor's own refresh rate", "OUTPUT DP-2\t1920x1080@144\t1.0\tMonitor 1" in lines, lines)
calls()
# HDMI-A-1 dragged to the left of DP-1, DP-2 below DP-1: moved so the top-left is 0,0
try:
    os.unlink(os.path.join(tmp, "primary"))
except OSError:
    pass
code, lines = ctl("display", "layout", "HDMI-A-1", "-1920", "0", "DP-1", "0", "0", "DP-2", "0", "1080", env=XENV)
cl = calls()
check("display layout: one wlr-randr call places all three, the top-left at 0,0",
      code == 0 and "wlr-randr --output HDMI-A-1 --pos 0,0 --output DP-1 --pos 1920,0 --output DP-2 --pos 1920,1080" in cl,
      (lines, cl))
check("display layout: the main display stays the main display (DP-1, at 0,0 before, now right of HDMI-A-1)",
      "xrandr --output DP-1 --primary" in cl, cl)
check("display layout: the main display is set before the displays move (no moment with another one main)",
      "xrandr --output DP-1 --primary" in cl and any(x.startswith("wlr-randr --output") for x in cl)
      and cl.index("xrandr --output DP-1 --primary") < min(i for i, x in enumerate(cl) if x.startswith("wlr-randr --output")),
      cl)
code, lines = ctl("display", "primary", "DP-2", env=XENV)
check("display primary: the X server's primary output (Wine's main display)",
      code == 0 and "xrandr --output DP-2 --primary" in calls(), lines)
with open(os.path.join(ENV["XDG_CONFIG_HOME"], "stained-glass", "settings.json")) as f:
    cfg = json.load(f)
lay = cfg.get("display_layouts", {}).get("Acme/M0/S0|Acme/M1/S1|Acme/M2/S2", {})
check("display layout: kept for this set of monitors",
      lay.get("places") == {"Acme/M2/S2": [0, 0], "Acme/M0/S0": [1920, 0], "Acme/M1/S1": [1920, 1080]}
      and lay.get("primary") == "Acme/M1/S1" and lay.get("project") == "extend", lay)
# the next session: the monitors come back side by side, no primary
three([(0, 0), (1920, 0), (3840, 0)])
os.unlink(os.path.join(tmp, "primary"))
code, lines = ctl("display", "restore", env=XENV)
cl = calls()
check("display restore: the three where they were kept, and the main display",
      "wlr-randr --output DP-1 --on --pos 1920,0 --output DP-2 --on --pos 1920,1080 --output HDMI-A-1 --on --pos 0,0" in cl
      and "xrandr --output DP-2 --primary" in cl, (lines, cl))
# refused (the compositor takes no layout from the session while the PC is locked; GitHub #49): the
# kept main display is set all the same -- the X screen is the session's own -- and the restore says
# it failed, so the session asks again (sg_desktop_follow). It stopped at the refusal: the main
# display stayed lost, the taskbar on another display. Mutant SG_MUTANT_REFUSED_SKIPS_PRIMARY.
three([(0, 0), (1920, 0), (3840, 0)])
os.unlink(os.path.join(tmp, "primary"))
stand_in("wlr-randr", "[ \"$1\" = --json ] && { cat %s/outputs.json; exit 0; }; "
         "echo 'failed to apply configuration' >&2; exit 1" % tmp)
for mut in ("", "1"):
    if os.path.exists(os.path.join(tmp, "primary")):
        os.unlink(os.path.join(tmp, "primary"))
    calls()
    code, lines = ctl("display", "restore", env=dict(XENV, SG_MUTANT_REFUSED_SKIPS_PRIMARY=mut) if mut else XENV)
    cl = calls()
    ok = code != 0 and any(x.startswith("ERROR") for x in lines) and "xrandr --output DP-2 --primary" in cl
    if mut:
        check("MUTANT REFUSED_SKIPS_PRIMARY (no main display when the layout is refused) is caught", not ok, (lines, cl))
    else:
        check("display restore refused while locked: the main display all the same, and an error to ask again",
              ok, (lines, cl))
stand_in("wlr-randr", "[ \"$1\" = --json ] && cat %s/outputs.json; exit 0" % tmp)
# the main display kept where Wine's guess would take it anyway (HDMI-A-1 at 0,0), the X screen with
# no primary (Xwayland forgot it at sign-in): it is still told -- with only the guess compared, the
# kept main display was never set and Wine took the display at 0,0 for the main one after every reboot
code, lines = ctl("display", "primary", "HDMI-A-1", env=XENV)
three([(1920, 0), (1920, 1080), (0, 0)])
calls()
os.unlink(os.path.join(tmp, "primary"))
code, lines = ctl("display", "restore", env=XENV)
cl = calls()
check("display restore: the kept main display is set when the X screen has none, though it is the one at 0,0",
      "xrandr --output HDMI-A-1 --primary" in cl, (lines, cl))
# (back as the checks below left them: DP-2 the main display, the three side by side)
three([(1920, 0), (1920, 1080), (0, 0)])
ctl("display", "primary", "DP-2", env=XENV)
three([(0, 0), (1920, 0), (3840, 0)])
calls()
# two of them only (the laptop's other set) has its own layout: nothing restored
with open(os.path.join(tmp, "outputs.json")) as f:
    o3 = json.load(f)
with open(os.path.join(tmp, "outputs.json"), "w") as f:
    json.dump(o3[:2], f)
code, lines = ctl("display", "restore", env=XENV)
check("display restore: another set of monitors keeps its own layout (none yet: left as it is)",
      not [c for c in calls() if "--pos" in c], lines)
# the main display alone at 1920,0 after the one on its left was unplugged (GitHub #17): at 0,0,
# as Windows keeps its main monitor -- the X screen kept the empty strip, framed Linux windows
# went off the screen
with open(os.path.join(tmp, "outputs.json"), "w") as f:
    json.dump([dict(o3[0], position={"x": 1920, "y": 0})], f)
code, lines = ctl("display", "restore", env=XENV)
cl = calls()
check("display restore: one display left away from the corner goes to 0,0",
      "wlr-randr --output DP-1 --pos 0,0" in cl and any("RESTORED *\tlayout\tDP-1:0,0" in x for x in lines), (lines, cl))
# a set with no layout kept, both away from the corner: moved together, the gap between kept
with open(os.path.join(tmp, "outputs.json"), "w") as f:
    json.dump([dict(o3[0], position={"x": 1920, "y": 0}), dict(o3[1], position={"x": 3840, "y": 0})], f)
code, lines = ctl("display", "restore", env=XENV)
cl = calls()
check("display restore: displays away from the corner move together to it",
      "wlr-randr --output DP-1 --pos 0,0 --output DP-2 --pos 1920,0" in cl, (lines, cl))
with open(os.path.join(tmp, "outputs.json"), "w") as f:
    json.dump([dict(o3[0], position={"x": 0, "y": 0})], f)
code, lines = ctl("display", "restore", env=XENV)
check("display restore: a display at 0,0 is left alone", not [c for c in calls() if "--pos" in c], lines)
three([(0, 0), (1920, 0), (3840, 0)])
code, lines = ctl("display", "project", "duplicate", env=XENV)
check("display project duplicate: all three at 0,0",
      "wlr-randr --output DP-1 --on --pos 0,0 --output DP-2 --on --pos 0,0 --output HDMI-A-1 --on --pos 0,0" in calls(), lines)
three([(0, 0), (0, 0), (0, 0)])
code, lines = ctl("display", env=XENV)
check("display: duplicate is told", "PROJECT duplicate" in lines, lines)
code, lines = ctl("display", "project", "only", "DP-2", env=XENV)
check("display project only DP-2: the others off",
      "wlr-randr --output DP-1 --off --output DP-2 --on --pos 0,0 --output HDMI-A-1 --off" in calls(), lines)
three([(0, 0), (0, 0), (0, 0)], (False, True, False))
code, lines = ctl("display", env=XENV)
check("display: only one is told", "PROJECT only\tDP-2" in lines, lines)
code, lines = ctl("display", "project", "extend", env=XENV)
check("display project extend: all on again, where they were kept",
      "wlr-randr --output DP-1 --on --pos 1920,0 --output DP-2 --on --pos 1920,1080 --output HDMI-A-1 --on --pos 0,0" in calls(),
      lines)
# two monitors alike, with no serial (a pair of one model; QEMU's): told apart by
# their ports -- with one key they were one monitor, and the second's place,
# the main display, were mixed up (2026-11-13)
def twins(places):
    outs = [{"name": n, "description": "Twin", "make": "Acme", "model": "Twin", "serial": "", "scale": 1.0,
             "enabled": True, "position": {"x": x, "y": y},
             "modes": [{"width": 1280, "height": 800, "refresh": 60.0, "preferred": True, "current": True}]}
            for n, (x, y) in zip(("Virtual-1", "Virtual-2"), places)]
    with open(os.path.join(tmp, "outputs.json"), "w") as f:
        json.dump(outs, f)


twins([(0, 0), (1280, 0)])
for f in ("primary",):
    try:
        os.unlink(os.path.join(tmp, f))
    except OSError:
        pass
calls()
code, lines = ctl("display", "layout", "Virtual-2", "0", "0", "Virtual-1", "1280", "0", env=XENV)
calls()
twins([(0, 0), (1280, 0)])          # the next session: as they come up
os.unlink(os.path.join(tmp, "primary"))
code, lines = ctl("display", "restore", env=XENV)
cl = calls()
with open(os.path.join(ENV["XDG_CONFIG_HOME"], "stained-glass", "settings.json")) as f:
    tl = json.load(f).get("display_layouts", {}).get("Acme/Twin/@Virtual-1|Acme/Twin/@Virtual-2", {})
check("display restore: two alike monitors each where it was kept, the main display kept as the same one",
      "wlr-randr --output Virtual-1 --on --pos 1280,0 --output Virtual-2 --on --pos 0,0" in cl
      and tl.get("primary") == "Acme/Twin/@Virtual-1", (lines, cl, tl))
# one display turned off, the others as they are (David 2026-11-13: a laptop's
# screen off with monitors attached), kept for this set, back on where it was
three([(0, 0), (1920, 0), (3840, 0)])
try:
    os.unlink(os.path.join(tmp, "primary"))
except OSError:
    pass
calls()
code, lines = ctl("display", "power", "DP-1", "off", env=XENV)
cl = calls()
check("display power DP-1 off: that display off alone, the main display handed to another",
      code == 0 and "wlr-randr --output DP-1 --off" in cl and "xrandr --output DP-2 --primary" in cl, (lines, cl))
three([(0, 0), (1920, 0), (3840, 0)])        # the next session: all on as they come up
os.unlink(os.path.join(tmp, "primary"))
code, lines = ctl("display", "restore", env=XENV)
cl = calls()
check("display restore: the display turned off stays off, the others where they were",
      any("--output DP-1 --off" in c and "--output DP-2 --on --pos 1920,0" in c and "--output HDMI-A-1 --on --pos 3840,0" in c
          for c in cl), (lines, cl))
three([(0, 0), (1920, 0), (3840, 0)], (False, True, True))
code, lines = ctl("display", "power", "DP-1", "on", env=XENV)
check("display power DP-1 on: back where it was", code == 0 and "wlr-randr --output DP-1 --on --pos 0,0" in calls(), lines)
three([(0, 0), (0, 0), (0, 0)], (False, True, False))
code, lines = ctl("display", "power", "DP-2", "off", env=XENV)
check("display power: the last display on is not turned off", code == 2 and not [c for c in calls() if "--off" in c], lines)
for bad in (["layout", "DP-1", "x", "0"], ["layout", "DP-1", "0"], ["layout", "DP-1", "0", "99999"],
            ["layout", "DP-1;", "0", "0"], ["primary", "--off"], ["project", "only", "DP-9"], ["project", "mirror"]):
    code, lines = ctl("display", *bad, env=XENV)
    check("display refuses %s" % " ".join(bad), code in (2, 5) and not [c for c in calls() if "--json" not in c and "listmonitors" not in c], lines)
# a monitor given another mode, scale or turn keeps its neighbours beside it, as on Windows
# (qa5 2026-11-16: a 3840-wide mode left the next monitor at x=1920, half over it)
def relayout_call(cl):
    return [c for c in cl if "--pos" in c]
three([(0, 0), (1920, 0), (3840, 0)])
calls()
code, lines = ctl("display", "mode", "DP-1", "3840x2160", env=XENV)
cl = relayout_call(calls())
check("display mode: a monitor grown to 3840 wide pushes the two on its right along",
      code == 0 and "wlr-randr --output DP-1 --pos 0,0 --output DP-2 --pos 3840,0 --output HDMI-A-1 --pos 5760,0" in cl, (lines, cl))
three([(0, 0), (1920, 0), (3840, 0)])
calls()
code, lines = ctl("display", "mode", "DP-2", "1280x720", env=XENV)
cl = relayout_call(calls())
check("display mode: one shrunk to 1280 wide pulls the next back (no gap)",
      code == 0 and "wlr-randr --output DP-1 --pos 0,0 --output DP-2 --pos 1920,0 --output HDMI-A-1 --pos 3200,0" in cl, (lines, cl))
three([(0, 0), (0, 1080), (1920, 0)])
calls()
code, lines = ctl("display", "mode", "DP-1", "2560x1440", env=XENV)
cl = relayout_call(calls())
check("display mode: the one below moves down, the one on the right moves right",
      code == 0 and "wlr-randr --output DP-1 --pos 0,0 --output DP-2 --pos 0,1440 --output HDMI-A-1 --pos 2560,0" in cl, (lines, cl))
three([(0, 0), (1920, 0), (3840, 0)])
calls()
code, lines = ctl("display", "scale", "DP-1", "2", env=XENV)
cl = relayout_call(calls())
check("display scale: at 200% the monitor is 960 wide in the layout, the others follow",
      code == 0 and "wlr-randr --output DP-1 --pos 0,0 --output DP-2 --pos 960,0 --output HDMI-A-1 --pos 2880,0" in cl, (lines, cl))
three([(0, 0), (1920, 0), (3840, 0)])
calls()
code, lines = ctl("display", "transform", "DP-1", "90", env=XENV)
cl = relayout_call(calls())
check("display transform: turned upright (1080 wide) the others follow",
      code == 0 and "wlr-randr --output DP-1 --pos 0,0 --output DP-2 --pos 1080,0 --output HDMI-A-1 --pos 3000,0" in cl, (lines, cl))
three([(0, 0), (1920, 0), (3840, 0)])
calls()
code, lines = ctl("display", "mode", "DP-1", "1920x1080", env=XENV)
check("display mode: the same size moves nobody", code == 0 and not relayout_call(calls()), lines)
# kept places are for the sizes then: a monitor back at a larger mode must not cover its neighbour
three([(0, 0), (1920, 0), (3840, 0)])
ctl("display", "layout", "DP-1", "0", "0", "DP-2", "1920", "0", "HDMI-A-1", "3840", "0", env=XENV)
with open(os.path.join(tmp, "outputs.json")) as f:
    big = json.load(f)
big[0]["modes"] = [{"width": 3840, "height": 2160, "refresh": 60.0, "preferred": True, "current": True}]
with open(os.path.join(tmp, "outputs.json"), "w") as f:
    json.dump(big, f)
calls()
code, lines = ctl("display", "restore", env=XENV)
cl = calls()
check("display restore: a monitor back 3840 wide pushes the kept places of its neighbours apart (none over it)",
      code == 0 and any("--output DP-1 --on --pos 0,0" in c and "--output DP-2 --on --pos 3840,0" in c
                        and "--output HDMI-A-1 --on --pos 5760,0" in c for c in cl), (lines, cl))
with open(os.path.join(tmp, "outputs.json"), "w") as f:
    json.dump(OUTPUTS, f)
calls()

# ---- scrolling direction (David 2026-11-13: "natural scrolling should not be
# default"): off for both unless chosen; kept in input.conf for the compositor
code, lines = ctl("input")
check("input: natural scrolling off for mouse and touchpad by default",
      code == 0 and "SCROLL mouse\tno" in lines and "SCROLL touchpad\tno" in lines, lines)
code, lines = ctl("input", "natural", "touchpad", "yes")
with open(os.path.join(ENV["XDG_CONFIG_HOME"], "stained-glass", "input.conf")) as f:
    ic = f.read()
code2, lines2 = ctl("input")
check("input natural touchpad yes: input.conf for the compositor, the mouse unchanged",
      code == 0 and "natural_touchpad=1" in ic and "natural_mouse=0" in ic and "SCROLL touchpad\tyes" in lines2
      and "SCROLL mouse\tno" in lines2, (ic, lines2))
code, lines = ctl("input", "natural", "pen", "yes")
check("input refuses another device", code == 2, lines)
ctl("input", "natural", "touchpad", "no")

# ---- the pointer's speed, the touchpad, a held key (Settings > Mouse, Touchpad,
# Typing): Windows' values, kept in input.conf for the compositor; a touchpad
# taps to click unless turned off, as on Windows
code, lines = ctl("input")
check("input: speeds in the middle, the touchpad on and tapping, keys repeating as before",
      code == 0 and "SPEED mouse\t10" in lines and "SPEED touchpad\t10" in lines
      and any(l.startswith("TOUCHPAD ") and l.endswith("\tyes\tyes\tyes\tyes\tyes") for l in lines)
      and "REPEAT 600\t25" in lines, lines)
code, lines = ctl("input", "speed", "mouse", "15")
code2, lines2 = ctl("input", "repeat", "250", "30")
code3, lines3 = ctl("input", "touchpad", "tap", "no")
with open(os.path.join(ENV["XDG_CONFIG_HOME"], "stained-glass", "input.conf")) as f:
    ic = f.read()
code4, lines4 = ctl("input")
check("input speed/repeat/touchpad tap: input.conf for the compositor",
      code == code2 == code3 == 0 and "mouse_speed=15" in ic and "repeat_delay=250" in ic and "repeat_rate=30" in ic
      and "tap=0" in ic and "touchpad_speed=10" in ic and "SPEED mouse\t15" in lines4 and "REPEAT 250\t30" in lines4
      and any(l.startswith("TOUCHPAD ") and "\tyes\tyes\tno\t" in l for l in lines4), (ic, lines4))
code, lines = ctl("input", "left-handed", "yes")
with open(os.path.join(ENV["XDG_CONFIG_HOME"], "stained-glass", "input.conf")) as f:
    ic = f.read()
code2, lines2 = ctl("input")
check("input left-handed yes: the primary button is the right one for every program (input.conf left_handed=1)",
      code == 0 and "left_handed=1" in ic and "BUTTONS left-handed\tyes" in lines2, (ic, lines2))
ctl("input", "left-handed", "no")
code, lines = ctl("input")
check("input: the keyboard's accessibility features at Windows' defaults (available, shortcuts on)",
      "ACCESS 510\t126,1000,1000,500,0\t62\t62" in lines, lines)
code, lines = ctl("input", "access", "511", "127", "500", "800", "300", "40", "63", "62")
with open(os.path.join(ENV["XDG_CONFIG_HOME"], "stained-glass", "input.conf")) as f:
    ic = f.read()
code2, lines2 = ctl("input")
check("input access: Sticky Keys, Filter Keys (with its times) and Toggle Keys for the compositor, the rest kept",
      code == 0 and "sticky=511" in ic and "filter=127,500,800,300,40" in ic and "toggle=63" in ic
      and "mousekeys=62" in ic and "left_handed=0" in ic and "ACCESS 511\t127,500,800,300,40\t63\t62" in lines2, (ic, lines2))
code, lines = ctl("input", "access", "x", "1", "2", "3", "4", "5", "6", "7")
check("input access: a flag that is not a number is refused", code == 2, lines)
ctl("input", "access", "510", "126", "1000", "1000", "500", "0", "62", "62")
code, lines = ctl("input", "speed", "mouse", "21")
code2, lines2 = ctl("input", "repeat", "10", "30")
code3, lines3 = ctl("input", "touchpad", "fly", "yes")
check("input refuses a speed past 20, a delay under 100 ms and an unknown switch",
      code == code2 == code3 == 2, (lines, lines2, lines3))
# a touchpad is told apart from a mouse and a touch screen as libinput does
devs = os.path.join(tmp, "input-devices")
MOUSE = "I: Bus=0003\nN: Name=\"Mouse\"\nB: PROP=0\nB: KEY=1f0000 0 0 0 0\nB: REL=1943\n"
SCREEN = ("I: Bus=0018\nN: Name=\"Touchscreen\"\nB: PROP=2\nB: KEY=400 0 0 0 0 0\n"
          "B: ABS=6608000 3\n")
PAD = ("I: Bus=0018\nN: Name=\"SYNA Touchpad\"\nB: PROP=5\nB: KEY=e520 10000 0 0 0 0\n"
       "B: ABS=2e0800000000003\n")
for text, want in ((MOUSE + "\n" + SCREEN, "no"), (MOUSE + "\n" + PAD, "yes")):
    with open(devs, "w") as f:
        f.write(text)
    os.environ["SG_INPUT_DEVICES"] = devs
    ENV["SG_INPUT_DEVICES"] = devs
    code, lines = ctl("input")
    check("input: a touchpad is %s" % ("found" if want == "yes" else "not found among a mouse and a touch screen"),
          any(l.startswith("TOUCHPAD %s\t" % want) for l in lines), lines)
ctl("input", "speed", "mouse", "10")
ctl("input", "repeat", "600", "25")
ctl("input", "touchpad", "tap", "yes")

# ---- Storage Sense's Recycle Bin half: items deleted more than N days ago go
trash = os.path.join(ENV["XDG_CONFIG_HOME"], "..", "data", "Trash")
ENV["XDG_DATA_HOME"] = os.path.join(ENV["XDG_CONFIG_HOME"], "..", "data")
os.makedirs(os.path.join(trash, "info")); os.makedirs(os.path.join(trash, "files", "olddir"))
for name, date in (("old.txt", "2020-01-02T03:04:05"), ("olddir", "2020-01-02T03:04:05"), ("new.txt", "2099-01-01T00:00:00")):
    with open(os.path.join(trash, "info", name + ".trashinfo"), "w") as f:
        f.write("[Trash Info]\nPath=/home/x/%s\nDeletionDate=%s\n" % (name, date))
for p_ in ("old.txt", "new.txt", os.path.join("olddir", "inner.txt")):
    with open(os.path.join(trash, "files", p_), "w") as f:
        f.write("x" * 100)
code, lines = ctl("storage", "trash", "30")
check("storage trash 30: the items deleted long ago go, the new one stays",
      code == 0 and "TRASHED 2\t200" in lines and not os.path.exists(os.path.join(trash, "files", "old.txt"))
      and not os.path.exists(os.path.join(trash, "files", "olddir"))
      and os.path.exists(os.path.join(trash, "files", "new.txt"))
      and os.path.exists(os.path.join(trash, "info", "new.txt.trashinfo")), lines)
code, lines = ctl("storage", "trash", "0")
check("storage trash refuses 0 days", code == 2, lines)

# ---- screen rotation (David 2026-10-07: a tablet turns its screen, or not)
code, lines = ctl("display")
check("display: the output's orientation", "TRANSFORM Virtual-1\tnormal" in lines, lines)
calls()
code, lines = ctl("display", "transform", "Virtual-1", "90")
check("display transform: wlr-randr turns the output (Portrait)",
      code == 0 and "wlr-randr --output Virtual-1 --transform 90" in calls(), lines)
with open(os.path.join(ENV["XDG_CONFIG_HOME"], "stained-glass", "settings.json")) as f:
    cfg = json.load(f)
check("display transform: kept for the monitor", cfg["display"]["output:Virtual-1"].get("transform") == "90", cfg)
open(LOG, "w").close()
code, lines = ctl("display", "restore")
check("display restore: the orientation is put back",
      "wlr-randr --output Virtual-1 --transform 90" in calls() and "RESTORED Virtual-1\ttransform\t90" in lines, lines)
cfg["display"]["output:Virtual-1"].pop("transform")
with open(os.path.join(ENV["XDG_CONFIG_HOME"], "stained-glass", "settings.json"), "w") as f:
    json.dump(cfg, f)
code, lines = ctl("display", "transform", "Virtual-1", "45")
check("display transform refuses 45", code == 2 and not [c for c in calls() if "--transform" in c], lines)
code, lines = ctl("rotation")
check("rotation: unlocked, and this PC has an accelerometer", lines[0] == "ROTATION no\tyes", lines)
open(os.path.join(tmp, "no-accel"), "w").close()
code, lines = ctl("rotation")
check("rotation: no accelerometer is said", lines[0] == "ROTATION no\tno", lines)
calls()
ctl("session-start")
time.sleep(1.5)
check("session-start without an accelerometer: no automatic rotation", not [c for c in calls() if c.startswith("monitor-sensor")])
os.unlink(os.path.join(tmp, "no-accel"))


def turns(env=None):
    """What wlr-randr was told while the PC turned (monitor-sensor's story)."""
    calls()
    ctl("autorotate", env=env)
    return [c.split("--transform ")[1] for c in calls() if "--transform" in c]


t = turns()
check("autorotate: left side up turns the screen to Portrait (90), upside down to 180; tilt is no turn",
      t == ["90", "180"], t)
code, lines = ctl("rotation", "lock", "yes")
t = turns()
check("rotation lock: the screen stays as it is", code == 0 and t == [], t)
t = turns(dict(ENV, SG_MUTANT_ROTATION_IGNORES_LOCK="1"))
check("MUTANT ROTATION_IGNORES_LOCK (it turns anyway) is caught", t != [], t)
with open(os.path.join(ENV["XDG_RUNTIME_DIR"], "sg-orientation"), "w") as f:
    f.write("right-up\n")
calls()
code, lines = ctl("rotation", "lock", "no")
check("rotation unlocked: the screen takes the way the PC is held now (right side up: 270)",
      code == 0 and "wlr-randr --output Virtual-1 --transform 270" in calls(), lines)
calls()
ctl("session-start")
time.sleep(1.5)
check("session-start with an accelerometer: the screen turns with the PC",
      [c for c in calls() if c.startswith("monitor-sensor --accel")] != [])

# ---- the device sounds (David 2026-10-07: a sound when a device is plugged in or
# taken out): udev's events for a USB device and its two interfaces, then out again
snd = os.path.join(tmp, "sounds")
subprocess.run([sys.executable, os.path.join(HERE, "..", "sounds", "make-device-sounds.py"), snd], check=True)
with _wave.open(os.path.join(snd, "device-connect.wav")) as w:
    secs = w.getnframes() / w.getframerate()
check("device sounds: short sounds are made (0.2-1 s)", 0.2 < secs < 1.0 and
      os.path.exists(os.path.join(snd, "device-disconnect.wav")), str(secs))
UDEV_EVENT = "UDEV  [100.0] %(a)s /devices/usb1/1-2%(sub)s (usb)\nACTION=%(a)s\nDEVPATH=/devices/usb1/1-2%(sub)s\nSUBSYSTEM=usb\nDEVTYPE=%(t)s\n\n"
stand_in("udevadm", "printf 'monitor will print the received events for:\\nUDEV - the event which udev sends out after rule processing\\n\\n'\n" +
         "printf '%s'\n" % "".join(UDEV_EVENT % e for e in (
             {"a": "add", "sub": "", "t": "usb_device"}, {"a": "add", "sub": "/1-2:1.0", "t": "usb_interface"},
             {"a": "add", "sub": "/1-2:1.1", "t": "usb_interface"}, {"a": "remove", "sub": "/1-2:1.0", "t": "usb_interface"},
             {"a": "remove", "sub": "", "t": "usb_device"})).replace("\n", "\\n") + "exit 0")
SENV = dict(ENV, SG_SOUNDS_DIR=snd)


def sounds_played(env=SENV):
    calls()
    ctl("device-sounds-run", env=env)
    _time.sleep(0.3)
    return [os.path.basename(c.split()[-1]) for c in calls() if c.startswith("pw-play")]


# the session starting again stops the watcher it started before, with its
# udevadm monitor (a stand-in that stays, here): none left behind
_events_udevadm = open(os.path.join(tools, "udevadm")).read()
with open(os.path.join(tools, "udevadm"), "w") as _f:
    _f.write("#!/bin/sh\nsleep 600\n")   # a monitor that stays
ctl("session-start")
ctl("session-start")
_time.sleep(0.5)
_left = subprocess.run(["pgrep", "-f", os.path.join(tools, "udevadm")], capture_output=True, text=True).stdout.split()
check("session-start again: the earlier device-sounds watcher goes with its monitor (one left, not two)",
      len(_left) <= 1, _left)
with open(os.path.join(tools, "udevadm"), "w") as _f:
    _f.write(_events_udevadm)

got = sounds_played()
check("device sounds: a device in, then out -- one sound each, not one per interface",
      got == ["device-connect.wav", "device-disconnect.wav"], got)
got = sounds_played(dict(SENV, SG_MUTANT_DEVSOUND_EVERY_INTERFACE="1"))
check("MUTANT DEVSOUND_EVERY_INTERFACE (a sound for each interface too) is caught", len(got) > 2, got)
code, lines = ctl("device-sounds")
check("device-sounds: on to begin with", lines[0] == "DEVICESOUNDS on", lines)
code, lines = ctl("device-sounds", "off")
got = sounds_played()
check("device-sounds off: no sounds", code == 0 and got == [], got)
ctl("device-sounds", "on")

# ---- night light
code, lines = ctl("nightlight")
check("nightlight: off by default", lines[0].startswith("NIGHTLIGHT off\t4000\tyes"), lines)
code, lines = ctl("nightlight", "on", "--temp", "3400")
time.sleep(0.3)
check("nightlight on: wlsunset at a fixed 3400 K", code == 0 and "wlsunset -t 3400 -T 3401" in calls() and
      lines[0] == "NIGHTLIGHT on\t3400\tyes\tyes", lines)
code, lines = ctl("nightlight", "--temp", "99999")
check("nightlight refuses 99999 K", code == 2, lines)
code, lines = ctl("nightlight", "off")
check("nightlight off: stopped", code == 0 and lines[0].endswith("\tno"), lines)
with open(os.path.join(ENV["XDG_CONFIG_HOME"], "stained-glass", "settings.json")) as f:
    check("nightlight: remembered", json.load(f)["nightlight"] == {"on": False, "temp": 3400})

# ---- power
calls()
code, lines = ctl("power", "--screen", "5", "--sleep", "30")
time.sleep(0.3)
c = calls()
check("power: swayidle with both timeouts", code == 0 and any(x.startswith("swayidle -w timeout 300") and
      "timeout 1800 systemctl suspend" in x for x in c), c)
check("power: reported", lines[0].startswith("POWER 5\t30\tyes\tyes\t"), lines)
code, lines = ctl("power", "--screen", "0", "--sleep", "0")
check("power: never and never stops the timers", lines[0].startswith("POWER 0\t0\tyes\tno\t"), lines)
code, lines = ctl("power", "--sleep", "99999")
check("power refuses 99999 minutes", code == 2, lines)
code, lines = ctl("power", "--sleep", "30")
code, lines = ctl("session-start")
time.sleep(0.3)
check("session-start: the idle timers again", code == 0 and any(x.startswith("swayidle") for x in calls()), lines)

# ---- on battery: Windows' "On battery power" timers (settings2)
PS = os.path.join(tmp, "power_supply")
for n, t in (("AC", "Mains"), ("BAT0", "Battery")):
    os.makedirs(os.path.join(PS, n), exist_ok=True)
    with open(os.path.join(PS, n, "type"), "w") as f:
        f.write(t + "\n")
def plugged(on):
    with open(os.path.join(PS, "AC", "online"), "w") as f:
        f.write("1\n" if on else "0\n")
BENV = dict(ENV, SG_POWER_SUPPLY_DIR=PS, SG_POWER_FOLLOW_INTERVAL="0.2")
plugged(True)
calls()
code, lines = ctl("power", "--screen", "10", "--sleep", "30", "--screen-dc", "3", "--sleep-dc", "15", env=BENV)
time.sleep(0.3)
c = calls()
check("power on a laptop plugged in: the plugged-in timers, both sets reported",
      code == 0 and lines[0] == "POWER 10\t30\tyes\tyes\t3\t15\tyes\tno" and
      any(x.startswith("swayidle -w timeout 600") and "timeout 1800 systemctl suspend" in x for x in c), (lines, c))
plugged(False)
code, lines = ctl("session-start", env=BENV)
time.sleep(0.3)
c = calls()
check("on battery: the battery timers (screen 3 min, sleep 15 min)",
      any(x.startswith("swayidle -w timeout 180") and "timeout 900 systemctl suspend" in x for x in c), c)
# unplugged and plugged in while the session runs: power-follow switches the set
calls()
plugged(True)
time.sleep(1.5)
c = calls()
check("plugged in again: power-follow brings back the plugged-in timers",
      any(x.startswith("swayidle -w timeout 600") for x in c), c)
subprocess.run([CTL, "power", "--screen", "10", "--sleep", "30"], env=dict(ENV, SG_POWER_SUPPLY_DIR=os.path.join(tmp, "none")),
               capture_output=True)
try:
    with open(os.path.join(ENV["XDG_RUNTIME_DIR"], "sg-power-follow.pid")) as f:
        os.kill(int(f.read()), 15)
except (OSError, ValueError):
    pass

# ---- lock before sleep, and Start's Sleep
LENV = dict(ENV, SG_LOCK_CONTROL=os.path.join(tmp, "control.sock"))
calls()
code, lines = ctl("power", "--screen", "0", "--sleep", "0", env=LENV)
time.sleep(0.3)
c = calls()
check("power never/never in a session: swayidle still locks before sleep",
      code == 0 and lines[0].startswith("POWER 0\t0\tyes\tyes\t") and
      any(x.startswith("swayidle -w before-sleep ") and x.endswith("sg-lockctl LOCK after-resume wlopm --on '*'")
          and "timeout" not in x for x in c), (lines, c))
code, lines = ctl("power", "--screen", "10", env=LENV)
time.sleep(0.3)
c = calls()
check("power: the screen going off locks first, then turns it off; the lock before sleep too",
      any(re.match(r"swayidle -w timeout 600 \S*sg-lockctl LOCK; wlopm --off '\*' resume wlopm --on '\*' before-sleep ", x)
          for x in c), c)
code, lines = ctl("sleep-caps", env=LENV)
check("sleep-caps: logind's CanSuspend/CanHibernate",
      code == 0 and lines[:2] == ["CAN suspend yes", "CAN hibernate challenge"], lines)
calls()
code, lines = ctl("sleep", env=LENV)
c = calls()
check("sleep: locks, then systemctl suspend", code == 0 and
      [x.split(" ")[0] + " " + x.split(" ")[1] for x in c] == ["sg-lockctl LOCK", "systemctl suspend"], c)
code, lines = ctl("sleep", "hibernate", env=LENV)
check("sleep hibernate: systemctl hibernate", code == 0 and "systemctl hibernate" in calls(), lines)

# ---- the account that signs in automatically (a kiosk tablet): no lock
import pwd as _pwd
AUTOCONF = os.path.join(tmp, "autologon.conf")
with open(AUTOCONF, "w") as f:
    f.write("user=%s\nkiosk-name=App\nkiosk-desktop=/x.desktop\n" % _pwd.getpwuid(os.getuid()).pw_name)


def autologon_lock_free(env):
    calls()
    ctl("power", "--screen", "10", env=env)
    time.sleep(0.3)
    c1 = calls()
    ctl("sleep", env=env)
    c2 = calls()
    idle = [x for x in c1 if x.startswith("swayidle")]
    return (bool(idle) and not any("sg-lockctl" in x for x in idle) and any("timeout 600 wlopm --off" in x for x in idle)
            and "sg-lockctl LOCK" not in c2 and "systemctl suspend" in c2), (c1, c2)


AENV = dict(LENV, SG_AUTOLOGON_CONF=AUTOCONF)
ok, detail = autologon_lock_free(AENV)
check("the automatic sign-in's account: the screen turns off and the PC sleeps without locking", ok, detail)
ok, detail = autologon_lock_free(dict(AENV, SG_MUTANT_AUTOLOGON_LOCKS="1"))
check("MUTANT AUTOLOGON_LOCKS (it locks anyway) is caught", not ok, detail)
with open(AUTOCONF, "w") as f:
    f.write("user=somebody-else\n")
ok, detail = autologon_lock_free(AENV)
check("...another account's automatic sign-in: this one still locks", not ok, detail)
ctl("power", "--screen", "0", "--sleep", "0", env=LENV)
calls()
open(os.path.join(tmp, "polkit-no"), "w").close()
code, lines = ctl("sleep", env=LENV)
check("sleep refused by polkit is reported", code == 1 and lines[-1].startswith("ERROR failed systemctl"), lines)
os.unlink(os.path.join(tmp, "polkit-no"))
calls()
code, lines = ctl("sleep", "--now", env=LENV)
check("sleep refuses anything but suspend|hibernate", code == 2 and "systemctl" not in " ".join(calls()), lines)

# ---- Start's Shut down / Restart (ExitWindowsEx): after the session's programs close
calls()
# a stand-in for the session's closing programs: wineboot --end-session, 2 s
closing = subprocess.Popen(["C:\\windows\\system32\\wineboot.exe", "-c", "import time; time.sleep(2)",
                            "--end-session", "--shutdown"], executable=sys.executable)
t0 = time.time()
code, lines = ctl("shutdown", "poweroff")
took = time.time() - t0
closing.wait()
c = calls()
check("shutdown poweroff: waits for wineboot --end-session, then systemctl poweroff",
      code == 0 and c == ["systemctl --no-wall poweroff"] and took >= 1.8, (code, c, took, lines))
t0 = time.time()
code, lines = ctl("shutdown", "reboot")
took = time.time() - t0
c = calls()
check("shutdown reboot: nothing closing, systemctl reboot at once",
      code == 0 and c == ["systemctl --no-wall reboot"] and took < 5, (code, lines, c, took))
for bad in (["halt"], [], ["poweroff", "now"], ["--help"]):
    code, lines = ctl("shutdown", *bad)
    check("shutdown refuses %r" % bad, code == 2 and not calls(), (code, lines))
open(os.path.join(tmp, "polkit-no"), "w").close()
code, lines = ctl("shutdown", "poweroff")
check("shutdown refused by polkit: an error, not silence", code != 0 and lines and lines[-1].startswith("ERROR"), (code, lines))
os.unlink(os.path.join(tmp, "polkit-no"))
calls()

# ---- updates
code, lines = ctl("updates")
check("updates: apt's upgradable list", "UPDATE libfoo1\t1.2-3\t1.2-3+deb13u1" in lines and
      "UPDATE wine-sg\t10.0-37\t10.0-38" in lines, lines)
check("updates: nothing staged", "STAGED no" in lines, lines)
calls()
code, lines = ctl("updates", "check")
check("updates check: starts sg-update-prepare as the user (polkit allows it)",
      code == 0 and "systemctl start --no-block sg-update-prepare.service" in calls(), (code, lines))
open(os.path.join(tmp, "polkit-no"), "w").close()
code, lines = ctl("updates", "check")
check("updates check refused: an error, not silence", code != 0 and lines and lines[-1].startswith("ERROR"), (code, lines))
os.unlink(os.path.join(tmp, "polkit-no"))
calls()
# the download, per package, as sg-update-prepare publishes it
os.makedirs(ENV["SG_UPDATE_STATE"])
with open(os.path.join(ENV["SG_UPDATE_STATE"], "progress"), "w") as f:
    f.write("libfoo1_1.2-3+deb13u1_amd64.deb 1000 1000\n"
            "wine-sg_10.0-38_amd64.deb 4000 1000\nwine-sg-data_10.0-38_all.deb 500 700\n")
with open(os.path.join(ENV["SG_UPDATE_STATE"], "plan"), "w") as f:
    f.write("libfoo1_1.2-3%2bdeb13u1_amd64.deb 1000\nwine-sg_10.0-38_amd64.deb 4000\nwine-sg-data_10.0-38_all.deb 500\n")
with open(os.path.join(ENV["SG_UPDATE_STATE"], "state"), "w") as f:
    f.write("downloading\n")
code, lines = ctl("updates", "progress")
check("updates progress: bytes per package, a partial file counted, never past the size",
      code == 0 and "DOWNLOAD libfoo1\t1000\t1000" in lines and "DOWNLOAD wine-sg\t4000\t1000" in lines and
      "DOWNLOAD wine-sg-data\t500\t500" in lines and "DOWNLOADING yes" in lines and not calls(), (code, lines))
code, lines = ctl("updates")
check("updates: the list and the download together", "UPDATE wine-sg\t10.0-37\t10.0-38" in lines and
      "DOWNLOAD wine-sg\t4000\t1000" in lines, lines)
# while downloading, apt is not asked (its cache is the download's: Settings
# waited for the whole download) -- the plan says what comes, dpkg what is here
check("updates while downloading: from the download's plan, apt not asked",
      "UPDATE libfoo1\t1.2-3\t1.2-3+deb13u1" in lines and "UPDATE wine-sg-data\t10.0-37\t10.0-38" in lines and
      not any(c.startswith("apt ") for c in calls()), lines)
with open(os.path.join(ENV["SG_UPDATE_STATE"], "state"), "w") as f:
    f.write("ready\n")
code, lines = ctl("updates", "progress")
check("updates progress: not downloading once ready", "DOWNLOADING no" in lines, lines)
# Install now, per update (GitHub #43): INSTALL lines while it runs, none once it is over
with open(os.path.join(ENV["SG_UPDATE_STATE"], "install"), "w") as f:
    f.write("libfoo1 done\nwine-sg now\nwine-sg-data:amd64 wait\nbogus\n")
with open(os.path.join(ENV["SG_UPDATE_STATE"], "state"), "w") as f:
    f.write("installing\n")
code, lines = ctl("updates", "progress")
check("updates progress while installing: each update installed, installing now or waiting",
      "INSTALL libfoo1\tdone" in lines and "INSTALL wine-sg\tnow" in lines and "INSTALL wine-sg-data\twait" in lines
      and "INSTALLING yes" in lines and not any("bogus" in x for x in lines), lines)
with open(os.path.join(ENV["SG_UPDATE_STATE"], "state"), "w") as f:
    f.write("idle\n")
code, lines = ctl("updates", "progress")
check("updates progress: no INSTALL lines once the installation is over", not any(x.startswith("INSTALL ") for x in lines), lines)
os.unlink(os.path.join(ENV["SG_UPDATE_STATE"], "install"))
with open(os.path.join(ENV["SG_UPDATE_STATE"], "state"), "w") as f:
    f.write("ready\n")
# a package source the last check could not use (sg-apt-sources problems)
with open(os.path.join(ENV["SG_UPDATE_STATE"], "problems"), "w") as f:
    f.write("packages.mozilla.org\tits signing key has expired\n")
code, lines = ctl("updates")
check("updates: a source that could not be used is reported, with why",
      "PROBLEM packages.mozilla.org\tits signing key has expired" in lines, lines)
calls()
# (vpn2) a metered network: the last check left the updates waiting; Download asks for them
with open(os.path.join(ENV["SG_UPDATE_STATE"], "state"), "w") as f:
    f.write("metered\n")
code, lines = ctl("updates", "progress")
check("updates progress: the network is metered, the updates wait", "METERED yes" in lines and "DOWNLOADING no" in lines, lines)
calls()
code, lines = ctl("updates", "download")
check("updates download: on a metered network, sg-update-download (downloads anyway)",
      code == 0 and "systemctl start --no-block sg-update-download.service" in calls(), (code, lines))
code, lines = ctl("updates", "frobnicate")
check("updates refuses other words", code == 2, (code, lines))
# Install now (GitHub #25): sg-update-install installs on the running system
calls()
code, lines = ctl("updates", "install")
check("updates install: starts sg-update-install (polkit allows the person at the PC)",
      code == 0 and "systemctl start --no-block sg-update-install.service" in calls(), (code, lines))
ENV["SG_REBOOT_REQUIRED"] = os.path.join(tmp, "reboot-required")
with open(os.path.join(ENV["SG_UPDATE_STATE"], "state"), "w") as f:
    f.write("installing\n")
code, lines = ctl("updates", "progress")
check("updates progress: installing now", "INSTALLING yes" in lines and "DOWNLOADING no" in lines and
      "RESTART no" in lines and not any(l.startswith("INSTALLED") for l in lines), lines)
with open(os.path.join(ENV["SG_UPDATE_STATE"], "state"), "w") as f:
    f.write("idle\n")
with open(os.path.join(ENV["SG_UPDATE_STATE"], "installed"), "w") as f:
    f.write("done\n")
open(ENV["SG_REBOOT_REQUIRED"], "w").close()
code, lines = ctl("updates", "progress")
check("updates progress: installed, a restart finishes it", "INSTALLING no" in lines and "INSTALLED done" in lines and
      "RESTART yes" in lines, lines)
# Update history (GitHub #25): every entry, newest first, rotated logs too, each package's versions
import gzip
logdir = os.path.join(tmp, "aptlog")
os.makedirs(logdir)
ENV["SG_APT_LOG_DIR"] = logdir
with gzip.open(os.path.join(logdir, "history.log.1.gz"), "wt") as f:
    f.write("\nStart-Date: 2026-11-01  09:00:00\nCommandline: apt-get install foo\n"
            "Install: foo:amd64 (1.0-1), libbar1:amd64 (2.0-1, automatic)\nEnd-Date: 2026-11-01  09:00:05\n")
with open(os.path.join(logdir, "history.log"), "w") as f:
    f.write("\nStart-Date: 2026-12-01  10:00:00\nCommandline: packagekit role='update-packages'\n"
            "Upgrade: wine-sg:amd64 (10.0-1273, 10.0-1274), sg-session:amd64 (0.1.0-320, 0.1.0-322)\n"
            "Remove: oldthing:amd64 (3.1)\nEnd-Date: 2026-12-01  10:00:30\n")
code, lines = ctl("updates", "history")
ent = [l for l in lines if l.startswith("ENTRY ")]
check("updates history: every entry, newest first, the rotated (gzip) log too",
      code == 0 and ent == ["ENTRY 2026-12-01  10:00:00\t3", "ENTRY 2026-11-01  09:00:00\t2"], (code, lines))
check("updates history: each package with its old and new version",
      "CHANGE Updated\twine-sg\t10.0-1273\t10.0-1274" in lines and "CHANGE Updated\tsg-session\t0.1.0-320\t0.1.0-322" in lines and
      "CHANGE Removed\toldthing\t3.1\t-" in lines and "CHANGE Installed\tlibbar1\t-\t2.0-1" in lines, lines)

# ---- (vpn2) "Set as metered connection": through sg-netctl
calls()
code, lines = ctl("network", "metered", "eth0", "yes")
check("network metered: sets the network as metered through sg-netctl, answers its state",
      code == 0 and "METERED-SET yes" in lines and "METERED yes" in lines and "sg-netctl metered eth0 yes" in calls(),
      (code, lines))
code, lines = ctl("network", "metered", "eth0")
check("network metered: reads the setting", code == 0 and "METERED-SET auto" in lines, (code, lines))
code, lines = ctl("network", "metered", "nope0", "yes")
check("network metered: sg-netctl's refusal is the answer", code != 0 and lines and lines[-1].startswith("ERROR notfound"), (code, lines))
calls()
code, lines = ctl("network", "metered", "eth0;rm", "yes")
check("network metered: a bad name or value never reaches sg-netctl",
      code == 2 and not any(c.startswith("sg-netctl") for c in calls()), (code, lines))

# ---- the lock screen's picture (published into a 1733 drop for sg-lockd)
import pwd
drop = os.path.join(tmp, "lockscreen")
os.mkdir(drop)
os.chmod(drop, 0o1733)
ENV["SG_LOCKSCREEN_DIR"] = drop
me = pwd.getpwuid(os.getuid()).pw_name
png = os.path.join(tmp, "pic.png")
with open(png, "wb") as f:
    f.write(b"\x89PNG\r\n\x1a\n" + b"\0" * 64)
fake = os.path.join(tmp, "fake.jpg")
with open(fake, "wb") as f:
    f.write(b"#!/bin/sh\n")
code, lines = ctl("lockscreen")
check("lockscreen: nothing published yet", code == 0 and "LOCKSCREEN no\tyes" in lines, lines)
code, lines = ctl("lockscreen", "picture", fake)
check("lockscreen: a non-picture is refused", code == 2 and not os.path.exists(os.path.join(drop, me)), lines)
code, lines = ctl("lockscreen", "picture", png)
st = os.stat(os.path.join(drop, me)) if os.path.exists(os.path.join(drop, me)) else None
check("lockscreen: a picture is published as the user's own, readable file",
      code == 0 and st and st.st_uid == os.getuid() and st.st_mode & 0o777 == 0o644 and "LOCKSCREEN yes\tyes" in lines, lines)
code, lines = ctl("lockscreen", "signin", "no")
check("lockscreen: the sign-in switch", code == 0 and "LOCKSCREEN yes\tno" in lines, lines)
code, lines = ctl("lockscreen", "signin", "maybe")
check("lockscreen: a bad switch value is refused", code == 2, lines)
code, lines = ctl("lockscreen", "picture", "default")
check("lockscreen: back to the system's picture", code == 0 and "LOCKSCREEN no\tno" in lines, lines)
check("lockscreen: no temporary files left in the drop", sorted(os.listdir(drop)) == [me + ".signin"], os.listdir(drop))

# ---- look: Linux programs follow the user's mode and accent
stand_in("gsettings", """[ "$1" = list-keys ] && printf 'color-scheme\\naccent-color\\ngtk-theme\\n'; exit 0""")
cfg = ENV["XDG_CONFIG_HOME"]
os.makedirs(os.path.join(cfg, "gtk-3.0"), exist_ok=True)
with open(os.path.join(cfg, "gtk-3.0", "settings.ini"), "w") as f:
    f.write("[Settings]\ngtk-font-name=Inter 10\ngtk-application-prefer-dark-theme=false\n")


def ini(ver):
    try:
        with open(os.path.join(cfg, ver, "settings.ini")) as f:
            return f.read()
    except OSError:
        return ""


os.makedirs(os.path.join(cfg, "gtk-4.0"), exist_ok=True)
with open(os.path.join(cfg, "gtk-4.0", "gtk.css"), "w") as f:
    f.write("window { padding: 1px; }\n")


def css(ver):
    try:
        with open(os.path.join(cfg, ver, "gtk.css")) as f:
            return f.read()
    except OSError:
        return ""


code, lines = ctl("session-start")
check("session-start: libadwaita's window buttons square, as every other window's (GTK 4 only)",
      "windowcontrols > button { border-radius: 0" in css("gtk-4.0") and "windowcontrols" not in css("gtk-3.0"),
      css("gtk-4.0"))
check("session-start with no look chosen: libadwaita's accent the theme's purple, the user's CSS kept",
      "--accent-bg-color: #7030c0;" in css("gtk-4.0") and "window { padding: 1px; }" in css("gtk-4.0")
      and "prefer-dark" not in ini("gtk-4.0"), css("gtk-4.0") + "|" + ini("gtk-4.0"))
open(LOG, "w").close()
code, lines = ctl("look", "dark", "7B2FBE")
check("look dark: answers the look", code == 0 and "LOOK dark\t7b2fbe" in lines, lines)
check("look dark: GTK 3 and 4 prefer dark, the file's other settings kept",
      "gtk-application-prefer-dark-theme=true" in ini("gtk-3.0") and "gtk-font-name=Inter 10" in ini("gtk-3.0")
      and ini("gtk-3.0").count("prefer-dark-theme") == 1 and "gtk-application-prefer-dark-theme=true" in ini("gtk-4.0"),
      ini("gtk-3.0") + "|" + ini("gtk-4.0"))
check("look dark: libadwaita's accent in GTK 4's gtk.css (the portal says none), lighter for text, the user's own CSS kept",
      "--accent-bg-color: #7b2fbe;" in css("gtk-4.0") and "@define-color accent_bg_color #7b2fbe;" in css("gtk-4.0")
      and "--accent-color: #a977d4;" in css("gtk-4.0") and "window { padding: 1px; }" in css("gtk-4.0")
      and "@define-color accent_bg_color #7b2fbe;" in css("gtk-3.0"), css("gtk-4.0"))
check("look dark: GTK 3's gtk.css has the named colours, not GTK 4's :root variables (GTK 3 warned in every program)",
      ":root" not in css("gtk-3.0") and ":root" in css("gtk-4.0"), css("gtk-3.0"))
got = calls()
check("look dark: the desktop's color-scheme and the nearest accent (purple)",
      "gsettings set org.gnome.desktop.interface color-scheme prefer-dark" in got
      and "gsettings set org.gnome.desktop.interface accent-color purple" in got, got)
open(LOG, "w").close()
code, lines = ctl("look", "light", "0078d4")
got = calls()
check("look light: GTK light, color-scheme default, accent blue",
      "gtk-application-prefer-dark-theme=false" in ini("gtk-3.0") and "gtk-application-prefer-dark-theme=false" in ini("gtk-4.0")
      and "gsettings set org.gnome.desktop.interface color-scheme default" in got
      and "gsettings set org.gnome.desktop.interface accent-color blue" in got, got)
check("look light: the accent changed in gtk.css, one block, the user's CSS still there",
      css("gtk-4.0").count("Stained Glass: the accent colour") == 1 and "--accent-bg-color: #0078d4; --accent-color: #0078d4;" in css("gtk-4.0")
      and "7b2fbe" not in css("gtk-4.0") and "window { padding: 1px; }" in css("gtk-4.0"), css("gtk-4.0"))
code, lines = ctl("look", "dim", "123456")
check("look: a mode that is not dark or light is refused", code == 2, lines)
code, lines = ctl("look", "dark", "12345z")
check("look: an accent that is not six hex digits is refused", code == 2, lines)
os.remove(os.path.join(cfg, "gtk-4.0", "settings.ini"))
open(LOG, "w").close()
code, lines = ctl("session-start")
got = calls()
check("session-start: the kept look again", "gtk-application-prefer-dark-theme=false" in ini("gtk-4.0")
      and "gsettings set org.gnome.desktop.interface color-scheme default" in got, got)

# ---- contrast: Linux programs in high contrast with Windows programs (Settings)
with open(os.path.join(cfg, "gtk-3.0", "settings.ini"), "a") as f:
    f.write("gtk-theme-name=sg-glass\n")
override = os.path.join(cfg, "stained-glass", "gtk-theme-override")
open(LOG, "w").close()
code, lines = ctl("contrast", "on", "black")
got = calls()
check("contrast on black: answers it", code == 0 and "CONTRAST black" in lines, lines)
check("contrast on black: GTK 3's HighContrastInverse theme, the file's other settings kept",
      "gtk-theme-name=HighContrastInverse" in ini("gtk-3.0") and "gtk-font-name=Inter 10" in ini("gtk-3.0")
      and ini("gtk-3.0").count("gtk-theme-name") == 1, ini("gtk-3.0"))
check("contrast on black: GNOME's high-contrast on (libadwaita, the portal)",
      "gsettings set org.gnome.desktop.a11y.interface high-contrast true" in got, got)
check("contrast on black: the XSETTINGS manager's theme for running programs",
      os.path.exists(override) and open(override).read().strip() == "HighContrastInverse", "")
code, lines = ctl("contrast", "on", "white")
check("contrast on white: HighContrast", "gtk-theme-name=HighContrast\n" in ini("gtk-3.0"), ini("gtk-3.0"))
open(LOG, "w").close()
code, lines = ctl("contrast", "off")
got = calls()
check("contrast off: the theme the user had back, high-contrast off, no override",
      "gtk-theme-name=sg-glass" in ini("gtk-3.0") and not os.path.exists(override)
      and "gsettings set org.gnome.desktop.a11y.interface high-contrast false" in got, ini("gtk-3.0") + "|" + str(got))
code, lines = ctl("contrast", "on", "pink")
check("contrast: a theme that is not black or white is refused", code == 2, lines)

# ---- printers: CUPS's queues, as Settings groups them under the Windows printer
stand_in("lpstat", """case "$1" in
  -v) echo "device for DYMO_LabelWriter_550: usb://DYMO/LabelWriter%20550?serial=0440"
      echo "device for DYMO_LabelWriter_550_MakersDriver: sgwindrv:/DYMO_LabelWriter_550"
      echo "device for Office: ipp://office.local/ipp/print" ;;
  -p) echo "printer DYMO_LabelWriter_550 is idle.  enabled since Tue Oct  6 07:00:00 2026"
      echo "printer DYMO_LabelWriter_550_MakersDriver now printing DYMO_LabelWriter_550_MakersDriver-4.  enabled since Tue"
      echo "printer Office disabled since Tue Oct  6 07:00:00 2026 -"
      echo "	Paused" ;;
esac""")
stand_in("lpoptions", """case "$2" in
  DYMO_LabelWriter_550) echo "device-uri=usb://x printer-info='DYMO LabelWriter 550' printer-make-and-model='DYMO LabelWriter 550' printer-state=3" ;;
  DYMO_LabelWriter_550_MakersDriver) printf "copies=1 device-uri=sgwindrv:/DYMO_LabelWriter_550 printer-info='DYMO LabelWriter 550 (maker\\047s driver)' printer-location printer-make-and-model='DYMO LabelWriter 550 (maker\\047s driver)' printer-state=4\\n" ;;
  Office) echo "printer-make-and-model=Office\\ Laser" ;;
esac""")
code, lines = ctl("printers")
check("printers: OK, one line a queue", code == 0 and lines[-1] == "OK" and len(lines) == 4, lines)
check("printers: the label printer's queue, its model, USB device, idle, description",
      "QUEUE DYMO_LabelWriter_550\tDYMO LabelWriter 550\tusb://DYMO/LabelWriter%20550?serial=0440\tidle\tDYMO LabelWriter 550" in lines, lines)
check("printers: the maker's-driver queue, printing, its URI naming the Windows printer",
      "QUEUE DYMO_LabelWriter_550_MakersDriver\tDYMO LabelWriter 550 (maker's driver)\tsgwindrv:/DYMO_LabelWriter_550\tprinting\tDYMO LabelWriter 550 (maker's driver)" in lines, lines)
check("printers: a disabled queue is stopped", "QUEUE Office\tOffice Laser\tipp://office.local/ipp/print\tstopped\t" in lines, lines)
code, lines = ctl("printers", "add")
check("printers: arguments are refused", code == 2, lines)

# ---- keyboard: the user's layouts (Settings > Time & Language > Language) -------------------------
import socket
import threading

KCTL = os.path.join(tmp, "ctl.sock")
asked = []
answers = {"KEYBOARD": "OK group=1 count=2 layout=us,de variant= options=grp:win_space_toggle"}


def fake_compositor():
    s = socket.socket(socket.AF_UNIX)
    s.bind(KCTL)
    s.listen(4)
    while True:
        c, _ = s.accept()
        line = c.recv(700).decode().strip()
        asked.append(line)
        reply = answers.get(line) or answers.get(line.split(" ")[0]) or "OK"
        c.sendall(reply.encode() + b"\n")
        c.close()


threading.Thread(target=fake_compositor, daemon=True).start()
while not os.path.exists(KCTL):
    time.sleep(0.05)
machine = os.path.join(tmp, "default-keyboard")
with open(machine, "w") as f:
    f.write('XKBMODEL="pc105"\nXKBLAYOUT="us,de"\nXKBVARIANT=""\nXKBOPTIONS="grp:win_space_toggle"\nBACKSPACE="guess"\n')
KENV = dict(ENV, SG_KEYBOARD_FILE=machine, SG_LOCK_CONTROL=KCTL)
own = os.path.join(ENV["XDG_CONFIG_HOME"], "stained-glass", "keyboard")
code, lines = ctl("keyboard", env=KENV)
check("keyboard: the machine's layouts while the user has none of their own, and the one typing now",
      code == 0 and lines == ["KEYBOARD us,de\t\tgrp:win_space_toggle\tno", "CURRENT 1", "OK"], lines)
code, lines = ctl("keyboard", "set", "fr,de", "-", "grp:win_space_toggle", env=KENV)
check("keyboard set: the compositor is given them at once (KEYMAP) and they apply",
      code == 0 and lines == ["APPLIED yes", "OK"] and asked[-1] == "KEYMAP fr,de - grp:win_space_toggle", (lines, asked))
try:
    kept = open(own).read()
except OSError:
    kept = ""
check("keyboard set: kept for every sign-in in the user's own file (the machine's model)",
      kept == 'XKBMODEL="pc105"\nXKBLAYOUT="fr,de"\nXKBVARIANT=""\nXKBOPTIONS="grp:win_space_toggle"\n', kept)
code, lines = ctl("keyboard", env=KENV)
check("keyboard: now the user's own", lines[0] == "KEYBOARD fr,de\t\tgrp:win_space_toggle\tyes", lines)
code, lines = ctl("keyboard", "set", "us,us", ",dvorak", "-", env=KENV)
check("keyboard set: a variant, no options", code == 0 and asked[-1] == "KEYMAP us,us ,dvorak -" and
      'XKBVARIANT=",dvorak"' in open(own).read() and 'XKBOPTIONS=""' in open(own).read(), (asked[-1:], lines))
for bad in (["us;id", "-", "-"], ["us,de,fr,it,es", "-", "-"], ["us", "-", "grp:x;rm"], ["us", "a,b", "-"], ["US", "-", "-"]):
    code, lines = ctl("keyboard", "set", *bad, env=KENV)
    check("keyboard set refuses %s" % " ".join(bad), code == 2 and lines[-1].startswith("ERROR invalid"), lines)
answers["KEYMAP"] = "ERR no such layout"
code, lines = ctl("keyboard", "set", "zz", "-", "-", env=KENV)
check("keyboard set: the compositor's refusal is the answer, and nothing is kept",
      code == 1 and lines[-1].startswith("ERROR failed") and 'XKBLAYOUT="us,us"' in open(own).read(), lines)
del answers["KEYMAP"]
NOCOMP = dict(KENV)
del NOCOMP["SG_LOCK_CONTROL"]
code, lines = ctl("keyboard", "set", "de", "-", "-", env=NOCOMP)
check("keyboard set outside a session: kept for the next sign-in (APPLIED no)",
      lines == ["APPLIED no", "OK"] and 'XKBLAYOUT="de"' in open(own).read(), lines)
# sg-session-start takes the user's own (sg-common.sh's sg_user_keyboard_env) in place of the machine's
COMMON = os.path.join(HERE, "..", "lib", "sg-common.sh")
def session_layout(env):
    r = subprocess.run(["sh", "-c", '. "$1"; sg_user_keyboard_env; echo "$XKB_DEFAULT_LAYOUT|$XKB_DEFAULT_OPTIONS"',
                        "sh", COMMON], env=env, capture_output=True, text=True, timeout=20)
    return r.stdout.strip()
SENV2 = dict(KENV, SG_LIB=os.path.join(HERE, "..", "lib"))
check("the session starts with the user's own layouts", session_layout(SENV2) == "de|", session_layout(SENV2))
got = session_layout(dict(SENV2, SG_MUTANT_KBD_MACHINE_ONLY="1"))
check("MUTANT KBD_MACHINE_ONLY (the machine's layouts) is caught", got == "us,de|grp:win_space_toggle", got)

# ---- usage
code, lines = ctl("reboot")
check("an unknown command is refused", code == 2 and lines[-1].startswith("ERROR invalid"), lines)

print("settingsctl-test: %s" % ("FAIL (%d)" % FAILS if FAILS else "PASS"))
sys.exit(1 if FAILS else 0)
