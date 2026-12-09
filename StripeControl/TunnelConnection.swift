import AppKit
import Darwin
import Security
import SwiftUI

@MainActor
final class TunnelConnection: ObservableObject {
    enum State: Equatable {
        case stopped, starting, connected, waiting, stopping, failed(String)

        var isActive: Bool {
            switch self {
            case .starting, .connected, .waiting, .stopping: true
            case .stopped, .failed: false
            }
        }

        var description: String {
            switch self {
            case .stopped: "Stopped"
            case .starting: "Connecting…"
            case .connected: "Connected"
            case .waiting: "Waiting for OpenAI"
            case .stopping: "Stopping…"
            case .failed: "Connection Failed"
            }
        }
    }

    @Published private(set) var state: State = .stopped
    @Published private(set) var savedID = UserDefaults.standard.string(forKey: "chatGPTTunnelID") ?? ""
    @Published private(set) var hasSavedKey = false

    private let receiver: NotificationReceiver
    private var process: Process?
    private var startTask: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var attempt: UUID?
    private var startedReceiver = false

    init(receiver: NotificationReceiver) {
        self.receiver = receiver
    }

    func refreshKeyStatus() {
        let id = savedID
        guard !id.isEmpty else { return }
        Task { [weak self] in
            let exists = await Task.detached { TunnelKeychain.contains(id) }.value
            guard let self, self.savedID == id else { return }
            self.hasSavedKey = exists
        }
    }

    func startIfEnabled() {
        if UserDefaults.standard.bool(forKey: "startsChatGPTTunnel") {
            connect(id: savedID, enteredKey: "")
        }
    }

    @discardableResult
    func connect(id: String, enteredKey: String) -> Bool {
        guard !state.isActive else { return false }
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.range(of: #"^tunnel_(?:[a-z0-9]{4}_)?[a-z0-9]{32}$"#, options: .regularExpression) != nil else {
            state = .failed("Enter the full Tunnel ID from the OpenAI Platform.")
            return false
        }

        let key = enteredKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let launch = UUID()
        attempt = launch
        state = .starting
        startTask = Task { [weak self] in
            do {
                let credential = try await Task.detached {
                    if !key.isEmpty {
                        try TunnelKeychain.save(key, for: id)
                        return key
                    }
                    return try TunnelKeychain.load(id)
                }.value
                guard let self, self.attempt == launch else { return }
                self.savedID = id
                self.hasSavedKey = true
                UserDefaults.standard.set(id, forKey: "chatGPTTunnelID")
                try await self.startReceiver()
                guard self.attempt == launch else { return }
                try self.startProcess(id: id, key: credential)
                self.startTask = nil
            } catch {
                guard let self, self.attempt == launch else { return }
                self.startTask = nil
                self.attempt = nil
                self.releaseReceiver()
                self.state = .failed(error.localizedDescription)
            }
        }
        return true
    }

    func forgetKey() {
        guard !state.isActive, !savedID.isEmpty else { return }
        let id = savedID
        state = .stopping
        Task { [weak self] in
            do {
                try await Task.detached { try TunnelKeychain.delete(id) }.value
                self?.hasSavedKey = false
                UserDefaults.standard.set(false, forKey: "startsChatGPTTunnel")
                self?.state = .stopped
            } catch {
                self?.state = .failed(error.localizedDescription)
            }
        }
    }

