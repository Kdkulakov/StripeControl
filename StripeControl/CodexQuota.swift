import Darwin
import Foundation

struct CodexQuota: Sendable {
    var remaining: Int
    var resetsAt: Date?
    var fetchedAt: Date

    func isCurrent(at now: Date) -> Bool {
        now.timeIntervalSince(fetchedAt) < 600 && (resetsAt.map { $0 > now } ?? true)
    }

    var reading: MetricReading {
        MetricReading(value: "\(remaining)%", fraction: Double(remaining) / 100)
    }

    static func decode(_ payload: Data, now: Date = .now) throws -> Self {
        struct Envelope: Decodable {
            var result: Result?
        }
        struct Result: Decodable {
            var rateLimits: Bucket?
            var rateLimitsByLimitId: [String: Bucket]?
        }
        struct Bucket: Decodable {
            var limitId: String?
            var primary: Window?
            var secondary: Window?
        }
        struct Window: Decodable {
            var usedPercent: Double
            var windowDurationMins: Int?
            var resetsAt: TimeInterval?
        }
        guard let result = try JSONDecoder().decode(Envelope.self, from: payload).result else {
            throw Failure.unavailable
        }
        let legacy = result.rateLimits.flatMap { $0.limitId == nil || $0.limitId == "codex" ? $0 : nil }
        let bucket = result.rateLimitsByLimitId?["codex"] ?? legacy
        guard let window = [bucket?.primary, bucket?.secondary].compactMap({ $0 }).first(where: {
            $0.windowDurationMins == 10_080 && $0.usedPercent.isFinite
        }) else { throw Failure.noWeeklyWindow }
        return Self(remaining: Int((100 - min(100, max(0, window.usedPercent))).rounded(.down)),
                    resetsAt: window.resetsAt.map { Date(timeIntervalSince1970: $0) }, fetchedAt: now)
    }

    static func fetch() async throws -> Self {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Swift.Result { try request() })
            }
        }
    }

    private static func request() throws -> Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let paths = [home.appending(path: ".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
                .map(String.init).filter { $0.hasPrefix("/") }
        guard let executable = paths.map({ URL(fileURLWithPath: $0).appending(path: "codex") })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) })
        else { throw Failure.missingCLI }

        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.currentDirectoryURL = home
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        defer {
            try? writer.close()
            try? reader.close()
            if process.isRunning { process.terminate() }
        }
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)

        let deadline = ProcessInfo.processInfo.systemUptime + 25
        var buffer = Data()

        func send(_ json: String) throws {
            try writer.write(contentsOf: Data((json + "\n").utf8))
        }
        func reply(id: Int) throws -> Data {
            var bytes = [UInt8](repeating: 0, count: 8192)
            while ProcessInfo.processInfo.systemUptime < deadline {
                while let end = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[..<end])
                    buffer.removeSubrange(...end)
                    guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          object["id"] as? Int == id, object["method"] == nil else { continue }
                    if object["error"] != nil { throw Failure.unavailable }
                    return line
                }

                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { break }
                var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&descriptor, 1, Int32(remaining * 1000))
                if ready < 0 && errno == EINTR { continue }
                guard ready > 0 else { break }
                let count = bytes.withUnsafeMutableBytes { Darwin.read(reader.fileDescriptor, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                guard count > 0, buffer.count + count < 1_048_576 else { throw Failure.unavailable }
                buffer.append(contentsOf: bytes.prefix(count))
            }
            throw Failure.timeout
        }

        try send(#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"stripecontrol","title":"StripeControl","version":"1.0"}}}"#)
        _ = try reply(id: 1)
        try send(#"{"method":"initialized","params":{}}"#)
        try send(#"{"id":2,"method":"account/rateLimits/read"}"#)
        return try decode(reply(id: 2))
    }

    enum Failure: LocalizedError {
        case missingCLI, unavailable, noWeeklyWindow, timeout

        var errorDescription: String? {
            switch self {
            case .missingCLI: "Codex CLI was not found"
            case .unavailable: "Check your Codex sign-in and internet connection"
            case .noWeeklyWindow: "Weekly limit unavailable"
            case .timeout: "Codex did not respond"
            }
        }
    }
}
