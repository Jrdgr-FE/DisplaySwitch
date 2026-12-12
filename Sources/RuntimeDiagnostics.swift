import AppKit
import Foundation

/// A point-in-time diagnostic. No display refresh, preference changes or new polling timers.
/// The caller is the IPC queue, not the AppKit queue or the DDC bus.
enum RuntimeDiagnostics {
    struct Backlight: Codable {
        let name: String
        let mode: String
        let sliderPercent: Int
        let targetPercent: Int?
        let measuredPercent: Int?
        let result: String

        init(name: String, tuning: DisplayVisualTuning, hdr: Bool, observed: Double?, changing: Bool) {
            self.name = name
            mode = tuning.brightnessMode.rawValue
            sliderPercent = Int((tuning.brightness * 100).rounded())
            measuredPercent = observed.map { Int(($0 * 100).rounded()) }
            let route = hdr && tuning.brightnessMode == .software ? BrightnessControlMode.hardware : tuning.brightnessMode
            if route == .software {
                targetPercent = nil
                result = "software"
            } else {
                let target = BrightnessAndColorEngine.hardwareRatio(forSliderBrightness: tuning.brightness, mode: route)
                targetPercent = Int((target * 100).rounded())
                if changing { result = "changing" }
                else if let observed { result = abs(observed - target) <= 0.005001 ? "matched" : "mismatch" }
                else { result = "unavailable" }
            }
        }
    }

    struct Screen: Codable {
        let id: UInt32
        let name: String
        let active: Bool
        let builtin: Bool
        let hasSerial: Bool
        let isolated: Bool
        let pipe: String?
        let binding: String
        init(_ d: ManagedDisplay) {
            id = d.displayID
            name = d.name
            active = d.isActive
            builtin = d.isBuiltin
            hasSerial = d.serial != 0
            isolated = d.isolated
            pipe = d.outputPipe
            binding = AppleSiliconDDC.shared.bindingStatus(d)
        }
    }

    struct Report: Codable {
        let version: String
        let pid: Int32
        let sleeping: Bool
        let active: [String]
        let mediaKeys: Bool
        let accessibility: Bool
        let topology: TopologyCoordinator.Statistics
        let screens: [Screen]
        let backlights: [Backlight]

        func formatted() -> String {
            var lines = [
                "屏幕管家 Pro v\(version) · PID \(pid) · \(sleeping ? "休眠" : "运行中")",
                "点亮屏幕  \(active.joined(separator: "、"))",
                "辅助功能  \(accessibility ? "已授权" : "未授权")    后台亮度键  \(mediaKeys ? "可用" : "不可用")",
                "本次运行  \(topology.events) 条通知，\(topology.batches) 批，\(topology.safetyChecks) 次防黑屏检查，\(topology.fullRefreshes) 次拓扑检查触发的完整刷新，\(topology.ddcInvalidations) 次 DDC 重置"
            ]
            for screen in screens {
                let source = screen.builtin ? "内建" : (screen.isolated ? "独立 UUID" : (screen.hasSerial ? "序列号" : "型号"))
                lines.append("ID \(screen.id) · \(screen.name) · \(screen.active ? "启用" : "停用") · \(source) · \(screen.pipe ?? "—") · \(screen.binding)")
            }
            let labels = ["matched": "一致", "mismatch": "有差异", "unavailable": "未读到背光",
                          "changing": "正在变化，稍后复测", "software": "软件调光"]
            for row in backlights {
                let target = row.targetPercent.map { "\($0)%" } ?? "不控制"
                let actual = row.measuredPercent.map { "\($0)%" } ?? "未读取"
                lines.append("\(row.name) · \(row.mode)   滑块 \(row.sliderPercent)%   背光目标 \(target)   硬件回读 \(actual)   \(labels[row.result] ?? row.result)")
            }
            return lines.joined(separator: "\n") + "\n"
        }
    }

    static func run(json: Bool) -> ControlIPCResponse {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let (active, sleep, revision) = DispatchQueue.main.sync {
            (DisplayManager.shared.fastDisplaysSnapshot.filter(\.isActive),
             TopologyCoordinator.shared.sleeping, TopologyCoordinator.shared.revision)
        }
        var readings = [String: Double]()
        if !sleep {
            for d in active where !d.isBuiltin {
                if let live = AppleSiliconDDC.shared.diagnosticBrightness(d) { readings[d.uuid] = live }
            }
        }
        let report: Report? = DispatchQueue.main.sync {
            let topology = TopologyCoordinator.shared
            let manager = DisplayManager.shared
            guard revision == topology.revision,
                  active.map(\.uuid) == manager.fastDisplaysSnapshot.filter(\.isActive).map(\.uuid) else { return nil }
            let rows = active.filter { !$0.isBuiltin }.map { d in
                let age = AppleSiliconDDC.shared.secondsSinceLastBrightnessWrite(
                    vendor: d.vendor, model: d.model, serial: d.serial, routeID: d.routeID)
                return Backlight(name: d.name, tuning: manager.currentTuning(for: d.uuid, fallback: d.tuning),
                                 hdr: d.preferHDR, observed: readings[d.uuid],
                                 changing: AmbientLightSyncEngine.shared.isAnimating(uuid: d.uuid) || age < 1.5)
            }
            return Report(version: DisplaySwitchEntry.version,
                          pid: getpid(), sleeping: sleep, active: sleep ? [] : active.map(\.name),
                          mediaKeys: MediaKeyEventTap.shared.canCaptureMediaKeysInBackground,
                          accessibility: AXIsProcessTrusted(), topology: topology.stats,
                          screens: manager.fastDisplaysSnapshot.map(Screen.init), backlights: sleep ? [] : rows)
        }
        guard let report else {
            return ControlIPCResponse(exitCode: 1, stdout: "", stderr: "读数期间屏幕发生变化，请稍后复测。\n")
        }
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(report) else {
                return ControlIPCResponse(exitCode: 1, stdout: "", stderr: "诊断结果编码失败。\n")
            }
            return ControlIPCResponse(exitCode: 0, stdout: String(decoding: data, as: UTF8.self) + "\n", stderr: "")
        }
        return ControlIPCResponse(exitCode: 0, stdout: report.formatted(), stderr: "")
    }
}
