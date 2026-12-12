import AppKit
import CoreGraphics
import Foundation
import QuartzCore

// MARK: - 1. Native-Style 16-Chiclet Segmented OSD HUD (Targeted to Active Display)

enum OSDStyleMode: String, Codable, CaseIterable {
    case enhanced = "enhanced"
    case appleSystem = "native"

    var label: String {
        switch self {
        case .enhanced: return "增强毛玻璃 16 格 OSD（带屏幕名）"
        case .appleSystem: return "macOS 原装系统图标 OSD"
        }
    }
}

enum DimmingBadgeTone {
    case hardware
    case hybrid
    case software
    case hdrHardware
    case hdrProtected
}

final class ModernOSDHUD {
    static let hudCornerRadius: CGFloat = 16

    /// Stretchable rounded-rect mask used by `NSVisualEffectView.maskImage` (clips blur + shadow shape correctly).
    static let roundedMaskImage: NSImage = {
        let r = hudCornerRadius
        let edge = r * 2 + 1
        let img = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        img.resizingMode = .stretch
        return img
    }()
    static let shared = ModernOSDHUD()

    static func dimmingModeBadge(
        isBuiltin: Bool,
        preferHDR: Bool,
        mode: BrightnessControlMode,
        ddcResponsive: Bool
    ) -> (label: String, tone: DimmingBadgeTone) {
        if isBuiltin {
            return preferHDR ? ("HDR · 原生背光", .hdrHardware) : ("原生背光", .hardware)
        }
        if preferHDR {
            return ddcResponsive ? ("HDR · 硬件背光", .hdrHardware) : ("HDR 保护中", .hdrProtected)
        }
        switch mode {
        case .hardware:
            return ddcResponsive ? ("硬件背光", .hardware) : ("未确认", .hdrProtected)
        case .combined:
            return ddcResponsive ? ("混合", .hybrid) : ("软件", .software)
        case .software:
            return ("软件", .software)
        }
    }

    private final class HUDInstance {
        let window: NSPanel
        let iconView: NSImageView
        let titleField: NSTextField
        let valueField: NSTextField
        let modeTagContainer: NSView
        let modeTagField: NSTextField
        let chicletsContainer: NSView
        let chicletFillLayers: [CALayer]
        var hideWorkItem: DispatchWorkItem?
        var showToken: UInt64 = 0

        init(
            window: NSPanel,
            iconView: NSImageView,
            titleField: NSTextField,
            valueField: NSTextField,
            modeTagContainer: NSView,
            modeTagField: NSTextField,
            chicletsContainer: NSView,
            chicletFillLayers: [CALayer]
        ) {
            self.window = window
            self.iconView = iconView
            self.titleField = titleField
            self.valueField = valueField
            self.modeTagContainer = modeTagContainer
            self.modeTagField = modeTagField
            self.chicletsContainer = chicletsContainer
            self.chicletFillLayers = chicletFillLayers
        }
    }

    private var instances: [CGDirectDisplayID: HUDInstance] = [:]

    private let chicletCount = 16
    private let osdMgrClass: AnyClass?
    private let selSharedMgr = NSSelectorFromString("sharedManager")
    private let selShowChiclets = NSSelectorFromString("showImage:onDisplayID:priority:msecUntilFade:filledChiclets:totalChiclets:locked:")

