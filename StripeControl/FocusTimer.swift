import AppKit

@MainActor
final class FocusTimer {
    nonisolated static let duration: TimeInterval = 25 * 60
    private let duration: TimeInterval
    private let onFinish: () -> Void
    private var deadline: Date?
    private var remaining: TimeInterval
    private var hasFinished = false
    private var completion: Task<Void, Never>?

    init(duration: TimeInterval = FocusTimer.duration, onFinish: @escaping () -> Void = { NSSound.beep() }) {
        self.duration = duration
        self.remaining = duration
        self.onFinish = onFinish
    }

    func toggle(now: Date = .now) {
        finishIfDue(now: now)
        if let deadline {
            remaining = max(0, deadline.timeIntervalSince(now))
            completion?.cancel()
            completion = nil
            self.deadline = nil
        } else {
            if hasFinished { reset() }
            let next = now.addingTimeInterval(remaining)
            deadline = next
            completion = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow))) }
                catch { return }
                self?.finishIfDue()
            }
        }
    }

    func finishIfDue(now: Date = .now) {
        guard let deadline, deadline <= now else { return }
        self.deadline = nil
        completion?.cancel()
        completion = nil
        remaining = 0
        hasFinished = true
        onFinish()
    }

    func reset() {
        completion?.cancel()
        completion = nil
        deadline = nil
        remaining = duration
        hasFinished = false
    }

    func reading(now: Date = .now) -> MetricReading {
        finishIfDue(now: now)
        let seconds = max(0, deadline?.timeIntervalSince(now) ?? remaining)
        let time = Int(ceil(seconds))
        return MetricReading(value: String(format: "%02d:%02d", time / 60, time % 60),
                             fraction: seconds / duration)
    }
}
