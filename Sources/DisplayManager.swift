import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation

// MARK: - Models

struct KnownDisplayRecord: Codable {
    var uuid: String
    var lastDisplayID: UInt32
    var name: String
    var isBuiltin: Bool
    var vendor: UInt32
    var model: UInt32
    var serial: UInt32? = nil
    var lastResolution: String
    var softDisabled: Bool
    var tuning: DisplayVisualTuning?
    var lastSeenTimestamp: Double

    var isolated: Bool? = nil

    var baseKey: String { isBuiltin ? "builtin" : EDIDIdentity(vendor, model, serial ?? 0).baseKey }
    var hardwareKey: String {
        isBuiltin ? "builtin" : EDIDIdentity(vendor, model, serial ?? 0).preferenceKey(uuid: uuid, isolated: isolated == true)
    }
}

struct PresetDisplayItem: Codable {
    var uuid: String
    var name: String
    var isBuiltin: Bool? = nil
    var vendor: UInt32? = nil
    var model: UInt32? = nil
    var serial: UInt32? = nil
    var isEnabled: Bool
    var isMain: Bool
    var originX: Int32
    var originY: Int32
    var width: Int
    var height: Int
    var refreshHz: Int? = nil
    var isHiDPI: Bool
    var orientation: Int
    var preferHDR: Bool
    var brightness: Double
    var brightnessMode: BrightnessControlMode? = nil
    var brightnessModeExplicitlySet: Bool? = nil
    var colorTempKelvin: Double
}

struct WorkspacePreset: Codable, Identifiable {
    var id: String
    var name: String
    var createdAt: Double
    var items: [PresetDisplayItem]
}

struct LocationAutoProfile: Codable, Identifiable {
    var id: String // TopologyFingerprint string
    var name: String
    var updatedAt: Double
    var items: [PresetDisplayItem]
}

enum KeyRoutingTargetMode: String, Codable, CaseIterable {
    case mouseCursor = "mouse"
    case focusedWindow = "focus"
    case allDisplays = "all"

    var label: String {
        switch self {
        case .mouseCursor: return "跟随鼠标指针所在屏幕"
        case .focusedWindow: return "跟随当前焦点窗口屏幕"
        case .allDisplays: return "所有点亮屏幕同步联动"
        }
    }
}

struct PreferredColorLinkPreference: Codable, Equatable {
    var bitDepth: UInt32
    var range: UInt32
    var eotf: UInt32
    var pixelEncoding: UInt32

    init(bitDepth: UInt32, range: UInt32, eotf: UInt32, pixelEncoding: UInt32) {
        self.bitDepth = bitDepth
        self.range = range
        self.eotf = eotf
        self.pixelEncoding = pixelEncoding
    }

    init(option: DisplayColorLinkOption) {
        self.bitDepth = option.bitDepth
        self.range = option.range
        self.eotf = option.eotf
        self.pixelEncoding = option.pixelEncoding
    }

    var isRGBFull: Bool { pixelEncoding == 0 && range == 1 }
    var isHDR: Bool { eotf != 0 }
}

struct PersistedState: Codable {
    var knownDisplays: [String: KnownDisplayRecord] = [:]
    var quickTargetUUID: String? = nil
    var hotkeyEnabled: Bool = true
    var brightnessHotkeysEnabled: Bool? = true
    var nativeBrightnessKeysEnabled: Bool? = true
    var nativeVolumeKeysEnabled: Bool? = true
    var keyRoutingMode: KeyRoutingTargetMode? = .mouseCursor
    var osdStyle: OSDStyleMode? = .enhanced
    var autoCircadianWarmth: Bool? = false
    var ambientLightFollowEnabled: Bool? = true
    var ambientBrightnessOffsets: [String: Double]? = [:]
    var preferredColorLinksByHardwareKey: [String: PreferredColorLinkPreference]? = [:]
    var disableExternalDither: Bool? = false
    var disableDitherByHardwareKey: [String: Bool]? = [:]
    var dismissedOnboardingHardwareKeys: [String]? = []
    var autoLocationProfilesEnabled: Bool? = true
    var locationProfiles: [String: LocationAutoProfile]? = [:]
    var restoreOnQuit: Bool = true
    var presets: [WorkspacePreset]? = []
    /// After any display connect/disconnect, move windows that ended up outside every lit display back onto a visible one.
    var rescueOffscreenWindowsEnabled: Bool? = true
    /// After the set of lit displays changes, restart the Spotlight host (only while it is not showing) so it re-reads screens.
    var autoRefreshSpotlightEnabled: Bool? = true
}

struct DisplayModeOption: Identifiable {
    var id: String { "\(width)x\(height)-\(isHiDPI)-\(refreshHzInt)" }
    let cgsModeNumber: Int32?
    let cgMode: CGDisplayMode?
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double
    let depth: Int
    let isHiDPI: Bool
    let isNativeAspect: Bool
    let isCurrent: Bool
    var supportedRefreshRates: [Int] = []
    var isSafe: Bool = true
    var isSupersampledGhost: Bool = false

    var refreshHzInt: Int {
        let hz = Int(refreshRate.rounded())
        return hz > 0 ? hz : 60
    }

    var shortLabel: String {
        "\(width)×\(height)"
    }

    /// Returns an ergonomic scaling badge for 4K+ HiDPI panels:
    /// - Exact 2:1 integer Retina (`width * 2 == nativePixelWidth`) -> `"原生 2× 最锐利"`
    /// - Comfortable ~105–112 PPI space on ~27" 4K (`2560×1440 HiDPI`) -> `"27\" 舒适空间 · 109 PPI"`
    func ergonomicBadge(nativePixelWidth: Int, physicalWidthMm: Double) -> String? {
        guard isHiDPI, !isSupersampledGhost else { return nil }
        let nativeLong = max(nativePixelWidth, 0)
        guard nativeLong >= 3600 else { return nil }

        let logicalLong = max(width, height)
        if logicalLong * 2 == nativeLong {
            return "原生 2× 最锐利"
        }

        if physicalWidthMm >= 560.0 && physicalWidthMm <= 640.0
            && nativeLong <= 4096
            && logicalLong == 2560 && min(width, height) == 1440 {
            let ppi = Int((Double(logicalLong) / (physicalWidthMm / 25.4)).rounded())
            return "27\" 舒适空间 · \(ppi) PPI"
        }

        if physicalWidthMm > 100.0 && nativeLong <= 4096 {
            let ppi = Double(logicalLong) / (physicalWidthMm / 25.4)
            if ppi >= 103.0 && ppi <= 115.0 {
                let approxDiag = Int((physicalWidthMm / 25.4 / 0.8716).rounded())
                if approxDiag >= 21 && approxDiag <= 43 {
                    return "\(approxDiag)\" 舒适空间 · \(Int(ppi.rounded())) PPI"
                }
            }
        }
        return nil
    }

    /// Clean resolution-only menu title (decoupled from the separate Refresh Rate selector!).
    /// Appends a subtle `· 仅 XXHz` note when this mode cannot run at the display's current refresh rate,
    /// and an optional ergonomic badge (e.g. `原生 2× 最锐利` / `27" 舒适空间 · 109 PPI`) for 4K+ panels.
    func resolutionMenuTitle(
        currentDisplayHz: Int,
        nativePixelWidth: Int = 0,
        physicalWidthMm: Double = 0
    ) -> String {
        let rates = supportedRefreshRates.isEmpty ? [refreshHzInt] : supportedRefreshRates
        let supportsCurrentHz = rates.contains(currentDisplayHz)
        let maxSupportedHz = rates.max() ?? refreshHzInt
        let hzHint = (!supportsCurrentHz && maxSupportedHz != currentDisplayHz) ? " · 仅 \(maxSupportedHz)Hz" : ""

        // The menu already groups HiDPI and standard modes. Keep the row focused
        // on logical size and flag only refresh-rate changes and useful recommendations.
        let baseTitle = "\(width)×\(height)\(hzHint)"

        if let badge = ergonomicBadge(nativePixelWidth: nativePixelWidth, physicalWidthMm: physicalWidthMm) {
            return "\(baseTitle) · \(badge)"
        }
        if isSupersampledGhost {
            return "\(baseTitle) · 超采样"
        }
        return baseTitle
    }

    var menuTitle: String {
        let rates = supportedRefreshRates.isEmpty ? [refreshHzInt] : supportedRefreshRates
        let hzSummary = rates.count > 1 ? "\(rates.map(String.init).joined(separator: "/"))Hz" : "\(refreshHzInt)Hz"
        if isHiDPI {
            return "\(width)×\(height) HiDPI (渲染 \(pixelWidth)×\(pixelHeight) · \(hzSummary))"
        } else {
            return "\(width)×\(height) 标准点对点 (\(hzSummary))"
        }
    }
}

enum CGSDisplayModeParser {
    struct ParsedMode: Equatable {
        let modeNumber: Int32
        let width: Int
        let height: Int
        let pixelWidth: Int
        let pixelHeight: Int
        let refreshRate: Double
        let depth: Int
        let ioFlags: UInt32
        let isHiDPI: Bool
    }

    /// Parses a 64-word (`256-byte`) raw `CGSDisplayModeDescription` buffer and rejects paletted, interlaced, or stretched modes.
    static func parse(words buf: [UInt32]) -> ParsedMode? {
        guard buf.count >= 53 else { return nil }
        let modeNum = Int32(bitPattern: buf[0])
        let w = Int(buf[2])
        let h = Int(buf[3])
        let depth = Int(buf[4])
        let hzInt = Int(Int32(bitPattern: buf[9]))
        let fixHz = Double(buf[47]) / 65536.0
        let ioFlags = buf[48]
        let pw = Int(buf[50])
        let ph = Int(buf[51])
        let scale = Float(bitPattern: buf[52])

        // Require valid desktop dimensions (orientation-agnostic for 90°/270° Portrait HiDPI like 720x1280 / 900x1600),
        // >= 8bpc color (depth >= 4), kDisplayModeValidFlag (0x1), and real IOGraphicsTypes.h flags:
        // non-interlaced (0x40), not NeverShow (0x80), unstretched (0x800), and graphics-quality (0x1000).
        // NOTE: 0x8 is kDisplayModeAlwaysShowFlag (MUST BE ALLOWED!) and 0x100 is kDisplayModeSimulscanFlag.
        guard max(w, h) >= 1024, min(w, h) >= 576, pw >= w, ph >= h, depth >= 4 else { return nil }
        guard (ioFlags & 0x1) != 0,
              (ioFlags & 0x40) == 0,
              (ioFlags & 0x80) == 0,
              (ioFlags & 0x800) == 0,
              (ioFlags & 0x1000) == 0 else { return nil }

        let hz: Double
        if fixHz >= 23.0 && fixHz <= 500.0 {
            hz = fixHz
        } else {
            hz = Double(hzInt > 0 ? hzInt : 60)
        }
        let isHi = (scale >= 1.5) || (pw > w) || (ph > h)
        return ParsedMode(
            modeNumber: modeNum,
            width: w,
            height: h,
            pixelWidth: pw,
            pixelHeight: ph,
            refreshRate: hz,
            depth: depth,
            ioFlags: ioFlags,
            isHiDPI: isHi
        )
    }

    static func matchesAspectRatio(width: Int, height: Int, referenceAspect: Double, tolerance: Double = 0.055) -> Bool {
        guard height > 0, referenceAspect > 0 else { return true }
        return abs((Double(width) / Double(height)) - referenceAspect) <= tolerance
    }

    /// Filters raw HiDPI modes into practical everyday slider steps:
    /// removes `isSupersampledGhost` (e.g. 8K `7680×4320` or 56Hz legacy timings on 4K), very small `< 33%` native
    /// width steps (`1024×576`/`1152×648` on 4K), and excessive supersampling buffers (`pixelWidth > max(nativeLongEdge, 5120)`),
    /// while keeping supersampled / off-aspect modes accessible in the full resolution dropdown.
    static func practicalSliderModes(hiModes: [DisplayModeOption], loModes: [DisplayModeOption]) -> [DisplayModeOption] {
        let aspectFiltered = hiModes.filter(\.isNativeAspect).isEmpty ? hiModes : hiModes.filter(\.isNativeAspect)
        guard !aspectFiltered.isEmpty else { return [] }

        let nativeLongEdge: Int = {
            let nativeLo = loModes.filter(\.isNativeAspect)
            let smoothLo = (nativeLo.isEmpty ? loModes : nativeLo).filter { $0.refreshHzInt >= 50 }
            let loPool = smoothLo.isEmpty ? (nativeLo.isEmpty ? loModes : nativeLo) : smoothLo
            let maxLo = loPool.map { max($0.pixelWidth, $0.pixelHeight) }.max() ?? 0
            if maxLo >= 1280 { return maxLo }
            let nonGhostHi = aspectFiltered.filter { !$0.isSupersampledGhost }
            let hiPool = nonGhostHi.isEmpty ? aspectFiltered : nonGhostHi
            return hiPool.map { max($0.width, $0.height) }.max() ?? 2560
        }()

        let minLogicalLong = Double(nativeLongEdge) * 0.33
        let maxRenderLong = max(nativeLongEdge, 5120)

        let practical = aspectFiltered.filter { m in
            guard !m.isSupersampledGhost else { return false }
            guard m.isSafe || m.isCurrent else { return false }
            let logicalLong = Double(max(m.width, m.height))
            let pixelLong = max(m.pixelWidth, m.pixelHeight)
            return logicalLong >= minLogicalLong && pixelLong <= maxRenderLong
        }
        if !practical.isEmpty {
            return practical
        }
        let nonGhostFallback = aspectFiltered.filter { !$0.isSupersampledGhost }
        return nonGhostFallback.isEmpty ? aspectFiltered : nonGhostFallback
    }

    /// Picks the optimal "golden Retina" HiDPI mode using physical PPI (~105–110 pt/in) and exact 2:1 integer Retina
    /// awareness (27" 4K -> `2560×1440`, 5K -> `2560×1440`, 2K -> `2048×1152`, 21:9 -> `2752×1152`).
    static func recommendedGoldenHiDPI(
        hiModes: [DisplayModeOption],
        loModes: [DisplayModeOption],
        physicalWidthMm: Double = 0
    ) -> DisplayModeOption? {
        let aspectFiltered = hiModes.filter(\.isNativeAspect).isEmpty ? hiModes : hiModes.filter(\.isNativeAspect)
        guard !aspectFiltered.isEmpty else { return nil }
        let nonGhost = aspectFiltered.filter { !$0.isSupersampledGhost }
        let cleanAspect = nonGhost.isEmpty ? aspectFiltered : nonGhost
        let safeCandidates = cleanAspect.filter(\.isSafe)
        let validCandidates = safeCandidates.isEmpty ? cleanAspect : safeCandidates
        // Prefer >= 50Hz smooth modes whenever available so HDMI 30Hz console-compat modes never beat 60/100/144Hz!
        let smoothCandidates = validCandidates.filter { $0.refreshHzInt >= 50 }
        let candidates = smoothCandidates.isEmpty ? validCandidates : smoothCandidates

        let nativePanelLongEdge: Int = {
            let nativeLo = loModes.filter(\.isNativeAspect)
            let smoothLo = (nativeLo.isEmpty ? loModes : nativeLo).filter { $0.refreshHzInt >= 50 }
            let loPool = smoothLo.isEmpty ? (nativeLo.isEmpty ? loModes : nativeLo) : smoothLo
            let maxLo = loPool.map { max($0.pixelWidth, $0.pixelHeight) }.max() ?? 0
            if maxLo >= 1600 { return maxLo }
            return candidates.map { max($0.width, $0.height) }.max() ?? 2560
        }()

        let widthInches = (physicalWidthMm > 100.0) ? (physicalWidthMm / 25.4) : 0.0

        // For 4K+ panels (>= 3600px native), prefer exact 2:1 integer Retina if within ergonomic logical PPI (95..120 pt/in),
        // e.g. 27" 5K -> 2560×1440 (109 PPI), 32" 6K -> 3008×1692 (109 PPI), 21.5" 4K -> 1920×1080 (103 PPI).
        if nativePanelLongEdge >= 3600,
           let exact2x = candidates.first(where: { max($0.width, $0.height) * 2 == nativePanelLongEdge }) {
            let exactLong = Double(max(exact2x.width, exact2x.height))
            if widthInches > 0 {
                let ppi2x = exactLong / widthInches
                if ppi2x >= 95.0 && ppi2x <= 120.0 {
                    return exact2x
                }
            } else if nativePanelLongEdge >= 4800 {
                // 5K / 6K without physical size: exact 2:1 integer Retina (2560×1440 on 5K, 3008×1692 on 6K)
                return exact2x
            }
        }

        // Compute ergonomic logical long-edge target:
        // - 4K+ (>= 3600px): physical PPI ~108.5 pt/in (27" 4K -> 2560×1440), fallback 0.667x on 4K / 0.50x on 5K+
        // - 2K / 2.5K / UWQHD (2200..3599px): cap at ~0.80x native (2048×1152 / 2048×1280 / 2752×1152), or lower on high-PPI small panels
        // - 1080p / <2200px: ~0.90x native
        let targetLongEdge: Double
        if nativePanelLongEdge >= 3600 {
            if widthInches > 0 {
                targetLongEdge = widthInches * 108.5
            } else {
                targetLongEdge = Double(nativePanelLongEdge) * (nativePanelLongEdge >= 4800 ? 0.50 : 0.667)
            }
        } else if nativePanelLongEdge >= 2200 {
            let capRatio = Double(nativePanelLongEdge) * 0.80
            targetLongEdge = (widthInches > 0) ? min(capRatio, widthInches * 108.5) : capRatio
        } else {
            let capRatio = Double(nativePanelLongEdge) * 0.90
            targetLongEdge = (widthInches > 0) ? min(capRatio, widthInches * 108.5) : capRatio
        }

        return candidates.min { a, b in
            let distA = abs(Double(max(a.width, a.height)) - targetLongEdge)
            let distB = abs(Double(max(b.width, b.height)) - targetLongEdge)
            if abs(distA - distB) > 20.0 {
                return distA < distB
            }
            return a.refreshHzInt > b.refreshHzInt
        }
    }

    /// Picks the best candidate mode within a single `(width, height, isHiDPI)` bucket while preserving the display's
    /// currently chosen refresh rate (`preferredHz`) AND strictly preferring `isSafe == true` over unsupported `0x1` duplicates!
    static func pickBestCandidate(in bucket: [DisplayModeOption], preferredHz: Int) -> DisplayModeOption? {
        guard !bucket.isEmpty else { return nil }
        let safeBucket = bucket.filter(\.isSafe)
        let effectiveBucket = safeBucket.isEmpty ? bucket : safeBucket

        // Strip legacy 56Hz ghost timings from refresh-rate chips whenever >= 60Hz exists in the bucket
        let hasModernHz = effectiveBucket.contains { $0.refreshHzInt >= 60 }
        let cleanRatesPool = hasModernHz ? effectiveBucket.filter { $0.refreshHzInt != 56 } : effectiveBucket
        let ratesPool = cleanRatesPool.isEmpty ? effectiveBucket : cleanRatesPool
        let rates = Set(ratesPool.map(\.refreshHzInt)).sorted(by: >)

        let chosen: DisplayModeOption
        if let cur = effectiveBucket.first(where: \.isCurrent) {
            chosen = cur
        } else if let curUnsafe = bucket.first(where: \.isCurrent) {
            chosen = curUnsafe
        } else {
            let matchingHz = ratesPool.filter { $0.refreshHzInt == preferredHz }
            let pool = matchingHz.isEmpty ? ratesPool : matchingHz
            chosen = pool.max { a, b in
                if a.isSafe != b.isSafe { return !a.isSafe && b.isSafe }
                if a.isSupersampledGhost != b.isSupersampledGhost { return a.isSupersampledGhost && !b.isSupersampledGhost }
                if a.refreshHzInt != b.refreshHzInt { return a.refreshHzInt < b.refreshHzInt }
                if a.depth != b.depth { return a.depth < b.depth }
                return a.pixelWidth < b.pixelWidth
            }!
        }
        var result = chosen
        result.supportedRefreshRates = rates
        return result
    }
}

struct DisplayColorLinkOption: Identifiable, Equatable {
    var id: String { "\(pixelEncoding)-\(bitDepth)-\(range)-\(eotf)" }
    let bitDepth: UInt32
    let range: UInt32
    let eotf: UInt32
    let pixelEncoding: UInt32
    let isCurrent: Bool
    var isRecommended: Bool = false

    var rawLink: SLSLinkDescription {
        SLSLinkDescription(bitDepth: bitDepth, range: range, eotf: eotf, pixelEncoding: pixelEncoding)
    }

    var isRGB: Bool { pixelEncoding == 0 }
    var isFullRange: Bool { range == 1 }
    var isRGBFull: Bool { pixelEncoding == 0 && range == 1 }
    var isHDR: Bool { eotf != 0 }

    var pixelEncodingName: String {
        switch pixelEncoding {
        case 0: return "RGB"
        case 1: return "YCbCr 4:4:4"
        case 2: return "YCbCr 4:2:2"
        case 3: return "YCbCr 4:2:0"
        default: return "信号\(pixelEncoding)"
        }
    }

    var rangeShortName: String {
        range == 1 ? "全范围" : "有限"
    }

    var rangeDetailName: String {
        range == 1 ? "全范围 (0–255)" : "有限范围 (16–235)"
    }

    var eotfName: String {
        switch eotf {
        case 0: return "SDR"
        case 1: return "HLG"
        case 2: return "HDR10"
        default: return "HDR"
        }
    }

    var compactBadgeLabel: String {
        if isRGBFull {
            return "RGB \(bitDepth)-bit"
        }
        return "\(pixelEncodingName) \(rangeShortName)"
    }

    var shortLabel: String {
        let base = "\(pixelEncodingName) \(bitDepth)-bit \(rangeShortName)"
        return isHDR ? "\(base) · \(eotfName)" : base
    }

    var menuTitle: String {
        let base = "\(pixelEncodingName) \(bitDepth)-bit \(rangeDetailName)"
        if isHDR {
            return isRecommended ? "\(base) [\(eotfName) · 推荐]" : "\(base) [\(eotfName)]"
        }
        return isRecommended ? "\(base) · 推荐" : base
    }
}

enum ColorLinkModeHelper {
    /// Picks the optimal hardware-matched `RGB Full Range (0-255)` mode based on the panel's EDID native bit depth & SDR/HDR state:
    /// - HDR (`preferHDR == true`): requires >= 10-bit PQ/HLG -> picks highest RGB Full HDR bit depth (`10-bit`/`12-bit`).
    /// - SDR + EDID 1.4+ explicitly declaring `>= 10-bit` native panel -> picks highest RGB Full `<= panelBpc` (`10-bit`/`12-bit`).
    /// - SDR + EDID 1.4 `<= 8-bit` native panel OR EDID 1.3 `.undefined` (where HDMI `DC_30bit` is typically HDR-input compatibility
    ///   on an 8-bit panel, causing 10->8-bit FRC shimmer & extra HDMI TMDS clock jitter) -> strictly prefers `RGB 8-bit Full Range`!
    static func recommendedRGBFull(
        from modes: [DisplayColorLinkOption],
        preferHDR: Bool,
        nativeBitDepth: EDIDNativeBitDepth = .undefined
    ) -> DisplayColorLinkOption? {
        let rgbFull = modes.filter(\.isRGBFull)
        guard !rgbFull.isEmpty else { return nil }
        let matchedDynamicRange = rgbFull.filter { $0.isHDR == preferHDR }
        let pool = matchedDynamicRange.isEmpty ? rgbFull : matchedDynamicRange

        if preferHDR {
            return pool.max { a, b in
                if a.bitDepth != b.bitDepth { return a.bitDepth < b.bitDepth }
                return a.eotf < b.eotf
            }
        }

        switch nativeBitDepth {
        case .native(let panelBpc) where panelBpc >= 10:
            let withinNative = pool.filter { Int($0.bitDepth) <= panelBpc }
            let targetPool = withinNative.isEmpty ? pool : withinNative
            return targetPool.max { a, b in
                if a.bitDepth != b.bitDepth { return a.bitDepth < b.bitDepth }
                return a.eotf > b.eotf
            }
        case .native, .undefined:
            // Native 6/8-bit panels and EDID 1.3 HDMI displays: strictly prefer 8-bit RGB Full in SDR to eliminate FRC beat shimmer!
            if let exact8 = pool.first(where: { $0.bitDepth == 8 }) {
                return exact8
            }
            return pool.min { a, b in
                if a.bitDepth != b.bitDepth { return a.bitDepth < b.bitDepth }
                return a.eotf < b.eotf
            }
        }
    }

