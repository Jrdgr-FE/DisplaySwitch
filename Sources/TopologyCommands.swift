import Foundation

/// The same switch operation is used from a standalone CLI and from the daemon. Only the IPC
/// worker waits for the answer. The daemon runs the same nonblocking path as the menu bar.
enum TopologyCommand {
    case switchDisplay(Bool?, String)
    case restore
    case preset(String)

    init?(_ args: [String]) {
        let query = args.dropFirst().joined(separator: " ")
        switch args.first?.lowercased() {
        case "toggle": self = .switchDisplay(nil, query)
        case "on", "enable", "connect": self = .switchDisplay(true, query)
        case "off", "disable", "disconnect": self = .switchDisplay(false, query)
        case "restore", "all-on", "reset": self = .restore
        case "preset", "presets":
            guard args.count > 1, ["apply", "load"].contains(args[1].lowercased()) else { return nil }
            self = .preset(args.dropFirst(2).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }

    private final class Reply {
        private let signal = DispatchSemaphore(value: 0)
        private var response: ControlIPCResponse?

        // Only the main queue writes the result, before signaling.
        func finish(_ message: String, success: Bool = true) {
            guard response == nil else { return }
            response = ControlIPCResponse(exitCode: success ? 0 : 1,
                                          stdout: success ? message + "\n" : "",
                                          stderr: success ? "" : message + "\n")
            signal.signal()
        }

        func receive(standalone: Bool) -> ControlIPCResponse {
            let deadline: DispatchTime = standalone ? .now() : .now() + .seconds(10)
            guard signal.wait(timeout: deadline) == .success, let response else {
                return ControlIPCResponse(exitCode: 1, stdout: "", stderr: "未能确认切换结果，未重复执行。\n")
            }
            return response
        }
    }

    func execute(standalone: Bool) -> ControlIPCResponse {
        let reply = Reply()
        if standalone {
            begin(standalone: true, reply: reply)
        } else {
            dispatchPrecondition(condition: .notOnQueue(.main))
            DispatchQueue.main.async { self.begin(standalone: false, reply: reply) }
        }
        return reply.receive(standalone: standalone)
    }

    private func begin(standalone: Bool, reply: Reply) {
        let manager = DisplayManager.shared
        do {
            switch self {
            case .switchDisplay(let requested, let query):
                let list = manager.refreshDisplays(reloadDisk: standalone)
                let target = try manager.resolveDisplay(matching: query.isEmpty ? nil : query, in: list)
                let enabled = requested ?? !target.isActive
                if target.isActive == enabled {
                    reply.finish("\(target.name) 已处于\(enabled ? "点亮" : "软断开")状态。")
                    return
                }
                try manager.setDisplay(target, enabled: enabled, allowBlockingWait: standalone) { confirmed in
                    guard confirmed else {
                        reply.finish("未确认「\(target.name)」的切换结果，请查看 display-switch status。", success: false)
                        return
                    }
                    manager.setQuickTarget(uuid: target.uuid)
                    reply.finish("\(enabled ? "已重新点亮" : "已软断开")「\(target.name)」(ID=\(target.displayID))")
                }
            case .restore:
                _ = manager.restoreAllDisplays(resetVisualLUT: true, reason: "cli-restore", allowBlockingWait: standalone) { count in
                    restoreSystemBrightnessSymbolicHotKeys()
                    let active = !manager.fetchRealActiveDisplayIDs().isEmpty
                    reply.finish(active ? "已重置色彩表，共唤醒 \(count) 块屏幕。" : "仍未发现点亮的物理屏幕。", success: active)
                }
            case .preset(let name):
                guard let matched = CLIRunner.matchPreset(named: name, in: manager.savedPresets) else {
                    throw DisplayActionError.presetNotFound(name)
                }
                try manager.applyWorkspacePreset(matched, allowBlockingWait: standalone) { completed in
                    reply.finish(completed ? "已执行工作流预设「\(matched.name)」。" : "预设未能完整执行，请检查当前屏幕状态。",
                                 success: completed)
                }
            }
        } catch {
            reply.finish(error.localizedDescription, success: false)
        }
    }
}
