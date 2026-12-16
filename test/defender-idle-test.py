#!/usr/bin/python3
# SG Defender gives clamd's memory back (issue #10): clamd, about 1 GB of
# definitions, is unloaded once nothing has been scanned for a while and
# loaded again by the next scan (systemd's socket activation; here the
# stand-in clamd plays it: SIGUSR1 unloads it, the next connection loads it).
# A program known from before starts with clamd unloaded and does not load
# it; a new one loads it and is scanned -- an infected one is still blocked.
#   defender-idle-test.py [--mutant NAME]   --list-mutants
# SPDX-License-Identifier: AGPL-3.0-or-later
import array
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EICAR = b"X5O!P%@AP[4\\PZX54(P^)7CC)7}$EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*"
MUTANTS = {
    "NEVER_UNLOADED": ("            engine[\"unloaded\"] = True\n        rss = clamd_rss()",
                       "            continue\n        rss = clamd_rss()"),
    "VERSION_LOADS": ("    if engine[\"unloaded\"] and engine[\"version\"]:     # asking would load it",
                      "    if False:     # asking would load it"),
    "UNLOADED_WHILE_SCANNING": ("            if engine[\"unloaded\"] or engine[\"inflight\"] or queued or jobs or scans or",
                                "            if engine[\"unloaded\"] or queued or jobs or"),
    "CONF_IGNORED": ("                if k == \"unload_minutes\":", "                if False:"),
}
RC = 0


def ok(cond, what):
    global RC
    print(("PASS  " if cond else "FAIL  ") + what)
    if not cond:
        RC = 1


def main():
    mutant = None
    if sys.argv[1:2] == ["--list-mutants"]:
        print("\n".join(MUTANTS))
        return 0
    if sys.argv[1:2] == ["--mutant"]:
        mutant = sys.argv[2]
    T = tempfile.mkdtemp(prefix="sgdefidle-")
    procs = []
    try:
        return run(T, mutant, procs)
    finally:
        for p in procs:
            p.kill()
            p.wait()
        shutil.rmtree(T, ignore_errors=True)


