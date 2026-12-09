import AppKit
import QuartzCore

@MainActor
final class MetricItemView: NSScrubberItemView {
    private static let titleFont = NSFont.systemFont(ofSize: 9, weight: .semibold)
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
    private static let ringSize: CGFloat = 23
    private static let spacing: CGFloat = 7
    private static let inset: CGFloat = 8

    private let titleLabel = NSTextField(labelWithString: "")
    private let valueLabel = NSTextField(labelWithString: "")
    private let ring = MetricRingView()
    private let iconView = NSImageView()
    private let chart = MetricChartView()
    private var title = ""
    private var metric: SystemMetric = .cpu
    private var icon: ButtonIcon?
    private var color: ButtonColor?
    private var memoryLevel: MemoryUsageLevel?
    private var showsAlert = false

    static func width(for title: String, metric: SystemMetric) -> CGFloat {
        let titleWidth = (title.uppercased() as NSString).size(withAttributes: [.font: titleFont]).width
        let valueWidth = (metric.valueWidthSample as NSString).size(withAttributes: [.font: valueFont]).width
        let ringWidth = metric == .network ? 0 : ringSize + spacing
        let chartWidth: CGFloat = metric.hasGraph ? 48 : 0
        return min(208, ceil(max(titleWidth, valueWidth)) + ringWidth + chartWidth + 2 * inset + 2)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.borderWidth = 0.5

        titleLabel.font = Self.titleFont
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        valueLabel.font = Self.valueFont
        valueLabel.maximumNumberOfLines = 1
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let labels = NSStackView(views: [titleLabel, valueLabel])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 0

        let content = NSStackView(views: [ring, labels, chart])
        content.orientation = .horizontal
        content.alignment = .centerY
        content.spacing = Self.spacing
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        ring.addSubview(iconView)
        NSLayoutConstraint.activate([
            ring.widthAnchor.constraint(equalToConstant: Self.ringSize),
            ring.heightAnchor.constraint(equalToConstant: Self.ringSize),
            chart.widthAnchor.constraint(equalToConstant: 41),
            chart.heightAnchor.constraint(equalToConstant: 18),
            iconView.widthAnchor.constraint(equalToConstant: 11),
            iconView.heightAnchor.constraint(equalToConstant: 11),
            iconView.centerXAnchor.constraint(equalTo: ring.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: ring.centerYAnchor),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            content.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Self.inset)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("MetricItemView is created by the programmatic scrubber.")
    }

    func configure(title: String, metric: SystemMetric, icon: ButtonIcon?, color: ButtonColor?, showsAlert: Bool = false) {
        self.title = title
        self.metric = metric
        self.icon = icon
        self.color = color
        self.showsAlert = showsAlert
        ring.isHidden = metric == .network
        chart.isHidden = !metric.hasGraph
        memoryLevel = nil
        titleLabel.stringValue = title.uppercased()
        updateAppearance()
    }

    private func updateAppearance() {
        let accent = showsAlert
            ? ButtonColor(red: 255, green: 110, blue: 119).background
            : memoryLevel?.accent ?? metric.accent
        let emphasized = showsAlert || memoryLevel != nil
        let customColor = emphasized ? nil : color
        let base = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 1)
        let tint: CGFloat = emphasized ? 0.24 : 0.12
        let background = customColor?.background
            ?? base.blended(withFraction: tint, of: accent) ?? ButtonColor.graphite.background
        let foreground = customColor?.foreground ?? .white
        let ringColor = customColor == nil ? accent : foreground.blended(withFraction: 0.52, of: accent) ?? foreground
        layer?.removeAnimation(forKey: "criticalMemory")
        layer?.backgroundColor = background.cgColor
        layer?.borderColor = ringColor.withAlphaComponent(emphasized ? 0.7 : 0.4).cgColor
        ring.configure(track: foreground.withAlphaComponent(0.23), progress: ringColor)
        chart.primaryColor = ringColor
        chart.secondaryColor = foreground.withAlphaComponent(0.75)
        chart.needsDisplay = true
        titleLabel.textColor = foreground.withAlphaComponent(0.78)
        valueLabel.textColor = foreground

        let iconStyle = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
            .applying(.init(paletteColors: [foreground]))
        iconView.image = icon.flatMap { NSImage(systemSymbolName: $0.rawValue, accessibilityDescription: nil) }?
            .withSymbolConfiguration(iconStyle)
        iconView.image?.isTemplate = false

        if memoryLevel == .critical, let bright = base.blended(withFraction: 0.55, of: accent) {
            let pulse = CAKeyframeAnimation(keyPath: "backgroundColor")
            pulse.values = [bright.cgColor, background.cgColor]
            pulse.keyTimes = [0, 0.5, 1]
            pulse.calculationMode = .discrete
            pulse.duration = 1
            pulse.repeatCount = .infinity
            layer?.add(pulse, forKey: "criticalMemory")
        }
    }

