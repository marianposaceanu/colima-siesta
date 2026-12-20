import Foundation
import SystemCurl

/// One bounded event loop per observation. Handles and connections never cross profiles or passes.
package struct DockerClient: Sendable {
    private let concurrency: Int
    private let timeout: Duration
    private let record: (@Sendable (String, Duration) -> Void)?

    package init(concurrency: Int = 8, timeout: TimeInterval = 10,
                 record: (@Sendable (String, Duration) -> Void)? = nil) {
        self.record = record
        self.concurrency = min(8, max(1, concurrency))
        self.timeout = .seconds(timeout)
    }

    private struct Container: Decodable {
        let id: String
        var valid: Bool {
            id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0 | 32) }
        }
        enum CodingKeys: String, CodingKey { case id = "Id" }
    }

    package func observe(socket: URL, activity: Bool) -> (count: Int?, samples: [String: ContainerSample]?) {
        guard let session = Session(socket: socket.path, timeout: timeout) else { return (nil, nil) }
        let decoder = JSONDecoder()
        func list() -> [String]? {
            let start = record == nil ? nil : ContinuousClock.now
            defer { if let start { record?("list", start.duration(to: .now)) } }
            var ids: [String]?
            let ok = session.get(count: 1, parallel: 1, limit: 8 << 20, path: { _ in "/containers/json?all=false" }) { _, data in
                guard let entries = try? decoder.decode([Container].self, from: data), entries.allSatisfy(\.valid) else { return false }
                let keys = entries.map(\.id)
                guard Set(keys).count == keys.count else { return false }
                ids = keys
                return true
            }
            return ok ? ids : nil
        }

        guard let ids = list() else { return (nil, nil) }
        guard activity else { return (ids.count, nil) }
        guard !ids.isEmpty else { return (0, [:]) }
        var samples = [String: ContainerSample](minimumCapacity: ids.count)
        let start = record == nil ? nil : ContinuousClock.now
        let ok = session.get(count: ids.count, parallel: concurrency, limit: 1 << 20, path: {
            "/containers/\(ids[$0])/stats?stream=false&one-shot=true"
        }) { index, data in
            let id = ids[index]
            guard let sample = ContainerSample(data: data, expectedID: id, decoder: decoder) else { return false }
            samples[id] = sample
            return true
        }
        if let start { record?("stats", start.duration(to: .now)) }
        // Reject observations spanning a creation, replacement or removal, regardless of response order.
        guard ok, let final = list(), samples.count == final.count, final.allSatisfy({ samples[$0] != nil }) else {
            return (ids.count, nil)
        }
        return (ids.count, samples)
    }
}

/// All callbacks run synchronously inside curl_multi_perform. The active dictionary owns
/// their contexts until the corresponding easy handles have been removed and cleaned up.
private final class Session {
    private static let initialized = curl_global_init(Int(CURL_GLOBAL_DEFAULT)) == CURLE_OK
    private let multi: UnsafeMutableRawPointer
    private let socket: String
    private let deadline: ContinuousClock.Instant

    init?(socket: String, timeout: Duration) {
        guard Self.initialized, let multi = curl_multi_init() else { return nil }
        self.multi = multi
        self.socket = socket
        deadline = .now + timeout
    }

    deinit { curl_multi_cleanup(multi) }

    private func close(_ handle: UnsafeMutableRawPointer) {
        curl_multi_remove_handle(multi, handle)
        curl_easy_cleanup(handle)
    }

    func get(count: Int, parallel: Int, limit: Int, path: (Int) -> String, receive: (Int, Data) -> Bool) -> Bool {
        var active = [UnsafeMutableRawPointer: Response](minimumCapacity: parallel)
        defer { for handle in active.keys { close(handle) } }
        var next = 0
        while next < count || !active.isEmpty {
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let ms = Int(remaining.seconds) * 1000 + Int(remaining.attoseconds / 1_000_000_000_000_000)
            guard !Task.isCancelled, ms > 0 else { return false }
            while active.count < parallel && next < count {
                let response = Response(index: next, limit: limit)
                let url = "http://localhost" + path(next)
                guard let handle = siesta_get(socket, url, ms, writeBody, writeHeader,
                                              Unmanaged.passUnretained(response).toOpaque()) else { return false }
                active[handle] = response
                guard curl_multi_add_handle(multi, handle) == CURLM_OK else { return false }
                next += 1
            }
            var running: Int32 = 0
            guard curl_multi_perform(multi, &running) == CURLM_OK else { return false }
            var success: Int32 = 0
            while let handle = siesta_done(multi, &success) {
                guard success != 0, let response = active[handle], response.complete,
                      receive(response.index, response.data) else { return false }
                close(handle)
                active[handle] = nil
            }
            if next < count && active.count < parallel { continue }
            if !active.isEmpty {
                guard running > 0, curl_multi_poll(multi, nil, 0, Int32(min(50, ms)), nil) == CURLM_OK else { return false }
            }
        }
        return !Task.isCancelled && .now < deadline
    }
}

private final class Response {
    let index: Int
    let limit: Int
    var data = Data()
    var headerBytes = 0
    var length: Int?
    var chunked = false
    var complete: Bool { length.map { $0 == data.count } ?? true }

    init(index: Int, limit: Int) { self.index = index; self.limit = limit }

    // libcurl parses chunks and checks EOF. Refuse ambiguous framing before decoding JSON.
    func header(_ line: String) -> Bool {
        if line == "\r\n" || line.hasPrefix("HTTP/") { return true }
        guard let colon = line.firstIndex(of: ":") else { return false }
        let field = line[..<colon]
        guard !field.isEmpty, !field.contains(where: \.isWhitespace) else { return false }
        let name = field.lowercased()
        guard name == "content-length" || name == "transfer-encoding" else { return true }
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "content-length":
            guard length == nil, !chunked, value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let size = Int(value), size <= limit else { return false }
            length = size
        case "transfer-encoding":
            guard length == nil, !chunked, value.lowercased() == "chunked" else { return false }
            chunked = true
        default: break
        }
        return true
    }
}

private let writeBody: curl_write_callback = { bytes, size, count, context in
    guard let bytes, let context, size == 1 else { return 0 }
    let response = Unmanaged<Response>.fromOpaque(context).takeUnretainedValue()
    guard count <= response.limit - response.data.count else { return 0 }
    response.data.append(contentsOf: UnsafeRawBufferPointer(start: bytes, count: count))
    return count
}

private let writeHeader: curl_write_callback = { bytes, size, count, context in
    guard let bytes, let context, size == 1 else { return 0 }
    let response = Unmanaged<Response>.fromOpaque(context).takeUnretainedValue()
    response.headerBytes += count
    guard response.headerBytes <= 32768 else { return 0 }
    let line = String(decoding: UnsafeRawBufferPointer(start: bytes, count: count), as: UTF8.self)
    return response.header(line) ? count : 0
}
