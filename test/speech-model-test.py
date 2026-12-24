#!/usr/bin/python3
# Voice typing's model on a machine without it (sg-dictate's fetch_model, as
# sg-speechd runs it): out of the package file our repository publishes. A
# small package file with files of our own, a server on the loopback that
# cuts connections and says no:
#   - every file of the model, and nothing else of the package, is there,
#     checked, and marked complete; progress is told;
#   - a cut connection goes on where it stopped, also in a later run;
#   - a server that no longer has it (404) is asked once, and one that never
#     delivers a few times: a clear message in the status, no trying for ever;
#   - a package file, or a file in it, that is not the pinned one is refused;
#   - a download that was killed, or that a power cut ended, is shown as
#     interrupted (--settle, which the units run), one that goes on is not, and
#     the next one uses what is there;
#   - the size the Control Panel shows is the pin's (model-info.py).
# --mutant NAME (--list-mutants): the same with that part of sg-dictate broken.
# SPDX-License-Identifier: AGPL-3.0-or-later
import hashlib
import http.server
import os
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
import threading
import types

HERE = os.path.dirname(os.path.abspath(__file__))
SPEECH = os.path.join(HERE, "..", "speech")
MUTANTS = {
    # the SHA-256 of what is in the package not looked at
    "FILES_UNCHECKED": ('if got != size or h.hexdigest() != sha:', 'if False:'),
    "PACKAGE_UNCHECKED": ('if _sha256(part) == sgspeech.PACKAGE_SHA256:', 'if True:'),
    "STARTS_OVER": ('open(part, "ab") as f:', 'open(part, "wb") as f:'),
    "NO_RANGE": ('req.add_header("Range", "bytes=%d-" % have)', 'pass'),
    "ASKS_AGAIN_404": ('elif e.code < 500 and e.code not in (408, 429):', 'elif False:'),
    "NEVER_GIVES_UP": ('if idle == 6 or tries >= 60:', 'if tries >= 200:'),
    "SETTLES_NOTHING": ('    if status_fields().get("STATE") == "downloading" and not', '    if False and not'),
    "SETTLES_RUNNING": ("        return True\n    except OSError:\n        return False\n\n\ndef status_fields", "        return False\n    except OSError:\n        return False\n\n\ndef status_fields"),
    "UNPACKS_ALL": ('if key not in want or not m.isreg():\n                    continue',
                    'if key not in want:\n                    tar.extract(m, target, filter="data"); continue'),
}
if "--list-mutants" in sys.argv:
    print("\n".join(MUTANTS))
    sys.exit(0)
try:
    import numpy  # noqa: F401
except ImportError:
    # sgspeech needs it for recognising speech, not for having the model: a
    # build container has none, and this gate runs there all the same
    sys.modules["numpy"] = types.ModuleType("numpy")
if not shutil.which("dpkg-deb"):
    print("SKIP  speech-model-test: no dpkg-deb")
    sys.exit(0)
FAILS = 0


def check(what, ok, detail=""):
    global FAILS
    print("%s  %s%s" % ("PASS" if ok else "FAIL", what, "" if ok else ": %s" % (detail,)))
    FAILS += not ok


T = tempfile.mkdtemp(prefix="sg-speech-model.", dir="/var/tmp")
os.environ["SG_SPEECH_DIR"] = os.path.join(T, "model")
os.environ["SG_SPEECH_PACKAGED_DIR"] = os.path.join(T, "no-package")
os.environ["SG_SPEECH_LIB"] = SPEECH
sys.path.insert(0, SPEECH)
sys.dont_write_bytecode = True
import sgspeech  # noqa: E402
REAL = (sgspeech.PACKAGE_URL, sgspeech.PACKAGE_BYTES, sgspeech.PACKAGE_SHA256)

src = open(os.path.join(SPEECH, "sg-dictate")).read()
if "--mutant" in sys.argv:
    a, b = MUTANTS[sys.argv[sys.argv.index("--mutant") + 1]]
    assert src.count(a) == 1, a
    src = src.replace(a, b)
with open(os.path.join(T, "sg-dictate"), "w") as f:
    f.write(src)
G = runpy.run_path(os.path.join(T, "sg-dictate"), run_name="test")
naps = []


class Clock:   # its waits between tries, not waited for
    monotonic = staticmethod(__import__("time").monotonic)
    sleep = staticmethod(naps.append)


for fn in ("fetch_model", "download_package"):
    G[fn].__globals__["time"] = Clock


