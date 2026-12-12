import AppKit
import SwiftUI

extension CLIRunner {
    static func runNavigationTests(_ check: (Bool, String) -> Void) {
        let nav = SettingsNavigation()
        nav.move(-1)
        check(nav.page == .general && PreferencesPage.allCases.count == 5,
              "设置默认显示通用页，向上不会越界")
        for _ in 0...6 { nav.move(1) }
        check(nav.page == .recovery && Set(PreferencesPage.allCases.map(\.symbol)).count == 5,
              "设置键盘导航在最后一页停止，五个分类各有独立图标")
        let ui = PopoverUIModel.shared
        let old = ui.expandedUUID
        let section = ui.adjustmentPage
        defer { ui.expandedUUID = old; ui.adjustmentPage = section }
        ui.toggleDetails("panel-a")
        ui.adjustmentPage = .hardware
        ui.toggleDetails("panel-b")
        check(ui.expandedUUID == "panel-b" && ui.adjustmentPage == .picture,
              "同一时间只展开一块屏，切屏后回到画面页")
        ui.toggleDetails("panel-b")
        check(ui.expandedUUID == nil && AdjustmentPage.allCases.count == 3,
              "调节页可收起，画面、硬件与连接分别显示")
        check(Set(BrightnessControlMode.allCases.map(\.shortTitle)).count == 3 &&
              Set(KeyRoutingTargetMode.allCases.map(\.shortTitle)).count == 3,
              "调光方式与控制范围保留全部可选项")
    }

    /// Exercise mounted views, including size changes on the same hosting view.
    /// Never order a window on screen, send a hotkey or change the display configuration.
    static func checkPanelLayout(_ host: NSHostingView<ControlCenterPopoverView>,
                                 screens: [ManagedDisplay]) -> (Bool, String) {
        let ui = PopoverUIModel.shared
        let limit = ui.maxScrollAreaHeight
        let old = ui.expandedUUID
        let section = ui.adjustmentPage
        defer {
            ui.expandedUUID = old
            ui.adjustmentPage = section
            ui.maxScrollAreaHeight = limit
        }
        func measure() -> NSSize {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize
        }
        ui.maxScrollAreaHeight = 5000
        ui.expandedUUID = nil
        let base = measure()
        var ok = abs(base.width - 368) < 1 && base.height > 140
        var details = [String]()
        var sizes = [Int(base.height)]
        if let display = screens.first(where: { !$0.isBuiltin && $0.isActive }) ?? screens.first(where: \.isActive) {
            ui.toggleDetails(display.uuid)
            for tab in AdjustmentPage.allCases {
                ui.adjustmentPage = tab
                let expanded = measure()
                sizes.append(Int(expanded.height))
                if abs(expanded.width - base.width) >= 1 { details.append("width \(expanded.width)") }
                ok = ok && abs(expanded.width - base.width) < 1 && expanded.height > base.height
            }
            ui.maxScrollAreaHeight = 160
            let compact = measure()
            let cap = 160 + ui.estimatedNonScrollChromeHeight(for: screens)
            ok = ok && compact.height <= cap + 1 && compact.height > 160
            sizes.append(Int(compact.height))
            ui.maxScrollAreaHeight = 5000
            ui.toggleDetails(display.uuid)
            let restored = measure()
            sizes.append(Int(restored.height))
            ok = ok && abs(restored.height - base.height) <= 1
        }
        let nav = SettingsNavigation()
        let size = PreferencesPresenter.size
        let window = PreferencesPresenter.makeWindow(nav)
        guard let pane = window.contentView else { return (false, "无法加载设置窗口") }
        defer { window.orderOut(nil) }
        for page in PreferencesPage.allCases {
            nav.page = page
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            pane.layoutSubtreeIfNeeded()
            let fit = pane.fittingSize
            let expectedHeight: CGFloat
            if #available(macOS 13.3, *) { expectedHeight = size.height }
            else { expectedHeight = size.height + pane.safeAreaInsets.top }
            if abs(fit.width - size.width) >= 1 || abs(fit.height - expectedHeight) >= 1 ||
                abs(pane.bounds.width - size.width) >= 1 || abs(pane.bounds.height - size.height) >= 1 {
                details.append("\(page.rawValue) fit \(fit) bounds \(pane.bounds) safe \(pane.safeAreaInsets)")
                ok = false
            }
        }
        return (ok, "设置 5 页，面板高度 \(sizes) pt" + details.joined(separator: ", "))
    }
}
