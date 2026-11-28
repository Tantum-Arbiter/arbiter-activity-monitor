import Foundation

/// What a ComfyUI server on another Mac reports about that Mac, read through a tunnel that ends on this Mac's
/// loopback. Nothing runs on the other Mac for this: ComfyUI already answers these two requests.
///
/// Deliberately not kept: ComfyUI's `argv` (its command line), package lists, and anything inside queued jobs
/// (workflows and prompts). Jobs are counted and timed by their opaque IDs only.
public struct ComfyStatus: Sendable, Equatable {
    public var date: Date
    public var ramTotal: UInt64
    public var ramFree: UInt64
    public var deviceName: String?
    public var deviceType: String?
    public var vramTotal: UInt64?
    public var vramFree: UInt64?
    public var running: Int
    public var pending: Int
    public var runningIDs: Set<String>
    public var comfyVersion: String?
    public var pytorchVersion: String?
    public var os: String?
    public var ramUsed: UInt64 { ramTotal > ramFree ? ramTotal - ramFree : 0 }
    public var ramPercent: Double? { ramTotal > 0 ? Double(ramUsed) / Double(ramTotal) * 100 : nil }
    /// On Apple silicon (Metal/MPS) the GPU uses the same memory pool as the CPU.
    public var sharedMemory: Bool { deviceType == "mps" || (vramTotal == ramTotal && vramTotal != nil) }
}

public enum ComfyError: Error, Equatable, LocalizedError {
    case notConnected, http(Int), unreadable
    public var errorDescription: String? {
        switch self {
        case .notConnected: "Not connected: ComfyUI or the tunnel is not running"
        case .http(let code): "ComfyUI answered HTTP \(code)"
        case .unreadable: "ComfyUI's reply could not be read"
        }
    }
}

public enum ComfyParse {
    /// Reads `/system_stats`. Only the listed hardware and version fields are taken; `argv` is never accessed.
    public static func systemStats(_ data: Data, at date: Date) -> ComfyStatus? {
        guard data.count < 1_000_000, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let system = object["system"] as? [String: Any] else { return nil }
        func bytes(_ value: Any?) -> UInt64? { (value as? NSNumber).map { UInt64(max(0, $0.int64Value)) } }
        func text(_ value: Any?) -> String? { (value as? String).map { String($0.prefix(64)) } }
        guard let total = bytes(system["ram_total"]), let free = bytes(system["ram_free"]) else { return nil }
        let device = (object["devices"] as? [[String: Any]])?.first
        return ComfyStatus(date: date, ramTotal: total, ramFree: min(free, total), deviceName: text(device?["name"]), deviceType: text(device?["type"]),
                           vramTotal: bytes(device?["vram_total"]), vramFree: bytes(device?["vram_free"]),
                           running: 0, pending: 0, runningIDs: [],
                           comfyVersion: text(system["comfyui_version"]), pytorchVersion: text(system["pytorch_version"]), os: text(system["os"]))
    }

    /// Reads `/queue`: how many jobs run and wait, and the running jobs' IDs. Job contents are not accessed.
    public static func queue(_ data: Data) -> (running: Int, pending: Int, runningIDs: Set<String>)? {
        guard data.count < 50_000_000, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let running = object["queue_running"] as? [Any], let pending = object["queue_pending"] as? [Any] else { return nil }
        // Each entry is [number, prompt_id, workflow, extra, outputs]; only the ID at index 1 is read.
        let ids = running.compactMap { ($0 as? [Any]).flatMap { $0.count > 1 ? $0[1] as? String : nil } }.map { String($0.prefix(64)) }
        return (running.count, pending.count, Set(ids))
    }
}

/// A ComfyUI job seen running and then gone. Times come from this Mac's polling, so they are approximate.
public struct ComfyJob: Sendable, Equatable, Identifiable {
    public let id: String
    public let started: Date
    public let finished: Date
    public var seconds: Double { finished.timeIntervalSince(started) }
}

public struct ComfyJobTracker: Sendable {
    public private(set) var active: [String: Date] = [:]
    public init() {}
    /// Updates from the latest running IDs and returns jobs that stopped running since the last update.
    public mutating func update(running: Set<String>, at date: Date) -> [ComfyJob] {
        for id in running where active[id] == nil { active[id] = date }
        let done = active.filter { !running.contains($0.key) }
        for id in done.keys { active[id] = nil }
        return done.map { ComfyJob(id: $0.key, started: $0.value, finished: date) }.sorted { $0.finished < $1.finished }
    }
    /// The running job that has been seen longest, and since when.
    public var current: (id: String, since: Date)? { active.min { $0.value < $1.value }.map { ($0.key, $0.value) } }
}

/// Reads the tunnelled ComfyUI. Loopback only by construction: the host is fixed, only the port is configurable.
public actor ComfyMonitor {
    private let session: URLSession
    public init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.timeoutIntervalForRequest = 3
        configuration.urlCache = nil
        configuration.httpAdditionalHeaders = ["User-Agent": "arbiter-activity-monitor"]
        session = URLSession(configuration: configuration)
    }

    public static func base(port: UInt16) -> URL { URL(string: "http://127.0.0.1:\(port)")! }

    public func sample(port: UInt16, now: Date = Date()) async -> Result<ComfyStatus, ComfyError> {
        let base = Self.base(port: port)
        do {
            let (data, response) = try await session.data(from: base.appendingPathComponent("system_stats"))
            if let http = response as? HTTPURLResponse, http.statusCode != 200 { return .failure(.http(http.statusCode)) }
            guard var status = ComfyParse.systemStats(data, at: now) else { return .failure(.unreadable) }
            if let (queueData, queueResponse) = try? await session.data(from: base.appendingPathComponent("queue")),
               (queueResponse as? HTTPURLResponse)?.statusCode == 200, let queue = ComfyParse.queue(queueData) {
                status.running = queue.running; status.pending = queue.pending; status.runningIDs = queue.runningIDs
            }
            return .success(status)
        } catch {
            return .failure(.notConnected)
        }
    }
}