def package(name, spoil=None):
    """A package file as build-deb.sh makes it, with a script and a file more."""
    root = os.path.join(T, "root-" + name)
    d = os.path.join(root, "usr/share/stained-glass-speech", sgspeech.MODEL_NAME)
    os.makedirs(d)
    os.makedirs(os.path.join(root, "DEBIAN"))
    os.makedirs(os.path.join(root, "etc"))
    with open(os.path.join(root, "etc/extra"), "w") as f:
        f.write("not the model's")
    for n, data in DATA.items():
        with open(os.path.join(d, n), "wb") as f:
            f.write(data if n != spoil else data[:-1] + b"?")
    with open(os.path.join(d, "extra.bin"), "w") as f:
        f.write("not the model's either")
    with open(os.path.join(root, "DEBIAN/control"), "w") as f:
        f.write("Package: x\nVersion: 1\nArchitecture: all\nMaintainer: x <x@example.org>\nDescription: x\n")
    with open(os.path.join(root, "DEBIAN/postinst"), "w") as f:
        f.write("#!/bin/sh\ntouch %s/script-ran\n" % T)
    os.chmod(os.path.join(root, "DEBIAN/postinst"), 0o755)
    deb = os.path.join(T, name + ".deb")
    subprocess.run(["dpkg-deb", "--root-owner-group", "-Zzstd", "-z1", "--build", root, deb],
                   check=True, stdout=subprocess.DEVNULL)
    return open(deb, "rb").read()


DATA = {n: os.urandom(3000 if n != "encoder-model.int8.onnx" else 5 << 20) for n, _, _ in sgspeech.FILES}
sgspeech.FILES = [(n, len(d), hashlib.sha256(d).hexdigest()) for n, d in DATA.items()]
sgspeech.TOTAL_BYTES = sum(len(d) for d in DATA.values())
GOOD = package("good")
ODD = package("odd", spoil="vocab.txt")


class Server(http.server.BaseHTTPRequestHandler):
    body, code, cuts, asked = b"", 200, [], []

    def do_GET(self):
        c = Server
        rng = re.match(r"bytes=(\d+)-$", self.headers.get("Range", ""))
        at = int(rng.group(1)) if rng else 0
        c.asked.append(at)
        if c.code != 200:
            self.send_error(c.code)
            return
        self.send_response(206 if rng else 200)
        self.send_header("Content-Length", str(len(c.body) - at))
        self.end_headers()
        end = at + c.cuts.pop(0) if c.cuts else len(c.body)
        self.wfile.write(c.body[at:end])

    def log_message(self, *a):
        pass


srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Server)
threading.Thread(target=srv.serve_forever, daemon=True).start()
sgspeech.PACKAGE_URL = "http://127.0.0.1:%d/x.deb" % srv.server_port
target = sgspeech.download_path()


def fetch(body, code=200, cuts=(), sha_of=None, fresh=True):
    """One request to sg-speechd: (its error or None, the progress told, what the server was asked)."""
    if fresh:
        shutil.rmtree(target, ignore_errors=True)
    Server.body, Server.code, Server.cuts, Server.asked = body, code, list(cuts), []
    sgspeech.PACKAGE_BYTES = len(sha_of or body)
    sgspeech.PACKAGE_SHA256 = hashlib.sha256(sha_of or body).hexdigest()
    told = []
    del naps[:]
    try:
        G["fetch_model"](lambda d, t: told.append((d, t)))
        return None, told, Server.asked
    except OSError as e:
        return str(e), told, Server.asked


def status():
    return dict(line.rstrip("\n").split(" ", 1) for line in open(os.path.join(sgspeech.MODEL_DIR, "status")))


def complete():
    return sgspeech.model_downloaded() and all(
        open(os.path.join(target, n), "rb").read() == d for n, d in DATA.items())


err, told, asked = fetch(GOOD)
check("the model comes out of the package file, complete and marked", err is None and complete(), err)
there = sorted(os.listdir(target))
check("...and nothing else of it: no other file, no script run, the package file gone",
      there == sorted(list(DATA) + ["NOTICE", ".verified"]) and not os.path.exists(os.path.join(T, "script-ran")), there)
check("...with its progress told, from 0 to all of it",
      told and told[0][0] == 0 and told[-1] == (len(GOOD), len(GOOD)) and told == sorted(told), told[-2:])
check("...and the status says installed", status().get("STATE") == "installed", status())

err, told, asked = fetch(GOOD, cuts=[2 << 20, 1 << 20])
check("a cut connection goes on where it stopped", err is None and complete() and asked == [0, 2 << 20, 3 << 20],
      (err, asked))

err, told, asked = fetch(GOOD, cuts=[2 << 20] + [0] * 50)
st = status()
check("a server that stops delivering: given up after a few tries (%d)" % len(asked), err and len(asked) <= 8, (err, len(asked)))
check("...and said so: %s" % st.get("MESSAGE"), st.get("STATE") == "failed" and "connection" in st.get("MESSAGE", ""), st)
err, told, asked = fetch(GOOD, fresh=False)
check("asked again later, it goes on from there", err is None and complete() and asked == [2 << 20], (err, asked))

