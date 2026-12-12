import AppKit
import ApplicationServices
import ColorSync
import CoreAudio
import CoreGraphics
import Foundation
import IOKit
import IOKit.pwr_mgt
import IOKit.ps
import ObjectiveC
import QuartzCore

// MARK: - 0. `-1`-Safe CoreGraphics `boolean_t` Predicates
// CRITICAL: On macOS, `CGDisplayIsActive` / `CGDisplayIsOnline` / `CGDisplayIsBuiltin` / `CGDisplayIsAsleep` return
// signed `boolean_t` (`Int32`): `1` = true, `0` = false, and `-1` when a display is hotplugged "out" (including
// `.forSession` `CGSConfigureDisplayEnabled(cfg, 1, false)`!). NEVER test `== 0` or `!= 0` on `CGDisplayIs*`!

@inline(__always) func isCGTrue(_ raw: Int32) -> Bool { raw == 1 }

@inline(__always) func cgDisplayIsTrulyActive(_ id: CGDirectDisplayID) -> Bool {
    id != 0 && isCGTrue(CGDisplayIsActive(id))
}

@inline(__always) func cgDisplayIsTrulyOnline(_ id: CGDirectDisplayID) -> Bool {
    id != 0 && isCGTrue(CGDisplayIsOnline(id))
}

@inline(__always) func cgDisplayIsTrulyBuiltin(_ id: CGDirectDisplayID) -> Bool {
    id != 0 && isCGTrue(CGDisplayIsBuiltin(id))
}

@inline(__always) func cgDisplayIsTrulyMain(_ id: CGDirectDisplayID) -> Bool {
    id != 0 && isCGTrue(CGDisplayIsMain(id))
}

@inline(__always) func cgDisplayIsTrulyAsleep(_ id: CGDirectDisplayID) -> Bool {
    id != 0 && isCGTrue(CGDisplayIsAsleep(id))
}

// MARK: - 1. Ultra-Fast SkyLight + MonitorPanel Bridge (HDR, Rotation, Underscan, Redetect)

final class SkyLightBridge {
    static let shared = SkyLightBridge()

