import Combine
import Foundation
import HTTPTypes
import Hummingbird
import MCP
import OSLog

@MainActor
final class NotificationReceiver: ObservableObject {
    enum State {
        case stopped, starting, listening, stopping, failed(String)

        var description: String {
            switch self {
            case .stopped: "The notification receiver is off."
            case .starting: "Starting the notification receiver."
            case .listening: "StripeControl is receiving notifications on this Mac."
            case .stopping: "Stopping the notification receiver."
            case let .failed(message): "Could not start the notification receiver. \(message)"
            }
        }

        var isReceiving: Bool {
            switch self {
            case .starting, .listening: true
            case .stopped, .stopping, .failed: false
            }
        }
    }

    nonisolated private static let host = "127.0.0.1"
    nonisolated private static let port = 18762
    nonisolated static let endpoint = "http://\(host):\(port)/mcp"
    nonisolated static let tokenHeader = "X-StripeControl-Token"
    nonisolated private static let serverName = "StripeControl"
    nonisolated private static let serverVersion = "1.0.0"
    nonisolated private static let discoveryProtocol = "2026-07-28"

    private typealias DeliverNotification = @Sendable (ReceivedNotification) async throws -> NotificationInbox.Delivery

    @Published private(set) var state: State = .stopped
    let tokenFile: URL
    var present: ((ReceivedNotification) -> Void)?

    private let inbox: NotificationInbox
    private var task: Task<Void, Never>?
    private let logger = Logger(subsystem: "local.stripecontrol", category: "mcp")

    init(supportDirectory: URL, inbox: NotificationInbox) {
        self.inbox = inbox
        tokenFile = supportDirectory.appending(path: "MCP", directoryHint: .isDirectory).appending(path: "token")
    }

    func start() {
        guard task == nil else { return }
        let token: String
        do {
            token = try loadOrCreateToken()
        } catch {
            state = .failed(error.localizedDescription)
            return
        }

        state = .starting
        task = Task { [weak self] in
            do {
                try await Self.listen(token: token, onReady: { [weak self] in
                    await self?.didStart()
                }, onNotification: { [weak self] notification in
                    guard let self else { throw CancellationError() }
                    return try await self.accept(notification)
                })
                self?.state = .stopped
            } catch {
                self?.state = Task.isCancelled ? .stopped : .failed(error.localizedDescription)
            }
            self?.task = nil
        }
    }

    func stop() {
        guard let task else { return }
        state = .stopping
        task.cancel()
    }

    private func didStart() {
        guard case .starting = state else { return }
        state = .listening
        logger.notice("MCP receiver listening at \(Self.endpoint, privacy: .public)")
    }

    private func accept(_ notification: ReceivedNotification) throws -> NotificationInbox.Delivery {
        guard case .listening = state else { throw CancellationError() }
        let delivery = try inbox.save(notification)
        if case .saved = delivery { present?(notification) }
        return delivery
    }

