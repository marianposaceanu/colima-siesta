# Colima Siesta

Colima Siesta stops idle Colima VMs on macOS. Its command is `siesta`. By default, launchd runs `siesta check` once an hour. Each check inspects the profiles, stops those that have been idle long enough, and exits. Between checks, the tool uses no memory.

## Background scheduling in v0.4.2

When launchd runs a check, Colima Siesta requests background quality of service for the check thread, worker queues and subprocesses. This lets macOS favor efficiency cores on Apple silicon. macOS chooses the cores, and checks can take longer. Commands you run in Terminal keep their usual priority.

The existing agent picks this up when its executable is upgraded. The schedule, idle timers and shutdown rules stay the same. See the [M4 scheduling measurements](docs/performance.md#background-scheduling-in-v042) for the latency trade-off.

## What's faster in v0.4.1

Colima Siesta scans the Mac’s processes and Unix sockets once per pass, sharing the results across profiles. It queries Docker Engine directly over each profile’s Unix socket and can fetch statistics for up to eight containers at once. Checks no longer launch the Docker CLI or a separate `curl` process for each container.

Because launchd starts a fresh process for every check, the table shows **median time from launch to exit** across 20 runs per case on an Apple M4.

| Scenario | v0.4.0 | v0.4.1 |
| --- | ---: | ---: |
| One idle VM | 281 ms | 31 ms |
| Four running VMs | 911 ms | 32 ms |
| 10 quiet containers | 958 ms | 35 ms |
| 25 quiet containers | 1,990 ms | 38 ms |

The benchmark uses real host scans, a fixed Colima profile list and a simulated Docker Engine. Live timings depend on the Mac and the VM. In separate warm checks with 25 quiet containers, subprocesses fell from 29 to 3 and CPU time fell by 91%. With one idle VM, peak memory for the benchmark process rose by 1.35 MiB.

**No configuration changes are required.** Running containers still keep a VM awake by default. Before an automatic stop, Colima Siesta takes fresh observations and checks the VM boot marker. Missing data or a change in the container list during sampling blocks shutdown.

See the [full benchmark results and reproduction steps](docs/performance.md) for p95 timings, memory measurements and instructions for running `make bench` on M1 or M4.

## Why

The measurements and the reasoning are written up in
[An idle Colima VM keeps 5 GB of a Mac's memory](https://ark.marianposaceanu.com/idle-colima-vm-memory-macos),
with a short technical record in [docs/why-stopping.md](docs/why-stopping.md). In one paragraph:

A Colima guest keeps every page it has ever touched. Linux fills its memory with file cache from image pulls and builds, and macOS then carries that as compressed and swapped memory for as long as the VM runs. A 6 GiB profile with no containers running held 5.1 GB out of RAM on a 16 GB MacBook Air. Lima attaches a virtio balloon to the guest but never resizes it, so there is no way to hand that memory back while the VM runs. Stopping it is the only lever, and `colima start` brings it back in about twenty seconds.

## What counts as idle

A running profile is busy if any of these hold, each one switchable in the config:

- a container is running under the default policy (Docker Engine over the profile's own socket)
- any process other than Lima's own plumbing holds the docker or containerd socket open: a `docker` command, compose, an IDE, a build
- an interactive `colima ssh` session is open
- optionally, the guest's 1-minute load average is above a threshold (one ssh round trip per check, off by default)

`siesta --force` (or `siesta check --force`) skips the waiting and stops every profile that is idle at that moment; it still requires the configured checks to pass. Use `siesta stop` for an unconditional manual stop.

Otherwise it is idle. The first idle observation starts a clock; when a later check finds it still idle and the clock has passed `idleMinutes`, the profile is stopped. Any busy observation resets the clock. With the defaults, one check an hour and sixty idle minutes, a profile stops after one to two hours of real idleness.

## Install

```sh
make build          # swift build -c release
make test           # swift run selftest
make install        # copies to ~/.local/bin/siesta, writes the plist, loads the agent
```

Or from the tap:

```sh
brew tap marianposaceanu/tap
brew install colima-siesta
siesta install     # loads the agent for the Homebrew binary
```

### Upgrading from Siesta

The repository and Homebrew formula are now named `colima-siesta`. The command remains `siesta`. Existing configurations, idle timers and launchd agents keep their original paths.

```sh
brew update
brew upgrade marianposaceanu/tap/colima-siesta
siesta doctor
```

If Homebrew still lists the old formula, run `brew migrate siesta` first. For a local clone, update the remote with `git remote set-url origin https://github.com/marianposaceanu/colima-siesta.git`.

If Homebrew asks you to trust the renamed formula, review [the formula](https://github.com/marianposaceanu/homebrew-tap/blob/main/Formula/colima-siesta.rb), run `brew trust --formula marianposaceanu/tap/colima-siesta` and retry.

### Installation details

`make install` is `siesta install`, which does three things:

| What | Where |
| --- | --- |
| binary | the one `siesta install` ran from; a package build is copied to `~/.local/bin/siesta` first |
| config, written once with defaults | `~/.config/siesta/config.json` |
| launchd agent | `~/Library/LaunchAgents/com.marianposaceanu.siesta.plist`, loaded into `gui/<uid>` |

The agent follows the usual rules for a user agent on macOS: reverse-DNS label, absolute program path, explicit `PATH` because launchd gives agents almost none, `ProcessType` Background with `Nice` 10 and low-priority I/O, stdout and stderr to `~/Library/Logs/siesta/launchd.log`, `StartInterval` for the hourly run, `RunAtLoad` so the first check happens at login. State lives in `~/Library/Application Support/siesta/state.json`, the log in `~/Library/Logs/siesta/siesta.log` with rotation at 1 MiB, and every event is also sent to the unified log under subsystem `com.marianposaceanu.siesta`. No sudo anywhere. Overlapping runs are prevented with a file lock.

## Use

```
siesta status                   profiles, live counts, idle clock, agent state
siesta logs [-n N] [-f]         tail the log
siesta check [--dry-run] [-v]   one pass by hand; --dry-run never stops anything
siesta --force                  stop every profile that is idle right now; busy ones are left alone
siesta stop [profile ...]       stop now
siesta pause 2h | 45m | off     hold off automatic stops, for a long QA session
siesta run-now                  ask launchd to run a check immediately
siesta config [--init]          show or create the config file
siesta doctor                   tools, plist, agent
siesta uninstall [--purge]      unload the agent; --purge also removes binary, config, state, logs
```

Example status before the agent is installed, with the profile running and nothing using it:

```
profile      pr-qa  running  6.0 GiB, 2 cpus
live         containers 0, clients 0, ssh 0
idle         no, or not observed yet
last stop    never, 0 total
agent        not installed (run `siesta install`)
config       ~/.config/siesta/config.json (defaults)
log          ~/Library/Logs/siesta/siesta.log
```

A probe that fails, for example `docker` not answering, shows as `?` and the check reports the profile as unknown rather than idle; nothing is ever stopped on an incomplete observation. The idle clock is tied to Lima's boot session, so a profile you stop and start yourself between two checks begins from zero.

The agent also appears in System Settings > General > Login Items & Extensions under "Allow in the Background". If it is switched off there, `siesta status` says so; `launchctl enable` cannot override that switch, only the Settings pane can.

## Config

`~/.config/siesta/config.json`, every key optional:

```json
{
  "profiles": [],
  "idleMinutes": 60,
  "checkIntervalSeconds": 3600,
  "runningContainersMeanBusy": true,
  "allowQuietContainers": false,
  "dockerClientsMeanBusy": true,
  "sshSessionsMeanBusy": true,
  "guestLoadThreshold": null,
  "stopTimeoutSeconds": 120,
  "binPaths": ["/opt/homebrew/bin", "/usr/local/bin", "~/.local/bin", "/usr/bin", "/bin"]
}
```

An empty `profiles` list means every profile `colima list` reports. Changing `checkIntervalSeconds` needs `siesta install` again to rewrite the plist.

### Stopping VMs with quiet containers

For development services left running between sessions, set `"allowQuietContainers": true`, `"checkIntervalSeconds": 120` and `"idleMinutes": 60` in the existing config. Run `siesta install` to update launchd. This overrides `runningContainersMeanBusy` on every watched profile. Leave Docker client and SSH checks enabled.

Colima Siesta reads cumulative CPU time and per-interface network byte counters from Docker through each profile’s local socket. The first sample starts the clock. Any network byte change, combined CPU usage averaging at least 1% of one core between checks, a changed container set or reset counters clears it. Missing statistics (including absent network interfaces) block shutdown. A gap longer than two check intervals requires a fresh baseline. Even `--force` needs two recent samples for running containers.

Use `siesta status` to see the last verdict and `siesta check --dry-run --force` to preview eligibility without changing the clock. Before stopping, Colima Siesta samples again and checks the VM boot marker. It runs `colima stop -p PROFILE` and verifies the stopped state.

Quiet services, including databases, will become unavailable. Sleeping jobs, low-CPU local work and silent connections can appear idle. Regular network health checks can keep a VM awake. Use `siesta pause 2h` to protect a session. Restart with `colima start -p PROFILE` and start any services without an automatic restart policy.

## Releasing

Run `make next-version` to preview the version derived from Conventional Commits since the last tag. While Colima Siesta is at 0.x, a `feat` or breaking change bumps the minor version. A `fix` or `perf` bumps the patch version. Other commit types alone do not trigger a release.

`make release` runs the checks, updates the version constant and `CHANGELOG.md`, commits `chore(release): vX.Y.Z` and tags it.

## Layout

```
Sources/SiestaCore
  Paths           every file siesta touches, macOS conventions
  Config          user settings, with the probe switches
  State           persisted idle clocks; StateStore protocol, FileStateStore
  Policy          the pure decision: Facts + Config + clock -> Decision
  Backend         VMBackend protocol, ProfileInfo, errors
  ColimaBackend   Colima commands, boot marker and per-profile observations
  HostSnapshot    one process and socket scan shared across profiles
  DockerClient    bounded Docker Engine requests over a profile's Unix socket
  ContainerSample cumulative CPU and network counters
  Checker         one pass over the watched profiles, under a file lock
  LaunchAgent     plist, bootstrap, bootout, kickstart, status
  Shell           CommandRunner protocol; subprocess with an exit notification and timeout
  Log             Logging protocol; FileLogger with rotation and the unified log, MemoryLogger
  JSONFile        one encoder and decoder for every JSON file
  Format          bytes, timestamps, durations
Sources/siesta
  main            builds the Context, dispatches by name, maps errors to exit codes
  Command         the Command protocol and the registry
  Commands        one small type per subcommand
  Context         what every command gets
  Arguments       flags, options and positionals, no dependency
scripts/release.sh  next version from the commits, changelog, release commit and tag
Sources/selftest  drives Policy, Checker (against a fake backend and an in-memory store), State, Config, Format, LaunchAgent and Shell;
                  runs on a bare Command Line Tools install, which has neither XCTest nor the swift-testing macros
```

Colima Siesta uses Swift 6 strict concurrency and the libcurl shipped with macOS. The small SystemCurl module exposes the SDK's C API to Swift. No packages need to be downloaded.

## What it does not do

It does not shrink a running VM. It does not touch Docker Desktop, OrbStack or Lima instances outside Colima. It never starts a profile; your next `colima start` or a `docker` wrapper of your own does that.