    private typealias SupportsHDRFn = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias IsHDREnabledFn = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias SetHDREnabledFn = @convention(c) (CGDirectDisplayID, Bool) -> CGError
    private typealias DetectDisplaysFn = @convention(c) () -> Void
    private typealias SetUnderscanFn = @convention(c) (CGDirectDisplayID, Float) -> CGError
    private typealias GetOutputModeCountFn = @convention(c) (CGDirectDisplayID, Int32, UnsafeMutablePointer<Int32>) -> CGError
    private typealias GetOutputModeLinksFn = @convention(c) (
        CGDirectDisplayID,
        Int32,
        UnsafeMutablePointer<SLSLinkDescription>,
        UnsafeMutablePointer<Int32>,
        UnsafeMutablePointer<Int32>?
    ) -> CGError
    private typealias ConfigureOutputModeFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, SLSLinkDescription) -> CGError
    private typealias DisplayInfoDictFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?

    private let supportsHDRFn: SupportsHDRFn?
    private let isHDREnabledFn: IsHDREnabledFn?
    private let setHDREnabledFn: SetHDREnabledFn?
    private let detectDisplaysFn: DetectDisplaysFn?
    private let setUnderscanFn: SetUnderscanFn?
    private let getOutputModeCountFn: GetOutputModeCountFn?
    private let getOutputModeLinksFn: GetOutputModeLinksFn?
    private let configureOutputModeFn: ConfigureOutputModeFn?
    private let displayInfoDictFn: DisplayInfoDictFn?

    private let mpMgrClass: NSObject.Type?
    private let selDisplays = NSSelectorFromString("displays")
    private let selSetOrientation = NSSelectorFromString("setOrientation:")
    private let selCanRotate = NSSelectorFromString("canChangeOrientation")
    private let selSetPreferHDR = NSSelectorFromString("setPreferHDRModes:")
    private var cachedHasEmbeddedPanel: Bool? = nil
    private let bridgeLock = NSLock()
    private var cachedRootDomain: io_service_t = 0
    private var cachedClamshellState: Bool? = nil
    private var cachedPipes: [String: String] = [:]
    private var cachedVirtualDisplayByKey: [String: Bool] = [:]

    deinit {
        if cachedRootDomain != 0 {
            IOObjectRelease(cachedRootDomain)
            cachedRootDomain = 0
        }
    }

    private init() {
        let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
        self.supportsHDRFn = sl.flatMap { dlsym($0, "SLSDisplaySupportsHDRMode") }.map { unsafeBitCast($0, to: SupportsHDRFn.self) }
        self.isHDREnabledFn = sl.flatMap { dlsym($0, "SLSDisplayIsHDRModeEnabled") }.map { unsafeBitCast($0, to: IsHDREnabledFn.self) }
        self.setHDREnabledFn = sl.flatMap { dlsym($0, "SLSDisplaySetHDRModeEnabled") }.map { unsafeBitCast($0, to: SetHDREnabledFn.self) }
        self.detectDisplaysFn = sl.flatMap { dlsym($0, "SLSDetectDisplays") }.map { unsafeBitCast($0, to: DetectDisplaysFn.self) }
        self.setUnderscanFn = sl.flatMap { dlsym($0, "SLSDisplaySetUnderscan") }.map { unsafeBitCast($0, to: SetUnderscanFn.self) }
        self.getOutputModeCountFn = sl.flatMap { dlsym($0, "SLSGetDisplayOutputModeCount") }.map { unsafeBitCast($0, to: GetOutputModeCountFn.self) }
        self.getOutputModeLinksFn = sl.flatMap { dlsym($0, "SLSGetDisplayOutputModeLinkDescriptions") }.map { unsafeBitCast($0, to: GetOutputModeLinksFn.self) }
        self.configureOutputModeFn = sl.flatMap { dlsym($0, "SLSConfigureDisplayOutputMode") }.map { unsafeBitCast($0, to: ConfigureOutputModeFn.self) }

        let cd = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_NOW)
        self.displayInfoDictFn = cd.flatMap { dlsym($0, "CoreDisplay_DisplayCreateInfoDictionary") }.map { unsafeBitCast($0, to: DisplayInfoDictFn.self) }

        _ = dlopen("/System/Library/PrivateFrameworks/MonitorPanel.framework/MonitorPanel", RTLD_NOW)
        self.mpMgrClass = NSClassFromString("MPDisplayMgr") as? NSObject.Type
    }

    /// Clears cached CoreDisplay info flags on topology changes so display ID reuse never reads stale virtual flags.
    func invalidateDisplayInfoCache() {
        bridgeLock.lock()
        cachedPipes.removeAll()
        cachedVirtualDisplayByKey.removeAll()
        bridgeLock.unlock()
    }

    /// Updated instantaneously by `HardwareKernelEventMonitor`'s `IOPMrootDomain` interest callback (zero polling!).
    func updateCachedClamshellState(_ closed: Bool) {
        bridgeLock.lock()
        cachedClamshellState = closed
        bridgeLock.unlock()
    }

    /// True if macOS CoreDisplay flags this display as virtual, headless fallback, AirPlay, or Sidecar.
    /// Cached per `(displayID, vendor, model)` and invalidated on topology change (eliminates repeated WindowServer RPCs!).
    func isVirtualOrAirPlayDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        let vendor = CGDisplayVendorNumber(displayID)
        let model = CGDisplayModelNumber(displayID)
        let cacheKey = "\(displayID)-\(vendor)-\(model)"
        bridgeLock.lock()
        if let hit = cachedVirtualDisplayByKey[cacheKey] {
            bridgeLock.unlock()
            return hit
        }
        bridgeLock.unlock()

        var isVirtual = false
        var pipe: String?
        if let fn = displayInfoDictFn,
           let dict = fn(displayID)?.takeRetainedValue() as? [String: Any] {
            pipe = DisplayRoute.pipe(in: dict["IODisplayLocation"] as? String)
            if let v = dict["kCGDisplayIsVirtualDevice"] as? Bool, v { isVirtual = true }
            else if let v = dict["kCGDisplayIsVirtualDevice"] as? Int, v != 0 { isVirtual = true }
            else if let a = dict["kCGDisplayIsAirPlay"] as? Bool, a { isVirtual = true }
            else if let a = dict["kCGDisplayIsAirPlay"] as? Int, a != 0 { isVirtual = true }
            else if let s = dict["DisplayIsVirtual"] as? Bool, s { isVirtual = true }
            else if let s = dict["DisplayIsVirtual"] as? Int, s != 0 { isVirtual = true }
        }
        bridgeLock.lock()
        cachedPipes[cacheKey] = pipe
        cachedVirtualDisplayByKey[cacheKey] = isVirtual
        bridgeLock.unlock()
        return isVirtual
    }

    func outputPipe(for id: CGDirectDisplayID) -> String? {
        _ = isVirtualOrAirPlayDisplay(id)
        let key = "\(id)-\(CGDisplayVendorNumber(id))-\(CGDisplayModelNumber(id))"
        bridgeLock.lock()
        defer { bridgeLock.unlock() }
        return cachedPipes[key]
    }

    /// Hardware ground truth from IORegistry (`DCPAVServiceProxy` Location="Embedded") —
    /// returns true on MacBooks/iMacs EVEN when WindowServer is in headless `unkn/virt` fallback and `CGDisplayIsBuiltin(1) == 0`!
    func hasEmbeddedInternalDisplay() -> Bool {
        if let cached = cachedHasEmbeddedPanel {
            return cached
        }
        var found = false
        var iter: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter) == KERN_SUCCESS {
            defer { IOObjectRelease(iter) }
            while case let svc = IOIteratorNext(iter), svc != 0 {
                defer { IOObjectRelease(svc) }
                if let loc = IORegistryEntryCreateCFProperty(svc, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
                   loc == "Embedded" {
                    found = true
                    break
                }
            }
        }
        if !found {
            let clcd = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferAP"))
            if clcd != 0 {
                IOObjectRelease(clcd)
                found = true
            }
        }
        cachedHasEmbeddedPanel = found
        return found
    }

    /// Reads AppleClamshellState from a single persistent IOPMrootDomain handle (zero repeated IOServiceGetMatchingService lookups!).
    /// When `forceLiveRead == false` and `HardwareKernelEventMonitor` is active, returns the event-updated cached state (0 Mach IPCs!).
    func isClamshellClosed(forceLiveRead: Bool = false) -> Bool {
        bridgeLock.lock()
        if !forceLiveRead, let cached = cachedClamshellState {
            bridgeLock.unlock()
            return cached
        }
        var root = cachedRootDomain
        if root == 0 {
            root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
            cachedRootDomain = root
        }
        bridgeLock.unlock()

        guard root != 0 else { return false }
        var closed = false
        if let prop = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() {
            if let b = prop as? Bool { closed = b }
            else if let n = prop as? NSNumber { closed = n.boolValue }
        }
        return closed
    }

    /// Pulses IOPMAssertionDeclareUserActivity so powerd wakes panel backlight immediately after hot-unplug.
    func declareDisplayWakeActivity() {
        var assertionID: IOPMAssertionID = 0
        _ = IOPMAssertionDeclareUserActivity(
            "DisplaySwitch Single-Display Failsafe Wake" as CFString,
            kIOPMUserActiveLocal,
            &assertionID
        )
        if assertionID != 0 {
            IOPMAssertionRelease(assertionID)
        }
    }

    struct DisplayHardwareCaps {
        var canRotate: Bool
        var orientation: Int
        var hasHDR: Bool
        var preferHDR: Bool
    }

    /// Fast (<0.05ms) capability query using direct SkyLight C APIs (no heavy MPDisplayMgr allocation on refresh!)
    func queryFastCapabilities(for displayID: CGDirectDisplayID) -> DisplayHardwareCaps {
        let deg = Int(CGDisplayRotation(displayID).rounded())
        let normalizedDeg = ((deg % 360) + 360) % 360
        let hasHDR = supportsHDRFn?(displayID) ?? false
        let isHDR = hasHDR ? (isHDREnabledFn?(displayID) ?? false) : false
        let isBuiltin = cgDisplayIsTrulyBuiltin(displayID)
        return DisplayHardwareCaps(
            canRotate: !isBuiltin,
            orientation: normalizedDeg,
            hasHDR: hasHDR,
            preferHDR: isHDR
        )
    }

    func isHDREnabled(_ displayID: CGDirectDisplayID) -> Bool {
        guard supportsHDRFn?(displayID) ?? false else { return false }
        return isHDREnabledFn?(displayID) ?? false
    }

    struct DisplayHardwareTelemetry {
        var physicalWidthMm: Double = 0
        var physicalHeightMm: Double = 0
        var physicalDiagonalInches: Double = 0
        var nativePanelWidth: Int = 0
        var nativePanelHeight: Int = 0
        var nativePPI: Double = 0
        var transportUpstream: String = ""
        var transportDownstream: String = ""
        var dpLinkRateDescription: String = ""
        var dpLaneCount: Int = 0
        var maxLuminanceNits: Double = 0
        var supportsPQEOTF: Bool = false
        var supportsVRR: Bool = false
        var alphanumericSerial: String = ""
    }

    private static func extractShortDPLinkRate(from description: String) -> String {
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let open = trimmed.firstIndex(of: "("),
           let close = trimmed[open...].firstIndex(of: ")"),
           trimmed.index(after: open) < close {
            let inner = String(trimmed[trimmed.index(after: open)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !inner.isEmpty { return inner }
        }
        for token in ["UHBR20", "UHBR13.5", "UHBR10", "HBR3", "HBR2", "HBR", "RBR"] {
            if trimmed.localizedCaseInsensitiveContains(token) {
                return token
            }
        }
        return trimmed
    }

    /// Formats a compact, user-readable hardware telemetry summary (e.g. `27.0" 4K · 163 PPI · DP 4×HBR2 · HDR400`).
    static func formatHardwareLinkSummary(
        _ t: DisplayHardwareTelemetry,
        hasHDR: Bool,
        isBuiltin: Bool
    ) -> String {
        var parts: [String] = []

        let longEdge = max(t.nativePanelWidth, t.nativePanelHeight)
        let resClass: String = {
            if longEdge >= 7400 { return "8K" }
            if longEdge >= 5800 { return "6K" }
            if longEdge >= 4900 { return "5K" }
            if longEdge >= 3600 { return "4K" }
            if longEdge >= 3200 { return "UWQHD" }
            if longEdge >= 2400 { return isBuiltin ? "2.5K" : "2K" }
            if longEdge >= 1800 { return "1080p" }
            if t.nativePanelWidth > 0 && t.nativePanelHeight > 0 {
                return "\(t.nativePanelWidth)×\(t.nativePanelHeight)"
            }
            return ""
        }()

        if t.physicalDiagonalInches >= 8.0 && t.physicalDiagonalInches <= 120.0 {
            let roundedInt = t.physicalDiagonalInches.rounded()
            let displayDiag = abs(t.physicalDiagonalInches - roundedInt) < 0.12 ? roundedInt : t.physicalDiagonalInches
            let diagStr = String(format: "%.1f\"", displayDiag)
            parts.append(resClass.isEmpty ? diagStr : "\(diagStr) \(resClass)")
        } else if !resClass.isEmpty {
            parts.append(resClass)
        }

        if t.nativePPI >= 50.0 && t.nativePPI <= 600.0 {
            parts.append("\(Int(t.nativePPI.rounded())) PPI")
        }

        if !isBuiltin {
            let shortRate = extractShortDPLinkRate(from: t.dpLinkRateDescription)
            if t.dpLaneCount > 0 && !shortRate.isEmpty {
                if t.transportUpstream == "DP" && t.transportDownstream == "HDMI" {
                    parts.append("DP→HDMI \(t.dpLaneCount)×\(shortRate)")
                } else {
                    parts.append("DP \(t.dpLaneCount)×\(shortRate)")
                }
            } else if !t.transportUpstream.isEmpty || !t.transportDownstream.isEmpty {
                let up = t.transportUpstream.isEmpty ? t.transportDownstream : t.transportUpstream
                let down = t.transportDownstream.isEmpty ? t.transportUpstream : t.transportDownstream
                parts.append(up == down ? up : "\(up)→\(down)")
            }

            if hasHDR || t.supportsPQEOTF {
                if t.maxLuminanceNits >= 950 {
                    parts.append("HDR1000")
                } else if t.maxLuminanceNits >= 550 {
                    parts.append("HDR600")
                } else if t.maxLuminanceNits >= 350 {
                    parts.append("HDR400")
                } else if t.maxLuminanceNits >= 200 {
                    parts.append("HDR \(Int(t.maxLuminanceNits.rounded()))nit")
                } else {
                    parts.append("HDR")
                }
            }

            if t.supportsVRR {
                parts.append("VRR")
            }
        }

        return parts.joined(separator: " · ")
    }

    /// Reads physical panel dimensions (`CGDisplayScreenSize` / `IOMobileFramebufferShim`), native pixel matrix,
    /// DP link rate/lanes (`IOPortTransportStateDisplayPort`), and HDR luminance cleanly with zero IOKit leaks.
    func queryHardwareTelemetry(
        for displayID: CGDirectDisplayID,
        isBuiltin: Bool,
        vendor: UInt32,
        model: UInt32,
        serial: UInt32
    ) -> DisplayHardwareTelemetry {
        var out = DisplayHardwareTelemetry()

        let cgSize = CGDisplayScreenSize(displayID)
        if cgSize.width.isFinite && cgSize.height.isFinite && cgSize.width > 50 && cgSize.height > 50 {
            out.physicalWidthMm = Double(cgSize.width)
            out.physicalHeightMm = Double(cgSize.height)
        }

        // 1. Read IOMobileFramebufferShim DisplayAttributes & Transport (strictly leak-free)
        let expectedPipe = isBuiltin ? nil : outputPipe(for: displayID)
        var fbIter: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferShim"), &fbIter) == KERN_SUCCESS {
            defer { IOObjectRelease(fbIter) }
            while case let svc = IOIteratorNext(fbIter), svc != 0 {
                defer { IOObjectRelease(svc) }
                let isExt = IORegistryEntryCreateCFProperty(svc, "external" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool ?? false
                if isBuiltin {
                    guard !isExt else { continue }
                } else {
                    guard isExt else { continue }
                }

                if let expectedPipe, expectedPipe != DisplayRoute.pipe(of: svc) { continue }
                guard let dispAttrs = IORegistryEntryCreateCFProperty(svc, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] else {
                    continue
                }
                if !isBuiltin {
                    guard let prod = dispAttrs["ProductAttributes"] as? [String: Any] else { continue }
                    let pVendor = (prod["LegacyManufacturerID"] as? NSNumber)?.uint32Value ?? 0
                    let pModel = (prod["ProductID"] as? NSNumber)?.uint32Value ?? 0
                    let pSerial = (prod["SerialNumber"] as? NSNumber)?.uint32Value ?? 0
                    guard pVendor == vendor && pModel == model
                        && (serial == 0 || pSerial == 0 || pSerial == serial) else {
                        continue
                    }
                    if let alpha = prod["AlphanumericSerialNumber"] as? String {
                        out.alphanumericSerial = alpha.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }

                if out.physicalWidthMm <= 50,
                   let cmW = (dispAttrs["MaxHorizontalImageSize"] as? NSNumber)?.doubleValue, cmW > 5 {
                    out.physicalWidthMm = cmW * 10.0
                }
                if out.physicalHeightMm <= 50,
                   let cmH = (dispAttrs["MaxVerticalImageSize"] as? NSNumber)?.doubleValue, cmH > 5 {
                    out.physicalHeightMm = cmH * 10.0
                }
                if let natW = (dispAttrs["NativeFormatHorizontalPixels"] as? NSNumber)?.intValue, natW > 0 {
                    out.nativePanelWidth = natW
                }
                if let natH = (dispAttrs["NativeFormatVerticalPixels"] as? NSNumber)?.intValue, natH > 0 {
                    out.nativePanelHeight = natH
                }
                if let lum = dispAttrs["Luminance"] as? [String: Any],
                   let rawMax = (lum["Max"] as? NSNumber)?.doubleValue, rawMax > 0 {
                    // Apple DCP stores DisplayAttributes.Luminance.Max in 16.16 fixed-point (e.g. 26214400 -> 400.0 nits)
                    out.maxLuminanceNits = (rawMax > 10_000.0) ? (rawMax / 65536.0) : rawMax
                }
                if let pq = (dispAttrs["SupportsPQEOTF"] as? NSNumber)?.boolValue {
                    out.supportsPQEOTF = pq
                }
                if let vrr = (dispAttrs["SupportsVariableRefreshRate"] as? NSNumber)?.boolValue {
                    out.supportsVRR = vrr
                }
                if let transport = IORegistryEntryCreateCFProperty(svc, "Transport" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] {
                    out.transportUpstream = (transport["Upstream"] as? String) ?? ""
                    out.transportDownstream = (transport["Downstream"] as? String) ?? ""
                }
                break
            }
        }

        // 2. Read IOPortTransportStateDisplayPort active link rate & lane count for external displays (strictly leak-free)
        if !isBuiltin {
            var dpIter: io_iterator_t = 0
            if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPortTransportStateDisplayPort"), &dpIter) == KERN_SUCCESS {
                defer { IOObjectRelease(dpIter) }
                var fallbackRate = ""
                var fallbackLanes = 0
                var activeDPCount = 0

                while case let svc = IOIteratorNext(dpIter), svc != 0 {
                    defer { IOObjectRelease(svc) }
                    let isActive = (IORegistryEntryCreateCFProperty(svc, "Active" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.boolValue ?? false
                    guard isActive else { continue }

                    let rateDesc = (IORegistryEntryCreateCFProperty(svc, "LinkRateDescription" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String) ?? ""
                    let lanes = (IORegistryEntryCreateCFProperty(svc, "LaneCount" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue ?? 0
                    guard lanes > 0 || !rateDesc.isEmpty else { continue }
                    activeDPCount += 1
                    fallbackRate = rateDesc
                    fallbackLanes = lanes

                    var matchedThisDisplay = false
                    if let meta = IORegistryEntryCreateCFProperty(svc, "Metadata" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] {
                        if let edidData = meta["EDID"] as? Data,
                           let ident = DDCPacketCodec.extractEDIDIdentity(from: edidData) {
                            if ident.vendor == vendor && ident.model == model
                                && (serial == 0 || ident.serial == 0 || ident.serial == serial) {
                                matchedThisDisplay = true
                            }
                        } else if let prodID = (meta["ProductID"] as? NSNumber)?.uint32Value, prodID == model {
                            matchedThisDisplay = true
                        }
                    }

                    if matchedThisDisplay {
                        out.dpLinkRateDescription = rateDesc
                        out.dpLaneCount = lanes
                        break
                    }
                }

                if out.dpLaneCount == 0 && activeDPCount == 1 {
                    out.dpLinkRateDescription = fallbackRate
                    out.dpLaneCount = fallbackLanes
                }
            }
        }

        if out.physicalWidthMm > 50 && out.physicalHeightMm > 50 {
            out.physicalDiagonalInches = hypot(out.physicalWidthMm, out.physicalHeightMm) / 25.4
        }
        if out.physicalWidthMm > 50 && out.nativePanelWidth > 0 {
            out.nativePPI = Double(out.nativePanelWidth) / (out.physicalWidthMm / 25.4)
        }
        return out
    }

    func redetectDisplays() {
        detectDisplaysFn?()
    }

    @discardableResult
    func setUnderscan(_ amount: Float, for displayID: CGDirectDisplayID) -> Bool {
        guard let fn = setUnderscanFn else { return false }
        return fn(displayID, max(0.0, min(0.25, amount))) == .success
    }

    /// Queries Apple Silicon SkyLight's live hardware output link formats (RGB vs YCbCr, Full vs Limited, 8/10/12-bit, SDR/HDR)
    /// for the display's active mode. Returns nil on platforms/displays that do not expose output link descriptions.
    func queryOutputColorLinks(for displayID: CGDirectDisplayID) -> (modes: [SLSLinkDescription], currentIndex: Int)? {
        guard let countFn = getOutputModeCountFn, let linksFn = getOutputModeLinksFn else { return nil }
        var curModeNum: Int32 = -1
        guard CGSGetCurrentDisplayMode(displayID, &curModeNum) == .success, curModeNum >= 0 else { return nil }

        var rawCount: Int32 = 0
        guard countFn(displayID, curModeNum, &rawCount) == .success, rawCount > 0, rawCount <= 64 else { return nil }

        var count = rawCount
        var curIdx: Int32 = -1
        var descs = [SLSLinkDescription](
            repeating: SLSLinkDescription(bitDepth: 0, range: 0, eotf: 0, pixelEncoding: 0),
            count: Int(rawCount)
        )
        let err = linksFn(displayID, curModeNum, &descs, &count, &curIdx)
        guard err == .success, count > 0 else { return nil }
        return (Array(descs.prefix(Int(count))), Int(curIdx))
    }

    /// Applies a live `SLSLinkDescription` (e.g. HDMI YCbCr444 Limited -> RGB Full Range) via `.permanently`
    /// so macOS WindowServer switches immediately without rebooting AND remembers the choice across sleep/wake.
    func configureOutputColorLink(_ link: SLSLinkDescription, for displayID: CGDirectDisplayID) -> CGError {
        guard let cfgFn = configureOutputModeFn else { return .notImplemented }
        var configRef: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&configRef)
        guard beginErr == .success, let cfg = configRef else { return beginErr }

        let setErr = cfgFn(cfg, displayID, link)
        guard setErr == .success else {
            CGCancelDisplayConfiguration(cfg)
            return setErr
        }
        return CGCompleteDisplayConfiguration(cfg, .permanently)
    }

    /// Reads Apple Silicon `IOMobileFramebufferShim` `DisplayAttributes.ProductAttributes` (`LegacyManufacturerID`, `ProductID`, `SerialNumber`).
    private static func readFramebufferProductAttributes(_ svc: io_service_t) -> (vendor: UInt32, model: UInt32, serial: UInt32)? {
        guard let dispAttrs = IORegistryEntryCreateCFProperty(svc, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
              let prod = dispAttrs["ProductAttributes"] as? [String: Any] else {
            return nil
        }
        let vendor = (prod["LegacyManufacturerID"] as? NSNumber)?.uint32Value ?? 0
        let model = (prod["ProductID"] as? NSNumber)?.uint32Value ?? 0
        let serial = (prod["SerialNumber"] as? NSNumber)?.uint32Value ?? 0
        guard vendor != 0 || model != 0 else { return nil }
        return (vendor, model, serial)
    }

    /// Pure IORegistry live external link check via `IOMobileFramebufferShim` (`DisplayAttributes` is only present on
    /// currently connected external pipes). Returns `nil` only if the driver class is unavailable on this host.
    func hasActiveExternalFramebuffer(vendor: UInt32, model: UInt32, serial: UInt32 = 0, pipe: String? = nil) -> Bool? {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferShim"), &iter) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iter) }

        var sawExternalShim = false
        var anyConnectedExternal = false
        while case let svc = IOIteratorNext(iter), svc != 0 {
            defer { IOObjectRelease(svc) }
            let isExt = IORegistryEntryCreateCFProperty(svc, "external" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool ?? false
            guard isExt else { continue }
            sawExternalShim = true
            if let pipe, DisplayRoute.pipe(of: svc) != pipe { continue }
            guard let attrs = Self.readFramebufferProductAttributes(svc) else { continue }
            anyConnectedExternal = true
            if vendor == 0 {
                return true
            }
            if attrs.vendor == vendor && attrs.model == model {
                if serial == 0 || attrs.serial == 0 || attrs.serial == serial {
                    return true
                }
            }
        }
        guard sawExternalShim else { return nil }
        return anyConnectedExternal && vendor == 0
    }

    /// Per-display DP-to-HDMI active adapter check via `IOMobileFramebufferShim` `Transport` + `ProductAttributes`.
    func isDPToHDMIAdapter(vendor: UInt32 = 0, model: UInt32 = 0, serial: UInt32 = 0, pipe: String? = nil) -> Bool {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferShim"), &iter) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iter) }

        var matchedSpecific = false
        var specificIsAdapter = false
        var anyExternalIsAdapter = false

        while case let svc = IOIteratorNext(iter), svc != 0 {
            defer { IOObjectRelease(svc) }
            let isExt = IORegistryEntryCreateCFProperty(svc, "external" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool ?? false
            guard isExt else { continue }
            if let pipe, DisplayRoute.pipe(of: svc) != pipe { continue }
            let transport = IORegistryEntryCreateCFProperty(svc, "Transport" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any]
            let up = (transport?["Upstream"] as? String) ?? ""
            let down = (transport?["Downstream"] as? String) ?? ""
            let isAdapter = (up == "DP" && down == "HDMI")

            if let attrs = Self.readFramebufferProductAttributes(svc) {
                if isAdapter { anyExternalIsAdapter = true }
                if vendor != 0 && attrs.vendor == vendor && attrs.model == model
                    && (serial == 0 || attrs.serial == 0 || attrs.serial == serial) {
                    matchedSpecific = true
                    if isAdapter { specificIsAdapter = true }
                }
            } else if isAdapter {
                anyExternalIsAdapter = true
            }
        }
        return matchedSpecific ? specificIsAdapter : (vendor == 0 && anyExternalIsAdapter)
    }

    /// Hold all candidate handles until uniqueness is established, then release every
    /// one. Never broadcast one display's temporal dithering preference to siblings.
    private func withFramebuffers(vendor: UInt32?, model: UInt32?, serial: UInt32?, pipe: String?,
                                  _ action: ([io_service_t]) -> Bool) -> Bool {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferShim"), &iter) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iter) }
        var matches = [io_service_t]()
        defer { for item in matches { IOObjectRelease(item) } }
        while case let svc = IOIteratorNext(iter), svc != 0 {
            defer { IOObjectRelease(svc) }
            guard IORegistryEntryCreateCFProperty(svc, "external" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool == true,
                  let attrs = Self.readFramebufferProductAttributes(svc) else { continue }
            if let pipe, DisplayRoute.pipe(of: svc) != pipe { continue }
            if let vendor, let model {
                let wanted = EDIDIdentity(vendor, model, serial ?? 0)
                guard wanted.compatible(with: EDIDIdentity(attrs.vendor, attrs.model, attrs.serial)) else { continue }
            }
            if IOObjectRetain(svc) == KERN_SUCCESS { matches.append(svc) }
        }
        guard !matches.isEmpty, vendor == nil || matches.count == 1 else { return false }
        return action(matches)
    }

    func isExternalDitherDisabled(vendor: UInt32? = nil, model: UInt32? = nil,
                                  serial: UInt32? = nil, pipe: String? = nil) -> Bool {
        withFramebuffers(vendor: vendor, model: model, serial: serial, pipe: pipe) { targets in
            targets.allSatisfy {
                IORegistryEntryCreateCFProperty($0, "enableDither" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool == false
            }
        }
    }

    @discardableResult
    func setExternalDitherDisabled(_ disabled: Bool, vendor: UInt32? = nil, model: UInt32? = nil,
                                   serial: UInt32? = nil, pipe: String? = nil) -> Bool {
        withFramebuffers(vendor: vendor, model: model, serial: serial, pipe: pipe) { targets in
            let val: CFBoolean = disabled ? kCFBooleanFalse : kCFBooleanTrue
            return targets.map { IORegistryEntrySetCFProperty($0, "enableDither" as CFString, val) }.allSatisfy { $0 == KERN_SUCCESS }
        }
    }

    @discardableResult
    func setHDR(_ enabled: Bool, for displayID: CGDirectDisplayID) -> Bool {
        if let fn = setHDREnabledFn, fn(displayID, enabled) == .success {
            return true
        }
        return withMPDisplay(for: displayID) { d in
            guard d.responds(to: selSetPreferHDR),
                  let m = class_getInstanceMethod(type(of: d), selSetPreferHDR) else { return false }
            typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(method_getImplementation(m), to: Setter.self)(d, selSetPreferHDR, enabled)
            return true
        } ?? false
    }

    @discardableResult
    func setOrientation(_ degrees: Int, for displayID: CGDirectDisplayID) -> Bool {
        guard [0, 90, 180, 270].contains(degrees) else { return false }
        return withMPDisplay(for: displayID) { d in
            guard d.responds(to: selSetOrientation),
                  let m = class_getInstanceMethod(type(of: d), selSetOrientation) else { return false }
            typealias Setter = @convention(c) (AnyObject, Selector, Int32) -> Void
            unsafeBitCast(method_getImplementation(m), to: Setter.self)(d, selSetOrientation, Int32(degrees))
            return true
        } ?? false
    }

    private func withMPDisplay<T>(for displayID: CGDirectDisplayID, body: (NSObject) -> T) -> T? {
        guard let mpMgrClass else { return nil }
        let mgr = mpMgrClass.init()
        guard mgr.responds(to: selDisplays),
              let list = mgr.value(forKey: "displays") as? [NSObject] else { return nil }
        let selDisplayID = NSSelectorFromString("displayID")
        for item in list {
            guard item.responds(to: selDisplayID) else { continue }
            if let num = item.value(forKey: "displayID") as? NSNumber, num.uint32Value == displayID {
                return body(item)
            }
        }
        return nil
    }
}

// MARK: - 2. Single-Bus Serialized EDID-Matched Apple Silicon DDC/CI Controller + CoreAudio Awareness

enum DDCInputSource: UInt16, CaseIterable, Identifiable {
    case hdmi1 = 0x11
    case hdmi2 = 0x12
    case dp1   = 0x0F
    case dp2   = 0x10
    case usbc  = 0x1B

    var id: UInt16 { rawValue }
    var label: String {
        switch self {
        case .hdmi1: return "HDMI 1"
        case .hdmi2: return "HDMI 2"
        case .dp1:   return "DP 1"
        case .dp2:   return "DP 2"
        case .usbc:  return "USB-C"
        }
    }

    static func label(for rawCode: UInt16) -> String {
        switch rawCode {
        case 0x0F: return "DP 1"
        case 0x10: return "DP 2"
        case 0x11: return "HDMI 1"
        case 0x12: return "HDMI 2/USB-C"
        case 0x13: return "HDMI 3"
        case 0x1B: return "USB-C"
        default:   return String(format: "源 0x%02X", rawCode)
        }
    }
}

struct DDCVCPReply: Equatable {
    let code: UInt8
    let maxValue: UInt16
    let currentValue: UInt16
}

struct EDIDIdentity: Equatable {
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
}

enum DDCPacketCodec {
    static func encodeGetVCP(code: UInt8) -> [UInt8] {
        let chk: UInt8 = 0x6E ^ 0x51 ^ 0x82 ^ 0x01 ^ code
        return [0x82, 0x01, code, chk]
    }

    static func encodeSetVCP(code: UInt8, value: UInt16) -> [UInt8] {
        let highByte = UInt8((value >> 8) & 0xFF)
        let lowByte = UInt8(value & 0xFF)
        let chk: UInt8 = 0x6E ^ 0x51 ^ 0x84 ^ 0x03 ^ code ^ highByte ^ lowByte
        return [0x84, 0x03, code, highByte, lowByte, chk]
    }

    static func encodeCapabilitiesRequest(offset: UInt16) -> [UInt8] {
        let hi = UInt8((offset >> 8) & 0xFF)
        let lo = UInt8(offset & 0xFF)
        let chk: UInt8 = 0x6E ^ 0x51 ^ 0x83 ^ 0xF3 ^ hi ^ lo
        return [0x83, 0xF3, hi, lo, chk]
    }

    /// Decodes a VESA DDC/CI `0xE3` Capabilities Reply chunk with header, opcode, offset, and XOR checksum checks.
    /// Returns the raw ASCII fragment (empty array means cleanly reached end-of-string), or `nil` on invalid/corrupted packet.
    static func decodeCapabilitiesReply(_ reply: [UInt8], expectedOffset: UInt16) -> [UInt8]? {
        guard reply.count >= 6 else { return nil }
        guard reply[0] == 0x6E else { return nil }
        guard (reply[1] & 0x80) != 0 else { return nil }
        let payloadLen = Int(reply[1] & 0x7F)
        guard payloadLen >= 3, reply.count >= payloadLen + 3 else { return nil }
        guard reply[2] == 0xE3 else { return nil }
        let replyOffset = (UInt16(reply[3]) << 8) | UInt16(reply[4])
        guard replyOffset == expectedOffset else { return nil }

        let chkIndex = 2 + payloadLen
        var bodyXor: UInt8 = 0
        for i in 0..<chkIndex {
            bodyXor ^= reply[i]
        }
        guard reply[chkIndex] == (0x50 ^ bodyXor) || reply[chkIndex] == (0x6F ^ bodyXor) else {
            return nil
        }
        if payloadLen == 3 {
            return []
        }
        return Array(reply[5..<chkIndex])
    }

    /// Parses supported VCP `0x60` input-source codes from an MCCS `0xF3` capabilities string
    /// (e.g. `...vcp(... 60(11 12 0F 10) FF)` -> `[0x11, 0x12, 0x0F, 0x10]`).
    static func parseCapabilitiesInputCodes(from capString: String) -> [UInt16] {
        // Locate top-level `vcp(...)` body if present; fall back to full string for unit fragments like `60(11 12 0F 10)`
        let searchRange: Substring
        if let vcpRange = capString.range(of: "vcp(", options: [.caseInsensitive]) {
            var depth = 1
            var idx = vcpRange.upperBound
            var endIdx = capString.endIndex
            while idx < capString.endIndex {
                let ch = capString[idx]
                if ch == "(" {
                    depth += 1
                } else if ch == ")" {
                    depth -= 1
                    if depth == 0 {
                        endIdx = idx
                        break
                    }
                }
                idx = capString.index(after: idx)
            }
            searchRange = capString[vcpRange.upperBound..<endIdx]
        } else {
            searchRange = capString[...]
        }

        // Scan top-level tokens inside `vcp(...)` so nested `CC(... 60 ...)` values never false-match VCP `60(...)`
        var depth = 0
        var token = ""
        var i = searchRange.startIndex
        while i < searchRange.endIndex {
            let ch = searchRange[i]
            if depth == 0 {
                if ch == "(" {
                    let normalized = token.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    token = ""
                    let bodyStart = searchRange.index(after: i)
                    var subDepth = 1
                    var j = bodyStart
                    var bodyEnd = searchRange.endIndex
                    while j < searchRange.endIndex {
                        let cj = searchRange[j]
                        if cj == "(" {
                            subDepth += 1
                        } else if cj == ")" {
                            subDepth -= 1
                            if subDepth == 0 {
                                bodyEnd = j
                                break
                            }
                        }
                        j = searchRange.index(after: j)
                    }
                    if normalized == "60" {
                        let body = searchRange[bodyStart..<bodyEnd]
                        var codes: [UInt16] = []
                        var seen = Set<UInt16>()
                        for rawTok in body.split(whereSeparator: { $0.isWhitespace || $0 == "," }) {
                            if let val = UInt16(rawTok, radix: 16), val > 0, seen.insert(val).inserted {
                                codes.append(val)
                            }
                        }
                        return codes
                    }
                    i = (bodyEnd < searchRange.endIndex) ? searchRange.index(after: bodyEnd) : searchRange.endIndex
                    continue
                } else if ch.isWhitespace || ch == "," {
                    token = ""
                } else {
                    token.append(ch)
                }
            } else {
                if ch == "(" { depth += 1 }
                else if ch == ")" { depth = max(0, depth - 1) }
            }
            i = searchRange.index(after: i)
        }
        return []
    }

    /// Strict VESA DDC/CI 1.1 VCP Feature Reply decoder with header, result code, VCP code, and XOR checksum validation.
    /// Rejects all-zero, all-0xFF, truncated, error, mismatched-VCP, and corrupted frames.
    static func decodeVCPReply(_ reply: [UInt8], expectedCode: UInt8) -> DDCVCPReply? {
        guard reply.count >= 11 else { return nil }
        guard reply[0] == 0x6E else { return nil }
        guard (reply[1] & 0x80) != 0 else { return nil }
        let payloadLen = Int(reply[1] & 0x7F)
        guard payloadLen >= 8, reply.count >= payloadLen + 3 else { return nil }
        guard reply[2] == 0x02 else { return nil }          // VCP Feature Reply opcode
        guard reply[3] == 0x00 else { return nil }          // 0x00 = No Error (0x01 = Unsupported)
        guard reply[4] == expectedCode else { return nil }  // Must match requested VCP code

        // Verify XOR checksum across header + payload: standard host addr 0x50 (some firmware uses 0x6F)
        var bodyXor: UInt8 = 0
        for i in 0..<10 {
            bodyXor ^= reply[i]
        }
        let expectedChk50 = 0x50 ^ bodyXor
        let expectedChk6F = 0x6F ^ bodyXor
        guard reply[10] == expectedChk50 || reply[10] == expectedChk6F else { return nil }

        let maxVal = (UInt16(reply[6]) << 8) | UInt16(reply[7])
        let curVal = (UInt16(reply[8]) << 8) | UInt16(reply[9])
        // Non-continuous VCPs (Color Preset 0x14, Audio Mute 0x8D: 1=mute/2=unmute, Input 0x60, Power 0xD6) may report
        // maxVal=0 or maxVal=1; never clamp curVal to maxVal or reject maxVal==0 on NC features!
        let isNonContinuous = (expectedCode == AppleSiliconDDC.vcpColorPreset
            || expectedCode == AppleSiliconDDC.vcpDisplayApplication
            || expectedCode == AppleSiliconDDC.vcpAudioMute
            || expectedCode == AppleSiliconDDC.vcpInputSource
            || expectedCode == AppleSiliconDDC.vcpPowerMode)
        if !isNonContinuous {
            guard maxVal > 0 else { return nil }
            return DDCVCPReply(code: expectedCode, maxValue: maxVal, currentValue: min(curVal, maxVal))
        }
        return DDCVCPReply(code: expectedCode, maxValue: maxVal, currentValue: curVal)
    }

    static func scaleToVCP(ratio: Double, maxValue: UInt16) -> UInt16 {
        let clamped = max(0.0, min(1.0, ratio))
        let maxV = max(UInt16(1), maxValue)
        return UInt16(max(0, min(Int(maxV), Int((clamped * Double(maxV)).rounded()))))
    }

    static func normalizeFromVCP(current: UInt16, maxValue: UInt16) -> Double {
        let maxV = Double(max(UInt16(1), maxValue))
        return max(0.0, min(1.0, Double(current) / maxV))
    }

    static func extractEDIDIdentity(from data: Data) -> EDIDIdentity? {
        guard data.count >= 16 else { return nil }
        let vendor = UInt32((UInt16(data[8]) << 8) | UInt16(data[9]))
        let model = UInt32(UInt16(data[10]) | (UInt16(data[11]) << 8))
        let serial = UInt32(data[12])
            | (UInt32(data[13]) << 8)
            | (UInt32(data[14]) << 16)
            | (UInt32(data[15]) << 24)
        return EDIDIdentity(vendor: vendor, model: model, serial: serial)
    }
}

struct DDCDisplayCapabilities: Equatable {
    var isResponsive: Bool = false
    var supportsVolume: Bool = false
    var brightnessMax: UInt16 = 100
    var contrastMax: UInt16 = 100
    var volumeMax: UInt16 = 100
    var lastReadBrightness: Double? = nil
    var lastReadContrast: Double? = nil
    var lastReadVolume: Double? = nil
    var lastReadMuted: Bool? = nil
    var consecutiveWriteFailures: Int = 0
    var currentInputSource: UInt16? = nil
    var supportedInputSources: [UInt16] = []
    var currentColorPreset: UInt16? = nil
    /// VCP 0xDC (Display Application / picture preset). 0x00 = standard; any other value means a vendor preset
    /// such as DCI-P3 / sRGB / Movie is active, which locks its own white point and ignores the 0x14 register.
    var currentDisplayApplication: UInt16? = nil

    /// True when the monitor reports a vendor picture preset (0xDC != 0), so 0x14 is only a stale stored value.
    var isVendorPicturePresetActive: Bool {
        guard let app = currentDisplayApplication else { return false }
        return app != 0x00
    }

    var hardwareColorPresetWarning: String? {
        // Vendor presets (DCI-P3, sRGB, Movie...) lock the white point and usually hide the OSD color temp menu;
        // the leftover 0x14 value does NOT apply, so never warn in that case.
        if isVendorPicturePresetActive { return nil }
        switch currentColorPreset {
        case 0x08:
            return "显示器色温寄存器为 9300K（偏冷），若显示器菜单可调色温，建议改为 6500K / 标准"
        case 0x04:
            return "显示器色温寄存器为 5000K（偏暖），若显示器菜单可调色温，建议改为 6500K / 标准"
        default:
            return nil
        }
    }
}

final class AppleSiliconDDC {
    static let shared = AppleSiliconDDC()

    static let vcpBrightness: UInt8  = 0x10
    static let vcpContrast: UInt8    = 0x12
    static let vcpColorPreset: UInt8 = 0x14
    static let vcpDisplayApplication: UInt8 = 0xDC
    static let vcpInputSource: UInt8 = 0x60
    static let vcpVolume: UInt8      = 0x62
    static let vcpAudioMute: UInt8   = 0x8D
    static let vcpPowerMode: UInt8   = 0xD6

    private static let i2cBusyError: UInt32 = 0xE011_4000
    private static let i2cHardTimeoutError: UInt32 = 0xE011_4103
    private static let minInterCommandPacingSec: CFAbsoluteTime = 0.085

    private typealias CreateWithServiceFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias CopyEDIDFn = @convention(c) (CFTypeRef, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn
    private typealias WriteI2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutablePointer<UInt8>, UInt32) -> IOReturn
    private typealias ReadI2CFn  = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutablePointer<UInt8>, UInt32) -> IOReturn

    private let createAVFn: CreateWithServiceFn?
    private let copyEDIDFn: CopyEDIDFn?
    private let writeI2CFn: WriteI2CFn?
    private let readI2CFn: ReadI2CFn?

    /// Single serial I2C bus queue — ALL VCP reads and VCP writes are serialized here (zero I2C race!)
    private let ddcBusQueue = DispatchQueue(label: "io.github.Jrdgr-FE.DisplaySwitch.ddc-bus", qos: .userInteractive)
    private let busQueueKey = DispatchSpecificKey<Bool>()
    /// Dedicated fast IORegistry/EDID enumeration queue — never blocked behind 4.5s HDMI I2C VCP timeouts!
    private let edidCacheQueue = DispatchQueue(label: "io.github.Jrdgr-FE.DisplaySwitch.edid-cache", qos: .userInitiated)
    private let edidCacheQueueKey = DispatchSpecificKey<Bool>()

    private var pendingWorkItems: [String: DispatchWorkItem] = [:]
    private struct Endpoint {
        let route: DisplayRoute
        let av: CFTypeRef
        let edid: Data?
    }
    private var endpoints = [Endpoint]()
    private var bindings = [Int: DisplayRoute]()
    private var capsByKey: [String: DDCDisplayCapabilities] = [:]
    private var partialCapsByKey: [String: DDCDisplayCapabilities] = [:]
    private var probingKeys: Set<String> = []
    private var everResponsiveKeys: Set<String> = []
    private var lastNegativeProbeAtByKey: [String: CFAbsoluteTime] = [:]
    private var pendingRetryKeys: Set<String> = []
    private var negativeProbeCountByKey: [String: Int] = [:]
    private var lastBusCommandAt: CFAbsoluteTime = 0
    private var cacheGeneration: UInt64 = 0
    /// Bumped ONLY when DDC capabilities are actually cleared (real hotplug / wake). A pure resolution change bumps
    /// `cacheGeneration` (service handles) but must NOT discard an in-flight probe result, or the probe key gets stuck.
    private var session = DDCSession()
    private var capsGeneration: UInt64 { session.connection }

    private func snapshot(_ key: String) -> DDCSession.Sample {
        lock.lock()
        defer { lock.unlock() }
        return session.sample(key)
    }
    private func isCurrent(_ sample: DDCSession.Sample, key: String, code: UInt8) -> Bool {
        let live = snapshot(key)
        return code == Self.vcpBrightness ? sample == live : sample.connection == live.connection
    }
    private var lastBrightnessWriteAtByKey: [String: CFAbsoluteTime] = [:]
    private var lastCacheRebuildAt: CFAbsoluteTime = 0
    private var lastCacheRebuildGen: UInt64 = 0
    private let lock = NSLock()

    /// Invoked on main queue whenever probe finishes or DDC degrades due to consecutive write failures.
    var onCapabilitiesUpdated: ((UInt32, UInt32, UInt32, Int, DDCDisplayCapabilities) -> Void)?

    private init() {
        ddcBusQueue.setSpecific(key: busQueueKey, value: true)
        edidCacheQueue.setSpecific(key: edidCacheQueueKey, value: true)
        let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
        self.createAVFn = handle.flatMap { dlsym($0, "IOAVServiceCreateWithService") }.map { unsafeBitCast($0, to: CreateWithServiceFn.self) }
        self.copyEDIDFn = handle.flatMap { dlsym($0, "IOAVServiceCopyEDID") }.map { unsafeBitCast($0, to: CopyEDIDFn.self) }
        self.writeI2CFn = handle.flatMap { dlsym($0, "IOAVServiceWriteI2C") }.map { unsafeBitCast($0, to: WriteI2CFn.self) }
        self.readI2CFn  = handle.flatMap { dlsym($0, "IOAVServiceReadI2C") }.map { unsafeBitCast($0, to: ReadI2CFn.self) }
        edidCacheQueue.async { [weak self] in
            self?.rebuildServiceCacheFast(force: true)
        }
    }

    var isSupported: Bool { createAVFn != nil && writeI2CFn != nil }

    private func runOnBusSync<T>(_ work: () -> T) -> T {
        if DispatchQueue.getSpecific(key: busQueueKey) == true {
            return work()
        }
        return ddcBusQueue.sync(execute: work)
    }

    private func runOnEdidCacheSync<T>(_ work: () -> T) -> T {
        if DispatchQueue.getSpecific(key: edidCacheQueueKey) == true {
            return work()
        }
        return edidCacheQueue.sync(execute: work)
    }

    private func displayKey(vendor: UInt32, model: UInt32, serial: UInt32, routeID: Int) -> String {
        "\(vendor)-\(model)-s\(serial)-d\(routeID)"
    }

    /// Keys are live CGDisplayIDs. Enumeration order never identifies an I2C bus.
    func register(_ targets: [Int: DisplayRoute]) {
        lock.lock()
        defer { lock.unlock() }
        guard bindings != targets else { return }
        bindings = targets
        clearCacheLocked(clearCaps: true)
    }

    func invalidateCache(clearCaps: Bool = true, rebuild: Bool = true) {
        lock.lock()
        if clearCaps { bindings.removeAll() }
        clearCacheLocked(clearCaps: clearCaps)
        lock.unlock()
        guard rebuild else { return }
        edidCacheQueue.async { [weak self] in
            self?.rebuildServiceCacheFast(force: true)
        }
    }

    private func clearCacheLocked(clearCaps: Bool) {
        cacheGeneration &+= 1
        endpoints.removeAll()
        lastCacheRebuildAt = 0
        if clearCaps {
            session.reset()
            lastBrightnessWriteAtByKey.removeAll()
            for item in pendingWorkItems.values { item.cancel() }
            pendingWorkItems.removeAll()
            capsByKey.removeAll()
            partialCapsByKey.removeAll()
            probingKeys.removeAll()
            lastNegativeProbeAtByKey.removeAll()
            pendingRetryKeys.removeAll()
            negativeProbeCountByKey.removeAll()
        }
    }

    private func rebuildServiceCacheFast(force: Bool = false) {
        runOnEdidCacheSync {
            guard let createAVFn else { return }

            lock.lock()
            let now = CFAbsoluteTimeGetCurrent()
            let startGen = cacheGeneration
            if !force && lastCacheRebuildGen == startGen && (now - lastCacheRebuildAt) < 0.35 {
                lock.unlock()
                return
            }
            lock.unlock()

            var discovered = [Endpoint]()

            var iter: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter) == KERN_SUCCESS else {
                return
            }
            defer { IOObjectRelease(iter) }

            while case let svc = IOIteratorNext(iter), svc != 0 {
                defer { IOObjectRelease(svc) }
                var props: Unmanaged<CFMutableDictionary>?
                if IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                   let dict = props?.takeRetainedValue() as? [String: Any],
                   (dict["Location"] as? String) == "External",
                   let av = createAVFn(kCFAllocatorDefault, svc)?.takeRetainedValue() {
                    var raw: Data?
                    if let copyEDIDFn {
                        var edidRef: Unmanaged<CFData>?
                        if copyEDIDFn(av, &edidRef) == KERN_SUCCESS {
                            raw = edidRef?.takeRetainedValue() as Data?
                        }
                    }
                    let id = raw.flatMap(DDCPacketCodec.extractEDIDIdentity)
                    let route = DisplayRoute(pipe: DisplayRoute.pipe(of: svc), identity: id)
                    discovered.append(Endpoint(route: route, av: av, edid: id == nil ? nil : raw))
                }
            }

            lock.lock()
            if cacheGeneration == startGen {
                endpoints = discovered
                lastCacheRebuildAt = CFAbsoluteTimeGetCurrent()
                lastCacheRebuildGen = startGen
            }
            lock.unlock()
        }
    }

    /// Fast (<0.1ms) live IORegistry check: returns true ONLY if an external physical link is currently plugged in.
    /// Prefers pure IORegistry `IOMobileFramebufferShim` `DisplayAttributes` (zero `IOAVService` main-thread IPC, serial-aware,
    /// zero Mach port leak); falls back to serialized `DCPAVServiceProxy` cache if needed.
    func hasLiveExternalHardwareLink(vendor: UInt32, model: UInt32, serial: UInt32 = 0, pipe: String? = nil) -> Bool {
        guard isSupported else { return true }
        if let fbAlive = SkyLightBridge.shared.hasActiveExternalFramebuffer(vendor: vendor, model: model, serial: serial, pipe: pipe) {
            return fbAlive
        }
        rebuildServiceCacheFast(force: false)
        lock.lock()
        defer { lock.unlock() }
        if vendor == 0 { return !endpoints.isEmpty }
        let id = EDIDIdentity(vendor, model, serial)
        return endpoints.contains { (pipe == nil || pipe == $0.route.pipe) && $0.route.identity?.compatible(with: id) == true }
    }

    private func cachedEndpoint(_ id: EDIDIdentity, _ routeID: Int?) -> Endpoint? {
        lock.lock()
        defer { lock.unlock() }
        let target: DisplayRoute
        let peers: [DisplayRoute]
        if let routeID {
            guard let live = bindings[routeID], live.identity == id else { return nil }
            target = live
            peers = Array(bindings.values)
        } else {
            // Read-only legacy preference migration before the first live inventory.
            target = DisplayRoute(pipe: nil, identity: id)
            peers = [target]
        }
        guard let index = target.match(in: endpoints.map(\.route), peers: peers) else { return nil }
        return endpoints[index]
    }

    func readCachedRawEDID(vendor: UInt32, model: UInt32, serial: UInt32 = 0, routeID: Int? = nil) -> Data? {
        guard isSupported else { return nil }
        let id = EDIDIdentity(vendor, model, serial)
        if let hit = cachedEndpoint(id, routeID) { return hit.edid }
        rebuildServiceCacheFast(force: false)
        return cachedEndpoint(id, routeID)?.edid
    }

    func bindingStatus(_ display: ManagedDisplay) -> String {
        guard display.isActive else { return "inactive" }
        if display.isBuiltin { return "native" }
        let id = EDIDIdentity(display.vendor, display.model, display.serial)
        guard let ep = cachedEndpoint(id, display.routeID) else { return "unresolved" }
        if let pipe = display.outputPipe, pipe == ep.route.pipe {
            return ep.edid == nil ? "pipe" : "pipe+edid"
        }
        return "unique-edid"
    }

    func capabilities(vendor: UInt32, model: UInt32, serial: UInt32 = 0, routeID: Int) -> DDCDisplayCapabilities? {
        let key = displayKey(vendor: vendor, model: model, serial: serial, routeID: routeID)
        lock.lock()
        let caps = capsByKey[key] ?? partialCapsByKey[key]
        lock.unlock()
        return caps
    }

    func updateCachedInputSource(_ code: UInt16, vendor: UInt32, model: UInt32, serial: UInt32 = 0, routeID: Int) {
        let key = displayKey(vendor: vendor, model: model, serial: serial, routeID: routeID)
        lock.lock()
        if var caps = capsByKey[key] {
            caps.currentInputSource = code
            if !caps.supportedInputSources.isEmpty && !caps.supportedInputSources.contains(code) {
                caps.supportedInputSources.append(code)
            }
            capsByKey[key] = caps
        } else if var partial = partialCapsByKey[key] {
            partial.currentInputSource = code
            partialCapsByKey[key] = partial
        }
        lock.unlock()
    }

    func isDDCConfirmedResponsive(vendor: UInt32, model: UInt32, serial: UInt32 = 0, routeID: Int) -> Bool {
        return capabilities(vendor: vendor, model: model, serial: serial, routeID: routeID)?.isResponsive ?? false
    }

    /// True while a DDC probe is still settling (cache cleared / in-flight) or a previously-confirmed DDC display
    /// is awaiting automatic retry — prevents `.combined` mode from stacking a gray software LUT on top of
    /// an already-dimmed hardware backlight during resolution/wake transitions!
    func isDDCProbePendingOrEverResponsive(vendor: UInt32, model: UInt32, serial: UInt32 = 0, routeID: Int) -> Bool {
        guard isSupported else { return false }
        let key = displayKey(vendor: vendor, model: model, serial: serial, routeID: routeID)
        lock.lock()
        defer { lock.unlock() }
        if let caps = capsByKey[key] ?? partialCapsByKey[key] {
            if caps.isResponsive { return true }
            return everResponsiveKeys.contains(key) && pendingRetryKeys.contains(key)
        }
        return probingKeys.contains(key) || everResponsiveKeys.contains(key)
    }

    func supportsAudioVolumeDDC(vendor: UInt32, model: UInt32, serial: UInt32 = 0, routeID: Int) -> Bool {
        guard let caps = capabilities(vendor: vendor, model: model, serial: serial, routeID: routeID) else {
            return false
        }
        return caps.isResponsive && caps.supportsVolume
    }

    func ddcStatusHint(vendor: UInt32, model: UInt32, serial: UInt32 = 0, routeID: Int) -> String {
        guard let caps = capabilities(vendor: vendor, model: model, serial: serial, routeID: routeID) else {
            return "正在检测显示器硬件背光通道…"
        }
        if caps.isResponsive {
            var features = ["物理背光"]
            if caps.lastReadContrast != nil { features.append("对比度") }
            if caps.supportsVolume { features.append("音量") }
            features.append("输入源")
            return "\(features.joined(separator: " / "))直控已就绪"
        }
        lock.lock()
        let pipe = bindings[routeID]?.pipe
        lock.unlock()
        if cachedEndpoint(EDIDIdentity(vendor, model, serial), routeID) == nil {
            return "未能唯一确认控制通道，已暂停硬件写入"
        }
        if SkyLightBridge.shared.isDPToHDMIAdapter(vendor: vendor, model: model, serial: serial, pipe: pipe) {
            return "HDMI 转接下未读到背光，可重测或选择软件调光"
        }
        return "未读到物理背光，可重测或选择软件调光"
    }

    func probeDDCAsyncIfNeeded(
        vendor: UInt32,
        model: UInt32,
        serial: UInt32 = 0,
        routeID: Int,
        force: Bool = false,
        onComplete: ((DDCDisplayCapabilities) -> Void)? = nil
    ) {
        let key = displayKey(vendor: vendor, model: model, serial: serial, routeID: routeID)
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if !force, let existing = capsByKey[key] {
            let allowNegativeRetry: Bool = {
                guard !existing.isResponsive else { return false }
                let ttl: CFAbsoluteTime = 60.0
                let lastNeg = lastNegativeProbeAtByKey[key] ?? 0
                return !pendingRetryKeys.contains(key) && (now - lastNeg) >= ttl
            }()
            if !allowNegativeRetry {
                lock.unlock()
                if let onComplete {
                    DispatchQueue.main.async { onComplete(existing) }
                }
                return
            }
        }
        if probingKeys.contains(key) {
            lock.unlock()
            return
        }
        probingKeys.insert(key)
        pendingRetryKeys.remove(key)
        let request = session.sample(key)
        let probeGen = request.connection
        lock.unlock()

        ddcBusQueue.async { [weak self] in
            guard let self, self.snapshot(key).connection == probeGen else { return }
            if force {
                self.rebuildServiceCacheFast(force: true)
            }
            var caps = self.performFullProbeOnBus(
                vendor: vendor,
                model: model,
                serial: serial,
                routeID: routeID
            ) { partial in
                self.lock.lock()
                if self.capsGeneration == probeGen {
                    var visible = partial
                    if request != self.session.sample(key) { visible.lastReadBrightness = nil }
                    self.partialCapsByKey[key] = visible
                    if partial.isResponsive {
                        self.everResponsiveKeys.insert(key)
                    }
                }
                self.lock.unlock()
            }
            var shouldScheduleTransientRetry = false
            var retryDelaySec: Double = 1.8
            self.lock.lock()
            let stillCurrent = (self.capsGeneration == probeGen)
            if stillCurrent {
                if request != self.session.sample(key) { caps.lastReadBrightness = nil }
                self.capsByKey[key] = caps
                self.partialCapsByKey.removeValue(forKey: key)
                self.probingKeys.remove(key)
                if caps.isResponsive {
                    self.everResponsiveKeys.insert(key)
                    self.lastNegativeProbeAtByKey.removeValue(forKey: key)
                    self.pendingRetryKeys.remove(key)
                    self.negativeProbeCountByKey.removeValue(forKey: key)
                } else {
                    self.lastNegativeProbeAtByKey[key] = CFAbsoluteTimeGetCurrent()
                    let failCount = (self.negativeProbeCountByKey[key] ?? 0) + 1
                    self.negativeProbeCountByKey[key] = failCount
                    if let delay = DDCSession.retryDelay(failures: failCount, previouslyResponsive: self.everResponsiveKeys.contains(key)) {
                        self.pendingRetryKeys.insert(key)
                        shouldScheduleTransientRetry = true
                        retryDelaySec = delay
                    }
                }
            }
            self.lock.unlock()

            // invalidateCache already removed this generation's key. Never remove a newer probe's key
            // or resubmit an old display address after a cable change.
            guard stillCurrent else { return }
            if shouldScheduleTransientRetry {
                DispatchQueue.main.asyncAfter(deadline: .now() + retryDelaySec) { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    let genMatches = (self.capsGeneration == probeGen)
                    let stillPending = self.pendingRetryKeys.contains(key)
                    self.lock.unlock()
                    guard genMatches && stillPending else { return }
                    self.probeDDCAsyncIfNeeded(
                        vendor: vendor,
                        model: model,
                        serial: serial,
                        routeID: routeID,
                        force: true,
                        onComplete: onComplete
                    )
                }
            }
            DispatchQueue.main.async { [caps] in
                let current = self.snapshot(key)
                guard current.connection == request.connection else { return }
                var visible = caps
                if current != request { visible.lastReadBrightness = nil }
                onComplete?(visible)
                self.onCapabilitiesUpdated?(vendor, model, serial, routeID, visible)
            }
        }
    }

    func probeDDCWithTimeout(
        vendor: UInt32,
        model: UInt32,
        serial: UInt32 = 0,
        routeID: Int,
        timeoutMs: Int = 3500
    ) -> DDCDisplayCapabilities {
        let key = displayKey(vendor: vendor, model: model, serial: serial, routeID: routeID)
        lock.lock()
        if let cached = capsByKey[key] {
            lock.unlock()
            return cached
        }
        let probeGen = capsGeneration
        lock.unlock()

        let sema = DispatchSemaphore(value: 0)
        let resultLock = NSLock()
        var result = DDCDisplayCapabilities()
        ddcBusQueue.async { [weak self] in
            defer { sema.signal() }
            guard let self else { return }
            // Reuse result if a preceding queued async probe already populated capsByKey!
            self.lock.lock()
            if let alreadyProbed = self.capsByKey[key] {
                self.lock.unlock()
                resultLock.lock()
                result = alreadyProbed
                resultLock.unlock()
                return
            }
            self.lock.unlock()

            let caps = self.performFullProbeOnBus(
                vendor: vendor,
                model: model,
                serial: serial,
                routeID: routeID
            ) { partial in
                self.lock.lock()
                if self.capsGeneration == probeGen {
                    self.partialCapsByKey[key] = partial
                }
                self.lock.unlock()
                resultLock.lock()
                result = partial
                resultLock.unlock()
            }
            self.lock.lock()
            if self.capsGeneration == probeGen {
                self.capsByKey[key] = caps
                self.partialCapsByKey.removeValue(forKey: key)
            }
            self.lock.unlock()
            resultLock.lock()
            result = caps
            resultLock.unlock()
        }
        if sema.wait(timeout: .now() + .milliseconds(timeoutMs)) == .timedOut {
            resultLock.lock()
            let partialLocal = result
            resultLock.unlock()
            if partialLocal.isResponsive {
                return partialLocal
            }
            lock.lock()
            let cachedOrPartial = capsByKey[key] ?? partialCapsByKey[key]
            lock.unlock()
            return cachedOrPartial ?? DDCDisplayCapabilities(isResponsive: false)
        }
        resultLock.lock()
        let out = result
        resultLock.unlock()
        return out
    }

    /// Enforces a minimum 70ms inter-command spacing on the serialized DDC I2C bus to avoid Novatek MCU collisions.
    private func paceBusCommand() {
        let elapsed = CFAbsoluteTimeGetCurrent() - lastBusCommandAt
        if elapsed < Self.minInterCommandPacingSec {
            let sleepUs = useconds_t(((Self.minInterCommandPacingSec - elapsed) * 1_000_000.0).rounded(.up))
            if sleepUs > 0 { usleep(sleepUs) }
        }
    }

    /// Drains any 1-slot delayed DDC/CI reply left in a Novatek scaler FIFO after `0xE0114000` / transient `0xE0114103` or mismatched-VCP reply.
    private func drainBusReplyBuffer(service: CFTypeRef) {
        usleep(45_000)
        if let readI2CFn {
            var drain = [UInt8](repeating: 0, count: 16)
            _ = readI2CFn(service, 0x37, 0x51, &drain, UInt32(drain.count))
        }
        lastBusCommandAt = CFAbsoluteTimeGetCurrent()
        usleep(85_000)
    }

    /// Reads a VCP feature code with protocol + XOR checksum validation, 85ms Novatek pacing, and retry-with-drain
    /// recovery (must run on `ddcBusQueue`). Keeps fast-fail on `0xE0114103` when `fastFailOnHardTimeout == true`
    /// (for initial `0x10` non-DDC detection), while allowing 1 drain+retry for secondary VCPs once DDC is proven alive.
    private func readVCPOnBus(
        service: CFTypeRef,
        code: UInt8,
        retries: Int = 1,
        fastFailOnHardTimeout: Bool = true
    ) -> DDCVCPReply? {
        guard let writeI2CFn, let readI2CFn else { return nil }
        var maxAttempts = retries + 1
        var drainRetryUsed = false
        var attempt = 0

        while attempt < maxAttempts {
            paceBusCommand()
            var req = DDCPacketCodec.encodeGetVCP(code: code)
            let wRes = writeI2CFn(service, 0x37, 0x51, &req, UInt32(req.count))
            let wCode = UInt32(bitPattern: wRes)
            if wRes != KERN_SUCCESS {
                lastBusCommandAt = CFAbsoluteTimeGetCurrent()
                if wCode == Self.i2cHardTimeoutError {
                    if fastFailOnHardTimeout || attempt + 1 >= maxAttempts {
                        return nil
                    }
                    drainBusReplyBuffer(service: service)
                    attempt += 1
                    continue
                }
                if wCode == Self.i2cBusyError {
                    if !drainRetryUsed && attempt + 1 >= maxAttempts {
                        maxAttempts += 1
                        drainRetryUsed = true
                    }
                    drainBusReplyBuffer(service: service)
                } else if attempt + 1 < maxAttempts {
                    usleep(55_000)
                }
                attempt += 1
                continue
            }

            usleep(attempt == 0 ? 60_000 : 80_000)
            var reply = [UInt8](repeating: 0, count: 12)
            let rRes = readI2CFn(service, 0x37, 0x51, &reply, UInt32(reply.count))
            lastBusCommandAt = CFAbsoluteTimeGetCurrent()
            let rCode = UInt32(bitPattern: rRes)

            if rRes == KERN_SUCCESS, let parsed = DDCPacketCodec.decodeVCPReply(reply, expectedCode: code) {
                return parsed
            }
            // Write succeeded (monitor ACKed I2C 0x37!): treat read 0xE0114103/0xE0114000 as transient scaler busy
            // (Novatek scalers commonly return 0xE0114000 -> 0xE0114103 -> OK on 3rd try!), NEVER fast-fail after ACK!
            let isStaleShiftedReply = (rRes == KERN_SUCCESS && reply[0] == 0x6E && reply[2] == 0x02 && reply[4] != code)
            if rCode == Self.i2cHardTimeoutError || rCode == Self.i2cBusyError || isStaleShiftedReply {
                if !drainRetryUsed && attempt + 1 >= maxAttempts {
                    maxAttempts += 1
                    drainRetryUsed = true
                }
                drainBusReplyBuffer(service: service)
            } else if attempt + 1 < maxAttempts {
                usleep(55_000)
            }
            attempt += 1
        }
        return nil
    }

    /// Reads the MCCS `0xF3` Capabilities string in fail-safe chunks up to 512 bytes (must run on `ddcBusQueue`).
    private func readCapabilitiesStringOnBus(service: CFTypeRef, maxBytes: Int = 512) -> String? {
        guard let writeI2CFn, let readI2CFn else { return nil }
        var collected: [UInt8] = []
        var offset: UInt16 = 0
        let maxChunks = 20

        for _ in 0..<maxChunks {
            guard collected.count < maxBytes else { break }
            var chunk: [UInt8]? = nil
            var hardFailed = false

            for attempt in 0...1 {
                paceBusCommand()
                var req = DDCPacketCodec.encodeCapabilitiesRequest(offset: offset)
                let wRes = writeI2CFn(service, 0x37, 0x51, &req, UInt32(req.count))
                let wCode = UInt32(bitPattern: wRes)
                if wRes != KERN_SUCCESS {
                    lastBusCommandAt = CFAbsoluteTimeGetCurrent()
                    if wCode == Self.i2cHardTimeoutError {
                        if attempt == 0 {
                            drainBusReplyBuffer(service: service)
                            continue
                        }
                        hardFailed = true
                        break
                    }
                    if wCode == Self.i2cBusyError {
                        drainBusReplyBuffer(service: service)
                    } else if attempt == 0 {
                        usleep(55_000)
                    }
                    continue
                }

                usleep(attempt == 0 ? 60_000 : 80_000)
                var reply = [UInt8](repeating: 0, count: 40)
                let rRes = readI2CFn(service, 0x37, 0x51, &reply, UInt32(reply.count))
                lastBusCommandAt = CFAbsoluteTimeGetCurrent()
                let rCode = UInt32(bitPattern: rRes)

                if rRes == KERN_SUCCESS, let decoded = DDCPacketCodec.decodeCapabilitiesReply(reply, expectedOffset: offset) {
                    chunk = decoded
                    break
                }
                if rCode == Self.i2cHardTimeoutError {
                    if attempt == 0 {
                        drainBusReplyBuffer(service: service)
                        continue
                    }
                    hardFailed = true
                    break
                }
                if rCode == Self.i2cBusyError || rRes == KERN_SUCCESS {
                    drainBusReplyBuffer(service: service)
                }
            }

            if hardFailed { break }
            guard let validChunk = chunk, !validChunk.isEmpty else { break }

            let remaining = maxBytes - collected.count
            let slice = validChunk.prefix(remaining)
            collected.append(contentsOf: slice)
            offset &+= UInt16(validChunk.count)

            // Early exit cleanly once an outer parenthesized MCCS capabilities envelope `(...)` closes
            if collected.first == UInt8(ascii: "("), collected.count >= 16 {
                var depth = 0
                var sawOpen = false
                for b in collected {
                    if b == UInt8(ascii: "(") { depth += 1; sawOpen = true }
                    else if b == UInt8(ascii: ")") { depth -= 1 }
                }
                if sawOpen && depth <= 0 {
                    break
                }
            }
        }

        guard !collected.isEmpty else { return nil }
        return String(bytes: collected, encoding: .ascii) ?? String(decoding: collected, as: UTF8.self)
    }

    private func performFullProbeOnBus(
        vendor: UInt32,
        model: UInt32,
        serial: UInt32,
        routeID: Int,
        onProgress: ((DDCDisplayCapabilities) -> Void)? = nil
    ) -> DDCDisplayCapabilities {
        guard let targetAV = resolveServiceOnBus(
            vendor: vendor,
            model: model,
            serial: serial,
            routeID: routeID
        ) else {
            return DDCDisplayCapabilities(isResponsive: false)
        }
        // Keep fastFailOnHardTimeout: true on initial 0x10 WRITE so non-DDC HDMI adapters (write NACK) still fail fast,
        // while write-ACKed Novatek scalers get 2 drain+retries if the read FIFO transiently returns 0xE0114000/0xE0114103!
        guard let brReply = readVCPOnBus(service: targetAV, code: Self.vcpBrightness, retries: 2, fastFailOnHardTimeout: true) else {
            return DDCDisplayCapabilities(isResponsive: false)
        }

        var caps = DDCDisplayCapabilities(
            isResponsive: true,
            supportsVolume: false,
            brightnessMax: brReply.maxValue,
            contrastMax: 100,
            volumeMax: 100,
            lastReadBrightness: DDCPacketCodec.normalizeFromVCP(current: brReply.currentValue, maxValue: brReply.maxValue),
            lastReadContrast: nil,
            lastReadVolume: nil,
            lastReadMuted: nil,
            consecutiveWriteFailures: 0
        )
        onProgress?(caps)

        // DDC is confirmed alive on this scaler: allow 1 retry-with-drain on transient Novatek NACK/busy for secondary VCPs!
        if let ctReply = readVCPOnBus(service: targetAV, code: Self.vcpContrast, retries: 1, fastFailOnHardTimeout: false) {
            caps.contrastMax = ctReply.maxValue
            caps.lastReadContrast = DDCPacketCodec.normalizeFromVCP(current: ctReply.currentValue, maxValue: ctReply.maxValue) * 100.0
            onProgress?(caps)
        }

        // Always directly probe audio volume (0x62) & mute (0x8D) regardless of 0xF3 capabilities listing!
        if let volReply = readVCPOnBus(service: targetAV, code: Self.vcpVolume, retries: 1, fastFailOnHardTimeout: false) {
            caps.supportsVolume = true
            caps.volumeMax = volReply.maxValue
            caps.lastReadVolume = DDCPacketCodec.normalizeFromVCP(current: volReply.currentValue, maxValue: volReply.maxValue) * 100.0
            onProgress?(caps)
        }

        if caps.supportsVolume {
            if let muteReply = readVCPOnBus(service: targetAV, code: Self.vcpAudioMute, retries: 1, fastFailOnHardTimeout: false) {
                caps.lastReadMuted = (muteReply.currentValue == 1)
                onProgress?(caps)
            }
        }

        // Probe active input source (0x60)
        if let inputReply = readVCPOnBus(service: targetAV, code: Self.vcpInputSource, retries: 1, fastFailOnHardTimeout: false) {
            caps.currentInputSource = inputReply.currentValue
            onProgress?(caps)
        }

        // Probe active hardware color preset (0x14, e.g. 0x08=9300K / 0x05=6500K / 0x04=5000K)
        if let presetReply = readVCPOnBus(service: targetAV, code: Self.vcpColorPreset, retries: 1, fastFailOnHardTimeout: false) {
            caps.currentColorPreset = presetReply.currentValue
            // Read the active picture preset (0xDC) so a stale 0x14 under DCI-P3 / sRGB presets never triggers a warning
            if let appReply = readVCPOnBus(service: targetAV, code: Self.vcpDisplayApplication, retries: 1, fastFailOnHardTimeout: false) {
                caps.currentDisplayApplication = appReply.currentValue
            }
            onProgress?(caps)
        }

        // Fail-safe MCCS 0xF3 capabilities read to discover real supported input source codes (`60(...)`)
        if let capStr = readCapabilitiesStringOnBus(service: targetAV, maxBytes: 512) {
            var parsedInputs = DDCPacketCodec.parseCapabilitiesInputCodes(from: capStr)
            if let curIn = caps.currentInputSource, !parsedInputs.isEmpty, !parsedInputs.contains(curIn) {
                parsedInputs.append(curIn)
            }
            caps.supportedInputSources = parsedInputs
        }

        return caps
    }

    private func resolveServiceOnBus(
        vendor: UInt32,
        model: UInt32,
        serial: UInt32,
        routeID: Int,
        forceRebuild: Bool = false
    ) -> CFTypeRef? {
        let id = EDIDIdentity(vendor, model, serial)
        if !forceRebuild, let hit = cachedEndpoint(id, routeID) { return hit.av }
        rebuildServiceCacheFast(force: forceRebuild)
        return cachedEndpoint(id, routeID)?.av
    }

    func writeVCPAsync(
        vendor: UInt32,
        model: UInt32,
        serial: UInt32 = 0,
        routeID: Int,
        code: UInt8,
        value: UInt16,
        immediate: Bool = false
    ) {
        guard isSupported else { return }
        let dKey = displayKey(vendor: vendor, model: model, serial: serial, routeID: routeID)
        let workKey = "\(dKey)-\(code)"

        lock.lock()
        if code == Self.vcpBrightness { session.willWrite(dKey) }
        let request = session.sample(dKey)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            _ = self.writeVCPOnBus(
                request: request,
                vendor: vendor,
                model: model,
                serial: serial,
                routeID: routeID,
                code: code,
                value: value
            )
        }

        pendingWorkItems[workKey]?.cancel()
        pendingWorkItems[workKey] = work
        lock.unlock()

        if immediate {
            ddcBusQueue.async(execute: work)
        } else {
            ddcBusQueue.asyncAfter(deadline: .now() + .milliseconds(28), execute: work)
        }
    }

    func writeVCPNormalized(
        vendor: UInt32,
        model: UInt32,
        serial: UInt32 = 0,
        routeID: Int,
        code: UInt8,
        ratio: Double,
        immediate: Bool = false,
        synchronous: Bool = false
    ) {
        let caps = capabilities(vendor: vendor, model: model, serial: serial, routeID: routeID)
        let maxV: UInt16 = {
            switch code {
            case Self.vcpBrightness: return caps?.brightnessMax ?? 100
            case Self.vcpContrast: return caps?.contrastMax ?? 100
            case Self.vcpVolume: return caps?.volumeMax ?? 100
            default: return 100
            }
        }()
        let scaled = DDCPacketCodec.scaleToVCP(ratio: ratio, maxValue: maxV)
        if synchronous {
            _ = writeVCPSync(
                vendor: vendor,
                model: model,
                serial: serial,
                routeID: routeID,
                code: code,
                value: scaled
            )
        } else {
            writeVCPAsync(
                vendor: vendor,
                model: model,
                serial: serial,
                routeID: routeID,
                code: code,
                value: scaled,
                immediate: immediate
            )
        }
    }

    @discardableResult
    func writeVCPSync(
        vendor: UInt32,
        model: UInt32,
        serial: UInt32 = 0,
        routeID: Int,
        code: UInt8,
        value: UInt16
    ) -> Bool {
        // Cancel any pending debounced async write for the same display+VCP so it can't overwrite this sync write 28ms later!
        let dKey = displayKey(vendor: vendor, model: model, serial: serial, routeID: routeID)
        let workKey = "\(dKey)-\(code)"
        lock.lock()
        pendingWorkItems[workKey]?.cancel()
        pendingWorkItems.removeValue(forKey: workKey)
        if code == Self.vcpBrightness { session.willWrite(dKey) }
        let request = session.sample(dKey)
        lock.unlock()

        return runOnBusSync {
            self.writeVCPOnBus(
                request: request,
                vendor: vendor,
                model: model,
                serial: serial,
                routeID: routeID,
                code: code,
                value: value
            )
        }
    }

    private func writeVCPOnBus(
        request: DDCSession.Sample,
        vendor: UInt32,
        model: UInt32,
        serial: UInt32,
        routeID: Int,
        code: UInt8,
        value: UInt16
    ) -> Bool {
        let key = displayKey(vendor: vendor, model: model, serial: serial, routeID: routeID)
        guard isCurrent(request, key: key, code: code) else { return false }
        guard let writeI2CFn,
              let targetAV = resolveServiceOnBus(
                vendor: vendor,
                model: model,
                serial: serial,
                routeID: routeID
              ) else {
            recordWriteResult(request: request, code: code, vendor: vendor, model: model, serial: serial, routeID: routeID, success: false)
            return false
        }

        paceBusCommand()
        guard isCurrent(request, key: key, code: code) else { return false }
        var packet = DDCPacketCodec.encodeSetVCP(code: code, value: value)
        let r1 = writeI2CFn(targetAV, 0x37, 0x51, &packet, UInt32(packet.count))
        lastBusCommandAt = CFAbsoluteTimeGetCurrent()
        let ok: Bool
        if r1 == KERN_SUCCESS {
            ok = true
        } else {
            // Only retry ONCE if the first I2C transaction failed, draining Novatek FIFO on 0xE0114000
            // and refreshing IOAVService handle to recover post-wake/replug!
            if UInt32(bitPattern: r1) == Self.i2cBusyError {
                drainBusReplyBuffer(service: targetAV)
            } else {
                usleep(25_000)
            }
            guard let retryAV = resolveServiceOnBus(
                vendor: vendor,
                model: model,
                serial: serial,
                routeID: routeID,
                forceRebuild: true
            ) else { return false }
            paceBusCommand()
            guard isCurrent(request, key: key, code: code) else { return false }
            let r2 = writeI2CFn(retryAV, 0x37, 0x51, &packet, UInt32(packet.count))
            lastBusCommandAt = CFAbsoluteTimeGetCurrent()
            ok = (r2 == KERN_SUCCESS)
        }
        recordWriteResult(request: request, code: code, vendor: vendor, model: model, serial: serial, routeID: routeID, success: ok)
        return ok
    }

    /// Seconds since this app last wrote VCP 0x10 to the display (`.infinity` if never).
    func secondsSinceLastBrightnessWrite(vendor: UInt32, model: UInt32, serial: UInt32 = 0, routeID: Int) -> CFAbsoluteTime {
        let key = displayKey(vendor: vendor, model: model, serial: serial, routeID: routeID)
        lock.lock()
        defer { lock.unlock() }
        guard let at = lastBrightnessWriteAtByKey[key] else { return .infinity }
        return CFAbsoluteTimeGetCurrent() - at
    }

    /// One read on the daemon bus, separate from the synchronization path. Never updates offsets or caches.
    func diagnosticBrightness(_ display: ManagedDisplay) -> Double? {
        let key = displayKey(vendor: display.vendor, model: display.model,
                             serial: display.serial, routeID: display.routeID)
        let request = snapshot(key)
        return runOnBusSync {
            guard self.snapshot(key) == request, cgDisplayIsTrulyActive(display.displayID),
                  let av = self.resolveServiceOnBus(vendor: display.vendor, model: display.model,
                                                    serial: display.serial, routeID: display.routeID),
                  let reply = self.readVCPOnBus(service: av, code: Self.vcpBrightness, retries: 1),
                  self.snapshot(key) == request, reply.maxValue > 0 else { return nil }
            return DDCPacketCodec.normalizeFromVCP(current: reply.currentValue, maxValue: reply.maxValue)
        }
    }

    /// Reads the monitor's live OSD backlight (VCP 0x10) on the serialized bus and returns `0...1` on main queue.
    /// Used to pick up changes the user made with the monitor's own buttons.
    func readLiveBrightnessAsync(
        vendor: UInt32,
        model: UInt32,
        serial: UInt32 = 0,
        routeID: Int,
        completion: @escaping (Double?) -> Void
    ) {
        guard isSupported else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        let key = displayKey(vendor: vendor, model: model, serial: serial, routeID: routeID)
        let request = snapshot(key)
        ddcBusQueue.async { [weak self] in
            guard let self, self.snapshot(key) == request,
                  let av = self.resolveServiceOnBus(
                    vendor: vendor,
                    model: model,
                    serial: serial,
                    routeID: routeID
                  ),
                  let reply = self.readVCPOnBus(service: av, code: Self.vcpBrightness, retries: 2, fastFailOnHardTimeout: false) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let ratio = DDCPacketCodec.normalizeFromVCP(current: reply.currentValue, maxValue: reply.maxValue)
            self.lock.lock()
            if self.session.sample(key) == request, var caps = self.capsByKey[key] {
                caps.lastReadBrightness = ratio
                caps.brightnessMax = reply.maxValue
                self.capsByKey[key] = caps
            }
            self.lock.unlock()
            DispatchQueue.main.async { completion(self.snapshot(key) == request ? ratio : nil) }
        }
    }

    private func recordWriteResult(request: DDCSession.Sample, code: UInt8, vendor: UInt32, model: UInt32,
                                   serial: UInt32, routeID: Int, success: Bool) {
        let key = displayKey(vendor: vendor, model: model, serial: serial, routeID: routeID)
        var degradedCaps: DDCDisplayCapabilities? = nil
        lock.lock()
        guard request.connection == capsGeneration else { lock.unlock(); return }
        if success && code == Self.vcpBrightness {
            lastBrightnessWriteAtByKey[key] = CFAbsoluteTimeGetCurrent()
            // A successful send is not a hardware reading.
            capsByKey[key]?.lastReadBrightness = nil
            partialCapsByKey[key]?.lastReadBrightness = nil
        }
        // NEVER fabricate a synthetic `isResponsive = false` caps entry when capsByKey[key] is nil (probe in flight)!
        if var caps = capsByKey[key] {
            if success {
                caps.consecutiveWriteFailures = 0
                if caps.isResponsive {
                    everResponsiveKeys.insert(key)
                }
                capsByKey[key] = caps
            } else {
                caps.consecutiveWriteFailures += 1
                if caps.consecutiveWriteFailures >= 3 && caps.isResponsive {
                    caps.isResponsive = false
                    caps.supportsVolume = false
                    lastNegativeProbeAtByKey[key] = CFAbsoluteTimeGetCurrent()
                    degradedCaps = caps
                }
                capsByKey[key] = caps
            }
        }
        lock.unlock()

        if let degradedCaps {
            DispatchQueue.main.async {
                guard self.snapshot(key).connection == request.connection else { return }
                self.onCapabilitiesUpdated?(vendor, model, serial, routeID, degradedCaps)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                    guard self.snapshot(key).connection == request.connection,
                          !self.isDDCConfirmedResponsive(vendor: vendor, model: model, serial: serial, routeID: routeID)
                    else { return }
                    self.probeDDCAsyncIfNeeded(vendor: vendor, model: model, serial: serial,
                                               routeID: routeID, force: true)
                }
            }
        }
    }
}

// MARK: - 2B. CoreAudio Default Output Monitor (Prevents Volume Key Hijacking on AirPods / Built-in / Non-DDC Monitors)

final class CoreAudioOutputMonitor {
    static let shared = CoreAudioOutputMonitor()
    private init() {}

    struct DefaultOutputInfo {
        let deviceID: AudioDeviceID
        let transportType: UInt32
        let name: String
    }

    func currentDefaultOutput() -> DefaultOutputInfo? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID)
        guard err == noErr, deviceID != kAudioObjectUnknown else { return nil }

        var transport: UInt32 = 0
        var tSize = UInt32(MemoryLayout<UInt32>.size)
        var tAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(deviceID, &tAddr, 0, nil, &tSize, &transport)

        var nameRef: Unmanaged<CFString>?
        var nSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name = ""
        if AudioObjectGetPropertyData(deviceID, &nAddr, 0, nil, &nSize, &nameRef) == noErr,
           let str = nameRef?.takeRetainedValue() as String? {
            name = str
        }
        return DefaultOutputInfo(deviceID: deviceID, transportType: transport, name: name)
    }

    /// Dual-Gate Guard: Route hardware volume keys to an external monitor ONLY when BOTH:
    /// 1) DDC/CI VCP 0x62 audio volume is confirmed responsive on that monitor;
    /// 2) Current macOS CoreAudio default output is actually that monitor's HDMI/DisplayPort (or name-matched USB-C) audio!
    func shouldRouteVolumeKeysToExternalDisplay(_ display: ManagedDisplay, totalActiveExternalCount: Int) -> Bool {
        guard !display.isBuiltin else { return false }
        guard AppleSiliconDDC.shared.supportsAudioVolumeDDC(
            vendor: display.vendor,
            model: display.model,
            serial: display.serial,
            routeID: display.routeID
        ) else {
            return false
        }
        guard let output = currentDefaultOutput() else { return false }
        let isDisplayTransport = (output.transportType == kAudioDeviceTransportTypeHDMI
            || output.transportType == kAudioDeviceTransportTypeDisplayPort)
        let nameMatches = !output.name.isEmpty && (
            output.name.localizedCaseInsensitiveContains(display.name)
            || display.name.localizedCaseInsensitiveContains(output.name)
        )
        if isDisplayTransport {
            return totalActiveExternalCount <= 1 || nameMatches
        }
        if (output.transportType == kAudioDeviceTransportTypeUSB
            || output.transportType == kAudioDeviceTransportTypeThunderbolt), nameMatches {
            return true
        }
        return false
    }
}

// MARK: - 3. ColorSync ICC Display Profile Manager

enum EDIDNativeBitDepth: Equatable {
    case native(Int)   // EDID 1.4+ explicitly declared panel color depth: 6, 8, 10, 12, 14, 16 bpc
    case undefined     // EDID 1.3 or EDID 1.4 bits[6:4] == 0

    var label: String {
        switch self {
        case .native(let bpc):
            return "\(bpc)-bit 原生面板 (EDID 1.4)"
        case .undefined:
            return "未声明原生位深 (SDR 推荐 8-bit)"
        }
    }
}

struct EDIDChromaticity: Equatable {
    let rx: Double
    let ry: Double
    let gx: Double
    let gy: Double
    let bx: Double
    let by: Double
    let wx: Double
    let wy: Double
    let gamma: Double
    let nativeBitDepth: EDIDNativeBitDepth

    init(
        rx: Double, ry: Double,
        gx: Double, gy: Double,
        bx: Double, by: Double,
        wx: Double, wy: Double,
        gamma: Double,
        nativeBitDepth: EDIDNativeBitDepth = .undefined
    ) {
        self.rx = rx; self.ry = ry
        self.gx = gx; self.gy = gy
        self.bx = bx; self.by = by
        self.wx = wx; self.wy = wy
        self.gamma = gamma
        self.nativeBitDepth = nativeBitDepth
    }

    private static func triangleArea(_ r: (Double, Double), _ g: (Double, Double), _ b: (Double, Double)) -> Double {
        abs(r.0 * (g.1 - b.1) + g.0 * (b.1 - r.1) + b.0 * (r.1 - g.1)) * 0.5
    }

    var gamutRatioVsSRGB: Double {
        let edidA = Self.triangleArea((rx, ry), (gx, gy), (bx, by))
        let srgbA = Self.triangleArea((0.64, 0.33), (0.30, 0.60), (0.15, 0.06))
        return srgbA > 0 ? edidA / srgbA : 1.0
    }

    var gamutRatioVsP3: Double {
        let edidA = Self.triangleArea((rx, ry), (gx, gy), (bx, by))
        let p3A = Self.triangleArea((0.68, 0.32), (0.265, 0.69), (0.15, 0.06))
        return p3A > 0 ? edidA / p3A : 1.0
    }

    var maxDeltaFromSRGB: Double {
        max(
            abs(rx - 0.64),
            max(abs(ry - 0.33), max(abs(gx - 0.30), max(abs(gy - 0.60), max(abs(bx - 0.15), abs(by - 0.06)))))
        )
    }

    var isWideGamut: Bool {
        maxDeltaFromSRGB >= 0.015 && gamutRatioVsSRGB >= 1.07
    }
}

enum EDIDICCProfileBuilder {
    struct D50Primaries {
        let rXYZ: (Double, Double, Double)
        let gXYZ: (Double, Double, Double)
        let bXYZ: (Double, Double, Double)
        let wtpt: (Double, Double, Double)
        let chad: [Double]
    }

    static func extractChromaticity(from rawEDID: Data) -> EDIDChromaticity? {
        guard rawEDID.count >= 128 else { return nil }
        let b = [UInt8](rawEDID.prefix(128))
        guard b[0] == 0x00, b[1] == 0xFF, b[2] == 0xFF, b[7] == 0x00 else { return nil }

        let rx = Double((Int(b[27]) << 2) | ((Int(b[25]) >> 6) & 0x3)) / 1024.0
        let ry = Double((Int(b[28]) << 2) | ((Int(b[25]) >> 4) & 0x3)) / 1024.0
        let gx = Double((Int(b[29]) << 2) | ((Int(b[25]) >> 2) & 0x3)) / 1024.0
        let gy = Double((Int(b[30]) << 2) | (Int(b[25]) & 0x3)) / 1024.0
        let bx = Double((Int(b[31]) << 2) | ((Int(b[26]) >> 6) & 0x3)) / 1024.0
        let by = Double((Int(b[32]) << 2) | ((Int(b[26]) >> 4) & 0x3)) / 1024.0
        let wx = Double((Int(b[33]) << 2) | ((Int(b[26]) >> 2) & 0x3)) / 1024.0
        let wy = Double((Int(b[34]) << 2) | (Int(b[26]) & 0x3)) / 1024.0
        let rawGamma = b[23]
        let gamma = (rawGamma == 0xFF || rawGamma < 50) ? 2.2 : Double(Int(rawGamma) + 100) / 100.0

        // EDID v1.4+ Video Input Definition (byte 20 bits 6..4) explicitly declares native panel color bit depth!
        let nativeDepth: EDIDNativeBitDepth
        if b[18] == 1 && b[19] >= 4 && (b[20] & 0x80) != 0 {
            let depthCode = (b[20] >> 4) & 0x07
            switch depthCode {
            case 1: nativeDepth = .native(6)
            case 2: nativeDepth = .native(8)
            case 3: nativeDepth = .native(10)
            case 4: nativeDepth = .native(12)
            case 5: nativeDepth = .native(14)
            case 6: nativeDepth = .native(16)
            default: nativeDepth = .undefined
            }
        } else {
            nativeDepth = .undefined
        }

        guard rx > 0.50, rx < 0.78, ry > 0.20, ry < 0.42,
              gx > 0.12, gx < 0.42, gy > 0.45, gy < 0.80,
              bx > 0.08, bx < 0.25, by > 0.01, by < 0.18,
              wx > 0.25, wx < 0.40, wy > 0.25, wy < 0.40,
              gamma >= 1.6, gamma <= 2.8 else {
            return nil
        }
        return EDIDChromaticity(
            rx: rx, ry: ry, gx: gx, gy: gy, bx: bx, by: by, wx: wx, wy: wy,
            gamma: gamma, nativeBitDepth: nativeDepth
        )
    }

    private static func matMul(_ a: [[Double]], _ b: [[Double]]) -> [[Double]] {
        var out = Array(repeating: Array(repeating: 0.0, count: 3), count: 3)
        for i in 0..<3 {
            for j in 0..<3 {
                out[i][j] = a[i][0] * b[0][j] + a[i][1] * b[1][j] + a[i][2] * b[2][j]
            }
        }
        return out
    }

    private static func matVec(_ m: [[Double]], _ v: [Double]) -> [Double] {
        [
            m[0][0] * v[0] + m[0][1] * v[1] + m[0][2] * v[2],
            m[1][0] * v[0] + m[1][1] * v[1] + m[1][2] * v[2],
            m[2][0] * v[0] + m[2][1] * v[1] + m[2][2] * v[2]
        ]
    }

    private static func matInv3(_ m: [[Double]]) -> [[Double]]? {
        let a = m[0][0], b = m[0][1], c = m[0][2]
        let d = m[1][0], e = m[1][1], f = m[1][2]
        let g = m[2][0], h = m[2][1], i = m[2][2]
        let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        guard abs(det) > 1e-12 else { return nil }
        return [
            [(e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det],
            [(f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det],
            [(d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det]
        ]
    }

    static func computeBradfordD50XYZ(chrom: EDIDChromaticity) -> D50Primaries? {
        let xw = chrom.wx / chrom.wy
        let yw = 1.0
        let zw = (1.0 - chrom.wx - chrom.wy) / chrom.wy

        let m: [[Double]] = [
            [chrom.rx / chrom.ry, chrom.gx / chrom.gy, chrom.bx / chrom.by],
            [1.0, 1.0, 1.0],
            [(1.0 - chrom.rx - chrom.ry) / chrom.ry, (1.0 - chrom.gx - chrom.gy) / chrom.gy, (1.0 - chrom.bx - chrom.by) / chrom.by]
        ]
        guard let mInv = matInv3(m) else { return nil }
        let s = matVec(mInv, [xw, yw, zw])
        guard s[0] > 0, s[1] > 0, s[2] > 0 else { return nil }

        let rgb2xyzSrc: [[Double]] = [
            [m[0][0] * s[0], m[0][1] * s[1], m[0][2] * s[2]],
            [m[1][0] * s[0], m[1][1] * s[1], m[1][2] * s[2]],
            [m[2][0] * s[0], m[2][1] * s[1], m[2][2] * s[2]]
        ]

        let mb: [[Double]] = [
            [0.8951, 0.2664, -0.1614],
            [-0.7502, 1.7135, 0.0367],
            [0.0389, -0.0685, 1.0296]
        ]
        guard let mbInv = matInv3(mb) else { return nil }
        let d50 = [0.9642, 1.0000, 0.8249]
        let srcCone = matVec(mb, [xw, yw, zw])
        let dstCone = matVec(mb, d50)
        guard abs(srcCone[0]) > 1e-9, abs(srcCone[1]) > 1e-9, abs(srcCone[2]) > 1e-9 else { return nil }

        let scale: [[Double]] = [
            [dstCone[0] / srcCone[0], 0, 0],
            [0, dstCone[1] / srcCone[1], 0],
            [0, 0, dstCone[2] / srcCone[2]]
        ]
        let chadM = matMul(mbInv, matMul(scale, mb))
        let d50M = matMul(chadM, rgb2xyzSrc)
        return D50Primaries(
            rXYZ: (d50M[0][0], d50M[1][0], d50M[2][0]),
            gXYZ: (d50M[0][1], d50M[1][1], d50M[2][1]),
            bXYZ: (d50M[0][2], d50M[1][2], d50M[2][2]),
            wtpt: (xw, yw, zw),
            chad: [
                chadM[0][0], chadM[0][1], chadM[0][2],
                chadM[1][0], chadM[1][1], chadM[1][2],
                chadM[2][0], chadM[2][1], chadM[2][2]
            ]
        )
    }

    static func buildICCProfileData(profileName: String, chrom: EDIDChromaticity) -> Data? {
        guard let d50 = computeBradfordD50XYZ(chrom: chrom) else { return nil }

        func appendU16(_ buf: inout Data, _ v: UInt16) {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { buf.append(contentsOf: $0) }
        }
        func appendU32(_ buf: inout Data, _ v: UInt32) {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { buf.append(contentsOf: $0) }
        }
        func appendS15Fixed16(_ buf: inout Data, _ v: Double) {
            let fixed = Int32((v * 65536.0).rounded())
            appendU32(&buf, UInt32(bitPattern: fixed))
        }
        func appendASCII(_ buf: inout Data, _ str: String) {
            buf.append(contentsOf: str.utf8)
        }
        func pad4(_ buf: inout Data) {
            while buf.count % 4 != 0 { buf.append(0) }
        }

        let asciiDesc = String(profileName.unicodeScalars.map { $0.isASCII ? Character($0) : Character(" ") })
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let safeDesc = asciiDesc.isEmpty ? "EDID True Gamut Display" : asciiDesc
        var descTag = Data()
        appendASCII(&descTag, "desc")
        appendU32(&descTag, 0)
        let descBytes = Array(safeDesc.utf8) + [0]
        appendU32(&descTag, UInt32(descBytes.count))
        descTag.append(contentsOf: descBytes)
        appendU32(&descTag, 0)
        appendU32(&descTag, 0)
        appendU16(&descTag, 0)
        descTag.append(0)
        descTag.append(contentsOf: [UInt8](repeating: 0, count: 67))

        var cprtTag = Data()
        appendASCII(&cprtTag, "text")
        appendU32(&cprtTag, 0)
        appendASCII(&cprtTag, "Copyright DisplaySwitch Pro EDID True-Gamut Profile\0")

        func makeXYZTag(_ xyz: (Double, Double, Double)) -> Data {
            var t = Data()
            appendASCII(&t, "XYZ ")
            appendU32(&t, 0)
            appendS15Fixed16(&t, xyz.0)
            appendS15Fixed16(&t, xyz.1)
            appendS15Fixed16(&t, xyz.2)
            return t
        }

        let wtptTag = makeXYZTag(d50.wtpt)
        let rXYZTag = makeXYZTag(d50.rXYZ)
        let gXYZTag = makeXYZTag(d50.gXYZ)
        let bXYZTag = makeXYZTag(d50.bXYZ)

        var chadTag = Data()
        appendASCII(&chadTag, "sf32")
        appendU32(&chadTag, 0)
        for v in d50.chad {
            appendS15Fixed16(&chadTag, v)
        }

        var trcTag = Data()
        appendASCII(&trcTag, "curv")
        appendU32(&trcTag, 0)
        let trcCount = 1024
        appendU32(&trcTag, UInt32(trcCount))
        let useSRGBCurve = abs(chrom.gamma - 2.2) < 0.08
        for i in 0..<trcCount {
            let x = Double(i) / Double(trcCount - 1)
            let y: Double
            if useSRGBCurve {
                y = (x <= 0.04045) ? (x / 12.92) : pow((x + 0.055) / 1.055, 2.4)
            } else {
                y = pow(x, chrom.gamma)
            }
            let u16 = UInt16(max(0, min(65535, Int((y * 65535.0).rounded()))))
            appendU16(&trcTag, u16)
        }

        let uniqueTags: [(String, Data)] = [
            ("desc", descTag),
            ("cprt", cprtTag),
            ("wtpt", wtptTag),
            ("rXYZ", rXYZTag),
            ("gXYZ", gXYZTag),
            ("bXYZ", bXYZTag),
            ("chad", chadTag),
            ("rTRC", trcTag)
        ]
        let tagEntriesCount = 10
        let headerSize = 128
        let tagTableSize = 4 + tagEntriesCount * 12
        var cursor = headerSize + tagTableSize
        while cursor % 4 != 0 { cursor += 1 }

        var offsets: [String: (Int, Int)] = [:]
        var body = Data()
        for (sig, payload) in uniqueTags {
            let start = cursor + body.count
            offsets[sig] = (start, payload.count)
            body.append(payload)
            pad4(&body)
        }
        offsets["gTRC"] = offsets["rTRC"]
        offsets["bTRC"] = offsets["rTRC"]

        let totalSize = cursor + body.count
        var header = Data()
        appendU32(&header, UInt32(totalSize))
        appendASCII(&header, "appl")
        appendU32(&header, 0x0240_0000)
        appendASCII(&header, "mntr")
        appendASCII(&header, "RGB ")
        appendASCII(&header, "XYZ ")
        appendU16(&header, 2026); appendU16(&header, 1); appendU16(&header, 1)
        appendU16(&header, 0);    appendU16(&header, 0); appendU16(&header, 0)
        appendASCII(&header, "acsp")
        appendASCII(&header, "APPL")
        appendU32(&header, 0)
        appendASCII(&header, "APPL")
        appendU32(&header, 0)
        appendU32(&header, 0); appendU32(&header, 0)
        appendU32(&header, 0)
        appendS15Fixed16(&header, 0.9642)
        appendS15Fixed16(&header, 1.0000)
        appendS15Fixed16(&header, 0.8249)
        appendASCII(&header, "appl")
        header.append(contentsOf: [UInt8](repeating: 0, count: 128 - header.count))

        var tagTable = Data()
        appendU32(&tagTable, UInt32(tagEntriesCount))
        let orderedSigs = ["desc", "cprt", "wtpt", "rXYZ", "gXYZ", "bXYZ", "chad", "rTRC", "gTRC", "bTRC"]
        for sig in orderedSigs {
            let (off, sz) = offsets[sig]!
            appendASCII(&tagTable, sig)
            appendU32(&tagTable, UInt32(off))
            appendU32(&tagTable, UInt32(sz))
        }
        pad4(&tagTable)

        var full = Data()
        full.append(header)
        full.append(tagTable)
        full.append(body)
        return full
    }

    static func parseICCPrimaries(fromData data: Data) -> (r: (Double, Double, Double), g: (Double, Double, Double), b: (Double, Double, Double))? {
        guard data.count >= 140 else { return nil }
        let bytes = [UInt8](data)
        func u32(_ off: Int) -> UInt32 {
            (UInt32(bytes[off]) << 24) | (UInt32(bytes[off + 1]) << 16) | (UInt32(bytes[off + 2]) << 8) | UInt32(bytes[off + 3])
        }
        func s15f16(_ off: Int) -> Double {
            Double(Int32(bitPattern: u32(off))) / 65536.0
        }
        let count = Int(u32(128))
        guard count > 0, count < 256, 132 + count * 12 <= bytes.count else { return nil }

        var xyzBySig: [String: (Double, Double, Double)] = [:]
        for idx in 0..<count {
            let base = 132 + idx * 12
            let sig = String(bytes: bytes[base..<(base + 4)], encoding: .ascii) ?? ""
            if sig == "rXYZ" || sig == "gXYZ" || sig == "bXYZ" {
                let off = Int(u32(base + 4))
                let sz = Int(u32(base + 8))
                if sz >= 20, off + 20 <= bytes.count {
                    xyzBySig[sig] = (s15f16(off + 8), s15f16(off + 12), s15f16(off + 16))
                }
            }
        }
        guard let r = xyzBySig["rXYZ"], let g = xyzBySig["gXYZ"], let b = xyzBySig["bXYZ"] else { return nil }
        return (r, g, b)
    }

    static func parseICCPrimaries(from url: URL) -> (r: (Double, Double, Double), g: (Double, Double, Double), b: (Double, Double, Double))? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return parseICCPrimaries(fromData: data)
    }

    static func isProfileMismatchedWithEDID(activeProfileData: Data?, chrom: EDIDChromaticity) -> Bool {
        guard chrom.isWideGamut,
              let data = activeProfileData,
              let actual = parseICCPrimaries(fromData: data),
              let expected = computeBradfordD50XYZ(chrom: chrom) else {
            return false
        }
        let diffs = [
            abs(actual.r.0 - expected.rXYZ.0), abs(actual.r.1 - expected.rXYZ.1), abs(actual.r.2 - expected.rXYZ.2),
            abs(actual.g.0 - expected.gXYZ.0), abs(actual.g.1 - expected.gXYZ.1), abs(actual.g.2 - expected.gXYZ.2),
            abs(actual.b.0 - expected.bXYZ.0), abs(actual.b.1 - expected.bXYZ.1), abs(actual.b.2 - expected.bXYZ.2)
        ]
        return (diffs.max() ?? 0.0) >= 0.015
    }

    static func isProfileMismatchedWithEDID(activeProfileURL: URL?, chrom: EDIDChromaticity) -> Bool {
        guard let url = activeProfileURL, let data = try? Data(contentsOf: url) else { return false }
        return isProfileMismatchedWithEDID(activeProfileData: data, chrom: chrom)
    }
}

struct ICCProfileItem: Identifiable, Equatable {
    var id: String { url.path }
    let name: String
    let url: URL
    let isFactory: Bool
}

final class ColorProfileManager {
    static let shared = ColorProfileManager()

    private var cachedStandardProfiles: [ICCProfileItem]?
    private var cachedStandardProfilesAt: CFAbsoluteTime = 0

    private init() {}

    func invalidateProfileCache() {
        cachedStandardProfiles = nil
        cachedStandardProfilesAt = 0
    }

    private static func parseProfileURLValue(_ val: Any?) -> URL? {
        if let u = val as? URL { return u }
        if let s = val as? String, !s.isEmpty {
            if s.hasPrefix("/") { return URL(fileURLWithPath: s) }
            return URL(string: s)
        }
        return nil
    }

    private func extractDeviceProfileURLs(for displayID: CGDirectDisplayID) -> (currentURL: URL?, factoryURL: URL?) {
        var curURL: URL? = nil
        var facURL: URL? = nil

        if let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
           let info = ColorSyncDeviceCopyDeviceInfo(kColorSyncDisplayDeviceClass.takeUnretainedValue(), uuid)?.takeRetainedValue() as? [String: Any] {
            if let facDict = info["FactoryProfiles"] as? [String: Any],
               let defID = facDict["DeviceDefaultProfileID"] as? String,
               let entry = facDict[defID] as? [String: Any] {
                facURL = Self.parseProfileURLValue(entry["DeviceProfileURL"])
            }

            if let custDict = info["CustomProfiles"] as? [String: Any] {
                if let raw1 = custDict["1"] {
                    if !(raw1 is NSNull) {
                        curURL = Self.parseProfileURLValue(raw1)
                    }
                } else if let firstVal = custDict.values.first, !(firstVal is NSNull) {
                    curURL = Self.parseProfileURLValue(firstVal)
                }
            }
        }
        return (curURL ?? facURL, facURL)
    }

    /// Lightweight query of the active ICC profile file URL without scanning standard profile directories.
    func activeProfileURL(for displayID: CGDirectDisplayID) -> URL? {
        let urls = extractDeviceProfileURLs(for: displayID)
        return urls.currentURL ?? urls.factoryURL
    }

    func availableProfiles(for displayID: CGDirectDisplayID) -> (currentURL: URL?, factoryURL: URL?, list: [ICCProfileItem]) {
        let urls = extractDeviceProfileURLs(for: displayID)
        let activeURL = urls.currentURL
        let facURL = urls.factoryURL
        var result: [ICCProfileItem] = []
        var seenURLs = Set<String>()

        if let facURL,
           let prof = ColorSyncProfileCreateWithURL(facURL as CFURL, nil)?.takeRetainedValue(),
           let desc = ColorSyncProfileCopyDescriptionString(prof)?.takeRetainedValue() as String? {
            let stdPath = facURL.standardizedFileURL.path
            seenURLs.insert(stdPath)
            result.append(ICCProfileItem(name: "\(desc) (原厂默认)", url: facURL, isFactory: true))
        }

        let standards = loadStandardDisplayProfiles()
        for item in standards {
            let stdPath = item.url.standardizedFileURL.path
            if seenURLs.insert(stdPath).inserted {
                result.append(item)
            }
        }

        // Preserve any active custom profile stored outside the 3 standard folders (e.g. DisplayCAL / Displays/)
        if let activeURL {
            let stdPath = activeURL.standardizedFileURL.path
            if seenURLs.insert(stdPath).inserted,
               let prof = ColorSyncProfileCreateWithURL(activeURL as CFURL, nil)?.takeRetainedValue(),
               let desc = ColorSyncProfileCopyDescriptionString(prof)?.takeRetainedValue() as String? {
                result.insert(ICCProfileItem(name: desc, url: activeURL, isFactory: false), at: facURL == nil ? 0 : 1)
            }
        }

        return (activeURL, facURL, result)
    }

    @discardableResult
    func setProfile(url: URL?, for displayID: CGDirectDisplayID) -> Bool {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else {
            return false
        }
        let key = kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String
        let dict: [String: Any]
        if let url {
            dict = [key: url as CFURL]
        } else {
            dict = [key: kCFNull!]
        }
        return ColorSyncDeviceSetCustomProfiles(
            kColorSyncDisplayDeviceClass.takeUnretainedValue(),
            uuid,
            dict as CFDictionary
        )
    }

    /// Synthesizes, writes to `~/Library/ColorSync/Profiles/`, and activates an EDID True-Gamut ICC profile
    /// matching Apple's native DisplayPort color pipeline (fixing macOS HDMI sRGB gamut clamping!).
    func installAndApplyEDIDTrueGamutProfile(
        for displayID: CGDirectDisplayID,
        displayName: String,
        hardwareKey: String,
        chrom: EDIDChromaticity
    ) -> URL? {
        let p3Pct = Int((chrom.gamutRatioVsP3 * 100.0).rounded())
        let cleanDisplayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let profileDesc = "\(cleanDisplayName.isEmpty ? "External" : cleanDisplayName) EDID TrueGamut (\(p3Pct)% P3)"
        guard let iccData = EDIDICCProfileBuilder.buildICCProfileData(profileName: profileDesc, chrom: chrom) else {
            return nil
        }

        // Sanity-verify with Apple ColorSync before writing to disk
        guard ColorSyncProfileCreate(iccData as CFData, nil)?.takeRetainedValue() != nil else {
            return nil
        }

        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/ColorSync/Profiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let safeFileBase = (cleanDisplayName.isEmpty ? "External" : cleanDisplayName)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: " ", with: "_")
        let url = dir.appendingPathComponent("\(safeFileBase)-\(hardwareKey)-EDID-TrueGamut.icc")
        do {
            try iccData.write(to: url, options: .atomic)
        } catch {
            return nil
        }
        invalidateProfileCache()
        guard setProfile(url: url, for: displayID) else {
            return nil
        }
        return url
    }

    private func loadStandardDisplayProfiles() -> [ICCProfileItem] {
        let now = CFAbsoluteTimeGetCurrent()
        if let cached = cachedStandardProfiles, (now - cachedStandardProfilesAt) < 30.0 {
            return cached
        }
        let dirs = [
            "/System/Library/ColorSync/Profiles",
            "/Library/ColorSync/Profiles",
            NSHomeDirectory() + "/Library/ColorSync/Profiles"
        ]
        let preferredNames = ["sRGB", "Display P3", "Adobe RGB", "DCI", "BT.709", "BT.2020", "Generic RGB"]
        var items: [ICCProfileItem] = []
        var seenURLs = Set<String>()
        var seenNameCounts: [String: Int] = [:]

        for dir in dirs {
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for file in files where file.hasSuffix(".icc") || file.hasSuffix(".icm") {
                let url = URL(fileURLWithPath: dir).appendingPathComponent(file)
                let stdPath = url.standardizedFileURL.path
                guard seenURLs.insert(stdPath).inserted else { continue }
                guard let prof = ColorSyncProfileCreateWithURL(url as CFURL, nil)?.takeRetainedValue(),
                      let headerData = ColorSyncProfileCopyHeader(prof)?.takeRetainedValue() as Data?,
                      headerData.count >= 20 else { continue }
                // ColorSyncProfileCopyHeader returns host-endian swapped 32-bit fields on arm64 ('rtnm' / ' BGR')
                let clsStr = String(bytes: headerData[12..<16], encoding: .ascii) ?? ""
                let colorSpace = String(bytes: headerData[16..<20], encoding: .ascii) ?? ""
                let isMonitorClass = (clsStr == "mntr" || clsStr == "rtnm")
                let isRGBSpace = (colorSpace == "RGB " || colorSpace == " BGR")
                guard isMonitorClass, isRGBSpace else { continue }

                if let desc = ColorSyncProfileCopyDescriptionString(prof)?.takeRetainedValue() as String? {
                    let count = seenNameCounts[desc, default: 0]
                    seenNameCounts[desc] = count + 1
                    let displayName = (count == 0) ? desc : "\(desc) (\(url.deletingPathExtension().lastPathComponent))"
                    items.append(ICCProfileItem(name: displayName, url: url, isFactory: false))
                }
            }
        }

        items.sort { a, b in
            let aPref = preferredNames.firstIndex(where: { a.name.localizedCaseInsensitiveContains($0) }) ?? 999
            let bPref = preferredNames.firstIndex(where: { b.name.localizedCaseInsensitiveContains($0) }) ?? 999
            if aPref != bPref { return aPref < bPref }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        cachedStandardProfiles = items
        cachedStandardProfilesAt = now
        return items
    }
}

// MARK: - 4. Two-Stage Lossless Brightness, Circadian Auto-Warmth, Grayscale & XDR Engine

enum BrightnessControlMode: String, Codable, CaseIterable {
    case software = "software"   // 60/120fps Zero-Flicker GPU Dimming (Default & Silkiest!)
    case combined = "hybrid"     // Hardware backlight (25..100%) + Software extra-dark (<25%)
    case hardware = "ddc"        // Pure Hardware Backlight 0..100

    var label: String {
        switch self {
        case .software: return "软件调光（画面压暗）"
        case .combined: return "硬件背光 + 极暗增强"
        case .hardware: return "纯调显示器物理背光"
        }
    }
}

struct DisplayVisualTuning: Codable, Equatable {
    var brightness: Double = 1.0          // Strictly 0.0 ... 1.0 (0% ... 100%)
    var brightnessMode: BrightnessControlMode = .software
    var brightnessModeExplicitlySet: Bool? = nil
    var colorTempKelvin: Double = 6500.0  // 3000K ... 8000K
    var contrast: Double = 1.0            // 0.70 ... 1.35
    var inverted: Bool = false
    var ddcVolume: Double = 50.0          // 0 ... 100
    var ddcMuted: Bool = false
    var ddcContrast: Double = 50.0        // 0 ... 100
}

enum BuiltinBrightnessSyncPolicy {
    /// Pure, side-effect-free resolver for syncing MacBook built-in hardware brightness (`DisplayServicesGetBrightness`).
    /// - Eliminates the `< 0.06` one-way sync lockout so raising macOS System Brightness to 100% ALWAYS updates the plugin.
    /// - Ignores involuntary `0.0` hardware readings during lid-close (`clamshellClosed`), display sleep (`displayAsleep`),
    ///   wake fade-in (`inWakeSettleWindow`), or unconfirmed single-tick transitions before `AppleClamshellState` latches.
    static func resolveSyncedBrightness(
        previousBrightness: Double,
        hardwareBrightness: Double?,
        clamshellClosed: Bool,
        displayAsleep: Bool,
        inWakeSettleWindow: Bool,
        zeroConfirmedWhileAwake: Bool = false
    ) -> Double {
        let clampedPrev = max(0.0, min(1.0, previousBrightness))
        guard !clamshellClosed, !displayAsleep, let hw = hardwareBrightness else {
            return clampedPrev
        }
        let clampedHW = max(0.0, min(1.0, hw))
        if clampedHW <= 0.005 {
            if inWakeSettleWindow {
                return clampedPrev
            }
            if clampedPrev > 0.05 && !zeroConfirmedWhileAwake {
                return clampedPrev
            }
        }
        return clampedHW
    }
}

final class BrightnessAndColorEngine {
    static let shared = BrightnessAndColorEngine()

    private typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private let getAppleBrightnessFn: GetBrightnessFn?
    private let setAppleBrightnessFn: SetBrightnessFn?
    private var circadianTimer: Timer?
    private var circadianEnabled: Bool = false
    private var circadianNightKelvin: Double = 4400.0
    private var circadianSleepPaused: Bool = false
    private var circadianManualOverrideDay: Int? = nil
    private var baselineTablesByDisplayID: [CGDirectDisplayID: (r: [CGGammaValue], g: [CGGammaValue], b: [CGGammaValue])] = [:]
    private var nonNeutralLUTDisplayIDs: Set<CGDirectDisplayID> = []

    func hasNonNeutralLUT(for displayID: CGDirectDisplayID) -> Bool {
        nonNeutralLUTDisplayIDs.contains(displayID)
    }

    private init() {
        let ds = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
        self.getAppleBrightnessFn = ds.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: GetBrightnessFn.self) }
        self.setAppleBrightnessFn = ds.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: SetBrightnessFn.self) }
    }

    func readNativeBrightness(for displayID: CGDirectDisplayID) -> Double? {
        guard let fn = getAppleBrightnessFn else { return nil }
        var val: Float = -1
        if fn(displayID, &val) == 0, val >= 0, val <= 1.0 {
            return Double(val)
        }
        return nil
    }

    @discardableResult
    func writeNativeBrightness(_ level: Double, for displayID: CGDirectDisplayID) -> Bool {
        guard let fn = setAppleBrightnessFn else { return false }
        let clamped = Float(max(0.0, min(1.0, level)))
        return fn(displayID, clamped) == 0
    }

    var isGrayscaleEnabled: Bool {
        get { CGDisplayUsesForceToGray() }
        set { CGDisplayForceToGray(newValue) }
    }

    func invalidateBaseline(for displayID: CGDirectDisplayID? = nil) {
        if let id = displayID {
            baselineTablesByDisplayID.removeValue(forKey: id)
        } else {
            baselineTablesByDisplayID.removeAll()
        }
    }

    // MARK: Circadian Smooth Twilight Warmth (Respects Same-Day Manual Overrides)

    func noteManualColorTempOverride() {
        circadianManualOverrideDay = Calendar.current.ordinality(of: .day, in: .year, for: Date())
    }

    static func circadianTargetKelvin(hour: Int, minute: Int, nightKelvin: Double = 4400.0) -> Double {
        let m = max(0, min(1439, hour * 60 + minute))
        let dayK = 6500.0
        // 06:30 (390) -> 07:30 (450): smooth dawn ramp back to 6500K
        if m >= 390 && m < 450 {
            let t = Double(m - 390) / 60.0
            return nightKelvin + (dayK - nightKelvin) * t
        }
        // 07:30 (450) -> 18:00 (1080): pure daytime 6500K
        if m >= 450 && m < 1080 {
            return dayK
        }
        // 18:00 (1080) -> 19:30 (1170): smooth 90-minute dusk warm transition
        if m >= 1080 && m < 1170 {
            let t = Double(m - 1080) / 90.0
            return dayK - (dayK - nightKelvin) * t
        }
        // 19:30 -> 06:30: night warmth
        return nightKelvin
    }

    func configureCircadianTimer(enabled: Bool, nightKelvin: Double = 4400.0) {
        circadianEnabled = enabled
        circadianNightKelvin = nightKelvin
        circadianTimer?.invalidate()
        circadianTimer = nil
        if enabled {
            circadianManualOverrideDay = nil
            if !circadianSleepPaused {
                applyCircadianPass(nightKelvin: nightKelvin)
                startCircadianTimerLocked()
            }
        }
    }

    func setCircadianSleepPaused(_ paused: Bool) {
        guard circadianSleepPaused != paused else { return }
        circadianSleepPaused = paused
        circadianTimer?.invalidate()
        circadianTimer = nil
        if !paused && circadianEnabled {
            applyCircadianPass(nightKelvin: circadianNightKelvin)
            startCircadianTimerLocked()
        }
    }

    private func startCircadianTimerLocked() {
        let t = Timer(timeInterval: 300, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.applyCircadianPass(nightKelvin: self.circadianNightKelvin)
        }
        t.tolerance = 30.0
        RunLoop.main.add(t, forMode: .common)
        circadianTimer = t
    }

    private func applyCircadianPass(nightKelvin: Double) {
        let now = Date()
        let today = Calendar.current.ordinality(of: .day, in: .year, for: now)
        if let overrideDay = circadianManualOverrideDay, overrideDay == today {
            return
        }
        let comps = Calendar.current.dateComponents([.hour, .minute], from: now)
        let targetK = Self.circadianTargetKelvin(hour: comps.hour ?? 12, minute: comps.minute ?? 0, nightKelvin: nightKelvin)
        let mgr = DisplayManager.shared
        for d in mgr.fastDisplaysSnapshot where d.isActive {
            let curK = mgr.currentTuning(for: d.uuid, fallback: d.tuning).colorTempKelvin
            if abs(curK - targetK) > 45 {
                mgr.updateVisualTuning(for: d, userInitiatedColorTemp: false) { $0.colorTempKelvin = targetK }
            }
        }
    }

    // MARK: Full-Range 120fps Silky GPU LUT (1024-Entry 10-bit vcgt-Preserving) + Hardware DDC Backlight + HDR Protection

    /// Monitor OSD backlight (0...1) that a given slider value produces in each brightness mode.
    static func hardwareRatio(forSliderBrightness brightness: Double, mode: BrightnessControlMode) -> Double {
        let b = max(0.0, min(1.0, brightness))
        switch mode {
        case .hardware: return b
        case .combined: return b >= 0.25 ? (b - 0.25) / 0.75 : 0.0
        case .software: return 1.0
        }
    }

    /// Inverse of `hardwareRatio`: slider value that matches a live OSD backlight reading.
    static func sliderBrightness(forHardwareRatio hardware: Double, mode: BrightnessControlMode, current: Double) -> Double {
        let h = max(0.0, min(1.0, hardware))
        switch mode {
        case .hardware: return h
        case .combined: return h <= 0.001 ? min(max(0.0, current), 0.25) : 0.25 + 0.75 * h
        case .software: return max(0.0, min(1.0, current))
        }
    }

    static func effectiveSoftwareDimFactor(
        brightness: Double,
        isBuiltin: Bool,
        mode: BrightnessControlMode,
        ddcConfirmed: Bool,
        suppressIntermediateDDC: Bool = false,
        preferHDR: Bool = false,
        ddcProbePending: Bool = false
    ) -> Double {
        let b = max(0.0, min(1.0, brightness))
        if isBuiltin || preferHDR {
            // Built-in Retina/XDR panels AND active HDR external pipes ALWAYS keep software LUT gain at 1.0
            // (zero SDR GPU LUT dimming — prevents PQ HDR tone-mapping clipping and double-dimming!).
            return 1.0
        }
        // In `.combined` mode, treat an in-flight / transient-retry DDC probe optimistically as hardware-managed
        // so resolution/wake transitions NEVER stack a gray software LUT on top of an already-dimmed physical backlight!
        let treatAsDDCManaged = ddcConfirmed || ddcProbePending
        if suppressIntermediateDDC {
            // Never stack full-range software LUT dimming on top of an already-dimmed .hardware or DDC .combined backlight!
            switch mode {
            case .software:
                return 0.08 + 0.92 * b
            case .hardware:
                return 1.0
            case .combined:
                if treatAsDDCManaged {
                    let threshold = 0.25
                    if b >= threshold { return 1.0 }
                    let subRatio = max(0.0, b / threshold)
                    return 0.10 + 0.90 * subRatio
                } else {
                    return 0.08 + 0.92 * b
                }
            }
        }
        switch mode {
        case .software:
            return 0.08 + 0.92 * b
        case .hardware:
            return 1.0
        case .combined:
            if treatAsDDCManaged {
                let threshold = 0.25
                if b >= threshold {
                    return 1.0
                }
                let subRatio = max(0.0, b / threshold)
                return 0.10 + 0.90 * subRatio
            } else {
                return 0.08 + 0.92 * b
            }
        }
    }

    func applyTuning(
        _ tuning: DisplayVisualTuning,
        to displayID: CGDirectDisplayID,
        isBuiltin: Bool,
        vendor: UInt32 = 0,
        model: UInt32 = 0,
        serial: UInt32 = 0,
        routeID: Int,
        synchronousDDC: Bool = false,
        suppressIntermediateDDC: Bool = false,
        lutOnly: Bool = false,
        preferHDR: Bool = false
    ) {
        let b = max(0.0, min(1.0, tuning.brightness))
        let effectiveHDR = preferHDR || (!isBuiltin && cgDisplayIsTrulyActive(displayID) && SkyLightBridge.shared.isHDREnabled(displayID))
        let ddcConfirmed = isBuiltin ? false : AppleSiliconDDC.shared.isDDCConfirmedResponsive(
            vendor: vendor,
            model: model,
            serial: serial,
            routeID: routeID
        )
        let ddcProbePending = isBuiltin ? false : AppleSiliconDDC.shared.isDDCProbePendingOrEverResponsive(
            vendor: vendor,
            model: model,
            serial: serial,
            routeID: routeID
        )
        let softwareDimFactor = Self.effectiveSoftwareDimFactor(
            brightness: b,
            isBuiltin: isBuiltin,
            mode: tuning.brightnessMode,
            ddcConfirmed: ddcConfirmed,
            suppressIntermediateDDC: suppressIntermediateDDC,
            preferHDR: effectiveHDR,
            ddcProbePending: ddcProbePending
        )

        if !lutOnly {
            if isBuiltin {
                _ = writeNativeBrightness(b, for: displayID)
            } else if !suppressIntermediateDDC {
                if effectiveHDR {
                    // Under active PQ/HLG HDR, route brightness strictly through DDC hardware backlight if responsive!
                    if ddcConfirmed {
                        let hwRatio: Double
                        if tuning.brightnessMode == .combined {
                            let threshold = 0.25
                            hwRatio = (b >= threshold) ? ((b - threshold) / (1.0 - threshold)) : 0.0
                        } else {
                            hwRatio = b
                        }
                        AppleSiliconDDC.shared.writeVCPNormalized(
                            vendor: vendor,
                            model: model,
                            serial: serial,
                            routeID: routeID,
                            code: AppleSiliconDDC.vcpBrightness,
                            ratio: hwRatio,
                            synchronous: synchronousDDC
                        )
                    }
                } else {
                    switch tuning.brightnessMode {
                    case .software:
                        break
                    case .hardware:
                        AppleSiliconDDC.shared.writeVCPNormalized(
                            vendor: vendor,
                            model: model,
                            serial: serial,
                            routeID: routeID,
                            code: AppleSiliconDDC.vcpBrightness,
                            ratio: b,
                            synchronous: synchronousDDC
                        )
                    case .combined:
                        if ddcConfirmed {
                            let threshold = 0.25
                            let hwRatio = (b >= threshold) ? ((b - threshold) / (1.0 - threshold)) : 0.0
                            AppleSiliconDDC.shared.writeVCPNormalized(
                                vendor: vendor,
                                model: model,
                                serial: serial,
                                routeID: routeID,
                                code: AppleSiliconDDC.vcpBrightness,
                                ratio: hwRatio,
                                synchronous: synchronousDDC
                            )
                        }
                    }
                }
            }
        }

        // Hardware-only key repeats and ALS steps must not rewrite a neutral calibration table.
        // A forced LUT reapply (startup, HDR transition, probe) and the first frame leaving a custom
        // curve still go through the normal restoration path.
        if !lutOnly && !hasNonNeutralLUT(for: displayID) &&
            (effectiveHDR || Self.isNeutralCurve(gain: softwareDimFactor, kelvin: tuning.colorTempKelvin,
                                                  contrast: tuning.contrast, inverted: tuning.inverted)) {
            return
        }
        if effectiveHDR {
            // NEVER apply SDR GPU LUT dimming/contrast/colorTemp over PQ HDR — restore neutral vcgt/identity LUT cleanly!
            applyGammaLUT(
                displayID: displayID,
                brightnessGain: 1.0,
                kelvin: 6500.0,
                contrast: 1.0,
                inverted: false
            )
            return
        }

        applyGammaLUT(
            displayID: displayID,
            brightnessGain: softwareDimFactor,
            kelvin: tuning.colorTempKelvin,
            contrast: tuning.contrast,
            inverted: tuning.inverted
        )
    }

    func resetAllColorTables() {
        baselineTablesByDisplayID.removeAll()
        nonNeutralLUTDisplayIDs.removeAll()
        CGDisplayRestoreColorSyncSettings()
    }

    static func gammaTableCapacity(for displayID: CGDirectDisplayID) -> Int {
        let raw = Int(CGDisplayGammaTableCapacity(displayID))
        guard raw >= 256 else { return 256 }
        return min(1024, raw)
    }

    static func isValidBaselineCurve(_ r: [CGGammaValue], _ g: [CGGammaValue], _ b: [CGGammaValue]) -> Bool {
        let count = r.count
        guard count >= 256, count <= 1024, g.count == count, b.count == count else { return false }
        let last = count - 1
        let mid = count / 2
        // Hard mathematical guard: reject dimmed/wake-fading/inverted curves (e.g. peak 0.120) while preserving
        // legitimate warm white-point D50/D55 calibrated vcgt profiles (whose blue channel peak may be 0.70–0.88).
        let maxPeak = max(r[last], max(g[last], b[last]))
        let minPeak = min(r[last], min(g[last], b[last]))
        guard r[0] >= 0.0 && r[0] <= 0.08,
              g[0] >= 0.0 && g[0] <= 0.08,
              b[0] >= 0.0 && b[0] <= 0.08,
              maxPeak >= 0.85 && maxPeak <= 1.001,
              minPeak >= 0.50 && minPeak <= 1.001,
              r[mid] > r[0] && r[last] > r[mid],
              g[mid] > g[0] && g[last] > g[mid],
              b[mid] > b[0] && b[last] > b[mid] else {
            return false
        }
        return true
    }

    /// Reads static `vcgt` calibration tag directly from the display's ICC profile file on disk — NEVER reads live GPU
    /// `CGGetDisplayTransferByTable` (which can be poisoned by macOS wake fade-in animations or prior dimming!).
    private static func readStaticICCVCGTBaseline(for displayID: CGDirectDisplayID, count: Int) -> (r: [CGGammaValue], g: [CGGammaValue], b: [CGGammaValue])? {
        let targetCount = max(256, min(1024, count))
        guard let url = ColorProfileManager.shared.activeProfileURL(for: displayID),
              let prof = ColorSyncProfileCreateWithURL(url as CFURL, nil)?.takeRetainedValue(),
              let tagData = ColorSyncProfileCopyTag(prof, "vcgt" as CFString)?.takeRetainedValue() as Data?,
              tagData.count >= 18 else {
            return nil
        }

        func beU16(_ offset: Int) -> Int {
            (Int(tagData[offset]) << 8) | Int(tagData[offset + 1])
        }
        func beU32(_ offset: Int) -> UInt32 {
            (UInt32(tagData[offset]) << 24) | (UInt32(tagData[offset + 1]) << 16) | (UInt32(tagData[offset + 2]) << 8) | UInt32(tagData[offset + 3])
        }
        func beFixed16(_ offset: Int) -> Double {
            Double(Int32(bitPattern: beU32(offset))) / 65536.0
        }

        let denom = Double(targetCount - 1)
        let parmType = beU32(8)
        if parmType == 1 && tagData.count >= 48 {
            // Formula vcgt: 3 channels x (gamma, min, max) in 16.16 fixed-point
            var chans: [[CGGammaValue]] = []
            for ch in 0..<3 {
                let baseOff = 12 + ch * 12
                let gamma = beFixed16(baseOff)
                let minV = beFixed16(baseOff + 4)
                let maxV = beFixed16(baseOff + 8)
                guard gamma > 0.2 && gamma < 4.0 else { return nil }
                var arr = [CGGammaValue](repeating: 0, count: targetCount)
                for i in 0..<targetCount {
                    let x = Double(i) / denom
                    arr[i] = CGGammaValue(max(0.0, min(1.0, minV + (maxV - minV) * pow(x, gamma))))
                }
                chans.append(arr)
            }
            if isValidBaselineCurve(chans[0], chans[1], chans[2]) {
                return (chans[0], chans[1], chans[2])
            }
        } else if parmType == 0 {
            // Table vcgt: channels, entryCount, entrySize
            let channels = beU16(12)
            let entryCount = beU16(14)
            let entrySize = beU16(16)
            guard channels == 3, entryCount >= 2, (entrySize == 1 || entrySize == 2) else { return nil }
            let needed = 18 + channels * entryCount * entrySize
            guard tagData.count >= needed else { return nil }

            var chans: [[CGGammaValue]] = []
            for ch in 0..<3 {
                var raw = [Double](repeating: 0, count: entryCount)
                let chStart = 18 + ch * entryCount * entrySize
                for j in 0..<entryCount {
                    if entrySize == 1 {
                        raw[j] = Double(tagData[chStart + j]) / 255.0
                    } else {
                        raw[j] = Double(beU16(chStart + j * 2)) / 65535.0
                    }
                }
                var arr = [CGGammaValue](repeating: 0, count: targetCount)
                for i in 0..<targetCount {
                    let pos = Double(i) / denom * Double(entryCount - 1)
                    let lo = Int(floor(pos))
                    let hi = min(entryCount - 1, lo + 1)
                    let frac = pos - Double(lo)
                    arr[i] = CGGammaValue(max(0.0, min(1.0, raw[lo] * (1.0 - frac) + raw[hi] * frac)))
                }
                chans.append(arr)
            }
            if isValidBaselineCurve(chans[0], chans[1], chans[2]) {
                return (chans[0], chans[1], chans[2])
            }
        }
        return nil
    }

    private func baselineTable(for displayID: CGDirectDisplayID) -> (r: [CGGammaValue], g: [CGGammaValue], b: [CGGammaValue]) {
        let cap = Self.gammaTableCapacity(for: displayID)
        if let cached = baselineTablesByDisplayID[displayID],
           cached.r.count == cap,
           Self.isValidBaselineCurve(cached.r, cached.g, cached.b) {
            return cached
        }
        if let staticVCGT = Self.readStaticICCVCGTBaseline(for: displayID, count: cap) {
            baselineTablesByDisplayID[displayID] = staticVCGT
            return staticVCGT
        }
        var idTable = [CGGammaValue](repeating: 0, count: cap)
        let denom = Double(cap - 1)
        for i in 0..<cap { idTable[i] = CGGammaValue(Double(i) / denom) }
        let table = (idTable, idTable, idTable)
        baselineTablesByDisplayID[displayID] = table
        return table
    }

    private func sampleCurve(_ curve: [CGGammaValue], at normalizedX: Double) -> Double {
        let pos = max(0.0, min(1.0, normalizedX)) * Double(curve.count - 1)
        let lo = Int(floor(pos))
        let hi = min(curve.count - 1, lo + 1)
        let frac = pos - Double(lo)
        return Double(curve[lo]) * (1.0 - frac) + Double(curve[hi]) * frac
    }

    static func isNeutralCurve(gain: Double, kelvin: Double, contrast: Double, inverted: Bool) -> Bool {
        abs(gain - 1.0) < 0.002 && abs(kelvin - 6500.0) < 35.0 && abs(contrast - 1.0) < 0.004 && !inverted
    }

    private func applyGammaLUT(
        displayID: CGDirectDisplayID,
        brightnessGain: Double,
        kelvin: Double,
        contrast: Double,
        inverted: Bool
    ) {
        var table = renderGammaTable(displayID: displayID, brightnessGain: brightnessGain, kelvin: kelvin,
                                     contrast: contrast, inverted: inverted)
        let count = UInt32(table.r.count)
        guard CGSetDisplayTransferByTable(displayID, count, &table.r, &table.g, &table.b) == .success else { return }
        if table.neutral { nonNeutralLUTDisplayIDs.remove(displayID) }
        else { nonNeutralLUTDisplayIDs.insert(displayID) }
    }

    /// Build the actual calibration curve in memory. Self-tests must never flash the user's screen.
    func renderGammaTable(displayID: CGDirectDisplayID, brightnessGain: Double, kelvin: Double,
                          contrast: Double, inverted: Bool)
        -> (r: [CGGammaValue], g: [CGGammaValue], b: [CGGammaValue], neutral: Bool) {
        let base = baselineTable(for: displayID)
        let count = base.r.count
        let (rTemp, gTemp, bTemp) = Self.kelvinToRGBMultipliers(kelvin)
        let isNeutral = Self.isNeutralCurve(gain: brightnessGain, kelvin: kelvin, contrast: contrast, inverted: inverted)
        if isNeutral { return (base.r, base.g, base.b, true) }

        var redTable = [CGGammaValue](repeating: 0, count: count)
        var greenTable = [CGGammaValue](repeating: 0, count: count)
        var blueTable = [CGGammaValue](repeating: 0, count: count)
        let hasContrast = abs(contrast - 1.0) >= 0.004
        let denom = Double(count - 1)

        for i in 0..<count {
            let br: Double
            let bg: Double
            let bb: Double
            if !hasContrast && !inverted {
                br = Double(base.r[i])
                bg = Double(base.g[i])
                bb = Double(base.b[i])
            } else {
                var x = Double(i) / denom
                if hasContrast {
                    x = ((x - 0.5) * contrast) + 0.5
                }
                x = max(0.0, min(1.0, x))
                if inverted {
                    x = 1.0 - x
                }
                br = sampleCurve(base.r, at: x)
                bg = sampleCurve(base.g, at: x)
                bb = sampleCurve(base.b, at: x)
            }
            redTable[i] = CGGammaValue(max(0.0, min(1.0, br * brightnessGain * rTemp)))
            greenTable[i] = CGGammaValue(max(0.0, min(1.0, bg * brightnessGain * gTemp)))
            blueTable[i] = CGGammaValue(max(0.0, min(1.0, bb * brightnessGain * bTemp)))
        }

        return (redTable, greenTable, blueTable, false)
    }

    static func kelvinToRGBMultipliers(_ kelvin: Double) -> (Double, Double, Double) {
        if abs(kelvin - 6500.0) < 35.0 {
            return (1.0, 1.0, 1.0)
        }
        let temp = max(2500.0, min(9000.0, kelvin)) / 100.0
        let r: Double
        let g: Double
        let b: Double

        if temp <= 66.0 {
            r = 255.0
            g = 99.4708025861 * log(temp) - 161.1195681661
            b = (temp <= 19.0) ? 0.0 : (138.5177312231 * log(temp - 10.0) - 305.0447927307)
        } else {
            r = 329.698727446 * pow(temp - 60.0, -0.1332047592)
            g = 288.1221695283 * pow(temp - 60.0, -0.0755148492)
            b = 255.0
        }

        return (
            max(0.2, min(1.0, r / 255.0)),
            max(0.2, min(1.0, g / 255.0)),
            max(0.1, min(1.0, b / 255.0))
        )
    }
}

// MARK: - 6. Pure Magnetic Edge-Tangency Display Arrangement Snap Engine (Zero Overlap, Zero Floating!)

enum DisplaySnapSide: String, Equatable {
    case left, right, top, bottom
}

struct DisplaySnapResult: Equatable {
    let origin: CGPoint
    let snappedSide: DisplaySnapSide
    let anchorIndex: Int
}

enum DisplaySnapEngine {
    /// Snaps `movingSize` at `proposedOrigin` cleanly tangent to the nearest edge of `others`,
    /// guaranteeing ZERO overlap and ZERO floating detachment, with 80pt corner/center alignment magnets.
    static func snap(
        movingSize: CGSize,
        proposedOrigin: CGPoint,
        others: [CGRect],
        alignMagnet: CGFloat = 80.0
    ) -> DisplaySnapResult {
        guard !others.isEmpty else {
            return DisplaySnapResult(origin: proposedOrigin, snappedSide: .right, anchorIndex: 0)
        }

        let w = movingSize.width
        let h = movingSize.height
        let propCenter = CGPoint(x: proposedOrigin.x + w * 0.5, y: proposedOrigin.y + h * 0.5)

        var bestCandidate: DisplaySnapResult?
        var bestDistSq: CGFloat = .greatestFiniteMagnitude

        func evaluateCandidate(x rawX: CGFloat, y rawY: CGFloat, side: DisplaySnapSide, anchorIdx: Int, anchor: CGRect) {
            var x = rawX
            var y = rawY

            // Secondary magnetic alignment along the tangent axis
            if side == .left || side == .right {
                // Clamp vertical range so screens share at least 20% edge contact (never corner-barely-detached)
                let minTouchY = anchor.minY - h + min(h, anchor.height) * 0.20
                let maxTouchY = anchor.maxY - min(h, anchor.height) * 0.20
                y = max(minTouchY, min(maxTouchY, y))

                if abs(y - anchor.minY) < alignMagnet {
                    y = anchor.minY
                } else if abs((y + h) - anchor.maxY) < alignMagnet {
                    y = anchor.maxY - h
                } else if abs((y + h * 0.5) - anchor.midY) < alignMagnet * 0.65 {
                    y = anchor.midY - h * 0.5
                }
            } else {
                let minTouchX = anchor.minX - w + min(w, anchor.width) * 0.20
                let maxTouchX = anchor.maxX - min(w, anchor.width) * 0.20
                x = max(minTouchX, min(maxTouchX, x))

                if abs(x - anchor.minX) < alignMagnet {
                    x = anchor.minX
                } else if abs((x + w) - anchor.maxX) < alignMagnet {
                    x = anchor.maxX - w
                } else if abs((x + w * 0.5) - anchor.midX) < alignMagnet * 0.65 {
                    x = anchor.midX - w * 0.5
                }
            }

            let candRect = CGRect(x: x.rounded(), y: y.rounded(), width: w, height: h)
            // Reject candidates that overlap ANY other screen by more than 1pt
            let overlapsAny = others.contains { ob in
                let inter = candRect.intersection(ob)
                return !inter.isNull && inter.width > 1.0 && inter.height > 1.0
            }
            if overlapsAny { return }

            let candCenter = CGPoint(x: candRect.midX, y: candRect.midY)
            let dx = candCenter.x - propCenter.x
            let dy = candCenter.y - propCenter.y
            let distSq = dx * dx + dy * dy
            if distSq < bestDistSq {
                bestDistSq = distSq
                bestCandidate = DisplaySnapResult(origin: candRect.origin, snappedSide: side, anchorIndex: anchorIdx)
            }
        }

        for (idx, ob) in others.enumerated() {
            evaluateCandidate(x: ob.minX - w, y: proposedOrigin.y, side: .left, anchorIdx: idx, anchor: ob)
            evaluateCandidate(x: ob.maxX, y: proposedOrigin.y, side: .right, anchorIdx: idx, anchor: ob)
            evaluateCandidate(x: proposedOrigin.x, y: ob.minY - h, side: .top, anchorIdx: idx, anchor: ob)
            evaluateCandidate(x: proposedOrigin.x, y: ob.maxY, side: .bottom, anchorIdx: idx, anchor: ob)
        }

        return bestCandidate ?? DisplaySnapResult(
            origin: CGPoint(x: others[0].maxX.rounded(), y: others[0].minY.rounded()),
            snappedSide: .right,
            anchorIndex: 0
        )
    }
}

// MARK: - 7. Direct Apple Silicon SPU ALS Hardware Sensor Reader + Anti-Flicker Ambient Light Sync Engine

final class AppleSiliconALSReader {
    static let shared = AppleSiliconALSReader()

    private typealias CreateClientFn = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
    private typealias SetMatchingFn  = @convention(c) (CFTypeRef, CFDictionary) -> Void
    private typealias CopyServicesFn = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
    private typealias CopyEventFn    = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
    private typealias GetFloatFn     = @convention(c) (CFTypeRef, UInt32) -> Double

    private let createClientFn: CreateClientFn?
    private let setMatchingFn: SetMatchingFn?
    private let copyServicesFn: CopyServicesFn?
    private let copyEventFn: CopyEventFn?
    private let getFloatFn: GetFloatFn?

    private var hidClient: CFTypeRef?
    private var alsService: CFTypeRef?
    private let lock = NSLock()

    private static let kIOHIDEventTypeAmbientLightSensor: Int64 = 12
    private static let kIOHIDEventFieldAmbientLightSensorLevel: UInt32 = 12 << 16

    private init() {
        let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
        self.createClientFn = iokit.flatMap { dlsym($0, "IOHIDEventSystemClientCreate") }.map { unsafeBitCast($0, to: CreateClientFn.self) }
        self.setMatchingFn  = iokit.flatMap { dlsym($0, "IOHIDEventSystemClientSetMatching") }.map { unsafeBitCast($0, to: SetMatchingFn.self) }
        self.copyServicesFn = iokit.flatMap { dlsym($0, "IOHIDEventSystemClientCopyServices") }.map { unsafeBitCast($0, to: CopyServicesFn.self) }
        self.copyEventFn    = iokit.flatMap { dlsym($0, "IOHIDServiceClientCopyEvent") }.map { unsafeBitCast($0, to: CopyEventFn.self) }
        self.getFloatFn     = iokit.flatMap { dlsym($0, "IOHIDEventGetFloatValue") }.map { unsafeBitCast($0, to: GetFloatFn.self) }
    }

    var isSupported: Bool {
        createClientFn != nil && setMatchingFn != nil && copyServicesFn != nil && copyEventFn != nil && getFloatFn != nil
    }

    private func ensureServiceLocked() -> CFTypeRef? {
        if let svc = alsService { return svc }
        guard let createClientFn, let setMatchingFn, let copyServicesFn else { return nil }
        if hidClient == nil {
            guard let client = createClientFn(kCFAllocatorDefault)?.takeRetainedValue() else { return nil }
            let matching: [String: Any] = ["PrimaryUsagePage": 0xFF00, "PrimaryUsage": 4]
            setMatchingFn(client, matching as CFDictionary)
            hidClient = client
        }
        guard let client = hidClient,
              let services = copyServicesFn(client)?.takeRetainedValue() as? [AnyObject],
              let first = services.first else {
            return nil
        }
        alsService = first as CFTypeRef
        return alsService
    }

    func invalidate() {
        lock.lock()
        alsService = nil
        hidClient = nil
        lock.unlock()
    }

    /// Reads real-time calibrated ambient illuminance (Lux) straight from Apple Silicon's AOP/SPU `als` sensor.
    /// Works even when the MacBook built-in LCD panel is soft-disconnected, as long as the physical lid is open/half-ajar!
    /// Returns nil when the lid is physically shut (`AppleClamshellState == true`) or sensor is unavailable.
    func readCurrentLux(skipClamshellCheck: Bool = false) -> Double? {
        guard isSupported else { return nil }
        if !skipClamshellCheck {
            guard !SkyLightBridge.shared.isClamshellClosed() else { return nil }
        }

        lock.lock()
        defer { lock.unlock() }

        guard let copyEventFn, let getFloatFn else { return nil }
        guard let svc = ensureServiceLocked() else { return nil }

        if let ev = copyEventFn(svc, Self.kIOHIDEventTypeAmbientLightSensor, 0, 0)?.takeRetainedValue() {
            let lux = getFloatFn(ev, Self.kIOHIDEventFieldAmbientLightSensorLevel)
            if lux.isFinite && lux >= 0.0 && lux <= 150_000.0 {
                return lux
            }
        }

        // Retry once after refreshing cached HID service (e.g., right after deep sleep wake)
        alsService = nil
        if let freshSvc = ensureServiceLocked(),
           let ev = copyEventFn(freshSvc, Self.kIOHIDEventTypeAmbientLightSensor, 0, 0)?.takeRetainedValue() {
            let lux = getFloatFn(ev, Self.kIOHIDEventFieldAmbientLightSensorLevel)
            if lux.isFinite && lux >= 0.0 && lux <= 150_000.0 {
                return lux
            }
        }
        return nil
    }
}

// MARK: - 7. Zero-CPU Kernel IOKit Event Monitor (Instant Clamshell Lid + External Display Unplug Notifications)

final class HardwareKernelEventMonitor {
    static let shared = HardwareKernelEventMonitor()

    var onClamshellChanged: ((Bool) -> Void)?
    var onExternalDisplayHardwareTerminated: (() -> Void)?

    private var notifyPort: IONotificationPortRef?
    private var runLoopSource: CFRunLoopSource?
    private var rootDomainInterest: io_object_t = 0
    private var dcpTerminatedIter: io_iterator_t = 0
    private var lastObservedClamshell: Bool? = nil
    private var isStarted: Bool = false

    private init() {}

    deinit {
        stop()
    }

    func start() {
        guard !isStarted else { return }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        guard let rlSrc = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue() else {
            IONotificationPortDestroy(port)
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), rlSrc, .commonModes)
        self.notifyPort = port
        self.runLoopSource = rlSrc
        self.isStarted = true

        let refCon = Unmanaged.passUnretained(self).toOpaque()

        // 1. Instant lid open/close callback via IOPMrootDomain kIOGeneralInterest (0 idle wakeups!)
        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        if rootDomain != 0 {
            let initialClosed = Self.readClamshellProperty(from: rootDomain)
            self.lastObservedClamshell = initialClosed
            SkyLightBridge.shared.updateCachedClamshellState(initialClosed)

            let interestCB: IOServiceInterestCallback = { refCon, service, _, _ in
                guard let refCon else { return }
                let monitor = Unmanaged<HardwareKernelEventMonitor>.fromOpaque(refCon).takeUnretainedValue()
                let nowClosed = HardwareKernelEventMonitor.readClamshellProperty(from: service)
                SkyLightBridge.shared.updateCachedClamshellState(nowClosed)
                if monitor.lastObservedClamshell != nowClosed {
                    monitor.lastObservedClamshell = nowClosed
                    DispatchQueue.main.async {
                        monitor.onClamshellChanged?(nowClosed)
                    }
                }
            }
            var interestObj: io_object_t = 0
            if IOServiceAddInterestNotification(port, rootDomain, kIOGeneralInterest, interestCB, refCon, &interestObj) == KERN_SUCCESS {
                self.rootDomainInterest = interestObj
            }
            IOObjectRelease(rootDomain)
        }

        // 2. Instant external display cable-unplug callback via DCPAVServiceProxy termination (catches USB-C, DP & non-PD HDMI!)
        if let matching = IOServiceMatching("DCPAVServiceProxy") {
            let termCB: IOServiceMatchingCallback = { refCon, iterator in
                guard let refCon else {
                    while case let svc = IOIteratorNext(iterator), svc != 0 { IOObjectRelease(svc) }
                    return
                }
                let monitor = Unmanaged<HardwareKernelEventMonitor>.fromOpaque(refCon).takeUnretainedValue()
                var sawAny = false
                while case let svc = IOIteratorNext(iterator), svc != 0 {
                    sawAny = true
                    IOObjectRelease(svc)
                }
                if sawAny {
                    DispatchQueue.main.async {
                        monitor.onExternalDisplayHardwareTerminated?()
                    }
                }
            }
            var iter: io_iterator_t = 0
            if IOServiceAddMatchingNotification(port, kIOTerminatedNotification, matching, termCB, refCon, &iter) == KERN_SUCCESS {
                // Drain iterator once immediately to arm the kernel notification!
                while case let svc = IOIteratorNext(iter), svc != 0 {
                    IOObjectRelease(svc)
                }
                self.dcpTerminatedIter = iter
            }
        }
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        if rootDomainInterest != 0 {
            IOObjectRelease(rootDomainInterest)
            rootDomainInterest = 0
        }
        if dcpTerminatedIter != 0 {
            IOObjectRelease(dcpTerminatedIter)
            dcpTerminatedIter = 0
        }
        if let rlSrc = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), rlSrc, .commonModes)
            runLoopSource = nil
        }
        if let port = notifyPort {
            IONotificationPortDestroy(port)
            notifyPort = nil
        }
    }

    private static func readClamshellProperty(from service: io_service_t) -> Bool {
        if let prop = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() {
            if let b = prop as? Bool { return b }
            if let n = prop as? NSNumber { return n.boolValue }
        }
        return false
    }
}