    static func sortForDisplay(_ modes: [DisplayColorLinkOption], nativeBitDepth: EDIDNativeBitDepth = .undefined) -> [DisplayColorLinkOption] {
        let bestSDR = recommendedRGBFull(from: modes, preferHDR: false, nativeBitDepth: nativeBitDepth)
        let bestHDR = recommendedRGBFull(from: modes, preferHDR: true, nativeBitDepth: nativeBitDepth)
        let annotated = modes.map { m -> DisplayColorLinkOption in
            var copy = m
            copy.isRecommended = (!m.isHDR && m.id == bestSDR?.id) || (m.isHDR && m.id == bestHDR?.id)
            return copy
        }
        return annotated.sorted { a, b in
            if a.isHDR != b.isHDR { return !a.isHDR && b.isHDR }
            if a.isRecommended != b.isRecommended { return a.isRecommended && !b.isRecommended }
            if a.isRGBFull != b.isRGBFull { return a.isRGBFull && !b.isRGBFull }
            if a.isRGB != b.isRGB { return a.isRGB && !b.isRGB }
            if a.bitDepth != b.bitDepth { return a.bitDepth > b.bitDepth }
            return a.pixelEncoding < b.pixelEncoding
        }
    }

    /// Resolves the target mode needed to enforce a user-locked `PreferredColorLinkPreference` after a topology/mode change.
    /// Returns `nil` if the display's `active` link ALREADY satisfies the preference (zero unnecessary modeset / flicker).
    static func resolvePreferredLink(
        preference: PreferredColorLinkPreference,
        in modes: [DisplayColorLinkOption],
        active: DisplayColorLinkOption?,
        nativeBitDepth: EDIDNativeBitDepth = .undefined
    ) -> DisplayColorLinkOption? {
        guard !modes.isEmpty else { return nil }

        let target: DisplayColorLinkOption?
        if let exact = modes.first(where: {
            $0.pixelEncoding == preference.pixelEncoding
                && $0.range == preference.range
                && $0.eotf == preference.eotf
                && $0.bitDepth == preference.bitDepth
        }) {
            target = exact
        } else if preference.isRGBFull {
            target = recommendedRGBFull(from: modes, preferHDR: preference.isHDR, nativeBitDepth: nativeBitDepth)
        } else {
            target = modes
                .filter { $0.pixelEncoding == preference.pixelEncoding && $0.range == preference.range && $0.eotf == preference.eotf }
                .max { $0.bitDepth < $1.bitDepth }
        }

        guard let chosen = target else { return nil }
        if let cur = active,
           cur.pixelEncoding == chosen.pixelEncoding,
           cur.range == chosen.range,
           cur.eotf == chosen.eotf,
           cur.bitDepth == chosen.bitDepth {
            return nil
        }
        return chosen
    }
}

struct ManagedDisplay: Identifiable {
    var id: String { uuid }
    let uuid: String
    let displayID: CGDirectDisplayID
    let onlineDisplayID: CGDirectDisplayID?
    let name: String
    let isBuiltin: Bool
    let isMain: Bool
    let isActive: Bool
    let isOnline: Bool
    let softDisabled: Bool
    let isHiDPI: Bool
    let mirroredMasterID: CGDirectDisplayID?
    let canRotate: Bool
    let orientation: Int
    let hasHDR: Bool
    let preferHDR: Bool
    let routeID: Int
    let bounds: CGRect
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
    let resolution: String
    let pixelResolution: String
    let currentWidth: Int
    let currentHeight: Int
    let refreshHz: Int
    let availableRefreshRates: [Int]
    let hiDPIModes: [DisplayModeOption]
    let loDPIModes: [DisplayModeOption]
    let iccProfiles: [ICCProfileItem]
    let activeICCURL: URL?
    var colorLinkModes: [DisplayColorLinkOption] = []
    var activeColorLink: DisplayColorLinkOption? = nil
    var edidChromaticity: EDIDChromaticity? = nil
    var needsEDIDGamutFix: Bool = false
    var ddcStatusHint: String = ""
    var tuning: DisplayVisualTuning
    var ddcCapabilities: DDCDisplayCapabilities? = nil
    var isDitherDisabledLive: Bool = false
    var physicalDiagonalInches: Double = 0
    var physicalWidthMm: Double = 0
    var nativePPI: Double = 0
    var nativePanelWidth: Int = 0
    var hardwareLinkSummary: String = ""
    var needsQuickOptimize: Bool = false

    var outputPipe: String? = nil
    var isolated = false
    var panelName: String { isolated ? "#\(displayID) · \(name)" : name }
    var hardwareKey: String {
        isBuiltin ? "builtin" : EDIDIdentity(vendor, model, serial).preferenceKey(uuid: uuid, isolated: isolated)
    }
}

enum TopologyFingerprint {
    struct Descriptor: Equatable {
        let isBuiltin: Bool
        let vendor: UInt32
        let model: UInt32
        let serial: UInt32
        let name: String

        var key: String {
            isBuiltin ? "builtin" : EDIDIdentity(vendor, model, serial).baseKey
        }
    }

    static func compute(descriptors: [Descriptor]) -> String {
        return descriptors.map(\.key).sorted().joined(separator: "+")
    }

    static func compute(from displays: [ManagedDisplay]) -> String {
        return displays.map(\.hardwareKey).sorted().joined(separator: "+")
    }

    static func suggestedName(for displays: [ManagedDisplay]) -> String {
        let externals = displays.filter { !$0.isBuiltin }.sorted { $0.name < $1.name }
        if externals.isEmpty {
            return "移动单屏 · MacBook"
        }
        let joined = externals.map(\.name).joined(separator: " + ")
        return "工位 · \(joined)"
    }
}

enum DisplayActionError: LocalizedError {
    case apiUnavailable
    case displayNotFound(String)
    case ambiguousDisplay(String)
    case modeNotFound(String)
    case presetNotFound(String)
    case topologyChanged
    case lastActiveDisplayProtected
    case configurationFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .apiUnavailable:
            return "无法加载系统 CoreGraphics 显示控制接口。"
        case .ambiguousDisplay(let ids):
            return "匹配到多块显示器，请指定屏幕 ID（\(ids)）。"
        case .displayNotFound(let query):
            return "未找到匹配的显示器：\(query)"
        case .modeNotFound(let spec):
            return "未找到目标分辨率档位：\(spec)"
        case .presetNotFound(let name):
            return "未找到场景预设：\(name)"
        case .topologyChanged:
            return "屏幕连接状态已改变，已取消过期操作。"
        case .lastActiveDisplayProtected:
            return "安全保护：当前只剩最后一块点亮的屏幕，已拦截关闭操作以防全黑屏。"
        case .configurationFailed(let code):
            return "系统显示配置事务执行失败（CGError = \(code)）。"
        }
    }
}

final class DisplaySliderState: ObservableObject {
    @Published var tuning: DisplayVisualTuning
    init(tuning: DisplayVisualTuning) {
        self.tuning = tuning
    }
}

// MARK: - Pure Testable Failsafe Decision Matrix (No OS Side Effects)

struct FailsafeSnapshot: Equatable {
    let clamshellClosed: Bool
    let realActiveIDs: [CGDirectDisplayID]
    let blackedOutIDs: Set<CGDirectDisplayID>
    let connectedPhysicalIDs: [CGDirectDisplayID]
    let builtinIDs: Set<CGDirectDisplayID>
    let hasSoftDisabledExternal: Bool
}

enum FailsafeDecision: Equatable {
    case none
    case skipClamshell
    case wakeRequired
}

enum FailsafeEvaluator {
    static func evaluate(_ snap: FailsafeSnapshot) -> FailsafeDecision {
        let zeroRealLit = snap.realActiveIDs.isEmpty
        let allLitAreBlackedOut = !snap.realActiveIDs.isEmpty
            && snap.realActiveIDs.allSatisfy { snap.blackedOutIDs.contains($0) }
        let soleUnlit = snap.connectedPhysicalIDs.count == 1
            && !snap.realActiveIDs.contains(snap.connectedPhysicalIDs[0])

        let needsRescue = zeroRealLit
            || allLitAreBlackedOut
            || (snap.connectedPhysicalIDs.count <= 1 && soleUnlit)

        guard needsRescue else {
            return .none
        }

        if snap.clamshellClosed {
            let onlyBuiltinConnected = !snap.connectedPhysicalIDs.isEmpty
                && snap.connectedPhysicalIDs.allSatisfy { snap.builtinIDs.contains($0) }
            let emptyConnectedAndNoDisabledExternal = snap.connectedPhysicalIDs.isEmpty
                && !snap.hasSoftDisabledExternal
            if onlyBuiltinConnected || emptyConnectedAndNoDisabledExternal {
                return .skipClamshell
            }
        }

        return .wakeRequired
    }
}

struct FailsafeCandidateSlot: Equatable {
    let id: CGDirectDisplayID
    let isBuiltin: Bool
    let vendor: UInt32
    let model: UInt32
    let isVirtual: Bool
}

enum FailsafeCandidateResolver {
    /// True ONLY for invalid `0` IDs, macOS headless dummy (`'unkn'/'virt'`), or CoreDisplay virtual/AirPlay devices.
    /// CRITICAL: NEVER reject `vendor == 0` here — when the last physical monitor is unplugged while the MacBook
    /// built-in display (`ID=1`) is `.forSession` soft-disabled, WindowServer enters headless mode (`unkn/virt`) and
    /// reports `CGDisplayVendorNumber(1) == 0` and `CGDisplayIsBuiltin(1) == 0`!
    static func isHeadlessOrVirtualPlaceholder(
        id: CGDirectDisplayID,
        vendor: UInt32,
        model: UInt32,
        isVirtual: Bool
    ) -> Bool {
        if id == 0 { return true }
        if vendor == 0x756e6b6e || model == 0x76697274 { return true }
        if isVirtual { return true }
        return false
    }

    static func resolveWakeCandidates(
        cgsSlots: [FailsafeCandidateSlot],
        knownBuiltinIDs: [CGDirectDisplayID],
        knownSoftDisabledIDs: [CGDirectDisplayID],
        onlineIDs: [CGDirectDisplayID],
        hasEmbeddedPanel: Bool
    ) -> [CGDirectDisplayID] {
        let slotMap = Dictionary(cgsSlots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [CGDirectDisplayID] = []

        func appendTrusted(_ id: CGDirectDisplayID) {
            guard id != 0, !result.contains(id) else { return }
            if let s = slotMap[id] {
                guard !isHeadlessOrVirtualPlaceholder(id: s.id, vendor: s.vendor, model: s.model, isVirtual: s.isVirtual) else {
                    return
                }
            }
            result.append(id)
        }

        // 1. Live CGS slots explicitly marked built-in
        for s in cgsSlots where s.isBuiltin {
            appendTrusted(s.id)
        }
        // 2. Persisted built-in display IDs (survives headless mode where CGDisplayVendorNumber(1) == 0 & CGDisplayIsBuiltin(1) == 0!)
        for bid in knownBuiltinIDs {
            appendTrusted(bid)
        }
        // 3. Hardware IORegistry DCP Embedded panel fallback (canonical Apple Silicon built-in ID=1 even if state.json is empty!)
        if hasEmbeddedPanel {
            appendTrusted(1)
        }
        // 4. Persisted soft-disabled display IDs
        for sid in knownSoftDisabledIDs {
            appendTrusted(sid)
        }
        // 5. Remaining physical CGS & online slots with valid non-zero / non-0xFFFFFFFF vendor
        for s in cgsSlots where s.vendor != 0 && s.vendor != 0xFFFF_FFFF {
            appendTrusted(s.id)
        }
        for oid in onlineIDs {
            if let s = slotMap[oid], (s.vendor == 0 || s.vendor == 0xFFFF_FFFF) && !s.isBuiltin { continue }
            appendTrusted(oid)
        }
        return result
    }
}

// MARK: - Central DisplayManager (Physical Displays Only — Zero Virtual Overhead)

final class DisplayManager: ObservableObject {
    static let shared = DisplayManager()
    private let readOnlyInspection = ["--self-test-all", "--self-test-ui", "--render-preview"].contains(
        CommandLine.arguments.dropFirst().first?.lowercased() ?? "")

    @Published private(set) var displays: [ManagedDisplay] = []
    @Published private(set) var isGrayscale: Bool = false
    @Published private(set) var isExternalDitherDisabledLive: Bool = false
    private(set) var state: PersistedState
    private var sliderStatesByUUID: [String: DisplaySliderState] = [:]

    private let stateURL: URL
    private let stateLockURL: URL
    private let failsafeLogURL: URL
    private let logQueue = DispatchQueue(label: "io.github.Jrdgr-FE.DisplaySwitch.failsafe-log", qos: .utility)
    private let logDateFormatter = ISO8601DateFormatter()
    private var lastSkipLogSignature: String? = nil

    private var saveDebounceItem: DispatchWorkItem?
    private var refreshDebounceItem: DispatchWorkItem?
    private var reapplyLUTWorkItemsByKey: [CGDirectDisplayID: DispatchWorkItem] = [:]
    private var reapplyColorLinkWorkItemsByKey: [CGDirectDisplayID: [DispatchWorkItem]] = [:]
    private struct ColorLinkAutoApplyRecord {
        let timestamp: CFAbsoluteTime
        let targetID: String
        let prevActiveID: String
    }
    private var lastColorLinkAutoApplyByDisplay: [CGDirectDisplayID: ColorLinkAutoApplyRecord] = [:]
    private var isRefreshing: Bool = false
    private var mutationDepth: Int = 0
    var isMutatingDisplayConfig: Bool { mutationDepth > 0 }
    private func beginMutation() { mutationDepth += 1 }
    private func endMutation() { mutationDepth = max(0, mutationDepth - 1) }
    private var lastEvaluatedFingerprint: String? = nil
    private var lastUndoProfileSnapshot: WorkspacePreset? = nil
    private var lastUndoExpiresAt: CFAbsoluteTime = 0
    private var wakeSettleUntil: CFAbsoluteTime = 0
    private var builtinZeroBrightConfirmCount: Int = 0
    private var lastFailsafeWakeTimestamp: CFAbsoluteTime = 0
    private var lastFailsafeRescueTimestamp: CFAbsoluteTime = 0
    private var needsPersistMigratedState: Bool = false
    /// Plain non-@Published snapshot mirrored from `displays` so background timers avoid Combine reflection overhead.
    private(set) var fastDisplaysSnapshot: [ManagedDisplay] = []
    /// Cached summary from the latest `enforceSingleOrZeroDisplayFailsafe` snapshot (avoids double CGS/WindowServer scans!).
    private(set) var lastWatchdogSnapshotSummary: (clamshellClosed: Bool, hasRealActive: Bool, hasSoftDisabledOrCurtained: Bool)? = nil
    private(set) var lastSafetySnapshot: FailsafeSnapshot?
    var onDisplaysUpdated: (() -> Void)?
    var onFailsafeRescued: (() -> Void)?

    func noteWakeOrClamshellTransition(duration: TimeInterval = 3.0) {
        wakeSettleUntil = max(wakeSettleUntil, CFAbsoluteTimeGetCurrent() + duration)
        builtinZeroBrightConfirmCount = 0
    }

    var isInWakeSettleWindow: Bool {
        CFAbsoluteTimeGetCurrent() < wakeSettleUntil
    }

    /// On-demand live sync for MacBook built-in hardware brightness (`DisplayServicesGetBrightness`).
    /// Called ONLY when popover is visible (zero idle `corebrightnessd` XPC wakeups!) and never triggers passive SSD writes.
    func syncBuiltinNativeBrightnessFromOS() {
        let clamshell = SkyLightBridge.shared.isClamshellClosed()
        if clamshell {
            builtinZeroBrightConfirmCount = 0
            return
        }
        guard let builtin = fastDisplaysSnapshot.first(where: { $0.isBuiltin && $0.isActive }) else {
            builtinZeroBrightConfirmCount = 0
            return
        }
        if !cgDisplayIsTrulyActive(builtin.displayID) || cgDisplayIsTrulyAsleep(builtin.displayID) {
            builtinZeroBrightConfirmCount = 0
            return
        }
        let asleep = false
        guard let hwBright = BrightnessAndColorEngine.shared.readNativeBrightness(for: builtin.displayID) else {
            return
        }
        let sState = sliderState(for: builtin)
        let prevB = sState.tuning.brightness
        let inSettle = isInWakeSettleWindow

        let zeroConfirmed: Bool
        if hwBright <= 0.005 && !inSettle && prevB > 0.05 {
            builtinZeroBrightConfirmCount += 1
            zeroConfirmed = (builtinZeroBrightConfirmCount >= 2)
        } else {
            builtinZeroBrightConfirmCount = 0
            zeroConfirmed = false
        }

        let resolved = BuiltinBrightnessSyncPolicy.resolveSyncedBrightness(
            previousBrightness: prevB,
            hardwareBrightness: hwBright,
            clamshellClosed: clamshell,
            displayAsleep: asleep,
            inWakeSettleWindow: inSettle,
            zeroConfirmedWhileAwake: zeroConfirmed
        )
        if abs(resolved - prevB) > 0.005 {
            sState.tuning.brightness = resolved
            if var rec = state.knownDisplays[builtin.uuid] {
                var rt = rec.tuning ?? sState.tuning
                rt.brightness = resolved
                rec.tuning = rt
                state.knownDisplays[builtin.uuid] = rec
            }
        }
    }

    private init() {
        _ = CGMainDisplayID()

        let home = FileManager.default.homeDirectoryForCurrentUser
        let configDir = home.appendingPathComponent(".config/display-switch", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: configDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        self.stateURL = configDir.appendingPathComponent("state.json")
        self.stateLockURL = configDir.appendingPathComponent(".state.lock")
        self.failsafeLogURL = configDir.appendingPathComponent("failsafe.log")
        let loaded = Self.loadState(from: self.stateURL, lockURL: self.stateLockURL)
        self.state = loaded.state
        self.needsPersistMigratedState = loaded.migrated
        self.isGrayscale = BrightnessAndColorEngine.shared.isGrayscaleEnabled
        self.isExternalDitherDisabledLive = SkyLightBridge.shared.isExternalDitherDisabled()

        AppleSiliconDDC.shared.onCapabilitiesUpdated = { [weak self] vendor, model, serial, routeID, caps in
            self?.handleDDCCapabilitiesUpdated(vendor: vendor, model: model, serial: serial, routeID: routeID, caps: caps)
        }
    }

    /// Invalidates DDC/EDID and ColorSync profile caches on display hotplug/wake/topology changes
    /// and refreshes cached live external dithering status (zero IOKit calls in SwiftUI body).
    /// Pass `clearDDCCaps: false` on pure resolution/mode changes so proven DDC capabilities stay warm!
    func invalidateHardwareCachesOnTopologyChange(clearDDCCaps: Bool = true) {
        AppleSiliconDDC.shared.invalidateCache(clearCaps: clearDDCCaps)
        ColorProfileManager.shared.invalidateProfileCache()
        SkyLightBridge.shared.invalidateDisplayInfoCache()
        refreshLiveDitherStates()
    }

    /// Compare physical slots independent of WindowServer enumeration order.
    func hasActiveExternalHardwareSetChanged() -> Bool {
        let cached = displays.filter { !$0.isBuiltin && $0.isActive }.sorted { $0.routeID < $1.routeID }.map {
            "\($0.displayID)-\($0.vendor)-\($0.model)-\($0.serial)"
        }
        let live = fetchOnlineDisplayIDs().filter {
            !cgDisplayIsTrulyBuiltin($0) && !isDummyHeadlessDisplay($0) &&
            (cgDisplayIsTrulyActive($0) || CGDisplayMirrorsDisplay($0) != kCGNullDirectDisplay)
        }.sorted().map { "\($0)-\(CGDisplayVendorNumber($0))-\(CGDisplayModelNumber($0))-\(CGDisplaySerialNumber($0))" }
        return cached != live
    }

    func cancelDelayedDisplayWork() {
        cancelPendingPreset()
        refreshDebounceItem?.cancel()
        refreshDebounceItem = nil
        reapplyLUTWorkItemsByKey.values.forEach { $0.cancel() }
        reapplyLUTWorkItemsByKey.removeAll()
        reapplyColorLinkWorkItemsByKey.values.forEach { $0.forEach { $0.cancel() } }
        reapplyColorLinkWorkItemsByKey.removeAll()
    }

    /// Synchronously drains pending state saves, LUT/color-link reapplies, window-layout reconnect restores,
    /// and failsafe log writes before a standalone CLI process exits.
    func drainPendingBackgroundWorkForStandaloneCLI() {
        if saveDebounceItem != nil {
            saveStateNow()
        }

        let pendingColorKeys = Array(reapplyColorLinkWorkItemsByKey.keys)
        for items in reapplyColorLinkWorkItemsByKey.values {
            for item in items { item.cancel() }
        }
        reapplyColorLinkWorkItemsByKey.removeAll()

        let pendingLUTKeys = Array(reapplyLUTWorkItemsByKey.keys)
        for item in reapplyLUTWorkItemsByKey.values {
            item.cancel()
        }
        reapplyLUTWorkItemsByKey.removeAll()

        if !pendingColorKeys.isEmpty || !pendingLUTKeys.isEmpty {
            usleep(140_000)
        }
        if !pendingColorKeys.isEmpty {
            if pendingColorKeys.contains(0) {
                reapplyPreferredColorLinksNow(for: nil, reason: "cli-drain")
            } else {
                for key in pendingColorKeys {
                    reapplyPreferredColorLinksNow(for: key, reason: "cli-drain")
                }
            }
            // Cancel any newly scheduled LUT items queued by reapplyPreferredColorLinksNow since we run them synchronously below
            for item in reapplyLUTWorkItemsByKey.values { item.cancel() }
            reapplyLUTWorkItemsByKey.removeAll()
        }
        if !pendingLUTKeys.isEmpty || !pendingColorKeys.isEmpty {
            let lutKeys = pendingLUTKeys.isEmpty ? pendingColorKeys : pendingLUTKeys
            if lutKeys.contains(0) {
                reapplyActiveDisplayTuningsNow(for: nil)
            } else {
                for key in lutKeys {
                    reapplyActiveDisplayTuningsNow(for: key)
                }
            }
        }
        refreshDebounceItem?.cancel()
        refreshDebounceItem = nil

        if WindowLayoutMemory.shared.hasPendingRestore {
            let deadline = CFAbsoluteTimeGetCurrent() + 0.60
            while WindowLayoutMemory.shared.hasPendingRestore && CFAbsoluteTimeGetCurrent() < deadline {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.04))
            }
        }

        if saveDebounceItem != nil {
            saveStateNow()
        }
        logQueue.sync {}
    }

