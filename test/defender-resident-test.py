#!/usr/bin/python3
# SG Defender keeps clamd's definitions loaded while a Windows session runs
# (GitHub #47, "do it like Windows": Windows Defender's engine stays
# resident), and a program's start never waits a whole scan time again for a
# file whose scan is already running:
#  1. a signed-in person's Windows program keeps clamd loaded past the idle time;
#     signed out, it is unloaded; a session that starts with it unloaded
#     loads it at once (not on its first new program);
#  2. a scan that timed out is not a verdict: the file is scanned again (and
#     an infected one blocked) -- never remembered as clean;
#  3. starts of a file whose scan is running share that scan and its wait:
#     one clamd scan, and no new full wait for the later ones; a finding
#     after the start went ahead is told to the person;
#  4. a person's scan slots go to the waiting programs in turn: one program's
#     burst of new files does not keep another's single file waiting behind
#     all of it (Task Manager behind a browser's update).
# Here the stand-in clamd plays systemd's socket activation (SIGUSR1 unloads
# it, the next connection loads it) and a copy of sleep with its own name
# plays a Windows program (Wine's loader); nothing of the machine's is touched.
#   defender-resident-test.py [--mutant NAME]   --list-mutants
# SPDX-License-Identifier: AGPL-3.0-or-later
import array
import glob
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EICAR = b"X5O!P%@AP[4\\PZX54(P^)7CC)7}$EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*"
MUTANTS = {
    "LOADER_IN_BIN_ONLY": ('    loader = WINE_DIR.rstrip("/") + "/"\n', '    loader = os.path.join(WINE_DIR, "bin") + "/"\n'),
    "SESSION_IGNORED": ("        if windows_sessions():\n", "        if False:\n"),
    "NO_PRELOAD": ("                threading.Thread(target=preload, daemon=True).start()\n",
                   "                pass\n"),
    "TIMEOUT_CACHED_CLEAN": ("        if r is None:\n            pass\n",
                             "        if r is None:\n            verdicts.put(self.key, False, None)\n"),
    "NOT_SHARED": ("        job = scans.get(key)\n        if job is None:\n",
                   "        job = None\n        if job is None:\n"),
    "DEADLINE_PER_START": ("        if shared_wait and job.deadline is None:\n", "        if shared_wait:\n"),
    "NO_LATE_NOTICE": ("            if late and self.by_start and self.result", "            if False and self.result"),
    "UNFAIR": ("            self.queues.setdefault(pid, collections.deque())", "            self.queues.setdefault(0, collections.deque())"),
}
RC = 0

