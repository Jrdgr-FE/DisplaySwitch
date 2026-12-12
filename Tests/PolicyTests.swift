import Foundation

extension CLIRunner {
    static func runPolicyTests(_ check: (Bool, String) -> Void) {
        var t = DisplayVisualTuning(brightness: 0.775, brightnessMode: .combined)
        let correction = BrightnessPolicy.migrate(&t)
        check(t.brightnessMode == .hardware && abs(t.brightness - 0.70) < 0.00001 &&
              abs((correction ?? 0) + 0.075) < 0.00001, "迁移混合调光时保留硬件亮度，等量校正环境光偏移")
        check(BrightnessPolicy.migrate(&t) == nil, "第二次启动不重复扣减环境光偏移")
        let oldProfile = PresetDisplayItem(uuid: "panel", name: "HKC", isEnabled: true, isMain: true,
            originX: 0, originY: 0, width: 1920, height: 1080, isHiDPI: true, orientation: 0,
            preferHDR: false, brightness: 0.873, brightnessMode: .combined, colorTempKelvin: 6200)
        var replugged = t
        for _ in 0..<20 { replugged = PresetOrigin.location.tuning(for: oldProfile, current: replugged) }
        check(replugged.brightness == t.brightness && replugged.brightnessMode == .hardware &&
              replugged.colorTempKelvin == 6200, "旧工位反复插拔保留实时 DDC 背光与调光方式")
        var manual = PresetOrigin.manual.tuning(for: oldProfile, current: t)
        check(manual.brightness == 0.873 && manual.brightnessMode == .combined &&
              BrightnessPolicy.migrate(&manual) == nil, "手动调用的混合预设不被自动迁移")
        let pinnedSoftware = DisplayVisualTuning(brightness: 0.4, brightnessModeExplicitlySet: true)
        check(BrightnessPolicy.reconcile(pinnedSoftware, hardware: 0.9, canPromote: true) == pinnedSoftware,
              "重测 DDC 不覆盖手选软件调光")
        let dark = DisplayVisualTuning(brightness: 0.1, brightnessMode: .combined)
        check(BrightnessPolicy.reconcile(dark, hardware: 0, canPromote: false) == dark &&
              BrightnessPolicy.reconcile(dark, hardware: 0.6, canPromote: false).brightness == 0.7,
              "混合调光从极暗区接收 OSD 调整")
        check(BrightnessPolicy.reconcile(t, hardware: 0.69, canPromote: true).brightness == 0.69,
              "OSD 手动调节一格也能同步")
        var session = DDCSession()
        let before = session.sample("A")
        session.willWrite("B")
        check(before == session.sample("A"), "B 屏写入不影响 A 屏回读")
        session.willWrite("A")
        check(before != session.sample("A"), "按键后的旧读数不覆盖新亮度")
        let write = session.sample("A")
        session.reset()
        check(write != session.sample("A") && before != session.sample("A"), "同名屏重接后旧读写全部失效")
        check(DDCSession.retryDelay(failures: 1, previouslyResponsive: true) == 1.8 &&
              DDCSession.retryDelay(failures: 4, previouslyResponsive: true) == 30 &&
              DDCSession.retryDelay(failures: 5, previouslyResponsive: true) == nil,
              "曾响应的显示器离线后自动重测有上限")
        var gate = AmbientVerification()
        let ticket = gate.begin(["A", "B"])
        gate.cancel("A")
        let fresh = gate.begin(["A"])
        check(gate.finish(ticket, verified: []) == ["B"] && gate.pending("A") && !gate.pending("B"),
              "旧回调不能取消新动画，回读失败不下发亮度")
        check(gate.finish(fresh, verified: ["A"]).isEmpty && !gate.pending("A"), "回读确认后恢复自动亮度")
        check(DisconnectPolicy.permits(target: 1, sameIdentity: true, lit: [1, 2], unavailable: []),
              "双屏可正常软断开")
        check(!DisconnectPolicy.permits(target: 1, sameIdentity: true, lit: [1], unavailable: []) &&
              !DisconnectPolicy.permits(target: 1, sameIdentity: false, lit: [1, 2], unavailable: []) &&
              !DisconnectPolicy.permits(target: 1, sameIdentity: true, lit: [1, 2], unavailable: [2]),
              "关闭前拦截拔线、屏号复用、仅余合盖或遮蔽屏")
        check(parseRefreshHz("1e300") == nil, "异常的刷新率输入不会让常驻进程崩溃")
        var burst = TopologyBatch()
        let starts = ([DisplayEvent.unplug, .screens, .power] + Array(repeating: .mode, count: 100)).filter {
            burst.enqueue($0)
        }
        let original = burst.revision
        let events = burst.take()
        check(starts == [.unplug] && events == [.unplug, .screens, .power, .mode] &&
              DisplayChangePlan(events, externalChanged: false).resetDDC,
              "103 条连续通知只启动一次首轮检查，不丢失拔线信号")
        check(burst.enqueue(.mode) && !burst.accepts(original) && burst.pendingLocation && burst.pendingWindows,
              "后续刷新率变化不吞掉前一批工位和窗口任务")
        let second = burst.revision
        burst.setSleeping(true)
        check(!burst.enqueue(.power) && burst.events.isEmpty && !burst.accepts(second) &&
              !burst.pendingWindows && !burst.pendingLocation, "睡眠取消过期任务且不响应电源噪声")
        burst.setSleeping(false)
        check(burst.enqueue(.screensWake) && burst.accepts(burst.revision) &&
              DisplayChangePlan(burst.take(), externalChanged: false).resetDDC, "唤醒后重新检测 DDC")
        check(!DisplayChangePlan([.mode, .screens, .power], externalChanged: false).resetDDC &&
              DisplayChangePlan([.screens], externalChanged: true).resetDDC &&
              DisplayChangePlan([.power], externalChanged: false).powerOnly,
              "同屏刷新率变化、供电通知和真实换屏分别处理")
        let delays = DisplayChangePlan.safetyTimes
        check(delays.count == 6 && delays.filter {
            DisplayChangePlan.needsRefresh(at: $0, changed: false, powerOnly: false)
        } == [60,3800] && DisplayChangePlan.needsRefresh(at: 750, changed: true, powerOnly: true),
              "六轮防黑屏检测，稳定时完整刷新两次，迟到的扩展坞即时刷新")
        let match = RuntimeDiagnostics.Backlight(name: "panel", tuning: t, hdr: false, observed: 0.70, changing: false)
        let diff = RuntimeDiagnostics.Backlight(name: "panel", tuning: t, hdr: false, observed: 0.60, changing: false)
        let missing = RuntimeDiagnostics.Backlight(name: "panel", tuning: t, hdr: false, observed: nil, changing: false)
        check(match.result == "matched" && diff.result == "mismatch" && missing.result == "unavailable",
              "背光诊断区分实测一致、差异和不可读")
        let routed: Bool
        if case .switchDisplay(false, "P272U PRO") = TopologyCommand(["disconnect", "P272U", "PRO"]),
           case .switchDisplay(nil, "") = TopologyCommand(["toggle"]),
           case .preset("My Scene") = TopologyCommand(["presets", "load", "My", "Scene"]),
           TopologyCommand(["preset", "list"]) == nil { routed = true } else { routed = false }
        check(routed, "CLI 多词屏幕名、切换与场景调用经过同一入口，查询保持只读")
        var profile = oldProfile
        profile.brightnessMode = .software
        profile.brightnessModeExplicitlySet = false
        let archived = try? JSONEncoder().encode(profile)
        let decoded = archived.flatMap { try? JSONDecoder().decode(PresetDisplayItem.self, from: $0) }
        check(decoded?.brightnessModeExplicitlySet == false &&
              PresetOrigin.location.tuning(for: profile, current: manual).brightnessMode == .combined,
              "工位存档兼容显式调光选择，换线不改写手动选择")
        check(BrightnessPolicy.reconcile(t, hardware: nil, canPromote: false) == t &&
              BrightnessPolicy.reconcile(t, hardware: 0.0, canPromote: true).brightness == 0.0,
              "DDC 未读到亮度与有效的零亮度分开处理")
        check(BrightnessAndColorEngine.isNeutralCurve(gain: 1, kelvin: 6500, contrast: 1, inverted: false) &&
              !BrightnessAndColorEngine.isNeutralCurve(gain: 0.9, kelvin: 6500, contrast: 1, inverted: false) &&
              !BrightnessAndColorEngine.isNeutralCurve(gain: 1, kelvin: 4900, contrast: 1, inverted: false) &&
              !BrightnessAndColorEngine.isNeutralCurve(gain: 1, kelvin: 6500, contrast: 1.1, inverted: false) &&
              !BrightnessAndColorEngine.isNeutralCurve(gain: 1, kelvin: 6500, contrast: 1, inverted: true),
              "纯硬件调光跳过中性色彩表写入，保留软件压暗、色温、对比度与反色")
    }
}
