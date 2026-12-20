import Foundation
import SiestaCore
import Darwin

// Only fixture paths are passed to Docker. Never invoke Colima or a stop command.
let args = CommandLine.arguments
let root = URL(fileURLWithPath: args[1])
let scenario = args[2]
let paths = Paths(home: root)
let shell = Shell(binPaths: ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"], home: root)
let clock = ContinuousClock()

func millis(_ duration: Duration) -> Double {
    let c = duration.components
    return Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15
}

func usage(_ who: Int32) -> (cpu: Double, rss: Double) {
    var r = rusage()
    precondition(getrusage(who, &r) == 0)
    return (Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) * 1000 +
            Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1000, Double(r.ru_maxrss) / 1048576)
}

// Synchronize probe counters. The Engine server runs outside the measurement.
final class Meter: CommandRunner, @unchecked Sendable {
    let lock = NSLock()
    func record(_ name: String, _ duration: Duration) {
        lock.withLock { times[name, default: 0] += millis(duration) }
    }
    var count = 0
    var times = [String: Double]()
    let ps: String
    let sockets: String
    init() throws {
        ps = try String(contentsOf: root.appending(path: "ps"), encoding: .utf8)
        sockets = try String(contentsOf: root.appending(path: "sockets"), encoding: .utf8)
    }
    func which(_ name: String) -> String? { shell.which(name) }
    func run(_ name: String, _ arguments: [String], timeout: TimeInterval) -> CommandResult {
        let start = clock.now
        defer {
            lock.withLock { count += 1 }
            record((name as NSString).lastPathComponent, start.duration(to: clock.now))
        }
        switch name {
        case "colima":
            precondition(arguments == ["list", "-j"])
            return shell.run("/bin/cat", [root.appending(path: "profiles").path])
        case "/bin/ps", "/usr/sbin/lsof":
            var result = shell.run(name, arguments, timeout: timeout)
            result.stdout += name == "/bin/ps" ? ps : sockets
            return result
        case "docker", "/usr/bin/curl":
            precondition(arguments.contains { $0.contains(root.path + "/.colima/") })
            return shell.run(name, arguments, timeout: scenario == "timeout" ? 0.15 : timeout)
        default: fatalError("unexpected command \(name)")
        }
    }
}

var config = Config()
config.allowQuietContainers = scenario.hasPrefix("quiet") || ["error", "malformed", "timeout"].contains(scenario)
let meter = try Meter()
#if OPTIMIZED
let backend = ColimaBackend(runner: meter, paths: paths, docker: DockerClient(
    concurrency: Int(args[4])!, timeout: scenario == "timeout" ? 0.15 : 10, record: meter.record))
#else
let backend = ColimaBackend(runner: meter, paths: paths)
#endif
let checker = Checker(config: config, backend: backend, store: FileStateStore(url: paths.stateFile),
                      log: MemoryLogger(), lockFile: root.appending(path: "lock"), dryRun: true)
for _ in 0..<Int(args[3])! {
    meter.count = 0
    meter.times = [:]
    let cpu = usage(RUSAGE_SELF).cpu + usage(RUSAGE_CHILDREN).cpu
    let start = clock.now
    let outcomes = try checker.run()
    var row = meter.times
    row["ms"] = millis(start.duration(to: clock.now))
    let own = usage(RUSAGE_SELF)
    row["cpu"] = own.cpu + usage(RUSAGE_CHILDREN).cpu - cpu
    row["rss"] = own.rss
    row["children"] = Double(meter.count)
    let data = try JSONSerialization.data(withJSONObject: row)
    print(String(decoding: data, as: UTF8.self), outcomes.map { $0.decision.summary }.joined(separator: "|"))
}