final class AmbientLightSyncEngine {
    static let shared = AmbientLightSyncEngine()

    private var sensorMisses = 0
    private var retry = AmbientRetry()
    private var animTimer: Timer?
    private var animTimerIsHardwarePaced: Bool = false
    private var animTargetsByUUID: [String: Double] = [:]
    private var lastHardwareStepAtByUUID: [String: CFAbsoluteTime] = [:]
    private var smoothedBaseLevel: Double?
    private var pendingBigShiftCount: Int = 0
    private var steadyTickCount: Int = 0
    private var lastObservedBuiltinBrightness: Double?
    private var isApplyingAmbientSync: Bool = false
    private var verification = AmbientVerification()
    private var isUserEnabled: Bool = false
    private var isSystemOrDisplayAsleep: Bool = false
    private var currentSampleInterval: TimeInterval = 0
    private var suppressSensorUntil: CFAbsoluteTime = 0
    private var wasClamshellClosed: Bool = false
    private var latestLuxTimestamp: CFAbsoluteTime = 0
    private(set) var latestLuxReading: Double?

    private init() {}

    func isAnimating(uuid: String) -> Bool {
        animTargetsByUUID[uuid] != nil
    }

    /// Pure adaptive sampling policy:
    /// - `nil` (`0.0 Hz`, timer completely stopped!) when disabled, 0 active external displays (MacBook on battery!),
    ///   system/displays asleep, or clamshell closed.
    /// - `1.5s` while ambient light is actively shifting or animating.
    /// - 4s when steady, 8s after about one minute. Missing data backs off to 30s.
    static func desiredSampleInterval(
        enabled: Bool,
        activeExternalCount: Int,
        asleep: Bool,
        clamshellClosed: Bool,
        steadyTickCount: Int,
        animating: Bool,
        misses: Int = 0
    ) -> TimeInterval? {
        guard enabled, activeExternalCount > 0, !asleep, !clamshellClosed else {
            return nil
        }
        if !animating && misses >= 3 {
            return min(30, 4 * pow(2, Double(min(3, misses - 3))))
        }
        if animating || steadyTickCount < 4 {
            return 1.5
        }
        return steadyTickCount >= 18 ? 8.0 : 4.0
    }

