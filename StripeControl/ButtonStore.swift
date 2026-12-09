import Combine
import Foundation
import OSLog

struct KeyShortcut: Codable, Equatable {
    var keyCode: UInt16
    var modifiers: UInt64
    var label: String
}

struct ApplicationReference: Codable, Equatable, Identifiable {
    var bundleID: String
    var name: String
    var id: String { bundleID }
}

struct WorkSet: Codable, Equatable {
    var folder: URL?
    var applications: [ApplicationReference] = []
}

enum ButtonAction: Codable, Equatable {
    case openApplication(bundleID: String, name: String)
    case shortcut(KeyShortcut)
    case widget(SystemMetric)
    case workSet(WorkSet)

    var metric: SystemMetric? {
        if case let .widget(metric) = self { return metric }
        return nil
    }

    var summary: String {
        switch self {
        case let .openApplication(_, name): "Open “\(name)”"
        case let .shortcut(shortcut): shortcut.label
        case let .widget(metric): "Widget · \(metric.title)"
        case .workSet: "Work Set"
        }
    }

    var symbol: String {
        switch self {
        case .openApplication: "app"
        case .shortcut: "command"
        case let .widget(metric): metric.symbol
        case .workSet: "square.stack"
        }
    }
}

struct BarButton: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var action: ButtonAction
    var color: ButtonColor?
    var icon: ButtonIcon?
    var pinned: Bool?
}

struct ApplicationProfile: Codable, Equatable, Identifiable {
    var application: ApplicationReference
    var buttons: [BarButton] = []
    var id: String { application.id }
}

struct PanelLayout: Codable, Equatable {
    var version = 1
    var buttons: [BarButton] = []
    var defaultWidgetsAdded: Bool?
    var expandedWidgetsAdded: Bool?
    var profiles: [ApplicationProfile]?
    var externalVolume: ExternalVolume?

    func buttons(in profileID: String?) -> [BarButton] {
        guard let profileID else { return buttons }
        return profiles?.first { $0.id == profileID }?.buttons ?? []
    }

    func visibleButtons(for bundleID: String?) -> [BarButton] {
        guard let bundleID, let profile = profiles?.first(where: { $0.id == bundleID }) else { return buttons }
        return profile.buttons + buttons.filter { $0.pinned == true }
    }
}

@MainActor
final class ButtonStore: ObservableObject {
    @Published private(set) var layout = PanelLayout()
    @Published private(set) var loadError: String?

    var buttons: [BarButton] { layout.buttons }
    var profiles: [ApplicationProfile] { layout.profiles ?? [] }
    let fileURL: URL
    private let logger = Logger(subsystem: "local.stripecontrol", category: "layout")

    init(fileURL: URL) {
        self.fileURL = fileURL
        reload()
    }

