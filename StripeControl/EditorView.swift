import AppKit
import Carbon.HIToolbox
import CoreGraphics
import SwiftUI
import UniformTypeIdentifiers

struct EditorView: View {
    @ObservedObject var store: ButtonStore
    @ObservedObject var touchBar: TouchBarController
    @State private var selection: BarButton.ID?
    @State private var presentedEditor: ButtonEditor?
    @State private var saveError: String?
    @State private var profileID: String?
    @State private var choosingProfileApplication = false
    @State private var confirmingProfileRemoval = false

    private var activeButtons: [BarButton] { store.layout.buttons(in: profileID) }

    private var selectedIndex: Int? {
        activeButtons.firstIndex { $0.id == selection }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if let problem = store.loadError {
                VStack(spacing: 12) {
                    Text(problem).multilineTextAlignment(.center)
                    HStack {
                        Button("Show File") {
                            NSWorkspace.shared.activateFileViewerSelecting([store.fileURL])
                        }
                        Button("Reload", action: store.reload)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                profileControls
                HStack {
                    Label(store.layout.externalVolume?.name ?? "External Disk", systemImage: "externaldrive")
                        .lineLimit(1)
                    Spacer()
                    Button("Choose Disk…", action: chooseExternalVolume)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                Divider()
                buttonList
                Divider()
                controls
            }
        }
        .frame(minWidth: 480, minHeight: 340)
        .sheet(item: $presentedEditor) { editor in
            ButtonEditorView(original: editor.button, allowsPinning: editor.profileID == nil) { button in
                try store.save(button, in: editor.profileID)
                selection = button.id
            }
        }
        .fileImporter(isPresented: $choosingProfileApplication, allowedContentTypes: [.applicationBundle], onCompletion: addProfile)
        .fileDialogDefaultDirectory(applicationsDirectory)
        .alert("Could Not Save Changes", isPresented: .init(
            get: { saveError != nil },
            set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
        .confirmationDialog("Delete this app profile?", isPresented: $confirmingProfileRemoval) {
            Button("Delete Profile", role: .destructive, action: removeProfile)
        }
        .onChange(of: profileID) { _, _ in selection = nil }
    }

    private var profileControls: some View {
        HStack {
            Picker("Profile", selection: $profileID) {
                Text("Shared Layout").tag(nil as String?)
                ForEach(store.profiles) { profile in
                    Text(profile.application.name).tag(Optional(profile.id))
                }
            }
            Button("Add Profile…") { choosingProfileApplication = true }
            if profileID != nil {
                Button { confirmingProfileRemoval = true } label: {
                    Label("Delete Profile", systemImage: "trash")
                }
                .labelStyle(.iconOnly)
                .help("Delete Profile")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Touch Bar Layout")
                .font(.title2.weight(.semibold))
            Label(
                touchBar.isRegistered ? "Tap the StripeControl button on the Touch Bar to open your layout."
                    : "System-wide Touch Bar integration is unavailable.",
                systemImage: touchBar.isRegistered ? "rectangle.split.3x1" : "exclamationmark.triangle"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    @ViewBuilder
    private var buttonList: some View {
        if activeButtons.isEmpty {
            ContentUnavailableView {
                Label("The layout is empty", systemImage: "rectangle.split.3x1")
            } actions: {
                Button("Add Item", action: add)
            }
        } else {
            List(selection: $selection) {
                ForEach(activeButtons) { button in
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text(button.title)
                                    .fontWeight(.medium)
                                    .lineLimit(1)
                                if profileID == nil && button.pinned == true {
                                    Image(systemName: "pin.fill")
                                        .font(.caption2)
                                        .accessibilityLabel("Pinned")
                                }
                            }
                            Text(button.action.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    } icon: {
                        Image(systemName: button.icon?.rawValue ?? button.action.symbol)
                            .foregroundStyle(button.color.map { Color(nsColor: $0.foreground) } ?? .primary)
                            .frame(width: 26, height: 26)
                            .background(
                                button.color.map { Color(nsColor: $0.background) } ?? .clear,
                                in: RoundedRectangle(cornerRadius: 5)
                            )
                    }
                    .padding(.vertical, 4)
                    .tag(button.id)
                }
            }
            .listStyle(.inset)
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Group {
                Button(action: add) {
                    Label("Add Item", systemImage: "plus")
                }
                .help("Add a button or widget")
                Button(action: remove) {
                    Label("Remove Selected Item", systemImage: "minus")
                }
                .help("Remove Selected Item")
                .disabled(selection == nil)
                Button { move(by: -1) } label: {
                    Label("Move Up", systemImage: "chevron.up")
                }
                .help("Move Up")
                .disabled((selectedIndex ?? 0) == 0)
                Button { move(by: 1) } label: {
                    Label("Move Down", systemImage: "chevron.down")
                }
                .help("Move Down")
                .disabled((selectedIndex ?? activeButtons.count) >= activeButtons.count - 1)
            }
            .labelStyle(.iconOnly)
            Spacer()
            Button("Edit…", action: edit)
                .disabled(selectedIndex == nil)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private func add() {
        presentedEditor = ButtonEditor(button: nil, profileID: profileID)
    }

    private func edit() {
        guard let selectedIndex else { return }
        presentedEditor = ButtonEditor(button: activeButtons[selectedIndex], profileID: profileID)
    }

    private func remove() {
        guard let selection else { return }
        do {
            try store.remove(selection, in: profileID)
            self.selection = nil
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func move(by offset: Int) {
        guard let selection else { return }
        do {
            try store.move(selection, by: offset, in: profileID)
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func addProfile(_ result: Result<URL, Error>) {
        do {
            let app = try applicationReference(at: result.get())
            try store.addProfile(app)
            profileID = app.id
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func chooseExternalVolume() {
        let panel = NSOpenPanel()
        panel.title = "Choose a connected external disk"
        panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let volume = ExternalVolume.mounted().first(where: { $0.path == url.standardizedFileURL.path }) else {
            saveError = "Under Locations, select the external disk itself."
            return
        }
        do {
            try store.selectExternalVolume(volume)
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func removeProfile() {
        guard let profileID else { return }
        do {
            try store.removeProfile(profileID)
            self.profileID = nil
        } catch {
            saveError = error.localizedDescription
        }
    }

    private struct ButtonEditor: Identifiable {
        let id = UUID()
        var button: BarButton?
        var profileID: String?
    }
}

private struct ButtonEditorView: View {
    private enum Kind: String, CaseIterable {
        case application = "Open Application"
        case shortcut = "Keyboard Shortcut"
        case widget = "System Widget"
        case workSet = "Work Set"
    }

    private let original: BarButton?
    private let onSave: (BarButton) throws -> Void
    private let allowsPinning: Bool
    @Environment(\.dismiss) private var dismiss
    @StateObject private var recorder = ShortcutRecorder()
    @State private var title = ""
    @State private var kind: Kind = .application
    @State private var application: ButtonAction?
    @State private var shortcut: KeyShortcut?
    @State private var metric: SystemMetric = .cpu
    @State private var icon: ButtonIcon?
    @State private var color: ButtonColor?
    @State private var error: String?
    @State private var choosingApplications = false
    @State private var workSet = WorkSet()
    @State private var pinned = false

    init(original: BarButton?, allowsPinning: Bool, onSave: @escaping (BarButton) throws -> Void) {
        self.original = original
        self.allowsPinning = allowsPinning
        self.onSave = onSave
        _title = State(initialValue: original?.title ?? "")
        _icon = State(initialValue: original?.icon)
        _color = State(initialValue: original?.color)
        _pinned = State(initialValue: original?.pinned == true)
        switch original?.action {
        case .openApplication:
            _application = State(initialValue: original?.action)
        case let .shortcut(value):
            _kind = State(initialValue: .shortcut)
            _shortcut = State(initialValue: value)
        case let .widget(metric):
            _kind = State(initialValue: .widget)
            _metric = State(initialValue: metric)
        case let .workSet(set):
            _kind = State(initialValue: .workSet)
            _workSet = State(initialValue: set)
        case nil:
            break
        }
    }

    private var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var chosenAction: ButtonAction? {
        switch kind {
        case .application: application
        case .shortcut: shortcut.map(ButtonAction.shortcut)
        case .widget: .widget(metric)
        case .workSet: workSet.folder != nil || !workSet.applications.isEmpty ? .workSet(workSet) : nil
        }
    }

    private var resolvedTitle: String {
        trimmedTitle.isEmpty && kind == .widget ? metric.title : trimmedTitle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(original == nil ? "Add to Touch Bar" : "Edit Item")
                .font(.headline)

            Form {
                TextField("Label", text: $title, prompt: Text(kind == .widget ? metric.title : "Shown on the Touch Bar"))
                Picker("Type", selection: $kind) {
                    ForEach(Kind.allCases, id: \.self) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }

                switch kind {
                case .application:
                    LabeledContent("Application") {
                        Button(application?.summary ?? "Choose Application…") {
                            choosingApplications = true
                        }
                        .buttonStyle(.bordered)
                    }
                case .shortcut:
                    LabeledContent("Shortcut") {
                        HStack {
                            if let shortcut {
                                Text(shortcut.label).monospaced()
                            }
                            Button(recorder.isRecording ? "Cancel Recording" : "Record…", action: record)
                        }
                    }
                    if recorder.isRecording {
                        Text("Press a keyboard shortcut. Press Esc to cancel.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                case .widget:
                    Picker("Metric", selection: $metric) {
                        ForEach(SystemMetric.allCases, id: \.self) { metric in
                            Label(metric.title, systemImage: metric.symbol).tag(metric)
                        }
                    }
                case .workSet:
                    LabeledContent("Folder") {
                        Button(workSet.folder?.lastPathComponent ?? "Choose…", action: chooseFolder)
                        if workSet.folder != nil {
                            Button("Remove Folder") { workSet.folder = nil }
                        }
                    }
                    LabeledContent("Applications") {
                        VStack(alignment: .leading, spacing: 5) {
                            if !workSet.applications.isEmpty {
                                ScrollView {
                                    VStack(alignment: .leading) {
                                        ForEach(workSet.applications) { app in
                                            HStack {
                                                Text(app.name).lineLimit(1)
                                                Button {
                                                    workSet.applications.removeAll { $0.id == app.id }
                                                } label: {
                                                    Label("Remove \(app.name)", systemImage: "minus.circle")
                                                        .labelStyle(.iconOnly)
                                                }
                                                .buttonStyle(.borderless)
                                            }
                                        }
                                    }
                                }
                                .frame(height: min(100, CGFloat(workSet.applications.count) * 24))
                            }
                            Button("Add…") { choosingApplications = true }
                        }
                    }
                }

                Picker("Icon", selection: $icon) {
                    Text("No Icon").tag(nil as ButtonIcon?)
                    ForEach(ButtonIcon.allCases, id: \.self) { icon in
                        Label(icon.title, systemImage: icon.rawValue).tag(Optional(icon))
                    }
                }
                LabeledContent("Color") {
                    ColorPicker("Item Color", selection: colorSelection, supportsOpacity: false)
                        .labelsHidden()
                    if color != nil {
                        Button("Reset Color") { color = nil }
                    }
                }
                LabeledContent("Preview") {
                    preview
                }
                if allowsPinning {
                    Toggle("Pin in All Profiles", isOn: $pinned)
                }
            }
            .formStyle(.columns)

            if let error {
                Text(error).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(resolvedTitle.isEmpty || chosenAction == nil || recorder.isRecording)
            }
        }
        .padding(22)
        .frame(width: 440)
        .fileImporter(
            isPresented: $choosingApplications,
            allowedContentTypes: [.applicationBundle],
            allowsMultipleSelection: kind == .workSet,
            onCompletion: chooseApplications
        )
        .fileDialogDefaultDirectory(applicationsDirectory)
        .onChange(of: kind) { _, _ in recorder.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            recorder.cancel()
        }
        .onDisappear { recorder.cancel() }
    }

    private var colorSelection: Binding<Color> {
        Binding(
            get: { Color(nsColor: (color ?? .graphite).background) },
            set: { color = ButtonColor(color: NSColor($0)) }
        )
    }

    @ViewBuilder
    private var preview: some View {
        if kind == .widget {
            MetricPreview(title: resolvedTitle, metric: metric, icon: icon, color: color)
                .frame(width: MetricItemView.width(for: resolvedTitle, metric: metric), height: 30)
        } else {
            buttonPreview
        }
    }

    private var buttonPreview: some View {
        let palette = color ?? .graphite
        return HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon.rawValue)
            }
            Text(resolvedTitle.isEmpty ? "Button" : resolvedTitle)
                .lineLimit(1)
        }
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(Color(nsColor: palette.foreground))
        .padding(.horizontal, 11)
        .frame(height: 30)
        .background(Color(nsColor: palette.background), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }

    private func chooseApplications(_ result: Result<[URL], Error>) {
        do {
            let apps = try result.get().map(applicationReference)
            if kind == .application, let app = apps.first {
                application = .openApplication(bundleID: app.bundleID, name: app.name)
                if trimmedTitle.isEmpty { title = app.name }
            } else if kind == .workSet {
                for app in apps where !workSet.applications.contains(where: { $0.id == app.id }) {
                    workSet.applications.append(app)
                }
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder for the work set"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        workSet.folder = url
        if trimmedTitle.isEmpty { title = url.lastPathComponent }
    }

    private func record() {
        if recorder.isRecording {
            recorder.cancel()
        } else {
            recorder.start { value in
                shortcut = value
                if trimmedTitle.isEmpty { title = value.label }
            }
        }
    }

    private func save() {
        guard let chosenAction else { return }
        let button = BarButton(id: original?.id ?? UUID(), title: resolvedTitle, action: chosenAction,
                               color: color, icon: icon, pinned: allowsPinning && pinned)
        do {
            try onSave(button)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private let applicationsDirectory = URL(fileURLWithPath: "/Applications", isDirectory: true)

private func applicationReference(at url: URL) throws -> ApplicationReference {
    let hasAccess = url.startAccessingSecurityScopedResource()
    defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
    guard let bundleID = Bundle(url: url)?.bundleIdentifier else {
        throw ApplicationSelectionError.invalidBundle(url.lastPathComponent)
    }
    return ApplicationReference(bundleID: bundleID, name: FileManager.default.displayName(atPath: url.path))
}

private enum ApplicationSelectionError: LocalizedError {
    case invalidBundle(String)

    var errorDescription: String? {
        switch self {
        case let .invalidBundle(name): "Could not read the bundle identifier for “\(name)”."
        }
    }
}

private struct MetricPreview: NSViewRepresentable {
    var title: String
    var metric: SystemMetric
    var icon: ButtonIcon?
    var color: ButtonColor?

    func makeNSView(context: Context) -> MetricItemView {
        MetricItemView(frame: .zero)
    }

    func updateNSView(_ view: MetricItemView, context: Context) {
        view.configure(title: title, metric: metric, icon: icon, color: color)
        view.updateReading(.unavailable)
    }
}

@MainActor
private final class ShortcutRecorder: ObservableObject {
    @Published private(set) var isRecording = false
    private var monitor: Any?

    func start(onRecord: @escaping (KeyShortcut) -> Void) {
        guard monitor == nil, let window = NSApp.keyWindow else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard let self, let window, event.window === window else { return event }
            guard !event.isARepeat else { return nil }
            self.cancel()
            if event.keyCode != UInt16(kVK_Escape) || !event.modifierFlags.intersection(Self.captureModifiers).isEmpty {
                onRecord(Self.shortcut(for: event))
            }
            return nil
        }
        isRecording = monitor != nil
    }

    func cancel() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        isRecording = false
    }

    private static let modifiers: [(NSEvent.ModifierFlags, CGEventFlags, String)] = [
        (.control, .maskControl, "⌃"), (.option, .maskAlternate, "⌥"),
        (.shift, .maskShift, "⇧"), (.command, .maskCommand, "⌘")
    ]
    private static let captureModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
    private static let namedKeys: [Int: String] = [
        kVK_Return: "↩", kVK_Tab: "⇥", kVK_Space: "Space", kVK_Delete: "⌫", kVK_Escape: "⎋",
        kVK_ForwardDelete: "⌦", kVK_LeftArrow: "←", kVK_RightArrow: "→",
        kVK_DownArrow: "↓", kVK_UpArrow: "↑", kVK_Home: "Home", kVK_End: "End",
        kVK_PageUp: "Page Up", kVK_PageDown: "Page Down", kVK_ANSI_KeypadEnter: "⌅"
    ]

    private static func shortcut(for event: NSEvent) -> KeyShortcut {
        var flags: CGEventFlags = []
        var prefix = ""
        for (modifier, flag, symbol) in modifiers where event.modifierFlags.contains(modifier) {
            flags.insert(flag)
            prefix += symbol
        }

        let characters = event.charactersIgnoringModifiers ?? ""
        let key: String
        if let name = namedKeys[Int(event.keyCode)] {
            key = name
        } else if let scalar = characters.unicodeScalars.first, (0xF704...0xF726).contains(scalar.value) {
            key = "F\(scalar.value - 0xF704 + 1)"
        } else if characters.isEmpty {
            key = "Key \(event.keyCode)"
        } else {
            key = characters.uppercased()
        }
        return KeyShortcut(keyCode: event.keyCode, modifiers: flags.rawValue, label: prefix + key)
    }
}