    func updateReading(_ reading: MetricReading) {
        let level = metric == .memory ? reading.fraction.map(MemoryUsageLevel.init(fraction:)) : nil
        if memoryLevel != level {
            memoryLevel = level
            updateAppearance()
        }
        let text = reading.displayValue
        if valueLabel.stringValue != text { valueLabel.stringValue = text }
        ring.fraction = reading.fraction
        chart.history = reading.history
        let charging = reading.isCharging ? ", charging" : ""
        let warning = showsAlert ? "Alert, " : ""
        setAccessibilityLabel("\(warning)\(title), \(reading.value)\(charging)")
    }
}

@MainActor
private final class MetricChartView: NSView {
    var primaryColor = NSColor.white
    var secondaryColor = NSColor.white
    var history: MetricHistory? {
        didSet { if history != oldValue { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let area = bounds.insetBy(dx: 1, dy: 2)
        let grid = NSBezierPath()
        for fraction in [0.0, 0.5, 1.0] {
            let y = area.minY + area.height * fraction
            grid.move(to: NSPoint(x: area.minX, y: y))
            grid.line(to: NSPoint(x: area.maxX, y: y))
        }
        primaryColor.withAlphaComponent(0.2).setStroke()
        grid.lineWidth = 0.5
        grid.stroke()
        guard let history else { return }
        let maximum = history.ceiling ?? max(1, history.primary.max() ?? 0, history.secondary.max() ?? 0)
        stroke(history.primary, in: area, color: primaryColor, maximum: maximum)
        stroke(history.secondary, in: area, color: secondaryColor, maximum: maximum)
    }

    private func stroke(_ values: [Double], in area: NSRect, color: NSColor, maximum: Double) {
        guard values.count > 1 else { return }
        let path = NSBezierPath()
        path.lineWidth = 1.25
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        for (index, value) in values.enumerated() {
            let x = area.maxX - area.width * Double(values.count - 1 - index) / 59
            let y = area.minY + area.height * (value / maximum)
            let point = NSPoint(x: x, y: y)
            if index == 0 { path.move(to: point) } else { path.line(to: point) }
        }
        color.setStroke()
        path.stroke()
    }
}

private extension MemoryUsageLevel {
    var accent: NSColor {
        let color: ButtonColor
        switch self {
        case .low: color = ButtonColor(red: 98, green: 224, blue: 145)
        case .moderate: color = ButtonColor(red: 250, green: 216, blue: 96)
        case .high: color = ButtonColor(red: 255, green: 167, blue: 81)
        case .veryHigh, .critical: color = ButtonColor(red: 255, green: 110, blue: 119)
        }
        return color.background
    }
}

@MainActor
private final class MetricRingView: NSView {
    private var track = NSColor.clear
    private var progress = NSColor.clear
    var fraction: Double? {
        didSet {
            if fraction != oldValue { needsDisplay = true }
        }
    }

    func configure(track: NSColor, progress: NSColor) {
        self.track = track
        self.progress = progress
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let lineWidth: CGFloat = 2.5
        let circle = bounds.insetBy(dx: lineWidth / 2 + 0.5, dy: lineWidth / 2 + 0.5)
        let trackPath = NSBezierPath(ovalIn: circle)
        trackPath.lineWidth = lineWidth
        track.setStroke()
        trackPath.stroke()

        guard let fraction, fraction > 0 else { return }
        progress.setStroke()
        if fraction >= 1 {
            trackPath.stroke()
        } else {
            let path = NSBezierPath()
            path.appendArc(
                withCenter: NSPoint(x: circle.midX, y: circle.midY),
                radius: circle.width / 2,
                startAngle: 90,
                endAngle: 90 - 360 * CGFloat(fraction),
                clockwise: true
            )
            path.lineWidth = lineWidth
            path.lineCapStyle = .round
            path.stroke()
        }
    }
}

private extension SystemMetric {
    var accent: NSColor {
        let color: ButtonColor
        switch self {
        case .cpu: color = ButtonColor(red: 108, green: 185, blue: 255)
        case .memory: color = ButtonColor(red: 190, green: 157, blue: 255)
        case .battery: color = ButtonColor(red: 112, green: 230, blue: 157)
        case .disk: color = ButtonColor(red: 255, green: 192, blue: 110)
        case .externalDisk: color = ButtonColor(red: 106, green: 224, blue: 211)
        case .focusTimer: color = ButtonColor(red: 255, green: 158, blue: 163)
        case .network: color = ButtonColor(red: 98, green: 217, blue: 210)
        case .codex: color = ButtonColor(red: 170, green: 168, blue: 255)
        }
        return color.background
    }
}
