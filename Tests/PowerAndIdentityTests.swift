import Foundation

extension CLIRunner {
    static func runPowerAndIdentityTests(_ check: (Bool, String) -> Void) {
        var clock = PowerSchedule()
        clock.update(watchdog: 8, ambient: 1.5, now: 0)
        for n in 1...7 {
            clock.update(watchdog: 8, ambient: n % 2 == 0 ? 4 : 1.5, now: Double(n))
        }
        check(clock.guardJob?.next == 8 && clock.consume(at: 8).watchdog, "环境光频繁变档不推迟安全检查")
        clock.update(watchdog: 8, ambient: 8, now: 9)
        var combined = 0
        for n in 2...10801 {
            let tick = clock.consume(at: Double(n * 8) + 0.5)
            if tick.watchdog && tick.ambient { combined += 1 }
        }
        check(combined == 10800 && clock.next == 86416, "模拟稳态 24 小时，10800 次巡检全部与环境光共用唤醒，无累计漂移")
        let late = clock.consume(at: 87000)
        let replay = clock.consume(at: 87000)
        check(late.watchdog && late.ambient && !replay.watchdog && !replay.ambient && clock.next == 87008,
              "事件循环阻塞后不补放过期任务")
        clock.update(watchdog: nil, ambient: nil, now: 87001)
        check(clock.next == nil && !clock.consume(at: 90000).watchdog, "睡眠停表并丢弃迟到回调")
        clock.update(watchdog: nil, ambient: 4, now: 90000)
        check(clock.next == 90004 && clock.guardJob == nil, "双屏全亮可单独运行传感器")
        clock.update(watchdog: 30, ambient: nil, now: 90000)
        check(clock.next == 90030 && clock.sensor == nil, "合盖只保留必要的低频保护")
        func interval(_ ticks: Int, _ misses: Int = 0, moving: Bool = false) -> Double? {
            AmbientLightSyncEngine.desiredSampleInterval(enabled: true, activeExternalCount: 1,
                asleep: false, clamshellClosed: false, steadyTickCount: ticks, animating: moving, misses: misses)
        }
        check(interval(17) == 4 && interval(18) == 8 && interval(19, moving: true) == 1.5 && interval(0) == 1.5,
              "持续稳定后降频，调光立即恢复快档")
        check((0...7).map { interval(0, $0) } == [1.5, 1.5, 1.5, 4, 8, 16, 30, 30], "环境光读数缺失逐步退避至 30 秒")
        var retry = AmbientRetry()
        retry.failed("A", now: 0)
        check(retry.blocked("A", now: 3.9) && !retry.blocked("B", now: 1) && !retry.blocked("A", now: 4),
              "背光回读失败仅暂停本屏")
        for _ in 0...9 { retry.failed("A", now: 10) }
        check(retry.blocked("A", now: 69) && !retry.blocked("A", now: 70), "DDC 失败退避最长 60 秒")
        retry.reset("A")
        check(!retry.blocked("A", now: 11), "手动调光立即撤销退避")

        let panel = EDIDIdentity(0x2163, 0x2752, 0)
        let a = DisplayRoute(pipe: "dispext1", identity: panel)
        let b = DisplayRoute(pipe: "dispext10", identity: panel)
        let unknown = DisplayRoute(pipe: nil, identity: panel)
        check(DisplayRoute.pipe(in: "IOService:/dispext10@F4000000/IOMobileFramebufferShim") == b.pipe &&
              DisplayRoute.pipe(in: "/dcpext0@1000/dispext1:dcpav-service-epic:0/DCPAVServiceProxy") == a.pipe &&
              DisplayRoute.pipe(in: "/dispext1x@123") == nil && DisplayRoute.pipe(in: "/disp0@900") == nil,
              "精确解析输出路径，区分 1、10 与内屏")
        check(a.match(in: [b,a], peers: [a,b]) == 1 && b.match(in: [a,b], peers: [b,a]) == 1,
              "双同型号零序列号屏在乱序总线上仍各自匹配")
        let wrong = DisplayRoute(pipe: a.pipe, identity: EDIDIdentity(panel.vendor, 999, 0))
        check(a.match(in: [wrong,b], peers: [a,b]) == nil && a.match(in: [b], peers: [a]) == nil,
              "EDID 或输出路径冲突禁止回退至其他屏")
        check(a.match(in: [a,a], peers: [a]) == nil && a.match(in: [a], peers: [a,a]) == nil &&
              unknown.match(in: [a,b], peers: [unknown]) == nil &&
              unknown.match(in: [a], peers: [unknown,unknown]) == nil, "端点与屏幕双向排歧，任一端重复均不盲选")
        let s1 = DisplayRoute(pipe: nil, identity: EDIDIdentity(panel.vendor, panel.model, 12))
        let s2 = DisplayRoute(pipe: nil, identity: EDIDIdentity(panel.vendor, panel.model, 13))
        check(s1.match(in: [s2,s1], peers: [s1,s2]) == 1 && s1.match(in: [s2], peers: [s1]) == nil &&
              s1.match(in: [s1,s1], peers: [s1]) == nil, "没有路径时仅使用唯一兼容的序列号")
        let blank = DisplayRoute(pipe: nil, identity: nil)
        check(a.match(in: [blank], peers: [a]) == nil && unknown.match(in: [a], peers: [unknown]) == 0,
              "无身份设备不兜底，单台无编号显示器仍兼容唯一 EDID")
        check(unknown.match(in: [a], peers: [unknown,wrong]) == nil,
              "缺少路径时不可占用另一屏已声明的通道")
        testRoutePermutations(check)
        var state = PersistedState()
        let original = KnownDisplayRecord(uuid: "A", lastDisplayID: 1, name: "HKC", isBuiltin: false,
            vendor: panel.vendor, model: panel.model, serial: 0, lastResolution: "", softDisabled: false,
            tuning: nil, lastSeenTimestamp: 1)
        state.knownDisplays["A"] = original
        state.ambientBrightnessOffsets = [panel.baseKey: 0.1]
        state.disableDitherByHardwareKey = [panel.baseKey: false]
        var changed = false
        check(state.isolateTwins([panel], changed: &changed).isEmpty && !changed &&
              original.hardwareKey == "2163-2752", "单屏换口保持原配置键")
        let families = state.isolateTwins([panel,panel], changed: &changed)
        let ka = panel.preferenceKey(uuid: "A", isolated: true)
        let kb = panel.preferenceKey(uuid: "B", isolated: true)
        check(changed && families.contains(panel.baseKey) && state.knownDisplays["A"]?.hardwareKey == ka &&
              state.ambientBrightnessOffsets?[ka] == 0.1 && state.disableDitherByHardwareKey?[ka] == false &&
              state.ambientBrightnessOffsets?[kb] == nil, "首次同型双屏仅原屏继承旧偏移与抖动设置")
        changed = false
        state.ambientBrightnessOffsets?[kb] = -0.2
        var restored = (try? JSONDecoder().decode(PersistedState.self, from: JSONEncoder().encode(state))) ?? PersistedState()
        check(restored.isolateTwins([panel], changed: &changed) == families && !changed &&
              restored.ambientBrightnessOffsets?[ka] == 0.1 && restored.ambientBrightnessOffsets?[kb] == -0.2,
              "重启与单屏拔出后不合并同型屏偏移")
    }

