import AppKit
import ApplicationServices
import Carbon
import ColorSync
import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import IOKit.ps
import ServiceManagement
import SwiftUI

extension CLIRunner {
    static func runUnitTests() -> ControlIPCResponse {
        var out: [String] = []
        var failures = 0

        func assertCheck(_ condition: Bool, _ label: String) {
            if condition {
                out.append("  ✅ \(label)")
            } else {
                out.append("  ❌ FAILED: \(label)")
                failures += 1
            }
        }

        out.append("🧪 [Unit Tests] 离线纯逻辑矩阵校验（无副作用）:")

        // 1. FailsafeEvaluator 10-case decision matrix
        assertCheck(
            FailsafeEvaluator.evaluate(FailsafeSnapshot(
                clamshellClosed: false, realActiveIDs: [1, 2], blackedOutIDs: [],
                connectedPhysicalIDs: [1, 2], builtinIDs: [1], hasSoftDisabledExternal: false
            )) == .none,
            "Failsafe[1/10] 正常双屏点亮 -> .none"
        )
        assertCheck(
            FailsafeEvaluator.evaluate(FailsafeSnapshot(
                clamshellClosed: false, realActiveIDs: [1], blackedOutIDs: [],
                connectedPhysicalIDs: [1], builtinIDs: [1], hasSoftDisabledExternal: false
            )) == .none,
            "Failsafe[2/10] 正常单内建屏点亮 -> .none"
        )
        assertCheck(
            FailsafeEvaluator.evaluate(FailsafeSnapshot(
                clamshellClosed: false, realActiveIDs: [2], blackedOutIDs: [],
                connectedPhysicalIDs: [1, 2], builtinIDs: [1], hasSoftDisabledExternal: false
            )) == .none,
            "Failsafe[3/10] 外接屏点亮且内建屏软断开（2 屏在位）-> .none"
        )
        assertCheck(
            FailsafeEvaluator.evaluate(FailsafeSnapshot(
                clamshellClosed: false, realActiveIDs: [], blackedOutIDs: [],
                connectedPhysicalIDs: [1], builtinIDs: [1], hasSoftDisabledExternal: false
            )) == .wakeRequired,
            "Failsafe[4/10] 拔掉外接屏后仅剩已软断的内建屏（0 亮屏）-> .wakeRequired"
        )
        assertCheck(
            FailsafeEvaluator.evaluate(FailsafeSnapshot(
                clamshellClosed: false, realActiveIDs: [], blackedOutIDs: [],
                connectedPhysicalIDs: [], builtinIDs: [], hasSoftDisabledExternal: false
            )) == .wakeRequired,
            "Failsafe[5/10] 开盖但 CGS 瞬态空列表且 0 亮屏 -> .wakeRequired"
        )
        assertCheck(
            FailsafeEvaluator.evaluate(FailsafeSnapshot(
                clamshellClosed: false, realActiveIDs: [1], blackedOutIDs: [1],
                connectedPhysicalIDs: [1], builtinIDs: [1], hasSoftDisabledExternal: false
            )) == .wakeRequired,
            "Failsafe[6/10] 唯一活跃屏被 BlackOut 暗屏幕布遮蔽 -> .wakeRequired"
        )
        assertCheck(
            FailsafeEvaluator.evaluate(FailsafeSnapshot(
                clamshellClosed: true, realActiveIDs: [], blackedOutIDs: [],
                connectedPhysicalIDs: [1], builtinIDs: [1], hasSoftDisabledExternal: false
            )) == .skipClamshell,
            "Failsafe[7/10] 合盖且仅有内建屏在位 -> .skipClamshell"
        )
        assertCheck(
            FailsafeEvaluator.evaluate(FailsafeSnapshot(
                clamshellClosed: true, realActiveIDs: [], blackedOutIDs: [],
                connectedPhysicalIDs: [], builtinIDs: [], hasSoftDisabledExternal: false
            )) == .skipClamshell,
            "Failsafe[8/10] 合盖且 connected=[] 且无已软断外接屏（修复刷盘死循环）-> .skipClamshell"
        )
        assertCheck(
            FailsafeEvaluator.evaluate(FailsafeSnapshot(
                clamshellClosed: true, realActiveIDs: [], blackedOutIDs: [],
                connectedPhysicalIDs: [], builtinIDs: [], hasSoftDisabledExternal: true
            )) == .wakeRequired,
            "Failsafe[9/10] 合盖但存在已软断外接屏（修复空数组误跳过）-> .wakeRequired"
        )
        assertCheck(
            FailsafeEvaluator.evaluate(FailsafeSnapshot(
                clamshellClosed: true, realActiveIDs: [], blackedOutIDs: [],
                connectedPhysicalIDs: [2], builtinIDs: [], hasSoftDisabledExternal: false
            )) == .wakeRequired,
            "Failsafe[10/10] 合盖但外接屏在位未点亮 -> .wakeRequired"
        )

        // 2. DDCPacketCodec protocol, checksum, non-100 maxValue scaling & EDID serial extraction
        func buildReply(src: UInt8 = 0x6E, len: UInt8 = 0x88, op: UInt8 = 0x02, rc: UInt8 = 0x00, vcp: UInt8 = 0x10, maxV: UInt16 = 100, curV: UInt16 = 50, hostXor: UInt8 = 0x50) -> [UInt8] {
            var bytes: [UInt8] = [
                src, len, op, rc, vcp, 0x00,
                UInt8((maxV >> 8) & 0xFF), UInt8(maxV & 0xFF),
                UInt8((curV >> 8) & 0xFF), UInt8(curV & 0xFF),
                0x00, 0x00
            ]
            var chk = hostXor
            for i in 0..<10 { chk ^= bytes[i] }
            bytes[10] = chk
            return bytes
        }

        let valid100 = DDCPacketCodec.decodeVCPReply(buildReply(vcp: 0x10, maxV: 100, curV: 35), expectedCode: 0x10)
        assertCheck(valid100 == DDCVCPReply(code: 0x10, maxValue: 100, currentValue: 35), "DDC[1/8] 标准 0..100 VCP 0x10 正确解码")

        let valid255 = DDCPacketCodec.decodeVCPReply(buildReply(vcp: 0x10, maxV: 255, curV: 128), expectedCode: 0x10)
        assertCheck(valid255?.maxValue == 255 && DDCPacketCodec.scaleToVCP(ratio: 0.5, maxValue: 255) == 128, "DDC[2/8] 非 100 量程 (0..255) 正确缩放")

        let valid6F = DDCPacketCodec.decodeVCPReply(buildReply(vcp: 0x62, maxV: 100, curV: 42, hostXor: 0x6F), expectedCode: 0x62)
        assertCheck(valid6F == DDCVCPReply(code: 0x62, maxValue: 100, currentValue: 42), "DDC[3/8] 兼容 0x6F 固件校验和变体")

        assertCheck(DDCPacketCodec.decodeVCPReply([UInt8](repeating: 0x00, count: 12), expectedCode: 0x10) == nil, "DDC[4/8] 拒绝全 0x00 假阳性回包")
        assertCheck(DDCPacketCodec.decodeVCPReply([UInt8](repeating: 0xFF, count: 12), expectedCode: 0x10) == nil, "DDC[5/8] 拒绝全 0xFF 假阳性回包")

        var badChk = buildReply(vcp: 0x10, maxV: 100, curV: 50)
        badChk[10] ^= 0x01
        assertCheck(DDCPacketCodec.decodeVCPReply(badChk, expectedCode: 0x10) == nil, "DDC[6/8] 拒绝损坏校验和")
        assertCheck(DDCPacketCodec.decodeVCPReply(buildReply(rc: 0x01, vcp: 0x62), expectedCode: 0x62) == nil, "DDC[7/8] 拒绝 Unsupported VCP (result=0x01) 及错码")

        var edidBytes = [UInt8](repeating: 0, count: 16)
        edidBytes[8] = 0x10; edidBytes[9] = 0xAC // vendor 0x10ac (DELL)
        edidBytes[10] = 0xC8; edidBytes[11] = 0xA0 // model 0xa0c8
        edidBytes[12] = 0x78; edidBytes[13] = 0x56; edidBytes[14] = 0x34; edidBytes[15] = 0x12 // serial 0x12345678
        let ident = DDCPacketCodec.extractEDIDIdentity(from: Data(edidBytes))
        assertCheck(ident == EDIDIdentity(vendor: 0x10AC, model: 0xA0C8, serial: 0x1234_5678), "DDC[8/8] EDID vendor/model/32-bit serial 精准提取")

        // 3. Circadian Smooth Ramp
        assertCheck(abs(BrightnessAndColorEngine.circadianTargetKelvin(hour: 14, minute: 0) - 6500.0) < 0.1, "Circadian[1/3] 白天 14:00 = 6500K")
        assertCheck(abs(BrightnessAndColorEngine.circadianTargetKelvin(hour: 18, minute: 45, nightKelvin: 4400.0) - 5450.0) < 1.0, "Circadian[2/3] 黄昏 18:45 平滑过渡 = 5450K")
        assertCheck(abs(BrightnessAndColorEngine.circadianTargetKelvin(hour: 22, minute: 0, nightKelvin: 4400.0) - 4400.0) < 0.1, "Circadian[3/3] 夜间 22:00 = 4400K")

        // 4. BlackOutWindow Esc key focus capability
        let testWin = BlackOutWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        assertCheck(testWin.canBecomeKey == true, "BlackOutWindow.canBecomeKey == true（确保 Esc 唤醒生效）")

        // 5. DisplaySnapEngine Magnetic Edge-Tangency & Zero-Overlap / Zero-Float Tests
        let mainRect = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let extSize = CGSize(width: 1470, height: 956)
        let snapRight = DisplaySnapEngine.snap(movingSize: extSize, proposedOrigin: CGPoint(x: 2200, y: 40), others: [mainRect])
        assertCheck(snapRight.origin == CGPoint(x: 1920, y: 0) && snapRight.snappedSide == .right, "Snap[1/4] 右侧防悬空磁吸 + 顶部对齐 (1920, 0)")

        let snapLeftBottom = DisplaySnapEngine.snap(movingSize: extSize, proposedOrigin: CGPoint(x: -1700, y: 150), others: [mainRect])
        assertCheck(snapLeftBottom.origin == CGPoint(x: -1470, y: 124) && snapLeftBottom.snappedSide == .left, "Snap[2/4] 左侧边相切 + 底部磁吸 (-1470, 124)")

        let snapCenterOverlap = DisplaySnapEngine.snap(movingSize: extSize, proposedOrigin: CGPoint(x: 200, y: 60), others: [mainRect])
        let overlapInter = CGRect(origin: snapCenterOverlap.origin, size: extSize).intersection(mainRect)
        assertCheck(overlapInter.isNull || overlapInter.width <= 1.0 || overlapInter.height <= 1.0, "Snap[3/4] 拖入中心时强制推出杜绝重叠")

        let thirdAnchor = CGRect(x: -1470, y: 124, width: 1470, height: 956)
        let snapThird = DisplaySnapEngine.snap(movingSize: CGSize(width: 1600, height: 900), proposedOrigin: CGPoint(x: -100, y: 120), others: [mainRect, thirdAnchor])
        let inter1 = CGRect(origin: snapThird.origin, size: CGSize(width: 1600, height: 900)).intersection(mainRect)
        let inter2 = CGRect(origin: snapThird.origin, size: CGSize(width: 1600, height: 900)).intersection(thirdAnchor)
        assertCheck((inter1.isNull || inter1.width <= 1.0 || inter1.height <= 1.0) && (inter2.isNull || inter2.width <= 1.0 || inter2.height <= 1.0), "Snap[4/4] 三屏环境下严格零重叠")

        // 6. TopologyFingerprint (Order-Invariant, Resilient to Port UUID Churn)
        let fpHomeA = TopologyFingerprint.compute(descriptors: [
            .init(isBuiltin: true, vendor: 0x0610, model: 0xa062, serial: 0, name: "内建"),
            .init(isBuiltin: false, vendor: 0x61a9, model: 0x300b, serial: 0, name: "Mi Monitor")
        ])
        let fpHomeB = TopologyFingerprint.compute(descriptors: [
            .init(isBuiltin: false, vendor: 0x61a9, model: 0x300b, serial: 0, name: "Mi Monitor"),
            .init(isBuiltin: true, vendor: 0x0610, model: 0xa062, serial: 0, name: "内建")
        ])
        let fpOffice = TopologyFingerprint.compute(descriptors: [
            .init(isBuiltin: true, vendor: 0x0610, model: 0xa062, serial: 0, name: "内建"),
            .init(isBuiltin: false, vendor: 0x10ac, model: 0xa0c8, serial: 0x56341200, name: "DELL E2016H")
        ])
        let fpMobile = TopologyFingerprint.compute(descriptors: [
            .init(isBuiltin: true, vendor: 0x0610, model: 0xa062, serial: 0, name: "内建")
        ])
        assertCheck(fpHomeA == fpHomeB && fpHomeA == "61a9-300b+builtin", "Topology[1/2] 家里 Mi Monitor 指纹顺序无关且稳定")
        assertCheck(fpOffice != fpHomeA && fpMobile == "builtin", "Topology[2/2] 公司 DELL / 家里 Mi / 移动单屏三场景唯一区分")

        // 7. Direct SPU ALS Lux Logarithmic Curve, EMA Anti-Flicker & Half-Ajar Offset Learning
        let b0 = AmbientLightSyncEngine.luxToBaseBrightness(0)
        let b26 = AmbientLightSyncEngine.luxToBaseBrightness(26)
        let b150 = AmbientLightSyncEngine.luxToBaseBrightness(150)
        let b900 = AmbientLightSyncEngine.luxToBaseBrightness(900)
        assertCheck(b0 >= 0.13 && b0 < b26 && b26 < b150 && b150 < b900 && abs(b900 - 1.0) < 0.01, "Ambient[1/4] 韦伯-费希纳对数 Lux 亮度曲线严格单调")

        let ema1 = AmbientLightSyncEngine.emaSmooth(previous: 26.0, sample: 2.0, alpha: 0.28)
        assertCheck(ema1 > 18.0 && ema1 < 22.0, "Ambient[2/4] EMA 平滑滤波抑制手掌瞬间遮挡闪烁")

        let learnedOffset = AmbientLightSyncEngine.computeUpdatedOffset(externalLevel: 0.85, baseLevel: b26)
        let zeroJumpAtSeed = AmbientLightSyncEngine.computeSyncedBrightness(baseLevel: b26, offset: learnedOffset)
        assertCheck(abs(zeroJumpAtSeed - 0.85) < 0.001, "Ambient[3/4] 半掩开盖场景学习偏移量且开启零跳变")

        let darkSynced = AmbientLightSyncEngine.computeSyncedBrightness(baseLevel: b0, offset: learnedOffset)
        let floorSynced = AmbientLightSyncEngine.computeSyncedBrightness(baseLevel: 0.14, offset: -0.50)
        assertCheck(darkSynced < 0.85 && darkSynced > 0.30 && abs(floorSynced - 0.08) < 0.001, "Ambient[4/4] 房间变暗平滑跟暗并保底 8% 防黑屏")

        // 8. Baseline LUT Wake-Fade Poisoning Guard (Rejects 0.120 wake-fade curve!)
        var poisoned = [CGGammaValue](repeating: 0, count: 256)
        var clean = [CGGammaValue](repeating: 0, count: 256)
        for i in 0..<256 {
            poisoned[i] = CGGammaValue(Double(i) / 255.0 * 0.12)
            clean[i] = CGGammaValue(Double(i) / 255.0)
        }
        assertCheck(
            !BrightnessAndColorEngine.isValidBaselineCurve(poisoned, poisoned, poisoned)
            && BrightnessAndColorEngine.isValidBaselineCurve(clean, clean, clean),
            "LUTGuard[1/1] 严拒唤醒渐变 12% 残影曲线污染基线色彩表"
        )

        // 9. Lid-Close / Lid-Reopen Built-in Brightness Sync & Zero-LUT-Stacking Guard
        assertCheck(
            BuiltinBrightnessSyncPolicy.resolveSyncedBrightness(
                previousBrightness: 0.0,
                hardwareBrightness: 1.0,
                clamshellClosed: false,
                displayAsleep: false,
                inWakeSettleWindow: false
            ) == 1.0,
            "BuiltinSync[1/4] 彻底解除 <6% 死锁：即使曾为 0%，拉高系统亮度到 100% 立即同步为 1.0"
        )
        assertCheck(
            BuiltinBrightnessSyncPolicy.resolveSyncedBrightness(
                previousBrightness: 0.85,
                hardwareBrightness: 0.0,
                clamshellClosed: true,
                displayAsleep: false,
                inWakeSettleWindow: false
            ) == 0.85
            && BuiltinBrightnessSyncPolicy.resolveSyncedBrightness(
                previousBrightness: 0.85,
                hardwareBrightness: 0.0,
                clamshellClosed: false,
                displayAsleep: true,
                inWakeSettleWindow: false
            ) == 0.85
            && BuiltinBrightnessSyncPolicy.resolveSyncedBrightness(
                previousBrightness: 0.85,
                hardwareBrightness: 0.0,
                clamshellClosed: false,
                displayAsleep: false,
                inWakeSettleWindow: true
            ) == 0.85,
            "BuiltinSync[2/4] 合盖/熄屏/开盖过渡窗口内严拒系统瞬态 0.0 假读数覆盖"
        )
        assertCheck(
            BuiltinBrightnessSyncPolicy.resolveSyncedBrightness(
                previousBrightness: 0.85,
                hardwareBrightness: 0.0,
                clamshellClosed: false,
                displayAsleep: false,
                inWakeSettleWindow: false,
                zeroConfirmedWhileAwake: false
            ) == 0.85
            && BuiltinBrightnessSyncPolicy.resolveSyncedBrightness(
                previousBrightness: 0.85,
                hardwareBrightness: 0.0,
                clamshellClosed: false,
                displayAsleep: false,
                inWakeSettleWindow: false,
                zeroConfirmedWhileAwake: true
            ) == 0.0,
            "BuiltinSync[3/4] 关盖前单帧 0.0 防抖保护 + 清醒态确认后允许手动调至 0%"
        )
        assertCheck(
            BrightnessAndColorEngine.effectiveSoftwareDimFactor(
                brightness: 0.0,
                isBuiltin: true,
                mode: .software,
                ddcConfirmed: false
            ) == 1.0
            && BrightnessAndColorEngine.effectiveSoftwareDimFactor(
                brightness: 0.03,
                isBuiltin: true,
                mode: .software,
                ddcConfirmed: false
            ) == 1.0,
            "BuiltinSync[4/4] 内建屏全程 100% 纯原生背光（softwareDimFactor 恒为 1.0，杜绝 12% 软件滤镜叠乘）"
        )

        // 10. Headless Cable-Unplug Candidate Resolver (Exact 2026-11-30 failsafe.log Regression Guard!)
        let headlessCGS: [FailsafeCandidateSlot] = [
            FailsafeCandidateSlot(id: 5, isBuiltin: false, vendor: 0x756e6b6e, model: 0x76697274, isVirtual: true),
            FailsafeCandidateSlot(id: 1, isBuiltin: false, vendor: 0, model: 0, isVirtual: false)
        ]
        let resolvedFromKnown = FailsafeCandidateResolver.resolveWakeCandidates(
            cgsSlots: headlessCGS,
            knownBuiltinIDs: [1],
            knownSoftDisabledIDs: [],
            onlineIDs: [5],
            hasEmbeddedPanel: true
        )
        assertCheck(
            resolvedFromKnown == [1],
            "WakeCandidates[1/3] 复现拔线进入 unkn/virt 无头态（ID=1 vendor=0, builtin=0）：精准保留 ID=1 且剔除虚拟屏 ID=5"
        )
        let resolvedWithoutState = FailsafeCandidateResolver.resolveWakeCandidates(
            cgsSlots: [FailsafeCandidateSlot(id: 5, isBuiltin: false, vendor: 0x756e6b6e, model: 0x76697274, isVirtual: true)],
            knownBuiltinIDs: [],
            knownSoftDisabledIDs: [],
            onlineIDs: [5],
            hasEmbeddedPanel: true
        )
        assertCheck(
            resolvedWithoutState == [1],
            "WakeCandidates[2/3] 即使 CGS 与 state 均无 ID=1，凭 IORegistry DCP Embedded 硬件面板兜底唤醒 ID=1"
        )
        // Use deterministic raw return values. Connected hardware and ID assignments belong in doctor.
        assertCheck(!isCGTrue(-1) && !isCGTrue(0) && isCGTrue(1), "CGDisplayBool 仅 1 代表点亮，忽略 0 和 -1")

        // 12. Native CGS 2x HiDPI Hardware Mode Parser, SDK Bitmasks, Portrait Support & Resolution/Hz Decoupling
        var mockCGSWords = [UInt32](repeating: 0, count: 64)
        mockCGSWords[0] = 82               // modeNumber
        mockCGSWords[2] = 2048             // logical width
        mockCGSWords[3] = 1152             // logical height
        mockCGSWords[4] = 8                // 10-bit color depth
        mockCGSWords[9] = 100              // 100 Hz
        mockCGSWords[47] = 100 * 65536     // 16.16 fixed-point Hz
        mockCGSWords[48] = 0x20000B        // valid (0x1) + safe (0x2) + AlwaysShow (0x8) -> MUST BE ACCEPTED!
        mockCGSWords[50] = 4096            // pixelWidth (2x supersampled)
        mockCGSWords[51] = 2304            // pixelHeight
        mockCGSWords[52] = Float(2.0).bitPattern
        let parsedQHDHi = CGSDisplayModeParser.parse(words: mockCGSWords)
        var interlacedWords = mockCGSWords
        interlacedWords[48] = 0x200043     // bit 0x40 = kDisplayModeInterlacedFlag -> must reject!
        var neverShowWords = mockCGSWords
        neverShowWords[48] = 0x200083      // bit 0x80 = kDisplayModeNeverShowFlag -> must reject!
        var stretchedWords = mockCGSWords
        stretchedWords[48] = 0x200803      // bit 0x800 = kDisplayModeStretchedFlag -> must reject!
        var notGfxWords = mockCGSWords
        notGfxWords[48] = 0x201003         // bit 0x1000 = kDisplayModeNotGraphicsQualityFlag -> must reject!
        var portraitWords = mockCGSWords
        portraitWords[2] = 900             // Portrait 90°/270° logical width (<1024)
        portraitWords[3] = 1600            // logical height (>=1024)
        portraitWords[50] = 1800
        portraitWords[51] = 3200
        let parsedPortrait = CGSDisplayModeParser.parse(words: portraitWords)
        assertCheck(
            parsedQHDHi?.width == 2048
            && parsedQHDHi?.pixelWidth == 4096
            && parsedQHDHi?.isHiDPI == true
            && Int(parsedQHDHi?.refreshRate.rounded() ?? 0) == 100
            && CGSDisplayModeParser.parse(words: interlacedWords) == nil
            && CGSDisplayModeParser.parse(words: neverShowWords) == nil
            && CGSDisplayModeParser.parse(words: stretchedWords) == nil
            && CGSDisplayModeParser.parse(words: notGfxWords) == nil,
            "CGSHiDPI[1/6] 原生 CGS 解码：保留 AlwaysShow(0x8)，精准拦截隔行(0x40)/NeverShow(0x80)/拉伸(0x800)/非图形(0x1000)"
        )
        assertCheck(
            parsedPortrait?.width == 900 && parsedPortrait?.height == 1600 && parsedPortrait?.isHiDPI == true,
            "CGSHiDPI[2/6] 竖屏 90°/270° 旋转模式（900×1600 HiDPI）精准放行不丢档"
        )
        assertCheck(
            CGSDisplayModeParser.matchesAspectRatio(width: 2048, height: 1152, referenceAspect: 2560.0 / 1440.0)
            && CGSDisplayModeParser.matchesAspectRatio(width: 1920, height: 1080, referenceAspect: 2560.0 / 1440.0)
            && !CGSDisplayModeParser.matchesAspectRatio(width: 1600, height: 1200, referenceAspect: 2560.0 / 1440.0),
            "CGSHiDPI[3/6] 16:9 原生长宽比智能对齐（滑块保留 1920×1080/2048×1152，自动收纳 4:3 黑边档位）"
        )
        func mockOpt(_ w: Int, _ h: Int, hi: Bool) -> DisplayModeOption {
            DisplayModeOption(
                cgsModeNumber: 1, cgMode: nil, width: w, height: h,
                pixelWidth: hi ? w * 2 : w, pixelHeight: hi ? h * 2 : h,
                refreshRate: 100, depth: 8, isHiDPI: hi, isNativeAspect: true, isCurrent: false
            )
        }
        let golden16x9 = CGSDisplayModeParser.recommendedGoldenHiDPI(
            hiModes: [mockOpt(1280, 720, hi: true), mockOpt(1920, 1080, hi: true), mockOpt(2048, 1152, hi: true), mockOpt(2560, 1440, hi: true)],
            loModes: [mockOpt(2560, 1440, hi: false)]
        )
        let golden16x10 = CGSDisplayModeParser.recommendedGoldenHiDPI(
            hiModes: [mockOpt(1280, 800, hi: true), mockOpt(1920, 1200, hi: true), mockOpt(2048, 1280, hi: true), mockOpt(2560, 1600, hi: true)],
            loModes: [mockOpt(2560, 1600, hi: false)]
        )
        let golden21x9 = CGSDisplayModeParser.recommendedGoldenHiDPI(
            hiModes: [mockOpt(1720, 720, hi: true), mockOpt(2580, 1080, hi: true), mockOpt(2752, 1152, hi: true), mockOpt(3440, 1440, hi: true)],
            loModes: [mockOpt(3440, 1440, hi: false)]
        )
        assertCheck(
            golden16x9?.shortLabel == "2048×1152"
            && golden16x10?.shortLabel == "2048×1280"
            && golden21x9?.shortLabel == "2752×1152",
            "CGSHiDPI[4/6] 任意品牌 2K 屏（16:9 / 16:10 / 21:9 带鱼屏）动态识别黄金 HiDPI 推荐档位（零型号写死）"
        )
        let bucket1920 = [
            DisplayModeOption(cgsModeNumber: 10, cgMode: nil, width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 100, depth: 8, isHiDPI: true, isNativeAspect: true, isCurrent: false),
            DisplayModeOption(cgsModeNumber: 11, cgMode: nil, width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 75, depth: 8, isHiDPI: true, isNativeAspect: true, isCurrent: false),
            DisplayModeOption(cgsModeNumber: 12, cgMode: nil, width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60, depth: 8, isHiDPI: true, isNativeAspect: true, isCurrent: false)
        ]
        let pickedAt60 = CGSDisplayModeParser.pickBestCandidate(in: bucket1920, preferredHz: 60)
        let bucket4k30 = [
            DisplayModeOption(cgsModeNumber: 99, cgMode: nil, width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 30, depth: 8, isHiDPI: false, isNativeAspect: true, isCurrent: false)
        ]
        let picked4k30 = CGSDisplayModeParser.pickBestCandidate(in: bucket4k30, preferredHz: 100)
        assertCheck(
            pickedAt60?.cgsModeNumber == 12 && pickedAt60?.refreshHzInt == 60
            && pickedAt60?.supportedRefreshRates == [100, 75, 60]
            && !(pickedAt60?.resolutionMenuTitle(currentDisplayHz: 60).contains("Hz") ?? true),
            "CGSHiDPI[5/6] 分辨率与刷新率彻底解耦：60Hz 下切分辨率保持 60Hz 且菜单不冗余标注 Hz"
        )
        assertCheck(
            picked4k30?.refreshHzInt == 30
            && (picked4k30?.resolutionMenuTitle(currentDisplayHz: 100).contains("仅 30Hz") ?? false),
            "CGSHiDPI[6/6] 仅支持低刷的特殊分辨率（如 4K@30Hz）自动标注「仅 30Hz」防误触掉帧"
        )

        // 13. Native SkyLight `SLSLinkDescription` EDID-Aware Bit-Depth & HDMI-to-RGB Full Range Selector
        let mockHDMILinks: [DisplayColorLinkOption] = [
            DisplayColorLinkOption(bitDepth: 10, range: 0, eotf: 2, pixelEncoding: 1, isCurrent: false), // YCbCr444 10-bit Limited HDR10
            DisplayColorLinkOption(bitDepth: 12, range: 0, eotf: 2, pixelEncoding: 2, isCurrent: false), // YCbCr422 12-bit Limited HDR10
            DisplayColorLinkOption(bitDepth: 10, range: 1, eotf: 2, pixelEncoding: 0, isCurrent: false), // RGB 10-bit Full HDR10
            DisplayColorLinkOption(bitDepth: 10, range: 0, eotf: 0, pixelEncoding: 1, isCurrent: true),  // YCbCr444 10-bit Limited SDR (macOS default on HDMI!)
            DisplayColorLinkOption(bitDepth: 8,  range: 0, eotf: 0, pixelEncoding: 1, isCurrent: false), // YCbCr444 8-bit Limited SDR
            DisplayColorLinkOption(bitDepth: 10, range: 1, eotf: 0, pixelEncoding: 0, isCurrent: false), // RGB 10-bit Full SDR
            DisplayColorLinkOption(bitDepth: 8,  range: 1, eotf: 0, pixelEncoding: 0, isCurrent: false)  // RGB 8-bit Full SDR
        ]
        let bestSDR10Native = ColorLinkModeHelper.recommendedRGBFull(from: mockHDMILinks, preferHDR: false, nativeBitDepth: .native(10))
        let bestSDR8Native = ColorLinkModeHelper.recommendedRGBFull(from: mockHDMILinks, preferHDR: false, nativeBitDepth: .native(8))
        let bestSDREDID13 = ColorLinkModeHelper.recommendedRGBFull(from: mockHDMILinks, preferHDR: false, nativeBitDepth: .undefined)
        let bestHDRRGB = ColorLinkModeHelper.recommendedRGBFull(from: mockHDMILinks, preferHDR: true, nativeBitDepth: .undefined)
        assertCheck(
            bestSDR10Native?.isRGBFull == true && bestSDR10Native?.bitDepth == 10 && bestSDR10Native?.isHDR == false,
            "HDMI-RGB[1/6] EDID 1.4 原生 10-bit 面板 SDR 自动选中 RGB 10-bit 全范围 (0–255)"
        )
        assertCheck(
            bestSDR8Native?.isRGBFull == true && bestSDR8Native?.bitDepth == 8 && bestSDR8Native?.isHDR == false
            && bestSDREDID13?.isRGBFull == true && bestSDREDID13?.bitDepth == 8 && bestSDREDID13?.isHDR == false,
            "HDMI-RGB[2/6] 原生 8-bit 及 EDID 1.3 未声明色深 HDMI 屏 SDR 自动选中 RGB 8-bit 全范围（避免 10→8bit FRC 抖动）"
        )
        assertCheck(
            bestHDRRGB?.isRGBFull == true && bestHDRRGB?.bitDepth == 10 && bestHDRRGB?.eotf == 2,
            "HDMI-RGB[3/6] HDR 场景精准选中 RGB 10-bit 全范围 HDR10，拒绝 YCbCr422 12-bit 有限色域"
        )
        let lockedSDR8 = PreferredColorLinkPreference(bitDepth: 8, range: 1, eotf: 0, pixelEncoding: 0)
        let activeRGB8SDR = mockHDMILinks[6]
        let activeYCbCr10 = mockHDMILinks[3]
        let activeRGB10HDR = mockHDMILinks[2]
        assertCheck(
            ColorLinkModeHelper.resolvePreferredLink(preference: lockedSDR8, in: mockHDMILinks, active: activeRGB8SDR, nativeBitDepth: .undefined) == nil,
            "HDMI-RGB[4/6] 当前已满足锁定偏好（RGB 8-bit 全范围 SDR）时返回 nil（零多余闪烁重切）"
        )
        let rescueFromYCbCr = ColorLinkModeHelper.resolvePreferredLink(preference: lockedSDR8, in: mockHDMILinks, active: activeYCbCr10, nativeBitDepth: .undefined)
        let rescueFromStaleHDR = ColorLinkModeHelper.resolvePreferredLink(preference: lockedSDR8, in: mockHDMILinks, active: activeRGB10HDR, nativeBitDepth: .undefined)
        assertCheck(
            rescueFromYCbCr?.isRGBFull == true && rescueFromYCbCr?.isHDR == false && rescueFromYCbCr?.bitDepth == 8
            && rescueFromStaleHDR?.isRGBFull == true && rescueFromStaleHDR?.isHDR == false && rescueFromStaleHDR?.bitDepth == 8,
            "HDMI-RGB[5/6] 开关内建屏导致 DisplaySet 回退 YCbCr 或旧 HDR10 存档时，精准补回锁定的 RGB 8-bit 全范围 SDR"
        )
        let lockedSDR10 = PreferredColorLinkPreference(bitDepth: 10, range: 1, eotf: 0, pixelEncoding: 0)
        let modes8BitOnly: [DisplayColorLinkOption] = [
            DisplayColorLinkOption(bitDepth: 8, range: 0, eotf: 0, pixelEncoding: 1, isCurrent: true),
            DisplayColorLinkOption(bitDepth: 8, range: 1, eotf: 0, pixelEncoding: 0, isCurrent: false)
        ]
        let fallback8Bit = ColorLinkModeHelper.resolvePreferredLink(preference: lockedSDR10, in: modes8BitOnly, active: modes8BitOnly[0], nativeBitDepth: .native(10))
        assertCheck(
            fallback8Bit?.isRGBFull == true && fallback8Bit?.bitDepth == 8,
            "HDMI-RGB[6/6] 10-bit 锁定屏切高刷缺少 10-bit 时，平滑降级至 RGB 8-bit 全范围（绝不回退 YCbCr 有限色域）"
        )

        // 14. EDID True-Gamut Bradford D50 ICC Synthesizer (Exact 4-Decimal Parity with Apple Native DisplayPort ICC!)
        var mockWideEDID = [UInt8](repeating: 0, count: 128)
        mockWideEDID[0] = 0x00; mockWideEDID[1] = 0xFF; mockWideEDID[2] = 0xFF; mockWideEDID[3] = 0xFF
        mockWideEDID[4] = 0xFF; mockWideEDID[5] = 0xFF; mockWideEDID[6] = 0xFF; mockWideEDID[7] = 0x00
        mockWideEDID[23] = 120 // gamma = 2.20
        // Exact Philips 27E1N5500B chromaticity bytes (25..34)
        let chromBytes: [UInt8] = [0x99, 0x65, 0xAC, 0x4F, 0x49, 0xA6, 0x27, 0x0F, 0x50, 0x54]
        for (idx, bv) in chromBytes.enumerated() { mockWideEDID[25 + idx] = bv }
        let extractedChrom = EDIDICCProfileBuilder.extractChromaticity(from: Data(mockWideEDID))
        let computedD50 = extractedChrom.flatMap { EDIDICCProfileBuilder.computeBradfordD50XYZ(chrom: $0) }
        assertCheck(
            extractedChrom != nil
            && extractedChrom!.isWideGamut == true
            && abs(extractedChrom!.gamutRatioVsSRGB - 1.219) < 0.005
            && computedD50 != nil
            && abs(computedD50!.rXYZ.0 - 0.4614) < 0.0005
            && abs(computedD50!.gXYZ.0 - 0.3459) < 0.0005
            && abs(computedD50!.bXYZ.2 - 0.7567) < 0.0005,
            "EDID-ICC[1/4] 广色域 EDID (121.9% sRGB / 89.9% P3) Bradford D50 矩阵与 Apple 原生 DP ICC 误差 <0.0005"
        )
        let builtICC = extractedChrom.flatMap {
            EDIDICCProfileBuilder.buildICCProfileData(profileName: "27E1N5500B EDID TrueGamut", chrom: $0)
        }
        let colorSyncValid: Bool = {
            guard let data = builtICC,
                  let prof = ColorSyncProfileCreate(data as CFData, nil)?.takeRetainedValue() else { return false }
            var errs: Unmanaged<CFError>?
            var warns: Unmanaged<CFError>?
            return ColorSyncProfileVerify(prof, &errs, &warns)
        }()
        assertCheck(
            builtICC != nil && colorSyncValid,
            "EDID-ICC[2/4] 合成 ICC v2.4 文件通过 Apple ColorSyncProfileVerify 严格校验"
        )
        let srgbChrom = EDIDChromaticity(rx: 0.64, ry: 0.33, gx: 0.30, gy: 0.60, bx: 0.15, by: 0.06, wx: 0.3127, wy: 0.3290, gamma: 2.2)
        let srgbICC = EDIDICCProfileBuilder.buildICCProfileData(profileName: "Generic sRGB", chrom: srgbChrom)
        assertCheck(
            extractedChrom != nil
            && EDIDICCProfileBuilder.isProfileMismatchedWithEDID(activeProfileData: srgbICC, chrom: extractedChrom!) == true
            && EDIDICCProfileBuilder.isProfileMismatchedWithEDID(activeProfileData: builtICC, chrom: extractedChrom!) == false,
            "EDID-ICC[3/4] 精准揪出 HDMI 错套通用 sRGB ICC，且对修复后的 EDID 真色域 ICC 零误报"
        )
        var edid14_10bit = mockWideEDID
        edid14_10bit[18] = 1; edid14_10bit[19] = 4; edid14_10bit[20] = 0xB5 // Digital + 10-bit + DP
        var edid14_8bit = mockWideEDID
        edid14_8bit[18] = 1; edid14_8bit[19] = 4; edid14_8bit[20] = 0xA5   // Digital + 8-bit + DP
        var edid13_hdmi = mockWideEDID
        edid13_hdmi[18] = 1; edid13_hdmi[19] = 3; edid13_hdmi[20] = 0x80   // EDID 1.3 Digital (undef)
        assertCheck(
            EDIDICCProfileBuilder.extractChromaticity(from: Data(edid14_10bit))?.nativeBitDepth == .native(10)
            && EDIDICCProfileBuilder.extractChromaticity(from: Data(edid14_8bit))?.nativeBitDepth == .native(8)
            && EDIDICCProfileBuilder.extractChromaticity(from: Data(edid13_hdmi))?.nativeBitDepth == .undefined,
            "EDID-ICC[4/4] 精准解码 EDID 1.4 原生 10-bit / 8-bit 与 EDID 1.3 未声明色深（自动驱动最佳 RGB 位深）"
        )

        // 15. CLI Parsing, IPC Classification, BlackOut Secondary-Screen Geometry & Dynamic OSD Layout (v5.9.0 Regression Guards)
        let brPlusPct = parseBrightnessArg("+10%", current: 0.50)
        let brMinusPct = parseBrightnessArg("-10%", current: 0.50)
        let brAbsPct = parseBrightnessArg("75%", current: 0.20)
        assertCheck(
            brPlusPct != nil && abs(brPlusPct! - 0.60) < 0.001
            && brMinusPct != nil && abs(brMinusPct! - 0.40) < 0.001
            && brAbsPct != nil && abs(brAbsPct! - 0.75) < 0.001
            && parseBrightnessArg("abc", current: 0.50) == nil,
            "CLI[1/4] 亮度参数解析：+10%/-10% 相对步进不再被误判为绝对 10%/0% 黑屏"
        )

        let resPlain = parseResolutionSpec("2048x1152")
        let resAtHz = parseResolutionSpec("2048×1152@100Hz")
        let resDecimalHz = parseResolutionSpec("1920x1080@59.94Hz")
        let resBadHz = parseResolutionSpec("1920x1080@abc")
        assertCheck(
            resPlain?.width == 2048 && resPlain?.height == 1152 && resPlain?.hz == nil
            && resAtHz?.hz == 100
            && resDecimalHz?.hz == 60
            && resBadHz == nil,
            "CLI[2/4] 分辨率参数解析：支持小数刷新率 59.94Hz 并拦截非法 @abc 后缀"
        )

        let mockPresets = [
            WorkspacePreset(id: "1", name: "办公-家里", createdAt: 1, items: []),
            WorkspacePreset(id: "2", name: "办公", createdAt: 2, items: [])
        ]
        assertCheck(
            matchPreset(named: "办公", in: mockPresets)?.id == "2"
            && matchPreset(named: "家里", in: mockPresets)?.id == "1"
            && matchPreset(named: "   ", in: mockPresets) == nil,
            "CLI[3/4] 预设匹配：精确名称优先于较早出现的前缀子串匹配，拒绝空名称"
        )

        let connNoent = ControlIPCClient.classifyConnectError(ENOENT)
        let connRefused = ControlIPCClient.classifyConnectError(ECONNREFUSED)
        let connTimeout = ControlIPCClient.classifyConnectError(ETIMEDOUT)
        let isTimeoutTransportErr: Bool = {
            if case .transportError = connTimeout { return true }
            return false
        }()
        assertCheck(
            connNoent == .daemonUnavailable && connRefused == .daemonUnavailable && isTimeoutTransportErr,
            "CLI[4/4] IPC 错误分类：仅 ENOENT/ECONNREFUSED 回退本地执行，杜绝超时双重执行"
        )

        let secondaryScreenFrame = NSRect(x: -1470, y: 124, width: 1470, height: 956)
        let localRect = BlackOutController.localContentRect(forScreenFrame: secondaryScreenFrame)
        let toastLayout = ModernOSDHUD.computeLayout(
            title: "27E1N5500B → 已恢复 EDID 真实广色域 (90% P3)",
            hasProgress: false,
            hasValueText: false,
            screenWidth: 2048
        )
        assertCheck(
            localRect == NSRect(x: 0, y: 0, width: 1470, height: 956)
            && toastLayout.width > 308 && toastLayout.titleWidth > 240,
            "UI-HUD[1/1] BlackOut 副屏本地原点 (0,0) 防双重偏移 + 状态提示 OSD 动态扩宽防中文截断"
        )

        let legacyPresetJSON = """
        {"uuid":"U1","name":"Ext","isEnabled":true,"isMain":true,"originX":0,"originY":0,"width":2048,"height":1152,"isHiDPI":true,"orientation":0,"preferHDR":false,"brightness":0.8,"colorTempKelvin":6500}
        """.data(using: .utf8)!
        let decodedLegacyPreset = try? JSONDecoder().decode(PresetDisplayItem.self, from: legacyPresetJSON)
        assertCheck(
            decodedLegacyPreset?.width == 2048 && decodedLegacyPreset?.isHiDPI == true,
            "PresetCompat[1/1] 旧版不含 refreshHz 的预设 JSON 100% 向后兼容解码"
        )

        // 16. v6.0.0 Physical-PPI Scaling, 4K Slider Hygiene, DDC Capabilities/Preset Warning, Safe-Mode Dedup & HDR LUT Protection
        func makeV6Mode(_ w: Int, _ h: Int, hi: Bool, hz: Double = 60, safe: Bool = true, ghost: Bool = false) -> DisplayModeOption {
            var opt = DisplayModeOption(
                cgsModeNumber: Int32(w + (safe ? 1000 : 0)), cgMode: nil, width: w, height: h,
                pixelWidth: hi ? w * 2 : w, pixelHeight: hi ? h * 2 : h,
                refreshRate: hz, depth: 8, isHiDPI: hi, isNativeAspect: true, isCurrent: false
            )
            opt.isSafe = safe
            opt.isSupersampledGhost = ghost
            return opt
        }

        let fourKHiModes: [DisplayModeOption] = [
            makeV6Mode(1024, 576, hi: true),
            makeV6Mode(1152, 648, hi: true),
            makeV6Mode(1280, 720, hi: true),
            makeV6Mode(1504, 846, hi: true),
            makeV6Mode(1920, 1080, hi: true),
            makeV6Mode(2304, 1296, hi: true),
            makeV6Mode(2560, 1440, hi: true),
            makeV6Mode(3008, 1692, hi: true),
            makeV6Mode(3200, 1800, hi: true),
            makeV6Mode(3840, 2160, hi: true, hz: 56, ghost: true) // 8K 7680x4320 @56Hz ghost trap
        ]
        let fourKLoModes: [DisplayModeOption] = [makeV6Mode(3840, 2160, hi: false)]
        let golden4K27 = CGSDisplayModeParser.recommendedGoldenHiDPI(
            hiModes: fourKHiModes,
            loModes: fourKLoModes,
            physicalWidthMm: 597.0
        )
        let golden2K27 = CGSDisplayModeParser.recommendedGoldenHiDPI(
            hiModes: [makeV6Mode(1280, 720, hi: true), makeV6Mode(1920, 1080, hi: true), makeV6Mode(2048, 1152, hi: true), makeV6Mode(2560, 1440, hi: true)],
            loModes: [makeV6Mode(2560, 1440, hi: false)],
            physicalWidthMm: 597.0
        )
        let golden5K27 = CGSDisplayModeParser.recommendedGoldenHiDPI(
            hiModes: [makeV6Mode(1920, 1080, hi: true), makeV6Mode(2560, 1440, hi: true), makeV6Mode(2880, 1620, hi: true), makeV6Mode(3200, 1800, hi: true)],
            loModes: [makeV6Mode(5120, 2880, hi: false)],
            physicalWidthMm: 597.0
        )
        assertCheck(
            golden4K27?.shortLabel == "2560×1440"
            && golden2K27?.shortLabel == "2048×1152"
            && golden5K27?.shortLabel == "2560×1440",
            "V6-PPI[1/3] 物理尺寸 PPI 黄金 HiDPI：27\"4K→2560×1440、27\"2K→2048×1152、27\"5K→2560×1440"
        )

        let practical4K = CGSDisplayModeParser.practicalSliderModes(hiModes: fourKHiModes, loModes: fourKLoModes)
        let hasGhostInSlider = practical4K.contains(where: { $0.isSupersampledGhost || $0.pixelWidth >= 7680 })
        let hasTinyInSlider = practical4K.contains(where: { $0.width < 1260 })
        assertCheck(
            !hasGhostInSlider && !hasTinyInSlider
            && practical4K.contains(where: { $0.shortLabel == "1920×1080" })
            && practical4K.contains(where: { $0.shortLabel == "2560×1440" }),
            "V6-PPI[2/3] 4K 滑块去冗过滤：剔除 8K@56Hz 幽灵档与极低分辨率杂档，保留实用清晰档位 (\(practical4K.count) 档)"
        )

        let mode1080Hi = makeV6Mode(1920, 1080, hi: true)
        let mode1440Hi = makeV6Mode(2560, 1440, hi: true)
        let badge2x = mode1080Hi.ergonomicBadge(nativePixelWidth: 3840, physicalWidthMm: 597.0)
        let badge109 = mode1440Hi.ergonomicBadge(nativePixelWidth: 3840, physicalWidthMm: 597.0)
        let menuTitle1440 = mode1440Hi.resolutionMenuTitle(currentDisplayHz: 60, nativePixelWidth: 3840, physicalWidthMm: 597.0)
        assertCheck(
            (badge2x?.contains("2×") ?? false)
            && (badge109?.contains("109") ?? false)
            && menuTitle1440.contains(badge109 ?? "__missing__"),
            "V6-PPI[3/3] 4K 人体工学菜单标注：1080p HiDPI 标「原生 2×」、27\" 1440p HiDPI 标「109 PPI」并注入菜单标题"
        )

        let hkcCapString = "(prot(monitor)type(lcd)model(FALCON)cmds(01 02 03 07 0C E3 F3)vcp(02 04 05 08 0B 0C 10 12 14(04 05 08 0B) 16 18 1A 6C 6E 70 AC AE B6 C0 C6 C8 C9 CA CC(01 02 03 04 05 06 0A 0D 60) D6(01 04) DF 60(11 12 0F 10) FF))"
        let parsedInputs = DDCPacketCodec.parseCapabilitiesInputCodes(from: hkcCapString)
        var capCool = DDCDisplayCapabilities(); capCool.currentColorPreset = 0x08; capCool.lastReadContrast = 50.0
        var capWarm = DDCDisplayCapabilities(); capWarm.currentColorPreset = 0x04
        var capNormal = DDCDisplayCapabilities(); capNormal.currentColorPreset = 0x05
        var capP3Preset = DDCDisplayCapabilities(); capP3Preset.currentColorPreset = 0x08; capP3Preset.currentDisplayApplication = 0x02
        var capStdMode = DDCDisplayCapabilities(); capStdMode.currentColorPreset = 0x08; capStdMode.currentDisplayApplication = 0x00
        assertCheck(
            parsedInputs == [0x11, 0x12, 0x0F, 0x10]
            && (capCool.hardwareColorPresetWarning?.contains("9300") ?? false)
            && (capWarm.hardwareColorPresetWarning?.contains("5000") ?? false)
            && capNormal.hardwareColorPresetWarning == nil
            && capP3Preset.hardwareColorPresetWarning == nil
            && (capStdMode.hardwareColorPresetWarning?.contains("9300") ?? false)
            && formatDDCContrastPercent(capCool.lastReadContrast ?? 0) == "50%",
            "V6-DDC[1/2] MCCS 0xF3 解析真实 HKC 60(11 12 0F 10) 端口 + VCP 0x14 色温预警 (9300K/5000K/6500K) + 对比度 0..100 口径"
        )

        assertCheck(
            DDCInputSource.label(for: 0x12).contains("HDMI 2")
            && DDCInputSource.label(for: 0x1B) == "USB-C"
            && DDCInputSource.label(for: 0xD0).contains("D0")
            && parseInputSourceCode("0x12") == 0x12
            && parseInputSourceCode("0x1B") == 0x1B
            && parseInputSourceCode("hdmi1") == 0x11
            && parseInputSourceCode("invalid") == nil,
            "V6-DDC[2/2] DDCInputSource.label(for:) 与 CLI 十六进制 VCP 输入源解析 (0x12/0x1B/0xD0)"
        )

        let unsafeDup = makeV6Mode(1920, 1080, hi: true, hz: 60, safe: false)
        let safeMode = makeV6Mode(1920, 1080, hi: true, hz: 60, safe: true)
        let pickedSafe = CGSDisplayModeParser.pickBestCandidate(in: [unsafeDup, safeMode], preferredHz: 60)
        assertCheck(
            pickedSafe?.isSafe == true && pickedSafe?.cgsModeNumber == safeMode.cgsModeNumber,
            "V6-CGS[1/1] pickBestCandidate 严格优先 kDisplayModeSafeFlag (isSafe == true) 剔除不安全重复档位"
        )

        let hdrSoftwareDim = BrightnessAndColorEngine.effectiveSoftwareDimFactor(
            brightness: 0.30, isBuiltin: false, mode: .software, ddcConfirmed: false, preferHDR: true
        )
        let hdrCombinedLowDim = BrightnessAndColorEngine.effectiveSoftwareDimFactor(
            brightness: 0.10, isBuiltin: false, mode: .combined, ddcConfirmed: true, preferHDR: true
        )
        let sdrCombinedMidDim = BrightnessAndColorEngine.effectiveSoftwareDimFactor(
            brightness: 0.50, isBuiltin: false, mode: .combined, ddcConfirmed: true, preferHDR: false
        )
        let sdrCombinedUltraDark = BrightnessAndColorEngine.effectiveSoftwareDimFactor(
            brightness: 0.125, isBuiltin: false, mode: .combined, ddcConfirmed: true, preferHDR: false
        )
        let sdrSoftwareDim = BrightnessAndColorEngine.effectiveSoftwareDimFactor(
            brightness: 0.50, isBuiltin: false, mode: .software, ddcConfirmed: false, preferHDR: false
        )
        let hdrModeBadge = ModernOSDHUD.dimmingModeBadge(isBuiltin: false, preferHDR: true, mode: .combined, ddcResponsive: true)
        let hdrPauseBadge = ModernOSDHUD.dimmingModeBadge(isBuiltin: false, preferHDR: true, mode: .software, ddcResponsive: false)
        let hudTagLayout = ModernOSDHUD.computeLayout(title: "P272U PRO", hasProgress: true, hasValueText: true, screenWidth: 1920, hasModeTag: true)
        assertCheck(
            hdrSoftwareDim == 1.0
            && hdrCombinedLowDim == 1.0
            && sdrCombinedMidDim == 1.0
            && sdrCombinedUltraDark > 0.50 && sdrCombinedUltraDark < 0.60
            && sdrSoftwareDim > 0.50 && sdrSoftwareDim < 0.58
            && hdrModeBadge.label == "HDR · 硬件背光"
            && hdrPauseBadge.label == "HDR 保护中"
            && hudTagLayout.height == 84,
            "V6-HDR[1/1] HDR 模式下禁用 SDR GPU LUT 压暗 (gain==1.0) + 混合模式两段曲线 + OSD 调光模式徽标布局"
        )

        // 17. v6.0.1 Resolution-Switch DDC Cache & Anti-Double-Dimming Regression Tests
        let pendingCombinedDim = BrightnessAndColorEngine.effectiveSoftwareDimFactor(
            brightness: 0.83, isBuiltin: false, mode: .combined, ddcConfirmed: false, ddcProbePending: true
        )
        let pendingCombinedLowDim = BrightnessAndColorEngine.effectiveSoftwareDimFactor(
            brightness: 0.125, isBuiltin: false, mode: .combined, ddcConfirmed: false, ddcProbePending: true
        )
        let definitiveNoDDCCombinedDim = BrightnessAndColorEngine.effectiveSoftwareDimFactor(
            brightness: 0.83, isBuiltin: false, mode: .combined, ddcConfirmed: false, ddcProbePending: false
        )
        assertCheck(
            pendingCombinedDim == 1.0
            && pendingCombinedLowDim > 0.50 && pendingCombinedLowDim < 0.60
            && definitiveNoDDCCombinedDim < 0.86,
            "V601-DDC[1/2] 混合模式在 DDC 探测/切换分辨率期间保持 LUT=1.0（零叠层发灰双压暗），仅确认无 DDC 时回退软件调光"
        )
        assertCheck(
            !isTopologyChangingReconfigFlags([.setModeFlag])
            && !isTopologyChangingReconfigFlags([.movedFlag, .setMainFlag])
            && isTopologyChangingReconfigFlags([.addFlag])
            && isTopologyChangingReconfigFlags([.removeFlag])
            && isTopologyChangingReconfigFlags([.enabledFlag])
            && isTopologyChangingReconfigFlags([.disabledFlag]),
            "V601-DDC[2/2] CGDisplayReconfiguration 分离纯分辨率切换与物理热插拔标志，避免切分辨率清空 DDC 缓存"
        )

        // 18. v6.1.0 Zero-Idle Energy Architecture (Watchdog 0Hz Idle + Adaptive ALS + Sleep Pause)
        assertCheck(
            PowerWatchdogPolicy.desiredTier(
                isAsleep: false, clamshellClosed: false, hasRealActiveDisplay: true,
                hasSoftDisabledOrCurtained: false, hasSoftDisabledExternal: false
            ) == .idleOff
            && PowerWatchdogPolicy.desiredTier(
                isAsleep: true, clamshellClosed: false, hasRealActiveDisplay: true,
                hasSoftDisabledOrCurtained: true, hasSoftDisabledExternal: false
            ) == .sleepPaused
            && PowerWatchdogPolicy.desiredTier(
                isAsleep: false, clamshellClosed: false, hasRealActiveDisplay: true,
                hasSoftDisabledOrCurtained: true, hasSoftDisabledExternal: false
            ) == .armedBackstop
            && PowerWatchdogPolicy.desiredTier(
                isAsleep: false, clamshellClosed: true, hasRealActiveDisplay: false,
                hasSoftDisabledOrCurtained: true, hasSoftDisabledExternal: false
            ) == .clamshellBackstop,
            "V610-PWR[1/2] Watchdog 零唤醒分级：单屏/全亮态 0Hz 关闭、休眠暂停、软断开低频兜底、合盖超低频兜底"
        )
        assertCheck(
            AmbientLightSyncEngine.desiredSampleInterval(
                enabled: true, activeExternalCount: 0, asleep: false, clamshellClosed: false, steadyTickCount: 0, animating: false
            ) == nil
            && AmbientLightSyncEngine.desiredSampleInterval(
                enabled: true, activeExternalCount: 1, asleep: true, clamshellClosed: false, steadyTickCount: 0, animating: false
            ) == nil
            && AmbientLightSyncEngine.desiredSampleInterval(
                enabled: true, activeExternalCount: 1, asleep: false, clamshellClosed: true, steadyTickCount: 0, animating: false
            ) == nil
            && AmbientLightSyncEngine.desiredSampleInterval(
                enabled: true, activeExternalCount: 1, asleep: false, clamshellClosed: false, steadyTickCount: 1, animating: false
            ) == 1.5
            && AmbientLightSyncEngine.desiredSampleInterval(
                enabled: true, activeExternalCount: 1, asleep: false, clamshellClosed: false, steadyTickCount: 5, animating: false
            ) == 4.0,
            "V610-PWR[2/2] 环境光引擎零唤醒自适应：无外接屏/休眠/合盖彻底停表(0Hz)，稳态退避至 4.0s 合并唤醒"
        )

        // 19. v6.1.2 Slider <-> Monitor OSD 1:1 Brightness Mapping
        let hwPure = BrightnessAndColorEngine.hardwareRatio(forSliderBrightness: 0.83, mode: .hardware)
        let hwHybrid = BrightnessAndColorEngine.hardwareRatio(forSliderBrightness: 0.83, mode: .combined)
        let hwHybridLow = BrightnessAndColorEngine.hardwareRatio(forSliderBrightness: 0.10, mode: .combined)
        let sliderPure = BrightnessAndColorEngine.sliderBrightness(forHardwareRatio: 0.40, mode: .hardware, current: 0.9)
        let sliderHybrid = BrightnessAndColorEngine.sliderBrightness(forHardwareRatio: 0.40, mode: .combined, current: 0.9)
        let sliderHybridZero = BrightnessAndColorEngine.sliderBrightness(forHardwareRatio: 0.0, mode: .combined, current: 0.12)
        assertCheck(
            abs(hwPure - 0.83) < 1e-9
            && abs(hwHybrid - (0.58 / 0.75)) < 1e-9
            && hwHybridLow == 0.0
            && abs(sliderPure - 0.40) < 1e-9
            && abs(sliderHybrid - 0.55) < 1e-9
            && abs(sliderHybridZero - 0.12) < 1e-9,
            "V612-OSD[1/1] 纯硬件模式滑块百分比与显示器 OSD 亮度 1:1 对应，混合模式与 OSD 读数双向换算一致"
        )

        // 20. v6.2.0 Off-Screen Window Rescue Geometry
        let lit = [CGRect(x: 0, y: 0, width: 1920, height: 1080)]
        let strandedAbove = CGRect(x: 300, y: -580, width: 640, height: 57)
        let partlyVisible = CGRect(x: 1700, y: 200, width: 800, height: 600)
        let titleOffBottom = CGRect(x: 200, y: 1075, width: 800, height: 600)
        let visibleWin = CGRect(x: 100, y: 100, width: 800, height: 600)
        let visibleArea = CGRect(x: 0, y: 25, width: 1920, height: 973)
        let rescued = OffscreenWindowRescuer.rescuedFrame(for: CGRect(x: 0, y: -900, width: 2600, height: 1500), into: visibleArea, cascadeIndex: 0)
        assertCheck(
            !OffscreenWindowRescuer.isWindowReachable(strandedAbove, displayBounds: lit)
            && OffscreenWindowRescuer.isWindowReachable(partlyVisible, displayBounds: lit)
            && !OffscreenWindowRescuer.isWindowReachable(titleOffBottom, displayBounds: lit)
            && OffscreenWindowRescuer.isWindowReachable(visibleWin, displayBounds: lit)
            && visibleArea.contains(rescued),
            "V620-WIN[1/1] 屏幕外窗口判定（标题栏不可见即救回）与救回后尺寸、位置完全落在可见区域"
        )

        runPolicyTests(assertCheck)
        runPowerAndIdentityTests(assertCheck)
        runNavigationTests(assertCheck)
        out.append(failures == 0 ? "✅ 全部单元测试通过（0 失败）" : "❌ 单元测试存在 \(failures) 项失败")
        return ControlIPCResponse(exitCode: failures == 0 ? 0 : 1, stdout: out.joined(separator: "\n") + "\n", stderr: "")
    }
}
