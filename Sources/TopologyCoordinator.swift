import AppKit
import CoreGraphics

enum DisplayEvent: String, Hashable {
    case configuration = "cg-reconfig"
    case mode = "cg-mode-change"
    case screens = "screen-params"
    case unplug = "iokit-display-unplug"
    case lidOpen = "clamshell-open"
    case power = "power-source"
    case systemWake = "system-wake"
    case screensWake = "screens-wake"
    case unlock = "screen-unlock"
}

/// The first event owns the 60 ms deadline. Subsequent notifications add information without
/// postponing the safety check. Only the settling work is superseded by a later batch.
struct TopologyBatch {
    private(set) var events = Set<DisplayEvent>()
    private(set) var revision: UInt64 = 0
    private(set) var sleeping = false
    private(set) var pendingLocation = false
    private(set) var pendingWindows = false

    mutating func enqueue(_ event: DisplayEvent) -> Bool {
        guard !sleeping else { return false }
        let first = events.isEmpty
        events.insert(event)
        if first { revision &+= 1 }
        if event != .mode && event != .unlock { pendingLocation = true }
        if event != .power { pendingWindows = true }
        return first
    }

    mutating func take() -> Set<DisplayEvent> {
        defer { events.removeAll(keepingCapacity: true) }
        return events
    }

    mutating func detectedChange() {
        pendingLocation = true
        pendingWindows = true
    }
    mutating func locationDone() { pendingLocation = false }
    mutating func windowsDone() { pendingWindows = false }
    mutating func setSleeping(_ asleep: Bool) {
        sleeping = asleep
        if asleep {
            revision &+= 1
            events.removeAll()
            pendingLocation = false
            pendingWindows = false
        }
    }

    func accepts(_ token: UInt64) -> Bool { !sleeping && token == revision }
}

struct DisplayChangePlan {
    let resetDDC: Bool
    let invalidateBaseline: Bool
    let sensorSettling: Bool
    let wake: Bool
    let powerOnly: Bool

    init(_ events: Set<DisplayEvent>, externalChanged: Bool) {
        wake = !events.isDisjoint(with: [.systemWake, .screensWake, .lidOpen])
        resetDDC = externalChanged || wake || events.contains(.unplug)
        invalidateBaseline = resetDDC || !events.isDisjoint(with: [.configuration, .unlock])
        sensorSettling = invalidateBaseline || events.contains(.screens)
        powerOnly = events == [.power] && !externalChanged
    }

    static let safetyTimes = [60, 300, 750, 1400, 2400, 3800]

    static func needsRefresh(at ms: Int, changed: Bool, powerOnly: Bool) -> Bool {
        changed || (!powerOnly && (ms == safetyTimes.first || ms == safetyTimes.last))
    }
}

/// Owns the lifecycle of a topology transition. All entry points and callbacks run on the main queue.
final class TopologyCoordinator {
    static let shared = TopologyCoordinator()
    struct Statistics: Codable {
        var events = 0
        var batches = 0
        var safetyChecks = 0
        var fullRefreshes = 0
        var ddcInvalidations = 0
        var windowPasses = 0
        var lastEvents = [String]()
    }
    private(set) var stats = Statistics()
    private var batch = TopologyBatch()
    private var scheduled: [DispatchWorkItem] = []
    private var lastSnapshot: FailsafeSnapshot?
    private var rescuedDuringTransition = false
    private var manager: DisplayManager { .shared }
    var onCheck: ((Bool) -> Void)?
    var onProfile: ((LocationAutoProfile) -> Void)?
    var sleeping: Bool { batch.sleeping }
    var revision: UInt64 { batch.revision }
    private init() {}

    func setSleeping(_ asleep: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        batch.setSleeping(asleep)
        guard asleep else { return }
        cancelScheduled()
        manager.cancelDelayedDisplayWork()
        OffscreenWindowRescuer.shared.cancelPending()
        AppleSiliconDDC.shared.invalidateCache(rebuild: false)
        lastSnapshot = nil
        rescuedDuringTransition = false
    }

    private func cancelScheduled() {
        scheduled.forEach { $0.cancel() }
        scheduled.removeAll(keepingCapacity: true)
    }