ASK = r'''
import array, socket, sys, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(40)
s.connect(sys.argv[1])
f = open(sys.argv[2], "rb")
fd = f.fileno()
t = time.monotonic()
s.sendmsg([("SCAN1 image " + sys.argv[2] + "\n").encode()], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [fd]))])
data = b""
while not data.endswith(b"\n"):
    b = s.recv(4096)
    if not b:
        break
    data += b
print("%s %.2f" % (data.decode().strip().split(" ")[0], time.monotonic() - t))
'''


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
    T = tempfile.mkdtemp(prefix="sgdefres-")
    procs = []
    try:
        return run(T, mutant, procs)
    finally:
        for p in procs:      # only what this test started, by its own handles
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
    run_dir, users = os.path.join(T, "run"), os.path.join(T, "users")
    os.makedirs(run_dir)
    os.makedirs(users)
    clog, events, delay = os.path.join(T, "scanned"), os.path.join(T, "events"), os.path.join(T, "delay")
    open(events, "w").close()
    open(clog, "w").close()
    os.makedirs(os.path.join(T, "wine", "bin"))
    ws_bin = os.path.join(T, "wine", "bin", "wine-preloader")    # this test's own "Windows program" (Wine's loader)
    shutil.copy("/bin/sleep", ws_bin)
    ws_lib = os.path.join(T, "wine", "lib", "wine", "x86_64-unix", "wine-preloader")    # where Wine 12 has it
    os.makedirs(os.path.dirname(ws_lib))
    shutil.copy("/bin/sleep", ws_lib)
    env = dict(os.environ, FAKE_CLAMD_EVENTS=events, FAKE_CLAMD_LOAD="1.0", FAKE_CLAMD_DELAY_FILE=delay,
               SG_DEFENDER_CONF=os.path.join(T, "defender.conf"),
               SG_DEFENDER_STATE=os.path.join(T, "state"), SG_DEFENDER_NOTICES=os.path.join(T, "notices"),
               SG_DEFENDER_HOMES=home, SG_DEFENDER_CLAMD=os.path.join(T, "clamd.sock"), SG_DEFENDER_RUNTIME=run_dir,
               SG_DEFENDER_EXCLUSIONS=os.path.join(T, "exclusions"), SG_DEFENDER_PREFIX=os.path.join(T, "prefix"),
               SG_DEFENDER_SCHEDULE_HOURS="1000", SG_DEFENDER_SCAN_TIMEOUT="4", SG_DEFENDER_ENGINE_CHECK="0.2",
               SG_DEFENDER_WINE_DIR=os.path.join(T, "wine"), SG_DEFENDER_GROUP="sg-no-such-group",
               SG_DEFENDER_IDLE_MINUTES="0.03",       # 1.8 s
               SG_DEFENDER_CLIENT_WAIT="2", SG_DEFENDER_LOGGED_IN=users,
               SG_DEFENDER_UID_MIN=str(min(os.getuid(), 1000)))    # CI runs this as root
    clamd = subprocess.Popen([sys.executable, os.path.join(HERE, "test", "defender-fake-clamd.py"),
                              env["SG_DEFENDER_CLAMD"], clog], env=env)
    procs.append(clamd)
    env["SG_DEFENDER_CLAMD_STOP"] = "kill -USR1 %d" % clamd.pid
    slog = os.path.join(T, "service.log")
    with open(slog, "w") as lf:
        svc = subprocess.Popen([sys.executable, src], env=env, stderr=lf)
    procs.append(svc)
    sock = os.path.join(run_dir, "socket")
    for _ in range(100):
        if os.path.exists(sock) and os.path.exists(env["SG_DEFENDER_CLAMD"]):
            break
        time.sleep(0.05)

    def ask(path, timeout=40):
        fd = os.open(path, os.O_RDONLY)
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            s.settimeout(timeout)
            s.connect(sock)
            t = time.monotonic()
            s.sendmsg([("SCAN1 image %s\n" % path).encode()], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [fd]))])
            data = b""
            while not data.endswith(b"\n"):
                b = s.recv(4096)
                if not b:
                    break
                data += b
            return data.decode().strip(), time.monotonic() - t
        finally:
            s.close()
            os.close(fd)

    def ev():
        with open(events) as f:
            return f.read().split()

    def wait_for(what, n, secs):
        end = time.monotonic() + secs
        while time.monotonic() < end and ev().count(what) < n:
            time.sleep(0.1)
        return ev().count(what) >= n

    def scans_of(path):
        with open(clog) as f:
            return sum(1 for line in f if line.split(" ")[0] == path)

    def set_delay(secs):
        with open(delay, "w") as f:
            f.write(str(secs))

    w = os.path.join(T, "w")
    os.makedirs(w)

    def make(name, body):
        p = os.path.join(w, name)
        with open(p, "wb") as f:
            f.write(body)
        return p

    me = str(os.getuid())
    signed_in = os.path.join(users, me)

    # -- 1. a Windows session keeps clamd loaded; signed out it is unloaded; a new session loads it
    ws = subprocess.Popen([ws_bin, "600"])
    procs.append(ws)
    open(signed_in, "w").close()
    ok(ask(make("tool.exe", b"MZ clean program"))[0] == "ALLOW", "a clean program runs")
    time.sleep(6)            # more than three times the idle time
    ok("UNLOAD" not in ev(), "a Windows session is running: clamd stays loaded past the idle time")
    ok("someone is signed in with programs running" in open(slog).read(), "...and the service says why")
    os.unlink(signed_in)     # the person signs out (their program lingers a moment)
    ok(wait_for("UNLOAD", 1, 8), "no one signed in with a Windows session: unloaded after the idle time (issue #10)")
    n_load = ev().count("LOAD")
    open(signed_in, "w").close()     # signs in again: the session's program is running
    ok(wait_for("LOAD", n_load + 1, 5), "a Windows session that starts with clamd unloaded loads it at once, before any scan")
    ws.kill()
    ws.wait()
    ok(wait_for("UNLOAD", 2, 8), "the session's Windows programs gone: unloaded again after the idle time")

    # -- 2. a scan that timed out is not a verdict
    open(signed_in, "w").close()
    ws = subprocess.Popen([ws_lib, "600"])     # a session again, on Wine 12: clamd stays loaded for the rest
    procs.append(ws)
    ok(wait_for("LOAD", n_load + 2, 15), "a session whose programs run from Wine 12's loader: loaded again too")
    bad = make("setup.exe", b"MZ" + EICAR)
    set_delay(6)                         # longer than the service's own clamd time limit (4 s)
    r, took = ask(bad)
    ok(r == "ALLOW", "a start whose scan does not finish in time goes ahead (as before; %s after %.1f s)" % (r, took))
    time.sleep(4.5)                      # the scan has timed out in the service
    set_delay(0)
    r, took = ask(bad)
    ok(r.startswith("BLOCK"), "a timed-out scan was not kept as clean: the file is scanned again and blocked (%s)" % r)
    ok(scans_of(bad) == 2, "...scanned twice (%d)" % scans_of(bad))

    # -- 3. one shared scan, one shared wait
    set_delay(3.5)
    shared = make("shared.dll", b"MZ a DLL every process loads")
    out = {}

    def later(name, after, path):
        time.sleep(after)
        out[name] = ask(path)

    ths = [threading.Thread(target=later, args=(n, a, shared)) for n, a in (("first", 0), ("second", 1.0), ("third", 2.4))]
    for th in ths:
        th.start()
    for th in ths:
        th.join()
    ok(all(out[n][0] == "ALLOW" for n in out), "starts of a file still being scanned go ahead when the first one's time is up")
    ok(out["second"][1] < 1.6, "a second start shares the first one's wait (%.2f s, not a new 2 s)" % out["second"][1])
    ok(out["third"][1] < 0.6, "a start after that time does not wait again for the same running scan (%.2f s)" % out["third"][1])
    time.sleep(1.5)
    ok(scans_of(shared) == 1, "...and clamd scanned the file once (%d)" % scans_of(shared))
    r, took = ask(shared)
    ok(r == "ALLOW" and took < 0.5 and scans_of(shared) == 1, "the finished scan is the verdict: the next start is at once")
    set_delay(3.5)
    late = make("late.exe", b"MZ" + EICAR + b" late")
    r, took = ask(late)
    ok(r == "ALLOW", "an infected file whose scan is slow: the start went ahead (%s)" % r)
    time.sleep(2.5)
    told = []
    for n in glob.glob(os.path.join(T, "notices", me, "*.json")):
        try:
            told.append(json.load(open(n)))
        except (OSError, ValueError):
            pass
    ok(any(x.get("action") == "found" and x.get("name") == "late.exe" for x in told),
       "...and what its scan found afterwards is told to the person")
    ok(ask(late)[0].startswith("BLOCK"), "...and stops its next start")

    # -- 4. turns: one program's burst does not keep another waiting behind all of it
    set_delay(0.6)       # 4 slots: the burst's 12 files take 1.8 s; a start waits 2 s at most here
    burst = [make("brave%02d.dll" % i, b"MZ part %d of a browser update" % i) for i in range(12)]
    res = {}

    def one(p):
        res[p] = ask(p)

    ths = [threading.Thread(target=one, args=(p,)) for p in burst]
    for th in ths:
        th.start()
    time.sleep(0.3)
    tm = make("taskmgr-part.dll", b"MZ another program's file")
    other = subprocess.run([sys.executable, "-c", ASK, sock, tm], capture_output=True, text=True, timeout=60)
    for th in ths:
        th.join()
    try:
        verdict, took = other.stdout.split()[0], float(other.stdout.split()[1])
    except (IndexError, ValueError):
        verdict, took = (other.stdout + other.stderr).strip()[-300:], 99.0
    ok(verdict == "ALLOW" and took < 1.6,
       "another program's file gets the next free scan slot, not the end of the burst's queue (%.2f s%s)"
       % (took, "" if took < 99 else ": " + verdict))
    set_delay(0)
    return RC


if __name__ == "__main__":
    sys.exit(main())
