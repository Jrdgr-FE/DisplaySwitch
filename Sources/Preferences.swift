import AppKit
import SwiftUI
import ApplicationServices

enum PreferencesPage: String, CaseIterable, Identifiable {
    case general = "通用"
    case keyboard = "键盘与快捷键"
    case light = "亮度与色温"
    case workspace = "工位与预设"
    case recovery = "检测与恢复"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .keyboard: return "keyboard"
        case .light: return "sun.max"
        case .workspace: return "rectangle.3.group"
        case .recovery: return "stethoscope"
        }
    }
}

final class SettingsNavigation: ObservableObject {
    @Published var page: PreferencesPage
    init(_ page: PreferencesPage = .general) { self.page = page }

    func move(_ step: Int) {
        let pages = PreferencesPage.allCases
        guard let i = pages.firstIndex(of: page), pages.indices.contains(i + step) else { return }
        page = pages[i + step]
    }
}

private final class SettingsWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        if attachedSheet == nil { performClose(sender) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "w", attachedSheet == nil {
            performClose(nil)
            return true
        }
        if let editor = firstResponder as? NSTextView,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers {
            case "a": editor.selectAll(nil)
            case "x": editor.cut(nil)
            case "c": editor.copy(nil)
            case "v": editor.paste(nil)
            case "z": editor.undoManager?.undo()
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Retain only the selected page when closed. No settings timers or background sensor polling.
final class PreferencesPresenter: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let navigation = SettingsNavigation()
    static let size = NSSize(width: 678, height: 462)

    static func makeWindow(_ navigation: SettingsNavigation) -> NSWindow {
        let w = SettingsWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                               styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                               backing: .buffered, defer: false)
        w.title = "屏幕管家设置"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.isMovableByWindowBackground = true
        let host = NSHostingController(rootView: PreferencesView(navigation: navigation))
        host.sizingOptions = [.preferredContentSize]
        // The sidebar already reserves space for window controls.
        if #available(macOS 13.3, *) { host.safeAreaRegions = [] }
        w.contentViewController = host
        w.setContentSize(Self.size)
        return w
    }

