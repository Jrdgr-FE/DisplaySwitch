import CoreGraphics
import Foundation

/// Automatic layouts never own brightness. Manual scenes (and undo) recall their recorded controls.
enum PresetOrigin {
    case location
    case manual

    func tuning(for item: PresetDisplayItem, current: DisplayVisualTuning) -> DisplayVisualTuning {
        var result = current
        result.colorTempKelvin = item.colorTempKelvin
        if self == .manual {
            result.brightness = max(0, min(1, item.brightness))
            if let mode = item.brightnessMode {
                result.brightnessMode = mode
                // A legacy, manually invoked scene is itself an explicit choice.
                result.brightnessModeExplicitlySet = item.brightnessModeExplicitlySet ?? true
            }
        }
        return result
    }
}

enum BrightnessPolicy {
    /// Return the offset correction in slider space exactly once per automatic hybrid → DDC migration.
    static func migrate(_ tuning: inout DisplayVisualTuning) -> Double? {
        guard tuning.brightnessMode == .combined, tuning.brightnessModeExplicitlySet != true else { return nil }
        let previous = tuning.brightness
        tuning.brightness = BrightnessAndColorEngine.hardwareRatio(forSliderBrightness: previous, mode: .combined)
        tuning.brightnessMode = .hardware
        return tuning.brightness - previous
    }

    static func reconcile(_ current: DisplayVisualTuning, hardware: Double?, canPromote: Bool) -> DisplayVisualTuning {
        var result = current
        if canPromote && current.brightnessMode == .software && current.brightnessModeExplicitlySet != true {
            result.brightnessMode = .hardware
        }
        guard let hardware, hardware.isFinite, result.brightnessMode != .software else { return result }
        let expected = BrightnessAndColorEngine.hardwareRatio(forSliderBrightness: current.brightness, mode: result.brightnessMode)
        if result.brightnessMode != current.brightnessMode || abs(expected - hardware) > 0.005 {
            result.brightness = BrightnessAndColorEngine.sliderBrightness(
                forHardwareRatio: hardware, mode: result.brightnessMode, current: current.brightness
            )
        }
        return result
    }
}

/// Versioned with every physical reconnection and every local backlight intent, including debounced writes.
/// Mutated only under AppleSiliconDDC.lock.
struct DDCSession {
    struct Sample: Equatable {
        let connection: UInt64
        let revision: UInt64
    }
    private(set) var connection: UInt64 = 0
    private var revisions: [String: UInt64] = [:]

    mutating func reset() {
        connection &+= 1
        revisions.removeAll(keepingCapacity: true)
    }

    mutating func willWrite(_ key: String) { revisions[key, default: 0] &+= 1 }

    func sample(_ key: String) -> Sample {
        Sample(connection: connection, revision: revisions[key, default: 0])
    }

    static func retryDelay(failures: Int, previouslyResponsive: Bool) -> TimeInterval? {
        // Keep fast transient recovery without waking a disconnected scaler every 1.8s indefinitely.
        let delays = previouslyResponsive ? [1.8, 3.0, 10.0, 30.0] : [3.0, 10.0, 30.0]
        guard failures > 0, failures <= delays.count else { return nil }
        return delays[failures - 1]
    }
}

enum DisconnectPolicy {
    /// A screen number may be recycled while moving the menu bar. Validate again just before commit.
    static func permits(target: CGDirectDisplayID, sameIdentity: Bool,
                        lit: Set<CGDirectDisplayID>, unavailable: Set<CGDirectDisplayID>) -> Bool {
        sameIdentity && lit.contains(target) && !lit.subtracting(unavailable).subtracting([target]).isEmpty
    }
}

/// Only the display being checked pauses. Independent software fades may continue.
struct AmbientVerification {
    struct Ticket {
        fileprivate let id: UInt64
        fileprivate let targets: Set<String>
    }
    private var revision: UInt64 = 0
    private var active = [String: UInt64]()

    mutating func begin(_ targets: Set<String>) -> Ticket {
        revision &+= 1
        for uuid in targets { active[uuid] = revision }
        return Ticket(id: revision, targets: targets)
    }

    mutating func cancel(_ uuid: String) { active.removeValue(forKey: uuid) }
    mutating func cancelAll() { active.removeAll() }
    func pending(_ uuid: String) -> Bool { active[uuid] != nil }

    mutating func finish(_ ticket: Ticket, verified: Set<String>) -> Set<String> {
        var rejected = Set<String>()
        for uuid in ticket.targets where active[uuid] == ticket.id {
            active.removeValue(forKey: uuid)
            if !verified.contains(uuid) { rejected.insert(uuid) }
        }
        return rejected
    }
}
