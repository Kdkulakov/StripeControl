import AppKit
import Combine
import QuartzCore

@MainActor
final class TouchBarController: NSObject, ObservableObject, NSScrubberDataSource, @preconcurrency NSScrubberFlowLayoutDelegate {
    private enum Detail {
        case memory, codex
    }

    private enum NotificationReturn {
        case keepPanel, minimizePanel
    }

    @Published private(set) var isRegistered = false

    var performAction: ((ButtonAction) -> Void)?
    var openEditor: (() -> Void)?

    private let stripID = NSTouchBarItem.Identifier("local.stripecontrol.launcher")
    private let closeID = NSTouchBarItem.Identifier("local.stripecontrol.close")
    private let buttonsID = NSTouchBarItem.Identifier("local.stripecontrol.buttons")
    private let notificationID = NSTouchBarItem.Identifier("local.stripecontrol.notification")
    private let buttonItemID = NSUserInterfaceItemIdentifier("StripeControlButton")
    private let metricItemID = NSUserInterfaceItemIdentifier("StripeControlMetric")
    private let buttonFont = NSFont.systemFont(ofSize: 14, weight: .medium)
    private let notificationColor = ButtonColor(red: 37, green: 91, blue: 206)
    private let itemSpacing: CGFloat = 6
    private var launcher: NSCustomTouchBarItem?
    private var panel: NSTouchBar?
    private var panelVisibility: NSKeyValueObservation?
    private weak var scrubber: NSScrubber?
    private var scrubberWidth: NSLayoutConstraint?
    private weak var notificationButton: TouchBarMarqueeButton?
    private var notificationLink: URL?
    private var notificationReturn: NotificationReturn?
    private var notificationDismissal: Task<Void, Never>?
    private var normalButtons: [BarButton] = []
    private var alertButtons: [BarButton]?
    private var alertMetrics: Set<SystemMetric> = []
    private var buttons: [BarButton] { alertButtons ?? normalButtons }
    private var samplingTask: Task<Void, Never>?
    private var sampledMetrics: Set<SystemMetric> = []
    private var readings: [SystemMetric: MetricReading] = [:]
    private let focusTimer = FocusTimer()
    private let processSampler = SystemMetrics()
    private var detail: Detail?
    private var processes: [SystemMetrics.ProcessMemory]?
    private var detailTask: Task<Void, Never>?
    private var quota: CodexQuota?
    private var quotaError: String?
    private var quotaTask: Task<Void, Never>?
    private var quotaExpiry: Task<Void, Never>?
    private var externalVolume: ExternalVolume?