    func setSystemOrDisplayAsleep(_ asleep: Bool) {
        isSystemOrDisplayAsleep = asleep
        if asleep {
            stopAnimationLoop()
        }
        syncRuntimePowerState()
    }

    func syncRuntimePowerState() {
        let mgr = DisplayManager.shared
        let enabled = isUserEnabled && (mgr.state.ambientLightFollowEnabled ?? true)
        let activeExtCount = mgr.fastDisplaysSnapshot.reduce(0) { $0 + ((!$1.isBuiltin && $1.isActive) ? 1 : 0) }
        let clamshell = SkyLightBridge.shared.isClamshellClosed()
        let targetInterval = Self.desiredSampleInterval(
            enabled: enabled,
            activeExternalCount: activeExtCount,
            asleep: isSystemOrDisplayAsleep,
            clamshellClosed: clamshell,
            steadyTickCount: steadyTickCount,
            animating: animTimer != nil,
            misses: sensorMisses
        )
        guard let interval = targetInterval else {
            if currentSampleInterval != 0 { PowerScheduleDriver.shared.setSensor(nil) }
            currentSampleInterval = 0
            stopAnimationLoop()
            return
        }
        guard currentSampleInterval != interval else { return }
        currentSampleInterval = interval
        PowerScheduleDriver.shared.setSensor(interval) { [weak self] in
            self?.sampleSensorAndUpdateTargets()
        }
    }

