import Darwin
import Foundation
import SiestaCore
import os

// A local HTTP server on a private Unix socket. No Docker CLI, daemon or network required.
private final class EngineFixture: Sendable {
    let socket: URL
    private let listener: Int32
    private let group = DispatchGroup()
    private let state = OSAllocatedUnfairLock(initialState: (lists: 0, active: 0, peak: 0))
    let received = DispatchSemaphore(value: 0)
    var peak: Int { state.withLock { $0.peak } }
    var lists: Int { state.withLock { $0.lists } }
    typealias Handler = @Sendable (String, Int) -> [String]

    init(_ reply: @escaping Handler) throws {
        let dir = URL(fileURLWithPath: "/tmp/siesta-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        socket = dir.appending(path: "docker.sock")
        listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let path = Array(socket.path.utf8) + [0]
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            precondition(path.count <= bytes.count)
            bytes.copyBytes(from: path)
        }
        let fd = listener
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            close(fd)
            try? FileManager.default.removeItem(at: dir)
            throw SiestaError.message("cannot bind fixture socket")
        }
        DispatchQueue.global().async(group: group) { [group, state, received] in
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                DispatchQueue.global().async(group: group) {
                    defer { close(client) }
                    var yes: Int32 = 1
                    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
                    var bytes = [UInt8](repeating: 0, count: 4096)
                    let n = recv(client, &bytes, bytes.count, 0)
                    guard n > 0 else { return }
                    let fields = String(decoding: bytes[..<n], as: UTF8.self).split(separator: " ")
                    guard fields.count > 1, fields[0] == "GET" else { return }
                    let route = String(fields[1])
                    let count = state.withLock { value in
                        if route == "/containers/json?all=false" { value.lists += 1 }
                        value.active += 1
                        value.peak = max(value.peak, value.active)
                        return value.lists
                    }
                    received.signal()
                    let parts = reply(route, count)
                    state.withLock { $0.active -= 1 }
                    for (i, part) in parts.enumerated() {
                        if i > 0 { usleep(1_000) }
                        let sent = part.utf8CString.withUnsafeBytes { send(client, $0.baseAddress, $0.count - 1, 0) }
                        if sent < 0 { return }
                    }
                }
            }
        }
    }

    deinit {
        shutdown(listener, SHUT_RDWR)
        close(listener)
        precondition(group.wait(timeout: .now() + 3) == .success)
        try? FileManager.default.removeItem(at: socket.deletingLastPathComponent())
    }
}

private func http(_ body: String, status: Int = 200) -> String {
    "HTTP/1.1 \(status) Response\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
}

private func stats(_ id: String) -> String {
    #"{"id":"\#(id)","cpu_stats":{"cpu_usage":{"total_usage":1}},"networks":{"eth0":{"rx_bytes":2,"tx_bytes":3}}}"#
}