err, told, asked = fetch(GOOD, code=404)
st = status()
check("a server that no longer has it is asked once, no waiting", err and asked == [0] and not naps, (err, asked, naps))
check("...and the message says what to do: %s" % st.get("MESSAGE"),
      st.get("STATE") == "failed" and "404" in st.get("MESSAGE", "") and "updates" in st.get("MESSAGE", ""), st)
err, told, asked = fetch(GOOD, code=503)
check("a server in trouble (503) is asked a few times", err and 2 <= len(asked) <= 8, (err, len(asked)))

bad = GOOD[:100000] + b"?" + GOOD[100001:]
err, told, asked = fetch(bad, sha_of=GOOD)
check("a package file that is not the pinned one is refused, and not kept",
      err and "checksum" in err and not sgspeech.model_downloaded() and len(asked) <= 2
      and not os.path.exists(os.path.join(target, "package.deb.part")), (err, asked))
err, told, asked = fetch(ODD)
check("a file in it that is not the pinned one is refused", err and "vocab.txt" in err and not sgspeech.model_downloaded(), err)

# a real process, killed as it downloads (SIGKILL: it can say nothing), and asked for again
import signal  # noqa: E402
import time  # noqa: E402
shutil.rmtree(target, ignore_errors=True)
sgspeech.PACKAGE_BYTES, sgspeech.PACKAGE_SHA256 = len(GOOD), hashlib.sha256(GOOD).hexdigest()


class Slow(Server):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Length", str(len(GOOD)))
        self.end_headers()
        self.wfile.write(GOOD[:2 << 20])
        self.wfile.flush()
        time.sleep(30)


slow = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Slow)
slow.daemon_threads = True
threading.Thread(target=slow.serve_forever, daemon=True).start()
fast_url, sgspeech.PACKAGE_URL = sgspeech.PACKAGE_URL, "http://127.0.0.1:%d/x.deb" % slow.server_port
pid = os.fork()
if pid == 0:
    try:
        G["fetch_model"](lambda d, t: None)
    finally:
        os._exit(1)
part = os.path.join(target, "package.deb.part")
for _ in range(200):
    if os.path.exists(part) and os.path.getsize(part) == 2 << 20 and status().get("STATE") == "downloading":
        break
    time.sleep(0.05)
before = status()
G["settle"]()
check("a download that is going on is left alone", before.get("STATE") == "downloading" and status() == before
      and G["read_status"]().startswith("MODEL downloading"), (before, status(), G["read_status"]()))
os.kill(pid, signal.SIGKILL)
os.waitpid(pid, 0)
check("killed, it still says downloading in the file: that is what --settle is for", status().get("STATE") == "downloading", status())
check("...and --status does not believe it", G["read_status"]().startswith("MODEL failed it was interrupted"), G["read_status"]())
G["settle"]()
st = status()
check("--settle: shown as interrupted, with what to do", st.get("STATE") == "failed" and "Try again" in st.get("MESSAGE", ""), st)
sgspeech.PACKAGE_URL = fast_url
err, told, asked = fetch(GOOD, fresh=False)
check("...and the next one goes on from what was there", err is None and complete() and asked == [2 << 20], (err, asked))
G["settle"]()
check("--settle leaves an installed model alone", status().get("STATE") == "installed", status())
unit = open(os.path.join(HERE, "..", "systemd", "sg-speechd@.service")).read()
sock = open(os.path.join(HERE, "..", "systemd", "sg-speechd.socket")).read()
check("the units run it: after the service stops, however it does, and at boot",
      re.search(r"^ExecStopPost=/usr/bin/sg-dictate --settle$", unit, re.M)
      and re.search(r"^ExecStartPre=/bin/sh -c '.*/usr/bin/sg-dictate --settle'$", sock, re.M))
info = subprocess.run([sys.executable, os.path.join(SPEECH, "model-info.py")], capture_output=True, text=True).stdout
real = subprocess.run([sys.executable, "-c", "import sys, types; sys.modules['numpy'] = types.ModuleType('numpy'); "
                       "sys.path.insert(0, sys.argv[1]); import sgspeech as s; print(s.PACKAGE_BYTES, sum(f[1] for f in s.FILES))",
                       SPEECH], capture_output=True, text=True).stdout.split()
check("the sizes for the Control Panel are the pin's", info.split() == ["DOWNLOAD", real[0], "INSTALLED", real[1]]
      and int(real[0]) == REAL[1], (info, real))

check("the published package is pinned, at our own repository",
      REAL[0].startswith("https://freesoft.page/apt/pool/main/sg-speech-model-parakeet/") and REAL[1] > 1 << 28
      and re.match(r"[0-9a-f]{64}$", REAL[2]), REAL)
srv.shutdown()
shutil.rmtree(T, ignore_errors=True)
print("speech-model-test: %s" % ("PASS" if not FAILS else "FAIL"))
sys.exit(1 if FAILS else 0)
