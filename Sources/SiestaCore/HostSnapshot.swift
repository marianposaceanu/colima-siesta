import Foundation
import os

/// Captured before opening any Engine connections. Only the counts survive parsing.
package struct HostSnapshot: Sendable {
    private var sessions: [String: Int]?
    private var clients: [String: Int]?

    init(profiles: [ProfileInfo], probes: ProbeOptions, paths: Paths, runner: CommandRunner) {
        guard probes.sshSessions || probes.dockerClients, profiles.contains(where: \.running) else { return }
        var instances = [String: String]()
        var sockets = [Data: String]()
        for profile in profiles where profile.running {
            let name = profile.name
            instances[paths.limaInstance(profile: name)] = name
            if probes.dockerClients {
                sockets[Data(paths.dockerSocket(profile: name).path.utf8)] = name
                sockets[Data(paths.containerdSocket(profile: name).path.utf8)] = name
            }
        }

        // Overlap the two host scans, joining both before opening any Engine connection.
        let group = DispatchGroup()
        let result = OSAllocatedUnfairLock<CommandResult?>(initialState: nil)
        if probes.dockerClients {
            DispatchQueue.global(qos: runner.scheduled ? .background : .utility).async(group: group) {
                let files = runner.run("/usr/sbin/lsof", ["-U", "-n", "-P", "-F", "pfdn"], timeout: 10)
                result.withLock { $0 = files }
            }
        }
        let ps = runner.run("/bin/ps", ["-axo", "pid=,args="], timeout: 10)
        let table = ps.ok ? Processes(ps.bytes, instances: instances) : nil
        group.wait()
        guard let table else { return }
        sessions = table.sessions
        guard let files = result.withLock({ $0 }), files.ok else { return }
        clients = Self.socketClients(files.bytes, sockets: sockets, ignored: table.infrastructure, mux: table.mux)
    }

    func sshSessions(_ name: String) -> Int? { sessions?[name, default: 0] }
    func dockerClients(_ name: String) -> Int? { clients?[name] }

    private struct Processes {
        var infrastructure: Set<pid_t> = [getpid()]
        var mux = [String: Set<pid_t>]()
        var sessions = [String: Int]()

        init?(_ output: Data, instances: [String: String]) {
            guard output.count > 1, output.last == 10 else { return nil }
            let lima = Data("limactl".utf8), prefix = Data("colima".utf8)
            let marker = Data("/ssh".utf8), master = Data("[mux]".utf8)
            for record in output.split(separator: 10) {
                let row = record.drop(while: { $0 == 32 })
                guard let space = row.firstIndex(of: 32), let pid = decimal(row[..<space]) else { return nil }
                if row.range(of: lima) != nil { infrastructure.insert(pid) }
                guard row.range(of: marker) != nil else { continue }
                var start = row.startIndex
                var seen = Set<String>()
                while let match = row.range(of: prefix, in: start..<row.endIndex) {
                    start = match.upperBound
                    guard let end = row[start...].firstIndex(of: 47) else { break }
                    guard row[end...].starts(with: marker),
                          let name = instances[String(decoding: row[match.lowerBound..<end], as: UTF8.self)],
                          seen.insert(name).inserted else { continue }
                    if row.range(of: master) != nil { mux[name, default: []].insert(pid) }
                    else { sessions[name, default: 0] += 1 }
                }
            }
        }
    }

    /// lsof prints the server path and a peer's ->DEVICE in either order. Join by device,
    /// then deduplicate owners per profile. No matching listener means an incomplete probe.
    package static func socketClients(_ output: Data, sockets: [Data: String], ignored: Set<pid_t>,
                                      mux: [String: Set<pid_t>] = [:]) -> [String: Int]? {
        guard output.last == 10 else { return nil }
        var current: pid_t?
        var device: Data?
        var servers = [Data: String]()
        var peers: [(pid_t, Data)] = []
        var owners = [String: Set<pid_t>]()
        for line in output.split(separator: 10) {
            let value = line.dropFirst()
            switch line.first {
            case 112: // p
                guard let pid = decimal(value) else { return nil }
                current = pid
                device = nil
            case 102: device = nil // f
            case 100: device = value // d
            case 110: // n
                guard let current else { return nil }
                if value.first == 47, let name = sockets[value] {
                    guard let device, !device.isEmpty else { return nil }
                    if let existing = servers[device], existing != name { return nil }
                    servers[device] = name
                    if !ignored.contains(current), mux[name]?.contains(current) != true {
                        owners[name, default: []].insert(current)
                    }
                } else if value.starts(with: [45, 62]), !ignored.contains(current) {
                    peers.append((current, value.dropFirst(2)))
                }
            default: break
            }
        }
        for (pid, target) in peers {
            if let name = servers[target], mux[name]?.contains(pid) != true {
                owners[name, default: []].insert(pid)
            }
        }
        var counts = [String: Int]()
        for name in servers.values { counts[name] = owners[name]?.count ?? 0 }
        return counts
    }
}

private func decimal(_ digits: Data) -> pid_t? {
    guard !digits.isEmpty, digits.count <= 10 else { return nil }
    var n = 0
    for byte in digits {
        guard byte >= 48, byte <= 57 else { return nil }
        n = n * 10 + Int(byte - 48)
    }
    return pid_t(exactly: n)
}
