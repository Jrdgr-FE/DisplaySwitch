import AppKit
import ApplicationServices
import CoreGraphics
import SwiftUI

// MARK: - Native AppKit Popup Menu Engine (Preserves 100% Custom SwiftUI Tile & Capsule Styling!)

final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(
        title: String,
        checked: Bool = false,
        symbolName: String? = nil,
        isHeader: Bool = false,
        destructive: Bool = false,
        handler: @escaping () -> Void = {}
    ) {
        self.handler = handler
        super.init(title: title, action: isHeader ? nil : #selector(invoke), keyEquivalent: "")
        if isHeader {
            self.isEnabled = false
            self.attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
            )
            if let symbolName, let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: title) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
                let configured = img.withSymbolConfiguration(cfg) ?? img
                configured.isTemplate = true
                self.image = configured
            }
        } else {
            self.target = self
            self.state = checked ? .on : .off
            if let symbolName, let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: title) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
                let configured = img.withSymbolConfiguration(cfg) ?? img
                configured.isTemplate = true
                self.image = configured
            }
            if destructive {
                self.attributedTitle = NSAttributedString(
                    string: title,
                    attributes: [
                        .font: NSFont.menuFont(ofSize: 13),
                        .foregroundColor: NSColor.systemRed
                    ]
                )
            }
        }
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func invoke() {
        handler()
    }
}

enum NativeMenuPresenter {
    static weak var controlPanel: NSWindow?

    static func popUp(_ items: [NSMenuItem]) {
        guard !items.isEmpty else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items {
            menu.addItem(item)
        }
        let mouseScreen = NSEvent.mouseLocation
        let targetWin: NSWindow? = {
            if let panel = controlPanel, panel.isVisible { return panel }
            if let key = NSApp.keyWindow, key.isVisible, !(key is BlackOutWindow) { return key }
            return nil
        }()
        if let win = targetWin, let contentView = win.contentView {
            let winPt = win.convertPoint(fromScreen: mouseScreen)
            let viewPt = contentView.convert(winPt, from: nil)
            // Respect AppKit vs flipped SwiftUI coordinate orientation so menu pops cleanly beneath cursor
            let yOffset: CGFloat = contentView.isFlipped ? 8 : -8
            menu.popUp(positioning: nil, at: NSPoint(x: viewPt.x - 10, y: viewPt.y + yOffset), in: contentView)
        } else {
            menu.popUp(positioning: nil, at: mouseScreen, in: nil)
        }
    }
}

// MARK: - Shared Lightweight UI State

final class PopoverUIModel: ObservableObject {
    static let shared = PopoverUIModel()
    var openSettings: ((PreferencesPage?) -> Void)?
    @Published var expandedUUID: String?
    func toggleDetails(_ uuid: String) {
        adjustmentPage = .picture
        expandedUUID = expandedUUID == uuid ? nil : uuid
    }
    @Published var adjustmentPage: AdjustmentPage = .picture
    var onContentResize: (() -> Void)?
    @Published var errorBannerText: String? = nil
    @Published var draggingUUID: String? = nil
    @Published var dragOffset: CGSize = .zero
    @Published var snappedDragOrigin: CGPoint? = nil
    @Published var scrubbingModeIdxByUUID: [String: Double] = [:]
    @Published var maxScrollAreaHeight: CGFloat = 680

    // High-frequency non-published interaction tracking (zero SwiftUI view-tree diff overhead!)
    var iconDragExceeded: Bool = false
    var isPanelScrollable: Bool = false
    var errorBannerToken: UInt64 = 0
    var lastHapticStepIdxByUUID: [String: Int] = [:]
    var lastCanvasSnapSide: DisplaySnapSide? = nil

    private init() {}

    // Header, footer, and vertical insets stay fixed. Display rows measure their own height.
    func estimatedNonScrollChromeHeight(for displays: [ManagedDisplay]) -> CGFloat {
        let canvas = displays.filter { $0.isActive && $0.mirroredMasterID == nil }.count >= 2
        return 98 + (canvas ? 103 : 0) + (errorBannerText == nil ? 0 : 56)
    }

    func resetTransientInteractions() {
        draggingUUID = nil
        dragOffset = .zero
        snappedDragOrigin = nil
        scrubbingModeIdxByUUID.removeAll()
        iconDragExceeded = false
        lastHapticStepIdxByUUID.removeAll()
        lastCanvasSnapSide = nil
    }
}

// MARK: - Native AppKit Zero-Macro Hover Highlight & Tactile ButtonStyle

private final class HoverTrackingNSView: NSView {
    var cornerRadius: CGFloat = 8
    var isCircle: Bool = false
    var isDarkMode: Bool = false {
        didSet { updateLayerAppearance(animated: false) }
    }
    private var isHovered: Bool = false
    private var trackingAreaRef: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Purely visual hover overlay — NEVER intercepts clicks or drags!
        return nil
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = isCircle ? min(bounds.width, bounds.height) * 0.5 : cornerRadius
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateLayerAppearance(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateLayerAppearance(animated: true)
    }

    private func updateLayerAppearance(animated: Bool) {
        let color: CGColor = isHovered
            ? (isDarkMode ? NSColor.white.withAlphaComponent(0.11).cgColor : NSColor.black.withAlphaComponent(0.065).cgColor)
            : NSColor.clear.cgColor
        if animated {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.12)
            layer?.backgroundColor = color
            CATransaction.commit()
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = color
            CATransaction.commit()
        }
    }
}

private struct HoverHighlightOverlay: NSViewRepresentable {
    let cornerRadius: CGFloat
    let isCircle: Bool
    let isDark: Bool

    func makeNSView(context: Context) -> HoverTrackingNSView {
        let v = HoverTrackingNSView()
        v.cornerRadius = cornerRadius
        v.isCircle = isCircle
        v.isDarkMode = isDark
        return v
    }

    func updateNSView(_ nsView: HoverTrackingNSView, context: Context) {
        nsView.cornerRadius = cornerRadius
        nsView.isCircle = isCircle
        nsView.isDarkMode = isDark
    }
}

struct ControlCenterInteractiveButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 9
    var isCircle: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        let isDark = (colorScheme == .dark)
        configuration.label
            .overlay(
                HoverHighlightOverlay(cornerRadius: cornerRadius, isCircle: isCircle, isDark: isDark)
                    .allowsHitTesting(false)
            )
            .scaleEffect(configuration.isPressed ? 0.965 : 1.0)
            .opacity(configuration.isPressed ? 0.85 : 1.0)
            .animation(.easeOut(duration: 0.11), value: configuration.isPressed)
    }
}

// MARK: - Native macOS Frosted Glass Vibrancy Surface

struct ControlCenterGlassBackdrop: NSViewRepresentable {
    static let cornerRadius: CGFloat = 16

    /// Stretchable rounded-rect mask. `NSVisualEffectView.maskImage` is applied by WindowServer to the behind-window blur
    /// itself; a SwiftUI `.clipShape` does NOT clip that blur, which left four light square corners outside the rounded edge.
    static let roundedMaskImage: NSImage = {
        let r = cornerRadius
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

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        v.isEmphasized = true
        v.maskImage = Self.roundedMaskImage
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = .popover
        nsView.blendingMode = .behindWindow
        nsView.state = .active
        if nsView.maskImage == nil {
            nsView.maskImage = Self.roundedMaskImage
        }
    }
}

// MARK: - Zero-Nesting Scroll-Wheel Router for Sliders (Never Hijacks Vertical ScrollView or Momentum Scroll!)

final class SliderScrollWheelRouter {
    static let shared = SliderScrollWheelRouter()

    private final class WeakTarget {
        weak var view: NSView?
        var sensitivity: Double
        var onDelta: (Double) -> Void

        init(view: NSView, sensitivity: Double, onDelta: @escaping (Double) -> Void) {
            self.view = view
            self.sensitivity = sensitivity
            self.onDelta = onDelta
        }
    }

    private var targets: [ObjectIdentifier: WeakTarget] = [:]
    private var localMonitor: Any?

    private init() {}

    func register(view: NSView, sensitivity: Double, onDelta: @escaping (Double) -> Void) {
        let id = ObjectIdentifier(view)
        targets[id] = WeakTarget(view: view, sensitivity: sensitivity, onDelta: onDelta)
        ensureMonitorInstalled()
    }

    func unregister(view: NSView) {
        targets.removeValue(forKey: ObjectIdentifier(view))
    }

    private func ensureMonitorInstalled() {
        guard localMonitor == nil else { return }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            guard let panel = NativeMenuPresenter.controlPanel,
                  panel.isVisible,
                  event.window === panel else {
                return event
            }
            // NEVER let trackpad momentum/inertia scrolling accidentally mutate brightness or color temp!
            guard event.momentumPhase.isEmpty else { return event }

            // Clean up any deallocated views opportunistically
            self.targets = self.targets.filter { $0.value.view != nil }

            let winLoc = event.locationInWindow
            for entry in self.targets.values {
                guard let v = entry.view,
                      v.window === panel,
                      !v.isHiddenOrHasHiddenAncestor else { continue }
                let localPt = v.convert(winLoc, from: nil)
                guard v.bounds.contains(localPt) else { continue }

                let dx = Double(event.scrollingDeltaX)
                let dy = Double(event.scrollingDeltaY)
                let horizontalDominant = abs(dx) > abs(dy) * 1.15
                let optionHeld = event.modifierFlags.contains(.option)

                // If panel is vertically scrollable, yield vertical scrolling cleanly to ScrollView!
                if PopoverUIModel.shared.isPanelScrollable && !horizontalDominant && !optionHeld {
                    return event
                }

                let axisDelta = horizontalDominant ? -dx : dy
                let factor = event.hasPreciseScrollingDeltas ? entry.sensitivity : (entry.sensitivity * 7.5)
                let scaled = axisDelta * factor
                if abs(scaled) >= 0.0008 {
                    entry.onDelta(scaled)
                    return nil
                }
            }
            return event
        }
    }
}

