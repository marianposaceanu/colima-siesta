import Foundation

/// Cumulative Docker counters preserve bursts between launchd runs.
public struct ContainerSample: Codable, Equatable, Sendable {
    private struct Network: Codable, Equatable, Sendable {
        let rx_bytes: UInt64
        let tx_bytes: UInt64
    }

    private struct Stats: Decodable {
        struct CPU: Decodable {
            struct Usage: Decodable { let total_usage: UInt64 }
            let cpu_usage: Usage
        }
        let id: String
        let cpu_stats: CPU
        let networks: [String: Network]
    }

    private let cpuNanoseconds: UInt64
    private let networks: [String: Network]

    public init?(json: String, expectedID: String) {
        self.init(data: Data(json.utf8), expectedID: expectedID, decoder: JSONDecoder())
    }

    init?(data: Data, expectedID: String, decoder: JSONDecoder) {
        guard let stats = try? decoder.decode(Stats.self, from: data),
              stats.id == expectedID, !stats.networks.isEmpty else { return nil }
        cpuNanoseconds = stats.cpu_stats.cpu_usage.total_usage
        networks = stats.networks
    }

    static func change(from old: [String: Self], to new: [String: Self], seconds: TimeInterval) -> String? {
        guard old.keys == new.keys else { return "running containers changed" }
        var cpu = 0.0
        for (id, sample) in new {
            guard let before = old[id], sample.cpuNanoseconds >= before.cpuNanoseconds else {
                return "container counters reset"
            }
            guard sample.networks == before.networks else { return "container network activity" }
            cpu += Double(sample.cpuNanoseconds - before.cpuNanoseconds)
        }
        // Allow housekeeping below 1% of one core across the whole profile.
        return cpu >= seconds * 10_000_000 ? "container CPU activity" : nil
    }
}