    func stop() {
        attempt = nil
        startTask?.cancel()
        startTask = nil
        monitor?.cancel()
        monitor = nil
        guard let process else {
            releaseReceiver()
            if state.isActive { state = .stopped }
            return
        }
        guard state != .stopping else { return }
        state = .stopping
        if process.isRunning { process.terminate() }
        stopTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) }
            catch { return }
            if let self, self.process === process, process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    func shutdown() async {
        stop()
        let deadline = ContinuousClock.now + .seconds(4)
        while process != nil && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(80))
        }
    }

    private func startReceiver() async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while case .stopping = receiver.state, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        if !receiver.state.isReceiving {
            receiver.start()
            startedReceiver = true
        }
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            switch receiver.state {
            case .listening: return
            case .failed: throw ConnectionError.receiver(receiver.state.description)
            default: try await Task.sleep(for: .milliseconds(100))
            }
        }
        throw ConnectionError.receiver("The StripeControl notification receiver could not start.")
    }

    private func releaseReceiver() {
        if startedReceiver && !UserDefaults.standard.bool(forKey: "receivesMCPNotifications") { receiver.stop() }
        startedReceiver = false
    }

    private func startProcess(id: String, key: String) throws {
        let executable = Bundle.main.bundleURL.appending(path: "Contents/Helpers/tunnel-client")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw ConnectionError.missingClient }

        let folder = FileManager.default.temporaryDirectory.appending(path: "StripeControl-tunnel-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let profile = folder.appending(path: "tunnel.json")
        let healthFile = folder.appending(path: "health-url")
        let config: [String: Any] = [
            "config_version": 1,
            "control_plane": ["tunnel_id": id, "api_key": "env:CONTROL_PLANE_API_KEY"],
            "health": ["listen_addr": "127.0.0.1:0", "url_file": healthFile.path],
            "mcp": [
                "server_urls": [["channel": "main", "url": NotificationReceiver.endpoint]],
                "oauth_discovery": "disabled",
                "extra_headers": [NotificationReceiver.tokenHeader: "file:\(receiver.tokenFile.path)"],
            ],
        ]

        let child = Process()
        child.executableURL = executable
        child.arguments = ["run", "--config", profile.path]
        child.environment = ["CONTROL_PLANE_API_KEY": key, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        child.currentDirectoryURL = folder
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [weak self] child in
            try? FileManager.default.removeItem(at: folder)
            Task { @MainActor [weak self] in self?.didExit(child) }
        }
        do {
            // tunnel-client reads the profile as YAML, where JSON's escaped slash is invalid.
            try JSONSerialization.data(withJSONObject: config, options: .withoutEscapingSlashes)
                .write(to: profile, options: .atomic)
            try child.run()
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        process = child
        monitor = Task { [weak self] in
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let initialDeadline = ContinuousClock.now + .seconds(15)
            while !Task.isCancelled {
                let ready = await Self.isReady(healthFile, session: session)
                guard !Task.isCancelled, let self, self.process === child else { return }
                if ready { self.state = .connected }
                else if self.state == .connected || ContinuousClock.now >= initialDeadline { self.state = .waiting }
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
    }

    private func didExit(_ child: Process) {
        guard process === child else { return }
        process = nil
        attempt = nil
        stopTask?.cancel()
        stopTask = nil
        monitor?.cancel()
        monitor = nil
        releaseReceiver()
        if state == .stopping {
            state = .stopped
        } else {
            state = .failed("The tunnel client exited with code \(child.terminationStatus). Check the Tunnel ID and OpenAI key permissions.")
        }
    }

    private nonisolated static func isReady(_ healthFile: URL, session: URLSession) async -> Bool {
        guard let contents = try? String(contentsOf: healthFile, encoding: .utf8),
              var url = URLComponents(string: contents.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "http", url.host == "127.0.0.1", url.port != nil else { return false }
        url.path = "/readyz"
        guard let endpoint = url.url else { return false }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        request.httpMethod = "GET"
        let response = try? await session.data(for: request).1 as? HTTPURLResponse
        return response?.statusCode == 200
    }

    private enum ConnectionError: LocalizedError {
        case receiver(String), missingClient

        var errorDescription: String? {
            switch self {
            case let .receiver(message): message
            case .missingClient: "This build is missing the tunnel client. Reinstall StripeControl."
            }
        }
    }
}

private enum TunnelKeychain {
    static func contains(_ id: String) -> Bool {
        SecItemCopyMatching(query(id) as CFDictionary, nil) == errSecSuccess
    }

    static func load(_ id: String) throws -> String {
        var attributes = query(id)
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty else {
            throw KeyError(status: status)
        }
        return key
    }

    static func save(_ key: String, for id: String) throws {
        let query = query(id)
        let secret = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(query as CFDictionary, secret as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(secret) { _, value in value } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeyError(status: status) }
    }

    static func delete(_ id: String) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeyError(status: status) }
    }

    private static func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "local.stripecontrol") + ".tunnel",
         kSecAttrAccount as String: id]
    }

    private struct KeyError: LocalizedError {
        let status: OSStatus

        var errorDescription: String? {
            status == errSecItemNotFound ? "Enter the OpenAI key for this tunnel." :
                "Could not access the key in Keychain (code \(status))."
        }
    }
}

