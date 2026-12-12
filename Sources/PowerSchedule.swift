import Foundation

/// Monotonic deadlines. Reconfiguring one job must not postpone the other.
/// Late callbacks skip missed periods instead of replaying a burst after a stall.
struct PowerSchedule {
    struct Job: Equatable {
        let period: TimeInterval
        var next: TimeInterval
        mutating func consume(at now: TimeInterval) -> Bool {
            guard now >= next else { return false }
            next += (floor((now - next) / period) + 1) * period
            return true
        }
    }
    private(set) var guardJob: Job?
    private(set) var sensor: Job?
    var next: TimeInterval? { [guardJob?.next, sensor?.next].compactMap { $0 }.min() }

    mutating func update(watchdog: TimeInterval?, ambient: TimeInterval?, now: TimeInterval) {
        if guardJob?.period != watchdog {
            guardJob = watchdog.map { Job(period: $0, next: now + $0) }
        }
        if sensor?.period != ambient {
            sensor = ambient.map { Job(period: $0, next: now + $0) }
        }
        // Align the sensor *earlier* within its interval. Never defer a safety check.
        if let guardJob, let sample = sensor, (sample.period == 4 || sample.period == 8), guardJob.period == 8 {
            let gap = guardJob.next - sample.next
            let aligned = guardJob.next - ceil(gap / sample.period) * sample.period
            if aligned > now && aligned < sample.next { sensor?.next = aligned }
        }
    }

    mutating func consume(at now: TimeInterval) -> (watchdog: Bool, ambient: Bool) {
        (guardJob?.consume(at: now) == true, sensor?.consume(at: now) == true)
    }
}

/// One main-queue timer for both jobs. Nothing polls for statistics.
final class PowerScheduleDriver {
    static let shared = PowerScheduleDriver()
    struct Stats: Codable {
        var seconds: Int = 0
        var timerFires = 0
        var sensorTicks = 0
        var sensorMisses = 0
        var watchdogTicks = 0
        var fastChecks = 0
        var combinedTicks = 0
        var sensorInterval: Double = 0
        var watchdogInterval: Double = 0
        var suppressedPowerEvents = 0
        var ddcBackoffs = 0

        func formatted() -> String {
            """
            本次运行 \(seconds) 秒 · 共用定时器触发 \(timerFires) 次，合并唤醒 \(combinedTicks) 次
            环境光每 \(sensorInterval) 秒 · 采样 \(sensorTicks) 次，未读到 \(sensorMisses) 次，背光回读退避 \(ddcBackoffs) 次
            防黑屏每 \(watchdogInterval) 秒 · 定时检查 \(watchdogTicks) 次，快速通过 \(fastChecks) 次，过滤重复供电通知 \(suppressedPowerEvents) 次
            0 秒表示已停表。计数不含系统其他唤醒与即时插拔检查。
            """ + "\n"
        }
    }
    private let start = ProcessInfo.processInfo.systemUptime
    private var timer: DispatchSourceTimer?
    private var schedule = PowerSchedule()
    private var onWatchdog: (() -> Void)?
    private var onSensor: (() -> Void)?
    private var firing = false
    var stats = Stats()
    func snapshot() -> Stats {
        var value = stats
        value.seconds = Int(ProcessInfo.processInfo.systemUptime - start)
        value.sensorInterval = schedule.sensor?.period ?? 0
        value.watchdogInterval = schedule.guardJob?.period ?? 0
        return value
    }

    func setWatchdog(_ period: TimeInterval?, action: (() -> Void)? = nil) {
        onWatchdog = action
        update(watchdog: period, ambient: schedule.sensor?.period)
    }
    func setSensor(_ period: TimeInterval?, action: (() -> Void)? = nil) {
        onSensor = action
        update(watchdog: schedule.guardJob?.period, ambient: period)
    }
    private func update(watchdog: TimeInterval?, ambient: TimeInterval?) {
        dispatchPrecondition(condition: .onQueue(.main))
        let now = ProcessInfo.processInfo.systemUptime
        schedule.update(watchdog: watchdog, ambient: ambient, now: now)
        if !firing { arm() }
    }
    private func arm() {
        guard let deadline = schedule.next else {
            timer?.cancel()
            timer = nil
            return
        }
        let source = timer ?? DispatchSource.makeTimerSource(queue: .main)
        if timer == nil {
            source.setEventHandler { [weak self] in self?.tick() }
            timer = source
            source.resume()
        }
        let tolerance = schedule.sensor.map { $0.period < 4 ? 250 : 600 } ?? 1800
        source.schedule(deadline: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime),
                        leeway: .milliseconds(tolerance))
    }
    private func tick() {
        firing = true
        defer { firing = false; arm() }
        let due = schedule.consume(at: ProcessInfo.processInfo.systemUptime)
        stats.timerFires += 1
        if due.watchdog {
            stats.watchdogTicks += 1
            onWatchdog?()
        }
        if due.ambient, let onSensor {
            stats.sensorTicks += 1
            if due.watchdog { stats.combinedTicks += 1 }
            onSensor()
        }
    }
}

/// Failures are local to one screen. A successful verification, manual edit or hotplug clears the delay.
struct AmbientRetry {
    private var failures: [String: (count: Int, until: TimeInterval)] = [:]
    mutating func failed(_ key: String, now: TimeInterval) {
        let count = min((failures[key]?.count ?? 0) + 1, 5)
        failures[key] = (count, now + min(60, 4 * pow(2, Double(count - 1))))
    }
    mutating func reset(_ key: String) { failures[key] = nil }
    func blocked(_ key: String, now: TimeInterval) -> Bool { (failures[key]?.until ?? 0) > now }
}
