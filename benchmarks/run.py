"""Build both revisions without touching the checkout. Only a temporary Engine can receive requests."""
import argparse
import asyncio
import json
import math
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
BASE = "255ce1d96c40c60f8c9da19906b24b698d6913e5"
QOS_BASE = "0786fdc61ad263e658777baa3642815d2847ca03"  # v0.4.1
SCENARIOS = ["stopped", "idle", "busy", "multi", "quiet1", "quiet5", "quiet10", "quiet25",
             "error", "malformed", "timeout"]


def build(old, driver="main", qos=None):
    name = "qos" if qos else ("bench" if driver == "main" else driver)
    dest = ROOT / ".build" / (name + ("-before" if old else "-after"))
    dest.mkdir(parents=True, exist_ok=True)
    if old:
        archive = subprocess.check_output(["git", "archive", QOS_BASE if qos else BASE, "Package.swift", "Sources"])
        subprocess.run(["tar", "-xf", "-", "-C", dest], input=archive, check=True)
    else:
        shutil.copy(ROOT / "Package.swift", dest)
        shutil.copytree(ROOT / "Sources", dest / "Sources", dirs_exist_ok=True, ignore=shutil.ignore_patterns("selftest"))
    tests = dest / "Sources/selftest"
    if tests.exists():
        shutil.rmtree(tests)
    tests.mkdir()
    shutil.copy(ROOT / f"benchmarks/{driver}.swift", dest / "Sources/selftest/main.swift")
    cmd = ["swift", "build", "-c", "release", "--product", "selftest"]
    if qos:
        cmd.extend(["-Xswiftc", "-DQOS_BENCH"])
        if not old:
            cmd.extend(["-Xswiftc", "-DSCHEDULED"])
    if not old or qos:
        cmd.extend(["-Xswiftc", "-DOPTIMIZED"])
    subprocess.run(cmd, check=True, cwd=dest)
    return dest / ".build/release/selftest"


def fixtures(root, case):
    count = int(case[5:]) if case.startswith("quiet") else int(case in ("busy", "error", "malformed", "timeout"))
    # Our fixture server owns the socket in the real lsof output. Mark it as Lima infrastructure.
    profiles, ps, sockets = [], [f"{os.getpid()} limactl fixture\n"], []
    for i in range(4 if case == "multi" else 1):
        name = f"fixture{i}"
        home = root / ".colima"
        (home / name).mkdir(parents=True, exist_ok=True)
        lima = home / "_lima" / ("colima-" + name)
        lima.mkdir(parents=True, exist_ok=True)
        pid = 800000 + i
        (lima / "ha.pid").write_text(str(pid))
        profiles.append(json.dumps(dict(name=name, status="Stopped" if case == "stopped" else "Running")))
        ps.append(f"{pid} ssh: {lima}/ssh.sock [mux]\n")
        sockets.append(f"p{pid}\nf4\nd0xfeed{i}\nn{home}/{name}/docker.sock\n")
    (root / "profiles").write_text("\n".join(profiles) + "\n")
    (root / "ps").write_text("".join(ps))
    (root / "sockets").write_text("".join(sockets))
    return [f"{i:064x}" for i in range(1, count+1)]


async def serve(reader, writer, case, ids):
    try:
        request = await reader.readuntil(b"\r\n\r\n")
        method, path, _ = request.split(b"\r\n")[0].decode().split()
        status, body = "200 OK", b"OK"
        if path.endswith("/_ping"):
            pass
        elif "/containers/json" in path:
            body = json.dumps([{"Id": cid, "State": "running"} for cid in ids]).encode()
        elif "/stats?" in path:
            cid = path.split("/")[-2]
            if case == "timeout":
                await asyncio.sleep(.4)
            if case == "error":
                status = "500 Error"
            elif case == "malformed":
                body = b'{"cpu_stats":'
            else:
                await asyncio.sleep(.001)
                body = json.dumps({"id": cid, "cpu_stats": {"cpu_usage": {"total_usage": 500}},
                                   "networks": {"eth0": {"rx_bytes": 4, "tx_bytes": 9}}}).encode()
        else:
            status = "404 Unknown"
        header = (f"HTTP/1.1 {status}\r\nApi-Version: 1.51\r\nContent-Length: {len(body)}\r\n"
                  "Content-Type: application/json\r\nConnection: close\r\n\r\n")
        writer.write(header.encode() + (b"" if method == "HEAD" else body))
        await writer.drain()
    except (asyncio.IncompleteReadError, ConnectionError):
        pass
    finally:
        writer.close()