    private func loadOrCreateToken() throws -> String {
        let manager = FileManager.default
        let directory = tokenFile.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        do {
            let token = try String(contentsOf: tokenFile, encoding: .utf8)
            guard token.utf8.count == 64, token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw ReceiverError.invalidTokenFile
            }
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenFile.path)
            return token
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            let token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
            do {
                try Data(token.utf8).write(to: tokenFile, options: .withoutOverwriting)
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                return try loadOrCreateToken()
            }
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenFile.path)
            return token
        }
    }

    private nonisolated static func listen(
        token: String,
        onReady: @escaping @Sendable () async -> Void,
        onNotification: @escaping DeliverNotification
    ) async throws {
        let tokenField = HTTPField.Name(tokenHeader)!
        let router = Router()
        let handle: @Sendable (Hummingbird.Request, BasicRequestContext) async throws -> Hummingbird.Response = { request, _ in
            guard let presented = request.headers[tokenField], matches(presented, token: token) else {
                return .init(status: .unauthorized)
            }
            guard request.method == .post else { return .init(status: .methodNotAllowed, headers: [.allow: "POST"]) }

            var request = request
            let body = try await request.collectBody(upTo: 64 * 1024)
            var headers: [String: String] = [:]
            headers["Host"] = request.head.authority
            for name in ["Accept", "Content-Type", "Origin", "MCP-Protocol-Version", "Mcp-Method", "Mcp-Name"] {
                headers[name] = request.headers[HTTPField.Name(name)!]
            }
            let incoming = MCP.HTTPRequest(method: "POST", headers: headers, body: Data(body.readableBytesView), path: "/mcp")
            return try await respond(to: incoming, deliver: onNotification)
        }
        router.post("/mcp", use: handle)
        router.get("/mcp", use: handle)
        router.delete("/mcp", use: handle)
        let app = Application(router: router, configuration: .init(address: .hostname(host, port: port))) { _ in
            await onReady()
        }
        try await app.run()
    }

    private struct DiscoveryRequest: Decodable {
        let jsonrpc: String
        let id: Value?
        let method: String
        let params: [String: Value]?

        var protocolVersion: String? {
            params?["_meta"]?.objectValue?["io.modelcontextprotocol/protocolVersion"]?.stringValue
        }
    }

    private nonisolated static func respond(to request: MCP.HTTPRequest, deliver: @escaping DeliverNotification) async throws -> Hummingbird.Response {
        let envelope = request.body.flatMap { try? JSONDecoder().decode(DiscoveryRequest.self, from: $0) }
        let headerVersion = request.header("MCP-Protocol-Version")
        if headerVersion == discoveryProtocol || envelope?.protocolVersion == discoveryProtocol || envelope?.method == "server/discover" {
            return try await respondToDiscoveryProtocol(request, envelope: envelope, deliver: deliver)
        }

        // A transport per request keeps independent clients with identical IDs isolated.
        let transport = StatelessHTTPServerTransport()
        let server = Server(name: serverName, version: serverVersion, capabilities: .init(tools: .init()))
        await server.withMethodHandler(ListTools.self) { _ in .init(tools: [notificationTool]) }
        await server.withMethodHandler(CallTool.self) { params in
            guard params.name == notificationTool.name else { throw MCPError.invalidParams("Unknown tool") }
            return await receiveNotification(params.arguments, deliver: deliver)
        }
        try await server.start(transport: transport)
        let response = await transport.handleRequest(request)
        await server.stop()
        return httpResponse(response)
    }

    private nonisolated static func httpResponse(_ response: MCP.HTTPResponse) -> Hummingbird.Response {
        let headers = HTTPFields(response.headers.compactMap { key, value in
            HTTPField.Name(key).map { HTTPField(name: $0, value: value) }
        })
        let body = response.bodyData.map { ResponseBody(byteBuffer: ByteBuffer(bytes: $0)) } ?? .init()
        return .init(status: .init(code: response.statusCode), headers: headers, body: body)
    }

    private nonisolated static func respondToDiscoveryProtocol(
        _ request: MCP.HTTPRequest, envelope: DiscoveryRequest?, deliver: DeliverNotification
    ) async throws -> Hummingbird.Response {
        let context = HTTPValidationContext(httpMethod: "POST")
        let validation = StandardValidationPipeline(validators: [
            OriginValidator.localhost(), AcceptHeaderValidator(mode: .jsonOnly), ContentTypeValidator(),
        ])
        if let failure = validation.validate(request, context: context) { return httpResponse(failure) }

        guard let envelope, envelope.jsonrpc == "2.0", let id = envelope.id,
              id.stringValue != nil || id.intValue != nil else {
            return try rpcError(400, id: .null, code: -32600, message: "Invalid JSON-RPC request")
        }

        let headerVersion = request.header("MCP-Protocol-Version")
        // Some tunnel clients omit routing mirrors. Reject conflicts when both values arrive.
        if let headerVersion, let bodyVersion = envelope.protocolVersion, headerVersion != bodyVersion {
            return try rpcError(400, id: id, code: -32020, message: "Protocol version does not match the request metadata")
        }
        if let requested = headerVersion ?? envelope.protocolVersion, requested != discoveryProtocol {
            let supported = [Value.string(discoveryProtocol)] + Version.supported.sorted(by: >).map(Value.string)
            return try rpcError(400, id: id, code: -32022, message: "Unsupported protocol version", data: .object([
                "supported": .array(supported), "requested": .string(requested),
            ]))
        }
        if let method = request.header("Mcp-Method"), method != envelope.method {
            return try rpcError(400, id: id, code: -32020, message: "Mcp-Method does not match the request body")
        }

        var result: [String: Value]
        switch envelope.method {
        case "server/discover":
            result = ["supportedVersions": [.string(discoveryProtocol)], "capabilities": ["tools": [:]],
                      "ttlMs": 0, "cacheScope": "private"]
        case "tools/list":
            result = try Value(ListTools.Result(tools: [notificationTool])).objectValue ?? [:]
            result["ttlMs"] = 0
            result["cacheScope"] = "private"
        case "tools/call":
            let name = envelope.params?["name"]?.stringValue
            if let headerName = request.header("Mcp-Name"), decodeMirroredName(headerName) != name {
                return try rpcError(400, id: id, code: -32020, message: "Mcp-Name does not match the request body")
            }
            guard name == notificationTool.name else {
                return try rpcError(400, id: id, code: -32602, message: "Unknown tool")
            }
            result = try Value(await receiveNotification(envelope.params?["arguments"]?.objectValue, deliver: deliver)).objectValue ?? [:]
        default:
            return try rpcError(404, id: id, code: -32601, message: "Method not found")
        }

        result["resultType"] = "complete"
        result["_meta"] = ["io.modelcontextprotocol/serverInfo": ["name": .string(serverName), "version": .string(serverVersion)]]
        return try rpcResponse(200, id: id, field: "result", value: .object(result))
    }

    private nonisolated static func decodeMirroredName(_ header: String) -> String? {
        guard header.hasPrefix("=?base64?"), header.hasSuffix("?=") else { return header }
        return Data(base64Encoded: String(header.dropFirst(9).dropLast(2))).flatMap { String(data: $0, encoding: .utf8) }
    }

    private nonisolated static func rpcError(
        _ status: Int, id: Value, code: Int, message: String, data: Value? = nil
    ) throws -> Hummingbird.Response {
        var error: [String: Value] = ["code": .int(code), "message": .string(message)]
        error["data"] = data
        return try rpcResponse(status, id: id, field: "error", value: .object(error))
    }

    private nonisolated static func rpcResponse(_ status: Int, id: Value, field: String, value: Value) throws -> Hummingbird.Response {
        let payload = try JSONEncoder().encode(Value.object(["jsonrpc": "2.0", "id": id, field: value]))
        return .init(status: .init(code: status), headers: [.contentType: "application/json", .cacheControl: "no-store"],
                     body: ResponseBody(byteBuffer: ByteBuffer(bytes: payload)))
    }

    private nonisolated static func receiveNotification(
        _ arguments: [String: Value]?, deliver: DeliverNotification
    ) async -> CallTool.Result {
        do {
            let notification = try decodeNotification(arguments ?? [:])
            switch try await deliver(notification) {
            case .saved: return toolResult("Notification saved in StripeControl.")
            case .duplicate: return toolResult("Notification was already saved in StripeControl.")
            case .conflict: return toolResult("This ID already belongs to different content. Use a new ID.", error: true)
            }
        } catch let error as ReceiverError {
            return toolResult(error.localizedDescription, error: true)
        } catch {
            return toolResult("StripeControl could not save the notification. Try again with the same ID.", error: true)
        }
    }

    private nonisolated static func matches(_ presented: String, token: String) -> Bool {
        guard presented.utf8.count == token.utf8.count else { return false }
        return zip(presented.utf8, token.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private nonisolated static let notificationTool = Tool(
        name: "send_notification",
        title: "Send to StripeControl",
        description: "Save text and an optional link in StripeControl and show a notification on the Mac Touch Bar. Reuse the same id and content when retrying.",
        inputSchema: .object([
            "type": "object",
            "required": ["id", "text"],
            "properties": .object([
                "id": .object(["type": "string", "minLength": 1, "maxLength": 128, "description": "Stable delivery ID, for example daily-exercise-2026-12-08."]),
                "text": .object(["type": "string", "minLength": 1, "maxLength": 10_000, "description": "Notification or exercise text."]),
                "url": .object(["type": "string", "format": "uri", "maxLength": 4096, "description": "Optional HTTP or HTTPS link to open when the notification is tapped."]),
            ]),
        ]),
        annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false)
    )

    private nonisolated static func decodeNotification(_ arguments: [String: Value]) throws -> ReceivedNotification {
        guard let id = arguments["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty, id.count <= 128 else { throw ReceiverError.invalidID }
        guard let text = arguments["text"]?.stringValue, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.count <= 10_000 else { throw ReceiverError.invalidText }

        var url: URL?
        if let supplied = arguments["url"] {
            guard let value = supplied.stringValue, value.count <= 4096, let link = URL(string: value),
                  link.isNotificationWebLink else { throw ReceiverError.invalidURL }
            url = link
        }
        return .init(id: id, text: text, url: url, receivedAt: .now)
    }

    private nonisolated static func toolResult(_ message: String, error: Bool = false) -> CallTool.Result {
        .init(content: [.text(text: message, annotations: nil, _meta: nil)], isError: error)
    }

    private enum ReceiverError: LocalizedError {
        case invalidTokenFile, invalidID, invalidText, invalidURL

        var errorDescription: String? {
            switch self {
            case .invalidTokenFile: "The MCP token file is invalid. Restore or move it, then turn on the notification receiver again."
            case .invalidID: "The id must be a nonempty string of at most 128 characters."
            case .invalidText: "The text must be a nonempty string of at most 10,000 characters."
            case .invalidURL: "The optional url must be an absolute HTTP or HTTPS link."
            }
        }
    }
}