    func register() {
        guard launcher == nil else { return }
        let item = NSCustomTouchBarItem(identifier: stripID)
        let button = iconButton("rectangle.split.3x1", label: "StripeControl", action: #selector(show))
        button.frame = NSRect(x: 0, y: 0, width: 45, height: 30)
        item.view = button
        guard SCRegisterControlStripItem(item) else { return }
        launcher = item
        isRegistered = true
    }

    func unregister() {
        panelVisibility = nil
        clearNotification()
        closeDetail()
        stopSampling()
        quotaTask?.cancel()
        quotaTask = nil
        alertButtons = nil
        alertMetrics.removeAll()
        if let panel {
            SCDismissTouchBar(panel)
        }
        panel = nil
        scrubber = nil
        scrubberWidth = nil
        guard let launcher else { return }
        SCRemoveControlStripItem(launcher)
        self.launcher = nil
        isRegistered = false
    }

    func refreshAfterWake() {
        focusTimer.finishIfDue()
        hide()
    }

    func refreshLauncher() {
        if let launcher {
            SCRefreshControlStripItem(launcher)
        }
    }

    func updateButtons(_ buttons: [BarButton]) {
        guard normalButtons != buttons else { return }
        normalButtons = buttons
        guard alertButtons == nil else { return }
        reloadItems()
        updateSampling()
    }

    func showAlerts(_ alerts: [MetricAlert]) -> Bool {
        guard launcher != nil, !alerts.isEmpty else { return false }
        clearNotification()
        closeDetail()
        let priority = alerts.map(\.button) + (alertButtons ?? []).filter {
            $0.action.metric.map { alertMetrics.contains($0) } ?? false
        }
        alertMetrics = Set(priority.compactMap(\.action.metric))
        var seen: Set<SystemMetric> = []
        alertButtons = (priority + normalButtons).filter { button in
            guard let metric = button.action.metric else { return false }
            return seen.insert(metric).inserted
        }
        reloadItems()
        show()
        updateSampling()
        for alert in alerts {
            if let metric = alert.button.action.metric { readings[metric] = alert.reading }
        }
        refreshWidgetViews()
        scrubber?.scrollItem(at: 0, to: .leading)
        return panel?.isVisible == true
    }

    func updateExternalVolume(_ volume: ExternalVolume?) {
        guard externalVolume != volume else { return }
        externalVolume = volume
        stopSampling()
        updateSampling()
    }

    func resetFocusTimer() {
        focusTimer.reset()
        updateFocusReading()
    }

    @objc func show() {
        guard let launcher else { return }
        let bar = panel ?? makePanel()
        guard !bar.isVisible else { return }
        SCPresentTouchBar(bar, launcher.identifier)
        refreshLauncher()
        updateSampling()
    }

    func showNotification(_ message: String, link: URL? = nil) {
        let text = message.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard launcher != nil, alertButtons == nil, !text.isEmpty else { return }
        let bar = panel ?? makePanel()
        notificationLink = link.flatMap { $0.isNotificationWebLink ? $0 : nil }
        notificationButton?.configure(text: text, link: notificationLink)
        if notificationReturn == nil {
            notificationReturn = bar.isVisible ? .keepPanel : .minimizePanel
            bar.defaultItemIdentifiers = [notificationID]
        }
        show()
        scheduleNotificationDismissal()
    }

    private func scheduleNotificationDismissal() {
        guard notificationReturn != nil else { return }
        if panel?.isVisible == true {
            notificationButton?.startScrolling()
        }
        notificationDismissal?.cancel()
        notificationDismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.dismissNotification()
        }
    }

    @objc private func dismissNotification() {
        if notificationReturn == .minimizePanel {
            hide()
        } else {
            clearNotification()
        }
    }

    @objc private func openNotificationLink() {
        guard let notificationLink else { return }
        NSWorkspace.shared.open(notificationLink)
    }

    private func clearNotification() {
        guard notificationReturn != nil else { return }
        notificationReturn = nil
        notificationDismissal?.cancel()
        notificationDismissal = nil
        notificationLink = nil
        notificationButton?.stopScrolling()
        panel?.defaultItemIdentifiers = [closeID, buttonsID]
    }

