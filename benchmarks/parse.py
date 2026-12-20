"""Measure replay latency separately from the optional allocation profiler."""
from run import build
import os
import statistics
import subprocess
import sys

for phase in sys.argv[1:] or ["before", "after"]:
    exe = build(phase == "before", "parse")
    values = sorted(map(float, subprocess.check_output([exe, "101"]).splitlines()[1:]))
    print(phase, "median ms", statistics.median(values), "p95", values[94])
    baseline = 0
    for n in [0, 20]:
        env = dict(os.environ, MallocStackLoggingNoCompact="1")
        with subprocess.Popen([exe, str(n), "wait"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env) as p:
            try:
                if p.stdout.readline() != b"ready\n":
                    raise RuntimeError("replay did not reach the allocation checkpoint")
                with subprocess.Popen(["malloc_history", str(p.pid), "-allEvents"], stdout=subprocess.PIPE) as profiler:
                    allocations = sum(line.startswith(b"ALLOC ") for line in profiler.stdout)
                    if profiler.wait():
                        print("Allocation profiling unavailable")
                        break
                    if n:
                        print("allocation events per pass", (allocations - baseline) / n)
                    else:
                        baseline = allocations
            finally:
                p.communicate(input=b"\n")
