import AppKit
import CoreGraphics

@MainActor
final class ActionRunner {
    enum Failure: LocalizedError {
        case missingApplication(String)
        case accessibility
        case missingTarget
        case keyboardEvent
        case missingWorkSetItems([String])

        var errorDescription: String? {
            switch self {
            case let .missingApplication(name):
                "Could not find “\(name)”. Choose an application in the StripeControl editor."
            case .accessibility:
                "Allow StripeControl in System Settings → Privacy & Security → Accessibility, then tap the button again."
            case .missingTarget:
                "Switch to the app that should receive the keyboard shortcut."
            case .keyboardEvent:
                "Could not send the keyboard shortcut."
            case let .missingWorkSetItems(names):
                "Could not open \(names.joined(separator: ", "))."
            }
        }
    }

    var reportFailure: ((Error) -> Void)?
    private var requestedAccess = false

    func run(_ action: ButtonAction) {
        do {
            switch action {
            case let .openApplication(bundleID, name):
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                    throw Failure.missingApplication(name)
                }
                NSWorkspace.shared.openApplication(at: url, configuration: .init()) { [weak self] _, error in
                    guard let error else { return }
                    Task { @MainActor in self?.reportFailure?(error) }
                }
            case let .shortcut(shortcut):
                try send(shortcut)
            case .widget:
                return
            case let .workSet(set):
                Task { await openWorkSet(set) }
            }
        } catch {
            reportFailure?(error)
        }
    }

    private func openWorkSet(_ set: WorkSet) async {
        let workspace = NSWorkspace.shared
        var missing: [String] = []
        if let folder = set.folder {
            let exists = (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            if !exists || !workspace.open(folder) {
                missing.append(folder.lastPathComponent)
            }
        }
        for app in set.applications {
            guard let url = workspace.urlForApplication(withBundleIdentifier: app.bundleID) else {
                missing.append(app.name)
                continue
            }
            do {
                _ = try await workspace.openApplication(at: url, configuration: .init())
            } catch {
                missing.append(app.name)
            }
        }
        if !missing.isEmpty { reportFailure?(Failure.missingWorkSetItems(missing)) }
    }

    private func send(_ shortcut: KeyShortcut) throws {
        guard let target = NSWorkspace.shared.frontmostApplication,
              target.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            throw Failure.missingTarget
        }
        if !CGPreflightPostEventAccess() && !requestedAccess {
            requestedAccess = true
            _ = CGRequestPostEventAccess()
        }
        guard CGPreflightPostEventAccess() else { throw Failure.accessibility }
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: shortcut.keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: shortcut.keyCode, keyDown: false)
        else { throw Failure.keyboardEvent }

        let supported: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
        let flags = CGEventFlags(rawValue: shortcut.modifiers).intersection(supported)
        down.flags = flags
        up.flags = flags
        down.postToPid(target.processIdentifier)
        up.postToPid(target.processIdentifier)
    }
}