    private func makePanel() -> NSTouchBar {
        let bar = NSTouchBar()

        let closeItem = NSCustomTouchBarItem(identifier: closeID)
        closeItem.visibilityPriority = .high
        closeItem.view = iconButton("xmark", label: "Close StripeControl", action: #selector(hide))

        let buttonsItem = NSCustomTouchBarItem(identifier: buttonsID)
        buttonsItem.view = makeScrubber()

        let notificationItem = NSCustomTouchBarItem(identifier: notificationID)
        notificationItem.visibilityPriority = .high
        notificationItem.view = makeNotificationView()

        bar.templateItems = [closeItem, buttonsItem, notificationItem]
        bar.defaultItemIdentifiers = [closeID, buttonsID]
        panel = bar
        panelVisibility = bar.observe(\.isVisible, options: [.new]) { [weak self] observedBar, _ in
            Task { @MainActor in
                guard let self, self.panel === observedBar else { return }
                self.updateSampling()
                if observedBar.isVisible {
                    self.scheduleNotificationDismissal()
                } else {
                    self.clearNotification()
                    self.endAlertMode()
                    self.closeDetail()
                    self.refreshLauncher()
                }
            }
        }
        return bar
    }

    private func makeNotificationView() -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = notificationColor.background.cgColor
        view.layer?.cornerRadius = 6

        let marquee = TouchBarMarqueeButton(font: buttonFont, color: notificationColor.foreground)
        marquee.target = self
        marquee.action = #selector(openNotificationLink)
        let close = iconButton("xmark", label: "Dismiss Notification", action: #selector(dismissNotification))
        marquee.translatesAutoresizingMaskIntoConstraints = false
        close.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(marquee)
        view.addSubview(close)

        // Prefer the full strip width and let AppKit compress the text when system controls share the bar.
        let width = view.widthAnchor.constraint(equalToConstant: 1085)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            width,
            view.heightAnchor.constraint(equalToConstant: 30),
            marquee.leftAnchor.constraint(equalTo: view.leftAnchor),
            marquee.rightAnchor.constraint(equalTo: close.leftAnchor),
            marquee.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            marquee.topAnchor.constraint(equalTo: view.topAnchor),
            marquee.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            close.rightAnchor.constraint(equalTo: view.rightAnchor),
            close.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 44)
        ])
        notificationButton = marquee
        return view
    }

    @objc func hide() {
        closeDetail()
        stopSampling()
        if let panel, panel.isVisible {
            SCMinimizeTouchBar(panel)
        }
        clearNotification()
        endAlertMode()
        refreshLauncher()
    }

    private func endAlertMode() {
        guard alertButtons != nil else { return }
        alertButtons = nil
        alertMetrics.removeAll()
        reloadItems()
    }

    private func updateSampling() {
        let metrics = panel?.isVisible == true ? Set(buttons.compactMap(\.action.metric)) : []
        guard metrics != sampledMetrics else { return }
        stopSampling()
        guard !metrics.isEmpty else { return }

        sampledMetrics = metrics
        let sampler = SystemMetrics()
        let clock = ContinuousClock()
        let start = clock.now
        let externalVolume = externalVolume
        samplingTask = Task { [weak self] in
            var nextSample = Dictionary(uniqueKeysWithValues: metrics.map { ($0, start) })
            while !Task.isCancelled, let next = nextSample.values.min() {
                do {
                    try await clock.sleep(until: next, tolerance: .milliseconds(100))
                } catch {
                    return
                }
                let now = clock.now
                let due = Set(nextSample.keys.filter { nextSample[$0, default: now] <= now })
                for metric in due {
                    nextSample[metric] = now.advanced(by: metric.interval)
                }
                let values = await sampler.read(due, externalVolume: externalVolume)
                guard !Task.isCancelled, let self else { return }
                self.readings.merge(values) { _, latest in latest }
                if due.contains(.focusTimer) {
                    self.readings[.focusTimer] = self.focusTimer.reading()
                }
                if due.contains(.codex) { self.refreshQuota() }
                self.refreshWidgetViews()
            }
        }
    }

    private func stopSampling() {
        samplingTask?.cancel()
        samplingTask = nil
        sampledMetrics = []
        quotaExpiry?.cancel()
        quotaExpiry = nil
        if !readings.isEmpty {
            readings = [:]
            refreshWidgetViews()
        }
    }

    private func refreshWidgetViews() {
        guard detail == nil, let scrubber else { return }
        for (index, button) in buttons.enumerated() {
            guard let metric = button.action.metric,
                  let item = scrubber.itemViewForItem(at: index) as? MetricItemView else { continue }
            item.updateReading(reading(for: metric))
        }
    }

    private func reading(for metric: SystemMetric) -> MetricReading {
        if metric == .codex, let quota, quota.isCurrent(at: .now) { return quota.reading }
        if metric == .focusTimer { return readings[metric] ?? focusTimer.reading() }
        return readings[metric] ?? .unavailable
    }

    private func refreshQuota() {
        if let quota, quota.isCurrent(at: .now) { scheduleQuotaExpiry(quota) }
        guard quotaTask == nil else { return }
        quotaError = nil
        if detail == .codex { reloadItems() }
        quotaTask = Task { [weak self] in
            let result: Result<CodexQuota, Error>
            do { result = .success(try await CodexQuota.fetch()) }
            catch { result = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            self.quotaTask = nil
            switch result {
            case let .success(value):
                self.quota = value
                if self.panel?.isVisible == true, value.isCurrent(at: .now) {
                    self.scheduleQuotaExpiry(value)
                }
            case let .failure(error):
                self.quota = nil
                self.quotaError = (error as? CodexQuota.Failure)?.errorDescription ?? "Could not load the Codex limit"
            }
            if self.detail == .codex { self.reloadItems() }
            self.refreshWidgetViews()
        }
    }

    private func scheduleQuotaExpiry(_ quota: CodexQuota) {
        quotaExpiry?.cancel()
        let expires = min(quota.fetchedAt.addingTimeInterval(600), quota.resetsAt ?? .distantFuture)
        quotaExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow))) }
            catch { return }
            guard let self, self.panel?.isVisible == true else { return }
            self.refreshWidgetViews()
            self.refreshQuota()
        }
    }

    private func updateFocusReading() {
        readings[.focusTimer] = focusTimer.reading()
        refreshWidgetViews()
    }

    private func showDetail(_ page: Detail) {
        detail = page
        processes = nil
        reloadItems()
        scrubber?.scrollItem(at: 0, to: .leading)
        if page == .memory {
            let sampler = processSampler
            detailTask?.cancel()
            detailTask = Task { [weak self] in
                while !Task.isCancelled {
                    let values = await sampler.topMemoryProcesses()
                    guard !Task.isCancelled, let self else { return }
                    self.processes = values
                    self.reloadItems()
                    do { try await Task.sleep(for: .seconds(2)) }
                    catch { return }
                }
            }
        }
    }

    private func closeDetail() {
        guard detail != nil else { return }
        detail = nil
        detailTask?.cancel()
        detailTask = nil
        reloadItems()
    }

    private var detailRows: [String] {
        switch detail {
        case .memory:
            guard let processes else { return ["Back", "Checking memory usage…"] }
            guard !processes.isEmpty else { return ["Back", "Process data unavailable"] }
            return ["Back"] + processes.map {
                let gb = Double($0.bytes) / 1_000_000_000
                let value = gb.formatted(.number.precision(.fractionLength(2)))
                return "\(value) GB · \($0.name)"
            }
        case .codex:
            var rows = ["Back", "Refresh"]
            if let quota, quota.isCurrent(at: .now) {
                rows.append("\(quota.remaining)% remaining")
                if let date = quota.resetsAt {
                    rows.append("Resets \(date.formatted(date: .abbreviated, time: .shortened))")
                }
            } else {
                rows.append(quotaError ?? (quotaTask == nil ? "Weekly limit unavailable" : "Refreshing…"))
            }
            return rows
        case nil:
            return []
        }
    }

    private func reloadItems() {
        scrubberWidth?.constant = preferredWidth
        scrubber?.reloadData()
    }

    private func makeScrubber() -> NSScrubber {
        let view = NSScrubber(frame: NSRect(x: 0, y: 0, width: preferredWidth, height: 30))
        view.register(BarButtonView.self, forItemIdentifier: buttonItemID)
        view.register(MetricItemView.self, forItemIdentifier: metricItemID)
        view.mode = .free
        view.isContinuous = false
        view.showsAdditionalContentIndicators = true
        view.selectionOverlayStyle = .outlineOverlay

        let layout = NSScrubberFlowLayout()
        layout.itemSpacing = itemSpacing
        view.scrubberLayout = layout
        view.delegate = self
        view.dataSource = self

        let width = view.widthAnchor.constraint(equalToConstant: preferredWidth)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            width,
            view.widthAnchor.constraint(greaterThanOrEqualToConstant: 64),
            view.heightAnchor.constraint(equalToConstant: 30)
        ])
        scrubber = view
        scrubberWidth = width
        return view
    }

    private var preferredWidth: CGFloat {
        let count = max(1, detail == nil ? buttons.count : detailRows.count)
        let width = (0..<count).reduce(CGFloat.zero) { total, index in
            total + itemWidth(at: index)
        }
        return min(900, width + itemSpacing * CGFloat(count - 1))
    }

    private func itemWidth(at index: Int) -> CGFloat {
        if detail != nil {
            let width = (title(at: index) as NSString).size(withAttributes: [.font: buttonFont]).width
            return min(242, max(68, ceil(width) + 22))
        }
        let button = buttons.indices.contains(index) ? buttons[index] : nil
        if let button, let metric = button.action.metric {
            return MetricItemView.width(for: button.title, metric: metric)
        }
        let width = (title(at: index) as NSString).size(withAttributes: [.font: buttonFont]).width
        let iconWidth: CGFloat = button?.icon == nil ? 0 : BarButtonView.iconWidth + BarButtonView.spacing
        return min(165, max(64, ceil(width) + 22 + iconWidth))
    }

    private func iconButton(_ symbol: String, label: String, action: Selector) -> NSButton {
        let button = NSButton(
            image: NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage(),
            target: self,
            action: action
        )
        button.bezelStyle = .rounded
        button.setAccessibilityLabel(label)
        return button
    }

    private func title(at index: Int) -> String {
        if detail != nil {
            let rows = detailRows
            return rows.indices.contains(index) ? rows[index] : ""
        }
        return buttons.indices.contains(index) ? buttons[index].title : "Customize Touch Bar"
    }

    func numberOfItems(for scrubber: NSScrubber) -> Int {
        max(1, detail == nil ? buttons.count : detailRows.count)
    }

    func scrubber(_ scrubber: NSScrubber, viewForItemAt index: Int) -> NSScrubberItemView {
        let button = detail == nil && buttons.indices.contains(index) ? buttons[index] : nil
        if let button, let metric = button.action.metric {
            let item = scrubber.makeItem(withIdentifier: metricItemID, owner: nil) as! MetricItemView
            item.configure(title: button.title, metric: metric, icon: button.icon, color: button.color,
                           showsAlert: alertMetrics.contains(metric))
            item.updateReading(reading(for: metric))
            return item
        }

        let item = scrubber.makeItem(withIdentifier: buttonItemID, owner: nil) as! BarButtonView
        item.configure(
            title: title(at: index),
            icon: button?.icon,
            color: button?.color ?? .graphite,
            font: buttonFont
        )
        return item
    }

    func scrubber(_ scrubber: NSScrubber, layout: NSScrubberFlowLayout, sizeForItemAt index: Int) -> NSSize {
        NSSize(width: itemWidth(at: index), height: 30)
    }

    func scrubber(_ scrubber: NSScrubber, didSelectItemAt index: Int) {
        scrubber.selectedIndex = -1
        if let detail {
            if index == 0 { closeDetail() }
            else if detail == .codex && index == 1 { refreshQuota() }
            return
        }
        if buttons.isEmpty {
            hide()
            openEditor?()
        } else if buttons.indices.contains(index) {
            let action = buttons[index].action
            switch action.metric {
            case .memory: showDetail(.memory)
            case .codex: showDetail(.codex)
            case .focusTimer:
                focusTimer.toggle()
                updateFocusReading()
            case .externalDisk:
                guard let externalVolume else {
                    hide()
                    openEditor?()
                    return
                }
                Task { [weak self] in
                    guard let self,
                          let reading = await processSampler.read([.externalDisk], externalVolume: externalVolume)[.externalDisk],
                          self.externalVolume == externalVolume else { return }
                    readings[.externalDisk] = reading
                    refreshWidgetViews()
                    if let url = reading.openedURL { NSWorkspace.shared.open(url) }
                }
            case nil: performAction?(action)
            default: break
            }
        }
    }
}