    /// Freezes ambient sensor auto-dimming briefly across sleep/wake and lid-close/reopen transitions
    /// so stale pre-sleep `0.0 lux` SPU samples or lid-lifting finger shadows never drag external displays to minimum!
    func noteWakeOrTopologyTransition(duration: TimeInterval = 2.5) {
        suppressSensorUntil = max(suppressSensorUntil, CFAbsoluteTimeGetCurrent() + duration)
        stopAnimationLoop()
        smoothedBaseLevel = nil
        latestLuxReading = nil
        latestLuxTimestamp = 0
        pendingBigShiftCount = 0
        steadyTickCount = 0
        sensorMisses = 0
        retry = AmbientRetry()
    }

    static func luxToBaseBrightness(_ lux: Double) -> Double {
        let clampedLux = max(0.0, min(2000.0, lux))
        let norm = log10(clampedLux + 1.0) / log10(901.0)
        return max(0.14, min(1.0, 0.14 + 0.86 * norm))
    }

    static func emaSmooth(previous: Double?, sample: Double, alpha: Double = 0.42) -> Double {
        guard let prev = previous else { return sample }
        return prev * (1.0 - alpha) + sample * alpha
    }

    static func computeSyncedBrightness(baseLevel: Double, offset: Double) -> Double {
        return max(0.08, min(1.0, baseLevel + offset))
    }