struct TunnelSettingsView: View {
    @ObservedObject var connection: TunnelConnection
    @ObservedObject var receiver: NotificationReceiver
    @AppStorage("startsChatGPTTunnel") private var autoConnect = false
    @AppStorage("receivesMCPNotifications") private var localReceiverEnabled = false
    @State private var tunnelID = ""
    @State private var key = ""
    @State private var confirmForget = false

    var body: some View {
        Form {
            Section("OpenAI Tunnel") {
                TextField("Tunnel ID", text: $tunnelID, prompt: Text("tunnel_…"))
                    .disabled(connection.state.isActive)
                SecureField("OpenAI Key", text: $key, prompt: Text(usesSavedKey ? "Saved Key" : "Key for the tunnel client"))
                    .disabled(connection.state.isActive)
                Link("Open OpenAI Tunnel Settings", destination: URL(string: "https://platform.openai.com/settings/organization/tunnels")!)
                Toggle("Connect the Tunnel at Launch", isOn: $autoConnect)
                    .disabled(!connection.hasSavedKey)
                LabeledContent("Status", value: connection.state.description)
                if case let .failed(message) = connection.state {
                    Text(message).foregroundStyle(.red)
                } else if connection.state == .waiting {
                    Text("Check your internet connection, Tunnel ID and OpenAI key permissions.")
                        .foregroundStyle(.secondary)
                }
            }

            Section("Local Notification Receiver") {
                LabeledContent("Address", value: NotificationReceiver.endpoint)
                LabeledContent("Status", value: receiver.state.description)
                Toggle("Run the Receiver Independently", isOn: $localReceiverEnabled)
                    .disabled(connection.state.isActive)
                    .onChange(of: localReceiverEnabled) { _, enabled in
                        if enabled { receiver.start() }
                        else { receiver.stop() }
                    }
                if localReceiverEnabled && receiver.state.isReceiving {
                    Button("Show Local Token File") {
                        NSWorkspace.shared.activateFileViewerSelecting([receiver.tokenFile])
                    }
                }
            }

            HStack {
                if connection.hasSavedKey && !connection.state.isActive {
                    Button("Delete Saved Key…") { confirmForget = true }
                }
                Spacer()
                if connection.state.isActive {
                    Button("Stop Tunnel", action: connection.stop)
                        .disabled(connection.state == .stopping)
                } else {
                    Button("Connect", action: connect)
                        .keyboardShortcut(.defaultAction)
                        .disabled(tunnelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (key.isEmpty && !usesSavedKey))
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 410)
        .onAppear {
            tunnelID = connection.savedID
            connection.refreshKeyStatus()
        }
        .onDisappear { key = "" }
        .confirmationDialog("Delete the saved key?", isPresented: $confirmForget) {
            Button("Delete Key", role: .destructive, action: connection.forgetKey)
        }
    }

    private var usesSavedKey: Bool {
        connection.hasSavedKey && tunnelID.trimmingCharacters(in: .whitespacesAndNewlines) == connection.savedID
    }

    private func connect() {
        if connection.connect(id: tunnelID, enteredKey: key) { key = "" }
    }
}
