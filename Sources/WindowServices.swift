import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// MARK: - 4B. Off-Screen Window Rescue + Spotlight Host Refresh (after any display topology change)

final class OffscreenWindowRescuer {
    static let shared = OffscreenWindowRescuer()

    private let workQueue = DispatchQueue(label: "io.github.Jrdgr-FE.DisplaySwitch.window-rescue", qos: .utility)
    private var lastActiveDisplaySet: Set<CGDirectDisplayID>? = nil
    private let generationLock = NSLock()
    private var generation: UInt64 = 0

    func cancelPending() {
        generationLock.lock()
        generation &+= 1
        generationLock.unlock()
    }

    private func currentGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation
    }

    private init() {}

    /// A window is reachable when a usable part of its title bar (top strip) lies inside some lit display,
    /// so the user can see it and drag it. Pure function for unit tests.
    static func isWindowReachable(_ frame: CGRect, displayBounds: [CGRect]) -> Bool {
        guard frame.width > 0, frame.height > 0 else { return true }
        let titleBar = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: min(28, frame.height))
        let needWidth = min(80, frame.width * 0.5)
        for d in displayBounds {
            let i = titleBar.intersection(d)
            if !i.isNull && i.width >= needWidth && i.height >= min(10, titleBar.height) {
                return true
            }
        }
        return false
    }

    /// Where to put a stranded window inside the target visible area (CG top-left coordinates), with a small cascade.
    static func rescuedFrame(for frame: CGRect, into visible: CGRect, cascadeIndex: Int) -> CGRect {
        let margin: CGFloat = 24
        let maxW = max(200, visible.width - margin * 2)
        let maxH = max(150, visible.height - margin * 2)
        let w = min(frame.width, maxW)
        let h = min(frame.height, maxH)
        let step = CGFloat(cascadeIndex % 8) * 28
        var x = visible.midX - w / 2 + step
        var y = visible.minY + max(margin, (visible.height - h) / 3) + step
        x = min(max(x, visible.minX + 8), visible.maxX - w - 8)
        y = min(max(y, visible.minY + 8), visible.maxY - h - 8)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func activeDisplayBounds() -> [(id: CGDirectDisplayID, bounds: CGRect)] {
        return DisplayManager.shared.fetchRealActiveDisplayIDs().map { ($0, CGDisplayBounds($0)) }
    }

    /// Visible frame (menu bar & Dock excluded) of the display under the mouse, else the main display, in CG coordinates.
    private static func targetVisibleFrameCG(activeIDs: [CGDirectDisplayID]) -> CGRect? {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let mouse = NSEvent.mouseLocation
        let screens = NSScreen.screens.filter { s in
            guard let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
            return activeIDs.contains(id)
        }
        let screen = screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == CGMainDisplayID() })
            ?? screens.first
        guard let vf = screen?.visibleFrame else { return nil }
        return CGRect(x: vf.minX, y: mainHeight - (vf.minY + vf.height), width: vf.width, height: vf.height)
    }

    private struct RescueInputs {
        let pids: [pid_t]
        let displayBounds: [CGRect]
        let target: CGRect
    }

    private static func gatherRescueInputs() -> RescueInputs? {
        guard AXIsProcessTrusted() else { return nil }
        let active = activeDisplayBounds()
        guard !active.isEmpty, let target = targetVisibleFrameCG(activeIDs: active.map(\.id)) else { return nil }
        let myPID = getpid()
        let pids = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != myPID && !$0.isTerminated }
            .map(\.processIdentifier)
        return RescueInputs(pids: pids, displayBounds: active.map(\.bounds), target: target)
    }

    /// Moves every standard window whose title bar is outside all lit displays onto the target display. Returns count.
    private func moveStrandedWindows(_ inputs: RescueInputs, generation ticket: UInt64) -> Int {
        let pids = inputs.pids
        let displayBounds = inputs.displayBounds
        let target = inputs.target
        var moved = 0
        for pid in pids {
            guard currentGeneration() == ticket else { return moved }
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(axApp, 0.3)
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement] else { continue }
            for win in windows {
                guard currentGeneration() == ticket else { return moved }
                var minimizedRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minimizedRef) == .success,
                   (minimizedRef as? Bool) == true { continue }
                var fullRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fullRef) == .success,
                   (fullRef as? Bool) == true { continue }
                var subroleRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, kAXSubroleAttribute as CFString, &subroleRef) == .success,
                   let subrole = subroleRef as? String,
                   ![kAXStandardWindowSubrole as String, kAXDialogSubrole as String,
                     kAXSystemDialogSubrole as String, kAXFloatingWindowSubrole as String].contains(subrole) {
                    continue
                }
                var posRef: CFTypeRef?
                var sizeRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
                      AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
                      let posVal = posRef, let sizeVal = sizeRef,
                      CFGetTypeID(posVal) == AXValueGetTypeID(), CFGetTypeID(sizeVal) == AXValueGetTypeID() else { continue }
                var pos = CGPoint.zero
                var size = CGSize.zero
                AXValueGetValue(posVal as! AXValue, .cgPoint, &pos)
                AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
                let frame = CGRect(origin: pos, size: size)
                // Skip tiny helper windows (tooltips, hidden toolbars)
                guard size.width >= 120, size.height >= 60 else { continue }
                if Self.isWindowReachable(frame, displayBounds: displayBounds) { continue }

                guard currentGeneration() == ticket else { return moved }
                let newFrame = Self.rescuedFrame(for: frame, into: target, cascadeIndex: moved)
                if abs(newFrame.width - size.width) > 1 || abs(newFrame.height - size.height) > 1 {
                    var newSize = newFrame.size
                    if let v = AXValueCreate(.cgSize, &newSize) {
                        AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, v)
                    }
                }
                guard currentGeneration() == ticket else { return moved }
                var newPos = newFrame.origin
                if let v = AXValueCreate(.cgPoint, &newPos),
                   AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, v) == .success {
                    moved += 1
                }
            }
        }
        return moved
    }

    /// Reconnect restoration and automatic rescue share one serial AX queue and cancellation token.
    func restoreOnWorker(_ restore: @escaping (_ isCurrent: () -> Bool) -> Void,
                         completion: @escaping () -> Void) {
        let ticket = currentGeneration()
        workQueue.async {
            if self.currentGeneration() == ticket {
                restore { self.currentGeneration() == ticket }
            }
            DispatchQueue.main.async(execute: completion)
        }
    }

    /// Runs one rescue pass in the background. `completion` (main queue) receives the number of windows moved.
    func rescueOffscreenWindows(reason: String, completion: ((Int) -> Void)? = nil) {
        guard let inputs = Self.gatherRescueInputs() else {
            completion?(0)
            return
        }
        let ticket = currentGeneration()
        workQueue.async {
            let moved = self.moveStrandedWindows(inputs, generation: ticket)
            DispatchQueue.main.async {
                if moved > 0 {
                    DisplayManager.shared.appendFailsafeLog("WINDOW_RESCUE[\(reason)] moved=\(moved)")
                }
                completion?(moved)
            }
        }
    }

    /// IPC waits on its own queue. The main queue only takes the AppKit snapshot.
    func rescueFromIPC() -> Int? {
        let snapshot = DispatchQueue.main.sync { (Self.gatherRescueInputs(), currentGeneration()) }
        guard let inputs = snapshot.0 else { return nil }
        let moved = workQueue.sync { moveStrandedWindows(inputs, generation: snapshot.1) }
        if moved > 0 {
            DispatchQueue.main.async {
                DisplayManager.shared.appendFailsafeLog("WINDOW_RESCUE[cli] moved=\(moved)")
            }
        }
        return moved
    }

    /// Spotlight (hosted by "Siri AI" on macOS 27, "Spotlight" earlier) caches screen geometry and can keep drawing on a
    /// display that is no longer lit. Restart it only when it is not showing anything; launchd relaunches it at once.
    @discardableResult
    func refreshSpotlightHost(force: Bool = false) -> Bool {
        let activeSet = Set(DisplayManager.shared.fetchRealActiveDisplayIDs())
        guard !activeSet.isEmpty else { return false }
        if !force {
            guard let previous = lastActiveDisplaySet, previous != activeSet else { return false }
        }
        let hostNames: Set<String> = ["Siri AI.app", "Spotlight.app"]
        let hosts = NSWorkspace.shared.runningApplications.filter { app in
            guard let name = app.bundleURL?.lastPathComponent else { return false }
            return hostNames.contains(name) && app.bundleURL?.path.hasPrefix("/System/") == true
        }
        guard !hosts.isEmpty else { return false }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]],
              !list.isEmpty else { return false }
        let visibleOwners: Set<pid_t> = {
            var s = Set<pid_t>()
            for w in list {
                guard let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                      let b = w[kCGWindowBounds as String] as? [String: Any],
                      let h = b["Height"] as? Double, h > 20 else { continue }
                s.insert(pid)
            }
            return s
        }()
        var restarted = false
        for host in hosts where !visibleOwners.contains(host.processIdentifier) {
            if kill(host.processIdentifier, SIGTERM) == 0 {
                restarted = true
            }
        }
        if restarted {
            lastActiveDisplaySet = activeSet
            DisplayManager.shared.appendFailsafeLog("SPOTLIGHT_REFRESH force=\(force) displays=\(activeSet.sorted())")
        }
        return restarted
    }

    /// Records the current lit-display set without restarting anything (call once at startup).
    func seedActiveDisplaySet() {
        lastActiveDisplaySet = Set(DisplayManager.shared.fetchRealActiveDisplayIDs())
    }
}

