#!/usr/bin/python3
# rdp-console-test.sh's stand-ins, each on a Unix socket, noting what they are asked:
#   greetd DIR LOG accept|refuse|silent|weird   greetd's protocol, on DIR/greetd-1.sock; when it starts a session the
#                                               file DIR/started appears
#   compositor SOCK LOG [START] [old]           a compositor's control socket; not there before the file START is. It
#                                               takes REMOTE and answers as sg-compositor does; old: one that knows no size
# The password goes to LOG as PASSWORD-OK, or PASSWORD-WRONG: never itself.
import json, os, socket, struct, sys, time


def note(log, line):
    with open(log, "a") as f:
        f.write(line + "\n")


def listen(path):
    try:
        os.unlink(path)
    except OSError:
        pass
    s = socket.socket(socket.AF_UNIX)
    s.bind(path)
    s.listen(5)
    return s


def greetd(d, log, how):
    s = listen(d + "/greetd-1.sock")
    while True:
        c, _ = s.accept()
        user = None
        while True:
            h = c.recv(4, socket.MSG_WAITALL)
            if len(h) < 4:
                break
            m = json.loads(c.recv(struct.unpack("=I", h)[0], socket.MSG_WAITALL))
            t = m["type"]

            def say(o):
                b = json.dumps(o, separators=(",", ":")).encode()
                c.sendall(struct.pack("=I", len(b)) + b)
            if t == "cancel_session":
                note(log, "cancel")
                say({"type": "success"})
            elif t == "create_session":
                user = m["username"]
                note(log, "create " + user)
                if how == "silent":
                    continue
                say({"type": "auth_message", "auth_message_type": "info", "auth_message": 'about "success"'})
            elif t == "post_auth_message_response":
                if m.get("response") is None:
                    say({"type": "auth_message", "auth_message_type": "secret", "auth_message": "Password: "})
                    continue
                note(log, "PASSWORD-OK" if m["response"] == 'corr"ect\\horse' else "PASSWORD-WRONG")
                if how == "refuse":
                    say({"type": "error", "error_type": "auth_error", "description": 'x","type":"success"'})
                elif how == "weird":
                    say({"type": "auth_message", "auth_message_type": "secret", "auth_message": "New password: "})
                else:
                    say({"type": "success"})
            elif t == "start_session":
                note(log, "start %s env %s" % (" ".join(m["cmd"]), m["env"]))
                say({"type": "success"})
                open(d + "/started", "w").close()
        c.close()


def compositor(path, log, start, old):
    while start and not os.path.exists(start):
        time.sleep(0.1)
    s = listen(path)
    held = []
    while True:
        c, _ = s.accept()
        c.settimeout(2)
        try:
            b, fds, _, _ = socket.recv_fds(c, 512, 3)
        except OSError:
            b, fds = b"", []
        if b:
            note(log, "%s fds %d" % (b.decode().strip(), len(fds)))
            if b == b"REMOTE\n" or (b.startswith(b"REMOTE ") and not old):
                held += fds
                c.sendall(b"OK remote HEADLESS-1 1x1\n")
            else:
                c.sendall(b"ERR unknown command\n")
        c.close()


if sys.argv[1] == "greetd":
    greetd(*sys.argv[2:5])
else:
    compositor(sys.argv[2], sys.argv[3], (sys.argv[4:5] or [""])[0], "old" in sys.argv[5:])
