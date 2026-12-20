import Foundation

/// Combines Colima CLI results, host snapshots and native Docker Engine observations.
/// Missing data stays nil so policy never mistakes an incomplete probe for idleness.
public struct ColimaBackend: VMBackend {
    public let runner: CommandRunner
    public let paths: Paths

    private let docker: DockerClient

    public init(runner: CommandRunner, paths: Paths) {
        self.init(runner: runner, paths: paths, docker: DockerClient())
    }

    package init(runner: CommandRunner, paths: Paths, docker: DockerClient) {
        self.runner = runner; self.paths = paths; self.docker = docker
    }

    private func list() throws -> [ColimaProfile] {
        let result = runner.run("colima", ["list", "-j"], timeout: 20)
        guard result.ok else { throw SiestaError.command("colima list", result) }
        let decoder = JSONDecoder()
        return try result.bytes.split(separator: 10).map { line in
            guard let item = try? decoder.decode(ColimaProfile.self, from: line) else {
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
        makeObserver(for: [profile], probes: probes)(profile)
    }

    public func makeObserver(for profiles: [ProfileInfo], probes: ProbeOptions) -> @Sendable (ProfileInfo) -> Facts {
        let host = HostSnapshot(profiles: profiles, probes: probes, paths: paths, runner: runner)
        return { observe($0, probes: probes, host: host) }
    }

    private func observe(_ profile: ProfileInfo, probes: ProbeOptions, host: HostSnapshot) -> Facts {
        guard profile.running else { return .stopped }
        let result = probes.containers
            ? docker.observe(socket: paths.dockerSocket(profile: profile.name), activity: probes.activity)
            : (count: 0, samples: nil)
        var facts = Facts(
            running: true,
            containers: result.count,
            dockerClients: probes.dockerClients ? host.dockerClients(profile.name) : 0,
            sshSessions: probes.sshSessions ? host.sshSessions(profile.name) : 0,
            guestLoad: probes.guestLoad ? guestLoad(profile: profile.name) : nil
        )
        facts.activity = result.samples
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

    /// Guest 1-minute load average. One ssh round trip; only used when configured.
    private func guestLoad(profile: String) -> Double? {
        let result = runner.run("colima", ["ssh", "-p", profile, "--", "cat", "/proc/loadavg"], timeout: 15)
        guard result.ok, let first = result.stdout.split(separator: " ").first else { return nil }
        return Double(first)
    }
}

/// One JSON object per line from colima list -j.
private struct ColimaProfile: Decodable {
    let name: String
    let status: String
    let memory: Int64?
    let cpus: Int?
}