async def run(command, root, case, n, limit):
    start = time.perf_counter()
    proc = await asyncio.create_subprocess_exec(*command, root, case, str(n), str(limit),
                                                stdout=asyncio.subprocess.PIPE)
    out, _ = await proc.communicate()
    wall = (time.perf_counter() - start) * 1000
    if proc.returncode:
        raise RuntimeError(f"driver exited {proc.returncode}")
    rows = []
    for line in out.decode().splitlines():
        row, verdict = line.split(" ", 1)
        expected = {"stopped": "not running", "busy": "busy: 1 container(s) running",
                    "multi": "|".join(["idle, 60 min until stop"] * 4)}.get(case, "idle, 60 min until stop")
        if case in ("error", "timeout", "malformed"):
            expected = "unknown: container stats not answering"
        if verdict != expected:
            raise RuntimeError(f"{case}: got {verdict} instead of {expected}, probes {row}")
        rows.append(json.loads(row))
    assert len(rows) == n
    return rows, wall


def summarize(rows):
    latency = sorted(r["ms"] for r in rows)
    stats = {k: round(statistics.median(r[k] for r in rows), 3) for k in rows[0]}
    stats["p95"] = round(latency[math.ceil(.95 * len(rows)) - 1], 3)
    return stats


async def bench(opts):
    for revision in opts.revision:
        old = revision == "before"
        prefix = {"background": ["/usr/sbin/taskpolicy", "-b"],
                  "clamp": ["/usr/sbin/taskpolicy", "-c", "background"]}.get(opts.qos, [])
        command = [*prefix, build(old, qos=opts.qos)]
        for case in opts.cases:
            with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
                root = Path(tmp)
                ids = fixtures(root, case)
                servers = [await asyncio.start_unix_server(
                    lambda r, w: serve(r, w, case, ids), path=p / "docker.sock")
                    for p in (root / ".colima").glob("fixture*")]
                for limit in ([1] if old and not opts.qos else opts.limits):
                    cold = []
                    for _ in range(opts.cold):
                        rows, wall = await run(command, root, case, 1, limit)
                        cold.append(dict(rows[0], ms=wall))
                    warm, _ = await run(command, root, case, opts.samples + 1, limit)
                    item = dict(revision=revision, case=case, limit=limit,
                                warm=summarize(warm[1:]), cold=summarize(cold) if cold else {})
                    if opts.qos:
                        item["qos"] = opts.qos
                    print(json.dumps(item), flush=True)
                    if opts.output:
                        with open(opts.output, "a") as f:
                            print(json.dumps(dict(item, raw=warm[1:], launches=cold)), file=f)
                for server in servers:
                    server.close()
                    await server.wait_closed()


if __name__ == "__main__":
    os.chdir(ROOT)
    parser = argparse.ArgumentParser()
    parser.add_argument("--revision", nargs="+", choices=["before", "after"], default=["before", "after"])
    parser.add_argument("--cases", nargs="+", choices=SCENARIOS, default=SCENARIOS)
    parser.add_argument("--samples", type=int, default=20)
    parser.add_argument("--cold", type=int, default=20)
    parser.add_argument("--limits", type=int, nargs="+", choices=[1, 2, 4, 8], default=[8])
    parser.add_argument("--qos", choices=["direct", "background", "clamp"],
                        help="compare v0.4.1 with scheduled checks, optionally under taskpolicy -b or -c background")
    parser.add_argument("--output")
    options = parser.parse_args()
    if options.samples < 1 or options.cold < 0:
        parser.error("samples must be positive and cold must be nonnegative")
    asyncio.run(bench(options))