@MainActor
private final class TouchBarMarqueeButton: NSButton {
    private let viewport = NSView()
    private let label = NSTextField(labelWithString: "")
    private let linkLabel = NSTextField(labelWithString: "")
    private let linkIcon = NSImageView()
    private let scrollAnimationKey = "marquee"
    private var linkAddress: (full: String, host: String, width: CGFloat)?
    private var isScrolling = false
    private var scrollDistance: CGFloat = 0

    init(font: NSFont, color: NSColor) {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        viewport.wantsLayer = true
        viewport.layer?.masksToBounds = true
        label.wantsLayer = true
        label.font = font
        label.textColor = color
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityElement(false)
        linkLabel.font = .systemFont(ofSize: font.pointSize, weight: .semibold)
        linkLabel.textColor = color
        linkLabel.maximumNumberOfLines = 1
        linkLabel.lineBreakMode = .byTruncatingHead
        linkLabel.setAccessibilityElement(false)
        linkIcon.image = NSImage(systemSymbolName: "arrow.up.right", accessibilityDescription: nil)
        linkIcon.contentTintColor = color
        viewport.addSubview(label)
        addSubview(viewport)
        addSubview(linkLabel)
        addSubview(linkIcon)
    }

    required init?(coder: NSCoder) {
        fatalError("TouchBarMarqueeButton is created programmatically.")
    }