// MARK: - 5. Smart Window & Origin Layout Memory (AXUIElement + CGWindowID Exact Matching + Persistence)

final class WindowLayoutMemory {
    static let shared = WindowLayoutMemory()

    private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private let axGetWindowFn: AXUIElementGetWindowFn?

    struct SavedWindowGeometry: Codable {
        let windowID: UInt32
        let pid: pid_t
        let bundleID: String
        let title: String
        let relativeX: CGFloat // normalized 0..1 within target display bounds
        let relativeY: CGFloat
        let width: CGFloat
        let height: CGFloat
    }

    struct DisplaySnapshot: Codable {
        let uuid: String
        let wasMain: Bool
        let originX: CGFloat
        let originY: CGFloat
        let sizeW: CGFloat
        let sizeH: CGFloat
        let capturedAt: Double
        let windows: [SavedWindowGeometry]

        var origin: CGPoint { CGPoint(x: originX, y: originY) }
        var size: CGSize { CGSize(width: sizeW, height: sizeH) }
    }

    private var snapshotsByUUID: [String: DisplaySnapshot] = [:]
    private let layoutsURL: URL
    private var pendingRestoreCount: Int = 0
    var hasPendingRestore: Bool { pendingRestoreCount > 0 }

    private init() {
        let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow")
        self.axGetWindowFn = sym.map { unsafeBitCast($0, to: AXUIElementGetWindowFn.self) }

        let configDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/display-switch", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: configDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        self.layoutsURL = configDir.appendingPathComponent("layouts.json")
        loadSnapshotsFromDisk()
    }

