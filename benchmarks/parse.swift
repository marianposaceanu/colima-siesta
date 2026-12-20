import Foundation
import SiestaCore
import Darwin

// Replay fixed host output in memory, including unrelated descriptors and an interactive session.
struct Replay: CommandRunner {
    let output: [String: CommandResult]
    init(home: URL) {
        let empty = Shell(binPaths: ["/usr/bin"], home: home).run("true", [])
        func result(_ text: String) -> CommandResult {
            var r = empty
            r.stdout = text
            return r
        }
        let profiles = (0..<4).map { "{\"name\":\"p\($0)\",\"status\":\"Running\"}\n" }.joined()
        let ps = (1...1000).map { "\($0) /Applications/Helper.app/Contents/MacOS/Helper --quiet --example\n" }.joined()
        let sockets = (1...1000).map { "p\($0)\nf1\nd0xa\($0)\nn->0xb\($0)\nf2\nd0xc\($0)\nn/other/\($0)\n" }.joined()
        let servers = (0..<4).map { "p5000\nf\($0)\nd0x\($0)\nn/fixture/.colima/p\($0)/docker.sock\n" }.joined()
        output = ["colima": result(profiles),
                  "/bin/ps": result(ps + "5000 limactl\n5001 ssh colima-p1/ssh.sock\n"),
                  "/usr/sbin/lsof": result(sockets + servers + "p5002\nf6\nd0x1234\nn->0x2\n")]
    }
    func which(_ name: String) -> String? { nil }
    func run(_ name: String, _ args: [String], timeout: TimeInterval) -> CommandResult { output[name]! }
}

let home = URL(fileURLWithPath: "/fixture")
let backend = ColimaBackend(runner: Replay(home: home), paths: Paths(home: home))
var config = Config()
config.runningContainersMeanBusy = false
let checker = Checker(config: config, backend: backend, store: FileStateStore(url: home.appending(path: "state")),
                      log: MemoryLogger(), lockFile: nil, dryRun: true)
let clock = ContinuousClock()
let expected = ["idle, 60 min until stop", "busy: 1 ssh session(s)", "busy: 1 docker client(s)", "idle, 60 min until stop"]
for _ in 0..<Int(CommandLine.arguments[1])! {
    let start = clock.now
    let checks = try checker.run()
    let elapsed = start.duration(to: clock.now).components
    precondition(checks.map { $0.decision.summary } == expected)
    if CommandLine.arguments.count == 2 {
        print(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
    }
}
if CommandLine.arguments.count > 2 {
    FileHandle.standardOutput.write(Data("ready\n".utf8))
    _ = readLine()
}