private final class SliderWheelAnchorNSView: NSView {
    var sensitivity: Double = 0.0032
    var onDelta: ((Double) -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func syncRegistration() {
        if let onDelta {
            SliderScrollWheelRouter.shared.register(view: self, sensitivity: sensitivity, onDelta: onDelta)
        } else {
            SliderScrollWheelRouter.shared.unregister(view: self)
        }
    }

    deinit {
        SliderScrollWheelRouter.shared.unregister(view: self)
    }
}

private struct SliderWheelAnchor: NSViewRepresentable {
    let sensitivity: Double
    let onDelta: (Double) -> Void

    func makeNSView(context: Context) -> SliderWheelAnchorNSView {
        let v = SliderWheelAnchorNSView()
        v.sensitivity = sensitivity
        v.onDelta = onDelta
        v.syncRegistration()
        return v
    }

    func updateNSView(_ nsView: SliderWheelAnchorNSView, context: Context) {
        nsView.sensitivity = sensitivity
        nsView.onDelta = onDelta
        nsView.syncRegistration()
    }
}

// MARK: - Bespoke macOS Control Center Thick Pill Slider (VoiceOver Accessible + Zero-Nesting)

struct DisplayAdjustmentSlider: View {
    @Environment(\.colorScheme) private var colorScheme

    let value: Double                 // Normalized 0.0 ... 1.0
    let iconName: String
    var fillTint: Color? = nil
    var stepCount: Int = 0
    var accessibilityLabelText: String = "滑块"
    var accessibilityValueText: String = ""
    var onIconTap: (() -> Void)? = nil
    let onChange: (Double) -> Void
    var onCommit: (() -> Void)? = nil
    var onScrollDelta: ((Double) -> Void)? = nil

    private let barHeight: CGFloat = 24

    var body: some View {
        let clamped = max(0.0, min(1.0, value))
        let isDark = (colorScheme == .dark)

        GeometryReader { geo in
            let totalW = max(barHeight, geo.size.width)
            let start = barHeight + 10
            let usableSpan = max(1, totalW - start - 9)
            let filled = CGFloat(clamped) * usableSpan
            let tint = fillTint ?? Color.accentColor
            ZStack(alignment: .leading) {
                Image(systemName: iconName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 19, height: barHeight)
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(isDark ? 0.21 : 0.15))
                        .frame(width: usableSpan, height: 4)
                    Capsule().fill(tint)
                        .frame(width: filled, height: 4)
                    if stepCount >= 3 {
                        ForEach(0..<stepCount, id: \.self) { index in
                            let x = usableSpan * CGFloat(index) / CGFloat(stepCount - 1)
                            Circle().fill(x <= filled ? Color.white.opacity(0.84) : Color.primary.opacity(0.34))
                                .frame(width: 3, height: 3).offset(x: x - 1.5)
                        }
                    }
                    Circle().fill(.white)
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.15), lineWidth: 0.5))
                        .shadow(color: Color.black.opacity(isDark ? 0.34 : 0.18), radius: 1.6, y: 0.8)
                        .frame(width: 16, height: 16)
                        .offset(x: filled - 8)
                }.offset(x: start)
            }
            .frame(width: totalW, height: barHeight, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                Group {
                    if let onScrollDelta {
                        SliderWheelAnchor(sensitivity: 0.0032, onDelta: onScrollDelta)
                    }
                }
            )
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        let startedInIcon = (onIconTap != nil) && (drag.startLocation.x <= barHeight + 2)
                        let moved = hypot(drag.translation.width, drag.translation.height)
                        if startedInIcon && !PopoverUIModel.shared.iconDragExceeded {
                            if moved < 3.0 {
                                return
                            }
                            PopoverUIModel.shared.iconDragExceeded = true
                        }
                        let frac = max(0.0, min(1.0, Double((drag.location.x - start) / usableSpan)))
                        onChange(frac)
                    }
                    .onEnded { drag in
                        let startedInIcon = (onIconTap != nil) && (drag.startLocation.x <= barHeight + 2)
                        let moved = hypot(drag.translation.width, drag.translation.height)
                        let wasPureIconTap = startedInIcon && !PopoverUIModel.shared.iconDragExceeded && moved < 3.0
                        PopoverUIModel.shared.iconDragExceeded = false

                        if wasPureIconTap, let onIconTap {
                            onIconTap()
                        } else {
                            let frac = max(0.0, min(1.0, Double((drag.location.x - start) / usableSpan)))
                            onChange(frac)
                            onCommit?()
                        }
                    }
            )
        }
        .frame(height: barHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityValue(accessibilityValueText.isEmpty ? "\(Int((clamped * 100).rounded()))%" : accessibilityValueText)
        .accessibilityAdjustableAction { direction in
            let step: Double = stepCount >= 2 ? (1.0 / Double(stepCount - 1)) : 0.05
            switch direction {
            case .increment:
                onChange(min(1.0, clamped + step))
                onCommit?()
            case .decrement:
                onChange(max(0.0, clamped - step))
                onCommit?()
            @unknown default:
                break
            }
        }
    }
}

// MARK: - Symmetrical Control Center Quick-Action Tile (Works Identically for Toggles & Popup Menus!)

struct DisplayActionButton: View {
    let symbol: String
    let label: String
    let isActive: Bool
    var activeColor: Color = .accentColor
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .medium))
                    .frame(height: 18)
                Text(label).font(.system(size: 11)).lineLimit(1)
            }
            .foregroundStyle(isActive ? activeColor : Color.primary.opacity(isDisabled ? 0.3 : 0.76))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 7))
        .disabled(isDisabled)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

private struct CardStackHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - Root Control Center Panel View

