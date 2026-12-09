import AppKit
import SwiftUI

struct ReceivedNotification: Codable, Identifiable, Sendable {
    let id: String
    let text: String
    let url: URL?
    let receivedAt: Date

    var bannerText: String {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = message.prefix(240)
        return preview.endIndex == message.endIndex ? message : String(preview) + "…"
    }
}

extension URL {
    var isNotificationWebLink: Bool {
        guard let scheme = scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host, !host.isEmpty else { return false }
        return true
    }

    var notificationDisplayAddress: String {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: true) else {
            return host ?? ""
        }
        // Keep user information out of the display so the destination host is clear.
        components.user = nil
        components.password = nil
        return components.url?.absoluteString ?? host ?? ""
    }
}

@MainActor
final class NotificationInbox: ObservableObject {
    enum Delivery: Sendable {
        case saved, duplicate, conflict
    }

    @Published private(set) var notifications: [ReceivedNotification] = []
    @Published private(set) var loadError: String?

    private let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func reload() {
        do {
            notifications = try read()
            loadError = nil
        } catch {
            loadError = "Could not read notifications. \(error.localizedDescription)"
        }
    }

    func save(_ notification: ReceivedNotification) throws -> Delivery {
        var saved = try read()
        if let existing = saved.first(where: { $0.id == notification.id }) {
            return existing.text == notification.text && existing.url == notification.url ? .duplicate : .conflict
        }

        saved.insert(notification, at: 0)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(saved).write(to: fileURL, options: .atomic)
        notifications = saved
        loadError = nil
        return .saved
    }

    private func read() throws -> [ReceivedNotification] {
        do {
            return try JSONDecoder().decode([ReceivedNotification].self, from: Data(contentsOf: fileURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }
}

struct NotificationInboxView: View {
    @ObservedObject var inbox: NotificationInbox
    @State private var selectedID: ReceivedNotification.ID?

    var body: some View {
        Group {
            if let error = inbox.loadError {
                ContentUnavailableView(error, systemImage: "exclamationmark.triangle")
            } else if inbox.notifications.isEmpty {
                ContentUnavailableView("No Notifications Yet", systemImage: "bell")
            } else {
                HSplitView {
                    List(inbox.notifications, selection: $selectedID) { notification in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(notification.text).lineLimit(2)
                            Text(notification.receivedAt, format: .dateTime.day().month().hour().minute())
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                        .tag(notification.id)
                    }
                    .frame(minWidth: 180, idealWidth: 220)

                    if let notification = inbox.notifications.first(where: { $0.id == selectedID }) ?? inbox.notifications.first {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                Text(notification.text).textSelection(.enabled)
                                if let url = notification.url, url.isNotificationWebLink {
                                    Link(destination: url) {
                                        Text(verbatim: url.notificationDisplayAddress)
                                            .multilineTextAlignment(.leading)
                                    }
                                    .accessibilityHint("Open in Browser")
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                        }
                        .id(notification.id)
                        .frame(minWidth: 290)
                    }
                }
            }
        }
        .frame(minWidth: 500, minHeight: 300)
        .onChange(of: inbox.notifications.first?.id, initial: true) { _, newestID in
            if selectedID == nil { selectedID = newestID }
        }
    }
}
