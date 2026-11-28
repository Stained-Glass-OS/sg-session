#!/usr/bin/python3
# The sound scheme's sounds ("Stained Glass Default" in Control Panel > Sound >
# Sounds): what Windows programs' system sounds play -- MessageBeep and message
# boxes (Asterisk, Exclamation, Critical Stop, Question, Default Beep), toasts
# (Notification), a device coming and going, User Account Control, the
# battery's alarms, the Recycle Bin. Our own, made here from a few soft bell
# notes (no recording, no licence to keep); HKLM\Software\Stained Glass\
# AppEvents (sg-shell's defaults/93-sg-sound-scheme.reg) names them.
#   make-scheme-sounds.py OUTDIR    (OUTDIR/*.wav)
# SPDX-License-Identifier: AGPL-3.0-or-later
import math
import os
import struct
import sys
import wave

RATE = 48000
PEAK = 0.26

# note frequencies
N = {"E5": 659.25, "G5": 783.99, "A5": 880.00, "B5": 987.77, "C6": 1046.50, "D6": 1174.66,
     "E6": 1318.51, "G6": 1567.98, "C5": 523.25, "A4": 440.00, "F5": 698.46, "D5": 587.33,
     "Bb4": 466.16, "F4": 349.23}


def bell(f, t, decay=7.0):
    if t < 0:
        return 0.0
    attack = min(1.0, t / 0.004)
    return attack * (math.exp(-decay * t) * math.sin(2 * math.pi * f * t)
                     + 0.22 * math.exp(-decay * 1.6 * t) * math.sin(4 * math.pi * f * t)
                     + 0.06 * math.exp(-decay * 2.4 * t) * math.sin(6 * math.pi * f * t)) / 1.28


def write(path, notes, length, decay=7.0, gain=1.0):
    """notes: (start seconds, note name, level)"""
    frames = bytearray()
    for i in range(int(RATE * length)):
        t = i / RATE
        tail = min(1.0, (length - t) / 0.03)
        v = sum(level * bell(N[name], t - start, decay) for start, name, level in notes)
        v *= PEAK * gain * tail
        frames += struct.pack("<h", int(max(-1.0, min(1.0, v)) * 32767))
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(bytes(frames))


SOUNDS = {
    # message boxes and MessageBeep
    "asterisk.wav":        ([(0, "E6", 1.0)], 0.6, 6.0),
    "exclamation.wav":     ([(0, "C6", 0.9), (0.09, "G5", 0.8)], 0.7, 6.0),
    "critical-stop.wav":   ([(0, "A4", 0.9), (0, "E5", 0.5), (0.12, "F4", 0.9)], 0.8, 5.0),
    "default-beep.wav":    ([(0, "A5", 1.0)], 0.45, 9.0),
    "question.wav":        ([(0, "G5", 0.8), (0.1, "D6", 0.8)], 0.6, 7.0),
    # notifications
    "notification.wav":    ([(0, "C6", 0.8), (0.08, "E6", 0.7), (0.16, "G6", 0.6)], 0.8, 6.0),
    "system-notification.wav": ([(0, "G5", 0.8), (0.09, "C6", 0.8)], 0.6, 6.5),
    "mail.wav":            ([(0, "E6", 0.7), (0.07, "C6", 0.7)], 0.6, 7.0),
    # devices
    "device-connect.wav":  ([(0, "G5", 0.8), (0.13, "C6", 1.0)], 0.6, 7.0),
    "device-disconnect.wav": ([(0, "C6", 0.8), (0.13, "G5", 1.0)], 0.6, 7.0),
    "device-fail.wav":     ([(0, "D5", 0.8), (0.12, "D5", 0.8), (0.24, "Bb4", 0.9)], 0.8, 7.0),
    # User Account Control, the battery, the Recycle Bin, navigation
    "uac.wav":             ([(0, "C5", 0.7), (0, "G5", 0.5), (0.1, "E5", 0.7)], 0.8, 4.5),
    "battery-low.wav":     ([(0, "E5", 0.8), (0.15, "C5", 0.8)], 0.7, 6.0),
    "battery-critical.wav": ([(0, "E5", 0.9), (0.12, "C5", 0.9), (0.24, "E5", 0.9), (0.36, "C5", 0.9)], 0.9, 6.0),
    "recycle.wav":         ([(0, "D6", 0.5), (0.05, "A5", 0.5), (0.1, "F5", 0.5), (0.15, "D5", 0.5)], 0.6, 9.0),
    "print-complete.wav":  ([(0, "C6", 0.7), (0.1, "C6", 0.7)], 0.5, 8.0),
}

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
for name, (notes, length, decay) in SOUNDS.items():
    write(os.path.join(out, name), notes, length, decay)