struct ControlCenterPopoverView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var manager = DisplayManager.shared
    @ObservedObject var ui = PopoverUIModel.shared

    var previewDisplays: [ManagedDisplay]? = nil

    private var shownDisplays: [ManagedDisplay] {
        previewDisplays ?? manager.displays
    }

    private var activePhysicalCount: Int {
        shownDisplays.filter(\.isActive).count
    }

    private var unmirroredActiveDisplays: [ManagedDisplay] {
        shownDisplays.filter { $0.isActive && $0.mirroredMasterID == nil }
    }

    @LocalViewState private var stackHeight: CGFloat?
    var body: some View {
        let isDark = colorScheme == .dark
        VStack(spacing: 10) {
            topToolbar

            if let err = ui.errorBannerText {
                errorBanner(err)
            }

            if unmirroredActiveDisplays.count >= 2 {
                DisplayArrangementMiniCanvas(
                    displays: unmirroredActiveDisplays,
                    onMoveDisplay: { disp, newOrigin in
                        do {
                            try manager.moveDisplayOrigin(disp, to: newOrigin)
                        } catch {
                            showError(error.localizedDescription)
                        }
                    },
                    onSelectMain: { clicked in
                        if !clicked.isMain {
                            do {
                                try manager.setAsMainDisplay(clicked)
                            } catch {
                                showError(error.localizedDescription)
                            }
                        }
                    }
                )
            }

            cardsScrollContainer
            bottomStatusBar
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 11)
        .frame(width: 368)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            ZStack {
                ControlCenterGlassBackdrop()
                // Light tint only: keep the real frosted glass visible instead of a milky flat panel
                (isDark
                    ? Color(red: 0.13, green: 0.135, blue: 0.15).opacity(0.78)
                    : Color(red: 0.985, green: 0.987, blue: 0.995).opacity(0.80))
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: ControlCenterGlassBackdrop.cornerRadius, style: .circular))
        .overlay(
            RoundedRectangle(cornerRadius: ControlCenterGlassBackdrop.cornerRadius, style: .circular)
                .strokeBorder(
                    isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.10),
                    lineWidth: 0.5
                )
        )
    }

    private var cardsScrollContainer: some View {
        let content = VStack(spacing: 0) {
            displayCardsForEach
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .background(GeometryReader { proxy in
            Color.clear.preference(key: CardStackHeight.self, value: proxy.size.height)
        })
        let scrollable = (stackHeight ?? 0) > ui.maxScrollAreaHeight
        return ScrollView(.vertical, showsIndicators: scrollable) {
            content
        }
        .fixedSize(horizontal: false, vertical: stackHeight == nil)
        .frame(height: stackHeight.map { min($0, ui.maxScrollAreaHeight) })
        .onPreferenceChange(CardStackHeight.self) { raw in
            let height = ceil(raw)
            guard height > 0, height != stackHeight else { return }
            stackHeight = height
            ui.isPanelScrollable = height > ui.maxScrollAreaHeight
            DispatchQueue.main.async { ui.onContentResize?() }
        }
        .onChange(of: ui.maxScrollAreaHeight) { limit in
            ui.isPanelScrollable = (stackHeight ?? 0) > limit
        }
    }

    @ViewBuilder
    private var displayCardsForEach: some View {
        ForEach(shownDisplays) { display in
            Divider().opacity(0.65)
            DisplayControlCard(
                display: display,
                activePhysicalCount: activePhysicalCount,
                allActiveDisplays: shownDisplays.filter { $0.isActive && $0.uuid != display.uuid },
                isExpanded: ui.expandedUUID == display.uuid,
                onToggleExpand: { ui.toggleDetails(display.uuid) },
                onError: { msg in
                    showError(msg)
                }
            )
        }
    }

    private func showError(_ msg: String) {
        ui.errorBannerToken &+= 1
        let activeToken = ui.errorBannerToken
        withAnimation(.easeOut(duration: 0.18)) {
            ui.errorBannerText = msg
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.8) {
            if ui.errorBannerToken == activeToken {
                withAnimation(.easeOut(duration: 0.18)) { ui.errorBannerText = nil }
            }
        }
    }

    // MARK: - Top Control Center Header Bar

    private var topToolbar: some View {
        let warm = manager.state.autoCircadianWarmth ?? false
        return HStack(spacing: 5) {
            Text("屏幕管家").font(.system(size: 15, weight: .semibold))
            Spacer()
            headerButton(warm ? "moon.stars.fill" : "moon.stars", "夜间自动调暖", active: warm) {
                manager.setAutoCircadianWarmth(!warm)
            }
            headerButton("circle.lefthalf.filled", "灰度显示", active: manager.isGrayscale) {
                _ = manager.toggleGrayscale()
            }
            headerButton("square.stack.3d.up", "工位与预设") {
                if manager.savedPresets.isEmpty && !manager.canUndoLocationAutoProfile {
                    ui.openSettings?(.workspace)
                    return
                }
                var items = manager.savedPresets.map { preset in
                    ClosureMenuItem(title: preset.name) {
                        do { try manager.applyWorkspacePreset(preset) }
                        catch { showError(error.localizedDescription) }
                    } as NSMenuItem
                }
                if manager.canUndoLocationAutoProfile {
                    items.append(ClosureMenuItem(title: "撤销工位切换") { _ = manager.undoLastLocationAutoProfile() })
                }
                items.append(.separator())
                items.append(ClosureMenuItem(title: "管理工位与预设…") { ui.openSettings?(.workspace) })
                NativeMenuPresenter.popUp(items)
            }
            headerButton("gearshape", "设置") { ui.openSettings?(nil) }
        }
        .frame(height: 28)
    }

    private func headerButton(_ icon: String, _ label: String, active: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 14, weight: .medium))
                .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.72))
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 6))
        .help(label).accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.orange)
            Text(text)
                .font(.system(size: 11))
                .lineLimit(2)
            Spacer()
            Button {
                ui.errorBannerText = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.14))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var bottomStatusBar: some View {
        let routing = manager.state.keyRoutingMode ?? .mouseCursor
        return VStack(spacing: 8) {
            Divider().opacity(0.65)
            HStack(spacing: 12) {
                Button {
                    NativeMenuPresenter.popUp(KeyRoutingTargetMode.allCases.map { mode in
                        ClosureMenuItem(title: mode.shortTitle, checked: routing == mode) {
                            manager.setKeyRoutingMode(mode)
                        }
                    })
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sun.max")
                        Text(routing.shortTitle)
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                    }
                }
                .help("键盘和滚轮调节亮度的范围")
                Spacer()
                if shownDisplays.contains(where: { !$0.isActive }) {
                    Button("全部点亮") {
                        _ = manager.restoreAllDisplays(resetVisualLUT: false, reason: "footer-wake")
                    }.foregroundStyle(Color.accentColor)
                }
                Button("系统显示设置…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            .buttonStyle(.plain).font(.system(size: 11.5)).foregroundStyle(.secondary)
            .frame(height: 18)
        }
    }
}

// MARK: - Display arrangement and edge snapping

struct DisplayArrangementMiniCanvas: View {
    @Environment(\.colorScheme) private var colorScheme
    let displays: [ManagedDisplay]
    let onMoveDisplay: (ManagedDisplay, CGPoint) -> Void
    let onSelectMain: (ManagedDisplay) -> Void
    @ObservedObject private var ui = PopoverUIModel.shared