    private init() {
        _ = dlopen("/System/Library/PrivateFrameworks/OSD.framework/OSD", RTLD_NOW)
        self.osdMgrClass = NSClassFromString("OSDManager")
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.pruneDisconnectedInstances()
        }
    }

    private func pruneDisconnectedInstances() {
        guard !instances.isEmpty else { return }
        let liveIDs = Set(NSScreen.screens.compactMap {
            $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        })
        for (did, inst) in Array(instances) where did != 0 && !liveIDs.contains(did) {
            inst.hideWorkItem?.cancel()
            inst.hideWorkItem = nil
            inst.window.orderOut(nil)
            instances.removeValue(forKey: did)
        }
    }

    /// Computes dynamic HUD window size & title width so progress HUDs keep 308pt width while status-only
    /// toasts expand cleanly (up to `maxWidth`) instead of truncating Chinese copy at 196pt.
    static func computeLayout(
        title: String,
        hasProgress: Bool,
        hasValueText: Bool,
        screenWidth: CGFloat,
        hasModeTag: Bool = false
    ) -> (width: CGFloat, height: CGFloat, titleWidth: CGFloat) {
        let baseW: CGFloat = 308
        let height: CGFloat = hasProgress ? (hasModeTag ? 84 : 72) : (hasModeTag ? 66 : 50)
        let rightReserve: CGFloat = hasValueText ? 68 : 18
        if hasProgress || hasValueText {
            return (baseW, height, baseW - 46 - rightReserve)
        }
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let measured = ceil((title as NSString).size(withAttributes: [.font: font]).width) + 6
        let maxW = max(baseW, min(440, screenWidth - 48))
        let desiredW = max(baseW, min(maxW, 46 + measured + rightReserve))
        return (desiredW, height, desiredW - 46 - rightReserve)
    }

    func showNativeSystemOSD(graphic: Int64, progress: Double, onDisplayID displayID: CGDirectDisplayID) -> Bool {
        if !Thread.isMainThread {
            return DispatchQueue.main.sync {
                self.showNativeSystemOSD(graphic: graphic, progress: progress, onDisplayID: displayID)
            }
        }
        guard let cls = osdMgrClass,
              let classMethod = class_getClassMethod(cls, selSharedMgr) else { return false }
        typealias SharedFn = @convention(c) (AnyClass, Selector) -> AnyObject?
        guard let mgr = unsafeBitCast(method_getImplementation(classMethod), to: SharedFn.self)(cls, selSharedMgr),
              let instMethod = class_getInstanceMethod(type(of: mgr), selShowChiclets) else { return false }

        typealias ShowFn = @convention(c) (AnyObject, Selector, Int64, UInt32, UInt32, UInt32, UInt32, UInt32, Bool) -> Void
        let total: UInt32 = 1600
        let filled = UInt32(max(0, min(Double(total), (progress * Double(total)).rounded())))
        unsafeBitCast(method_getImplementation(instMethod), to: ShowFn.self)(
            mgr, selShowChiclets, graphic, displayID, 0x1F4, 1000, filled, total, false
        )
        return true
    }

    func show(
        symbol: String,
        title: String,
        progress: Double? = nil,
        valueText: String? = nil,
        modeTag: String? = nil,
        onDisplayID: CGDirectDisplayID? = nil
    ) {
        if !Thread.isMainThread {
            DispatchQueue.main.async {
                self.show(symbol: symbol, title: title, progress: progress, valueText: valueText, modeTag: modeTag, onDisplayID: onDisplayID)
            }
            return
        }

        // Position HUD right on the specific display being adjusted (one independent HUD panel per display so .allDisplays never clobbers!)
        let targetScreen: NSScreen? = {
            if let did = onDisplayID,
               let matched = NSScreen.screens.first(where: {
                   ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == did
               }) {
                return matched
            }
            let mouseLoc = NSEvent.mouseLocation
            return NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) })
                ?? NSScreen.main
                ?? NSScreen.screens.first
        }()

        let resolvedDisplayID: CGDirectDisplayID = onDisplayID
            ?? (targetScreen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID)
            ?? 0

        let inst = ensureInstance(for: resolvedDisplayID)
        let win = inst.window
        let isDarkUI = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let primaryColor: NSColor = isDarkUI ? .white : NSColor.black.withAlphaComponent(0.85)
        let secondaryColor: NSColor = isDarkUI ? NSColor.white.withAlphaComponent(0.88) : NSColor.black.withAlphaComponent(0.62)
        let slotColor: NSColor = isDarkUI ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.12)
        let fillColor: NSColor = isDarkUI ? .white : NSColor.black.withAlphaComponent(0.78)
        if let effect = win.contentView as? NSVisualEffectView {
            effect.layer?.borderColor = (isDarkUI ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.10)).cgColor
        }
        inst.titleField.textColor = primaryColor
        inst.valueField.textColor = secondaryColor
        inst.modeTagField.textColor = primaryColor
        for slot in inst.chicletsContainer.subviews {
            slot.layer?.backgroundColor = slotColor.cgColor
        }

        let isXDR = (progress ?? 0) > 1.01
        let symbolImage = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            ?? NSImage(systemSymbolName: "display", accessibilityDescription: title)
        if let img = symbolImage {
            let cfg = NSImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
            inst.iconView.image = img.withSymbolConfiguration(cfg)
            inst.iconView.contentTintColor = isXDR ? .systemYellow : primaryColor
        } else {
            inst.iconView.image = nil
        }

        let screenW = targetScreen?.visibleFrame.width ?? 1440
        let cleanModeTag = modeTag?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasModeTag = (cleanModeTag?.isEmpty == false)
        let layout = Self.computeLayout(
            title: title,
            hasProgress: progress != nil,
            hasValueText: valueText != nil,
            screenWidth: screenW,
            hasModeTag: hasModeTag
        )

        inst.titleField.stringValue = title
        inst.valueField.stringValue = valueText ?? ""
        inst.valueField.isHidden = (valueText == nil)

        if let sf = targetScreen?.visibleFrame {
            let origin = NSPoint(x: sf.midX - layout.width / 2, y: sf.minY + 58)
            win.setFrame(NSRect(origin: origin, size: NSSize(width: layout.width, height: layout.height)), display: false)
        } else {
            win.setContentSize(NSSize(width: layout.width, height: layout.height))
        }

        // Keep icon/title/value/mode-tag crisp and properly centered in progress, mode-tag, and toast layouts
        let iconY: CGFloat
        let textY: CGFloat
        if progress != nil {
            iconY = hasModeTag ? 46 : (layout.height - 35)
            textY = hasModeTag ? 51 : (layout.height - 33)
        } else {
            iconY = hasModeTag ? 26 : ((layout.height - 22) * 0.5)
            textY = hasModeTag ? 35 : ((layout.height - 19) * 0.5)
        }
        inst.iconView.frame = NSRect(x: 18, y: iconY, width: 22, height: 22)
        inst.titleField.frame = NSRect(x: 46, y: textY, width: layout.titleWidth, height: 19)
        inst.valueField.frame = NSRect(x: layout.width - 66, y: textY, width: 48, height: 19)

        if let tag = cleanModeTag, !tag.isEmpty {
            let tagFont = NSFont.systemFont(ofSize: 10, weight: .semibold)
            let measured = ceil((tag as NSString).size(withAttributes: [.font: tagFont]).width)
            // NSTextField labels need ~4pt extra width or they truncate ("硬件背光" became "硬件...")
            let pillW = min(layout.width - 64, max(36, measured + 18))
            let pillY: CGFloat = (progress != nil) ? 29 : 13
            inst.modeTagContainer.frame = NSRect(x: 46, y: pillY, width: pillW, height: 17)
            inst.modeTagField.frame = NSRect(x: 6, y: 1.5, width: pillW - 10, height: 14)
            inst.modeTagField.stringValue = tag
            let pillBG: NSColor
            if tag.contains("HDR 保护") {
                pillBG = NSColor.systemOrange.withAlphaComponent(0.30)
            } else if tag.contains("HDR") {
                pillBG = NSColor.systemPurple.withAlphaComponent(0.34)
            } else if tag.contains("硬件") || tag.contains("原生") {
                pillBG = NSColor.systemGreen.withAlphaComponent(0.24)
            } else if tag.contains("混合") {
                pillBG = NSColor.systemBlue.withAlphaComponent(0.28)
            } else {
                pillBG = NSColor.white.withAlphaComponent(0.14)
            }
            inst.modeTagContainer.layer?.backgroundColor = pillBG.cgColor
            inst.modeTagContainer.isHidden = false
        } else {
            inst.modeTagContainer.isHidden = true
        }

        if let p = progress {
            inst.chicletsContainer.frame = NSRect(x: 18, y: 14, width: layout.width - 36, height: 7)
            inst.chicletsContainer.isHidden = false
            let normalized = max(0.0, min(1.0, p))
            let activeUnits = normalized * Double(chicletCount)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for i in 0..<chicletCount {
                let layer = inst.chicletFillLayers[i]
                let unitFill = max(0.0, min(1.0, activeUnits - Double(i)))
                let parentBounds = layer.superlayer?.bounds ?? CGRect(x: 0, y: 0, width: 13, height: 7)
                layer.frame = CGRect(x: 0, y: 0, width: parentBounds.width * CGFloat(unitFill), height: parentBounds.height)
                layer.backgroundColor = isXDR ? NSColor.systemYellow.cgColor : fillColor.cgColor
            }
            CATransaction.commit()
        } else {
            inst.chicletsContainer.isHidden = true
        }

        inst.showToken &+= 1
        let activeToken = inst.showToken
        inst.hideWorkItem?.cancel()

        // Cancel any in-flight fade-out cleanly before displaying
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        win.animator().alphaValue = 1.0
        NSAnimationContext.endGrouping()
        win.alphaValue = 1.0
        win.orderFrontRegardless()
        // Rebuild the shadow from the rounded content so it doesn't keep the square outline of the frame
        win.invalidateShadow()

        let item = DispatchWorkItem { [weak self] in
            guard let self, let current = self.instances[resolvedDisplayID], current.showToken == activeToken else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                current.window.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                DispatchQueue.main.async {
                    guard let self, let latest = self.instances[resolvedDisplayID], latest.showToken == activeToken else { return }
                    latest.window.orderOut(nil)
                }
            })
        }
        inst.hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.25, execute: item)
    }

    private func ensureInstance(for displayID: CGDirectDisplayID) -> HUDInstance {
        if let existing = instances[displayID] {
            return existing
        }
        let rect = NSRect(x: 0, y: 0, width: 308, height: 72)
        let panel = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = true
        // Must NOT use .statusBar (25), which can cause macOS MenuBarAgent to pin the menu bar visible in Fullscreen!
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        let effect = NSVisualEffectView(frame: rect)
        effect.autoresizingMask = [.width, .height]
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        // Follow the system light/dark appearance (colors are re-applied on every show)
        effect.appearance = nil
        // maskImage clips the behind-window blur itself (WindowServer); layer.cornerRadius alone left 4 square light corners
        effect.maskImage = Self.roundedMaskImage
        effect.wantsLayer = true
        effect.layer?.cornerRadius = Self.hudCornerRadius
        effect.layer?.borderWidth = 0.5
        effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        let iv = NSImageView(frame: NSRect(x: 18, y: rect.height - 35, width: 22, height: 22))
        effect.addSubview(iv)

        let tf = NSTextField(labelWithString: "")
        tf.frame = NSRect(x: 46, y: rect.height - 33, width: 196, height: 19)
        tf.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        tf.textColor = .white
        tf.lineBreakMode = .byTruncatingTail
        effect.addSubview(tf)

        let vf = NSTextField(labelWithString: "")
        vf.frame = NSRect(x: rect.width - 66, y: rect.height - 33, width: 48, height: 19)
        vf.alignment = .right
        vf.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        vf.textColor = NSColor.white.withAlphaComponent(0.88)
        effect.addSubview(vf)

        let modeTagContainer = NSView(frame: NSRect(x: 46, y: 29, width: 64, height: 17))
        modeTagContainer.wantsLayer = true
        modeTagContainer.layer?.cornerRadius = 5.5
        modeTagContainer.layer?.masksToBounds = true
        modeTagContainer.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        modeTagContainer.isHidden = true

        let modeTagField = NSTextField(labelWithString: "")
        modeTagField.frame = NSRect(x: 6, y: 1.5, width: 52, height: 14)
        modeTagField.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        modeTagField.textColor = NSColor.white.withAlphaComponent(0.88)
        modeTagField.lineBreakMode = .byTruncatingTail
        modeTagContainer.addSubview(modeTagField)
        effect.addSubview(modeTagContainer)

        // 16-chiclet Apple-style segmented bar
        let totalBarW: CGFloat = rect.width - 36
        let gap: CGFloat = 3.0
        let chicletW = (totalBarW - gap * CGFloat(chicletCount - 1)) / CGFloat(chicletCount)
        let chicletH: CGFloat = 7.0
        let container = NSView(frame: NSRect(x: 18, y: 14, width: totalBarW, height: chicletH))
        container.autoresizingMask = [.maxYMargin]

        var fills: [CALayer] = []
        for i in 0..<chicletCount {
            let x = CGFloat(i) * (chicletW + gap)
            let slot = NSView(frame: NSRect(x: x, y: 0, width: chicletW, height: chicletH))
            slot.wantsLayer = true
            slot.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
            slot.layer?.cornerRadius = 2.0
            slot.layer?.masksToBounds = true

            let fill = CALayer()
            fill.backgroundColor = NSColor.white.cgColor
            fill.frame = CGRect(x: 0, y: 0, width: 0, height: chicletH)
            slot.layer?.addSublayer(fill)
            fills.append(fill)
            container.addSubview(slot)
        }

        effect.addSubview(container)
        panel.contentView = effect

        let inst = HUDInstance(
            window: panel,
            iconView: iv,
            titleField: tf,
            valueField: vf,
            modeTagContainer: modeTagContainer,
            modeTagField: modeTagField,
            chicletsContainer: container,
            chicletFillLayers: fills
        )
        instances[displayID] = inst
        return inst
    }
}

