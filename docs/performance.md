# Colima Siesta performance on Apple silicon

## Measurement scope

The test Mac has an Apple M4 with 10 CPU cores and 16 GiB of RAM, running macOS 27.3 (26C62), Apple Swift 6.4.4 and Docker CLI 29.10.2. Both builds use SwiftPM release optimization and the default arm64 target with a macOS 14 deployment floor. The same binary targets M1 and M4. I had no M1 available for timing.

The original performance comparison uses [v0.4.0](https://github.com/marianposaceanu/colima-siesta/tree/255ce1d96c40c60f8c9da19906b24b698d6913e5). An initial run before changing Colima Siesta measured 904 ms for four profiles and 1,945 ms for 25 quiet containers. The tables use a second comparison with the same driver for both revisions.

## Reproduce on M1 or M4

Use a native arm64 shell, a full Git checkout containing the reference commit, Swift 6 Command Line Tools, Python 3.10+ and the Docker CLI in `/opt/homebrew/bin` or `/usr/local/bin` for the old build. Docker Desktop, a running daemon and Colima are unnecessary. Keep the Mac awake, close other intensive work and record the hardware, power source and software versions. Run from the repository root.

```sh
uname -m
sysctl -n machdep.cpu.brand_string hw.memsize hw.ncpu
sw_vers
swift --version
docker --version
make build
make test
file .build/release/siesta
make bench BENCH_ARGS="--output .build/results.jsonl"
make bench BENCH_ARGS="--revision after --cases quiet5 quiet10 quiet25 --limits 1 2 4 8 --cold 0"
python3 -B benchmarks/parse.py
python3 benchmarks/discovery.py
```

The default comparison takes several minutes. Use `make bench BENCH_ARGS="--samples 3 --cold 1 --cases idle multi quiet10"` for a quick check. Each JSON line on stdout gives a summary. The optional output file appends the raw timings as well. Durations are milliseconds. Run the same command with `--revision after` to skip the Docker CLI baseline. The optional discovery experiment uses the SDK's private libproc interfaces only in a temporary executable.

## Method

The harness builds separate copies under `.build`, replacing the selftest entry point with a driver for the real `Checker`, policy, shell and backend. Every check uses dry-run mode, a private fixture home, lock file, boot markers and an in-memory logger. The runner permits only a fixture-backed Colima list, host scans and explicit fixture Docker requests. It refuses to run a stop command. The only server is a temporary Python Unix socket fixture which exits with the benchmark.

- The Colima list subprocess is `/bin/cat` reading fixed profile JSON. This keeps the Mac's VMs entirely out of the test. The actual Colima CLI may add substantial fixed time. These ratios describe fixture checks, not observed production shutdown times.
- Real `ps` and `lsof` look at the current host. The driver appends controlled Lima records, including the fixture server as infrastructure. Their cost depends on process count, open sockets, power state and other workloads.
- Busy means one running container under the default policy. Multi means four running profiles with no containers. Quiet cases return unique 64-digit IDs with identical cumulative counters. The server delays each stats response by 1 ms and closes connections after each response. Error, malformed and timeout cases use an HTTP 500, invalid JSON and a 400 ms stall with a 150 ms test timeout, respectively. All three must yield an unknown observation.
- Each revision runs 20 fresh driver launches per case, then one unmeasured warmup and 20 checks in one process. Cold wall time includes process startup, fixture loading, reporting and exit, measured by Python's monotonic clock. OS file caches remain warm. Swift `ContinuousClock` measures warm checks and individual probes. The driver asserts decisions on every sample. The separate parser replay checks the same four-profile fixture and exact verdicts on both revisions.
- p95 is the nearest-rank 19th of 20 measurements. CPU sums user and system time from `getrusage` for the driver and its reaped children around each check. It excludes the external fixture server. RSS is the driver's high-water mark in MiB, excluding child processes. Each sampled value is cumulative for that process. Child counts cover commands issued by Colima Siesta. Neither the scheduler nor the installed agent is part of the measurement.

## Results for v0.4.0 and v0.4.1

Warm checks, in milliseconds. Reduction compares medians.

| Scenario | Before p50 | Before p95 | After p50 | After p95 | Reduction | Speedup |
|---|---:|---:|---:|---:|---:|---:|
| All stopped | 66.58 | 68.88 | 0.91 | 0.96 | 98.6% | 73.33× |
| One idle | 275.22 | 280.89 | 24.73 | 25.22 | 91.0% | 11.13× |
| One busy | 276.34 | 281.87 | 24.94 | 25.19 | 91.0% | 11.08× |
| Four running | 893.35 | 902.86 | 25.64 | 27.58 | 97.1% | 34.84× |
| Quiet 1 | 341.61 | 346.70 | 26.48 | 26.86 | 92.2% | 12.90× |
| Quiet 5 | 608.31 | 680.98 | 26.81 | 27.09 | 95.6% | 22.69× |
| Quiet 10 | 949.35 | 1018.84 | 27.93 | 28.60 | 97.1% | 33.99× |
| Quiet 25 | 1970.75 | 2016.17 | 30.57 | 30.97 | 98.4% | 64.46× |
| HTTP 500 | 343.04 | 348.35 | 25.14 | 25.58 | 92.7% | 13.64× |
| Bad stats JSON | 342.21 | 349.36 | 25.21 | 25.70 | 92.6% | 13.57× |
| Stalled stats | 479.13 | 546.58 | 213.41 | 216.36 | 55.5% | 2.25× |

Fresh process wall times in milliseconds. Each cell gives median / p95. The other columns give warm median CPU time, median driver peak RSS and subprocess counts, each shown before → after.

| Scenario | Fresh before | Fresh after | CPU ms | Peak MiB | Children |
|---|---:|---:|---:|---:|---:|
| All stopped | 82.68 / 84.22 | 4.86 / 16.37 | 4.13 → 0.73 | 5.39 → 5.44 | 1 → 1 |
| One idle | 281.27 / 284.39 | 31.15 / 31.47 | 96.69 → 46.46 | 6.69 → 8.04 | 4 → 3 |
| One busy | 278.84 / 286.64 | 31.80 / 33.31 | 98.03 → 46.74 | 6.56 → 8.02 | 4 → 3 |
| Four running | 910.71 / 920.11 | 32.16 / 32.68 | 319.57 → 47.71 | 7.38 → 8.22 | 13 → 3 |
| Quiet 1 | 349.92 / 356.53 | 33.30 / 33.62 | 118.83 → 47.09 | 6.77 → 8.11 | 5 → 3 |
| Quiet 5 | 627.14 / 634.74 | 33.44 / 34.19 | 173.57 → 47.72 | 7.11 → 8.19 | 9 → 3 |
| Quiet 10 | 957.98 / 968.93 | 35.08 / 35.84 | 271.04 → 47.30 | 7.45 → 8.21 | 14 → 3 |
| Quiet 25 | 1989.64 / 2047.65 | 37.56 / 38.04 | 541.64 → 47.23 | 8.52 → 8.23 | 29 → 3 |
| HTTP 500 | 352.84 / 359.68 | 32.02 / 32.47 | 119.57 → 47.09 | 6.69 → 8.07 | 5 → 3 |
| Bad stats JSON | 351.24 / 356.85 | 32.07 / 32.44 | 120.38 → 46.80 | 6.73 → 8.09 | 5 → 3 |
| Stalled stats | 497.87 / 504.02 | 220.91 / 222.92 | 131.81 → 113.26 | 6.70 → 8.14 | 5 → 3 |
In this workload the median gains exceed the 2× multi-profile and 3× quiet-container targets. At 25 containers the check used 91.3% less CPU. Driver RSS grew by 1.35 MiB for one idle profile and fell by 0.29 MiB for 25 quiet containers. The native HTTP client now lives inside the short-lived driver, so driver RSS alone cannot establish total memory savings. No process remains between scheduled checks.

The 90% subprocess target was narrowly missed at 25 containers. The total fell from 29 to 3 (89.7%), and from 14 to 3 (78.6%) at 10 containers. All per-container processes are gone. A normal running pass with both host probes enabled keeps one Colima invocation, one ps and one lsof. With this fixed floor the reduction reaches 90% at 26 containers. Optional guest-load checks, pre-stop verification and actual stop commands are outside these counts.

At 25 containers the baseline spent a median 1,665 ms in curl calls alone (first baseline run). The final paired run spent 5.62 ms sampling and 0.38 ms listing containers. The two host probes took 21.89 and 23.15 ms and overlapped, so these times cannot be added. In the stalled case the new stats probe took 150.30 ms. The host commands were slower during that window, which also increased end-to-end latency.

## Engineering choices

A check still exits after one pass. No code runs between launchd invocations. There is no timer, cache or connection pool shared across checks. The schedule, background priority, state format and idle policy are unchanged.

- The shell drains both pipes while waiting on a process termination notification. The old run-loop wait cost roughly 66 ms even for a tiny file read on this host. The timeout still signals the child and records failure.
- One immutable host snapshot serves each check or status pass. The two independent system commands overlap. Parsing indexes the requested instances, mux owners, listener devices and connected peers. It retains only per-profile counts. The common path scales with the process and socket output plus the number of profiles. No scans run when every profile is stopped. A shutdown decision always takes another snapshot and another set of Docker observations before checking the boot marker.
- The Swift client uses macOS libcurl through a small SDK shim for variadic C calls. It uses a fixed local origin, explicit Unix socket and disabled proxies. Libcurl handles fragmented HTTP, chunk decoding, EOF and connection reuse. Ambiguous framing, non-200 responses, missing counters or invalid IDs invalidate the observation. Limits are 32 KiB of headers, 8 MiB per list, 1 MiB per stats response, two seconds to connect and ten seconds across the whole observation per profile. A slow or oversized workload can therefore defer a stop.
- Each profile uses a single multi-handle event loop with a bounded set of active requests. No task or thread is created per container. A 50 ms maximum poll interval bounds cancellation checks during a stalled transfer. Responses are decoded as they finish. The loop releases all connections on return, including errors. Host discovery finishes before any Engine connection opens. A second list after nonempty quiet sampling rejects container churn. A missing Docker response can never represent zero containers.
- The original code repeatedly decoded process output and searched it separately for each profile. The new path uses byte slices, decimal PID parsing, a shared JSON decoder per observation and direct decoding from response bytes. No chip-specific instructions or custom SIMD loops were needed. The pointer boundaries are confined to system API interop.

## Profiling and alternatives

### Bounded concurrency

In a separate 20-sample sweep, each cell below shows the warm median wall time in ms. The final columns give median stats time, total p95 and CPU ms for the 25-container case.

| Limit | 5 containers | 10 containers | 25 containers | Stats only | Total p95 | CPU |
|---:|---:|---:|---:|---:|---:|---:|
| 1 | 31.30 | 38.10 | 58.04 | 32.82 | 58.41 | 48.02 |
| 2 | 28.66 | 32.02 | 42.04 | 17.20 | 42.37 | 47.03 |
| 4 | 27.80 | 29.50 | 34.44 | 9.51 | 34.86 | 47.06 |
| 8 | 26.48 | 27.97 | 30.75 | 5.61 | 31.25 | 47.36 |

Eight requests gave the lowest median at all three sizes. Compared with four, this saved 3.69 ms at 25 containers for 0.30 ms more CPU. The limit caps simultaneous response buffers as well as sockets. A single event loop fits the synchronous CLI and avoids blocking Swift cooperative workers. A separate serial-host experiment measured 45.94 ms at four profiles and 51.47 ms at 25 containers with limit eight. Overlapping the host commands cuts their critical path at a modest CPU cost.

An earlier sweep encountered one incomplete stats observation during a period of host load and clock discontinuity. The checker refused to treat it as idle. The driver rejected that run. Two subsequent sweeps and the paired comparison completed. The cause was not isolated.

### Host parsing and allocation profile

The fixed replay uses four profiles, 1,000 helper processes, 2,000 unrelated socket records and controlled SSH, mux, listener and peer records. Both builds returned idle, SSH busy, Docker busy and idle in that order. Over 100 warm runs the median dropped from 20.44 to 1.06 ms and p95 from 21.07 to 2.41 ms. In a separate run, macOS malloc_history with MallocStackLoggingNoCompact recorded approximately 560 versus 403 allocation events per pass, down 28%. The estimate subtracts a zero-pass process from a 20-pass process, counting ALLOC records. It includes the replay driver and framework allocations. Profiling is excluded from all timing samples. At this point the actual system commands dominate, so more specialized byte parsing or SIMD has little remaining end-to-end benefit.

### Why keep ps and lsof

The optional discovery experiment used the local SDK's libproc APIs to enumerate descriptor tables and compare the two ends of a private Unix socket pair. The median scan took 1.63 ms, with 2.12 ms mean CPU including amortized startup. It matched the pair and found 217 Unix descriptors including the two fixture ends. A separate lsof scan found 215. The ps and lsof medians were 21.69 and 22.38 ms wall time and 20.69 and 21.30 ms CPU respectively.

This is a lower bound for a replacement. It omits argument retrieval and profile classification. Descriptor enumeration returned no usable result for 306 of 868 processes, which could include permissions, exiting processes and empty tables. Matching aggregate counts on one machine cannot establish equivalent visibility on other macOS versions. The SDK explicitly labels these libproc interfaces private and subject to change. The prototype reuses a single allocated descriptor buffer and a fixed PID array. Comparable internal allocation counts for system executables were unavailable. Maintaining descriptor and argument fallback paths for those interfaces would put client detection at risk. The production binary keeps the two supported command-line probes.

These measurements quantify work per invocation. They do not measure joules or battery life. Lower CPU time and fewer subprocesses are useful proxies, and the unchanged launchd schedule avoids new idle wakeups. Use the same power mode and harness on a second Mac before drawing cross-generation conclusions.

## Background scheduling in v0.4.2

Only a `check` with Colima Siesta's launchd service label requests background QoS. The calling thread runs the policy and Docker event loop. The socket scan and pipe readers use background dispatch queues, and Foundation launches child processes with background QoS. Terminal commands retain the previous defaults. The agent already uses a background process type, nice value 10 and low-priority I/O. There is no new wrapper or wake-up.

Run these fixture checks on Apple silicon from the project root. Each compares [v0.4.1](https://github.com/marianposaceanu/colima-siesta/tree/0786fdc61ad263e658777baa3642815d2847ca03) with the working tree's scheduled path. The default benchmark still exercises the manual path against v0.4.0.

```sh
for mode in direct background clamp; do
  make bench BENCH_ARGS="--qos $mode --cases stopped idle multi quiet25 --samples 20 --cold 20 --output .build/qos.jsonl"
done
```

The same M4 ran 20 fresh launches and 20 warm checks per row and revision. The table shows fresh launches with median / p95 wall time in ms. CPU is median check time in ms across the driver and its children. The benchmark estimates E-core share for the driver alone during each check by subtracting performance-core time from total CPU time using [XNU task accounting](https://github.com/apple-oss-distributions/xnu/blob/main/osfmk/kern/task.c) via `proc_pid_rusage`. This diagnostic stays in the benchmark. The share excludes startup, children and the fixture server.

| Launch | Scenario | v0.4.1 ms | v0.4.2 ms | CPU ms, old → new | Median E-core share, old → new |
|---|---|---:|---:|---:|---:|
| Direct | All stopped | 4.8 / 15.0 | 12.8 / 18.5 | 1.2 → 5.7 | 0% → 98.4% |
| Direct | One idle | 30.7 / 31.0 | 145.1 / 159.4 | 42.8 → 232.0 | 0% → 100% |
| Direct | Four profiles | 31.4 / 32.0 | 146.6 / 164.5 | 43.6 → 232.0 | 0% → 100% |
| Direct | 25 quiet | 37.1 / 37.6 | 153.9 / 166.8 | 44.3 → 238.8 | 0% → 100% |
| Background | All stopped | 23.0 / 27.3 | 23.5 / 25.9 | 6.3 → 5.4 | 100% → 100% |
| Background | One idle | 153.4 / 167.6 | 158.0 / 167.4 | 238.5 → 241.2 | 100% → 100% |
| Background | Four profiles | 135.1 / 145.7 | 153.9 / 171.0 | 198.8 → 231.5 | 100% → 100% |
| Background | 25 quiet | 144.5 / 163.3 | 167.3 / 178.6 | 210.0 → 250.8 | 100% → 100% |

Direct launches isolate the effect of explicitly requesting background QoS from a terminal. The harness forces the scheduled path in v0.4.2. Background launches run both revisions under `taskpolicy -b` as a proxy for an already deprioritized job. Neither test runs the installed agent. The extra `taskpolicy -c background` clamp yielded the same 100% median E-core share for v0.4.2 with running profiles, so it adds no demonstrated placement benefit.

The slowest work remained the concurrent host scans. With 25 quiet containers under background policy, median wall time increased 15.7% in this run. Driver peak RSS was 7.55 → 7.48 MiB and both versions launched three children. All decisions matched. Lower priority can increase latency and CPU time, and these measurements establish neither guaranteed core placement nor battery savings. M1 results remain unmeasured.