    static func computeUpdatedOffset(externalLevel: Double, baseLevel: Double) -> Double {
        return max(-0.85, min(0.85, externalLevel - baseLevel))
    }

    func currentAmbientBaseLevel(applyFilter: Bool = true, skipClamshellCheck: Bool = false) -> (level: Double, lux: Double?)? {
        if let rawLux = AppleSiliconALSReader.shared.readCurrentLux(skipClamshellCheck: skipClamshellCheck) {
            latestLuxReading = rawLux
            latestLuxTimestamp = CFAbsoluteTimeGetCurrent()
            let instantBase = Self.luxToBaseBrightness(rawLux)
            if !applyFilter {
                smoothedBaseLevel = instantBase
                pendingBigShiftCount = 0
                return (instantBase, rawLux)
            }
            if let prev = smoothedBaseLevel {
                if abs(instantBase - prev) > 0.08 {
                    pendingBigShiftCount += 1
                    // Require 2 consecutive ticks for pitch-black < 1.0 lux plunges (~3s at 1.5s interval, guards slow lid close),
                    // while normal room lamp switches (>= 1.0 lux) respond in 1 confirmation tick (~1.5–4s).
                    let requiredConfirmTicks = (rawLux < 1.0 && prev > 0.25) ? 2 : 1
                    if pendingBigShiftCount < requiredConfirmTicks {
                        return (prev, rawLux)
                    }
                } else {
                    pendingBigShiftCount = 0
                }
            }
            let filtered = Self.emaSmooth(previous: smoothedBaseLevel, sample: instantBase, alpha: 0.55)
            smoothedBaseLevel = filtered
            return (filtered, rawLux)
        }
        let mgr = DisplayManager.shared
        if let builtin = mgr.fastDisplaysSnapshot.first(where: { $0.isBuiltin && $0.isActive }),
           cgDisplayIsTrulyActive(builtin.displayID),
           !cgDisplayIsTrulyAsleep(builtin.displayID),
           let hwB = BrightnessAndColorEngine.shared.readNativeBrightness(for: builtin.displayID),
           hwB > 0.02 {
            return (max(0.14, hwB), nil)
        }
        return nil
    }