    func configure(text: String, link: URL?) {
        stopScrolling()
        label.stringValue = text
        if let link, let host = link.host {
            let address = link.notificationDisplayAddress
            linkLabel.stringValue = address
            linkAddress = (address, host, ceil(linkLabel.intrinsicContentSize.width))
        } else {
            linkAddress = nil
            linkLabel.stringValue = ""
        }
        isEnabled = linkAddress != nil
        linkLabel.isHidden = linkAddress == nil
        linkIcon.isHidden = linkLabel.isHidden
        toolTip = linkAddress?.full
        setAccessibilityLabel(linkAddress.map { "\(text). Link \($0.full)" } ?? text)
        setAccessibilityHelp(isEnabled ? "Open link in browser" : nil)
        needsLayout = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    func startScrolling() {
        isScrolling = true
        needsLayout = true
    }

    func stopScrolling() {
        isScrolling = false
        scrollDistance = 0
        label.layer?.removeAnimation(forKey: scrollAnimationKey)
    }

    override func layout() {
        super.layout()
        let padding: CGFloat = 10
        let iconSize: CGFloat = 14
        let trailingInset = linkIcon.isHidden ? padding : 2 * padding + iconSize
        let contentWidth = max(0, bounds.width - padding - trailingInset)
        var linkWidth: CGFloat = 0
        if let linkAddress {
            let maximumLinkWidth = floor(contentWidth / 2)
            let visibleAddress = linkAddress.width <= maximumLinkWidth ? linkAddress.full : linkAddress.host
            if linkLabel.stringValue != visibleAddress { linkLabel.stringValue = visibleAddress }
            let size = linkLabel.intrinsicContentSize
            let width = min(ceil(size.width), maximumLinkWidth)
            linkLabel.frame = NSRect(x: padding + contentWidth - width, y: floor((bounds.height - size.height) / 2),
                                     width: width, height: size.height)
            linkWidth = width + padding
        }
        viewport.frame = NSRect(x: padding, y: 0, width: max(0, contentWidth - linkWidth), height: bounds.height)
        linkIcon.frame = NSRect(x: bounds.width - padding - iconSize, y: (bounds.height - iconSize) / 2,
                                width: iconSize, height: iconSize)

        let size = label.intrinsicContentSize
        let width = viewport.bounds.width
        let canScroll = isScrolling && width > 0 && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let distance = canScroll ? max(0, ceil(size.width) - width) : 0
        label.frame = NSRect(
            x: 0,
            y: floor((bounds.height - size.height) / 2),
            width: min(ceil(size.width), width + distance),
            height: size.height
        )

        guard distance != scrollDistance else { return }
        scrollDistance = distance
        label.layer?.removeAnimation(forKey: scrollAnimationKey)
        guard distance > 0 else { return }

        let animation = CABasicAnimation(keyPath: "transform.translation.x")
        animation.fromValue = 0
        animation.toValue = -distance
        animation.duration = Double(distance) / 100
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        label.layer?.add(animation, forKey: scrollAnimationKey)
    }
}

@MainActor
private final class BarButtonView: NSScrubberItemView {
    static let iconWidth: CGFloat = 14
    static let spacing: CGFloat = 6

    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        iconView.imageScaling = .scaleProportionallyDown
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let content = NSStackView(views: [iconView, label])
        content.orientation = .horizontal
        content.alignment = .centerY
        content.spacing = Self.spacing
        content.detachesHiddenViews = true
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: Self.iconWidth),
            iconView.heightAnchor.constraint(equalToConstant: Self.iconWidth),
            content.centerXAnchor.constraint(equalTo: centerXAnchor),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
            content.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 10),
            content.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("BarButtonView is created by the programmatic scrubber.")
    }

    func configure(title: String, icon: ButtonIcon?, color: ButtonColor, font: NSFont) {
        setAccessibilityLabel(title)
        label.stringValue = title
        label.font = font
        label.textColor = color.foreground
        let symbolStyle = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            .applying(.init(paletteColors: [color.foreground]))
        iconView.image = icon.flatMap { NSImage(systemSymbolName: $0.rawValue, accessibilityDescription: nil) }?
            .withSymbolConfiguration(symbolStyle)
        iconView.image?.isTemplate = false
        iconView.isHidden = iconView.image == nil
        layer?.backgroundColor = color.background.cgColor
    }
}
