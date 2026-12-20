import Foundation

/// Asks Colima, Docker and the host about profiles. Every call is a bounded subprocess; every probe that
/// fails answers nil so the policy can refuse to call the profile idle.
public struct ColimaBackend: VMBackend {
    public let runner: CommandRunner
    public let paths: Paths

    public init(runner: CommandRunner, paths: Paths) { self.runner = runner; self.paths = paths }

    private func list() throws -> [ColimaProfile] {
        let result = runner.run("colima", ["list", "-j"], timeout: 20)
        guard result.ok else { throw SiestaError.command("colima list", result) }
        return try result.lines.map { line in
            guard let item = try? JSONDecoder().decode(ColimaProfile.self, from: Data(line.utf8)) else {
                throw SiestaError.message("invalid colima list response")
            }
            return item
        }
    }

    public func profiles() throws -> [ProfileInfo] {
        try list().map {
            ProfileInfo(name: $0.name, running: $0.status.lowercased() == "running",
                        memoryBytes: $0.memory ?? 0, cpus: $0.cpus ?? 0)
        }
    }

    public func observe(_ profile: ProfileInfo, probes: ProbeOptions) -> Facts {
        guard profile.running else { return .stopped }
        let table = (probes.dockerClients || probes.sshSessions) ? ProcessTable(runner: runner) : nil
        let ids = probes.containers ? runningContainers(profile: profile.name) : []
        var facts = Facts(
            running: true,
            containers: ids?.count,
            dockerClients: probes.dockerClients ? dockerClients(profile: profile.name, table: table) : 0,
            sshSessions: probes.sshSessions ? table?.sshSessions(instance: paths.limaInstance(profile: profile.name)) : 0,
            guestLoad: probes.guestLoad ? guestLoad(profile: profile.name) : nil
        )
        if probes.activity, let ids {
            facts.activity = samples(ids, socket: paths.dockerSocket(profile: profile.name))
        }
        return facts
    }

    public func bootSession(of profile: String) -> String? {
        guard let text = try? String(contentsOf: paths.haPid(profile: profile), encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func stop(_ profile: String, timeout: TimeInterval) throws {
        let result = runner.run("colima", ["stop", "-p", profile], timeout: timeout)
        guard result.ok else { throw SiestaError.command("colima stop", result) }
        let confirmed = try list().contains { $0.name == profile && $0.status.lowercased() == "stopped" }
        guard confirmed else { throw SiestaError.message("Colima did not confirm shutdown of \(profile)") }
    }

    // MARK: probes

    /// Running containers, over the profile's own socket so no docker context is needed.
    private func runningContainers(profile: String) -> [String]? {
        let socket = paths.dockerSocket(profile: profile)
        guard FileManager.default.fileExists(atPath: socket.path) else { return nil }
        let result = runner.run("docker", ["--host", "unix://\(socket.path)", "ps", "-q", "--no-trunc"], timeout: 10)
        guard result.ok else { return nil }
        return result.lines.map(String.init)
    }

    private func samples(_ ids: [String], socket: URL) -> [String: ContainerSample]? {
        var samples = [String: ContainerSample]()
        for id in ids {
            guard id.count == 64, id.allSatisfy(\.isHexDigit) else { return nil }
            let url = "http://localhost/containers/\(id)/stats?stream=false&one-shot=true"
            let result = runner.run("/usr/bin/curl", ["-q", "-fsS", "--unix-socket", socket.path, url], timeout: 10)
            guard result.ok, let sample = ContainerSample(json: result.stdout, expectedID: id) else { return nil }
            samples[id] = sample
        }
        return samples
    }

    /// Processes other than Lima's own that hold the docker or containerd socket open: a docker command,
    /// compose, an IDE, a build. `lsof -U` lists unix sockets only, which keeps it to tens of milliseconds.
    private func dockerClients(profile: String, table: ProcessTable?) -> Int? {
        guard let table else { return nil }
        let result = runner.run("/usr/sbin/lsof", ["-U", "-n", "-P", "-F", "pfdn"], timeout: 10)
        guard result.ok, !result.stdout.isEmpty else { return nil }
        let sockets = [paths.dockerSocket(profile: profile).path, paths.containerdSocket(profile: profile).path]
        let ignored = table.limaInfrastructure(instance: paths.limaInstance(profile: profile))
            .union([ProcessInfo.processInfo.processIdentifier])
        return Self.socketClients(result.lines, sockets: sockets, ignored: ignored)
    }

    /// macOS shows the socket path on the server and ->DEVICE on the client.
    /// Either process may appear first and a client can own several connections.
    package static func socketClients(_ lines: [Substring], sockets: [String], ignored: Set<pid_t>) -> Int? {
        var current: pid_t = 0
        var device: Substring?
        var servers = Set<Substring>()
        var peers: [(pid_t, Substring)] = []
        var clients = Set<pid_t>()
        for line in lines {
            let value = line.dropFirst()
            switch line.first {
            case "p":
                guard let pid = pid_t(value) else { return nil }
                current = pid
                device = nil
            case "f": device = nil
            case "d": device = value
            case "n" where sockets.contains(String(value)):
                guard let device else { return nil }
                servers.insert(device)
                if !ignored.contains(current) { clients.insert(current) }
            case "n" where value.hasPrefix("->") && !ignored.contains(current):
                peers.append((current, value.dropFirst(2)))
            default: break
            }
        }
        guard !servers.isEmpty else { return nil }
        for (pid, target) in peers where servers.contains(target) { clients.insert(pid) }
        return clients.count
    }

    /// Guest 1-minute load average. One ssh round trip; only used when configured.
    private func guestLoad(profile: String) -> Double? {
        let result = runner.run("colima", ["ssh", "-p", profile, "--", "cat", "/proc/loadavg"], timeout: 15)
        guard result.ok, let first = result.stdout.split(separator: " ").first else { return nil }
        return Double(first)
    }
}

/// One `ps` snapshot, read once per check and queried by the probes that need it.
struct ProcessTable {
    struct Entry { let pid: pid_t; let args: Substring }
    let entries: [Entry]

    init?(runner: CommandRunner) {
        let result = runner.run("/bin/ps", ["-axo", "pid=,args="], timeout: 10)
        guard result.ok else { return nil }
        entries = result.lines.compactMap { line in
            let trimmed = line.drop(while: \.isWhitespace)
            guard let gap = trimmed.firstIndex(of: " "), let pid = pid_t(trimmed[..<gap]) else { return nil }
            return Entry(pid: pid, args: trimmed[gap...])
        }
    }

    /// Lima's plumbing for an instance: limactl processes and the ssh multiplex master that forwards the sockets.
    func limaInfrastructure(instance: String) -> Set<pid_t> {
        Set(entries.filter { $0.args.contains("limactl") || ($0.args.contains("\(instance)/ssh") && $0.args.contains("[mux]")) }.map(\.pid))
    }

    /// Interactive ssh sessions into the instance, the multiplex master excluded.
    func sshSessions(instance: String) -> Int {
        entries.filter { $0.args.contains("\(instance)/ssh") && !$0.args.contains("[mux]") }.count
    }
}

/// One JSON object per line from colima list -j.
private struct ColimaProfile: Decodable {
    let name: String
    let status: String
    let memory: Int64?
    let cpus: Int?
}