    var body: some View {
        let isDark = (colorScheme == .dark)
        // Include live snapped drag bounds in unionRect so vertical (top/bottom) drags stay 100% visible inside the canvas!
        let baseUnion = displays.reduce(CGRect.null) { $0.union($1.bounds) }
        let unionRect: CGRect = {
            guard let dragID = ui.draggingUUID,
                  let snappedOrigin = ui.snappedDragOrigin,
                  let dragged = displays.first(where: { $0.uuid == dragID }) else {
                return baseUnion
            }
            return baseUnion.union(CGRect(origin: snappedOrigin, size: dragged.bounds.size))
        }()

        GeometryReader { geo in
            let pad: CGFloat = 10
            let availW = max(10, geo.size.width - pad * 2)
            let availH = max(10, geo.size.height - pad * 2)
            let scale = (unionRect.width > 0 && unionRect.height > 0)
                ? min(availW / unionRect.width, availH / unionRect.height) * 0.90
                : 0.02
            let totalW = unionRect.width * scale
            let totalH = unionRect.height * scale
            let offsetX = (geo.size.width - totalW) / 2 - unionRect.minX * scale
            let offsetY = (geo.size.height - totalH) / 2 - unionRect.minY * scale

            ZStack(alignment: .topLeading) {
                ForEach(displays) { d in
                    let r = d.bounds
                    let w = max(28, r.width * scale - 1.5)
                    let h = max(20, r.height * scale - 1.5)
                    let isDragging = (ui.draggingUUID == d.uuid)
                    // Display magnetically snapped preview live while dragging!
                    let displayOrigin = (isDragging ? (ui.snappedDragOrigin ?? CGPoint(x: r.minX + ui.dragOffset.width / max(scale, 0.001), y: r.minY + ui.dragOffset.height / max(scale, 0.001))) : r.origin)
                    let x = offsetX + displayOrigin.x * scale + 0.75
                    let y = offsetY + displayOrigin.y * scale + 0.75

                    VStack(spacing: 0) {
                        if d.isMain {
                            Rectangle()
                                .fill(Color.white.opacity(0.92))
                                .frame(height: 3)
                        }
                        Spacer(minLength: 0)
                        Text(d.isBuiltin ? "内建屏" : d.panelName)
                            .font(.system(size: h < 32 ? 8 : 8.5, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .shadow(color: .black.opacity(0.45), radius: 1, y: 0.5)
                            .padding(.horizontal, 4)
                        if h >= 28 {
                            Text(d.resolution)
                                .font(.system(size: 7, weight: .medium, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.82))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(width: w, height: h)
                    .background(
                        LinearGradient(
                            colors: d.isMain
                                ? [Color(red: 0.18, green: 0.52, blue: 0.93), Color(red: 0.10, green: 0.34, blue: 0.76)]
                                : [Color(red: 0.20, green: 0.34, blue: 0.58), Color(red: 0.15, green: 0.22, blue: 0.38)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(
                                isDragging ? Color.cyan : (d.isMain ? Color.white.opacity(0.92) : Color.white.opacity(0.42)),
                                lineWidth: (d.isMain || isDragging) ? 1.5 : 0.9
                            )
                    )
                    .shadow(
                        color: isDragging ? Color.cyan.opacity(0.45) : Color.black.opacity(0.20),
                        radius: isDragging ? 6 : 2.5, x: 0, y: 1.5
                    )
                    .offset(x: x, y: y)
                    .zIndex(isDragging ? 10 : 1)
                    .help("拖动磁吸调整屏幕相对位置 · 双击将「\(d.name)」设为主屏幕")
                    .onTapGesture(count: 2) {
                        onSelectMain(d)
                    }
                    .gesture(
                        DragGesture(minimumDistance: 3)
                            .onChanged { val in
                                let others = displays.filter { $0.uuid != d.uuid }.map(\.bounds)
                                let realDX = val.translation.width / max(scale, 0.001)
                                let realDY = val.translation.height / max(scale, 0.001)
                                let proposed = CGPoint(x: r.origin.x + realDX, y: r.origin.y + realDY)
                                let snapped = DisplaySnapEngine.snap(movingSize: r.size, proposedOrigin: proposed, others: others)
                                if ui.lastCanvasSnapSide != snapped.snappedSide {
                                    ui.lastCanvasSnapSide = snapped.snappedSide
                                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                                }
                                ui.draggingUUID = d.uuid
                                ui.dragOffset = val.translation
                                ui.snappedDragOrigin = snapped.origin
                            }
                            .onEnded { val in
                                let others = displays.filter { $0.uuid != d.uuid }.map(\.bounds)
                                let realDX = val.translation.width / max(scale, 0.001)
                                let realDY = val.translation.height / max(scale, 0.001)
                                let proposed = CGPoint(x: r.origin.x + realDX, y: r.origin.y + realDY)
                                let snapped = DisplaySnapEngine.snap(movingSize: r.size, proposedOrigin: proposed, others: others)
                                ui.draggingUUID = nil
                                ui.dragOffset = .zero
                                ui.snappedDragOrigin = nil
                                ui.lastCanvasSnapSide = nil
                                if hypot(snapped.origin.x - r.origin.x, snapped.origin.y - r.origin.y) >= 1.0 {
                                    onMoveDisplay(d, snapped.origin)
                                }
                            }
                    )
                }
            }
        }
        .frame(height: 92)
        .background(isDark ? Color.black.opacity(0.30) : Color.black.opacity(0.06))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06), lineWidth: 0.65)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Per-display controls

struct DisplayControlCard: View {
    @Environment(\.colorScheme) private var colorScheme

    let display: ManagedDisplay
    let activePhysicalCount: Int
    let allActiveDisplays: [ManagedDisplay]
    let isExpanded: Bool
    let onToggleExpand: () -> Void
    let onError: (String) -> Void

    @ObservedObject private var manager = DisplayManager.shared
    @ObservedObject private var ui = PopoverUIModel.shared

    private var isLastProtectedScreen: Bool {
        display.isActive && activePhysicalCount <= 1
    }

    var body: some View {
        let isDark = (colorScheme == .dark)

        VStack(alignment: .leading, spacing: 14) {
            cardHeader

            if display.isActive {
                ycbcrToRGBBanner(isDark: isDark)
                edidGamutFixBanner(isDark: isDark)
                quickOptimizeBanner(isDark: isDark)

                DisplayBrightnessSliderRow(
                    display: display,
                    sliderState: manager.sliderState(for: display)
                )

                hiDPIScalingSection(isDark: isDark)

                quickActionTilesRow

                if isExpanded {
                    Divider()
                        .opacity(isDark ? 0.35 : 0.5)
                        .padding(.top, 1)

                    DisplayColorAndDDCDrawer(
                        display: display,
                        allActiveDisplays: allActiveDisplays,
                        sliderState: manager.sliderState(for: display),
                        onError: onError
                    )
                }
            }
        }
        .padding(.horizontal, 2)
        .padding(.top, 14).padding(.bottom, display.isActive ? 5 : 4)
    }

    private var cardHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: display.isBuiltin ? "laptopcomputer" : "display")
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(display.isActive ? Color.primary.opacity(0.85) : Color.secondary)
                .frame(width: 25)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(display.panelName)
                        .font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                    if display.isMain && activePhysicalCount > 1 {
                        Text("主屏").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                if display.isActive {
                    let parts = [display.isBuiltin ? (display.isHiDPI ? "HiDPI" : "标准显示") : "外接显示器",
                                 display.activeColorLink?.compactBadgeLabel,
                                 display.preferHDR ? "HDR" : nil].compactMap { $0 }
                    Text(parts.joined(separator: "  ·  "))
                        .help(display.hardwareLinkSummary)
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text(display.isBuiltin ? "已关闭，拔下外屏后自动点亮" : "已关闭")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if display.isActive {
                if !display.isBuiltin && (manager.state.ambientLightFollowEnabled ?? true) {
                    Button { ui.openSettings?(.light) } label: {
                        Label("自动亮度", systemImage: "sun.max").labelStyle(.titleAndIcon)
                            .font(.system(size: 11.5)).foregroundStyle(Color.accentColor)
                    }.buttonStyle(.plain).help("调整环境光跟随和亮度偏移")
                }
                if !isLastProtectedScreen {
                    Button {
                        do {
                            try manager.setDisplay(display, enabled: false)
                            if !display.isMain { manager.setQuickTarget(uuid: display.uuid) }
                        } catch { onError(error.localizedDescription) }
                    } label: {
                        Image(systemName: "power").font(.system(size: 13, weight: .medium))
                            .frame(width: 25, height: 25)
                    }
                    .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 6))
                    .accessibilityLabel("关闭\(display.panelName)").help("关闭这块屏幕")
                }
            } else {
                if !display.isBuiltin && !display.isOnline && display.softDisabled {
                    Button("清除记录") { manager.forgetOfflineDisplay(uuid: display.uuid) }
                        .buttonStyle(.link).font(.system(size: 11))
                }
                Button("点亮") {
                    do {
                        try manager.setDisplay(display, enabled: true)
                        manager.setQuickTarget(uuid: display.uuid)
                    } catch { onError(error.localizedDescription) }
                }
                .controlSize(.regular).accessibilityLabel("点亮\(display.panelName)")
            }
        }
    }

    @ViewBuilder
    private func ycbcrToRGBBanner(isDark: Bool) -> some View {
        if !display.isBuiltin,
           let active = display.activeColorLink,
           !active.isRGBFull,
           let bestRGB = ColorLinkModeHelper.recommendedRGBFull(
               from: display.colorLinkModes,
               preferHDR: active.isHDR,
               nativeBitDepth: display.edidChromaticity?.nativeBitDepth ?? .undefined
           ) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.orange)

                Text(active.isFullRange
                     ? "当前为 \(active.pixelEncodingName) 信号"
                     : "\(active.pixelEncodingName) 有限范围（易发灰）")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.84))
                    .lineLimit(1)
                    .minimumScaleFactor(0.88)

                Spacer(minLength: 4)

                Button {
                    do {
                        try manager.applyColorLinkMode(bestRGB, to: display.displayID, lockForDisplay: display)
                        ModernOSDHUD.shared.show(
                            symbol: "lock.fill",
                            title: "\(display.name) → \(bestRGB.shortLabel)（已锁定）",
                            onDisplayID: display.displayID
                        )
                    } catch {
                        onError(error.localizedDescription)
                    }
                } label: {
                    Text("切 RGB 全范围")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(Color.orange))
                }
                .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 9))
                .help("免重启即时切换为 \(bestRGB.menuTitle) 并跨拓扑锁定：开关内建屏、切分辨率或休眠唤醒后不再回退 YCbCr")
            }
            .padding(.horizontal, 8.5)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(Color.orange.opacity(isDark ? 0.16 : 0.11))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .strokeBorder(Color.orange.opacity(isDark ? 0.32 : 0.25), lineWidth: 0.6)
            )
        }
    }

    @ViewBuilder
    private func edidGamutFixBanner(isDark: Bool) -> some View {
        if !display.isBuiltin,
           display.needsEDIDGamutFix,
           let chrom = display.edidChromaticity {
            let srgbPct = Int((chrom.gamutRatioVsSRGB * 100.0).rounded())
            let p3Pct = Int((chrom.gamutRatioVsP3 * 100.0).rounded())
            HStack(spacing: 6) {
                Image(systemName: "paintpalette.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.purple)

                Text("广色域(\(p3Pct)% P3)被降级为 sRGB")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.84))
                    .lineLimit(1)
                    .minimumScaleFactor(0.88)

                Spacer(minLength: 4)

                Button {
                    do {
                        let res = try manager.applyEDIDTrueGamutICC(for: display)
                        let pct = Int((res.chrom.gamutRatioVsP3 * 100.0).rounded())
                        ModernOSDHUD.shared.show(
                            symbol: "paintpalette.fill",
                            title: "\(display.name) → 已恢复 EDID 真实广色域 (\(pct)% P3)",
                            onDisplayID: display.displayID
                        )
                    } catch {
                        onError(error.localizedDescription)
                    }
                } label: {
                    Text("修复真色域")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(Color.purple))
                }
                .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 9))
                .help("你的面板真实 EDID 色域为 \(srgbPct)% sRGB / \(p3Pct)% DCI-P3，但 macOS 在 HDMI 下强制套用了通用 sRGB 配置导致红绿偏艳。点击按 EDID 真实原色合成并与 DP 线 1:1 一致的 ICC 配置文件")
            }
            .padding(.horizontal, 8.5)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(Color.purple.opacity(isDark ? 0.16 : 0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .strokeBorder(Color.purple.opacity(isDark ? 0.34 : 0.24), lineWidth: 0.6)
            )
        }
    }

    @ViewBuilder
    private func quickOptimizeBanner(isDark: Bool) -> some View {
        if !display.isBuiltin && display.needsQuickOptimize {
            HStack(spacing: 6) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)

                Text("检测到新屏可优化项")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.86))
                    .lineLimit(1)
                    .minimumScaleFactor(0.88)

                Spacer(minLength: 4)

                Button {
                    do {
                        let steps = try manager.optimizeExternalDisplay(display)
                        let title = steps.isEmpty
                            ? "\(display.name) 已完成一键优化"
                            : "\(display.name) 已完成一键优化（\(steps.count) 项）"
                        ModernOSDHUD.shared.show(
                            symbol: "wand.and.stars",
                            title: title,
                            onDisplayID: display.displayID
                        )
                    } catch {
                        onError(error.localizedDescription)
                    }
                } label: {
                    Text("一键优化")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(Color.accentColor))
                }
                .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 9))
                .help(display.hardwareLinkSummary.isEmpty
                      ? "一键锁定最佳 RGB 全范围信号、对齐 EDID 色深与 GPU 抖动、启用物理背光直控并清理首次环境光偏移"
                      : "\(display.hardwareLinkSummary)\n一键锁定最佳 RGB 全范围信号、对齐 EDID 色深与 GPU 抖动、启用物理背光直控并清理首次环境光偏移")

                Button {
                    manager.dismissQuickOptimize(for: display)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 6))
                .help("忽略此优化提示")
            }
            .padding(.horizontal, 8.5)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(Color.accentColor.opacity(isDark ? 0.16 : 0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(isDark ? 0.34 : 0.24), lineWidth: 0.6)
            )
        }
    }

    private func hiDPIScalingSection(isDark: Bool) -> some View {
        let hiModes = display.hiDPIModes
        let loModes = display.loDPIModes
        let practicalHi = CGSDisplayModeParser.practicalSliderModes(hiModes: hiModes, loModes: loModes)
        let loNative = loModes.filter { $0.isNativeAspect && max($0.width, $0.height) >= 1024 }
        let sliderModes: [DisplayModeOption] = {
            if practicalHi.count >= 2 { return practicalHi }
            if !practicalHi.isEmpty && loModes.count < 2 { return practicalHi }
            return loNative.count >= 2 ? loNative : loModes.filter { max($0.width, $0.height) >= 1024 }
        }()
        let exactCurrentIndex = sliderModes.firstIndex(where: \.isCurrent)
        let sliderMatchesCurrentScale = (exactCurrentIndex != nil)
        let curIndex = exactCurrentIndex
            ?? sliderModes.firstIndex(where: { $0.width == display.currentWidth && $0.height == display.currentHeight })
        let activeScrub = ui.scrubbingModeIdxByUUID[display.uuid]
        let maxIdx = max(1, sliderModes.count - 1)
        let effectiveIdx = Int(((activeScrub ?? Double(curIndex ?? (sliderModes.count / 2)))).rounded())
        let clampedIdx = max(0, min(max(0, sliderModes.count - 1), effectiveIdx))
        let goldenHiMode = (!display.isBuiltin && !display.isHiDPI)
            ? CGSDisplayModeParser.recommendedGoldenHiDPI(
                hiModes: hiModes,
                loModes: loModes,
                physicalWidthMm: display.physicalWidthMm
            )
            : nil

        let shownResText: String = {
            if !sliderModes.isEmpty && activeScrub != nil {
                let m = sliderModes[clampedIdx]
                return m.isHiDPI ? "\(m.shortLabel) HiDPI" : "\(m.shortLabel) 标准"
            }
            return display.resolution + (display.isHiDPI ? " HiDPI" : " 标准")
        }()

        let showCompactGoldenLabel = display.availableRefreshRates.count > 1 || display.resolution.count >= 9

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Text("分辨率")
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()

                if let golden = goldenHiMode {
                    Button {
                        do {
                            try manager.applyDisplayModeOption(golden, to: display.displayID, uuid: display.uuid)
                        } catch {
                            onError(error.localizedDescription)
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "wand.and.stars")
                                .font(.system(size: 9, weight: .bold))
                            Text(showCompactGoldenLabel ? "一键 HiDPI" : "一键 HiDPI (\(golden.shortLabel))")
                                .font(.system(size: 9.5, weight: .bold))
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                    }
                    .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 8))
                    .help("切换至推荐的 HiDPI 分辨率 (\(golden.shortLabel))，保持当前刷新率不变")
                }

                Spacer(minLength: 2)

                Button {
                    presentResolutionMenu(hiModes: hiModes, loModes: loModes)
                } label: {
                    HStack(spacing: 3.5) {
                        Text(shownResText)
                            .font(.system(size: 11.5, weight: activeScrub != nil ? .semibold : .regular))
                            .foregroundStyle(activeScrub != nil ? Color.accentColor : Color.primary.opacity(0.84))
                            .lineLimit(1)
                            .fixedSize()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 3)
                }
                .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 10))
                .help("独立选择分辨率与 HiDPI 缩放档位（切换时自动保留当前刷新率）")

                if display.availableRefreshRates.count > 1 {
                    Button {
                        presentRefreshRateMenu()
                    } label: {
                        HStack(spacing: 2.5) {
                            Text("\(display.refreshHz) Hz")
                                .font(.system(size: 11.5, weight: .regular))
                                .foregroundStyle(Color.primary.opacity(0.84))
                                .lineLimit(1)
                                .fixedSize()
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                    }
                    .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 10))
                    .help("独立调整刷新率（与分辨率解耦，切换刷新率不改变当前 HiDPI 分辨率）")
                }
            }

            if sliderModes.count >= 2 {
                let normFrac: Double = {
                    if !sliderMatchesCurrentScale && activeScrub == nil {
                        return 0.0
                    }
                    let rawIdx = activeScrub ?? Double(curIndex ?? (sliderModes.count / 2))
                    return max(0.0, min(1.0, rawIdx / Double(maxIdx)))
                }()

                DisplayAdjustmentSlider(
                    value: normFrac,
                    iconName: "aspectratio",
                    stepCount: sliderModes.count,
                    accessibilityLabelText: "\(display.name) 分辨率",
                    accessibilityValueText: shownResText,
                    onChange: { frac in
                        let rawIdx = frac * Double(maxIdx)
                        let stepIdx = max(0, min(sliderModes.count - 1, Int(rawIdx.rounded())))
                        if ui.lastHapticStepIdxByUUID[display.uuid] != stepIdx {
                            ui.lastHapticStepIdxByUUID[display.uuid] = stepIdx
                            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                        }
                        ui.scrubbingModeIdxByUUID[display.uuid] = rawIdx
                    },
                    onCommit: {
                        ui.lastHapticStepIdxByUUID.removeValue(forKey: display.uuid)
                        if let finalRaw = ui.scrubbingModeIdxByUUID.removeValue(forKey: display.uuid) {
                            let targetIdx = max(0, min(sliderModes.count - 1, Int(finalRaw.rounded())))
                            let targetMode = sliderModes[targetIdx]
                            if !targetMode.isCurrent {
                                do {
                                    try manager.applyDisplayModeOption(targetMode, to: display.displayID, uuid: display.uuid)
                                } catch {
                                    onError(error.localizedDescription)
                                }
                            }
                        }
                    }
                )
                .opacity((!sliderMatchesCurrentScale && activeScrub == nil) ? 0.72 : 1.0)
                .help(sliderMatchesCurrentScale
                      ? "左右拖动调节清晰缩放档位（自动保持当前刷新率）"
                      : "当前为 1:1 标准模式；拖动此滑块可切换至对应 2× HiDPI 视网膜缩放档位")
            }
        }
    }

    private func presentResolutionMenu(hiModes: [DisplayModeOption], loModes: [DisplayModeOption]) {
        var items: [NSMenuItem] = []
        let curHz = display.refreshHz
        let nativeW = display.nativePanelWidth
        let physW = display.physicalWidthMm
        if !hiModes.isEmpty {
            items.append(ClosureMenuItem(title: "高分辨率 HiDPI", isHeader: true))
            let primaryHi = hiModes.filter { ($0.isNativeAspect && !$0.isSupersampledGhost) || $0.isCurrent }
            let ghostHi = hiModes.filter { $0.isNativeAspect && $0.isSupersampledGhost && !$0.isCurrent }
            let extraHi = hiModes.filter { !$0.isNativeAspect && !$0.isCurrent }
            let shownHi = primaryHi.isEmpty ? hiModes : primaryHi
            for m in shownHi {
                items.append(ClosureMenuItem(
                    title: m.resolutionMenuTitle(currentDisplayHz: curHz, nativePixelWidth: nativeW, physicalWidthMm: physW),
                    checked: m.isCurrent
                ) {
                    do {
                        try self.manager.applyDisplayModeOption(m, to: self.display.displayID, uuid: self.display.uuid)
                    } catch {
                        self.onError(error.localizedDescription)
                    }
                })
            }
            if !ghostHi.isEmpty {
                let ghostSub = NSMenu()
                for m in ghostHi {
                    ghostSub.addItem(ClosureMenuItem(
                        title: m.resolutionMenuTitle(currentDisplayHz: curHz, nativePixelWidth: nativeW, physicalWidthMm: physW),
                        checked: m.isCurrent
                    ) {
                        do {
                            try self.manager.applyDisplayModeOption(m, to: self.display.displayID, uuid: self.display.uuid)
                        } catch {
                            self.onError(error.localizedDescription)
                        }
                    })
                }
                let ghostRoot = NSMenuItem(title: "超采样与兼容模式", action: nil, keyEquivalent: "")
                ghostRoot.submenu = ghostSub
                items.append(ghostRoot)
            }
            if !extraHi.isEmpty {
                let extraSub = NSMenu()
                for m in extraHi {
                    extraSub.addItem(ClosureMenuItem(
                        title: m.resolutionMenuTitle(currentDisplayHz: curHz, nativePixelWidth: nativeW, physicalWidthMm: physW),
                        checked: m.isCurrent
                    ) {
                        do {
                            try self.manager.applyDisplayModeOption(m, to: self.display.displayID, uuid: self.display.uuid)
                        } catch {
                            self.onError(error.localizedDescription)
                        }
                    })
                }
                let subRoot = NSMenuItem(title: "其他比例 HiDPI", action: nil, keyEquivalent: "")
                subRoot.submenu = extraSub
                items.append(subRoot)
            }
        }
        if !loModes.isEmpty {
            if !items.isEmpty { items.append(.separator()) }
            items.append(ClosureMenuItem(title: "标准分辨率 LoDPI", isHeader: true))
            let primaryLo = loModes.filter { $0.isNativeAspect || $0.isCurrent }
            let extraLo = loModes.filter { !$0.isNativeAspect && !$0.isCurrent }
            let shownLo = primaryLo.isEmpty ? loModes : primaryLo
            for m in shownLo {
                items.append(ClosureMenuItem(
                    title: m.resolutionMenuTitle(currentDisplayHz: curHz, nativePixelWidth: nativeW, physicalWidthMm: physW),
                    checked: m.isCurrent
                ) {
                    do {
                        try self.manager.applyDisplayModeOption(m, to: self.display.displayID, uuid: self.display.uuid)
                    } catch {
                        self.onError(error.localizedDescription)
                    }
                })
            }
            if !extraLo.isEmpty {
                let extraLoSub = NSMenu()
                for m in extraLo {
                    extraLoSub.addItem(ClosureMenuItem(
                        title: m.resolutionMenuTitle(currentDisplayHz: curHz, nativePixelWidth: nativeW, physicalWidthMm: physW),
                        checked: m.isCurrent
                    ) {
                        do {
                            try self.manager.applyDisplayModeOption(m, to: self.display.displayID, uuid: self.display.uuid)
                        } catch {
                            self.onError(error.localizedDescription)
                        }
                    })
                }
                let subRoot = NSMenuItem(title: "其他比例 LoDPI", action: nil, keyEquivalent: "")
                subRoot.submenu = extraLoSub
                items.append(subRoot)
            }
        }
        NativeMenuPresenter.popUp(items)
    }

    private func presentRefreshRateMenu() {
        var items: [NSMenuItem] = [
            ClosureMenuItem(title: "刷新率", isHeader: true)
        ]
        for hz in display.availableRefreshRates {
            items.append(ClosureMenuItem(title: "\(hz) Hz", checked: display.refreshHz == hz) {
                do {
                    try self.manager.setRefreshRate(hz, for: self.display)
                } catch {
                    self.onError(error.localizedDescription)
                }
            })
        }
        NativeMenuPresenter.popUp(items)
    }

    // MARK: Row 4 — 4 Identical Symmetrical Control Center Quick-Action Tiles

    private var quickActionTilesRow: some View {
        let isBlacked = BlackOutController.shared.isBlackedOut(display.displayID)

        return HStack(spacing: 4) {
            // Tile 1: HDR (if supported) OR ICC Color Profile Picker
            if display.hasHDR {
                DisplayActionButton(
                    symbol: "sparkles",
                    label: "HDR",
                    isActive: display.preferHDR,
                    activeColor: .purple
                ) {
                    manager.setHDR(!display.preferHDR, for: display)
                }
            } else {
                let hasICCMenu = !display.iccProfiles.isEmpty || (!display.isBuiltin && display.needsEDIDGamutFix)
                DisplayActionButton(
                    symbol: "swatchpalette.fill",
                    label: "色彩配置",
                    isActive: display.needsEDIDGamutFix,
                    activeColor: .purple,
                    isDisabled: !hasICCMenu
                ) {
                    var items: [NSMenuItem] = []
                    if !display.isBuiltin, let chrom = display.edidChromaticity, chrom.isWideGamut, display.needsEDIDGamutFix {
                        let p3Pct = Int((chrom.gamutRatioVsP3 * 100.0).rounded())
                        items.append(ClosureMenuItem(title: "使用显示器色域 (\(p3Pct)% P3)", symbolName: "wand.and.stars") {
                            do {
                                _ = try self.manager.applyEDIDTrueGamutICC(for: self.display)
                                ModernOSDHUD.shared.show(
                                    symbol: "paintpalette.fill",
                                    title: "\(self.display.name) → EDID 真实广色域 (\(p3Pct)% P3)",
                                    onDisplayID: self.display.displayID
                                )
                            } catch {
                                self.onError(error.localizedDescription)
                            }
                        })
                        if !display.iccProfiles.isEmpty {
                            items.append(.separator())
                        }
                    }
                    items.append(contentsOf: display.iccProfiles.map { prof in
                        let isCur = (prof.url.standardizedFileURL == display.activeICCURL?.standardizedFileURL)
                        return ClosureMenuItem(title: prof.name, checked: isCur) {
                            self.manager.setICCProfile(url: prof.isFactory ? nil : prof.url, for: self.display)
                        }
                    })
                    NativeMenuPresenter.popUp(items)
                }
                .help(hasICCMenu ? "切换显示器 ColorSync ICC 色彩配置文件" : "未检测到可用 ICC 色彩配置文件")
            }

            // Tile 2: Pitch-Black Curtain (BlackOut)
            let blackOutDisabled = !isBlacked && isLastProtectedScreen
            DisplayActionButton(
                symbol: isBlacked ? "moon.fill" : "moon",
                label: isBlacked ? "取消遮蔽" : "遮蔽",
                isActive: isBlacked,
                activeColor: .indigo,
                isDisabled: blackOutDisabled
            ) {
                let toggledOn = BlackOutController.shared.toggleBlackOut(for: display.displayID)
                if !isBlacked && !toggledOn {
                    onError("安全保护：当前只剩最后一块点亮屏幕，无法开启暗屏遮蔽。")
                }
                manager.notifyLightUIUpdate()
                manager.onDisplaysUpdated?()
            }
            .help(blackOutDisabled
                  ? "至少保留一块可见屏幕。"
                  : "遮蔽屏幕并保留窗口位置。双击或按 Esc 取消。")

            // Tile 3: Orientation Rotation Menu
            if display.canRotate {
                DisplayActionButton(
                    symbol: "crop.rotate",
                    label: display.orientation == 0 ? "旋转" : "\(display.orientation)°",
                    isActive: display.orientation != 0,
                    activeColor: .accentColor
                ) {
                    let items = [0, 90, 180, 270].map { deg in
                        ClosureMenuItem(
                            title: deg == 0 ? "0° 横屏默认" : "\(deg)° 旋转",
                            checked: display.orientation == deg
                        ) {
                            self.manager.setOrientation(deg, for: self.display)
                        }
                    }
                    NativeMenuPresenter.popUp(items)
                }
            } else {
                DisplayActionButton(
                    symbol: "sparkles.tv",
                    label: display.isMain ? "当前主屏" : "设为主屏",
                    isActive: display.isMain,
                    activeColor: .accentColor
                ) {
                    if !display.isMain {
                        do {
                            try manager.setAsMainDisplay(display)
                        } catch {
                            onError(error.localizedDescription)
                        }
                    }
                }
            }

            // Tile 4: Expand Image Adjustments & Hardware DDC
            DisplayActionButton(
                symbol: "slider.horizontal.3",
                label: isExpanded ? "收起" : "更多调节",
                isActive: isExpanded,
                activeColor: .accentColor
            ) {
                onToggleExpand()
            }
        }
        .padding(.top, 1)
    }
}