    private func handleDDCCapabilitiesUpdated(
        vendor: UInt32,
        model: UInt32,
        serial: UInt32,
        routeID: Int,
        caps: DDCDisplayCapabilities
    ) {
        let matchedIdx = displays.firstIndex { d in
            d.isActive && !d.isBuiltin && d.vendor == vendor && d.model == model &&
            d.serial == serial && d.routeID == routeID
        }
        if let idx = matchedIdx {
            let display = displays[idx]
            displays[idx].ddcCapabilities = caps
            let newHint = AppleSiliconDDC.shared.ddcStatusHint(
                vendor: display.vendor,
                model: display.model,
                serial: display.serial,
                routeID: display.routeID
            )
            if displays[idx].ddcStatusHint != newHint {
                displays[idx].ddcStatusHint = newHint
            }

            if caps.isResponsive {
                let sState = sliderState(for: display)
                var t = sState.tuning
                var changed = false
                var promotedFromSoftware = false

                if let hwVol = caps.lastReadVolume, abs(t.ddcVolume - hwVol) > 0.5 {
                    t.ddcVolume = max(0, min(100, hwVol))
                    changed = true
                }
                if let hwMute = caps.lastReadMuted, t.ddcMuted != hwMute {
                    t.ddcMuted = hwMute
                    changed = true
                }
                if let hwContrast = caps.lastReadContrast, abs(t.ddcContrast - hwContrast) > 0.5 {
                    t.ddcContrast = max(0, min(100, hwContrast))
                    changed = true
                }

                let resolved = BrightnessPolicy.reconcile(t, hardware: caps.lastReadBrightness, canPromote: true)
                promotedFromSoftware = resolved.brightnessMode != t.brightnessMode
                let adoptedBrightness = resolved.brightness != t.brightness
                changed = changed || resolved != t
                t = resolved

                if changed {
                    sState.tuning = t
                    displays[idx].tuning = t
                    if var rec = state.knownDisplays[display.uuid] {
                        rec.tuning = t
                        state.knownDisplays[display.uuid] = rec
                        scheduleSaveState()
                    }
                }
                if adoptedBrightness {
                    AmbientLightSyncEngine.shared.recordManualExternalBrightness(t.brightness, for: display)
                }
                if promotedFromSoftware || t.brightnessMode != .software {
                    // Unconditionally restore neutral LUT whenever DDC confirms responsive on a hardware/hybrid
                    // display (drops any temporary software fallback dim without sending a redundant DDC write!)
                    BrightnessAndColorEngine.shared.applyTuning(
                        t,
                        to: display.displayID,
                        isBuiltin: display.isBuiltin,
                        vendor: display.vendor,
                        model: display.model,
                        serial: display.serial,
                        routeID: display.routeID,
                        lutOnly: true,
                        preferHDR: display.preferHDR
                    )
                }
            }
            displays[idx].needsQuickOptimize = computeNeedsQuickOptimize(for: displays[idx])
            fastDisplaysSnapshot = displays
        }
        notifyLightUIUpdate()
    }

    func appendFailsafeLog(_ message: String, dedupeSkipSignature: String? = nil) {
        let url = failsafeLogURL
        let path = url.path
        let now = Date()
        logQueue.async { [weak self] in
            guard let self else { return }
            if let sig = dedupeSkipSignature {
                if self.lastSkipLogSignature == sig {
                    return
                }
                self.lastSkipLogSignature = sig
            } else {
                self.lastSkipLogSignature = nil
            }

            let line = "[\(self.logDateFormatter.string(from: now))] \(message)\n"
            guard let data = line.data(using: .utf8) else { return }

            let fm = FileManager.default
            if !fm.fileExists(atPath: path) {
                fm.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600])
                return
            }

            if let attrs = try? fm.attributesOfItem(atPath: path),
               let fileSize = attrs[.size] as? UInt64,
               fileSize > 128 * 1024 {
                // Rotate only when exceeding 128 KB (keeps last 150 lines)
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
                let trimmed = existing.split(separator: "\n", omittingEmptySubsequences: false).suffix(150).joined(separator: "\n") + "\n" + line
                try? trimmed.write(toFile: path, atomically: true, encoding: .utf8)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
                return
            }

