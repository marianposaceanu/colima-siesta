"""One-off discovery feasibility study, isolated from the product and normal benchmark."""
from pathlib import Path
import resource
import subprocess
import statistics
import tempfile
import time


def measure(cmd):
    start = time.perf_counter()
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    output = subprocess.check_output(cmd)
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    cpu = after.ru_utime + after.ru_stime - before.ru_utime - before.ru_stime
    return (time.perf_counter() - start) * 1000, cpu * 1000, output


with tempfile.TemporaryDirectory() as tmp:
    exe = tmp + "/probe"
    subprocess.run(["cc", "-O2", str(Path(__file__).with_suffix(".c")), "-o", exe], check=True)
    wall, cpu, output = measure([exe])
    print("libproc ms, pids, unavailable, missed sockets, Unix endpoints, pair matched")
    print([statistics.median(c) for c in zip(*(map(float, r.split()) for r in output.splitlines()))])
    print("mean CPU ms including startup", cpu / 21)
    for cmd in (["/bin/ps", "-axo", "pid=,args="], ["/usr/sbin/lsof", "-U", "-n", "-P", "-F", "pfdn"]):
        rows = [measure(cmd) for _ in range(20)]
        print(cmd[0], "median wall and CPU ms", [round(statistics.median(col), 3) for col in list(zip(*rows))[:2]])
        if cmd[0].endswith("lsof"):
            print("Unix descriptors", rows[-1][2].count(b"\nf"))
