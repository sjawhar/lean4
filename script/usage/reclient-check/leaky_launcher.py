#!/usr/bin/env python3
"""Writes the source of the phase-2 control launcher: lake-launch with one planted fault, the worker's environment kept
(each given NAME=VALUE is added to it with putenv) instead of replaced. Build it as lake-launch is built.

Usage: leaky_launcher.py src/lake/launcher/lake-launch.c OUT.c
"""
import sys
from pathlib import Path

source, out = sys.argv[1:]
text = Path(source).read_text()
for call in ('execve(argv[0], argv, envp);', 'execve(cmd[0], cmd, envp);'):
    if text.count(call) != 1:
        raise SystemExit('expected exactly one `%s` in %s' % (call, source))
    text = text.replace(call, 'for (char **e = envp; *e; e++) putenv(*e);\n    ' + call.replace('envp', 'environ'))
Path(out).write_text(text)
