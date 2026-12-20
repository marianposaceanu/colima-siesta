import Foundation
import SiestaCore
import os

final class FixtureHost: CommandRunner, Sendable {
    let calls = OSAllocatedUnfairLock(initialState: [String: Int]())
    let scheduled: Bool
    let socketQoS = OSAllocatedUnfairLock(initialState: QOS_CLASS_UNSPECIFIED.rawValue)
    let processes: [String]
    let sockets: [String]

    init(ps: [String], files: [String], scheduled: Bool = false) {
        self.scheduled = scheduled
        processes = ps
        sockets = files
    }

    func which(_ name: String) -> String? { nil }
    func run(_ name: String, _ args: [String], timeout: TimeInterval) -> CommandResult {
        let index = calls.withLock { counts in
            counts[name, default: 0] += 1
            return counts[name]! - 1
        }
        let text: String
        switch name {
        case "colima":
            precondition(args == ["list", "-j"], "unexpected stop")
            text = "{\"name\":\"default\",\"status\":\"Running\"}\n{\"name\":\"work\",\"status\":\"Running\"}\n"
        case "/bin/ps": text = processes[min(index, processes.count - 1)]
        case "/usr/sbin/lsof":
            socketQoS.withLock { $0 = qos_class_self().rawValue }
            text = sockets[min(index, sockets.count - 1)]
        default: fatalError("unexpected command \(name)")
        }
        return CommandResult(status: 0, stdout: text, stderr: "", timedOut: false)
    }

    func count(_ name: String) -> Int { calls.withLock { $0[name, default: 0] } }
}

@MainActor func hostTests(_ suite: Suite) throws {
    let home = FileManager.default.temporaryDirectory.appending(path: "siesta-\(UUID().uuidString)")
    let paths = Paths(home: home)
    try paths.ensureDirectories()
    defer { try? FileManager.default.removeItem(at: home) }
    let table = "  41 limactl\n42 ssh: /colima-work/ssh.sock [mux]\n  43 helper\n"
    let listeners = "p41\nf2\nd0xa\nn\(paths.dockerSocket(profile: "default").path)\n" +
                    "p42\nf2\nd0xb\nn\(paths.containerdSocket(profile: "work").path)\n"
    let livePeer = "p43\nf9\nd0x4\nn->0xa\n"
    let selfPeer = "p\(getpid())\nf3\nd0x5\nn->0xb\n"
    var config = Config()
    config.runningContainersMeanBusy = false
    let store = MemoryStateStore()
    let host = FixtureHost(ps: [table + "51 ssh colima-work/ssh.sock\n", table],
                           files: [livePeer + listeners + selfPeer, listeners + selfPeer], scheduled: true)
    let backend = ColimaBackend(runner: host, paths: paths)
    let checker = Checker(config: config, backend: backend, store: store, log: MemoryLogger(), lockFile: paths.lockFile)
    let observed = try checker.run()
    suite.check("scheduled socket scan runs at background QoS", host.socketQoS.withLock { $0 } == QOS_CLASS_BACKGROUND.rawValue)
    suite.check("host commands once across two profiles", host.count("/bin/ps") == 1 && host.count("/usr/sbin/lsof") == 1)
    suite.check("clients attributed only to socket owner", observed[0].facts.dockerClients == 1 && observed[1].facts.dockerClients == 0)
    suite.check("mux and own connections ignored", observed[0].facts.sshSessions == 0 && observed[1].facts.sshSessions == 1)
    let next = try checker.run()
    suite.check("new pass refreshes both scans", host.count("/bin/ps") == 2 && host.count("/usr/sbin/lsof") == 2 &&
                next.allSatisfy { $0.facts.dockerClients == 0 && $0.facts.sshSessions == 0 })
    let stopped = ProfileInfo(name: "work", running: false)
    suite.check("stopped profile needs no host scans", backend.observe(stopped, probes: config.probes) == .stopped &&
                host.count("/bin/ps") == 2 && host.count("/usr/sbin/lsof") == 2)
    var only = config
    only.profiles = ["default"]
    let race = FixtureHost(ps: [table], files: [listeners, listeners + livePeer])
    let guarded = Checker(config: only, backend: ColimaBackend(runner: race, paths: paths), store: store,
                          log: MemoryLogger(), lockFile: nil, force: true)
    let final = try guarded.run()
    suite.check("independent pre-stop host scan catches a late Docker client",
                race.count("/bin/ps") == 2 && race.count("/usr/sbin/lsof") == 2 &&
                final.first?.decision == .busy(reasons: ["1 docker client(s)"]))
    for (ps, files) in [(table, ""), ("bad pid\n", listeners), (table, listeners + "pbad\n"), (table, "p41\nf4\nn/elsewhere\n")] {
        let broken = FixtureHost(ps: [ps], files: [files])
        let unknown = try Checker(config: only, backend: ColimaBackend(runner: broken, paths: paths), store: store,
                                  log: MemoryLogger(), lockFile: nil, force: true).run()
        suite.check("incomplete host result prevents forced stop", unknown.first?.facts.dockerClients == nil &&
                    store.state.profiles["default"]?.idleSince == nil && broken.count("/bin/ps") == 1)
    }
    let lock = open(paths.lockFile.path, O_RDWR)
    precondition(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
    defer { close(lock) }
    let before = store.saves
    suite.check("lock contention skips all observations", try checker.run().isEmpty && store.saves == before && host.count("/bin/ps") == 2)
}
