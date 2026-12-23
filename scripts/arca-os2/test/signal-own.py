# SPDX-License-Identifier: Apache-2.0
"""signal-own.py SIGNAL SCRIPT PID...: signals the processes that run SCRIPT, a path only this test uses, for a simulated power loss.

Never pass a parent that was looked up: when a parent ends, the systemd of the user takes its place, and SIGKILL there
ends the whole session. If any PID does not run SCRIPT, nothing is signalled and the exit code is 1.
"""
import os, signal, sys

name, script, pids = sys.argv[1], sys.argv[2], [int(pid) for pid in sys.argv[3:]]
held = []
for pid in pids:
    try:
        # The descriptor stays with this one process, even if it ends and its number is used again before the signal.
        process = os.pidfd_open(pid)
        with open(f"/proc/{pid}/cmdline") as command:
            ours = script in command.read().split("\0")
    except (OSError, ValueError):
        ours = False
    if pid <= 1 or not ours:
        sys.exit(f"signal-own.py: process {pid} does not run {script}; nothing was signalled")
    held.append(process)
for process in held:
    signal.pidfd_send_signal(process, signal.Signals["SIG" + name])