    func reload() {
        do {
            var configuration = try readConfiguration()
            let profiles = configuration.profiles ?? []
            let allButtons = configuration.buttons + profiles.flatMap(\.buttons)
            guard configuration.version == 1,
                  Set(profiles.map(\.id)).count == profiles.count,
                  Set(allButtons.map(\.id)).count == allButtons.count,
                  allButtons.allSatisfy({ !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            else { throw ConfigurationError.unreadable }

            let beforeMigration = configuration
            if configuration.externalVolume == nil {
                // Earlier builds used a Russian title for the default external disk widget.
                let names = Set(allButtons.filter { $0.action.metric == .externalDisk }.map(\.title))
                    .subtracting([SystemMetric.externalDisk.title, "Внешний диск"])
                if !names.isEmpty {
                    configuration.externalVolume = ExternalVolume.mounted().first { names.contains($0.name) }
                }
            }
            if configuration.defaultWidgetsAdded != true {
                let present = Set(configuration.buttons.compactMap(\.action.metric))
                let originalWidgets: [SystemMetric] = [.cpu, .memory, .battery, .disk]
                let missing = originalWidgets.filter { !present.contains($0) }
                configuration.buttons += missing.map { BarButton(title: $0.title, action: .widget($0)) }
                configuration.defaultWidgetsAdded = true
            }
            if configuration.expandedWidgetsAdded != true {
                let present = Set(configuration.buttons.compactMap(\.action.metric))
                let newWidgets: [SystemMetric] = [.codex, .externalDisk, .focusTimer, .network]
                configuration.buttons += newWidgets.filter { !present.contains($0) }
                    .map { BarButton(title: $0.title, action: .widget($0)) }
                for metric in [SystemMetric.cpu, .memory] {
                    if let index = configuration.buttons.firstIndex(where: { $0.action.metric == metric }) {
                        configuration.buttons[index].pinned = true
                    }
                }
                configuration.expandedWidgetsAdded = true
            }
            if configuration != beforeMigration {
                do {
                    try writeConfiguration(configuration)
                } catch {
                    logger.error("Could not persist default widgets: \(error.localizedDescription)")
                }
            }

            layout = configuration
            loadError = nil
        } catch {
            layout = PanelLayout()
            loadError = "Could not read the layout. Restore or move buttons.json, then reload."
        }
    }

    private func readConfiguration() throws -> PanelLayout {
        do {
            let data = try Data(contentsOf: fileURL)
            return try JSONDecoder().decode(PanelLayout.self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return PanelLayout(buttons: [
                BarButton(title: "Finder", action: .openApplication(bundleID: "com.apple.finder", name: "Finder")),
                BarButton(title: "TextEdit", action: .openApplication(bundleID: "com.apple.TextEdit", name: "TextEdit"))
            ])
        }
    }

    func save(_ button: BarButton, in profileID: String? = nil) throws {
        try editButtons(in: profileID) { updated in
            if let index = updated.firstIndex(where: { $0.id == button.id }) {
                updated[index] = button
            } else {
                updated.append(button)
            }
        }
    }

    func remove(_ id: BarButton.ID, in profileID: String? = nil) throws {
        try editButtons(in: profileID) { $0.removeAll { $0.id == id } }
    }

    func move(_ id: BarButton.ID, by offset: Int, in profileID: String? = nil) throws {
        try editButtons(in: profileID) { buttons in
            guard let index = buttons.firstIndex(where: { $0.id == id }),
                  buttons.indices.contains(index + offset) else { return }
            buttons.insert(buttons.remove(at: index), at: index + offset)
        }
    }

    func addProfile(_ application: ApplicationReference) throws {
        guard !profiles.contains(where: { $0.id == application.id }) else { return }
        var updated = layout
        updated.profiles = profiles + [ApplicationProfile(application: application)]
        try commit(updated)
    }

    func removeProfile(_ id: String) throws {
        var updated = layout
        updated.profiles = profiles.filter { $0.id != id }
        try commit(updated)
    }

    func selectExternalVolume(_ volume: ExternalVolume) throws {
        var updated = layout
        updated.externalVolume = volume
        try commit(updated)
    }

    private func editButtons(in profileID: String?, _ change: (inout [BarButton]) -> Void) throws {
        var updated = layout
        if let profileID {
            guard let index = profiles.firstIndex(where: { $0.id == profileID }) else {
                throw ConfigurationError.unreadable
            }
            var profiles = profiles
            change(&profiles[index].buttons)
            updated.profiles = profiles
        } else {
            change(&updated.buttons)
        }
        try commit(updated)
    }

    private func commit(_ updated: PanelLayout) throws {
        guard loadError == nil else { throw ConfigurationError.unreadable }
        try writeConfiguration(updated)
        layout = updated
    }

    private func writeConfiguration(_ configuration: PanelLayout) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(configuration)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }

    private enum ConfigurationError: LocalizedError {
        case unreadable

        var errorDescription: String? {
            "Could not load the Touch Bar layout."
        }
    }
}