    func configure(enabled: Bool) {
        sensorMisses = 0
        retry = AmbientRetry()
        isUserEnabled = enabled
        PowerScheduleDriver.shared.setSensor(nil)
        currentSampleInterval = 0
        stopAnimationLoop()
        smoothedBaseLevel = nil
        pendingBigShiftCount = 0
        steadyTickCount = 0
        lastObservedBuiltinBrightness = nil
        wasClamshellClosed = SkyLightBridge.shared.isClamshellClosed()
        guard enabled else { return }

        let activeExtCount = DisplayManager.shared.fastDisplaysSnapshot.reduce(0) { $0 + ((!$1.isBuiltin && $1.isActive) ? 1 : 0) }
        if !wasClamshellClosed && activeExtCount > 0, let reading = currentAmbientBaseLevel(applyFilter: false, skipClamshellCheck: true) {
            seedMissingOffsets(baseLevel: reading.level)
            if reading.lux == nil {
                lastObservedBuiltinBrightness = reading.level
            }
        }
        syncRuntimePowerState()
    }

    func recordManualExternalBrightness(_ externalLevel: Double, for display: ManagedDisplay) {
        guard !display.isBuiltin, !isApplyingAmbientSync else { return }
        // Immediately yield any ongoing animation on this display to the user's manual gesture!
        retry.reset(display.uuid)
        verification.cancel(display.uuid)
        animTargetsByUUID.removeValue(forKey: display.uuid)
        if animTargetsByUUID.isEmpty { stopAnimationLoop() }

        let mgr = DisplayManager.shared
        guard mgr.state.ambientLightFollowEnabled ?? true else { return }
        // Fast-path during 120fps slider drag: reuse fresh smoothed baseLevel so offsets stay aligned with what the
        // sensor sampler uses (preventing post-drag drift during transient shadows/EMA settling!).
        let baseLevel: Double
        if let smoothed = smoothedBaseLevel, (CFAbsoluteTimeGetCurrent() - latestLuxTimestamp) < 5.0 {
            baseLevel = smoothed
        } else if let cachedLux = latestLuxReading, (CFAbsoluteTimeGetCurrent() - latestLuxTimestamp) < 5.0 {
            baseLevel = Self.luxToBaseBrightness(cachedLux)
        } else if let reading = currentAmbientBaseLevel(applyFilter: false) {
            baseLevel = reading.level
            if reading.lux == nil {
                lastObservedBuiltinBrightness = reading.level
            }
        } else {
            return
        }

        let offset = Self.computeUpdatedOffset(externalLevel: externalLevel, baseLevel: baseLevel)
        mgr.setAmbientOffset(offset, forHardwareKey: display.hardwareKey)
    }

