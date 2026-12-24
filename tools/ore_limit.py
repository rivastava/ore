#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# ore_limit.py — the ORE build resource supervisor.
#
# Runs a build step under a hard resource budget and kills its process group
# loudly on breach — entry preflights (free-RAM checks) cannot catch a step
# that fits at entry and then blows up mid-flight (memory spike, runaway
# CPU loop). Budgets are per-step, generous above every measured healthy
# peak, and load-independent (RSS bytes + CPU-seconds consumed, never
# wall-clock, so a slow-but-healthy machine never trips):
#   --rss-mb N    resident-set ceiling in MiB (whole process group)
#   --cpu-secs S  CPU-seconds ceiling (user+sys, whole group)
#   --poll T      sampling period in seconds (default 5)
# On breach: kill the entire group (no orphans), print LOUD-REASON naming
# the budget, the step, and the measured value, exit 124 (CPU) or 125
# (RSS). Sampling failure with a live child stops the group with 126.
# Signals return 128 + signal number. Normal exits pass through.
# Usage: ore_limit.py --rss-mb 6144 --cpu-secs 1800 -- <cmd> [args...]
import os
import signal
import subprocess
import sys
import math

def group_usage(pgid):
    """(rss_kb, cpu_secs) summed over the process group via one ps call."""
    p = subprocess.run(["ps", "-o", "rss=,cputime=", "-g", str(pgid)],
                       capture_output=True, text=True, timeout=10)
    if p.returncode or not p.stdout.strip():
        raise ValueError(p.stderr.strip() or "no process group samples")
    rss = 0
    cpu = 0.0
    for line in p.stdout.splitlines():
        mem, stamp = line.split()
        if not mem.isdecimal():
            raise ValueError("invalid RSS")
        rss += int(mem)
        days, _, clock = stamp.rpartition("-")
        fields = clock.split(":")
        if len(fields) > 3 or not clock:
            raise ValueError("invalid CPU time")
        seconds = 0.0
        for part in fields:
            seconds = 60 * seconds + float(part)
        seconds += 86400 * int(days or 0)
        if not math.isfinite(seconds) or seconds < 0:
            raise ValueError("invalid CPU time")
        cpu += seconds
    return rss, cpu


def exit_status(rc):
    return 128 - rc if rc < 0 else rc


def main(argv):
    rss_cap = None
    cpu_cap = None
    poll = 5
    cmd = []
    i = 1
    try:
        while i < len(argv):
            if argv[i] == "--rss-mb":
                rss_cap = int(argv[i + 1]) * 1024
                i += 2
            elif argv[i] == "--cpu-secs":
                cpu_cap = float(argv[i + 1])
                i += 2
            elif argv[i] == "--poll":
                poll = max(1, int(argv[i + 1]))
                i += 2
            elif argv[i] == "--":
                cmd = argv[i + 1 :]
                break
            else:
                raise ValueError("unknown option: %s" % argv[i])
    except (ValueError, IndexError) as e:
        print("ore_limit.py: %s" % e, file=sys.stderr)
        return 2
    if not cmd or not rss_cap or rss_cap < 0 or not cpu_cap or cpu_cap < 0 or not math.isfinite(cpu_cap):
        print("usage: ore_limit.py --rss-mb N --cpu-secs S [--poll T] -- <cmd> [args...]", file=sys.stderr)
        return 2
    try:
        proc = subprocess.Popen(cmd, start_new_session=True)
    except OSError as e:
        print("ore_limit.py: cannot start %s: %s" % (cmd[0], e), file=sys.stderr)
        return 2
    pgid = proc.pid  # start_new_session makes the child its group leader
    reason = None
    while True:
        rc = proc.poll()
        if rc is not None:
            return exit_status(rc)
        try:
            rss_kb, cpu_s = group_usage(pgid)
        except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
            # A short command may exit between poll and ps.
            rc = proc.poll()
            if rc is not None:
                return exit_status(rc)
            reason = "SAMPLING-FAILED: %s" % exc
            code = 126
            break
        if rss_cap is not None and rss_kb > rss_cap:
            reason = "RSS %d MiB over budget %d MiB" % (rss_kb // 1024, rss_cap // 1024)
            code = 125
            break
        if cpu_cap is not None and cpu_s > cpu_cap:
            reason = "CPU %.0fs over budget %.0fs" % (cpu_s, cpu_cap)
            code = 124
            break
        # Wake immediately when a short build step completes.
        try:
            return exit_status(proc.wait(timeout=poll))
        except subprocess.TimeoutExpired:
            pass
    try:
        os.killpg(pgid, signal.SIGKILL)
    except (OSError, ProcessLookupError):
        pass
    try:
        proc.wait(timeout=10)
    except (subprocess.TimeoutExpired, OSError):
        pass
    label = "SUPERVISION-FAILED" if code == 126 else "BUDGET-EXCEEDED"
    print("ore_limit.py: %s: %s: %s" % (label, " ".join(cmd[:2]), reason), file=sys.stderr)
    return code

if __name__ == "__main__":
    sys.exit(main(sys.argv))
