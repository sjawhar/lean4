#!/usr/bin/env bash
# Probe for usageHeartbeatExact's run time (never merged): see probe.py.
here=$(cd "$(dirname "$0")" && pwd)
python3 "$here/probe.py" "$here/../../../elab"