    private func loadSnapshotsFromDisk() {
        guard let data = try? Data(contentsOf: layoutsURL),
              let decoded = try? JSONDecoder().decode([String: DisplaySnapshot].self, from: data) else {
            return
        }
        let cutoff = Date().timeIntervalSince1970 - 7 * 86400
        snapshotsByUUID = decoded.filter { $0.value.capturedAt >= cutoff }
    }

    private func saveSnapshotsToDisk() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshotsByUUID) else { return }
        try? data.write(to: layoutsURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: layoutsURL.path)
    }

    private func windowID(for axWin: AXUIElement) -> CGWindowID {
        guard let fn = axGetWindowFn else { return 0 }
        var wid: CGWindowID = 0
        return (fn(axWin, &wid) == .success) ? wid : 0
    }

    private func isWindowMinimizedOrFullScreen(_ axWin: AXUIElement) -> Bool {
        var minVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(axWin, kAXMinimizedAttribute as CFString, &minVal) == .success,
           let isMin = minVal as? Bool, isMin {
            return true
        }
        var fsVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(axWin, "AXFullScreen" as CFString, &fsVal) == .success,
           let isFS = fsVal as? Bool, isFS {
            return true
        }
        return false
    }

    /// One WindowServer metadata snapshot avoids a synchronous AX round-trip per window of every
    /// application before disconnect. No image capture. Only visible layer-0 windows are remembered.
    static func visibleWindows(on bounds: CGRect) -> [SavedWindowGeometry] {
        guard bounds.width > 100, bounds.height > 100,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return [] }
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != getpid() }
        let bundles = Dictionary(apps.map { ($0.processIdentifier, $0.bundleIdentifier ?? "") },
                                 uniquingKeysWith: { first, _ in first })
        return windows.compactMap { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, let bundle = bundles[pid],
                  window[kCGWindowLayer as String] as? Int == 0,
                  let wid = window[kCGWindowNumber as String] as? UInt32, wid != 0,
                  let rect = window[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: rect as CFDictionary),
                  frame.width > 80, frame.height > 60,
                  bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return nil }
            return SavedWindowGeometry(windowID: wid, pid: pid, bundleID: bundle,
                title: window[kCGWindowName as String] as? String ?? "",
                relativeX: max(0, min(0.95, (frame.minX - bounds.minX) / bounds.width)),
                relativeY: max(0, min(0.95, (frame.minY - bounds.minY) / bounds.height)),
                width: frame.width, height: frame.height)
        }
    }

    func captureBeforeDisconnect(display: ManagedDisplay) {
        let db = display.bounds
        guard db.width > 100 && db.height > 100 else { return }
        let savedWindows = AXIsProcessTrusted() ? Self.visibleWindows(on: db) : []
        snapshotsByUUID[display.uuid] = DisplaySnapshot(
            uuid: display.uuid,
            wasMain: display.isMain,
            originX: db.origin.x,
            originY: db.origin.y,
            sizeW: db.size.width,
            sizeH: db.size.height,
            capturedAt: Date().timeIntervalSince1970,
            windows: savedWindows
        )
        saveSnapshotsToDisk()
    }

    func restoreAfterReconnect(uuid: String, newDisplayID: CGDirectDisplayID) {
        guard let snap = snapshotsByUUID.removeValue(forKey: uuid) else { return }
        saveSnapshotsToDisk()

        func isSameDisplay() -> Bool {
            guard !TopologyCoordinator.shared.sleeping, cgDisplayIsTrulyActive(newDisplayID),
                  let live = CGDisplayCreateUUIDFromDisplayID(newDisplayID) else { return false }
            return (CFUUIDCreateString(nil, live.takeRetainedValue()) as String) == uuid
        }

        // 1. Restore Main Display status or saved origin asynchronously AFTER setDisplay clears isMutatingDisplayConfig
        pendingRestoreCount += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            defer { self?.pendingRestoreCount = max(0, (self?.pendingRestoreCount ?? 1) - 1) }
            guard isSameDisplay() else { return }
            let curBounds = CGDisplayBounds(newDisplayID)
            if snap.wasMain && !cgDisplayIsTrulyMain(newDisplayID) {
                let refreshed = DisplayManager.shared.refreshDisplays(reloadDisk: false)
                if let woken = refreshed.first(where: { $0.uuid == uuid && $0.isActive }) {
                    try? DisplayManager.shared.setAsMainDisplay(woken)
                }
            } else if snap.origin != .zero && curBounds.origin != snap.origin {
                var cfgRef: CGDisplayConfigRef?
                if CGBeginDisplayConfiguration(&cfgRef) == .success, let cfg = cfgRef {
                    if CGConfigureDisplayOrigin(cfg, newDisplayID, Int32(snap.origin.x.rounded()), Int32(snap.origin.y.rounded())) == .success {
                        CGCompleteDisplayConfiguration(cfg, .permanently)
                        DisplayManager.shared.scheduleRefreshDisplays(delayMs: 80)
                    } else {
                        CGCancelDisplayConfiguration(cfg)
                    }
                }
            }
        }

        // 2. If Accessibility is trusted, move ONLY exact-matched windows (CGWindowID or exact non-empty title) back!
        guard AXIsProcessTrusted(), !snap.windows.isEmpty else { return }

        pendingRestoreCount += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.50) { [weak self] in
            guard let self else { return }
            let finished = { self.pendingRestoreCount = max(0, self.pendingRestoreCount - 1) }
            guard isSameDisplay() else { finished(); return }
            let targetBounds = CGDisplayBounds(newDisplayID)
            guard targetBounds.width > 100 && targetBounds.height > 100 else { finished(); return }

            let apps = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
            let bundles = Dictionary(apps.map { ($0.processIdentifier, $0.bundleIdentifier ?? "") },
                                     uniquingKeysWith: { first, _ in first })
            let runningByBundle = Dictionary(
                apps.compactMap { app -> (String, pid_t)? in
                    guard let bid = app.bundleIdentifier, !app.isTerminated else { return nil }
                    return (bid, app.processIdentifier)
                },
                uniquingKeysWith: { first, _ in first }
            )

            // Group specs by effective live PID (falling back to bundleID if app restarted)
            var specsByPID: [pid_t: [SavedWindowGeometry]] = [:]
            for spec in snap.windows {
                let livePID: pid_t
                if bundles[spec.pid] == spec.bundleID {
                    livePID = spec.pid
                } else if !spec.bundleID.isEmpty, let matchedPID = runningByBundle[spec.bundleID] {
                    livePID = matchedPID
                } else {
                    continue
                }
                specsByPID[livePID, default: []].append(spec)
            }

            OffscreenWindowRescuer.shared.restoreOnWorker({ [specsByPID] valid in
                self.restoreWindows(specsByPID, into: targetBounds, isCurrent: valid)
            }, completion: finished)
        }
    }

    private func restoreWindows(_ specsByPID: [pid_t: [SavedWindowGeometry]], into targetBounds: CGRect,
                                isCurrent: () -> Bool) {
        for (pid, winSpecs) in specsByPID {
            guard isCurrent() else { return }
            let appElem = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElem, 0.25)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &value) == .success,
                  let axWindows = value as? [AXUIElement] else { continue }

            var usedIndices = Set<Int>()
            for spec in winSpecs {
                guard isCurrent() else { return }
                var matchedIdx: Int? = nil

                // Priority 1: Exact CGWindowID match (same live PID)
                if spec.windowID != 0 && pid == spec.pid {
                    matchedIdx = axWindows.indices.first(where: { idx in
                        !usedIndices.contains(idx)
                        && !self.isWindowMinimizedOrFullScreen(axWindows[idx])
                        && self.windowID(for: axWindows[idx]) == spec.windowID
                    })
                }

                // Priority 2: Exact non-empty title match (never blindly fall back to axWindows[idx]!)
                if matchedIdx == nil && !spec.title.isEmpty {
                    matchedIdx = axWindows.indices.first(where: { idx in
                        guard !usedIndices.contains(idx),
                              !self.isWindowMinimizedOrFullScreen(axWindows[idx]) else { return false }
                        var tVal: CFTypeRef?
                        if AXUIElementCopyAttributeValue(axWindows[idx], kAXTitleAttribute as CFString, &tVal) == .success,
                           let tStr = tVal as? String {
                            return tStr == spec.title
                        }
                        return false
                    })
                }

                guard isCurrent() else { return }
                guard let idx = matchedIdx else { continue }
                usedIndices.insert(idx)
                let axWin = axWindows[idx]

                var newPos = CGPoint(
                    x: targetBounds.minX + spec.relativeX * targetBounds.width,
                    y: targetBounds.minY + spec.relativeY * targetBounds.height
                )
                var newSize = CGSize(
                    width: min(spec.width, targetBounds.width),
                    height: min(spec.height, targetBounds.height)
                )
                if let posVal = AXValueCreate(.cgPoint, &newPos) {
                    AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, posVal)
                }
                guard isCurrent() else { return }
                if let sizeVal = AXValueCreate(.cgSize, &newSize) {
                    AXUIElementSetAttributeValue(axWin, kAXSizeAttribute as CFString, sizeVal)
                }
            }
        }
    }
}