// MARK: - Isolated 120fps Brightness Pill Slider Row (Zero Parent View-Tree Diffing!)

struct DisplayBrightnessSliderRow: View {
    let display: ManagedDisplay
    @ObservedObject var sliderState: DisplaySliderState

    var body: some View {
        let curB = max(0.0, min(1.0, sliderState.tuning.brightness))
        let pct = Int((curB * 100.0).rounded())
        let ddcReady = display.ddcCapabilities?.isResponsive ?? false
        let modeBadge = ModernOSDHUD.dimmingModeBadge(
            isBuiltin: display.isBuiltin,
            preferHDR: display.preferHDR,
            mode: sliderState.tuning.brightnessMode,
            ddcResponsive: ddcReady
        )
        let hdrSoftwarePaused = !display.isBuiltin && display.preferHDR && !ddcReady

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Text("亮度").font(.system(size: 12.5, weight: .medium))
                if !display.isBuiltin {
                    Text(modeBadge.label).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()

                Text(String(format: "%d%%", pct))
                    .font(.system(size: 12.5, weight: .medium)).monospacedDigit()
                    .foregroundStyle(Color.primary.opacity(0.85))
            }

            DisplayAdjustmentSlider(
                value: curB,
                iconName: curB < 0.35 ? "sun.min.fill" : "sun.max.fill",
                accessibilityLabelText: "\(display.name) 亮度",
                accessibilityValueText: "\(pct)% (\(modeBadge.label))",
                onIconTap: {
                    if BlackOutController.shared.isBlackedOut(display.displayID) {
                        BlackOutController.shared.disableBlackOut(for: display.displayID)
                        DisplayManager.shared.notifyLightUIUpdate()
                        DisplayManager.shared.onDisplaysUpdated?()
                    }
                    let nextB = (curB > 0.35) ? 0.25 : 1.0
                    DisplayManager.shared.updateVisualTuning(for: display, persistImmediately: true) {
                        $0.brightness = nextB
                    }
                },
                onChange: { newVal in
                    if BlackOutController.shared.isBlackedOut(display.displayID) && newVal > 0.03 {
                        BlackOutController.shared.disableBlackOut(for: display.displayID)
                        DisplayManager.shared.notifyLightUIUpdate()
                    }
                    DisplayManager.shared.updateVisualTuning(for: display) {
                        $0.brightness = newVal
                    }
                },
                onCommit: {
                    DisplayManager.shared.saveStateNow()
                },
                onScrollDelta: { delta in
                    if delta > 0 && BlackOutController.shared.isBlackedOut(display.displayID) {
                        BlackOutController.shared.disableBlackOut(for: display.displayID)
                        DisplayManager.shared.notifyLightUIUpdate()
                    }
                    DisplayManager.shared.updateVisualTuning(for: display) {
                        $0.brightness = max(0.0, min(1.0, $0.brightness + delta))
                    }
                }
            )
            .opacity(hdrSoftwarePaused ? 0.65 : 1.0)

            if hdrSoftwarePaused {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text("HDR 模式下软件调光已暂停以保护画质")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.88)
                }
                .padding(.top, 1)
            }
        }
    }
}