@MainActor func engineTests(_ suite: Suite) async throws {
    let client = DockerClient(timeout: 1)
    let id = String(repeating: "a", count: 64)
    let list = #"[{"Id":"\#(id)"}]"#
    let url = "/containers/json?all=false"
    let prefix = "HTTP/1.1 200 OK\r\nConnection: close\r\n"
    let absent = URL(fileURLWithPath: "/tmp/\(UUID().uuidString).sock")
    suite.check("missing Engine socket fails closed", client.observe(socket: absent, activity: true).count == nil)
    do {
        let server = try EngineFixture { route, _ in
            guard route == url else { return [] }
            return ["HTTP/1.", "1 200 OK\r\nContent-Len", "gth: 2\r\n\r\n[", "]"]
        }
        let result = client.observe(socket: server.socket, activity: true)
        suite.check("fragmented empty list is a valid observation", result.count == 0 && result.samples == [:])
    }
    do {
        let server = try EngineFixture { _, _ in
            [prefix + "Transfer-Encoding: chunked\r\n\r\n1\r\n[\r", "\n1\r\n]\r\n", "0\r\nX-End: yes\r\n\r\n"]
        }
        suite.check("fragmented chunks and trailers", client.observe(socket: server.socket, activity: false).count == 0)
    }
    for (name, reply) in [
        ("disconnect", ""), ("malformed header", prefix + "Content-Length : 2\r\n\r\n[]"),
        ("too many header bytes", prefix + "X-Large: " + String(repeating: "a", count: 33000) + "\r\n\r\n[]"), ("non-success response", http("[]", status: 500)),
        ("bad JSON", http("[")), ("missing ID", http("[{}]")), ("short ID", http(#"[{"Id":"abc"}]"#)),
        ("duplicate ID", http("[{\"Id\":\"\(id)\"},{\"Id\":\"\(id)\"}]")),
        ("truncated body", prefix + "Content-Length: 8\r\n\r\n[]"),
        ("oversize response", prefix + "Content-Length: 9000000\r\n\r\n[]"),
        ("ambiguous length", prefix + "Content-Length: 2\r\nContent-Length: 2\r\n\r\n[]"),
        ("conflicting framing", prefix + "Content-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n[]\r\n0\r\n\r\n"),
        ("truncated chunk", prefix + "Transfer-Encoding: chunked\r\n\r\n2\r\n[]\r\n")
    ] {
        let server = try EngineFixture { _, _ in [reply] }
        suite.check("\(name) never means empty", client.observe(socket: server.socket, activity: true).count == nil)
    }
    for (name, body) in [
        ("bad JSON", "{"), ("missing stats", "{}"), ("wrong ID", stats("wrong")),
        ("absent network counter", stats(id).replacingOccurrences(of: "\"rx_bytes\":2,", with: "")),
        ("absent CPU counter", stats(id).replacingOccurrences(of: "\"total_usage\":1", with: "")),
        ("negative CPU", stats(id).replacingOccurrences(of: ":1", with: ":-1"))
    ] {
        let server = try EngineFixture { path, _ in [http(path == url ? list : body)] }
        let result = client.observe(socket: server.socket, activity: true)
        suite.check("incomplete sample blocks shutdown: \(name)", result.count == 1 && result.samples == nil)
    }
    for changed in ["[]", "[{\"Id\":\"\(id)\"},{\"Id\":\"\(String(repeating: "b", count: 64))\"}]"] {
        let server = try EngineFixture { path, n in [http(path == url ? (n == 1 ? list : changed) : stats(id))] }
        let result = client.observe(socket: server.socket, activity: true)
        suite.check("container set change invalidates observation", server.lists == 2 && result.samples == nil)
    }
    // Two samples per observation boundary (list before and after the stats batch).
    // Only the independent pre-stop observation sees the new traffic.
    do {
        let server = try EngineFixture { path, listCount in
            if path == url { return [http(list)] }
            let body = stats(id)
            return [http(listCount >= 5 ? body.replacingOccurrences(of: "bytes\":2", with: "bytes\":4") : body)]
        }
        let paths = Paths(home: server.socket.deletingLastPathComponent())
        let socket = paths.dockerSocket(profile: "default")
        let marker = paths.haPid(profile: "default")
        for file in [socket, marker] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(at: socket, withDestinationURL: server.socket)
        try "123".write(to: marker, atomically: true, encoding: .utf8)
        let host = FixtureHost(ps: [], files: [])
        var config = Config()
        config.profiles = ["default"]
        config.allowQuietContainers = true
        config.dockerClientsMeanBusy = false
        config.sshSessionsMeanBusy = false
        let store = FileStateStore(url: paths.stateFile)
        let checker = Checker(config: config, backend: ColimaBackend(runner: host, paths: paths),
                              store: store, log: MemoryLogger(), lockFile: nil)
        let then = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try checker.run(now: then)
        let outcome = try checker.run(now: then.addingTimeInterval(3600))
        suite.check("pre-stop statistics are fresh across persisted observations",
                    outcome.first?.decision == .busy(reasons: ["container network activity"]) && server.lists == 6 &&
                    store.load().profiles["default"]?.idleSince == nil)
        suite.check("disabled host probes and native Docker need no extra commands",
                    host.count("/bin/ps") == 0 && host.count("/usr/sbin/lsof") == 0 && host.count("colima") == 2)
    }
    let ids = (0..<12).map { String(format: "%064x", $0) }
    for limit in [1, 2, 4, 8] {
        let server = try EngineFixture { path, _ in
            if path == url { return [http("[" + ids.map { "{\"Id\":\"\($0)\"}" }.joined(separator: ",") + "]")] }
            guard path.hasSuffix("/stats?stream=false&one-shot=true") else { return [] }
            let key = String(path.split(separator: "/")[1])
            usleep(key.last == "0" ? 20_000 : 10_000)
            return [http(stats(key))]
        }
        let observation = DockerClient(concurrency: limit).observe(socket: server.socket, activity: true)
        suite.check("out-of-order responses respect limit \(limit)",
                    observation.samples?.count == 12 && server.peak <= limit && (limit == 1 || server.peak > 1))
    }
    do {
        let server = try EngineFixture { _, _ in usleep(300_000); return [http("[]")] }
        let start = ContinuousClock.now
        let result = DockerClient(timeout: 0.06).observe(socket: server.socket, activity: false)
        suite.check("absolute deadline bounds a stalled body", result.count == nil && start.duration(to: .now) < .milliseconds(250))
    }
    do {
        let server = try EngineFixture { _, _ in usleep(400_000); return [http("[]")] }
        let task = Task.detached { client.observe(socket: server.socket, activity: true) }
        precondition(server.received.wait(timeout: .now() + 2) == .success)
        task.cancel()
        let start = ContinuousClock.now
        let result = await task.value
        suite.check("cancellation closes in-flight handles", result.count == nil && start.duration(to: .now) < .milliseconds(250))
    }
}