    private func schedule(after ms: Int, _ action: @escaping (TopologyCoordinator) -> Void) {
        let token = batch.revision
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.batch.accepts(token) else { return }
            action(self)
        }
        scheduled.append(work)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms), execute: work)
    }

    func receive(_ event: DisplayEvent) {
        dispatchPrecondition(condition: .onQueue(.main))
        stats.events += 1
        guard batch.enqueue(event) else { return }
        cancelScheduled()
        OffscreenWindowRescuer.shared.cancelPending()
        schedule(after: DisplayChangePlan.safetyTimes[0]) { $0.startBatch() }
    }

    private func startBatch() {
        let events = batch.take()
        guard !events.isEmpty else { return }
        stats.batches += 1
        stats.lastEvents = events.map(\.rawValue).sorted()
        let reason = stats.lastEvents.joined(separator: "+")
        let plan = DisplayChangePlan(events, externalChanged: manager.hasActiveExternalHardwareSetChanged())
        if !plan.powerOnly {
            manager.invalidateHardwareCachesOnTopologyChange(clearDDCCaps: plan.resetDDC)
            if plan.resetDDC { stats.ddcInvalidations += 1 }
            if plan.sensorSettling {
                manager.noteWakeOrClamshellTransition(duration: 3)
                AmbientLightSyncEngine.shared.noteWakeOrTopologyTransition(duration: 2.5)
            }
            if plan.wake { AppleSiliconALSReader.shared.invalidate() }
            manager.scheduleReapplyActiveDisplayTunings(delayMs: 260, invalidateBaseline: plan.invalidateBaseline)
            manager.scheduleReapplyPreferredColorLinks(delayMs: 590, reason: reason)
        }
        let first = DisplayChangePlan.safetyTimes[0]
        check(at: first, plan: plan, reason: reason)
        for ms in DisplayChangePlan.safetyTimes.dropFirst() {
            schedule(after: ms - first) { $0.check(at: ms, plan: plan, reason: reason) }
        }
        schedule(after: 950 - first) { $0.evaluateLocation(reason) }
        for ms in [1600, 4200] {
            schedule(after: ms - first) { coordinator in
                let final = ms == 4200
                if final {
                    coordinator.evaluateLocation(reason)
                    coordinator.rescuedDuringTransition = false
                }
                guard coordinator.batch.pendingWindows else { return }
                if final {
                    coordinator.batch.windowsDone()
                    if coordinator.manager.state.autoRefreshSpotlightEnabled ?? true {
                        OffscreenWindowRescuer.shared.refreshSpotlightHost()
                    }
                }
                if coordinator.manager.state.rescueOffscreenWindowsEnabled ?? true {
                    coordinator.stats.windowPasses += 1
                    OffscreenWindowRescuer.shared.rescueOffscreenWindows(reason: "\(reason)+\(ms)ms")
                }
            }
        }
    }

    private func check(at ms: Int, plan: DisplayChangePlan, reason: String) {
        stats.safetyChecks += 1
        let rescued = manager.enforceSingleOrZeroDisplayFailsafe(reason: "\(reason)+\(ms)ms")
        rescuedDuringTransition = rescuedDuringTransition || rescued
        let snapshot = manager.lastSafetySnapshot
        let changed = snapshot != lastSnapshot && (lastSnapshot != nil || !plan.powerOnly)
        lastSnapshot = snapshot
        if changed && (ms != DisplayChangePlan.safetyTimes.first || plan.powerOnly) {
            // A slow USB-C dock can appear after the initial notification.
            batch.detectedChange()
            let externalChanged = manager.hasActiveExternalHardwareSetChanged()
            if externalChanged {
                manager.invalidateHardwareCachesOnTopologyChange(clearDDCCaps: true)
                stats.ddcInvalidations += 1
                manager.scheduleReapplyActiveDisplayTunings(invalidateBaseline: true)
                manager.scheduleReapplyPreferredColorLinks(reason: "late-link")
            }
        }
        if DisplayChangePlan.needsRefresh(at: ms, changed: changed, powerOnly: plan.powerOnly) {
            stats.fullRefreshes += 1
            _ = manager.refreshDisplays(reloadDisk: false)
        }
        onCheck?(rescued)
    }

    private func evaluateLocation(_ reason: String) {
        guard batch.pendingLocation, !manager.isMutatingDisplayConfig else { return }
        batch.locationDone()
        guard !rescuedDuringTransition else { return }
        if let profile = manager.evaluateLocationAutoProfileIfNeeded(reason: reason) {
            onProfile?(profile)
        }
    }
}