def run(T, mutant, procs):
    src = os.path.join(HERE, "bin", "sg-defender")
    if mutant:
        text = open(src).read()
        a, b = MUTANTS[mutant]
        assert a in text, (mutant, a)
        src = os.path.join(T, "mutant.py")
        with open(src, "w") as f:
            f.write(text.replace(a, b))
    home = os.path.join(T, "home")
    for d in ("Downloads", "Desktop"):
        os.makedirs(os.path.join(home, d))
    os.makedirs(os.path.join(T, "prefix", "drive_c"))
    run_dir = os.path.join(T, "run")
    os.makedirs(run_dir)
    clog, events, conf = os.path.join(T, "scanned"), os.path.join(T, "events"), os.path.join(T, "defender.conf")
    open(events, "w").close()
    env = dict(os.environ, FAKE_CLAMD_EVENTS=events, FAKE_CLAMD_LOAD="1.0", SG_DEFENDER_CONF=conf,
               SG_DEFENDER_LOGGED_IN=os.path.join(T, "nobody-signed-in"),
               SG_DEFENDER_STATE=os.path.join(T, "state"), SG_DEFENDER_NOTICES=os.path.join(T, "notices"),
               SG_DEFENDER_HOMES=home, SG_DEFENDER_CLAMD=os.path.join(T, "clamd.sock"), SG_DEFENDER_RUNTIME=run_dir,
               SG_DEFENDER_EXCLUSIONS=os.path.join(T, "exclusions"), SG_DEFENDER_PREFIX=os.path.join(T, "prefix"),
               SG_DEFENDER_SCHEDULE_HOURS="1000", SG_DEFENDER_SCAN_TIMEOUT="10", SG_DEFENDER_ENGINE_CHECK="0.2",
               SG_DEFENDER_WINE_DIR=os.path.join(T, "wine"), SG_DEFENDER_GROUP="sg-no-such-group",
               SG_DEFENDER_IDLE_MINUTES="0.03")     # 1.8 s
    clamd = subprocess.Popen([sys.executable, os.path.join(HERE, "test", "defender-fake-clamd.py"), env["SG_DEFENDER_CLAMD"],
                              clog], env=env)
    procs.append(clamd)
    pidf = os.path.join(T, "clamd.pid")
    with open(pidf, "w") as f:
        f.write(str(clamd.pid))
    env["SG_DEFENDER_CLAMD_STOP"] = "kill -USR1 $(cat %s)" % pidf
    with open(os.path.join(T, "service.log"), "w") as lf:
        svc = subprocess.Popen([sys.executable, src], env=env, stderr=lf)
    procs.append(svc)
    sock = os.path.join(run_dir, "socket")
    for _ in range(100):
        if os.path.exists(sock) and os.path.exists(env["SG_DEFENDER_CLAMD"]):
            break
        time.sleep(0.05)

    def ask(line, fd=None, timeout=20):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(timeout)
        s.connect(sock)
        s.sendmsg([line.encode() + b"\n"], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [fd]))] if fd is not None else [])
        data = b""
        while not data.endswith(b"\n"):
            b = s.recv(4096)
            if not b:
                break
            data += b
        s.close()
        return data.decode().strip()

    def scan(path):
        fd = os.open(path, os.O_RDONLY)
        try:
            return ask("SCAN1 image " + path, fd)
        finally:
            os.close(fd)

    def ev():
        with open(events) as f:
            return f.read().split()

    def wait_for(what, n, secs):
        end = time.monotonic() + secs
        while time.monotonic() < end and ev().count(what) < n:
            time.sleep(0.1)
        return ev().count(what) >= n

    w = os.path.join(T, "w")
    os.makedirs(w)
    files = {}
    for name, body in (("tool.exe", b"MZ clean program"), ("new.exe", b"MZ another clean one"),
                       ("setup.exe", b"MZ" + EICAR), ("slow.exe", b"MZ slow one")):
        files[name] = os.path.join(w, name)
        with open(files[name], "wb") as f:
            f.write(body)

    # loaded: a program is scanned and known
    ok(scan(files["tool.exe"]) == "ALLOW", "a clean program runs (scanned with clamd loaded)")
    # 1. unused for a while: unloaded
    ok(wait_for("UNLOAD", 1, 6), "clamd unused for the set time: unloaded (its memory given back)")
    log = open(os.path.join(T, "service.log")).read()
    ok("clamd unloaded after" in log, "...and the service says so")
    # 2. a known program starts with clamd unloaded, without loading it (nor asking its version)
    time.sleep(0.6)          # past SG_DEFENDER_ENGINE_CHECK: a version check would be due
    n_ver, n_scans = ev().count("VERSION"), len(open(clog).read().splitlines())
    t = time.monotonic()
    r = scan(files["tool.exe"])
    took = time.monotonic() - t
    time.sleep(0.3)
    ok(r == "ALLOW" and took < 0.5, "a program known from before starts at once with clamd unloaded (%.2f s)" % took)
    ok("LOAD" not in ev() and ev().count("VERSION") == n_ver, "...without loading clamd, not even to ask its version")
    ok(len(open(clog).read().splitlines()) == n_scans, "...and is not scanned again")
    # 3. a new infected program: clamd loaded again for it, and it is blocked (not let through)
    r = scan(files["setup.exe"])
    ok(r.startswith("BLOCK"), "a new infected program with clamd unloaded: loaded again, scanned, blocked (%s)" % r)
    ok(ev().count("LOAD") == 1, "...clamd was loaded once for it")
    ok(scan(files["new.exe"]) == "ALLOW", "a new clean program then runs")
    # 4. not unloaded while a scan is running
    ok(wait_for("UNLOAD", 2, 6), "unused again: unloaded again")
    with open(os.path.join(T, "delay"), "w") as f:
        f.write("3.5")
    env2 = dict(env, FAKE_CLAMD_DELAY_FILE=os.path.join(T, "delay"))
    clamd.kill()
    clamd.wait()
    clamd2 = subprocess.Popen([sys.executable, os.path.join(HERE, "test", "defender-fake-clamd.py"), env["SG_DEFENDER_CLAMD"],
                               clog], env=env2)
    procs.append(clamd2)
    with open(pidf, "w") as f:
        f.write(str(clamd2.pid))
    time.sleep(0.5)
    # (the stand-in is new and loaded; the service still thinks clamd is unloaded: the scan loads "it")
    n_unload = ev().count("UNLOAD")
    r = scan(files["slow.exe"])          # takes 3.5 s, longer than the idle time
    ok(r == "ALLOW" and ev().count("UNLOAD") == n_unload, "clamd is not unloaded in the middle of a long scan")
    # 5. the setting: unload_minutes=0 keeps it loaded
    clamd2.kill()
    clamd2.wait()
    os.unlink(os.path.join(T, "delay"))
    clamd3 = subprocess.Popen([sys.executable, os.path.join(HERE, "test", "defender-fake-clamd.py"), env["SG_DEFENDER_CLAMD"],
                               clog], env=env)
    procs.append(clamd3)
    with open(pidf, "w") as f:
        f.write(str(clamd3.pid))
    time.sleep(0.5)
    with open(conf, "w") as f:
        f.write("enabled=1\nunload_minutes=0\n")
    other = os.path.join(w, "other.exe")
    with open(other, "wb") as f:
        f.write(b"MZ yet another")
    n_unload = ev().count("UNLOAD")
    scan(other)
    time.sleep(4)
    log = open(os.path.join(T, "service.log")).read()
    ok(log.count("clamd unloaded after") == n_unload, "unload_minutes=0 in defender.conf: clamd stays loaded")
    return RC


if __name__ == "__main__":
    sys.exit(main())