// MARK: - Isolated 120fps Image Adjustments, ICC, Mirroring & DDC Drawer

enum AdjustmentPage: String, CaseIterable {
    case picture = "画面"
    case hardware = "硬件"
    case connection = "连接"
}

struct DisplayColorAndDDCDrawer: View {
    @ObservedObject private var ui = PopoverUIModel.shared
    @Environment(\.colorScheme) private var colorScheme

    let display: ManagedDisplay
    let allActiveDisplays: [ManagedDisplay]
    @ObservedObject var sliderState: DisplaySliderState
    @ObservedObject private var manager = DisplayManager.shared
    var onError: (String) -> Void = { _ in }

    private var adjustmentTabs: some View {
        HStack(spacing: 0) {
            ForEach(AdjustmentPage.allCases, id: \.self) { page in
                let selected = page == ui.adjustmentPage
                Button { ui.adjustmentPage = page } label: {
                    Text(page.rawValue)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        .frame(maxWidth: .infinity).frame(height: 30)
                        .contentShape(Rectangle())
                        .overlay(alignment: .bottom) {
                            if selected {
                                Capsule().fill(Color.accentColor).frame(width: 32, height: 2)
                            }
                        }
                }
                .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 5))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.top, -8)
    }

    var body: some View {
        let isDark = (colorScheme == .dark)
        let tuning = sliderState.tuning
        let kNorm = (tuning.colorTempKelvin - 3200.0) / (8000.0 - 3200.0)
        let cNorm = (tuning.contrast - 0.70) / (1.30 - 0.70)
        let ddcCaps = display.ddcCapabilities
        let ddcReady = !display.isBuiltin && (ddcCaps?.isResponsive ?? false)
        let ddcHasContrast = ddcReady && (ddcCaps?.lastReadContrast != nil)
        let ddcHasVolume = ddcReady && (ddcCaps?.supportsVolume ?? false)
        let hdrLUTPaused = !display.isBuiltin && display.preferHDR

        let warmthTint: Color? = tuning.colorTempKelvin < 5900 ? .orange : nil

        let section: AdjustmentPage = display.isBuiltin ? .picture : ui.adjustmentPage
        VStack(alignment: .leading, spacing: 13) {
            if !display.isBuiltin { adjustmentTabs }

            if section == .picture {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        Text("色温")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)

                        Spacer()

                        ForEach([(6500, "标准"), (5000, "阅读"), (4100, "夜间"), (3400, "极夜")], id: \.0) { k, label in
                            let active = abs(Int(tuning.colorTempKelvin) - k) < 130
                            Button {
                                DisplayManager.shared.updateVisualTuning(for: display, persistImmediately: true) {
                                    $0.colorTempKelvin = Double(k)
                                }
                            } label: {
                                Text(label)
                                    .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                                    .foregroundStyle(active ? Color.accentColor : Color.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                            }
                            .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 8))
                        }

                        Text(String(format: "%dK", Int(tuning.colorTempKelvin.rounded())))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.primary.opacity(0.84))
                            .frame(width: 52, alignment: .trailing)
                    }

                    DisplayAdjustmentSlider(
                        value: kNorm,
                        iconName: "thermometer.sun.fill",
                        fillTint: warmthTint,
                        accessibilityLabelText: "\(display.name) 色温",
                        accessibilityValueText: "\(Int(tuning.colorTempKelvin.rounded()))K",
                        onIconTap: {
                            DisplayManager.shared.updateVisualTuning(for: display, persistImmediately: true) {
                                $0.colorTempKelvin = 6500.0
                            }
                        },
                        onChange: { frac in
                            let k = 3200.0 + frac * (8000.0 - 3200.0)
                            DisplayManager.shared.updateVisualTuning(for: display) { $0.colorTempKelvin = k }
                        },
                        onCommit: { DisplayManager.shared.saveStateNow() },
                        onScrollDelta: { delta in
                            DisplayManager.shared.updateVisualTuning(for: display) {
                                $0.colorTempKelvin = max(3200.0, min(8000.0, $0.colorTempKelvin + delta * 3600.0))
                            }
                        }
                    )
                }
                .opacity(hdrLUTPaused ? 0.65 : 1.0)

                // 2. Software Contrast Pill Slider
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(ddcHasContrast ? "软件对比度" : "对比度")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(String(format: "%d%%", Int((tuning.contrast * 100).rounded())))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.primary.opacity(0.84))
                    }

                    DisplayAdjustmentSlider(
                        value: cNorm,
                        iconName: "circle.lefthalf.filled",
                        accessibilityLabelText: "\(display.name) 对比度",
                        accessibilityValueText: "\(Int((tuning.contrast * 100).rounded()))%",
                        onIconTap: {
                            DisplayManager.shared.updateVisualTuning(for: display, persistImmediately: true) {
                                $0.contrast = 1.0
                            }
                        },
                        onChange: { frac in
                            let c = 0.70 + frac * (1.30 - 0.70)
                            DisplayManager.shared.updateVisualTuning(for: display) { $0.contrast = c }
                        },
                        onCommit: { DisplayManager.shared.saveStateNow() },
                        onScrollDelta: { delta in
                            DisplayManager.shared.updateVisualTuning(for: display) {
                                $0.contrast = max(0.70, min(1.30, $0.contrast + delta * 0.5))
                            }
                        }
                    )

                    if hdrLUTPaused {
                        HStack(spacing: 4) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.purple)
                            Text(ddcReady
                                 ? "开启 HDR 后，色温和软件对比度暂停调节。"
                                 : "HDR 模式下软件调光已暂停以保护画质")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.88)
                        }
                        .padding(.top, 1)
                    }
                }
                .opacity(hdrLUTPaused ? 0.72 : 1.0)

            }

            if section == .connection {
                if ddcReady {
                    let raw = ddcCaps?.supportedInputSources ?? []
                    let codes = raw.isEmpty ? DDCInputSource.allCases.map(\.rawValue) : raw
                    let current = ddcCaps?.currentInputSource
                    HStack {
                        Text("输入源")
                        Spacer()
                        Button {
                            var choices = codes
                            if let current, !choices.contains(current) { choices.insert(current, at: 0) }
                            NativeMenuPresenter.popUp(choices.map { code in
                                ClosureMenuItem(title: DDCInputSource.label(for: code), checked: current == code) {
                                    _ = manager.switchDDCInputRaw(code, for: display)
                                }
                            })
                        } label: {
                            HStack(spacing: 6) {
                                Text(current.map { DDCInputSource.label(for: $0) } ?? "选择输入源")
                                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9))
                            }
                            .padding(.vertical, 3)
                        }
                        .buttonStyle(.plain)
                    }.font(.system(size: 12))
                }

                if !display.colorLinkModes.isEmpty {
                    let activeLink = display.activeColorLink
                    let isColorLocked = DisplayManager.shared.preferredColorLink(for: display) != nil
                    HStack(spacing: 6) {
                        Text("输出格式").font(.system(size: 12))
                        Spacer(minLength: 4)
                        Button {
                            var items: [NSMenuItem] = []
                            let sdrModes = display.colorLinkModes.filter { !$0.isHDR }
                            let hdrModes = display.colorLinkModes.filter { $0.isHDR }
                            if !sdrModes.isEmpty {
                                items.append(ClosureMenuItem(title: "标准动态范围 SDR", isHeader: true))
                                for mode in sdrModes {
                                    items.append(ClosureMenuItem(title: mode.menuTitle, checked: mode.isCurrent) {
                                        do {
                                            try DisplayManager.shared.applyColorLinkMode(mode, to: self.display.displayID, lockForDisplay: self.display)
                                            ModernOSDHUD.shared.show(
                                                symbol: "lock.fill",
                                                title: "\(self.display.name) → \(mode.shortLabel)（已锁定）",
                                                onDisplayID: self.display.displayID
                                            )
                                        } catch {
                                            self.onError(error.localizedDescription)
                                        }
                                    })
                                }
                            }
                            if !hdrModes.isEmpty {
                                if !items.isEmpty { items.append(.separator()) }
                                items.append(ClosureMenuItem(title: "高动态范围 HDR", isHeader: true))
                                for mode in hdrModes {
                                    items.append(ClosureMenuItem(title: mode.menuTitle, checked: mode.isCurrent) {
                                        do {
                                            try DisplayManager.shared.applyColorLinkMode(mode, to: self.display.displayID, lockForDisplay: self.display)
                                            ModernOSDHUD.shared.show(
                                                symbol: "lock.fill",
                                                title: "\(self.display.name) → \(mode.shortLabel)（已锁定）",
                                                onDisplayID: self.display.displayID
                                            )
                                        } catch {
                                            self.onError(error.localizedDescription)
                                        }
                                    })
                                }
                            }
                            if isColorLocked {
                                items.append(.separator())
                                items.append(ClosureMenuItem(title: "恢复自动选择", symbolName: "lock.open") {
                                    DisplayManager.shared.setPreferredColorLink(nil, for: self.display)
                                    ModernOSDHUD.shared.show(
                                        symbol: "lock.open.fill",
                                        title: "\(self.display.name) 已取消输出格式锁定",
                                        onDisplayID: self.display.displayID
                                    )
                                })
                            }
                            NativeMenuPresenter.popUp(items)
                        } label: {
                            HStack(spacing: 4) {
                                if isColorLocked {
                                    Image(systemName: "lock.fill")
                                        .font(.system(size: 8, weight: .bold))
                                        .foregroundStyle((activeLink?.isRGBFull ?? true) ? Color.green : Color.orange)
                                } else {
                                    Circle()
                                        .fill((activeLink?.isRGBFull ?? true) ? Color.green : Color.orange)
                                        .frame(width: 5.5, height: 5.5)
                                }
                                Text(activeLink?.shortLabel ?? "自动")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3)
                        }
                        .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 10))
                        .help(isColorLocked
                              ? "切屏或唤醒后会恢复所选格式。"
                              : "选择后将记住这块屏幕的输出格式。")
                    }
                }

                HStack {
                    Text("关闭时域抖动").font(.system(size: 12))
                    Spacer()
                    Toggle("关闭时域抖动", isOn: Binding(get: { display.isDitherDisabledLive }, set: { next in
                        if !manager.setDisableDither(next, for: display) { onError("无法调整这块屏幕的时域抖动") }
                    }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .help("仅影响这块显示器。保留系统默认设置通常能让渐变更平滑。")
                }
                if !display.hardwareLinkSummary.isEmpty {
                    Text(display.hardwareLinkSummary)
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }

            if section == .hardware {
                let ddcHint = ddcReady ? "显示器控制已连接" : (display.ddcStatusHint.isEmpty ? "正在检测硬件控制…" : display.ddcStatusHint)
                HStack(spacing: 6) {
                    Circle().fill(ddcReady ? Color.green : Color.secondary).frame(width: 5, height: 5)
                    Text(ddcHint)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(ddcReady ? Color.primary.opacity(0.82) : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(ddcHint)
                    Spacer(minLength: 4)
                    Button {
                        AppleSiliconDDC.shared.probeDDCAsyncIfNeeded(
                            vendor: display.vendor,
                            model: display.model,
                            serial: display.serial,
                            routeID: display.routeID,
                            force: true
                        )
                    } label: {
                        Text("重测")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                    }
                    .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 6))
                }

                if let warn = ddcCaps?.hardwareColorPresetWarning {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.orange)
                        Text(warn)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isDark ? Color.orange.opacity(0.94) : Color(red: 0.72, green: 0.38, blue: 0.0))
                            .lineLimit(1)
                            .minimumScaleFactor(0.78)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 4.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.orange.opacity(isDark ? 0.16 : 0.11))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.orange.opacity(isDark ? 0.30 : 0.22), lineWidth: 0.6)
                    )
                    .help(warn)
                }

                if ddcHasContrast {
                    let hwContrastPct = max(0.0, min(100.0, tuning.ddcContrast))
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("硬件对比度")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%d%%", Int(hwContrastPct.rounded())))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Color.primary.opacity(0.84))
                        }

                        DisplayAdjustmentSlider(
                            value: hwContrastPct / 100.0,
                            iconName: "circle.righthalf.filled",
                            accessibilityLabelText: "\(display.name) 硬件对比度",
                            accessibilityValueText: "\(Int(hwContrastPct.rounded()))%",
                            onIconTap: {
                                DisplayManager.shared.setDDCContrast(50.0, for: display)
                            },
                            onChange: { frac in
                                DisplayManager.shared.setDDCContrast(frac * 100.0, for: display)
                            },
                            onCommit: { DisplayManager.shared.saveStateNow() },
                            onScrollDelta: { delta in
                                let nextC = max(0.0, min(100.0, hwContrastPct + delta * 100.0))
                                DisplayManager.shared.setDDCContrast(nextC, for: display)
                            }
                        )
                    }
                }

                if ddcHasVolume {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("音箱音量")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(tuning.ddcMuted ? "静音" : String(format: "%d%%", Int(tuning.ddcVolume.rounded())))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(tuning.ddcMuted ? Color.red : Color.primary.opacity(0.84))
                        }

                        DisplayAdjustmentSlider(
                            value: tuning.ddcMuted ? 0 : (tuning.ddcVolume / 100.0),
                            iconName: tuning.ddcMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                            accessibilityLabelText: "\(display.name) 硬件音箱音量",
                            accessibilityValueText: tuning.ddcMuted ? "静音" : "\(Int(tuning.ddcVolume.rounded()))%",
                            onIconTap: {
                                DisplayManager.shared.setDDCVolume(tuning.ddcVolume, muted: !tuning.ddcMuted, for: display)
                            },
                            onChange: { frac in
                                DisplayManager.shared.setDDCVolume(frac * 100.0, muted: false, for: display)
                            },
                            onCommit: { DisplayManager.shared.saveStateNow() },
                            onScrollDelta: { delta in
                                let nextV = max(0.0, min(100.0, tuning.ddcVolume + delta * 100.0))
                                DisplayManager.shared.setDDCVolume(nextV, muted: nextV <= 0.5, for: display)
                            }
                        )
                    }
                }

                if ddcReady {
                    HStack {
                        Text("调光方式").font(.system(size: 12))
                        Spacer()
                        Picker("调光方式", selection: Binding(get: { tuning.brightnessMode }, set: {
                            manager.setBrightnessMode($0, for: display)
                        })) {
                            ForEach(BrightnessControlMode.allCases, id: \.self) { mode in
                                Text(mode.shortTitle).tag(mode)
                            }
                        }
                        .labelsHidden().frame(width: 116).controlSize(.small)
                    }
                }
            }

            if section == .picture || (section == .connection && !allActiveDisplays.isEmpty) {
                HStack(spacing: 6) {
                    if section == .picture {
                        Button {
                            DisplayManager.shared.updateVisualTuning(for: display, persistImmediately: true) {
                                $0.inverted.toggle()
                            }
                        } label: {
                            drawerChip(
                                text: tuning.inverted ? "已反色" : "反色阅读",
                                isActive: tuning.inverted,
                                isDark: isDark
                            )
                        }
                        .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 10))

                        Button {
                            DisplayManager.shared.resetDisplayVisuals(for: display)
                        } label: {
                            drawerChip(text: "重置画面", isActive: false, isDark: isDark)
                        }
                        .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 10))

                        Spacer()

                        if !display.iccProfiles.isEmpty {
                            Button {
                                var items: [NSMenuItem] = []
                                if !display.isBuiltin, let chrom = display.edidChromaticity, chrom.isWideGamut, display.needsEDIDGamutFix {
                                    let p3Pct = Int((chrom.gamutRatioVsP3 * 100.0).rounded())
                                    items.append(ClosureMenuItem(title: "使用显示器色域 (\(p3Pct)% P3)", symbolName: "wand.and.stars") {
                                        do {
                                            _ = try DisplayManager.shared.applyEDIDTrueGamutICC(for: self.display)
                                            ModernOSDHUD.shared.show(
                                                symbol: "paintpalette.fill",
                                                title: "\(self.display.name) → EDID 真实广色域 (\(p3Pct)% P3)",
                                                onDisplayID: self.display.displayID
                                            )
                                        } catch {
                                            self.onError(error.localizedDescription)
                                        }
                                    })
                                    items.append(.separator())
                                }
                                items.append(contentsOf: display.iccProfiles.map { prof in
                                    let isCur = (prof.url.standardizedFileURL == display.activeICCURL?.standardizedFileURL)
                                    return ClosureMenuItem(title: prof.name, checked: isCur) {
                                        DisplayManager.shared.setICCProfile(url: prof.isFactory ? nil : prof.url, for: self.display)
                                    }
                                })
                                NativeMenuPresenter.popUp(items)
                            } label: {
                                drawerChip(
                                    text: display.needsEDIDGamutFix ? "更新 ICC ▾" : "ICC 色彩 ▾",
                                    isActive: display.needsEDIDGamutFix,
                                    activeTint: .purple,
                                    isDark: isDark
                                )
                            }
                            .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 10))
                        }

                    }
                    if !allActiveDisplays.isEmpty && (display.isBuiltin || section == .connection) {
                        Button {
                            var items: [NSMenuItem] = []
                            if !display.isMain && display.mirroredMasterID == nil {
                                items.append(ClosureMenuItem(title: "将「\(display.name)」设为主屏幕", symbolName: "sparkles.tv") {
                                    do {
                                        try DisplayManager.shared.setAsMainDisplay(self.display)
                                    } catch {
                                        self.onError(error.localizedDescription)
                                    }
                                })
                                items.append(.separator())
                            }
                            if display.mirroredMasterID != nil {
                                items.append(ClosureMenuItem(title: "停止镜像", symbolName: "rectangle.split.2x1") {
                                    do {
                                        try DisplayManager.shared.setUserMirroring(slaveDisplayID: self.display.displayID, masterDisplayID: nil)
                                    } catch {
                                        self.onError(error.localizedDescription)
                                    }
                                })
                            } else {
                                for other in allActiveDisplays {
                                    items.append(ClosureMenuItem(title: "镜像「\(other.name)」画面", symbolName: "rectangle.on.rectangle") {
                                        do {
                                            try DisplayManager.shared.setUserMirroring(slaveDisplayID: self.display.displayID, masterDisplayID: other.displayID)
                                        } catch {
                                            self.onError(error.localizedDescription)
                                        }
                                    })
                                }
                            }
                            NativeMenuPresenter.popUp(items)
                        } label: {
                            drawerChip(
                                text: display.mirroredMasterID != nil ? "镜像中 ▾" : "多屏与镜像 ▾",
                                isActive: display.mirroredMasterID != nil,
                                isDark: isDark
                            )
                        }
                        .buttonStyle(ControlCenterInteractiveButtonStyle(cornerRadius: 10))
                    }
                }
            }
        }
        .padding(.bottom, 6)
    }

    private func drawerChip(text: String, isActive: Bool, activeTint: Color = .accentColor, isDark: Bool) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: isActive ? .medium : .regular))
            .foregroundStyle(isActive ? activeTint : Color.primary.opacity(0.85))
            .lineLimit(1)
            .padding(.horizontal, 5).padding(.vertical, 3)
    }
}
