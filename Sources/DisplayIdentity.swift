import Foundation
import IOKit

extension EDIDIdentity {
    init(_ vendor: UInt32, _ model: UInt32, _ serial: UInt32) {
        self.init(vendor: vendor, model: model, serial: serial)
    }

    var baseKey: String {
        serial == 0 ? String(format: "%04x-%04x", vendor, model)
                    : String(format: "%04x-%04x-%08x", vendor, model, serial)
    }

    func compatible(with peer: Self) -> Bool {
        vendor == peer.vendor && model == peer.model &&
            (serial == 0 || peer.serial == 0 || serial == peer.serial)
    }

    /// Only split keys once two indistinguishable panels are observed together.
    /// A single panel keeps legacy per-model preferences across dock changes.
    func preferenceKey(uuid: String, isolated: Bool) -> String {
        isolated ? baseKey + "-u" + uuid.lowercased() : baseKey
    }
}

/// A route identifies a connection, not a physical unit across ports.
struct DisplayRoute: Equatable {
    let pipe: String?
    let identity: EDIDIdentity?

    static func pipe(in path: String?) -> String? {
        guard let path else { return nil }
        for component in path.split(separator: "/").reversed() {
            let name = component.prefix { $0 != "@" && $0 != ":" }
            guard name.hasPrefix("dispext") else { continue }
            let suffix = name.dropFirst(7)
            if !suffix.isEmpty && suffix.allSatisfy({ $0.isASCII && $0.isNumber }) {
                return String(name)
            }
        }
        return nil
    }

    static func pipe(of service: io_service_t) -> String? {
        var path = [CChar](repeating: 0, count: 4096)
        guard IORegistryEntryGetPath(service, kIOServicePlane, &path) == KERN_SUCCESS else { return nil }
        return pipe(in: String(cString: path))
    }

    /// Never pick an arbitrary member of an ambiguous group. A path conflict or
    /// contradictory EDID is a hard failure even when only one bus is visible.
    func match(in candidates: [DisplayRoute], peers: [DisplayRoute]) -> Int? {
        guard let identity, identity.vendor != 0 else { return nil }
        if let pipe {
            let routed = candidates.indices.filter { candidates[$0].pipe == pipe }
            if !routed.isEmpty {
                guard routed.count == 1, peers.filter({ $0.pipe == pipe }).count == 1,
                      candidates[routed[0]].identity.map(identity.compatible) ?? true else { return nil }
                return routed[0]
            }
        }
        // With no shared pipe, require a unique EDID in both directions.
        let matches = candidates.indices.filter { index in
            let candidate = candidates[index]
            // A target missing its path must not claim a path already owned by
            // another display, even if the bus reports the target's EDID.
            if let other = candidate.pipe, pipe != other {
                if pipe != nil || peers.contains(where: { $0.pipe == other }) { return false }
            }
            guard let id = candidate.identity, identity.compatible(with: id) else { return false }
            return peers.filter { $0.identity?.compatible(with: id) == true }.count == 1
        }
        return matches.count == 1 ? matches[0] : nil
    }
}

extension PersistedState {
    /// Keep isolation after unplug. Copy legacy per-model values only to the one
    /// previously known owner, never to a new sibling. Leave ambiguous history intact.
    mutating func isolateTwins(_ live: [EDIDIdentity], changed: inout Bool) -> Set<String> {
        var families = Set(knownDisplays.values.filter { $0.isolated == true }.map(\.baseKey))
        let groups = Dictionary(grouping: live, by: \.baseKey)
        for (key, group) in groups where group.count > 1 && !families.contains(key) {
            families.insert(key)
            let previous = knownDisplays.filter { $0.value.baseKey == key }
            for uuid in previous.keys {
                knownDisplays[uuid]?.isolated = true
                changed = true
                guard previous.count == 1, let new = knownDisplays[uuid]?.hardwareKey else { continue }
                if let offset = ambientBrightnessOffsets?[key] { ambientBrightnessOffsets?[new] = offset }
                if let dither = disableDitherByHardwareKey?[key] { disableDitherByHardwareKey?[new] = dither }
                if let link = preferredColorLinksByHardwareKey?[key] { preferredColorLinksByHardwareKey?[new] = link }
                if dismissedOnboardingHardwareKeys?.contains(key) == true {
                    dismissedOnboardingHardwareKeys?.append(new)
                }
            }
        }
        return families
    }
}