    func triggerImmediateSync() {
        guard DisplayManager.shared.state.ambientLightFollowEnabled ?? true else { return }
        retry = AmbientRetry()
        sensorMisses = 0
        suppressSensorUntil = 0
        pendingBigShiftCount = 0
        steadyTickCount = 0
        syncRuntimePowerState()
        sampleSensorAndUpdateTargets(forceImmediate: true)
    }

    private func seedMissingOffsets(baseLevel: Double) {
        let mgr = DisplayManager.shared
        for ext in mgr.fastDisplaysSnapshot where !ext.isBuiltin && ext.isActive {
            if mgr.ambientOffset(forHardwareKey: ext.hardwareKey) == nil {
                // Only derive an initial non-zero offset when real DDC hardware backlight brightness was read;
                // otherwise seed cleanly at 0.0 (NEVER lock +34% from unadjusted default 1.0 - baseLevel!).
                let caps = ext.ddcCapabilities ?? AppleSiliconDDC.shared.capabilities(
                    vendor: ext.vendor,
                    model: ext.model,
                    serial: ext.serial,
                    routeID: ext.routeID
                )
                if let caps, caps.isResponsive, let hwBright = caps.lastReadBrightness {
                    let curMode = mgr.currentTuning(for: ext.uuid, fallback: ext.tuning).brightnessMode
                    let clampedHW = max(0.0, min(1.0, hwBright))
                    let effectiveLevel: Double
                    switch curMode {
                    case .combined:
                        effectiveLevel = max(0.08, min(1.0, 0.25 + 0.75 * clampedHW))
                    case .hardware, .software:
                        effectiveLevel = max(0.08, min(1.0, clampedHW))
                    }
                    let offset = Self.computeUpdatedOffset(externalLevel: effectiveLevel, baseLevel: baseLevel)
                    mgr.setAmbientOffset(offset, forHardwareKey: ext.hardwareKey)
                } else {
                    mgr.setAmbientOffset(0.0, forHardwareKey: ext.hardwareKey)
                }
            }
        }
    }

    private func sampleSensorAndUpdateTargets(forceImmediate: Bool = false) {
        let mgr = DisplayManager.shared
        guard mgr.state.ambientLightFollowEnabled ?? true else {
            syncRuntimePowerState()
            return
        }
        let activeExternals = mgr.fastDisplaysSnapshot.filter { !$0.isBuiltin && $0.isActive }
        guard !activeExternals.isEmpty else {
            stopAnimationLoop()
            syncRuntimePowerState()
            return
        }
        let currentlyClosed = SkyLightBridge.shared.isClamshellClosed()
        if wasClamshellClosed && !currentlyClosed {
            // Lid just reopened: wait 2.5s for lid angle + SPU ALS fresh sample to settle!
            AppleSiliconALSReader.shared.invalidate()
            noteWakeOrTopologyTransition(duration: 2.5)
        }
        wasClamshellClosed = currentlyClosed

        if currentlyClosed || isSystemOrDisplayAsleep {
            stopAnimationLoop()
            if currentlyClosed { pendingBigShiftCount = 0 }
            syncRuntimePowerState()
            return
        }
        if !forceImmediate && CFAbsoluteTimeGetCurrent() < suppressSensorUntil {
            stopAnimationLoop()
            return
        }
        let prevSmoothed = smoothedBaseLevel
        guard let reading = currentAmbientBaseLevel(applyFilter: !forceImmediate, skipClamshellCheck: true) else {
            steadyTickCount = 0
            sensorMisses = min(6, sensorMisses + 1)
            PowerScheduleDriver.shared.stats.sensorMisses += 1
            syncRuntimePowerState()
            return
        }
        sensorMisses = 0
        seedMissingOffsets(baseLevel: reading.level)

        if reading.lux == nil && !forceImmediate {
            if let prev = lastObservedBuiltinBrightness, abs(reading.level - prev) < 0.015 {
                steadyTickCount = min(100, steadyTickCount + 1)
                syncRuntimePowerState()
                return
            }
            lastObservedBuiltinBrightness = reading.level
        }

        let deadband = forceImmediate ? 0.005 : 0.025
        var triggeredAnyChange = false
        var newDDCTargetsToVerify = Set<String>()
        for ext in activeExternals {
            if retry.blocked(ext.uuid, now: ProcessInfo.processInfo.systemUptime) { continue }
            let mode = mgr.currentTuning(for: ext.uuid, fallback: ext.tuning).brightnessMode
            if ext.preferHDR || mode == .hardware {
                let ddcReady = AppleSiliconDDC.shared.isDDCConfirmedResponsive(
                    vendor: ext.vendor,
                    model: ext.model,
                    serial: ext.serial,
                    routeID: ext.routeID
                )
                guard ddcReady else {
                    // Never animate HDR external displays via software LUT when DDC hardware backlight is unavailable!
                    animTargetsByUUID.removeValue(forKey: ext.uuid)
                    lastHardwareStepAtByUUID.removeValue(forKey: ext.uuid)
                    continue
                }
            }

            let offset = mgr.ambientOffset(forHardwareKey: ext.hardwareKey) ?? 0.0
            let targetB = Self.computeSyncedBrightness(baseLevel: reading.level, offset: offset)
            let curB = mgr.currentTuning(for: ext.uuid, fallback: ext.tuning).brightness
            let existingTarget = animTargetsByUUID[ext.uuid] ?? curB
            // 2.5% deadband prevents micro-jitter; once triggered, animation loop glides smoothly!
            if abs(targetB - existingTarget) >= deadband || (animTargetsByUUID[ext.uuid] == nil && abs(targetB - curB) >= deadband) {
                let isNewAnimation = (animTargetsByUUID[ext.uuid] == nil)
                animTargetsByUUID[ext.uuid] = targetB
                triggeredAnyChange = true
                if isNewAnimation && mode != .software && !ext.preferHDR && AppleSiliconDDC.shared.isDDCConfirmedResponsive(
                    vendor: ext.vendor,
                    model: ext.model,
                    serial: ext.serial,
                    routeID: ext.routeID
                ) {
                    newDDCTargetsToVerify.insert(ext.uuid)
                }
            }
        }

        if triggeredAnyChange {
            steadyTickCount = 0
            if !newDDCTargetsToVerify.isEmpty {
                let ticket = verification.begin(newDDCTargetsToVerify)
                mgr.syncExternalBrightnessFromHardware(onlyUUIDs: newDDCTargetsToVerify) { [weak self] verified in
                    guard let self else { return }
                    let rejected = self.verification.finish(ticket, verified: verified)
                    for uuid in verified { self.retry.reset(uuid) }
                    for uuid in rejected {
                        self.retry.failed(uuid, now: ProcessInfo.processInfo.systemUptime)
                        PowerScheduleDriver.shared.stats.ddcBackoffs += 1
                        self.animTargetsByUUID.removeValue(forKey: uuid)
                        self.lastHardwareStepAtByUUID.removeValue(forKey: uuid)
                    }
                    self.ensureAnimationLoopRunning()
                    self.syncRuntimePowerState()
                }
            }
            ensureAnimationLoopRunning()
        } else if let prevSmoothed, abs(reading.level - prevSmoothed) > 0.015 || pendingBigShiftCount > 0 {
            steadyTickCount = 0
        } else {
            steadyTickCount = min(100, steadyTickCount + 1)
        }
        syncRuntimePowerState()
    }

    private func allAnimatingTargetsUsePureHardwareDDC() -> Bool {
        let mgr = DisplayManager.shared
        let activeByUUID = Dictionary(
            mgr.fastDisplaysSnapshot.filter { !$0.isBuiltin && $0.isActive }.map { ($0.uuid, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        guard !animTargetsByUUID.isEmpty else { return false }
        for (uuid, targetB) in animTargetsByUUID {
            guard let ext = activeByUUID[uuid] else { continue }
            let curTuning = mgr.currentTuning(for: uuid, fallback: ext.tuning)
            let curB = curTuning.brightness
            let ddcConfirmed = AppleSiliconDDC.shared.isDDCConfirmedResponsive(
                vendor: ext.vendor,
                model: ext.model,
                serial: ext.serial,
                routeID: ext.routeID
            )
            let pureHW = (ext.preferHDR && ddcConfirmed)
                || (curTuning.brightnessMode == .hardware)
                || (curTuning.brightnessMode == .combined && ddcConfirmed && curB >= 0.25 && targetB >= 0.25)
            if !pureHW { return false }
        }
        return true
    }

    private func ensureAnimationLoopRunning() {
        guard animTargetsByUUID.keys.contains(where: { !verification.pending($0) }) else {
            animTimer?.invalidate()
            animTimer = nil
            return
        }
        let pureHardware = allAnimatingTargetsUsePureHardwareDDC()
        if animTimer != nil && animTimerIsHardwarePaced == pureHardware {
            return
        }
        animTimer?.invalidate()
        // Pure DDC hardware stepping runs at 6Hz (166ms) instead of waking 60Hz only to skip 9/10 frames;
        // GPU LUT dimming keeps 60Hz (16.6ms) silky interpolation — stops automatically when converged!
        let interval: TimeInterval = pureHardware ? (1.0 / 6.0) : (1.0 / 60.0)
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.step60FPSAnimationFrame()
        }
        if pureHardware {
            t.tolerance = 0.025
        }
        RunLoop.main.add(t, forMode: .common)
        animTimer = t
        animTimerIsHardwarePaced = pureHardware
    }

    private func stopAnimationLoop() {
        animTimer?.invalidate()
        animTimer = nil
        animTimerIsHardwarePaced = false
        animTargetsByUUID.removeAll()
        verification.cancelAll()
        lastHardwareStepAtByUUID.removeAll()
    }

    private func step60FPSAnimationFrame() {
        let previousCount = animTargetsByUUID.count
        let mgr = DisplayManager.shared
        guard !animTargetsByUUID.isEmpty else {
            stopAnimationLoop()
            return
        }

        isApplyingAmbientSync = true
        defer { isApplyingAmbientSync = false }

        let now = CFAbsoluteTimeGetCurrent()
        let activeByUUID = Dictionary(
            mgr.fastDisplaysSnapshot.filter { !$0.isBuiltin && $0.isActive }.map { ($0.uuid, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for (uuid, targetB) in Array(animTargetsByUUID) {
            if verification.pending(uuid) { continue }
            guard let ext = activeByUUID[uuid] else {
                animTargetsByUUID.removeValue(forKey: uuid)
                lastHardwareStepAtByUUID.removeValue(forKey: uuid)
                continue
            }
            let curTuning = mgr.currentTuning(for: uuid, fallback: ext.tuning)
            let curB = curTuning.brightness
            let diff = targetB - curB
            let ddcConfirmed = AppleSiliconDDC.shared.isDDCConfirmedResponsive(
                vendor: ext.vendor,
                model: ext.model,
                serial: ext.serial,
                routeID: ext.routeID
            )
            if (ext.preferHDR || curTuning.brightnessMode == .hardware) && !ddcConfirmed {
                animTargetsByUUID.removeValue(forKey: uuid)
                lastHardwareStepAtByUUID.removeValue(forKey: uuid)
                continue
            }
            let usesPureHardwareRange = (ext.preferHDR && ddcConfirmed)
                || (curTuning.brightnessMode == .hardware)
                || (curTuning.brightnessMode == .combined && ddcConfirmed && curB >= 0.25 && targetB >= 0.25)

            if abs(diff) <= 0.0025 {
                // Final converged frame: commit exact target (and allow final DDC write if user explicitly chose hardware mode)
                animTargetsByUUID.removeValue(forKey: uuid)
                lastHardwareStepAtByUUID.removeValue(forKey: uuid)
                mgr.updateVisualTuning(
                    for: ext,
                    persistImmediately: false,
                    userInitiatedColorTemp: false,
                    notifyAmbientSync: false,
                    suppressIntermediateDDC: false
                ) { t in
                    t.brightness = targetB
                }
            } else if usesPureHardwareRange {
                // Hardware DDC mode: step physical backlight smoothly at ~6Hz without ever stacking a double-dimming GPU LUT!
                if let lastAt = lastHardwareStepAtByUUID[uuid], (now - lastAt) < 0.14 {
                    continue
                }
                lastHardwareStepAtByUUID[uuid] = now
                let step = diff * 0.28
                let bounded = diff > 0 ? min(diff, max(0.02, step)) : max(diff, min(-0.02, step))
                let nextB = max(0.08, min(1.0, curB + bounded))
                let reached = abs(targetB - nextB) <= 0.004
                if reached {
                    animTargetsByUUID.removeValue(forKey: uuid)
                    lastHardwareStepAtByUUID.removeValue(forKey: uuid)
                }
                mgr.updateVisualTuning(
                    for: ext,
                    persistImmediately: false,
                    userInitiatedColorTemp: false,
                    notifyAmbientSync: false,
                    suppressIntermediateDDC: false
                ) { t in
                    t.brightness = reached ? targetB : nextB
                }
            } else {
                // Smooth exponential ease-out (~0.8s glide at 60fps, ~0.04ms per GPU LUT frame, ZERO DDC I2C flicker!)
                let delta = diff * 0.11
                let minVel = diff > 0 ? max(0.0022, delta) : min(-0.0022, delta)
                let nextB = max(0.08, min(1.0, curB + minVel))
                mgr.updateVisualTuning(
                    for: ext,
                    persistImmediately: false,
                    userInitiatedColorTemp: false,
                    notifyAmbientSync: false,
                    suppressIntermediateDDC: true
                ) { t in
                    t.brightness = nextB
                }
            }
        }

        if animTargetsByUUID.isEmpty {
            stopAnimationLoop()
            syncRuntimePowerState()
        } else if previousCount != animTargetsByUUID.count || animTargetsByUUID.keys.allSatisfy({ verification.pending($0) }) {
            ensureAnimationLoopRunning()
        }
    }
}
