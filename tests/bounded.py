#!/usr/bin/env python3
"""bounded.py — load-insensitive subprocess bounds for the corpus
differentials.

Why this exists (structural, not a threshold tweak): the differentials used
to bound each case with a WALL-CLOCK timeout. On a loaded host a case that
needs well under a second of CPU can be descheduled past any short wall
bound, so unrelated host load produced false semantic failures (recorded in
the I1 findings; the same case passed in isolation with identical output).
Wall-clock equality of a compute-bound case is not a semantic property of
the program under test.

The bound that IS a property of the program is its CPU consumption: a
process waiting for a core accumulates no CPU time. Each case therefore
runs under RLIMIT_CPU (soft = the side's budget, hard = budget + 5), which
host load cannot inflate. Exceeding it is a real failure of the case
(reported as CPU-LIMIT).

A generous wall-clock value remains as a hang guard only: a deadlocked or
suspended process burns no CPU, so RLIMIT_CPU alone would never fire.
HANG_GUARD_S is deliberately far beyond any legitimate case runtime so that
host load can never trip it; when it does fire the harness reports HANG
loudly (infrastructure abort), never a silent skip.
"""
import resource
import subprocess

# CPU-second budgets inherited from the historical wall bounds: a case
# doing more work than this is a genuine failure of the case.
CPU_LIMIT_DEFAULT = 120

# Hang guard only (wall seconds): catches a process that burns no CPU.
HANG_GUARD_S = 1800

# Signals a RLIMIT_CPU kill can produce (SIGXCPU soft, SIGKILL hard).
_CPU_SIGNALS = (-9, -24)


def cpu_limit_rc(rc):
    return rc in _CPU_SIGNALS


def _setter(cpu_s):
    hard = cpu_s + 5

    def _set():
        resource.setrlimit(resource.RLIMIT_CPU, (cpu_s, hard))

    return _set


def run_cpu(cmd, cpu_s=CPU_LIMIT_DEFAULT, **kw):
    """Run cmd under a CPU-second bound plus the wall hang guard.

    Raises subprocess.TimeoutExpired only from the hang guard; a CPU-bound
    kill surfaces as a negative returncode (see cpu_limit_rc).
    """
    kw.setdefault("capture_output", True)
    return subprocess.run(cmd, timeout=HANG_GUARD_S,
                          preexec_fn=_setter(cpu_s), **kw)