    private static func testRoutePermutations(_ check: (Bool, String) -> Void) {
        let ids: [EDIDIdentity?] = [EDIDIdentity(1,2,0), EDIDIdentity(1,2,1), EDIDIdentity(1,2,2),
                                    EDIDIdentity(1,3,0), nil]
        let paths: [String?] = [nil, "dispext0", "dispext1"]
        let endpoints = paths.flatMap { pipe in ids.map { DisplayRoute(pipe: pipe, identity: $0) } }
        let targets = endpoints.filter { $0.identity != nil }
        var cases = 0
        for a in targets {
            for b in targets {
                for x in endpoints {
                    for y in endpoints {
                        let peers = [a,b], buses = [x,y]
                        let ia = a.match(in: buses, peers: peers)
                        let ib = b.match(in: buses, peers: peers)
                        let reversed = a.match(in: [y,x], peers: [b,a]).map { 1 - $0 }
                        guard ia == reversed, ia == nil || ia != ib else {
                            check(false, "设备乱序或重复占用通道")
                            return
                        }
                        if let i = ia, let p = buses[i].pipe, b.pipe == p {
                            check(false, "占用了另一屏的输出路径")
                            return
                        }
                        cases += 1
                    }
                }
            }
        }
        check(cases == 32400, "32400 组双屏组合不存在重复占用、路径冲突或枚举顺序依赖")
    }
}