// MARK: - 2. BlackOut Screen Curtain (Pitch-Black Dimming Without Moving Windows)

final class BlackOutWindow: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape key
            onEscape?()
        } else {
            super.keyDown(with: event)
        }
    }
}

private final class BlackOutContentView: NSView {
    var onDismiss: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            onDismiss?()
        } else {
            window?.makeKey()
            window?.makeFirstResponder(self)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape key
            onDismiss?()
        }
    }
}

final class BlackOutController {
    static let shared = BlackOutController()
    private var windows: [CGDirectDisplayID: BlackOutWindow] = [:]
    private var localEscMonitor: Any?
    private var globalEscMonitor: Any?

    /// AppKit's `NSPanel(contentRect:..., screen: screen)` interprets `contentRect` relative to `screen.frame.origin`!
    /// Passing global `screen.frame` with `screen: screen` double-offsets secondary monitors off-screen.
    static func localContentRect(forScreenFrame screenFrame: NSRect) -> NSRect {
        NSRect(origin: .zero, size: screenFrame.size)
    }

    private init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.reconcileScreenChanges()
        }
    }

    private func reconcileScreenChanges() {
        guard !windows.isEmpty else { return }
        var screenFrames: [CGDirectDisplayID: NSRect] = [:]
        for s in NSScreen.screens {
            if let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                screenFrames[id] = s.frame
            }
        }
        for (id, win) in Array(windows) {
            if let newFrame = screenFrames[id] {
                win.setFrame(newFrame, display: true)
            } else {
                disableBlackOut(for: id)
            }
        }
    }

    private func syncEscMonitor() {
        if windows.isEmpty {
            if let mon = localEscMonitor {
                NSEvent.removeMonitor(mon)
                localEscMonitor = nil
            }
            if let gMon = globalEscMonitor {
                NSEvent.removeMonitor(gMon)
                globalEscMonitor = nil
            }
        } else {
            if localEscMonitor == nil {
                localEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    if event.keyCode == 53, let self, !self.windows.isEmpty {
                        self.disableAll()
                        DisplayManager.shared.notifyLightUIUpdate()
                        return nil
                    }
                    return event
                }
            }
            // Also allow Esc when cursor is hovering on a blacked-out display even if another app is active
            // (never hijacks Esc while user is working on a lit display!).
            if globalEscMonitor == nil {
                globalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard event.keyCode == 53, let self, !self.windows.isEmpty else { return }
                    let mouseLoc = NSEvent.mouseLocation
                    if let (did, _) = self.windows.first(where: { NSMouseInRect(mouseLoc, $0.value.frame, false) }) {
                        DispatchQueue.main.async {
                            self.disableBlackOut(for: did)
                            DisplayManager.shared.notifyLightUIUpdate()
                        }
                    }
                }
            }
        }
    }

    func isBlackedOut(_ displayID: CGDirectDisplayID) -> Bool {
        windows[displayID] != nil
    }

    func toggleBlackOut(for displayID: CGDirectDisplayID, allowSingleScreen: Bool = false) -> Bool {
        if isBlackedOut(displayID) {
            disableBlackOut(for: displayID)
            return false
        } else {
            let nonBlackedScreens = NSScreen.screens.filter { s in
                guard let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
                return id != displayID && !isBlackedOut(id)
            }
            if nonBlackedScreens.isEmpty && !allowSingleScreen {
                return false
            }
            enableBlackOut(for: displayID)
            return true
        }
    }

    func enableBlackOut(for displayID: CGDirectDisplayID) {
        guard windows[displayID] == nil,
              let screen = NSScreen.screens.first(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
              }) else { return }

        let win = BlackOutWindow(
            contentRect: Self.localContentRect(forScreenFrame: screen.frame),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        win.setFrame(screen.frame, display: true)
        win.backgroundColor = .black
        win.isOpaque = true
        win.hasShadow = false
        win.level = .screenSaver
        win.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]

        let dismissAction: () -> Void = { [weak self] in
            self?.disableBlackOut(for: displayID)
            DisplayManager.shared.notifyLightUIUpdate()
        }
        win.onEscape = dismissAction

        let view = BlackOutContentView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.autoresizingMask = [.width, .height]
        view.onDismiss = dismissAction
        win.contentView = view
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(view)
        windows[displayID] = win
        syncEscMonitor()
    }

    func disableBlackOut(for displayID: CGDirectDisplayID) {
        windows.removeValue(forKey: displayID)?.orderOut(nil)
        syncEscMonitor()
    }

    func disableAll() {
        for win in windows.values {
            win.orderOut(nil)
        }
        windows.removeAll()
        syncEscMonitor()
    }
}