    func show(_ page: PreferencesPage? = nil) {
        if let page, window?.attachedSheet == nil { navigation.page = page }
        if window == nil {
            let w = Self.makeWindow(navigation)
            w.delegate = self
            w.center()
            w.setFrameAutosaveName("DisplaySwitchSettings")
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { window = nil }
}

extension KeyRoutingTargetMode {
    var shortTitle: String {
        switch self {
        case .mouseCursor: return "跟随指针"
        case .focusedWindow: return "跟随焦点窗口"
        case .allDisplays: return "所有显示器"
        }
    }
}

extension BrightnessControlMode {
    var shortTitle: String {
        switch self {
        case .hardware: return "硬件背光"
        case .combined: return "混合调光"
        case .software: return "软件调光"
        }
    }
}

struct PreferencesView: View {
    @ObservedObject var navigation: SettingsNavigation
    @ObservedObject private var manager = DisplayManager.shared
    @Environment(\.colorScheme) private var scheme
    @LocalViewState private var login = LaunchAgentManager.isEnabled
    @LocalViewState private var trusted = AXIsProcessTrusted()
    @LocalViewState private var illuminance: Double?
    @LocalViewState private var presetName = ""
    @LocalViewState private var locationName = ""
    @LocalViewState private var message: String?
    @LocalViewState private var confirmation: Confirmation?
    @LocalViewState private var hover: PreferencesPage?

    private struct Confirmation: Identifiable {
        let id = UUID()
        let title: String
        let detail: String
        let action: String
        let perform: () -> Void
    }

    private var state: PersistedState { manager.state }
    private var accent: Color { .accentColor }
    private var page: PreferencesPage { navigation.page }
    private var targets: [ManagedDisplay] { manager.displays.filter { !$0.isMain } }
    private var externals: [ManagedDisplay] { manager.displays.filter { !$0.isBuiltin && $0.isActive } }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Text(page.rawValue)
                    .font(.system(size: 21, weight: .semibold))
                    .padding(.top, 34).padding(.bottom, 18).padding(.horizontal, 29)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        switch page {
                        case .general: general
                        case .keyboard: keyboard
                        case .light: light
                        case .workspace: workspace
                        case .recovery: recovery
                        }
                        if let message {
                            Text(message).font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true).padding(.top, 14)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 29).padding(.bottom, 22)
                }
                .id(page)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(scheme == .dark ? Color(white: 0.15) : Color(white: 0.992))
        }
        .frame(width: PreferencesPresenter.size.width, height: PreferencesPresenter.size.height)
        .ignoresSafeArea()
        .onAppear(perform: updateSnapshot)
        .onChange(of: page) { _ in message = nil; updateSnapshot() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            updateSnapshot()
        }
        .alert(item: $confirmation) { request in
            Alert(title: Text(request.title), message: Text(request.detail),
                  primaryButton: .destructive(Text(request.action), action: request.perform),
                  secondaryButton: .cancel(Text("取消")))
        }
    }

    private func updateSnapshot() {
        trusted = AXIsProcessTrusted()
        if page == .general { login = LaunchAgentManager.isEnabled }
        if page == .light { illuminance = AppleSiliconALSReader.shared.readCurrentLux() }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(PreferencesPage.allCases) { item in
                let selected = page == item
                Button {
                    navigation.page = item
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(selected ? accent : Color.secondary)
                            .frame(width: 20)
                        Text(item.rawValue).font(.system(size: 13, weight: selected ? .medium : .regular))
                        Spacer()
                    }
                    .padding(.horizontal, 11).frame(height: 34)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(selected ? accent.opacity(scheme == .dark ? 0.23 : 0.12)
                              : Color.primary.opacity(hover == item ? 0.05 : 0)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .onHover { inside in hover = inside ? item : nil }
                .onMoveCommand { direction in
                    if direction == .up { navigation.move(-1) }
                    if direction == .down { navigation.move(1) }
                }
            }
            Spacer()
            HStack(spacing: 6) {
                Image(systemName: "display.2")
                Text("屏幕管家")
                Spacer()
                if DisplaySwitchEntry.version != "unknown" {
                    Text(DisplaySwitchEntry.version).monospacedDigit().lineLimit(1)
                }
            }
            .font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 11)
        }
        .padding(.horizontal, 12).padding(.top, 49).padding(.bottom, 18)
        .frame(width: 181)
        .background(scheme == .dark ? Color(white: 0.115) : Color(red: 0.942, green: 0.946, blue: 0.956))
    }

    private func heading(_ label: String, first: Bool = false) -> some View {
        Text(label).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.top, first ? 0 : 22).padding(.bottom, 3)
    }

    private func row<Control: View>(_ title: String, detail: String? = nil,
                                    @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: .center, spacing: 15) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13))
                if let detail {
                    Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control()
        }
        .padding(.vertical, 9)
        .frame(minHeight: 42)
    }

    private func option(_ title: String, _ current: Bool, detail: String? = nil,
                        shortcut: String? = nil, change: @escaping (Bool) -> Void) -> some View {
        row(title, detail: detail) {
            if let shortcut {
                Text(shortcut).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            }
            Toggle(title, isOn: Binding(get: { current }, set: change))
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }

    private var general: some View {
        Group {
            heading("启动与退出", first: true)
            option("登录时启动屏幕管家", login) { next in
                do { try LaunchAgentManager.setEnabled(next); login = LaunchAgentManager.isEnabled; message = nil }
                catch { login = LaunchAgentManager.isEnabled; message = error.localizedDescription }
            }
            Divider()
            option("退出时点亮所有屏幕", state.restoreOnQuit, change: manager.setRestoreOnQuit)
            heading("屏幕提示")
            row("亮度与音量提示", detail: "调节时显示在对应屏幕上。") {
                Picker("提示样式", selection: Binding(get: { state.osdStyle ?? .enhanced }, set: manager.setOSDStyle)) {
                    Text("显示屏幕名称").tag(OSDStyleMode.enhanced)
                    Text("系统样式").tag(OSDStyleMode.appleSystem)
                }
                .labelsHidden().frame(width: 144)
            }
            heading("窗口")
            option("切换屏幕后移回屏幕外的窗口", state.rescueOffscreenWindowsEnabled ?? true,
                   change: manager.setWindowRescue)
            Divider()
            option("切换屏幕后刷新聚焦搜索", state.autoRefreshSpotlightEnabled ?? true,
                   change: manager.setSpotlightRefresh)
            Button("退出屏幕管家") { NSApp.terminate(nil) }
                .buttonStyle(.link).padding(.top, 18)
        }
    }

    private var keyboard: some View {
        Group {
            heading("功能键", first: true)
            option("使用键盘亮度键", state.nativeBrightnessKeysEnabled ?? true,
                   detail: "支持亮度键、F1 / F2 和 F14 / F15。") { next in
                manager.setNativeBrightnessKeysEnabled(next)
                MediaKeyEventTap.shared.refreshTap()
                GlobalHotkeyCenter.shared.refreshRegistrations()
            }
            Divider()
            option("用音量键调节显示器音箱", state.nativeVolumeKeysEnabled ?? true,
                   detail: "音频输出为支持音量控制的显示器时生效。") { next in
                manager.setNativeVolumeKeysEnabled(next)
                MediaKeyEventTap.shared.refreshTap()
            }
            heading("组合键")
            option("调高或调低亮度", state.brightnessHotkeysEnabled ?? true, shortcut: "⌃⌥⌘ ↑ / ↓") {
                manager.setBrightnessHotkeysEnabled($0)
                GlobalHotkeyCenter.shared.refreshRegistrations()
            }
            Divider()
            option("开关副屏", state.hotkeyEnabled, shortcut: "⌃⌥⌘ D") {
                manager.setHotkeyEnabled($0)
                GlobalHotkeyCenter.shared.refreshRegistrations()
            }
            Divider()
            row("目标屏幕", detail: "优先点亮已关闭的屏幕。") {
                if targets.count > 1 {
                    Picker("目标屏幕", selection: Binding(get: {
                        targets.first { $0.uuid == state.quickTargetUUID }?.uuid ?? targets.first?.uuid ?? ""
                    }, set: manager.setQuickTarget)) {
                        ForEach(targets) { Text($0.panelName).tag($0.uuid) }
                    }.labelsHidden().frame(width: 182)
                } else {
                    Text(targets.first?.panelName ?? "未连接副屏").foregroundStyle(.secondary)
                }
            }
            if !trusted {
                Button("允许辅助功能访问…") { MediaKeyEventTap.shared.requestAccessibilityPermissionPrompt() }
                    .buttonStyle(.link).padding(.top, 12)
            }
        }
    }

    private var light: some View {
        Group {
            heading("亮度调节", first: true)
            row("调节范围", detail: "适用于键盘及菜单栏滚轮。") {
                Picker("调节范围", selection: Binding(get: { state.keyRoutingMode ?? .mouseCursor },
                                                   set: manager.setKeyRoutingMode)) {
                    ForEach(KeyRoutingTargetMode.allCases, id: \.self) { Text($0.shortTitle).tag($0) }
                }.labelsHidden().frame(width: 151)
            }
            Divider()
            option("根据环境光调节外接屏", state.ambientLightFollowEnabled ?? true,
                   detail: "使用 Mac 的光线传感器，合盖时暂停。", change: manager.setAmbientLightFollowEnabled)
            if state.ambientLightFollowEnabled ?? true {
                row("环境光读数") {
                    Text(illuminance.map { String(format: "%.0f lux", $0) } ?? "暂无读数")
                        .foregroundStyle(.secondary).monospacedDigit()
                    Button { updateSnapshot() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).help("更新读数").accessibilityLabel("更新环境光读数")
                }
                ForEach(externals) { screen in
                    let offset = manager.ambientOffset(forHardwareKey: screen.hardwareKey) ?? 0
                    row(screen.panelName, detail: "亮度偏移") {
                        Text(String(format: "%+.0f%%", offset * 100)).monospacedDigit().foregroundStyle(.secondary)
                        Button("重置") { manager.resetAmbientOffset(for: screen) }.controlSize(.small)
                    }
                }
                if externals.count > 1 || (state.ambientBrightnessOffsets?.count ?? 0) > 1 {
                    Button("重置所有外接屏偏移…") {
                        confirmation = Confirmation(title: "重置所有外接屏偏移？", detail: "所有外接屏的自定义亮度偏移将被清除。",
                                                    action: "重置", perform: manager.resetAllAmbientOffsets)
                    }.buttonStyle(.link).padding(.top, 3)
                }
            }
            heading("色温")
            option("夜间自动调暖", state.autoCircadianWarmth ?? false,
                   detail: "18:00 开始调暖，次日 06:30 开始恢复。", change: manager.setAutoCircadianWarmth)
        }
    }

    private var workspace: some View {
        let bound = manager.currentBoundLocationProfile
        let name = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
        return Group {
            heading("自动工位", first: true)
            option("连接显示器时恢复工位", state.autoLocationProfilesEnabled ?? true,
                   detail: "恢复布局、分辨率和色温，保留当前亮度。", change: manager.setAutoLocationProfilesEnabled)
            Divider()
            if bound == nil {
                TextField("工位名称，可留空", text: $locationName).textFieldStyle(.roundedBorder)
                    .padding(.top, 10)
            }
            row(bound?.name ?? "当前布局尚未保存", detail: "当前工位") {
                if manager.canUndoLocationAutoProfile {
                    Button("撤销切换") {
                        message = manager.undoLastLocationAutoProfile() ? "已撤销工位切换" : "已超过撤销时间"
                    }.controlSize(.small)
                }
                if let bound {
                    Button {
                        confirmation = Confirmation(title: "移除此工位？", detail: bound.name, action: "移除") {
                            manager.deleteLocationAutoProfile(fingerprint: bound.id)
                        }
                    } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).accessibilityLabel("移除当前工位").help("移除当前工位")
                }
                Button(bound == nil ? "保存工位" : "更新布局") {
                    _ = manager.saveCurrentLocationAutoProfile(customName: bound == nil ? locationName : nil)
                    locationName = ""
                    message = "工位布局已保存"
                }.controlSize(.small)
            }
            heading("手动预设")
            row("保存当前画面", detail: "包含屏幕开关、布局、亮度和色温。") { EmptyView() }
            HStack {
                TextField("预设名称", text: $presetName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if !name.isEmpty { savePreset(name) } }
                Button("保存") { savePreset(name) }.disabled(name.isEmpty)
            }
            ForEach(manager.savedPresets) { preset in
                row(preset.name) {
                    Button("应用") {
                        do { try manager.applyWorkspacePreset(preset); message = "已应用预设" }
                        catch { message = error.localizedDescription }
                    }.controlSize(.small)
                    Button {
                        confirmation = Confirmation(title: "删除预设？", detail: preset.name, action: "删除") {
                            manager.deletePreset(id: preset.id)
                        }
                    } label: { Image(systemName: "trash") }.buttonStyle(.borderless).accessibilityLabel("删除预设")
                }
            }
            let otherLocations = manager.savedLocationProfiles.filter { $0.id != bound?.id }
            if !otherLocations.isEmpty {
                heading("其他工位")
                ForEach(otherLocations) { profile in
                    row(profile.name) {
                        Button("移除…") {
                            confirmation = Confirmation(title: "移除此工位？", detail: profile.name, action: "移除") {
                                manager.deleteLocationAutoProfile(fingerprint: profile.id)
                            }
                        }.controlSize(.small)
                    }
                }
            }
        }
    }

    private func savePreset(_ name: String) {
        let save = {
            _ = manager.saveCurrentWorkspacePreset(name: name)
            presetName = ""
            message = "预设已保存"
        }
        if manager.savedPresets.contains(where: { $0.name == name }) {
            confirmation = Confirmation(title: "替换同名预设？", detail: name, action: "替换", perform: save)
        } else { save() }
    }

    private var recovery: some View {
        Group {
            heading("显示器连接", first: true)
            row("检测显示器", detail: "接入新屏幕后没有显示时，可重新检测。") {
                Button("重新检测") {
                    SkyLightBridge.shared.redetectDisplays()
                    manager.scheduleRefreshDisplays(delayMs: 300)
                    message = "已请求系统重新检测显示器"
                }
            }
            Divider()
            row("系统显示器设置") {
                Button("打开…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            heading("恢复")
            row("移回屏幕外的窗口", detail: "将看不到的窗口移到可用屏幕。") {
                if trusted {
                    Button("移回窗口") {
                        OffscreenWindowRescuer.shared.rescueOffscreenWindows(reason: "preferences") {
                            message = "已移回 \($0) 个窗口"
                        }
                    }
                } else {
                    Button("授权辅助功能…") { MediaKeyEventTap.shared.requestAccessibilityPermissionPrompt() }
                }
            }
            Divider()
            row("点亮所有屏幕", detail: "保留当前亮度和色彩设置。") {
                Button("全部点亮") { _ = manager.restoreAllDisplays(resetVisualLUT: false, reason: "preferences") }
            }
            Divider()
            row("恢复默认画面", detail: "点亮所有屏幕，同时重置画面调节。") {
                Button("恢复默认…") {
                    confirmation = Confirmation(title: "恢复所有屏幕的默认画面？",
                        detail: "将点亮全部屏幕并重置画面调节。只需点亮时，请使用「全部点亮」。",
                        action: "恢复") { _ = manager.restoreAllDisplays() }
                }
            }
        }
    }
}

// The standalone Command Line Tools ship SwiftUI.State but do not include SwiftUIMacros.
typealias LocalViewState<Value> = SwiftUI.State<Value>
