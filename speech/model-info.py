#!/usr/bin/python3
"""The speech model's sizes in bytes, from sgspeech.py's pin, for programs
that do not run Python (sg-shell's Control Panel > Speech Recognition reads
/usr/lib/stained-glass/speech/model.info): made when sg-session is installed
into its package, so it changes with the pin.

SPDX-License-Identifier: AGPL-3.0-or-later
"""
import os
import sys
import types

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.modules.setdefault("numpy", types.ModuleType("numpy"))  # not needed for this, nor there in a build
import sgspeech  # noqa: E402

print("DOWNLOAD %d\nINSTALLED %d" % (sgspeech.PACKAGE_BYTES, sgspeech.TOTAL_BYTES))