            if let fh = FileHandle(forWritingAtPath: path) {
                defer { try? fh.close() }
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: data)
            }
        }
    }

    private static func withFileLock<T>(at lockURL: URL, _ body: () -> T) -> T {
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return body() }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        _ = flock(fd, LOCK_EX)
        return body()
    }

    @discardableResult
    private static func sanitizeState(_ loaded: inout PersistedState) -> Bool {
        var mutated = false

        // 1. Purge any transient macOS sleep/wake dummy display ('unkn'/'virt')
        let beforeCount = loaded.knownDisplays.count
        loaded.knownDisplays = loaded.knownDisplays.filter { _, rec in
            !(rec.vendor == 0x756e6b6e && rec.model == 0x76697274)
        }
        if loaded.knownDisplays.count != beforeCount { mutated = true }

        // 2. Clamp legacy >100% brightness while preserving valid `.combined`/`.hardware` DDC modes!
        //    Also migrate AUTO-promoted `.combined` (never explicitly chosen) to `.hardware` so slider % == OSD brightness.
        for key in loaded.knownDisplays.keys {
            if var t = loaded.knownDisplays[key]?.tuning {
                var changedTuning = false
                let clamped = max(0.0, min(1.0, t.brightness))
                if clamped != t.brightness {
                    t.brightness = clamped
                    changedTuning = true
                }
                if loaded.knownDisplays[key]?.isBuiltin == false, let delta = BrightnessPolicy.migrate(&t) {
                    changedTuning = true
                    if let hwKey = loaded.knownDisplays[key]?.hardwareKey,
                       let oldOffset = loaded.ambientBrightnessOffsets?[hwKey] {
                        loaded.ambientBrightnessOffsets?[hwKey] = max(-0.85, min(0.85, oldOffset + delta))
                    }
                }
                if changedTuning {
                    loaded.knownDisplays[key]?.tuning = t
                    mutated = true
                }
            }
        }

        // 3. One-time migration of legacy global `disableExternalDither == true` -> per-display `disableDitherByHardwareKey`
        //    ONLY onto already-known non-10-bit displays; NEVER apply onto native >=10-bit EDID 1.4 panels (e.g. HKC P272U PRO `2163-2752`)!
        if loaded.disableExternalDither == true {
            var ditherMap = loaded.disableDitherByHardwareKey ?? [:]
            var seenHWKeys = Set<String>()
            for rec in loaded.knownDisplays.values where !rec.isBuiltin {
                let hwKey = rec.hardwareKey
                guard seenHWKeys.insert(hwKey).inserted else { continue }
                guard ditherMap[hwKey] == nil else { continue }

                var isNative10BitOrHigher = false
                if let rawEDID = AppleSiliconDDC.shared.readCachedRawEDID(
                    vendor: rec.vendor,
                    model: rec.model,
                    serial: rec.serial ?? 0
                ), let chrom = EDIDICCProfileBuilder.extractChromaticity(from: rawEDID) {
                    if case .native(let bpc) = chrom.nativeBitDepth, bpc >= 10 {
                        isNative10BitOrHigher = true
                    }
                }
                if !isNative10BitOrHigher {
                    ditherMap[hwKey] = true
                }
            }
            loaded.disableDitherByHardwareKey = ditherMap
            loaded.disableExternalDither = false
            mutated = true
        }

        // A timestamp gap cannot distinguish a port move from two identical panels.
        // Only the live inventory can establish that a prior record is redundant.
        return mutated
    }

    private static func loadState(from url: URL, lockURL: URL) -> (state: PersistedState, migrated: Bool) {
        return withFileLock(at: lockURL) {
            guard FileManager.default.fileExists(atPath: url.path) else {
                return (PersistedState(), false)
            }
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                return (PersistedState(), false)
            }
            if var decoded = try? JSONDecoder().decode(PersistedState.self, from: data) {
                let migrated = sanitizeState(&decoded)
                return (decoded, migrated)
            }
            // Back up malformed state.json before falling back so user presets/profiles are never silently destroyed
            let backupURL = url.deletingLastPathComponent().appendingPathComponent("state.json.corrupt")
            try? data.write(to: backupURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
            return (PersistedState(), false)
        }
    }

    func saveStateNow() {
        guard !readOnlyInspection else { return }
        saveDebounceItem?.cancel()
        saveDebounceItem = nil
        let snapshot = state
        let url = stateURL
        let lockURL = stateLockURL
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        Self.withFileLock(at: lockURL) {
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    func scheduleSaveState() {
        saveDebounceItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.saveStateNow()
        }
        saveDebounceItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
    }

    func reloadStateFromDisk() {
        // Flush any pending debounced writes first so recent slider/offset/DDC edits are never clobbered by stale disk state!
        if saveDebounceItem != nil {
            saveStateNow()
        }
        let loaded = Self.loadState(from: stateURL, lockURL: stateLockURL)
        state = loaded.state
        if loaded.migrated {
            needsPersistMigratedState = true
        }
        for (uuid, rec) in state.knownDisplays {
            if let t = rec.tuning {
                if let existing = sliderStatesByUUID[uuid] {
                    if existing.tuning != t {
                        existing.tuning = t
                    }
                } else {
                    sliderStatesByUUID[uuid] = DisplaySliderState(tuning: t)
                }
            }
        }
    }

    func sliderState(for display: ManagedDisplay) -> DisplaySliderState {
        if let existing = sliderStatesByUUID[display.uuid] {
            return existing
        }
        let s = DisplaySliderState(tuning: state.knownDisplays[display.uuid]?.tuning ?? display.tuning)
        sliderStatesByUUID[display.uuid] = s
        return s
    }

    func currentTuning(for uuid: String, fallback: DisplayVisualTuning = DisplayVisualTuning()) -> DisplayVisualTuning {
        if let s = sliderStatesByUUID[uuid] {
            return s.tuning
        }
        return state.knownDisplays[uuid]?.tuning ?? fallback
    }

    func scheduleRefreshDisplays(delayMs: Int = 60) {
        refreshDebounceItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            _ = self.refreshDisplays(reloadDisk: false)
            self.onDisplaysUpdated?()
        }
        refreshDebounceItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: item)
    }

    func notifyLightUIUpdate() {
        if Thread.isMainThread {
            isGrayscale = BrightnessAndColorEngine.shared.isGrayscaleEnabled
            objectWillChange.send()
            onDisplaysUpdated?()
        } else {
            DispatchQueue.main.async { self.notifyLightUIUpdate() }
        }
    }

    private func fetchOnlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var list = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &list, &count)
        return Array(list.prefix(Int(count)))
    }

    private func fetchActiveDisplayIDs() -> Set<CGDirectDisplayID> {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var list = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &list, &count)
        return Set(list.prefix(Int(count)))
    }

    private func fetchAllCGSDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        var list = [CGDirectDisplayID](repeating: 0, count: 32)
        let err = CGSGetDisplayList(32, &list, &count)
        guard err == .success, count > 0 else { return [] }
        return Array(list.prefix(Int(count)))
    }

    func isDummyHeadlessDisplay(_ id: CGDirectDisplayID) -> Bool {
        guard id != 0 else { return true }
        if cgDisplayIsTrulyBuiltin(id) { return false }
        let v = CGDisplayVendorNumber(id)
        let m = CGDisplayModelNumber(id)
        // Exclude unplugged/unmapped CGS slots (vendor == 0 or 0xFFFFFFFF), macOS headless fallback ('unkn'/'virt'),
        // AND any CoreDisplay virtual/AirPlay/Sidecar/remote-desktop virtual display (kCGDisplayIsVirtualDevice == 1)
        if v == 0 || v == 0xFFFF_FFFF || v == 0x756e6b6e || m == 0x76697274 {
            return true
        }
        if SkyLightBridge.shared.isVirtualOrAirPlayDisplay(id) {
            return true
        }
        return false
    }

    func fetchRealActiveDisplayIDs() -> [CGDirectDisplayID] {
        return fetchActiveDisplayIDs().filter { !isDummyHeadlessDisplay($0) }
    }

    func fetchPhysicallyConnectedCGSDisplayIDs() -> [CGDirectDisplayID] {
        var seen: [CGDirectDisplayID] = []
        for id in fetchAllCGSDisplayIDs() {
            guard id != 0, !isDummyHeadlessDisplay(id) else { continue }
            let isBuiltin = cgDisplayIsTrulyBuiltin(id)
            let vendor = CGDisplayVendorNumber(id)
            let model = CGDisplayModelNumber(id)
            let serial = CGDisplaySerialNumber(id)
            if !isBuiltin {
                // Verify an external CGS slot actually has a live physical link (ignores unplugged ghost CGS slots!)
                let isLive = cgDisplayIsTrulyOnline(id)
                    || cgDisplayIsTrulyActive(id)
                    || AppleSiliconDDC.shared.hasLiveExternalHardwareLink(vendor: vendor, model: model, serial: serial, pipe: SkyLightBridge.shared.outputPipe(for: id))
                if !isLive { continue }
            }
            if (isBuiltin || (vendor != 0 && vendor != 0xFFFF_FFFF)), !seen.contains(id) {
                seen.append(id)
            }
        }
        return seen
    }

    /// Uses LIVE kernel CGSGetDisplayList + CGGetActiveDisplayList ground truth ONLY (never fooled by stale offline state.json!).
    var hasAnySoftDisabledOrCurtainedDisplay: Bool {
        let active = fetchRealActiveDisplayIDs()
        if active.isEmpty {
            return true
        }
        let connected = fetchPhysicallyConnectedCGSDisplayIDs()
        if connected.contains(where: { !active.contains($0) }) {
            return true
        }
        for id in active where BlackOutController.shared.isBlackedOut(id) {
            return true
        }
        return false
    }

    var hasSoftDisabledExternalInState: Bool {
        state.knownDisplays.values.contains(where: { !$0.isBuiltin && $0.softDisabled })
    }

    /// The currently lit external must still be present in BOTH WindowServer lists.
    /// This proves the "sole connected but dark" case cannot apply even if another slot vanished.
    /// A missing, replaced, covered or headless display always takes the full recovery path.
    func confirmedLitExternal() -> Bool {
        guard !isMutatingDisplayConfig, !isRefreshing,
              let d = fastDisplaysSnapshot.first(where: { !$0.isBuiltin && $0.isActive }),
              !BlackOutController.shared.isBlackedOut(d.displayID) else { return false }
        var active = [CGDirectDisplayID](repeating: 0, count: 2)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(2, &active, &count) == .success, count == 1,
              active[0] == d.displayID, cgDisplayIsTrulyActive(d.displayID),
              CGDisplayVendorNumber(d.displayID) == d.vendor,
              CGDisplayModelNumber(d.displayID) == d.model,
              CGDisplaySerialNumber(d.displayID) == d.serial,
              !isDummyHeadlessDisplay(d.displayID) else { return false }
        return fetchAllCGSDisplayIDs().contains(d.displayID)
    }

    /// Failsafe Guard: Whenever 0 real physical displays are lit OR <= 1 physical display remains connected
    /// while soft-disabled / blacked-out (e.g. external cable unplugged after disabling built-in!),
    /// immediately force-wake the remaining physical display (ignoring virtual/dummy displays!).
    /// Returns true ONLY when a rescue actually succeeded in lighting up a real physical display.
    @discardableResult
    func enforceSingleOrZeroDisplayFailsafe(reason: String = "", allowBlockingWait: Bool = false) -> Bool {
        if isMutatingDisplayConfig { return false }

        let clamshellClosed = SkyLightBridge.shared.isClamshellClosed(forceLiveRead: true)
        let rawActive = Array(fetchActiveDisplayIDs()).sorted()
        let realActive = rawActive.filter { !isDummyHeadlessDisplay($0) }
        let connectedPhysical = fetchPhysicallyConnectedCGSDisplayIDs().sorted()
        let blackedOut = Set(realActive.filter { BlackOutController.shared.isBlackedOut($0) })
        let builtinIDs = Set(connectedPhysical.filter { cgDisplayIsTrulyBuiltin($0) })
        let hasSoftDisabledOrCurtained = realActive.isEmpty
            || connectedPhysical.contains(where: { !realActive.contains($0) })
            || !blackedOut.isEmpty
        lastWatchdogSnapshotSummary = (
            clamshellClosed: clamshellClosed,
            hasRealActive: !realActive.isEmpty,
            hasSoftDisabledOrCurtained: hasSoftDisabledOrCurtained
        )

        let snapshot = FailsafeSnapshot(
            clamshellClosed: clamshellClosed,
            realActiveIDs: realActive,
            blackedOutIDs: blackedOut,
            connectedPhysicalIDs: connectedPhysical,
            builtinIDs: builtinIDs,
            hasSoftDisabledExternal: hasSoftDisabledExternalInState
        )

        lastSafetySnapshot = snapshot
        switch FailsafeEvaluator.evaluate(snapshot) {
        case .none:
            return false
        case .skipClamshell:
            let sig = "clamshell=\(clamshellClosed)|conn=\(connectedPhysical)|raw=\(rawActive)"
            appendFailsafeLog(
                "skip reason=\(reason) clamshellClosed=true connected=\(connectedPhysical) rawActive=\(rawActive)",
                dedupeSkipSignature: sig
            )
            return false
        case .wakeRequired:
            break
        }

        let now = CFAbsoluteTimeGetCurrent()
        if !allowBlockingWait && (now - lastFailsafeWakeTimestamp) < 0.95 {
            // Give WindowServer an uninterrupted ~950ms window to finish tearing down headless 'unkn/virt' and lighting ID=1!
            return false
        }
        lastFailsafeWakeTimestamp = now

        let rawDesc = rawActive.map { id in
            String(format: "%d(v=0x%x,m=0x%x,virt=%d)", id, CGDisplayVendorNumber(id), CGDisplayModelNumber(id), SkyLightBridge.shared.isVirtualOrAirPlayDisplay(id) ? 1 : 0)
        }.joined(separator: ",")
        appendFailsafeLog("TRIGGER reason=\(reason) rawActive=[\(rawDesc)] realActive=\(realActive) connectedPhys=\(connectedPhysical) clamshell=\(clamshellClosed)")

        _ = restoreAllDisplays(resetVisualLUT: false, reason: reason, allowBlockingWait: allowBlockingWait)
        let afterRealActive = fetchRealActiveDisplayIDs().sorted()
        lastWatchdogSnapshotSummary = (
            clamshellClosed: clamshellClosed,
            hasRealActive: !afterRealActive.isEmpty,
            hasSoftDisabledOrCurtained: afterRealActive.isEmpty
        )
        appendFailsafeLog("AFTER reason=\(reason) afterRealActive=\(afterRealActive)")
        return !afterRealActive.isEmpty
    }

    private func screenLocalizedNames() -> [CGDirectDisplayID: String] {
        var map: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                map[id] = screen.localizedName
            }
        }
        return map
    }

    @discardableResult
    func refreshDisplays(reloadDisk: Bool = true) -> [ManagedDisplay] {
        if isRefreshing { return displays }
        isRefreshing = true
        defer { isRefreshing = false }

        if reloadDisk {
            reloadStateFromDisk()
        }
        let onlineIDs = fetchOnlineDisplayIDs()
        let activeIDs = fetchActiveDisplayIDs()
        let namesByID = screenLocalizedNames()
        let now = Date().timeIntervalSince1970

        var results: [ManagedDisplay] = []
        var seenUUIDs: Set<String> = []
        var stateDirty = false
        let connectedCGS = fetchPhysicallyConnectedCGSDisplayIDs()
        let externalIDs = Set(onlineIDs + connectedCGS).filter {
            !cgDisplayIsTrulyBuiltin($0) && !isDummyHeadlessDisplay($0)
        }
        var routes = [Int: DisplayRoute]()
        var identities = [EDIDIdentity]()
        for id in externalIDs {
            let identity = EDIDIdentity(CGDisplayVendorNumber(id), CGDisplayModelNumber(id), CGDisplaySerialNumber(id))
            identities.append(identity)
            routes[Int(id)] = DisplayRoute(pipe: SkyLightBridge.shared.outputPipe(for: id), identity: identity)
        }
        AppleSiliconDDC.shared.register(routes)
        let isolatedFamilies = state.isolateTwins(identities, changed: &stateDirty)

        for id in onlineIDs {
            let uuidOpt = CGDisplayCreateUUIDFromDisplayID(id).map {
                CFUUIDCreateString(nil, $0.takeRetainedValue()) as String
            }
            guard let uuid = uuidOpt else { continue }

            let rawMirrored = CGDisplayMirrorsDisplay(id)
            let userMirroredMaster: CGDirectDisplayID? = (rawMirrored != kCGNullDirectDisplay) ? rawMirrored : nil

            let isOnlineEnabled = activeIDs.contains(id) || (rawMirrored != kCGNullDirectDisplay)
            let isBuiltin = cgDisplayIsTrulyBuiltin(id)
            let isMain = cgDisplayIsTrulyMain(id)
            let vendor = CGDisplayVendorNumber(id)
            let model = CGDisplayModelNumber(id)
            let serial = CGDisplaySerialNumber(id)
            // Skip macOS virtual/headless/AirPlay displays BEFORE recording seenUUIDs so a transient headless slot
            // never hides a soft-disabled built-in display from the recovery loop below!
            if isDummyHeadlessDisplay(id) {
                continue
            }
            seenUUIDs.insert(uuid)

            let routeID = isBuiltin ? 0 : Int(id)
            let ident = EDIDIdentity(vendor, model, serial)
            let isolated = !isBuiltin && isolatedFamilies.contains(ident.baseKey)
            let hwKey = isBuiltin ? "builtin" : ident.preferenceKey(uuid: uuid, isolated: isolated)

            // Read fast EDID cache BEFORE queueing async DDC probe so EDID is always ready without waiting on I2C!
            let edidChrom: EDIDChromaticity? = (!isBuiltin && isOnlineEnabled)
                ? AppleSiliconDDC.shared.readCachedRawEDID(vendor: vendor, model: model, serial: serial, routeID: routeID)
                    .flatMap { EDIDICCProfileBuilder.extractChromaticity(from: $0) }
                : nil

            if !readOnlyInspection && !isBuiltin && isOnlineEnabled {
                AppleSiliconDDC.shared.probeDDCAsyncIfNeeded(
                    vendor: vendor,
                    model: model,
                    serial: serial,
                    routeID: routeID
                )
            }

            let existing = state.knownDisplays[uuid]
            // On UUID miss (e.g. moving cables/ports/docks), inherit tuning & brightnessMode from most recent knownDisplays entry sharing hardwareKey!
            let inheritedByHWKey: KnownDisplayRecord? = {
                guard existing == nil else { return nil }
                return state.knownDisplays
                    .filter { k, rec in !seenUUIDs.contains(k) && rec.isBuiltin == isBuiltin && rec.hardwareKey == hwKey }
                    .map(\.value)
                    .max { $0.lastSeenTimestamp < $1.lastSeenTimestamp }
            }()
            let fallbackName = isBuiltin ? "内建视网膜显示器" : "外接显示器 (\(id))"
            let liveScreenName = (namesByID[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let savedName = (existing?.name ?? inheritedByHWKey?.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = !liveScreenName.isEmpty ? liveScreenName : (!savedName.isEmpty ? savedName : fallbackName)

            var res = existing?.lastResolution ?? inheritedByHWKey?.lastResolution ?? ""
            var pxRes = ""
            var curW = 0
            var curH = 0
            var isHiDPI = false
            var refreshHz = 60
            var refreshOptions: [Int] = [60]
            var hiModes: [DisplayModeOption] = []
            var loModes: [DisplayModeOption] = []

            if isOnlineEnabled {
                let allHardwareModes = enumerateHardwareModes(for: id)
                if let activeOpt = allHardwareModes.first(where: \.isCurrent) {
                    curW = activeOpt.width
                    curH = activeOpt.height
                    isHiDPI = activeOpt.isHiDPI
                    refreshHz = activeOpt.refreshHzInt
                    res = "\(curW)×\(curH)"
                    pxRes = "\(activeOpt.pixelWidth)×\(activeOpt.pixelHeight)"
                } else if let curMode = CGDisplayCopyDisplayMode(id) {
                    curW = curMode.width
                    curH = curMode.height
                    let pw = curMode.pixelWidth
                    let ph = curMode.pixelHeight
                    isHiDPI = (pw > curW) || (ph > curH)
                    let hz = Int(curMode.refreshRate.rounded())
                    refreshHz = hz > 0 ? hz : 60
                    if curW > 0 && curH > 0 {
                        res = "\(curW)×\(curH)"
                        pxRes = "\(pw)×\(ph)"
                    }
                }

                let sameResModes = allHardwareModes.filter {
                    $0.width == curW && $0.height == curH && $0.isHiDPI == isHiDPI && $0.isSafe
                }
                let fallbackSameResModes = sameResModes.isEmpty
                    ? allHardwareModes.filter { $0.width == curW && $0.height == curH && $0.isHiDPI == isHiDPI }
                    : sameResModes
                let hasModernRate = fallbackSameResModes.contains { $0.refreshHzInt >= 60 }
                let filteredRates = Set(fallbackSameResModes.map(\.refreshHzInt))
                    .filter { !(hasModernRate && $0 == 56) }
                    .sorted(by: >)
                if !filteredRates.isEmpty {
                    refreshOptions = filteredRates
                }

                var bucketsByKey: [String: [DisplayModeOption]] = [:]
                for m in allHardwareModes {
                    let key = "\(m.width)x\(m.height)-\(m.isHiDPI)"
                    bucketsByKey[key, default: []].append(m)
                }

                for bucket in bucketsByKey.values {
                    guard let opt = CGSDisplayModeParser.pickBestCandidate(in: bucket, preferredHz: refreshHz) else { continue }
                    if opt.isHiDPI { hiModes.append(opt) } else { loModes.append(opt) }
                }
                hiModes.sort { ($0.width == $1.width) ? ($0.height < $1.height) : ($0.width < $1.width) }
                loModes.sort { ($0.width == $1.width) ? ($0.height < $1.height) : ($0.width < $1.width) }
            }

            let panelCaps = isOnlineEnabled
                ? SkyLightBridge.shared.queryFastCapabilities(for: id)
                : SkyLightBridge.DisplayHardwareCaps(canRotate: false, orientation: 0, hasHDR: false, preferHDR: false)

            // Physical size, native panel pixel matrix, PPI & DP/HDMI/HDR link telemetry
            var telemetry = isOnlineEnabled
                ? SkyLightBridge.shared.queryHardwareTelemetry(
                    for: id,
                    isBuiltin: isBuiltin,
                    vendor: vendor,
                    model: model,
                    serial: serial
                )
                : SkyLightBridge.DisplayHardwareTelemetry()
            if telemetry.nativePanelWidth <= 0 && isOnlineEnabled {
                let nativeLo = loModes.filter(\.isNativeAspect)
                let loPool = nativeLo.isEmpty ? loModes : nativeLo
                if let bestLo = loPool.max(by: { ($0.pixelWidth * $0.pixelHeight) < ($1.pixelWidth * $1.pixelHeight) }),
                   bestLo.pixelWidth >= 1024 {
                    telemetry.nativePanelWidth = bestLo.pixelWidth
                    telemetry.nativePanelHeight = bestLo.pixelHeight
                } else if curW > 0 {
                    telemetry.nativePanelWidth = isHiDPI ? (curW * 2) : curW
                    telemetry.nativePanelHeight = isHiDPI ? (curH * 2) : curH
                }
            }
            if telemetry.nativePPI <= 0 && telemetry.physicalWidthMm > 50 && telemetry.nativePanelWidth > 0 {
                telemetry.nativePPI = Double(telemetry.nativePanelWidth) / (telemetry.physicalWidthMm / 25.4)
            }
            let linkSummary = isOnlineEnabled
                ? SkyLightBridge.formatHardwareLinkSummary(telemetry, hasHDR: panelCaps.hasHDR, isBuiltin: isBuiltin)
                : ""

            let iccInfo = isOnlineEnabled
                ? ColorProfileManager.shared.availableProfiles(for: id)
                : (currentURL: nil, factoryURL: nil, list: [])

            let colorLinks: [DisplayColorLinkOption] = (!isBuiltin && isOnlineEnabled)
                ? enumerateColorLinkModes(for: id, nativeBitDepth: edidChrom?.nativeBitDepth ?? .undefined)
                : []
            let activeColorLink = colorLinks.first(where: \.isCurrent)
            let needsGamutFix: Bool = {
                guard let ch = edidChrom else { return false }
                return EDIDICCProfileBuilder.isProfileMismatchedWithEDID(activeProfileURL: iccInfo.currentURL, chrom: ch)
            }()
            let ddcCaps: DDCDisplayCapabilities? = (!isBuiltin && isOnlineEnabled)
                ? AppleSiliconDDC.shared.capabilities(vendor: vendor, model: model, serial: serial, routeID: routeID)
                : nil
            let ddcHint: String = (!isBuiltin && isOnlineEnabled)
                ? AppleSiliconDDC.shared.ddcStatusHint(vendor: vendor, model: model, serial: serial, routeID: routeID)
                : ""
            let ditherDisabledLive: Bool = (!isBuiltin && isOnlineEnabled)
                ? SkyLightBridge.shared.isExternalDitherDisabled(vendor: vendor, model: model, serial: serial, pipe: routes[routeID]?.pipe)
                : false

            let bounds = isOnlineEnabled ? CGDisplayBounds(id) : .zero

            var tuning = sliderStatesByUUID[uuid]?.tuning
                ?? existing?.tuning
                ?? inheritedByHWKey?.tuning
                ?? DisplayVisualTuning()
            tuning.brightness = max(0.0, min(1.0, tuning.brightness))
            var promotedDuringRefresh = false
            if !isBuiltin && isOnlineEnabled,
               let caps = ddcCaps, caps.isResponsive,
               tuning.brightnessMode == .software,
               tuning.brightnessModeExplicitlySet != true {
                tuning = BrightnessPolicy.reconcile(tuning, hardware: caps.lastReadBrightness, canPromote: true)
                promotedDuringRefresh = true
            }
            if isBuiltin {
                if isOnlineEnabled {
                    let clamshell = SkyLightBridge.shared.isClamshellClosed()
                    let asleep = !cgDisplayIsTrulyActive(id) || cgDisplayIsTrulyAsleep(id)
                    let hwBright = BrightnessAndColorEngine.shared.readNativeBrightness(for: id)
                    tuning.brightness = BuiltinBrightnessSyncPolicy.resolveSyncedBrightness(
                        previousBrightness: tuning.brightness,
                        hardwareBrightness: hwBright,
                        clamshellClosed: clamshell,
                        displayAsleep: asleep,
                        inWakeSettleWindow: isInWakeSettleWindow,
                        zeroConfirmedWhileAwake: false
                    )
                } else if tuning.brightness <= 0.005, let diskB = existing?.tuning?.brightness, diskB > 0.05 {
                    // Heal any in-memory 0% slider value captured right as a built-in display was closing/soft-disconnecting
                    tuning.brightness = max(0.0, min(1.0, diskB))
                }
            }
            if let existingSlider = sliderStatesByUUID[uuid] {
                if existingSlider.tuning != tuning {
                    existingSlider.tuning = tuning
                }
            } else {
                sliderStatesByUUID[uuid] = DisplaySliderState(tuning: tuning)
            }

            let softDisabled = isOnlineEnabled ? false : (existing?.softDisabled ?? false)

            var updatedRecord = existing ?? KnownDisplayRecord(
                uuid: uuid,
                lastDisplayID: id,
                name: name,
                isBuiltin: isBuiltin,
                vendor: vendor,
                model: model,
                serial: serial,
                lastResolution: res,
                softDisabled: softDisabled,
                tuning: tuning,
                lastSeenTimestamp: now
            )
            if existing == nil ||
                promotedDuringRefresh ||
                updatedRecord.name != name ||
                updatedRecord.lastDisplayID != id ||
                updatedRecord.serial != serial ||
                updatedRecord.lastResolution != res ||
                updatedRecord.softDisabled != softDisabled ||
                (isBuiltin && updatedRecord.tuning != tuning) {
                stateDirty = true
            }
            if isolated && updatedRecord.isolated != true {
                updatedRecord.isolated = true
                stateDirty = true
            }
            updatedRecord.name = name
            updatedRecord.lastDisplayID = id
            updatedRecord.serial = serial
            updatedRecord.lastResolution = res
            updatedRecord.softDisabled = softDisabled
            if isBuiltin || promotedDuringRefresh || existing == nil {
                updatedRecord.tuning = tuning
            }
            updatedRecord.lastSeenTimestamp = now
            state.knownDisplays[uuid] = updatedRecord

            let needsQuickOpt = computeNeedsQuickOptimize(
                isBuiltin: isBuiltin,
                isActive: isOnlineEnabled,
                hardwareKey: hwKey,
                colorLinkModes: colorLinks,
                needsEDIDGamutFix: needsGamutFix,
                edidChrom: edidChrom,
                isDitherDisabledLive: ditherDisabledLive,
                ddcCaps: ddcCaps,
                tuning: tuning
            )

            results.append(ManagedDisplay(
                uuid: uuid,
                displayID: id,
                onlineDisplayID: id,
                name: name,
                isBuiltin: isBuiltin,
                isMain: isMain,
                isActive: isOnlineEnabled,
                isOnline: true,
                softDisabled: softDisabled,
                isHiDPI: isHiDPI,
                mirroredMasterID: userMirroredMaster,
                canRotate: panelCaps.canRotate,
                orientation: panelCaps.orientation,
                hasHDR: panelCaps.hasHDR,
                preferHDR: panelCaps.preferHDR,
                routeID: routeID,
                bounds: bounds,
                vendor: vendor,
                model: model,
                serial: serial,
                resolution: res,
                pixelResolution: pxRes,
                currentWidth: curW,
                currentHeight: curH,
                refreshHz: refreshHz,
                availableRefreshRates: refreshOptions,
                hiDPIModes: hiModes,
                loDPIModes: loModes,
                iccProfiles: iccInfo.list,
                activeICCURL: iccInfo.currentURL,
                colorLinkModes: colorLinks,
                activeColorLink: activeColorLink,
                edidChromaticity: edidChrom,
                needsEDIDGamutFix: needsGamutFix,
                ddcStatusHint: ddcHint,
                tuning: tuning,
                ddcCapabilities: ddcCaps,
                isDitherDisabledLive: ditherDisabledLive,
                physicalDiagonalInches: telemetry.physicalDiagonalInches,
                physicalWidthMm: telemetry.physicalWidthMm,
                nativePPI: telemetry.nativePPI,
                nativePanelWidth: telemetry.nativePanelWidth,
                hardwareLinkSummary: linkSummary,
                needsQuickOptimize: needsQuickOpt,
                outputPipe: routes[routeID]?.pipe,
                isolated: isolated
            ))
        }

        var addedDisabledIDs: Set<CGDirectDisplayID> = Set(results.map(\.displayID))

        for (uuid, record) in state.knownDisplays where record.softDisabled && !seenUUIDs.contains(uuid) {
            var idFromUUID: CGDirectDisplayID = 0
            if let cfUUID = CFUUIDCreateFromString(nil, uuid as CFString) {
                idFromUUID = CGDisplayGetDisplayIDFromUUID(cfUUID)
            }
            let recSerial = record.serial ?? 0
            let cgsCandidates = connectedCGS.filter { cid in
                !addedDisabledIDs.contains(cid) &&
                cgDisplayIsTrulyBuiltin(cid) == record.isBuiltin &&
                CGDisplayVendorNumber(cid) == record.vendor &&
                CGDisplayModelNumber(cid) == record.model &&
                (recSerial == 0 || CGDisplaySerialNumber(cid) == 0 || CGDisplaySerialNumber(cid) == recSerial)
            }
            let cgsVendorMatch = cgsCandidates.count == 1 && record.isolated != true ? cgsCandidates.first : nil
            let idMatchesUnaddedCGS = idFromUUID != 0 && cgsCandidates.contains(idFromUUID)
            let isStillPhysicallyAttached = record.isBuiltin
                || idMatchesUnaddedCGS
                || (cgsVendorMatch != nil)

            guard isStillPhysicallyAttached else {
                // External monitor was physically unplugged — clear stale softDisabled flag so it won't stay dark next time plugged in!
                state.knownDisplays[uuid]?.softDisabled = false
                stateDirty = true
                continue
            }

            let resolvedID: CGDirectDisplayID
            if idMatchesUnaddedCGS || (record.isBuiltin && idFromUUID != 0 && !addedDisabledIDs.contains(idFromUUID)) {
                resolvedID = idFromUUID
            } else if let vm = cgsVendorMatch {
                resolvedID = vm
            } else {
                resolvedID = record.lastDisplayID
            }
            if !record.isBuiltin && addedDisabledIDs.contains(resolvedID) {
                state.knownDisplays[uuid]?.softDisabled = false
                stateDirty = true
                continue
            }
            addedDisabledIDs.insert(resolvedID)
            seenUUIDs.insert(uuid)
            results.append(ManagedDisplay(
                uuid: uuid,
                displayID: resolvedID,
                onlineDisplayID: nil,
                name: record.name,
                isBuiltin: record.isBuiltin,
                isMain: false,
                isActive: false,
                isOnline: false,
                softDisabled: true,
                isHiDPI: false,
                mirroredMasterID: nil,
                canRotate: false,
                orientation: 0,
                hasHDR: false,
                preferHDR: false,
                routeID: 0,
                bounds: .zero,
                vendor: record.vendor,
                model: record.model,
                serial: recSerial,
                resolution: record.lastResolution,
                pixelResolution: "",
                currentWidth: 0,
                currentHeight: 0,
                refreshHz: 60,
                availableRefreshRates: [60],
                hiDPIModes: [],
                loDPIModes: [],
                iccProfiles: [],
                activeICCURL: nil,
                tuning: record.tuning ?? DisplayVisualTuning(),
                outputPipe: routes[Int(resolvedID)]?.pipe,
                isolated: record.isolated == true
            ))
        }

        // Ground-Truth Kernel Recovery: If CGSGetDisplayList STILL shows a physically connected inactive display
        // (e.g. Built-in ID=1 active=0 even when state.json had softDisabled=false), ALWAYS surface it so it never vanishes!
        for cid in connectedCGS where !addedDisabledIDs.contains(cid) && !cgDisplayIsTrulyActive(cid) {
            let isBuiltin = cgDisplayIsTrulyBuiltin(cid)
            let vendor = CGDisplayVendorNumber(cid)
            let model = CGDisplayModelNumber(cid)
            let cidSerial = CGDisplaySerialNumber(cid)
            let uuidFromCG = CGDisplayCreateUUIDFromDisplayID(cid).map {
                CFUUIDCreateString(nil, $0.takeRetainedValue()) as String
            }
            let isolated = !isBuiltin && isolatedFamilies.contains(EDIDIdentity(vendor, model, cidSerial).baseKey)
            let knownCandidates = state.knownDisplays.filter { k, rec in
                guard !seenUUIDs.contains(k) else { return false }
                if isolated || rec.isolated == true { return false }
                guard rec.isBuiltin == isBuiltin && rec.vendor == vendor && rec.model == model else { return false }
                let recSerial = rec.serial ?? 0
                return cidSerial == 0 || recSerial == 0 || recSerial == cidSerial
            }
            let exact = state.knownDisplays.first { $0.key == uuidFromCG && !seenUUIDs.contains($0.key) }
            let knownEntry = exact ?? (knownCandidates.count == 1 ? knownCandidates.first : nil)
            let uuid: String
            if let ke = knownEntry {
                uuid = ke.key
            } else if let u = uuidFromCG, !seenUUIDs.contains(u) {
                uuid = u
            } else {
                uuid = "CGS-\(cid)-\(vendor)-\(model)"
            }
            if seenUUIDs.contains(uuid) { continue }
            seenUUIDs.insert(uuid)
            addedDisabledIDs.insert(cid)
            let rec = knownEntry?.value
            let name = (rec?.name.isEmpty == false) ? rec!.name : (isBuiltin ? "内建视网膜显示器" : "外接显示器 (\(cid))")
            results.append(ManagedDisplay(
                uuid: uuid,
                displayID: cid,
                onlineDisplayID: nil,
                name: name,
                isBuiltin: isBuiltin,
                isMain: false,
                isActive: false,
                isOnline: false,
                softDisabled: true,
                isHiDPI: false,
                mirroredMasterID: nil,
                canRotate: false,
                orientation: 0,
                hasHDR: false,
                preferHDR: false,
                routeID: 0,
                bounds: .zero,
                vendor: vendor,
                model: model,
                serial: cidSerial,
                resolution: rec?.lastResolution ?? "",
                pixelResolution: "",
                currentWidth: 0,
                currentHeight: 0,
                refreshHz: 60,
                availableRefreshRates: [60],
                hiDPIModes: [],
                loDPIModes: [],
                iccProfiles: [],
                activeICCURL: nil,
                tuning: rec?.tuning ?? DisplayVisualTuning(),
                outputPipe: routes[Int(cid)]?.pipe,
                isolated: isolated
            ))
        }

        // Prune stale offline duplicate UUID entries sharing hardwareKey with an active UUID (preserving active UUIDs & twin monitors)
        let activeHWKeyToUUID: [String: String] = Dictionary(
            results.filter { !$0.isBuiltin }.map { ($0.hardwareKey, $0.uuid) },
            uniquingKeysWith: { first, _ in first }
        )
        for (k, rec) in Array(state.knownDisplays) where !rec.isBuiltin && !seenUUIDs.contains(k) && !rec.softDisabled {
            if rec.isolated != true, let liveUUID = activeHWKeyToUUID[rec.hardwareKey] {
                state.knownDisplays.removeValue(forKey: k)
                if state.quickTargetUUID == k {
                    state.quickTargetUUID = liveUUID
                }
                stateDirty = true
            }
        }

        if state.quickTargetUUID == nil || !results.contains(where: { $0.uuid == state.quickTargetUUID }) {
            if let ext = results.first(where: { !$0.isBuiltin }) ?? results.first {
                state.quickTargetUUID = ext.uuid
                stateDirty = true
            }
        }

        if stateDirty || needsPersistMigratedState {
            needsPersistMigratedState = false
            saveStateNow()
        }

        let sorted = results.sorted { a, b in
            if a.isBuiltin != b.isBuiltin { return !a.isBuiltin }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        let gray = BrightnessAndColorEngine.shared.isGrayscaleEnabled
        let ditherLive = SkyLightBridge.shared.isExternalDitherDisabled()
        if Thread.isMainThread {
            self.fastDisplaysSnapshot = sorted
            self.displays = sorted
            self.isGrayscale = gray
            self.isExternalDitherDisabledLive = ditherLive
            AmbientLightSyncEngine.shared.syncRuntimePowerState()
        } else {
            DispatchQueue.main.async {
                self.fastDisplaysSnapshot = sorted
                self.displays = sorted
                self.isGrayscale = gray
                self.isExternalDitherDisabledLive = ditherLive
                AmbientLightSyncEngine.shared.syncRuntimePowerState()
            }
        }
        return sorted
    }

    // MARK: - Pure In-Memory Quick Lookup

    var cachedQuickTarget: ManagedDisplay? {
        return quickTargetDisplay(in: displays)
    }

    func quickTargetDisplay(in list: [ManagedDisplay]) -> ManagedDisplay? {
        // First priority: if any display is currently soft-disconnected, quick-toggle wakes it back up
        if let disabled = list.first(where: { !$0.isActive }) {
            return disabled
        }
        // Second priority: saved quickTargetUUID, ONLY if it is NOT the current Main Display (protect Main Display!)
        if let targetUUID = state.quickTargetUUID,
           let matched = list.first(where: { $0.uuid == targetUUID }),
           !matched.isMain {
            return matched
        }
        // Default to non-Main secondary display so hotkeys never accidentally disconnect the Main Display
        return list.first(where: { !$0.isMain }) ?? list.first(where: { !$0.isBuiltin }) ?? list.first
    }

    // MARK: - Resolution & Refresh Rate Management (Full CGS Hardware 2x HiDPI Unlock — Zero Virtual Displays!)

    func enumerateHardwareModes(for displayID: CGDirectDisplayID) -> [DisplayModeOption] {
        var curModeNum: Int32 = -1
        _ = CGSGetCurrentDisplayMode(displayID, &curModeNum)

        var nModes: Int32 = 0
        if CGSGetNumberOfDisplayModes(displayID, &nModes) == .success, nModes > 0 {
            var parsedList: [CGSDisplayModeParser.ParsedMode] = []
            parsedList.reserveCapacity(Int(nModes))
            var buf = [UInt32](repeating: 0, count: 64)
            for idx in 0..<nModes {
                for k in 0..<64 { buf[k] = 0 }
                if CGSGetDisplayModeDescriptionOfLength(displayID, idx, &buf, 256) == .success,
                   let pm = CGSDisplayModeParser.parse(words: buf) {
                    parsedList.append(pm)
                }
            }
            if !parsedList.isEmpty {
                // Derive native aspect ratio from kDisplayModeNativeFlag (0x02000000) / kDisplayModeDefaultFlag (0x4)
                // LoDPI modes first so 16:10 / 21:9 panels exposing 16:9 4K TV compatibility timings aren't misclassified!
                let nativeLo = parsedList.filter { ($0.ioFlags & 0x0200_0000) != 0 && !$0.isHiDPI }
                let defaultLo = parsedList.filter { ($0.ioFlags & 0x4) != 0 && !$0.isHiDPI }
                let refMode = nativeLo.max { ($0.pixelWidth * $0.pixelHeight) < ($1.pixelWidth * $1.pixelHeight) }
                    ?? defaultLo.max { ($0.pixelWidth * $0.pixelHeight) < ($1.pixelWidth * $1.pixelHeight) }
                    ?? parsedList.max { ($0.pixelWidth * $0.pixelHeight) < ($1.pixelWidth * $1.pixelHeight) }
                let refAspect = (refMode != nil && refMode!.height > 0)
                    ? (Double(refMode!.width) / Double(refMode!.height))
                    : (16.0 / 9.0)
                let nativeLongEdge = refMode.map { max($0.pixelWidth, $0.pixelHeight) } ?? 0
                let hasModernHz = parsedList.contains { $0.refreshRate >= 59.0 }
                return parsedList.map { pm in
                    let isSafe = (pm.ioFlags & 0x2) != 0
                    let is8KGhostOn4K = (nativeLongEdge > 0 && nativeLongEdge <= 4096 && max(pm.pixelWidth, pm.pixelHeight) >= 7680)
                    let is56HzLegacy = (hasModernHz && Int(pm.refreshRate.rounded()) == 56)
                    return DisplayModeOption(
                        cgsModeNumber: pm.modeNumber,
                        cgMode: nil,
                        width: pm.width,
                        height: pm.height,
                        pixelWidth: pm.pixelWidth,
                        pixelHeight: pm.pixelHeight,
                        refreshRate: pm.refreshRate,
                        depth: pm.depth,
                        isHiDPI: pm.isHiDPI,
                        isNativeAspect: CGSDisplayModeParser.matchesAspectRatio(width: pm.width, height: pm.height, referenceAspect: refAspect),
                        isCurrent: pm.modeNumber == curModeNum,
                        isSafe: isSafe,
                        isSupersampledGhost: is8KGhostOn4K || is56HzLegacy
                    )
                }
            }
        }

        // Fallback to public CoreGraphics mode list if private CGS enumeration is ever unavailable
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let cgModes = ((CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode]) ?? []).filter {
            $0.isUsableForDesktopGUI() && max($0.width, $0.height) >= 1024 && min($0.width, $0.height) >= 576
        }
        let curCG = CGDisplayCopyDisplayMode(displayID)
        let cgNativeLo = cgModes.filter { ($0.ioFlags & 0x0200_0000) != 0 && $0.pixelWidth == $0.width }
        let refCG = cgNativeLo.max { ($0.pixelWidth * $0.pixelHeight) < ($1.pixelWidth * $1.pixelHeight) }
            ?? cgModes.max { ($0.pixelWidth * $0.pixelHeight) < ($1.pixelWidth * $1.pixelHeight) }
        let refAspect = (refCG != nil && refCG!.height > 0)
            ? (Double(refCG!.width) / Double(refCG!.height))
            : (16.0 / 9.0)
        let cgNativeLongEdge = refCG.map { max($0.pixelWidth, $0.pixelHeight) } ?? 0
        let cgHasModernHz = cgModes.contains { $0.refreshRate >= 59.0 }
        return cgModes.map { m in
            let mHi = (m.pixelWidth > m.width) || (m.pixelHeight > m.height)
            let isCur = (curCG != nil && m.ioDisplayModeID == curCG!.ioDisplayModeID)
            let hzVal = m.refreshRate > 0 ? m.refreshRate : 60.0
            let isSafe = (m.ioFlags & 0x2) != 0
            let is8KGhostOn4K = (cgNativeLongEdge > 0 && cgNativeLongEdge <= 4096 && max(m.pixelWidth, m.pixelHeight) >= 7680)
            let is56HzLegacy = (cgHasModernHz && Int(hzVal.rounded()) == 56)
            return DisplayModeOption(
                cgsModeNumber: nil,
                cgMode: m,
                width: m.width,
                height: m.height,
                pixelWidth: m.pixelWidth,
                pixelHeight: m.pixelHeight,
                refreshRate: hzVal,
                depth: 8,
                isHiDPI: mHi,
                isNativeAspect: CGSDisplayModeParser.matchesAspectRatio(width: m.width, height: m.height, referenceAspect: refAspect),
                isCurrent: isCur,
                isSafe: isSafe,
                isSupersampledGhost: is8KGhostOn4K || is56HzLegacy
            )
        }
    }

    func applyDisplayModeOption(_ mode: DisplayModeOption, to displayID: CGDirectDisplayID, uuid: String? = nil) throws {
        var configRef: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&configRef)
        guard beginErr == .success, let cfg = configRef else {
            throw DisplayActionError.configurationFailed(beginErr.rawValue)
        }

        let setErr: CGError
        if let modeNum = mode.cgsModeNumber {
            setErr = CGSConfigureDisplayMode(cfg, displayID, modeNum)
        } else if let cgMode = mode.cgMode {
            setErr = CGConfigureDisplayWithDisplayMode(cfg, displayID, cgMode, nil)
        } else {
            CGCancelDisplayConfiguration(cfg)
            throw DisplayActionError.modeNotFound(mode.shortLabel)
        }

        guard setErr == .success else {
            CGCancelDisplayConfiguration(cfg)
            throw DisplayActionError.configurationFailed(setErr.rawValue)
        }
        let completeErr = CGCompleteDisplayConfiguration(cfg, .permanently)
        guard completeErr == .success else {
            throw DisplayActionError.configurationFailed(completeErr.rawValue)
        }

        if let uuid, var rec = state.knownDisplays[uuid] {
            rec.lastResolution = "\(mode.width)×\(mode.height)"
            state.knownDisplays[uuid] = rec
            saveStateNow()
        }
        scheduleRefreshDisplays(delayMs: 80)
        scheduleReapplyActiveDisplayTunings(for: displayID, delayMs: 260, invalidateBaseline: false)
        scheduleReapplyPreferredColorLinks(for: displayID, delayMs: 420, reason: "mode-change")
    }

    func selectResolution(
        displayID: CGDirectDisplayID,
        width: Int,
        height: Int,
        hiDPIFilter: Bool?,
        preferredHz: Int? = nil,
        strictHz: Bool = false,
        uuid: String? = nil
    ) throws {
        let all = enumerateHardwareModes(for: displayID)
        let dimMatched = all.filter { m in
            guard m.width == width && m.height == height else { return false }
            if let expectedHiDPI = hiDPIFilter {
                return m.isHiDPI == expectedHiDPI
            }
            return true
        }
        let pool: [DisplayModeOption]
        if let targetHz = preferredHz {
            let exactHz = dimMatched.filter { $0.refreshHzInt == targetHz }
            if strictHz {
                pool = exactHz
            } else {
                pool = exactHz.isEmpty ? dimMatched : exactHz
            }
        } else {
            pool = dimMatched
        }

        let sorted = pool.sorted { a, b in
            if a.isSafe != b.isSafe { return a.isSafe && !b.isSafe }
            if a.isSupersampledGhost != b.isSupersampledGhost { return !a.isSupersampledGhost && b.isSupersampledGhost }
            if hiDPIFilter == nil && a.isHiDPI != b.isHiDPI { return a.isHiDPI && !b.isHiDPI }
            if a.refreshHzInt != b.refreshHzInt { return a.refreshHzInt > b.refreshHzInt }
            if a.depth != b.depth { return a.depth > b.depth }
            return a.pixelWidth > b.pixelWidth
        }

        guard let best = sorted.first else {
            let hiSuffix = (hiDPIFilter == true) ? " HiDPI" : ((hiDPIFilter == false) ? " LoDPI" : "")
            let hzSuffix = (strictHz && preferredHz != nil) ? " @\(preferredHz!)Hz" : ""
            throw DisplayActionError.modeNotFound("\(width)×\(height)\(hiSuffix)\(hzSuffix)")
        }
        try applyDisplayModeOption(best, to: displayID, uuid: uuid)
    }

    func setRefreshRate(_ targetHz: Int, for display: ManagedDisplay) throws {
        guard display.currentWidth > 0 && display.currentHeight > 0 else { return }
        try selectResolution(
            displayID: display.displayID,
            width: display.currentWidth,
            height: display.currentHeight,
            hiDPIFilter: display.isHiDPI,
            preferredHz: targetHz,
            strictHz: true,
            uuid: display.uuid
        )
    }

    // MARK: - Live Hardware Output Color Link (HDMI YCbCr Limited -> RGB 10-bit Full Range, Zero Reboot!)

    func enumerateColorLinkModes(
        for displayID: CGDirectDisplayID,
        nativeBitDepth: EDIDNativeBitDepth = .undefined
    ) -> [DisplayColorLinkOption] {
        guard let raw = SkyLightBridge.shared.queryOutputColorLinks(for: displayID) else { return [] }
        var seenKeys: Set<String> = []
        var list: [DisplayColorLinkOption] = []
        for (idx, desc) in raw.modes.enumerated() {
            guard desc.bitDepth >= 6 && desc.bitDepth <= 16 else { continue }
            let isCur = (idx == raw.currentIndex)
            let opt = DisplayColorLinkOption(
                bitDepth: desc.bitDepth,
                range: desc.range,
                eotf: desc.eotf,
                pixelEncoding: desc.pixelEncoding,
                isCurrent: isCur
            )
            if seenKeys.contains(opt.id) {
                if isCur, let prevIdx = list.firstIndex(where: { $0.id == opt.id }) {
                    list[prevIdx] = opt
                }
                continue
            }
            seenKeys.insert(opt.id)
            list.append(opt)
        }
        return ColorLinkModeHelper.sortForDisplay(list, nativeBitDepth: nativeBitDepth)
    }

    func isDitherDisabledPreference(for display: ManagedDisplay) -> Bool? {
        guard !display.isBuiltin else { return nil }
        return state.disableDitherByHardwareKey?[display.hardwareKey]
    }

    @discardableResult
    func setDisableDither(_ disabled: Bool, for display: ManagedDisplay) -> Bool {
        guard !display.isBuiltin else { return false }
        var map = state.disableDitherByHardwareKey ?? [:]
        map[display.hardwareKey] = disabled
        state.disableDitherByHardwareKey = map
        state.disableExternalDither = false
        needsPersistMigratedState = false
        saveStateNow()
        let ok = SkyLightBridge.shared.setExternalDitherDisabled(
            disabled,
            vendor: display.vendor,
            model: display.model,
            serial: display.serial, pipe: display.outputPipe
        )
        refreshLiveDitherStates()
        notifyLightUIUpdate()
        return ok
    }

    var isExternalDitherDisabledPreference: Bool {
        let activeExternals = displays.filter { !$0.isBuiltin && $0.isActive }
        if !activeExternals.isEmpty {
            return activeExternals.allSatisfy { state.disableDitherByHardwareKey?[$0.hardwareKey] == true }
        }
        if let map = state.disableDitherByHardwareKey, !map.isEmpty {
            return map.values.contains(true)
        }
        return state.disableExternalDither ?? false
    }

    @discardableResult
    func setDisableExternalDither(_ disabled: Bool) -> Bool {
        let activeExternals = (displays.isEmpty && !isRefreshing ? refreshDisplays(reloadDisk: false) : displays)
            .filter { !$0.isBuiltin && $0.isActive }
        var map = state.disableDitherByHardwareKey ?? [:]
        var ok = false
        if !activeExternals.isEmpty {
            for ext in activeExternals {
                map[ext.hardwareKey] = disabled
                if SkyLightBridge.shared.setExternalDitherDisabled(
                    disabled,
                    vendor: ext.vendor,
                    model: ext.model,
                    serial: ext.serial, pipe: ext.outputPipe
                ) {
                    ok = true
                }
            }
        } else {
            ok = SkyLightBridge.shared.setExternalDitherDisabled(disabled)
        }
        state.disableDitherByHardwareKey = map
        state.disableExternalDither = false
        needsPersistMigratedState = false
        saveStateNow()
        refreshLiveDitherStates()
        notifyLightUIUpdate()
        return ok
    }

    private func refreshLiveDitherStates() {
        let globalLive = SkyLightBridge.shared.isExternalDitherDisabled()
        let updateBlock = {
            if self.isExternalDitherDisabledLive != globalLive {
                self.isExternalDitherDisabledLive = globalLive
            }
            for idx in self.displays.indices where !self.displays[idx].isBuiltin && self.displays[idx].isActive {
                let d = self.displays[idx]
                let live = SkyLightBridge.shared.isExternalDitherDisabled(
                    vendor: d.vendor,
                    model: d.model,
                    serial: d.serial, pipe: d.outputPipe
                )
                if self.displays[idx].isDitherDisabledLive != live {
                    self.displays[idx].isDitherDisabledLive = live
                }
                self.displays[idx].needsQuickOptimize = self.computeNeedsQuickOptimize(for: self.displays[idx])
            }
        }
        if Thread.isMainThread {
            updateBlock()
        } else {
            DispatchQueue.main.async(execute: updateBlock)
        }
    }

    func reapplyExternalDitherPreferenceIfNeeded() {
        if needsPersistMigratedState {
            needsPersistMigratedState = false
            saveStateNow()
        }
        let activeExternals = (displays.isEmpty && !isRefreshing ? refreshDisplays(reloadDisk: false) : displays)
            .filter { !$0.isBuiltin && $0.isActive }
        let ditherMap = state.disableDitherByHardwareKey ?? [:]

        for ext in activeExternals {
            // Unset hardwareKeys default cleanly to `false` (system default `enableDither=Yes`, protecting native 10-bit panels!)
            let desiredDisabled = ditherMap[ext.hardwareKey] ?? false
            let currentLive = SkyLightBridge.shared.isExternalDitherDisabled(
                vendor: ext.vendor,
                model: ext.model,
                serial: ext.serial, pipe: ext.outputPipe
            )
            if currentLive != desiredDisabled {
                _ = SkyLightBridge.shared.setExternalDitherDisabled(
                    desiredDisabled,
                    vendor: ext.vendor,
                    model: ext.model,
                    serial: ext.serial, pipe: ext.outputPipe
                )
            }
        }
        refreshLiveDitherStates()
    }

    func preferredColorLink(for display: ManagedDisplay) -> PreferredColorLinkPreference? {
        guard !display.isBuiltin else { return nil }
        return state.preferredColorLinksByHardwareKey?[display.hardwareKey]
    }

    func setPreferredColorLink(_ opt: DisplayColorLinkOption?, for display: ManagedDisplay) {
        guard !display.isBuiltin else { return }
        var map = state.preferredColorLinksByHardwareKey ?? [:]
        if let opt {
            map[display.hardwareKey] = PreferredColorLinkPreference(option: opt)
        } else {
            map.removeValue(forKey: display.hardwareKey)
        }
        state.preferredColorLinksByHardwareKey = map
        saveStateNow()
        if let idx = displays.firstIndex(where: { $0.uuid == display.uuid }) {
            displays[idx].needsQuickOptimize = computeNeedsQuickOptimize(for: displays[idx])
        }
        notifyLightUIUpdate()
    }

    func applyColorLinkMode(
        _ opt: DisplayColorLinkOption,
        to displayID: CGDirectDisplayID,
        lockForDisplay: ManagedDisplay? = nil
    ) throws {
        if let disp = lockForDisplay, !disp.isBuiltin {
            var map = state.preferredColorLinksByHardwareKey ?? [:]
            map[disp.hardwareKey] = PreferredColorLinkPreference(option: opt)
            state.preferredColorLinksByHardwareKey = map
            saveStateNow()
        }
        // Clear any prior auto-apply loop guard for this display so a subsequent topology revert within 3s is NEVER skipped!
        lastColorLinkAutoApplyByDisplay.removeValue(forKey: displayID)
        let err = SkyLightBridge.shared.configureOutputColorLink(opt.rawLink, for: displayID)
        guard err == .success else {
            throw DisplayActionError.configurationFailed(err.rawValue)
        }
        scheduleRefreshDisplays(delayMs: 120)
        scheduleReapplyActiveDisplayTunings(for: displayID, delayMs: 300, invalidateBaseline: true)
        reapplyExternalDitherPreferenceIfNeeded()
    }

    @discardableResult
    func forceRGBFullRange(for display: ManagedDisplay) throws -> (option: DisplayColorLinkOption, alreadyActive: Bool) {
        let nativeDepth = display.edidChromaticity?.nativeBitDepth ?? .undefined
        let modes = display.colorLinkModes.isEmpty
            ? enumerateColorLinkModes(for: display.displayID, nativeBitDepth: nativeDepth)
            : display.colorLinkModes
        let active = modes.first(where: \.isCurrent) ?? display.activeColorLink
        let preferHDR = active?.isHDR ?? display.preferHDR
        guard let best = ColorLinkModeHelper.recommendedRGBFull(
            from: modes,
            preferHDR: preferHDR,
            nativeBitDepth: nativeDepth
        ) else {
            throw DisplayActionError.modeNotFound("RGB 全范围输出信号")
        }
        if let cur = active,
           cur.pixelEncoding == best.pixelEncoding,
           cur.range == best.range,
           cur.eotf == best.eotf,
           cur.bitDepth == best.bitDepth {
            setPreferredColorLink(best, for: display)
            reapplyExternalDitherPreferenceIfNeeded()
            return (best, true)
        }
        try applyColorLinkMode(best, to: display.displayID, lockForDisplay: display)
        return (best, false)
    }

    /// Re-enforces user-locked external output color links (e.g. HDMI RGB Full Range) after macOS WindowServer
    /// switches DisplaySet topologies (toggling built-in screen, hotplug, wake, resolution change).
    /// Keyed per display (key 0 = all displays) so targeted calls never cancel wildcard global passes;
    /// loop-guarded only on identical repeated `(targetID, prevActiveID)` after a successful auto-apply.
    func scheduleReapplyPreferredColorLinks(
        for targetDisplayID: CGDirectDisplayID? = nil,
        delayMs: Int = 620,
        reason: String = ""
    ) {
        let prefs = state.preferredColorLinksByHardwareKey ?? [:]
        let hasDitherPrefs = !(state.disableDitherByHardwareKey ?? [:]).isEmpty || (state.disableExternalDither == true)
        guard !prefs.isEmpty || hasDitherPrefs else { return }
        let slotKey: CGDirectDisplayID = targetDisplayID ?? 0
        if slotKey == 0 {
            for items in reapplyColorLinkWorkItemsByKey.values {
                for old in items { old.cancel() }
            }
            reapplyColorLinkWorkItemsByKey.removeAll()
        } else {
            if let olds = reapplyColorLinkWorkItemsByKey[slotKey] {
                for old in olds { old.cancel() }
            }
            reapplyColorLinkWorkItemsByKey[slotKey] = []
        }

        // Two-beat check (e.g. +620ms & +1470ms): fast pass catches immediate WindowServer DisplaySet switches (~520ms),
        // second pass catches slower USB-C/HDMI docks (~900ms), and is a <0.05ms no-op once already satisfied.
        var scheduled: [DispatchWorkItem] = []
        for ms in [delayMs, delayMs + 850] {
            let item = DispatchWorkItem { [weak self] in
                self?.reapplyPreferredColorLinksNow(for: targetDisplayID, reason: "\(reason)+\(ms)ms")
            }
            scheduled.append(item)
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms), execute: item)
        }
        reapplyColorLinkWorkItemsByKey[slotKey] = scheduled
    }

    func reapplyPreferredColorLinksNow(for targetDisplayID: CGDirectDisplayID? = nil, reason: String = "") {
        guard !isMutatingDisplayConfig else { return }
        reapplyExternalDitherPreferenceIfNeeded()
        let prefs = state.preferredColorLinksByHardwareKey ?? [:]
        guard !prefs.isEmpty else { return }

        let activeExternals = refreshDisplays(reloadDisk: false).filter { $0.isActive && !$0.isBuiltin }
        let now = CFAbsoluteTimeGetCurrent()
        var appliedAny = false

        for d in activeExternals {
            if let tid = targetDisplayID, d.displayID != tid { continue }
            guard let pref = prefs[d.hardwareKey] else { continue }
            let nativeDepth = d.edidChromaticity?.nativeBitDepth ?? .undefined
            let liveModes = enumerateColorLinkModes(for: d.displayID, nativeBitDepth: nativeDepth)
            let liveActive = liveModes.first(where: \.isCurrent)
            guard let targetOpt = ColorLinkModeHelper.resolvePreferredLink(
                preference: pref,
                in: liveModes,
                active: liveActive,
                nativeBitDepth: nativeDepth
            ) else {
                continue
            }

            let curActiveID = liveActive?.id ?? ""
            if let prev = lastColorLinkAutoApplyByDisplay[d.displayID],
               (now - prev.timestamp) < 2.5,
               prev.targetID == targetOpt.id,
               prev.prevActiveID == curActiveID {
                // Identical transition already attempted & succeeded within 2.5s without sticking -> break potential loop
                continue
            }

            let err = SkyLightBridge.shared.configureOutputColorLink(targetOpt.rawLink, for: d.displayID)
            if err == .success {
                lastColorLinkAutoApplyByDisplay[d.displayID] = ColorLinkAutoApplyRecord(
                    timestamp: now,
                    targetID: targetOpt.id,
                    prevActiveID: curActiveID
                )
                appliedAny = true
                appendFailsafeLog("COLOR_LINK_LOCK[\(reason)] id=\(d.displayID) \(d.name) \(liveActive?.shortLabel ?? "?") -> \(targetOpt.shortLabel)")
                scheduleReapplyActiveDisplayTunings(for: d.displayID, delayMs: 320, invalidateBaseline: true)
            } else {
                // Do NOT stamp cooldown on transient CGError so the second-beat retry (+850ms) runs cleanly!
                appendFailsafeLog("COLOR_LINK_LOCK_ERR[\(reason)] id=\(d.displayID) err=\(err.rawValue)")
            }
        }

        if appliedAny {
            scheduleRefreshDisplays(delayMs: 140)
        }
    }

    // MARK: - 120fps Zero-Tree-Diff Visual Tuning + Auto LUT Re-Apply Engine

    func scheduleReapplyActiveDisplayTunings(
        for displayID: CGDirectDisplayID? = nil,
        delayMs: Int = 250,
        invalidateBaseline: Bool = false
    ) {
        if invalidateBaseline {
            BrightnessAndColorEngine.shared.invalidateBaseline(for: displayID)
        }
        let slotKey: CGDirectDisplayID = displayID ?? 0
        if slotKey == 0 {
            for item in reapplyLUTWorkItemsByKey.values { item.cancel() }
            reapplyLUTWorkItemsByKey.removeAll()
        } else {
            reapplyLUTWorkItemsByKey[slotKey]?.cancel()
        }
        let item = DispatchWorkItem { [weak self] in
            self?.reapplyLUTWorkItemsByKey.removeValue(forKey: slotKey)
            self?.reapplyActiveDisplayTuningsNow(for: displayID)
        }
        reapplyLUTWorkItemsByKey[slotKey] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: item)
    }

    func reapplyActiveDisplayTuningsNow(for targetDisplayID: CGDirectDisplayID? = nil) {
        let activeList = (displays.isEmpty ? refreshDisplays(reloadDisk: false) : displays).filter(\.isActive)
        var anyCustomLUT = false
        for d in activeList {
            let t = currentTuning(for: d.uuid, fallback: d.tuning)
            let livePreferHDR = d.preferHDR || (!d.isBuiltin && SkyLightBridge.shared.isHDREnabled(d.displayID))
            if livePreferHDR {
                // Under HDR, never apply SDR LUT dimming/contrast/warmth — restore neutral vcgt/identity LUT cleanly!
                if targetDisplayID == nil || d.displayID == targetDisplayID {
                    BrightnessAndColorEngine.shared.applyTuning(
                        t,
                        to: d.displayID,
                        isBuiltin: d.isBuiltin,
                        vendor: d.vendor,
                        model: d.model,
                        serial: d.serial,
                        routeID: d.routeID,
                        lutOnly: true,
                        preferHDR: true
                    )
                }
                continue
            }
            let ddcManaged = d.isBuiltin ? false : (
                AppleSiliconDDC.shared.isDDCConfirmedResponsive(
                    vendor: d.vendor,
                    model: d.model,
                    serial: d.serial,
                    routeID: d.routeID
                ) || AppleSiliconDDC.shared.isDDCProbePendingOrEverResponsive(
                    vendor: d.vendor,
                    model: d.model,
                    serial: d.serial,
                    routeID: d.routeID
                )
            )
            let hasSoftwareDim = !d.isBuiltin && (
                (t.brightnessMode == .software && abs(t.brightness - 1.0) > 0.01)
                || (t.brightnessMode == .combined && (t.brightness < 0.25 || (!ddcManaged && abs(t.brightness - 1.0) > 0.01)))
            )
            let isNonDefault = hasSoftwareDim
                || abs(t.colorTempKelvin - 6500.0) > 35.0
                || abs(t.contrast - 1.0) > 0.01
                || t.inverted
            if isNonDefault {
                anyCustomLUT = true
                if targetDisplayID == nil || d.displayID == targetDisplayID {
                    // Use lutOnly: true so LUT reapplies NEVER overwrite MacBook native auto-brightness or spam DDC I2C!
                    BrightnessAndColorEngine.shared.applyTuning(
                        t,
                        to: d.displayID,
                        isBuiltin: d.isBuiltin,
                        vendor: d.vendor,
                        model: d.model,
                        serial: d.serial,
                        routeID: d.routeID,
                        lutOnly: true,
                        preferHDR: false
                    )
                }
            } else if (targetDisplayID == nil || d.displayID == targetDisplayID),
                      BrightnessAndColorEngine.shared.hasNonNeutralLUT(for: d.displayID) {
                // Explicitly clear any stale non-neutral GPU LUT back to neutral vcgt/identity when display returns to hardware/neutral!
                BrightnessAndColorEngine.shared.applyTuning(
                    t,
                    to: d.displayID,
                    isBuiltin: d.isBuiltin,
                    vendor: d.vendor,
                    model: d.model,
                    serial: d.serial,
                    routeID: d.routeID,
                    lutOnly: true,
                    preferHDR: false
                )
            }
        }
        // If ALL active displays are at 100% neutral, restore native macOS ColorSync tables cleanly!
        if !anyCustomLUT && targetDisplayID == nil {
            CGDisplayRestoreColorSyncSettings()
        }
    }

    func updateVisualTuning(
        for display: ManagedDisplay,
        persistImmediately: Bool = false,
        synchronousDDC: Bool = false,
        userInitiatedColorTemp: Bool = true,
        notifyAmbientSync: Bool = true,
        suppressIntermediateDDC: Bool = false,
        lutOnly: Bool = false,
        mutate: (inout DisplayVisualTuning) -> Void
    ) {
        let sState = sliderState(for: display)
        let prevKelvin = sState.tuning.colorTempKelvin
        let prevBrightness = sState.tuning.brightness
        let prevMode = sState.tuning.brightnessMode
        var tuning = sState.tuning
        mutate(&tuning)

        if userInitiatedColorTemp && abs(tuning.colorTempKelvin - prevKelvin) > 5.0 {
            BrightnessAndColorEngine.shared.noteManualColorTempOverride()
        }
        let changesBrightness = tuning.brightness != prevBrightness || tuning.brightnessMode != prevMode
        if notifyAmbientSync && !display.isBuiltin && changesBrightness {
            AmbientLightSyncEngine.shared.recordManualExternalBrightness(tuning.brightness, for: display)
        }

        if sState.tuning != tuning {
            sState.tuning = tuning
        }

        if var rec = state.knownDisplays[display.uuid] {
            rec.tuning = tuning
            state.knownDisplays[display.uuid] = rec
            if persistImmediately {
                saveStateNow()
            } else {
                scheduleSaveState()
            }
        }

        BrightnessAndColorEngine.shared.applyTuning(
            tuning,
            to: display.displayID,
            isBuiltin: display.isBuiltin,
            vendor: display.vendor,
            model: display.model,
            serial: display.serial,
            routeID: display.routeID,
            synchronousDDC: synchronousDDC,
            suppressIntermediateDDC: suppressIntermediateDDC,
            lutOnly: lutOnly || (!changesBrightness && (userInitiatedColorTemp || notifyAmbientSync)),
            preferHDR: display.preferHDR
        )
    }

    func setBrightnessMode(_ mode: BrightnessControlMode, for display: ManagedDisplay) {
        let prevMode = currentTuning(for: display.uuid, fallback: display.tuning).brightnessMode
        if prevMode != .software && mode == .software && !display.isBuiltin {
            if AppleSiliconDDC.shared.isDDCConfirmedResponsive(
                vendor: display.vendor,
                model: display.model,
                serial: display.serial,
                routeID: display.routeID
            ) {
                // Restore monitor hardware backlight to 100% so GPU LUT doesn't stack on top of dimmed hardware backlight!
                AppleSiliconDDC.shared.writeVCPNormalized(
                    vendor: display.vendor,
                    model: display.model,
                    serial: display.serial,
                    routeID: display.routeID,
                    code: AppleSiliconDDC.vcpBrightness,
                    ratio: 1.0,
                    immediate: true
                )
            }
        }
        updateVisualTuning(for: display, persistImmediately: true, notifyAmbientSync: false) { t in
            t.brightnessMode = mode
            t.brightnessModeExplicitlySet = true
        }
    }

    private func persistDDCFieldOnly(for display: ManagedDisplay, mutate: (inout DisplayVisualTuning) -> Void) {
        let sState = sliderState(for: display)
        var tuning = sState.tuning
        mutate(&tuning)
        if sState.tuning != tuning {
            sState.tuning = tuning
        }
        if var rec = state.knownDisplays[display.uuid] {
            rec.tuning = tuning
            state.knownDisplays[display.uuid] = rec
            scheduleSaveState()
        }
    }

    func setDDCVolume(_ volume: Double, muted: Bool? = nil, for display: ManagedDisplay, synchronous: Bool = false) {
        let clampedVol = max(0, min(100, volume))
        // Update stored DDC fields directly — NEVER invoke applyTuning() which would spam unrelated VCP 0x10 & GPU LUT!
        persistDDCFieldOnly(for: display) { t in
            t.ddcVolume = clampedVol
            if let muted { t.ddcMuted = muted }
        }
        if let muted {
            if synchronous {
                _ = AppleSiliconDDC.shared.writeVCPSync(
                    vendor: display.vendor,
                    model: display.model,
                    serial: display.serial,
                    routeID: display.routeID,
                    code: AppleSiliconDDC.vcpAudioMute,
                    value: muted ? 1 : 2
                )
            } else {
                AppleSiliconDDC.shared.writeVCPAsync(
                    vendor: display.vendor,
                    model: display.model,
                    serial: display.serial,
                    routeID: display.routeID,
                    code: AppleSiliconDDC.vcpAudioMute,
                    value: muted ? 1 : 2,
                    immediate: true
                )
            }
        }
        AppleSiliconDDC.shared.writeVCPNormalized(
            vendor: display.vendor,
            model: display.model,
            serial: display.serial,
            routeID: display.routeID,
            code: AppleSiliconDDC.vcpVolume,
            ratio: clampedVol / 100.0,
            synchronous: synchronous
        )
    }

    /// Reads each external monitor's live OSD backlight (VCP 0x10) and adopts it into the slider when the user changed
    /// brightness with the monitor's own buttons, so the app never snaps back or overwrites the OSD setting.
    /// Completion returns the UUIDs safe for ALS to adjust (successful read and no user change).
    func syncExternalBrightnessFromHardware(onlyUUIDs: Set<String>? = nil, completion: ((Set<String>) -> Void)? = nil) {
        let targets = fastDisplaysSnapshot.filter { d in
            guard !d.isBuiltin, d.isActive, !d.preferHDR else { return false }
            if let only = onlyUUIDs, !only.contains(d.uuid) { return false }
            let t = currentTuning(for: d.uuid, fallback: d.tuning)
            guard t.brightnessMode != .software else { return false }
            return AppleSiliconDDC.shared.isDDCConfirmedResponsive(
                vendor: d.vendor,
                model: d.model,
                serial: d.serial,
                routeID: d.routeID
            )
        }
        guard !targets.isEmpty else {
            completion?([])
            return
        }
        var verified = Set<String>()
        var remaining = targets.count
        for d in targets {
            AppleSiliconDDC.shared.readLiveBrightnessAsync(
                vendor: d.vendor,
                model: d.model,
                serial: d.serial,
                routeID: d.routeID
            ) { [weak self] hw in
                defer {
                    remaining -= 1
                    if remaining == 0 { completion?(verified) }
                }
                guard let self, let hw, self.fastDisplaysSnapshot.contains(where: {
                    $0.uuid == d.uuid && $0.displayID == d.displayID && $0.isActive && !$0.preferHDR
                }) else { return }
                // Skip readings right after our own writes: the monitor may still be applying them.
                let sinceWrite = AppleSiliconDDC.shared.secondsSinceLastBrightnessWrite(
                    vendor: d.vendor,
                    model: d.model,
                    serial: d.serial,
                    routeID: d.routeID
                )
                if sinceWrite < 1.5 { return }
                if onlyUUIDs == nil && AmbientLightSyncEngine.shared.isAnimating(uuid: d.uuid) { return }

                let sState = self.sliderState(for: d)
                guard sState.tuning.brightnessMode != .software else { return }
                let t = BrightnessPolicy.reconcile(sState.tuning, hardware: hw, canPromote: false)
                if t == sState.tuning {
                    verified.insert(d.uuid)
                    return
                }
                sState.tuning = t
                if let idx = self.displays.firstIndex(where: { $0.uuid == d.uuid }) {
                    self.displays[idx].tuning = t
                }
                if var rec = self.state.knownDisplays[d.uuid] {
                    rec.tuning = t
                    self.state.knownDisplays[d.uuid] = rec
                    self.scheduleSaveState()
                }
                self.fastDisplaysSnapshot = self.displays
                AmbientLightSyncEngine.shared.recordManualExternalBrightness(t.brightness, for: d)
                if t.brightnessMode == .combined {
                    self.scheduleReapplyActiveDisplayTunings(for: d.displayID)
                }
                self.notifyLightUIUpdate()
            }
        }
    }

    func setDDCContrast(_ contrast: Double, for display: ManagedDisplay, synchronous: Bool = false) {
        let clamped = max(0, min(100, contrast))
        // Update stored DDC contrast directly — NEVER invoke applyTuning() which would spam unrelated VCP 0x10 & GPU LUT!
        persistDDCFieldOnly(for: display) { t in
            t.ddcContrast = clamped
        }
        AppleSiliconDDC.shared.writeVCPNormalized(
            vendor: display.vendor,
            model: display.model,
            serial: display.serial,
            routeID: display.routeID,
            code: AppleSiliconDDC.vcpContrast,
            ratio: clamped / 100.0,
            synchronous: synchronous
        )
    }

    @discardableResult
    func switchDDCInputRaw(_ code: UInt16, for display: ManagedDisplay, synchronous: Bool = false) -> Bool {
        guard !display.isBuiltin, AppleSiliconDDC.shared.isSupported else { return false }
        let ok: Bool
        if synchronous {
            ok = AppleSiliconDDC.shared.writeVCPSync(
                vendor: display.vendor,
                model: display.model,
                serial: display.serial,
                routeID: display.routeID,
                code: AppleSiliconDDC.vcpInputSource,
                value: code
            )
        } else {
            AppleSiliconDDC.shared.writeVCPAsync(
                vendor: display.vendor,
                model: display.model,
                serial: display.serial,
                routeID: display.routeID,
                code: AppleSiliconDDC.vcpInputSource,
                value: code,
                immediate: true
            )
            ok = true
        }
        if ok {
            AppleSiliconDDC.shared.updateCachedInputSource(
                code,
                vendor: display.vendor,
                model: display.model,
                serial: display.serial,
                routeID: display.routeID
            )
            if let idx = displays.firstIndex(where: { $0.uuid == display.uuid }) {
                if displays[idx].ddcCapabilities != nil {
                    displays[idx].ddcCapabilities?.currentInputSource = code
                }
            }
            notifyLightUIUpdate()
        }
        return ok
    }

    func switchDDCInput(_ source: DDCInputSource, for display: ManagedDisplay, synchronous: Bool = false) {
        _ = switchDDCInputRaw(source.rawValue, for: display, synchronous: synchronous)
    }

    // MARK: - Unified First-Plug Onboarding & One-Click External Display Optimization

    private func computeNeedsQuickOptimize(
        isBuiltin: Bool,
        isActive: Bool,
        hardwareKey: String,
        colorLinkModes: [DisplayColorLinkOption],
        needsEDIDGamutFix: Bool,
        edidChrom: EDIDChromaticity?,
        isDitherDisabledLive: Bool,
        ddcCaps: DDCDisplayCapabilities?,
        tuning: DisplayVisualTuning
    ) -> Bool {
        guard !isBuiltin, isActive else { return false }
        if (state.dismissedOnboardingHardwareKeys ?? []).contains(hardwareKey) {
            return false
        }
        let colorLinkUnlocked = !colorLinkModes.isEmpty
            && state.preferredColorLinksByHardwareKey?[hardwareKey] == nil
        let native10BitWithDitherOff: Bool = {
            guard isDitherDisabledLive, let depth = edidChrom?.nativeBitDepth else { return false }
            if case .native(let bpc) = depth, bpc >= 10 { return true }
            return false
        }()
        let ddcUnpromotedSoftware = (ddcCaps?.isResponsive == true)
            && tuning.brightnessMode == .software
            && tuning.brightnessModeExplicitlySet != true
        return colorLinkUnlocked || needsEDIDGamutFix || native10BitWithDitherOff || ddcUnpromotedSoftware
    }

    private func computeNeedsQuickOptimize(for display: ManagedDisplay) -> Bool {
        let curTuning = currentTuning(for: display.uuid, fallback: display.tuning)
        return computeNeedsQuickOptimize(
            isBuiltin: display.isBuiltin,
            isActive: display.isActive,
            hardwareKey: display.hardwareKey,
            colorLinkModes: display.colorLinkModes,
            needsEDIDGamutFix: display.needsEDIDGamutFix,
            edidChrom: display.edidChromaticity,
            isDitherDisabledLive: display.isDitherDisabledLive,
            ddcCaps: display.ddcCapabilities,
            tuning: curTuning
        )
    }

    func dismissQuickOptimize(for display: ManagedDisplay) {
        guard !display.isBuiltin else { return }
        var dismissed = state.dismissedOnboardingHardwareKeys ?? []
        if !dismissed.contains(display.hardwareKey) {
            dismissed.append(display.hardwareKey)
            state.dismissedOnboardingHardwareKeys = dismissed
            saveStateNow()
        }
        if let idx = displays.firstIndex(where: { $0.uuid == display.uuid }) {
            displays[idx].needsQuickOptimize = false
        }
        notifyLightUIUpdate()
    }

    @discardableResult
    func optimizeExternalDisplay(_ display: ManagedDisplay) throws -> [String] {
        guard !display.isBuiltin else {
            return ["内建视网膜屏已由 Apple 出厂精校，无需外接优化。"]
        }
        var steps: [String] = []
        let nativeDepth = display.edidChromaticity?.nativeBitDepth ?? .undefined

        // 1. Lock EDID-matched RGB Full Range color link
        do {
            let rgbRes = try forceRGBFullRange(for: display)
            let stateText = rgbRes.alreadyActive ? "已就绪并跨拓扑锁定" : "已切换并跨拓扑锁定"
            steps.append("色彩信号（\(nativeDepth.label)）：\(rgbRes.option.shortLabel)（\(stateText)）")
        } catch {
            steps.append("色彩信号：当前通道未暴露可调色彩格式，保持系统默认")
        }

        // 2. Fix EDID True-Gamut ICC if mismatched
        if display.needsEDIDGamutFix {
            let iccRes = try applyEDIDTrueGamutICC(for: display)
            let srgbPct = Int((iccRes.chrom.gamutRatioVsSRGB * 100.0).rounded())
            let p3Pct = Int((iccRes.chrom.gamutRatioVsP3 * 100.0).rounded())
            steps.append("真色域 ICC：已按 EDID 面板原色（\(srgbPct)% sRGB / \(p3Pct)% P3）合成并启用 → \(iccRes.url.lastPathComponent)")
        } else if let ch = display.edidChromaticity {
            let p3Pct = Int((ch.gamutRatioVsP3 * 100.0).rounded())
            steps.append("真色域 ICC：当前 ICC 已与 EDID 面板原色（\(p3Pct)% P3）匹配，无需重写")
        } else {
            steps.append("真色域 ICC：未检测到色域偏移，保持原厂配置")
        }

        // 3. Align per-display GPU temporal dithering to EDID native bit depth
        let isNative10BitOrHigher: Bool = {
            if case .native(let bpc) = nativeDepth, bpc >= 10 { return true }
            return false
        }()
        if isNative10BitOrHigher {
            _ = setDisableDither(false, for: display)
            steps.append("GPU 时域抖动：\(nativeDepth.label)，已恢复系统默认（enableDither=Yes）保护 10-bit 渐变")
        } else {
            let pref = isDitherDisabledPreference(for: display)
            if let explicit = pref {
                _ = setDisableDither(explicit, for: display)
            }
            let liveOff = SkyLightBridge.shared.isExternalDitherDisabled(
                vendor: display.vendor,
                model: display.model,
                serial: display.serial, pipe: display.outputPipe
            )
            steps.append("GPU 时域抖动：\(liveOff ? "已按单屏设置关闭（enableDither=No · 防闪烁）" : "系统默认（enableDither=Yes）")")
        }

        // 4. Prefer hardware backlight when the user has not pinned a mode.
        let ddcCaps: DDCDisplayCapabilities? = {
            if let existing = display.ddcCapabilities { return existing }
            if let cached = AppleSiliconDDC.shared.capabilities(
                vendor: display.vendor,
                model: display.model,
                serial: display.serial,
                routeID: display.routeID
            ) {
                return cached
            }
            // Never block an interactive SwiftUI action for an I2C timeout.
            if NSApp?.isRunning == true {
                AppleSiliconDDC.shared.probeDDCAsyncIfNeeded(vendor: display.vendor, model: display.model,
                    serial: display.serial, routeID: display.routeID)
                return nil
            }
            return AppleSiliconDDC.shared.probeDDCWithTimeout(
                vendor: display.vendor,
                model: display.model,
                serial: display.serial,
                routeID: display.routeID,
                timeoutMs: 2500
            )
        }()
        let curTuning = currentTuning(for: display.uuid, fallback: display.tuning)
        if let caps = ddcCaps, caps.isResponsive {
            if curTuning.brightnessMode == .software && curTuning.brightnessModeExplicitlySet != true {
                let hwBright = max(0.0, min(1.0, caps.lastReadBrightness ?? 0.75))
                updateVisualTuning(
                    for: display,
                    persistImmediately: true,
                    userInitiatedColorTemp: false,
                    notifyAmbientSync: false,
                    suppressIntermediateDDC: true
                ) { t in
                    t.brightnessMode = .hardware
                    t.brightness = hwBright
                }
                steps.append("调光模式：已启用「纯调显示器物理背光」，滑块百分比与显示器菜单亮度一致（当前 \(Int((hwBright * 100).rounded()))%）")
            } else {
                steps.append("调光模式：物理背光直控已就绪（\(curTuning.brightnessMode.label)）")
            }
        } else {
            steps.append("调光模式：\(curTuning.brightnessMode.label)")
        }

        // 5. Reset stuck first-plug ALS offset (e.g. legacy +34% default pin) if unadjusted
        if let off = ambientOffset(forHardwareKey: display.hardwareKey) {
            let looksStuckFirstPlug = (off >= 0.25 && curTuning.brightness >= 0.98)
                || (abs(off) >= 0.28 && curTuning.brightnessModeExplicitlySet != true)
            if looksStuckFirstPlug {
                resetAmbientOffset(for: display)
                let sign = off >= 0 ? "+" : ""
                steps.append("环境光偏移：已重置首次接入偏高偏移（\(sign)\(Int((off * 100).rounded()))% → 0%）")
            } else {
                let sign = off >= 0 ? "+" : ""
                steps.append("环境光偏移：保持 \(sign)\(Int((off * 100).rounded()))%")
            }
        } else {
            resetAmbientOffset(for: display)
            steps.append("环境光偏移：已设为 0%（自动匹配当前室内光线）")
        }

        if let warn = ddcCaps?.hardwareColorPresetWarning {
            steps.append("硬件色温提示：\(warn)")
        }

        // Mark onboarding dismissed for this hardwareKey
        dismissQuickOptimize(for: display)
        _ = refreshDisplays(reloadDisk: false)
        notifyLightUIUpdate()
        return steps
    }

    func setICCProfile(url: URL?, for display: ManagedDisplay) {
        _ = ColorProfileManager.shared.setProfile(url: url, for: display.displayID)
        scheduleRefreshDisplays(delayMs: 120)
        scheduleReapplyActiveDisplayTunings(for: display.displayID, delayMs: 280, invalidateBaseline: true)
    }

    @discardableResult
    func applyEDIDTrueGamutICC(for display: ManagedDisplay) throws -> (url: URL, chrom: EDIDChromaticity) {
        guard !display.isBuiltin else {
            throw DisplayActionError.modeNotFound("内建视网膜屏已出厂 P3 精校")
        }
        let chrom: EDIDChromaticity? = display.edidChromaticity
            ?? AppleSiliconDDC.shared.readCachedRawEDID(vendor: display.vendor, model: display.model, serial: display.serial, routeID: display.routeID)
                .flatMap { EDIDICCProfileBuilder.extractChromaticity(from: $0) }
        guard let validChrom = chrom else {
            throw DisplayActionError.modeNotFound("未读取到外接屏 EDID 面板原色坐标")
        }
        guard let url = ColorProfileManager.shared.installAndApplyEDIDTrueGamutProfile(
            for: display.displayID,
            displayName: display.name,
            hardwareKey: display.hardwareKey,
            chrom: validChrom
        ) else {
            throw DisplayActionError.configurationFailed(-1)
        }
        scheduleRefreshDisplays(delayMs: 120)
        scheduleReapplyActiveDisplayTunings(for: display.displayID, delayMs: 280, invalidateBaseline: true)
        return (url, validChrom)
    }

    func resetDisplayVisuals(for display: ManagedDisplay) {
        updateVisualTuning(for: display, persistImmediately: true) { t in
            t.brightness = 1.0
            t.colorTempKelvin = 6500.0
            t.contrast = 1.0
            t.inverted = false
        }
    }

    func toggleGrayscale() -> Bool {
        let next = !BrightnessAndColorEngine.shared.isGrayscaleEnabled
        BrightnessAndColorEngine.shared.isGrayscaleEnabled = next
        isGrayscale = next
        return next
    }

    /// Keeps any locked external color-link preference synchronized with an HDR on/off transition:
    /// recomputes EDID-appropriate bitDepth for RGB Full locks (e.g. 10-bit HDR10 -> 8-bit SDR on 8-bit/EDID 1.3 panels!).
    private func syncPreferredColorLinkForHDRChange(_ enabled: Bool, for display: ManagedDisplay) {
        guard !display.isBuiltin,
              var pref = state.preferredColorLinksByHardwareKey?[display.hardwareKey] else { return }
        let nativeDepth = display.edidChromaticity?.nativeBitDepth ?? .undefined
        let modes = display.colorLinkModes.isEmpty
            ? enumerateColorLinkModes(for: display.displayID, nativeBitDepth: nativeDepth)
            : display.colorLinkModes

        if pref.isRGBFull,
           let recommended = ColorLinkModeHelper.recommendedRGBFull(
               from: modes,
               preferHDR: enabled,
               nativeBitDepth: nativeDepth
           ) {
            pref = PreferredColorLinkPreference(option: recommended)
        } else if enabled {
            let hdrModes = modes.filter(\.isHDR)
            let bestHDR = hdrModes.first(where: { $0.pixelEncoding == pref.pixelEncoding && $0.range == pref.range }) ?? hdrModes.first
            pref.eotf = bestHDR?.eotf ?? 2
            if let hdrBits = bestHDR?.bitDepth, pref.bitDepth < hdrBits {
                pref.bitDepth = hdrBits
            }
        } else {
            pref.eotf = 0
        }
        state.preferredColorLinksByHardwareKey?[display.hardwareKey] = pref
        lastColorLinkAutoApplyByDisplay.removeValue(forKey: display.displayID)
        saveStateNow()
    }

    func setHDR(_ enabled: Bool, for display: ManagedDisplay) {
        let applied = SkyLightBridge.shared.setHDR(enabled, for: display.displayID)
        if applied {
            syncPreferredColorLinkForHDRChange(enabled, for: display)
        }
        scheduleRefreshDisplays(delayMs: 220)
        scheduleReapplyActiveDisplayTunings(for: display.displayID, delayMs: 360, invalidateBaseline: true)
        scheduleReapplyPreferredColorLinks(for: display.displayID, delayMs: 560, reason: "hdr-toggle")
    }

    func setOrientation(_ degrees: Int, for display: ManagedDisplay) {
        _ = SkyLightBridge.shared.setOrientation(degrees, for: display.displayID)
        scheduleRefreshDisplays(delayMs: 250)
    }

    func setAsMainDisplay(_ target: ManagedDisplay) throws {
        let activeList = refreshDisplays(reloadDisk: false).filter { $0.isActive && $0.mirroredMasterID == nil }
        let targetOrigin = target.bounds.origin
        guard targetOrigin != .zero else { return }

        var configRef: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&configRef)
        guard beginErr == .success, let cfg = configRef else {
            throw DisplayActionError.configurationFailed(beginErr.rawValue)
        }

        let dx = Int32(-targetOrigin.x.rounded())
        let dy = Int32(-targetOrigin.y.rounded())

        for d in activeList {
            let newX = (d.uuid == target.uuid) ? 0 : Int32(d.bounds.origin.x.rounded()) + dx
            let newY = (d.uuid == target.uuid) ? 0 : Int32(d.bounds.origin.y.rounded()) + dy
            let err = CGConfigureDisplayOrigin(cfg, d.displayID, newX, newY)
            if err != .success {
                CGCancelDisplayConfiguration(cfg)
                throw DisplayActionError.configurationFailed(err.rawValue)
            }
        }

        let completeErr = CGCompleteDisplayConfiguration(cfg, .permanently)
        guard completeErr == .success else {
            throw DisplayActionError.configurationFailed(completeErr.rawValue)
        }
        scheduleRefreshDisplays(delayMs: 120)
    }

    func setUserMirroring(slaveDisplayID: CGDirectDisplayID, masterDisplayID: CGDirectDisplayID?) throws {
        var configRef: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&configRef)
        guard beginErr == .success, let cfg = configRef else {
            throw DisplayActionError.configurationFailed(beginErr.rawValue)
        }
        let mID = masterDisplayID ?? kCGNullDirectDisplay
        let err = CGConfigureDisplayMirrorOfDisplay(cfg, slaveDisplayID, mID)
        guard err == .success else {
            CGCancelDisplayConfiguration(cfg)
            throw DisplayActionError.configurationFailed(err.rawValue)
        }
        let completeErr = CGCompleteDisplayConfiguration(cfg, .forSession)
        guard completeErr == .success else {
            throw DisplayActionError.configurationFailed(completeErr.rawValue)
        }
        scheduleRefreshDisplays(delayMs: 150)
    }

    // MARK: - Multi-Display Workspace Presets & Zero-Touch Location Auto-Profiles

    var savedPresets: [WorkspacePreset] {
        state.presets ?? []
    }

    var savedLocationProfiles: [LocationAutoProfile] {
        (state.locationProfiles ?? [:]).values.sorted { $0.updatedAt > $1.updatedAt }
    }

    var currentTopologyFingerprint: String {
        let list = displays.isEmpty ? refreshDisplays(reloadDisk: false) : displays
        return TopologyFingerprint.compute(from: list)
    }

    var currentBoundLocationProfile: LocationAutoProfile? {
        // Compute the fingerprint BEFORE touching `state`: on a cold start it may call refreshDisplays(),
        // which can write `state` (pruning / quickTarget) while a read access on `state` is still open,
        // triggering a Swift exclusivity abort.
        let fingerprint = currentTopologyFingerprint
        return state.locationProfiles?[fingerprint]
    }

    var canUndoLocationAutoProfile: Bool {
        lastUndoProfileSnapshot != nil && CFAbsoluteTimeGetCurrent() <= lastUndoExpiresAt
    }

    private func buildPresetItems(from list: [ManagedDisplay]) -> [PresetDisplayItem] {
        return list.map { d -> PresetDisplayItem in
            let liveTuning = currentTuning(for: d.uuid, fallback: d.tuning)
            return PresetDisplayItem(
                uuid: d.uuid,
                name: d.name,
                isBuiltin: d.isBuiltin,
                vendor: d.vendor,
                model: d.model,
                serial: d.serial,
                isEnabled: d.isActive,
                isMain: d.isMain,
                originX: Int32(d.bounds.origin.x.rounded()),
                originY: Int32(d.bounds.origin.y.rounded()),
                width: d.currentWidth,
                height: d.currentHeight,
                refreshHz: d.refreshHz,
                isHiDPI: d.isHiDPI,
                orientation: d.orientation,
                preferHDR: d.preferHDR,
                brightness: liveTuning.brightness,
                brightnessMode: liveTuning.brightnessMode,
                brightnessModeExplicitlySet: liveTuning.brightnessModeExplicitlySet ?? false,
                colorTempKelvin: liveTuning.colorTempKelvin
            )
        }
    }

    private func matchDisplay(for item: PresetDisplayItem, in list: [ManagedDisplay]) -> ManagedDisplay? {
        if let exact = list.first(where: { $0.uuid == item.uuid }) {
            return exact
        }
        if item.isBuiltin == true {
            return list.first(where: \.isBuiltin)
        }
        let matches = list.filter { candidate in
            guard !candidate.isBuiltin, !candidate.isolated else { return false }
            if let v = item.vendor, let m = item.model, v != 0 {
                return candidate.vendor == v && candidate.model == m &&
                    ((item.serial ?? 0) == 0 || candidate.serial == item.serial)
            }
            return candidate.name == item.name
        }
        return matches.count == 1 ? matches[0] : nil
    }

    @discardableResult
    func saveCurrentWorkspacePreset(name: String) -> WorkspacePreset {
        let list = refreshDisplays(reloadDisk: false)
        let preset = WorkspacePreset(
            id: UUID().uuidString,
            name: name,
            createdAt: Date().timeIntervalSince1970,
            items: buildPresetItems(from: list)
        )
        var arr = state.presets ?? []
        if let idx = arr.firstIndex(where: { $0.name == name }) {
            arr[idx] = preset
        } else {
            arr.append(preset)
        }
        state.presets = arr
        saveStateNow()
        notifyLightUIUpdate()
        return preset
    }

    func deletePreset(id: String) {
        state.presets?.removeAll { $0.id == id }
        saveStateNow()
        notifyLightUIUpdate()
    }

    @discardableResult
    func saveCurrentLocationAutoProfile(customName: String? = nil) -> LocationAutoProfile {
        let list = refreshDisplays(reloadDisk: false)
        let fp = TopologyFingerprint.compute(from: list)
        let name: String
        if let custom = customName?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            name = custom
        } else if let existing = state.locationProfiles?[fp]?.name, !existing.isEmpty {
            name = existing
        } else {
            name = TopologyFingerprint.suggestedName(for: list)
        }

        let profile = LocationAutoProfile(
            id: fp,
            name: name,
            updatedAt: Date().timeIntervalSince1970,
            items: buildPresetItems(from: list)
        )
        var map = state.locationProfiles ?? [:]
        map[fp] = profile
        state.locationProfiles = map
        lastEvaluatedFingerprint = fp
        saveStateNow()
        notifyLightUIUpdate()
        return profile
    }

    func deleteLocationAutoProfile(fingerprint: String) {
        state.locationProfiles?.removeValue(forKey: fingerprint)
        saveStateNow()
        notifyLightUIUpdate()
    }

    func setAutoLocationProfilesEnabled(_ enabled: Bool) {
        state.autoLocationProfilesEnabled = enabled
        saveStateNow()
        notifyLightUIUpdate()
    }

    func seedInitialTopologyFingerprint() {
        let list = displays.isEmpty ? refreshDisplays(reloadDisk: false) : displays
        lastEvaluatedFingerprint = TopologyFingerprint.compute(from: list)
    }

    /// Evaluates whether the connected physical monitor set changed to a known Location Auto-Profile.
    /// Returns the applied profile so AppDelegate can present a 3s undoable OSD (`⌃⌥⌘Z`).
    @discardableResult
    func evaluateLocationAutoProfileIfNeeded(reason: String) -> LocationAutoProfile? {
        guard state.autoLocationProfilesEnabled ?? true else { return nil }
        guard !isMutatingDisplayConfig else { return nil }
        guard (CFAbsoluteTimeGetCurrent() - lastFailsafeRescueTimestamp) > 4.0 else { return nil }

        let list = refreshDisplays(reloadDisk: false)
        guard !list.isEmpty else { return nil }
        let fp = TopologyFingerprint.compute(from: list)
        guard fp != lastEvaluatedFingerprint else { return nil }
        lastEvaluatedFingerprint = fp

        guard let profile = state.locationProfiles?[fp] else { return nil }

        // Save pre-switch state for 15-second one-keystroke undo (⌃⌥⌘Z)
        lastUndoProfileSnapshot = WorkspacePreset(
            id: "undo-\(UUID().uuidString)",
            name: "切换前布局",
            createdAt: Date().timeIntervalSince1970,
            items: buildPresetItems(from: list)
        )
        lastUndoExpiresAt = CFAbsoluteTimeGetCurrent() + 15.0

        let preset = WorkspacePreset(
            id: profile.id,
            name: profile.name,
            createdAt: profile.updatedAt,
            items: profile.items
        )
        appendFailsafeLog("AUTO_PROFILE[\(reason)] fp=\(fp) name=\(profile.name)")
        do {
            try applyWorkspacePreset(preset, allowBlockingWait: false, origin: .location)
        } catch {
            lastEvaluatedFingerprint = nil
            lastUndoProfileSnapshot = nil
            return nil
        }
        return profile
    }

    @discardableResult
    func undoLastLocationAutoProfile() -> Bool {
        guard canUndoLocationAutoProfile, let snap = lastUndoProfileSnapshot else { return false }
        lastUndoProfileSnapshot = nil
        lastUndoExpiresAt = 0
        try? applyWorkspacePreset(snap, allowBlockingWait: false)
        return true
    }

    func setAmbientLightFollowEnabled(_ enabled: Bool) {
        state.ambientLightFollowEnabled = enabled
        saveStateNow()
        AmbientLightSyncEngine.shared.configure(enabled: enabled)
        notifyLightUIUpdate()
    }

    func ambientOffset(forHardwareKey key: String) -> Double? {
        state.ambientBrightnessOffsets?[key]
    }

    func setAmbientOffset(_ offset: Double, forHardwareKey key: String) {
        var map = state.ambientBrightnessOffsets ?? [:]
        map[key] = offset
        state.ambientBrightnessOffsets = map
        scheduleSaveState()
    }

    func resetAmbientOffset(for display: ManagedDisplay) {
        guard !display.isBuiltin else { return }
        var map = state.ambientBrightnessOffsets ?? [:]
        map[display.hardwareKey] = 0.0
        state.ambientBrightnessOffsets = map
        saveStateNow()
        if state.ambientLightFollowEnabled ?? true {
            AmbientLightSyncEngine.shared.triggerImmediateSync()
        }
        notifyLightUIUpdate()
    }

    func resetAllAmbientOffsets() {
        var map = state.ambientBrightnessOffsets ?? [:]
        for key in Array(map.keys) {
            map[key] = 0.0
        }
        for d in displays where !d.isBuiltin {
            map[d.hardwareKey] = 0.0
        }
        state.ambientBrightnessOffsets = map
        saveStateNow()
        if state.ambientLightFollowEnabled ?? true {
            AmbientLightSyncEngine.shared.triggerImmediateSync()
        }
        notifyLightUIUpdate()
    }

    private var presetRevision: UInt64 = 0

    func cancelPendingPreset() { presetRevision &+= 1 }

    func applyWorkspacePreset(_ preset: WorkspacePreset, allowBlockingWait: Bool = false,
                              origin: PresetOrigin = .manual, completion: ((Bool) -> Void)? = nil) throws {
        var succeeded = true
        cancelPendingPreset()
        let revision = presetRevision
        func valid(_ list: [ManagedDisplay]) -> Bool {
            revision == presetRevision && (origin == .manual || TopologyFingerprint.compute(from: list) == preset.id)
        }

        func runStage3b(synchronousDDC: Bool) {
            guard revision == presetRevision else { completion?(false); return }
            let current = refreshDisplays(reloadDisk: false)
            guard valid(current) else { completion?(false); return }
            for item in preset.items where item.isEnabled {
                guard let match = self.matchDisplay(for: item, in: current), match.isActive else { succeeded = false; continue }
                let needsModeChange = item.width > 0 && item.height > 0 && (
                    match.currentWidth != item.width
                    || match.currentHeight != item.height
                    || match.isHiDPI != item.isHiDPI
                    || (item.refreshHz != nil && match.refreshHz != item.refreshHz!)
                )
                if needsModeChange {
                    do {
                        try selectResolution(
                            displayID: match.displayID,
                            width: item.width,
                            height: item.height,
                            hiDPIFilter: item.isHiDPI,
                            preferredHz: item.refreshHz ?? match.refreshHz,
                            strictHz: false,
                            uuid: match.uuid
                        )
                    } catch { succeeded = false }
                }
                let previous = currentTuning(for: match.uuid, fallback: match.tuning)
                let next = origin.tuning(for: item, current: previous)
                if origin == .manual || next != previous {
                    updateVisualTuning(
                        for: match, persistImmediately: true, synchronousDDC: synchronousDDC,
                        userInitiatedColorTemp: false, notifyAmbientSync: origin == .manual,
                        lutOnly: origin == .location
                    ) { $0 = next }
                }
            }

            let activeList = refreshDisplays(reloadDisk: false).filter(\.isActive)
            var configRef: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&configRef) == .success, let cfg = configRef {
                var changedOrigin = false
                for item in preset.items where item.isEnabled {
                    if let match = self.matchDisplay(for: item, in: activeList),
                       match.bounds.origin != CGPoint(x: Int(item.originX), y: Int(item.originY)) {
                        if CGConfigureDisplayOrigin(cfg, match.displayID, item.originX, item.originY) == .success {
                            changedOrigin = true
                        } else { succeeded = false }
                    }
                }
                if changedOrigin {
                    if CGCompleteDisplayConfiguration(cfg, .permanently) != .success { succeeded = false }
                } else {
                    CGCancelDisplayConfiguration(cfg)
                }
            }

            reapplyExternalDitherPreferenceIfNeeded()
            scheduleRefreshDisplays(delayMs: 120)
            scheduleReapplyActiveDisplayTunings(delayMs: 280, invalidateBaseline: false)
            scheduleReapplyPreferredColorLinks(delayMs: 560, reason: "preset")
            completion?(succeeded)
        }

        func runStage3(synchronousDDC: Bool) {
            guard revision == presetRevision else { completion?(false); return }
            let current = refreshDisplays(reloadDisk: false)
            guard valid(current) else { completion?(false); return }
            var changedOrientationOrHDR = false
            for item in preset.items where item.isEnabled {
                guard let match = self.matchDisplay(for: item, in: current), match.isActive else { continue }
                if match.canRotate && match.orientation != item.orientation {
                    if SkyLightBridge.shared.setOrientation(item.orientation, for: match.displayID) {
                        changedOrientationOrHDR = true
                    } else { succeeded = false }
                }
                if match.hasHDR && match.preferHDR != item.preferHDR {
                    if SkyLightBridge.shared.setHDR(item.preferHDR, for: match.displayID) {
                        syncPreferredColorLinkForHDRChange(item.preferHDR, for: match)
                        changedOrientationOrHDR = true
                    } else { succeeded = false }
                }
            }

            if changedOrientationOrHDR {
                // Allow WindowServer to flip portrait/landscape mode lists & HDR state before applying resolution + origin!
                if synchronousDDC {
                    usleep(220_000)
                    runStage3b(synchronousDDC: true)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(240)) {
                        runStage3b(synchronousDDC: false)
                    }
                }
            } else {
                runStage3b(synchronousDDC: synchronousDDC)
            }
        }

        func runStage2(sync: Bool) {
            guard revision == presetRevision else { completion?(false); return }
            let attached = refreshDisplays(reloadDisk: false)
            guard valid(attached) else { completion?(false); return }
            let activeNow = attached.filter(\.isActive)
            // Disable non-Main displays first, Main display last, so an async +90ms Main migration never races a sync disable!
            var toDisable: [ManagedDisplay] = []
            for item in preset.items where !item.isEnabled {
                if let match = self.matchDisplay(for: item, in: activeNow),
                   !toDisable.contains(where: { $0.uuid == match.uuid }) {
                    toDisable.append(match)
                }
            }
            toDisable.sort { !$0.isMain && $1.isMain }

            var remainingActive = activeNow.count
            var disabledMainAsync = false
            for match in toDisable {
                guard remainingActive > 1 else { succeeded = false; break }
                if match.isMain && !sync {
                    disabledMainAsync = true
                }
                do {
                    try setDisplay(match, enabled: false, allowBlockingWait: sync, preset: revision) { if !$0 { succeeded = false } }
                    remainingActive -= 1
                } catch { succeeded = false }
            }
            if sync {
                if !toDisable.isEmpty { usleep(200_000) }
                runStage3(synchronousDDC: true)
            } else {
                let delayMs = disabledMainAsync ? 280 : (toDisable.isEmpty ? 20 : 220)
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
                    runStage3(synchronousDDC: false)
                }
            }
        }

        // Stage 1: Enable all displays required by preset
        let current = refreshDisplays(reloadDisk: false)
        guard valid(current) else { throw DisplayActionError.topologyChanged }
        var enabledAny = false
        for item in preset.items where item.isEnabled {
            if let match = self.matchDisplay(for: item, in: current), !match.isActive {
                do {
                    try setDisplay(match, enabled: true, allowBlockingWait: allowBlockingWait, preset: revision) { if !$0 { succeeded = false } }
                    enabledAny = true
                } catch { succeeded = false }
            }
        }

        if allowBlockingWait {
            if enabledAny { usleep(220_000) }
            runStage2(sync: true)
        } else {
            let delayMs = enabledAny ? 320 : 20
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
                runStage2(sync: false)
            }
        }
    }

    // MARK: - Preferences & Quick Target

    func setQuickTarget(uuid: String) {
        state.quickTargetUUID = uuid
        saveStateNow()
        notifyLightUIUpdate()
    }

    func setHotkeyEnabled(_ enabled: Bool) {
        state.hotkeyEnabled = enabled
        saveStateNow()
        notifyLightUIUpdate()
    }

    func setBrightnessHotkeysEnabled(_ enabled: Bool) {
        state.brightnessHotkeysEnabled = enabled
        saveStateNow()
        notifyLightUIUpdate()
    }

    func setNativeBrightnessKeysEnabled(_ enabled: Bool) {
        state.nativeBrightnessKeysEnabled = enabled
        saveStateNow()
        notifyLightUIUpdate()
    }

    func setNativeVolumeKeysEnabled(_ enabled: Bool) {
        state.nativeVolumeKeysEnabled = enabled
        saveStateNow()
        notifyLightUIUpdate()
    }

    func setKeyRoutingMode(_ mode: KeyRoutingTargetMode) {
        state.keyRoutingMode = mode
        saveStateNow()
        notifyLightUIUpdate()
    }

    func setOSDStyle(_ style: OSDStyleMode) {
        state.osdStyle = style
        saveStateNow()
        notifyLightUIUpdate()
    }

    func setAutoCircadianWarmth(_ enabled: Bool) {
        state.autoCircadianWarmth = enabled
        saveStateNow()
        BrightnessAndColorEngine.shared.configureCircadianTimer(enabled: enabled)
        if !enabled {
            for d in displays where d.isActive {
                updateVisualTuning(for: d, persistImmediately: true) { $0.colorTempKelvin = 6500.0 }
            }
        }
        notifyLightUIUpdate()
    }

    func setRestoreOnQuit(_ enabled: Bool) {
        state.restoreOnQuit = enabled
        saveStateNow()
        notifyLightUIUpdate()
    }

    func setWindowRescue(_ enabled: Bool) {
        state.rescueOffscreenWindowsEnabled = enabled
        saveStateNow()
        notifyLightUIUpdate()
    }

    func setSpotlightRefresh(_ enabled: Bool) {
        state.autoRefreshSpotlightEnabled = enabled
        saveStateNow()
        notifyLightUIUpdate()
    }

    func forgetOfflineDisplay(uuid: String) {
        state.knownDisplays[uuid]?.softDisabled = false
        saveStateNow()
        _ = refreshDisplays(reloadDisk: false)
    }

    // MARK: - Soft Disconnect / Reconnect (Session-Safe + Zero Main-Thread usleep in GUI)

    func setDisplay(_ target: ManagedDisplay, enabled: Bool, allowBlockingWait: Bool = false,
                    preset: UInt64? = nil, completion: ((Bool) -> Void)? = nil) throws {
        if preset == nil { cancelPendingPreset() }
        let request = preset ?? presetRevision
        guard request == presetRevision else { throw DisplayActionError.topologyChanged }
        beginMutation()
        var mutationEnded = false
        func finishMutationOnce() {
            if !mutationEnded {
                mutationEnded = true
                self.endMutation()
            }
        }

        if !enabled {
            let activeNow = refreshDisplays(reloadDisk: false).filter(\.isActive)
            if activeNow.count <= 1 && target.isActive {
                finishMutationOnce()
                throw DisplayActionError.lastActiveDisplayProtected
            }
            // Prevent total-blackout lockout: if every remaining active display is BlackOut-curtained, lift BlackOut first!
            let remainingOthers = activeNow.filter { $0.uuid != target.uuid }
            if !remainingOthers.isEmpty && remainingOthers.allSatisfy({ BlackOutController.shared.isBlackedOut($0.displayID) }) {
                for other in remainingOthers {
                    BlackOutController.shared.disableBlackOut(for: other.displayID)
                }
            }

            guard let liveTarget = activeNow.first(where: { $0.uuid == target.uuid && $0.displayID == target.displayID }) else {
                finishMutationOnce()
                throw DisplayActionError.topologyChanged
            }
            WindowLayoutMemory.shared.captureBeforeDisconnect(display: liveTarget)
            BlackOutController.shared.disableBlackOut(for: target.displayID)

            let finishDisable: () throws -> Void = {
                defer { finishMutationOnce() }
                var live = Set(self.fetchRealActiveDisplayIDs())
                // Mirrored followers may be online without belonging to the active master list.
                if CGDisplayMirrorsDisplay(target.displayID) != kCGNullDirectDisplay &&
                    cgDisplayIsTrulyOnline(target.displayID) { live.insert(target.displayID) }
                let closed = SkyLightBridge.shared.isClamshellClosed(forceLiveRead: true)
                let unavailable = Set(live.filter {
                    BlackOutController.shared.isBlackedOut($0) || (closed && cgDisplayIsTrulyBuiltin($0))
                })
                let liveUUID = CGDisplayCreateUUIDFromDisplayID(target.displayID).map {
                    CFUUIDCreateString(nil, $0.takeRetainedValue()) as String
                }
                guard request == self.presetRevision,
                      DisconnectPolicy.permits(target: target.displayID, sameIdentity: liveUUID == target.uuid,
                                               lit: live, unavailable: unavailable) else {
                    self.appendFailsafeLog("DISABLE_ABORT id=\(target.displayID) active=\(live.sorted())")
                    self.scheduleRefreshDisplays()
                    throw DisplayActionError.topologyChanged
                }
                // ALWAYS use .forSession when soft-disconnecting so a crash/SIGKILL/reboot NEVER bricks the MacBook screen black!
                try self.applyEnabledConfiguration(displayID: target.displayID, enabled: false, permanently: false)
                if var rec = self.state.knownDisplays[target.uuid] {
                    rec.softDisabled = true
                    self.state.knownDisplays[target.uuid] = rec
                    self.saveStateNow()
                }
                self.appendFailsafeLog("USER_DISABLE id=\(target.displayID) name=\(target.name) perm=false activeAfter=\(CGDisplayIsActive(target.displayID))")
                _ = self.refreshDisplays(reloadDisk: false)
                self.onDisplaysUpdated?()
                self.scheduleReapplyPreferredColorLinks(delayMs: 520, reason: "disable-display")
                completion?(!cgDisplayIsTrulyActive(target.displayID))
            }

            // Critical Notch Fix: If disconnecting the current Main Display (especially notched MacBook screen),
            // migrate (0,0) Main Display origin to the remaining external monitor FIRST so MenuBarAgent cleanly drops safe-area insets!
            if liveTarget.isMain, let nextMain = activeNow.first(where: { $0.uuid != target.uuid }) {
                try? setAsMainDisplay(nextMain)
                if allowBlockingWait {
                    usleep(90_000)
                    try finishDisable()
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(90)) {
                        do { try finishDisable() } catch { completion?(false) }
                    }
                }
            } else {
                try finishDisable()
            }
            return
        }

        // Enabling a soft-disconnected display:
        var candidates: [CGDirectDisplayID] = []
        func appendCandidate(_ id: CGDirectDisplayID) {
            guard id != 0 else { return }
            if !target.isBuiltin {
                guard !cgDisplayIsTrulyBuiltin(id), !isDummyHeadlessDisplay(id),
                      CGDisplayVendorNumber(id) == target.vendor, CGDisplayModelNumber(id) == target.model,
                      target.serial == 0 || CGDisplaySerialNumber(id) == target.serial else { return }
                let liveUUID = CGDisplayCreateUUIDFromDisplayID(id).map {
                    CFUUIDCreateString(nil, $0.takeRetainedValue()) as String
                }
                if target.isolated && liveUUID != target.uuid { return }
                if cgDisplayIsTrulyActive(id) && liveUUID != target.uuid { return }
            }
            if !candidates.contains(id) {
                candidates.append(id)
            }
        }

        if let onlineID = target.onlineDisplayID { appendCandidate(onlineID) }
        if let cfUUID = CFUUIDCreateFromString(nil, target.uuid as CFString) {
            appendCandidate(CGDisplayGetDisplayIDFromUUID(cfUUID))
        }
        appendCandidate(target.displayID)

        for cgsID in fetchAllCGSDisplayIDs() {
            // Skip already-active displays (especially identical twin external monitors!) so we never hijack an active sibling!
            if cgDisplayIsTrulyActive(cgsID) { continue }
            let v = CGDisplayVendorNumber(cgsID)
            let m = CGDisplayModelNumber(cgsID)
            let b = cgDisplayIsTrulyBuiltin(cgsID)
            let s = CGDisplaySerialNumber(cgsID)
            if v == target.vendor && m == target.model && b == target.isBuiltin
                && (target.serial == 0 || s == 0 || s == target.serial) {
                appendCandidate(cgsID)
            }
        }

        if !target.isBuiltin && candidates.count != 1 {
            finishMutationOnce()
            throw DisplayActionError.topologyChanged
        }

        func finishEnable(wokenID: CGDirectDisplayID, activeConfirmed: Bool) {
            finishMutationOnce()
            if activeConfirmed {
                if target.isBuiltin {
                    noteWakeOrClamshellTransition(duration: 3.0)
                    // Guarantee a soft-reconnected MacBook screen doesn't wake up with a 0% pitch-black hardware backlight
                    let savedB = state.knownDisplays[target.uuid]?.tuning?.brightness ?? 0.65
                    let healthyFallback = savedB >= 0.12 ? savedB : 0.65
                    if let hwB = BrightnessAndColorEngine.shared.readNativeBrightness(for: wokenID), hwB < 0.08 {
                        _ = BrightnessAndColorEngine.shared.writeNativeBrightness(healthyFallback, for: wokenID)
                        sliderStatesByUUID[target.uuid]?.tuning.brightness = healthyFallback
                        state.knownDisplays[target.uuid]?.tuning?.brightness = healthyFallback
                    }
                }
                if var rec = state.knownDisplays[target.uuid] {
                    rec.softDisabled = false
                    state.knownDisplays[target.uuid] = rec
                    saveStateNow()
                }
            }
            AppleSiliconDDC.shared.invalidateCache()
            if activeConfirmed {
                WindowLayoutMemory.shared.restoreAfterReconnect(uuid: target.uuid, newDisplayID: wokenID)
                scheduleReapplyActiveDisplayTunings(for: wokenID, delayMs: 280, invalidateBaseline: true)
            }
            _ = refreshDisplays(reloadDisk: false)
            onDisplaysUpdated?()
            scheduleReapplyPreferredColorLinks(delayMs: 560, reason: "enable-display")
            completion?(activeConfirmed)
        }

        if allowBlockingWait {
            defer { finishMutationOnce() }
            var lastErr: Error?
            var succeeded = false
            var wokenID: CGDirectDisplayID = target.displayID
            for candidateID in candidates {
                do {
                    try applyEnabledConfiguration(displayID: candidateID, enabled: true, permanently: true)
                    usleep(140_000)
                    wokenID = candidateID
                    if fetchActiveDisplayIDs().contains(candidateID) || cgDisplayIsTrulyActive(candidateID) {
                        succeeded = true
                        break
                    }
                    try applyEnabledConfiguration(displayID: candidateID, enabled: true, permanently: false)
                    usleep(140_000)
                    if fetchActiveDisplayIDs().contains(candidateID) || cgDisplayIsTrulyActive(candidateID) {
                        succeeded = true
                        break
                    }
                } catch {
                    lastErr = error
                }
            }
            if !succeeded, let err = lastErr {
                throw err
            }
            finishEnable(wokenID: wokenID, activeConfirmed: succeeded)
            return
        }

        // Async GUI non-blocking wake (zero main-thread usleep!)
        var lastErr: Error?
        var triedIDs: [CGDirectDisplayID] = []
        for candidateID in candidates {
            do {
                try applyEnabledConfiguration(displayID: candidateID, enabled: true, permanently: true)
                triedIDs.append(candidateID)
                if cgDisplayIsTrulyActive(candidateID) {
                    finishEnable(wokenID: candidateID, activeConfirmed: true)
                    return
                }
            } catch {
                lastErr = error
            }
        }

        if triedIDs.isEmpty, let err = lastErr {
            finishMutationOnce()
            throw err
        }

        // Verify asynchronously after 140ms; if still inactive, fall back to .forSession
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(140)) { [weak self] in
            guard let self else { return }
            let activeSet = self.fetchActiveDisplayIDs()
            if let woken = triedIDs.first(where: { activeSet.contains($0) || cgDisplayIsTrulyActive($0) }) {
                finishEnable(wokenID: woken, activeConfirmed: true)
                return
            }
            for cid in triedIDs {
                try? self.applyEnabledConfiguration(displayID: cid, enabled: true, permanently: false)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(140)) { [weak self] in
                guard let self else { return }
                let activeSet2 = self.fetchActiveDisplayIDs()
                let woken = triedIDs.first(where: { activeSet2.contains($0) || cgDisplayIsTrulyActive($0) })
                finishEnable(wokenID: woken ?? target.displayID, activeConfirmed: woken != nil)
            }
        }
    }

    func toggleDisplay(_ target: ManagedDisplay, allowBlockingWait: Bool = false) throws -> Bool {
        let newState = !target.isActive
        try setDisplay(target, enabled: newState, allowBlockingWait: allowBlockingWait)
        return newState
    }

    private func collectTrustedWakeCandidates() -> [CGDirectDisplayID] {
        let cgsSlots = fetchAllCGSDisplayIDs().map { id in
            FailsafeCandidateSlot(
                id: id,
                isBuiltin: cgDisplayIsTrulyBuiltin(id),
                vendor: CGDisplayVendorNumber(id),
                model: CGDisplayModelNumber(id),
                isVirtual: SkyLightBridge.shared.isVirtualOrAirPlayDisplay(id)
            )
        }

        var knownBuiltinIDs: [CGDirectDisplayID] = []
        var knownSoftDisabledIDs: [CGDirectDisplayID] = []
        for (uuid, rec) in state.knownDisplays {
            var uuidMapped: CGDirectDisplayID = 0
            if let cfUUID = CFUUIDCreateFromString(nil, uuid as CFString) {
                uuidMapped = CGDisplayGetDisplayIDFromUUID(cfUUID)
            }
            if rec.isBuiltin {
                if uuidMapped != 0 { knownBuiltinIDs.append(uuidMapped) }
                if rec.lastDisplayID != 0 { knownBuiltinIDs.append(rec.lastDisplayID) }
            } else if rec.softDisabled {
                if uuidMapped != 0 { knownSoftDisabledIDs.append(uuidMapped) }
                if rec.lastDisplayID != 0 { knownSoftDisabledIDs.append(rec.lastDisplayID) }
            }
        }

        let onlineIDs = fetchOnlineDisplayIDs().filter { !isDummyHeadlessDisplay($0) }
        return FailsafeCandidateResolver.resolveWakeCandidates(
            cgsSlots: cgsSlots,
            knownBuiltinIDs: knownBuiltinIDs,
            knownSoftDisabledIDs: knownSoftDisabledIDs,
            onlineIDs: onlineIDs,
            hasEmbeddedPanel: SkyLightBridge.shared.hasEmbeddedInternalDisplay()
        )
    }

    func restoreAllDisplays(resetVisualLUT: Bool = true, reason: String = "manual", allowBlockingWait: Bool = false,
                            completion: ((Int) -> Void)? = nil) -> Int {
        beginMutation()
        var mutationEnded = false
        func finishMutationOnce() {
            if !mutationEnded {
                mutationEnded = true
                self.endMutation()
            }
        }

        cancelPendingPreset()
        let initialRealActive = Set(fetchRealActiveDisplayIDs())
        let wasZeroRealLit = initialRealActive.isEmpty
        let blackedOutBeforeCount = initialRealActive.filter { BlackOutController.shared.isBlackedOut($0) }.count

        BlackOutController.shared.disableAll()
        SkyLightBridge.shared.declareDisplayWakeActivity()

        let candidates = collectTrustedWakeCandidates()
        appendFailsafeLog("WAKE_START[\(reason)] candidates=\(candidates) wasZeroLit=\(wasZeroRealLit)")

        func finalizeRestore(triggeredAsync: Bool) -> Int {
            finishMutationOnce()
            let allCands = collectTrustedWakeCandidates()
            let activeAfterList = fetchRealActiveDisplayIDs().sorted()
            let activeAfter = Set(activeAfterList)
            let newlyWokenCount = activeAfter.subtracting(initialRealActive).count + blackedOutBeforeCount

            // Guarantee built-in backlight isn't stuck near 0% black after waking (respecting user's saved brightness)
            for cid in allCands where (cgDisplayIsTrulyBuiltin(cid) || cid == 1) && cgDisplayIsTrulyActive(cid) {
                if let hwB = BrightnessAndColorEngine.shared.readNativeBrightness(for: cid), hwB < 0.12 {
                    let savedBuiltin = state.knownDisplays.values.first(where: \.isBuiltin)?.tuning?.brightness ?? 0.65
                    let healthy = savedBuiltin >= 0.12 ? savedBuiltin : 0.65
                    _ = BrightnessAndColorEngine.shared.writeNativeBrightness(healthy, for: cid)
                    for (k, rec) in state.knownDisplays where rec.isBuiltin {
                        state.knownDisplays[k]?.tuning?.brightness = healthy
                        sliderStatesByUUID[k]?.tuning.brightness = healthy
                    }
                }
            }

            // CRITICAL: ONLY clear softDisabled=false for displays that are ACTUALLY confirmed active!
            for (key, rec) in state.knownDisplays {
                var resolvedID = rec.lastDisplayID
                if let cfUUID = CFUUIDCreateFromString(nil, key as CFString) {
                    let mapped = CGDisplayGetDisplayIDFromUUID(cfUUID)
                    if mapped != 0 { resolvedID = mapped }
                }
                let isNowActive = activeAfter.contains(resolvedID) || (rec.isBuiltin && activeAfter.contains(where: { cgDisplayIsTrulyBuiltin($0) }))
                if isNowActive {
                    state.knownDisplays[key]?.softDisabled = false
                    if let b = state.knownDisplays[key]?.tuning?.brightness, b < 0.08 {
                        state.knownDisplays[key]?.tuning?.brightness = 0.65
                        sliderStatesByUUID[key]?.tuning.brightness = 0.65
                    }
                }
                // When resetVisualLUT is requested interactively (not on app quit), reset stored LUT tuning to neutral
                // so sliders match the restored screen AND subsequent cg-reconfig LUT reapply won't undo the reset!
                if resetVisualLUT && reason != "quit" {
                    var t = sliderStatesByUUID[key]?.tuning ?? rec.tuning ?? DisplayVisualTuning()
                    t.colorTempKelvin = 6500.0
                    t.contrast = 1.0
                    t.inverted = false
                    if rec.isBuiltin {
                        if isNowActive, let hwB = BrightnessAndColorEngine.shared.readNativeBrightness(for: resolvedID) {
                            t.brightness = max(0.0, min(1.0, hwB))
                        }
                    } else if t.brightnessMode != .hardware {
                        t.brightness = 1.0
                        state.ambientBrightnessOffsets?.removeValue(forKey: rec.hardwareKey)
                    }
                    state.knownDisplays[key]?.tuning = t
                    if let sState = sliderStatesByUUID[key] {
                        sState.tuning = t
                    }
                }
            }
            saveStateNow()
            if resetVisualLUT {
                BrightnessAndColorEngine.shared.resetAllColorTables()
            } else {
                scheduleReapplyActiveDisplayTunings(delayMs: 260, invalidateBaseline: true)
            }
            if reason != "quit" {
                reapplyExternalDitherPreferenceIfNeeded()
                if newlyWokenCount > 0 {
                    AppleSiliconDDC.shared.invalidateCache()
                    scheduleReapplyPreferredColorLinks(delayMs: 560, reason: "restore-\(reason)")
                }
            }
            _ = refreshDisplays(reloadDisk: false)
            onDisplaysUpdated?()

            if wasZeroRealLit && !activeAfterList.isEmpty {
                lastFailsafeRescueTimestamp = CFAbsoluteTimeGetCurrent()
                appendFailsafeLog("WAKE_SUCCESS[\(reason)] afterRealActive=\(activeAfterList) newlyWoken=\(newlyWokenCount)")
                if triggeredAsync {
                    onFailsafeRescued?()
                }
            }
            completion?(newlyWokenCount)
            return newlyWokenCount
        }

        // CRITICAL FIX: When `CGSConfigureDisplayEnabled(cfg, 1, false)` soft-disables ID=1, WindowServer inserts a
        // synthetic `"hotplug out"` event for ID=1, causing `CGDisplayIsActive(1)` to return `-1` (NOT `0`!).
        // Always check `!cgDisplayIsTrulyActive($0)` (`CGDisplayIsActive != 1`), and when `wasZeroRealLit == true`,
        // unconditionally send `CGSConfigureDisplayEnabled(cfg, cid, true)` to insert `"hotplug in"` into WindowServer!
        let inactiveCandidates = wasZeroRealLit ? candidates : candidates.filter { !cgDisplayIsTrulyActive($0) }
        for cid in inactiveCandidates {
            do {
                try applyEnabledConfiguration(displayID: cid, enabled: true, permanently: true)
                let actPerm = CGDisplayIsActive(cid)
                appendFailsafeLog("WAKE[\(reason)] id=\(cid) perm=true err=0 -> active=\(actPerm) online=\(CGDisplayIsOnline(cid))")
            } catch {
                appendFailsafeLog("WAKE[\(reason)] id=\(cid) perm=true FAILED: \(error.localizedDescription)")
            }
            if !cgDisplayIsTrulyActive(cid) {
                do {
                    try applyEnabledConfiguration(displayID: cid, enabled: true, permanently: false)
                    let actSession = CGDisplayIsActive(cid)
                    appendFailsafeLog("WAKE[\(reason)] id=\(cid) perm=false err=0 -> active=\(actSession) online=\(CGDisplayIsOnline(cid))")
                } catch {
                    appendFailsafeLog("WAKE[\(reason)] id=\(cid) perm=false FAILED: \(error.localizedDescription)")
                }
            }
        }

        if allowBlockingWait {
            if fetchRealActiveDisplayIDs().isEmpty {
                usleep(180_000)
            }
            if fetchRealActiveDisplayIDs().isEmpty {
                SkyLightBridge.shared.declareDisplayWakeActivity()
                SkyLightBridge.shared.redetectDisplays()
                for cid in collectTrustedWakeCandidates() where !cgDisplayIsTrulyActive(cid) {
                    try? applyEnabledConfiguration(displayID: cid, enabled: true, permanently: true)
                    try? applyEnabledConfiguration(displayID: cid, enabled: true, permanently: false)
                }
                usleep(180_000)
            }
            return finalizeRestore(triggeredAsync: false)
        }

        if !fetchRealActiveDisplayIDs().isEmpty && candidates.allSatisfy({ cgDisplayIsTrulyActive($0) }) {
            return finalizeRestore(triggeredAsync: false)
        }

        // Non-blocking GUI verification + second-wave retry at +180ms & +420ms (zero main-thread usleep!)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(180)) { [weak self] in
            guard let self else { return }
            let realNow = self.fetchRealActiveDisplayIDs()
            let freshCandidates = self.collectTrustedWakeCandidates()
            let pending = freshCandidates.filter { !cgDisplayIsTrulyActive($0) }
            if !realNow.isEmpty && pending.isEmpty {
                _ = finalizeRestore(triggeredAsync: true)
                return
            }

            SkyLightBridge.shared.declareDisplayWakeActivity()
            SkyLightBridge.shared.redetectDisplays()
            for cid in pending {
                do {
                    try self.applyEnabledConfiguration(displayID: cid, enabled: true, permanently: true)
                    let actRetry = CGDisplayIsActive(cid)
                    self.appendFailsafeLog("WAKE_RETRY[\(reason)] id=\(cid) perm=true err=0 -> active=\(actRetry)")
                } catch {
                    self.appendFailsafeLog("WAKE_RETRY[\(reason)] id=\(cid) perm=true FAILED: \(error.localizedDescription)")
                }
                if !cgDisplayIsTrulyActive(cid) {
                    try? self.applyEnabledConfiguration(displayID: cid, enabled: true, permanently: false)
                }
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(240)) { [weak self] in
                guard self != nil else { return }
                _ = finalizeRestore(triggeredAsync: true)
            }
        }
        return Set(fetchRealActiveDisplayIDs()).subtracting(initialRealActive).count + blackedOutBeforeCount
    }

    private func applyEnabledConfiguration(displayID: CGDirectDisplayID, enabled: Bool, permanently: Bool = true) throws {
        var configRef: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&configRef)
        guard beginErr == .success, let cfg = configRef else {
            throw DisplayActionError.configurationFailed(beginErr.rawValue)
        }
        let setErr = CGSConfigureDisplayEnabled(cfg, displayID, enabled)
        guard setErr == .success else {
            CGCancelDisplayConfiguration(cfg)
            throw DisplayActionError.configurationFailed(setErr.rawValue)
        }
        let option: CGConfigureOption = permanently ? .permanently : .forSession
        let completeErr = CGCompleteDisplayConfiguration(cfg, option)
        guard completeErr == .success else {
            throw DisplayActionError.configurationFailed(completeErr.rawValue)
        }
    }

    func moveDisplayOrigin(_ target: ManagedDisplay, to proposedOrigin: CGPoint) throws {
        let activeList = refreshDisplays(reloadDisk: false).filter { $0.isActive && $0.mirroredMasterID == nil }
        guard activeList.count > 1 else { return }

        let othersBounds = activeList.filter { $0.uuid != target.uuid }.map(\.bounds)
        let snapped = DisplaySnapEngine.snap(
            movingSize: target.bounds.size,
            proposedOrigin: proposedOrigin,
            others: othersBounds
        )
        let snappedX = snapped.origin.x
        let snappedY = snapped.origin.y

        var configRef: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&configRef)
        guard beginErr == .success, let cfg = configRef else {
            throw DisplayActionError.configurationFailed(beginErr.rawValue)
        }

        // If moving the Main display, shift all OTHER displays inversely so Main stays at (0,0)
        if target.isMain {
            let dx = Int32((target.bounds.origin.x - snappedX).rounded())
            let dy = Int32((target.bounds.origin.y - snappedY).rounded())
            for other in activeList where other.uuid != target.uuid {
                let nx = Int32(other.bounds.origin.x.rounded()) + dx
                let ny = Int32(other.bounds.origin.y.rounded()) + dy
                _ = CGConfigureDisplayOrigin(cfg, other.displayID, nx, ny)
            }
            _ = CGConfigureDisplayOrigin(cfg, target.displayID, 0, 0)
        } else {
            let err = CGConfigureDisplayOrigin(cfg, target.displayID, Int32(snappedX.rounded()), Int32(snappedY.rounded()))
            if err != .success {
                CGCancelDisplayConfiguration(cfg)
                throw DisplayActionError.configurationFailed(err.rawValue)
            }
        }

        // Persist display arrangement across sessions/reboots (.permanently)
        let completeErr = CGCompleteDisplayConfiguration(cfg, .permanently)
        guard completeErr == .success else {
            throw DisplayActionError.configurationFailed(completeErr.rawValue)
        }
        scheduleRefreshDisplays(delayMs: 120)
    }

    private func focusedWindowDisplay(in active: [ManagedDisplay]) -> ManagedDisplay? {
        if AXIsProcessTrusted() {
            let systemWide = AXUIElementCreateSystemWide()
            var appRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
               let appObj = appRef, CFGetTypeID(appObj) == AXUIElementGetTypeID() {
                let appElem = appObj as! AXUIElement
                AXUIElementSetMessagingTimeout(appElem, 0.20)
                var winRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
                   let winObj = winRef, CFGetTypeID(winObj) == AXUIElementGetTypeID() {
                    let winElem = winObj as! AXUIElement
                    var posRef: CFTypeRef?
                    var sizeRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(winElem, kAXPositionAttribute as CFString, &posRef) == .success,
                       AXUIElementCopyAttributeValue(winElem, kAXSizeAttribute as CFString, &sizeRef) == .success,
                       let pVal = posRef, CFGetTypeID(pVal) == AXValueGetTypeID(),
                       let sVal = sizeRef, CFGetTypeID(sVal) == AXValueGetTypeID() {
                        var pos = CGPoint.zero
                        var size = CGSize.zero
                        if AXValueGetValue(pVal as! AXValue, .cgPoint, &pos),
                           AXValueGetValue(sVal as! AXValue, .cgSize, &size) {
                            let center = CGPoint(x: pos.x + size.width / 2, y: pos.y + size.height / 2)
                            if let matched = active.first(where: { $0.bounds.contains(center) }) {
                                return matched
                            }
                        }
                    }
                }
            }
        }
        if let keyScreen = NSScreen.main,
           let id = keyScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
           let matched = active.first(where: { $0.displayID == id }) {
            return matched
        }
        return nil
    }

    func targetDisplaysForHardwareKey() -> [ManagedDisplay] {
        let list = displays.isEmpty ? refreshDisplays(reloadDisk: false) : displays
        let active = list.filter(\.isActive)
        guard !active.isEmpty else { return [] }

        let mode = state.keyRoutingMode ?? .mouseCursor
        switch mode {
        case .allDisplays:
            return active
        case .focusedWindow:
            if let matched = focusedWindowDisplay(in: active) {
                return [matched]
            }
            if let d = displayUnderMouseOrMain() { return [d] }
            return [active[0]]
        case .mouseCursor:
            if let d = displayUnderMouseOrMain() { return [d] }
            return [active[0]]
        }
    }

    func displayUnderMouseOrMain() -> ManagedDisplay? {
        let list = displays.isEmpty ? refreshDisplays(reloadDisk: false) : displays
        let active = list.filter(\.isActive)
        let mouseLoc = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }),
           let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
           let matched = active.first(where: { $0.displayID == id }) {
            return matched
        }
        return active.first(where: \.isMain) ?? active.first
    }

    func resolveDisplay(matching query: String?, in list: [ManagedDisplay]) throws -> ManagedDisplay {
        guard let raw = query?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            if let quick = quickTargetDisplay(in: list) {
                return quick
            }
            throw DisplayActionError.displayNotFound("默认目标屏幕")
        }

        func unique(_ matches: [ManagedDisplay]) throws -> ManagedDisplay? {
            if matches.count > 1 {
                throw DisplayActionError.ambiguousDisplay(matches.map { String($0.displayID) }.joined(separator: "、"))
            }
            return matches.first
        }
        let lower = raw.lowercased()
        if ["external", "ext", "外接", "外接屏"].contains(lower) {
            if let d = try unique(list.filter { !$0.isBuiltin }) { return d }
        }
        if ["builtin", "internal", "内屏", "内置", "macbook"].contains(lower) {
            if let d = list.first(where: { $0.isBuiltin }) { return d }
        }
        if let numID = UInt32(raw), let d = list.first(where: { $0.displayID == numID }) {
            return d
        }
        if let d = list.first(where: { $0.uuid.caseInsensitiveCompare(raw) == .orderedSame }) {
            return d
        }
        if let d = try unique(list.filter { $0.name.localizedCaseInsensitiveContains(raw) }) {
            return d
        }
        throw DisplayActionError.displayNotFound(raw)
    }
}
