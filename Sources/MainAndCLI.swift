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

// MARK: - 0A. Single-Track LaunchAgent Manager (Scheme A: Keeps KeepAlive Crash Recovery, Eliminates Dual-Autostart!)

enum LaunchAgentManager {
    static let label = "io.github.Jrdgr-FE.DisplaySwitch"
    static let appExecutablePath = "/Applications/DisplaySwitch.app/Contents/MacOS/DisplaySwitch"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var restartMarkerURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/display-switch/.restarting")
    }

    /// Consumes a fresh `.restarting` marker written by `build.sh` right before `launchctl kickstart -k`
    /// so upgrade restarts preserve soft-disconnected displays & LUTs while explicit user Quit obeys `restoreOnQuit`.
    static func consumeRestartMarkerIfFresh(maxAgeSec: TimeInterval = 20.0) -> Bool {
        let fm = FileManager.default
        let path = restartMarkerURL.path
        guard fm.fileExists(atPath: path) else { return false }
        defer { try? fm.removeItem(atPath: path) }
        if let attrs = try? fm.attributesOfItem(atPath: path),
           let mdate = attrs[.modificationDate] as? Date {
            return abs(Date().timeIntervalSince(mdate)) <= maxAgeSec
        }
        return true
    }

    static func clearStaleRestartMarker() {
        let fm = FileManager.default
        let path = restartMarkerURL.path
        if fm.fileExists(atPath: path) {
            try? fm.removeItem(atPath: path)
        }
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    /// Clean up any legacy SMAppService login-item registration so macOS NEVER spawns two GUI instances at login.
    static func cleanupLegacySMAppService() {
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
        }
    }

    static func setEnabled(_ enabled: Bool) throws {
        cleanupLegacySMAppService()
        let fm = FileManager.default
        let uid = getuid()
        let domain = "gui/\(uid)"
        let serviceTarget = "\(domain)/\(label)"

        if enabled {
            let dir = plistURL.deletingLastPathComponent()
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let plistContent = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>Label</key>
                <string>\(label)</string>
                <key>ProgramArguments</key>
                <array>
                    <string>\(appExecutablePath)</string>
                </array>
                <key>RunAtLoad</key>
                <true/>
                <key>KeepAlive</key>
                <dict>
                    <key>SuccessfulExit</key>
                    <false/>
                </dict>
                <key>ProcessType</key>
                <string>Interactive</string>
            </dict>
            </plist>
            """
            try plistContent.write(to: plistURL, atomically: true, encoding: .utf8)
            _ = runLaunchctl(["enable", serviceTarget])
            // Only bootstrap if launchd isn't already managing this agent (avoids duplicate spawn)
            if runLaunchctl(["print", serviceTarget]) != 0 {
                let rc = runLaunchctl(["bootstrap", domain, plistURL.path])
                if rc != 0 {
                    throw NSError(
                        domain: "LaunchAgentManager",
                        code: Int(rc),
                        userInfo: [NSLocalizedDescriptionKey: "launchctl bootstrap 失败（退出码 \(rc)），请检查系统设置「登录项与扩展」权限"]
                    )
                }
            }
        } else {
            // Remove plist + disable service WITHOUT calling `bootout` so we don't SIGTERM our own live session!
            if fm.fileExists(atPath: plistURL.path) {
                try fm.removeItem(at: plistURL)
            }
            _ = runLaunchctl(["disable", serviceTarget])
        }
    }

    @discardableResult
    private static func runLaunchctl(_ args: [String]) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            return -1
        }
    }
}

// MARK: - 0B. Single-Instance GUI Guard (Prevents Double EventTap / State Split-Brain)

final class SingleInstanceGuard {
    static let shared = SingleInstanceGuard()
    static let reopenPanelNotification = Notification.Name("io.github.Jrdgr-FE.DisplaySwitch.reopenPanel")

    private var lockFD: Int32 = -1
    private let lockPath: String

    private init() {
        let configDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/display-switch", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: configDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        self.lockPath = configDir.appendingPathComponent("gui.lock").path
    }

    /// Acquires exclusive non-blocking flock; if another GUI instance is alive, asks it to pop open its panel and returns false.
    func acquireOrNotifyExisting(notify: Bool = true) -> Bool {
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return false }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            lockFD = fd
            let pidStr = "\(ProcessInfo.processInfo.processIdentifier)\n"
            ftruncate(fd, 0)
            lseek(fd, 0, SEEK_SET)
            _ = pidStr.withCString { Darwin.write(fd, $0, strlen($0)) }
            return true
        }
        close(fd)
        guard notify else { return false }
        DistributedNotificationCenter.default().post(name: Self.reopenPanelNotification, object: nil)
        usleep(60_000)
        return false
    }

    func release() {
        if lockFD >= 0 {
            flock(lockFD, LOCK_UN)
            close(lockFD)
            lockFD = -1
        }
    }
}

// MARK: - 0C. Lightweight Unix Domain Socket IPC (Unifies CLI ↔ Live GUI Daemon!)

struct ControlIPCRequest: Codable {
    let args: [String]
}

struct ControlIPCResponse: Codable, Equatable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

enum ControlIPCClientResult: Equatable {
    case delivered(ControlIPCResponse)
    case daemonUnavailable
    case transportError(String)
}

enum ControlIPCPath {
    static var socketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/display-switch/control.sock")
            .path
    }
}

private func ipcConfigureNoSigPipe(_ fd: Int32) {
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
}

private func ipcWriteAll(_ fd: Int32, data: Data) -> Bool {
    return data.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return false }
        var written = 0
        while written < data.count {
            let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
            if n > 0 {
                written += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}

final class ControlIPCServer {
    static let shared = ControlIPCServer()

    private let queue = DispatchQueue(label: "io.github.Jrdgr-FE.DisplaySwitch.ipc", qos: .userInitiated)
    private var serverFD: Int32 = -1
    private var isRunning: Bool = false
    private let lifecycle = NSLock()

    private func stopped() -> Bool {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        return !isRunning
    }

    private init() {}

    func start(handler: @escaping ([String]) -> ControlIPCResponse) {
        guard !isRunning else { return }
        let path = ControlIPCPath.socketPath
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < maxLen else {
            close(fd)
            return
        }
        _ = path.withCString { cstr in
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                    strncpy(dst, cstr, maxLen - 1)
                }
            }
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.bind(fd, sptr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            close(fd)
            return
        }
        chmod(path, 0o600)
        guard listen(fd, 8) == 0 else {
            close(fd)
            unlink(path)
            return
        }

        serverFD = fd
        lifecycle.lock()
        isRunning = true
        lifecycle.unlock()

        // The listener belongs to the main queue. The worker uses a stable descriptor until shutdown
        // wakes accept(), avoiding unsynchronized reads of mutable lifecycle fields.
        queue.async { [weak self] in
            while let self {
                guard !self.stopped() else { break }
                let clientFD = accept(fd, nil, nil)
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    break
                }
                self.handleClient(clientFD, handler: handler)
            }
        }
    }

    private func handleClient(_ clientFD: Int32, handler: @escaping ([String]) -> ControlIPCResponse) {
        defer { close(clientFD) }
        ipcConfigureNoSigPipe(clientFD)
        var rcvTV = timeval(tv_sec: 3, tv_usec: 0)
        var sndTV = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &rcvTV, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &sndTV, socklen_t(MemoryLayout<timeval>.size))

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while data.count < 65_536 {
            let n = Darwin.read(clientFD, &buf, buf.count)
            if n > 0 {
                data.append(buf, count: n)
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }

        guard let req = try? JSONDecoder().decode(ControlIPCRequest.self, from: data) else { return }
        // Handler runs off-main only for slow DDC I2C commands (`input`), while normal state queries/mutations sync on main.
        let resp = handler(req.args)
        if let outData = try? JSONEncoder().encode(resp) {
            _ = ipcWriteAll(clientFD, data: outData)
        }
    }

    func stop() {
        lifecycle.lock()
        let wasRunning = isRunning || serverFD >= 0
        isRunning = false
        lifecycle.unlock()
        if serverFD >= 0 {
            let fd = serverFD
            serverFD = -1
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        if wasRunning {
            unlink(ControlIPCPath.socketPath)
        }
    }
}

enum ControlIPCClient {
    static func classifyConnectError(_ err: Int32) -> ControlIPCClientResult {
        if err == ENOENT || err == ECONNREFUSED {
            return .daemonUnavailable
        }
        return .transportError("❌ 连接常驻进程 IPC 失败（errno=\(err)）")
    }

    static func send(args: [String], timeoutSec: Int = 15) -> ControlIPCClientResult {
        let path = ControlIPCPath.socketPath
        guard FileManager.default.fileExists(atPath: path) else { return .daemonUnavailable }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .daemonUnavailable }
        defer { close(fd) }
        ipcConfigureNoSigPipe(fd)

        var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < maxLen else { return .daemonUnavailable }
        _ = path.withCString { cstr in
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                    strncpy(dst, cstr, maxLen - 1)
                }
            }
        }

        let connRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.connect(fd, sptr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connRes == 0 else {
            return classifyConnectError(errno)
        }

        guard let payload = try? JSONEncoder().encode(ControlIPCRequest(args: args)) else {
            return .transportError("❌ 序列化 IPC 请求失败")
        }
        guard ipcWriteAll(fd, data: payload) else {
            return .transportError("❌ 向常驻进程发送 IPC 请求失败（未重复本地执行）")
        }
        shutdown(fd, SHUT_WR)

        var respData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        var readTimedOut = false
        while respData.count < 512_000 {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                respData.append(buf, count: n)
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    readTimedOut = true
                }
                break
            }
        }
        if let decoded = try? JSONDecoder().decode(ControlIPCResponse.self, from: respData) {
            return .delivered(decoded)
        }
        if readTimedOut {
            return .transportError("❌ 常驻进程 IPC 响应超时（\(timeoutSec)s，指令已送达，未重复本地执行）")
        }
        return .transportError("❌ 常驻进程 IPC 响应中断或格式异常（指令已送达，未重复本地执行）")
    }
}

// MARK: - SymbolicHotKey Safety Guard (Always Restore macOS Native Keys on Exit/Kill)

private let kManagedBrightnessSymbolicHotKeyIDs: [Int32] = [53, 54, 55, 56, 104, 105, 106, 107]

func restoreSystemBrightnessSymbolicHotKeys() {
    for id in kManagedBrightnessSymbolicHotKeyIDs {
        _ = CGSSetSymbolicHotKeyEnabled(id, true)
    }
}

// MARK: - 1. Global Carbon Hotkey Center (F14/F15 + Shortcuts + Safe Repeat Guard — Zero Race with EventTap!)

final class GlobalHotkeyCenter {
    static let shared = GlobalHotkeyCenter()

    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var eventHandlerRef: EventHandlerRef?
    private var holdRepeatTimer: DispatchSourceTimer?
    private var activeHeldID: UInt32?
    private var activeHeldKeyCode: CGKeyCode?
    private var holdStartTime: CFAbsoluteTime = 0

    var onAction: ((UInt32) -> Void)?

    // Hotkey IDs
    static let idToggleDisplay: UInt32        = 1   // ⌃⌥⌘D
    static let idComboBrightUp: UInt32        = 2   // ⌃⌥⌘↑
    static let idComboBrightDown: UInt32      = 3   // ⌃⌥⌘↓
    static let idPreset1: UInt32              = 4   // ⌃⌥⌘1
    static let idPreset2: UInt32              = 5   // ⌃⌥⌘2
    static let idUndoLocationProfile: UInt32  = 6   // ⌃⌥⌘Z (Undo auto location switch)

    // External Keyboard F14/F15 Brightness Keys (Native ☀️ Media Keys are owned cleanly by MediaKeyEventTap!)
    static let idF15BrightUp: UInt32          = 14  // F15 (VK 113)
    static let idF14BrightDown: UInt32        = 15  // F14 (VK 107)
    static let idF15BrightUpFine: UInt32      = 16  // ⇧⌥F15
    static let idF14BrightDownFine: UInt32    = 17  // ⇧⌥F14

    static func isRepeatableBrightnessID(_ id: UInt32) -> Bool {
        return (id >= 14 && id <= 17) || id == idComboBrightUp || id == idComboBrightDown
    }

    private static func cgKeyCode(for id: UInt32) -> CGKeyCode? {
        switch id {
        case idComboBrightUp: return CGKeyCode(kVK_UpArrow)
        case idComboBrightDown: return CGKeyCode(kVK_DownArrow)
        case idF15BrightUp, idF15BrightUpFine: return CGKeyCode(kVK_F15)
        case idF14BrightDown, idF14BrightDownFine: return CGKeyCode(kVK_F14)
        default: return nil
        }
    }

    private init() {}

    func refreshRegistrations() {
        stopRepeatTimer()
        unregisterAll()
        installHandlerIfNeeded()

        let st = DisplayManager.shared.state
        let comboMods = UInt32(cmdKey | optionKey | controlKey)
        let fineMods = UInt32(shiftKey | optionKey)

        if st.hotkeyEnabled {
            registerKey(id: Self.idToggleDisplay, keyCode: UInt32(kVK_ANSI_D), modifiers: comboMods)
            registerKey(id: Self.idPreset1, keyCode: UInt32(kVK_ANSI_1), modifiers: comboMods)
            registerKey(id: Self.idPreset2, keyCode: UInt32(kVK_ANSI_2), modifiers: comboMods)
            registerKey(id: Self.idUndoLocationProfile, keyCode: UInt32(kVK_ANSI_Z), modifiers: comboMods)
        }

        if st.brightnessHotkeysEnabled ?? true {
            registerKey(id: Self.idComboBrightUp, keyCode: UInt32(kVK_UpArrow), modifiers: comboMods)
            registerKey(id: Self.idComboBrightDown, keyCode: UInt32(kVK_DownArrow), modifiers: comboMods)
        }

        if st.nativeBrightnessKeysEnabled ?? true {
            // F14/F15 (53..56) are handled cleanly via Carbon RegisterEventHotKey;
            // Apple Silicon ☀️ (104..107) are disabled ONLY when .defaultTap is actively swallowing NX_SYSDEFINED (eliminates 80ms race!).
            let swallowingTap = AXIsProcessTrusted() && MediaKeyEventTap.shared.isSwallowingTap
            let idsToDisable: [Int32] = swallowingTap ? kManagedBrightnessSymbolicHotKeyIDs : [53, 54, 55, 56]
            for symID in kManagedBrightnessSymbolicHotKeyIDs {
                _ = CGSSetSymbolicHotKeyEnabled(symID, !idsToDisable.contains(symID))
            }

            registerKey(id: Self.idF15BrightUp, keyCode: UInt32(kVK_F15), modifiers: 0)
            registerKey(id: Self.idF14BrightDown, keyCode: UInt32(kVK_F14), modifiers: 0)
            registerKey(id: Self.idF15BrightUpFine, keyCode: UInt32(kVK_F15), modifiers: fineMods)
            registerKey(id: Self.idF14BrightDownFine, keyCode: UInt32(kVK_F14), modifiers: fineMods)
        } else {
            restoreSystemBrightnessSymbolicHotKeys()
        }
    }

    func shutdownAndRestoreSystemKeys() {
        stopRepeatTimer()
        unregisterAll()
        restoreSystemBrightnessSymbolicHotKeys()
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventSpecs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]

        let callback: EventHandlerUPP = { _, eventRef, _ in
            guard let eventRef else { return noErr }
            let kind = GetEventKind(eventRef)
            var hkID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            guard status == noErr else { return noErr }
            let id = hkID.id

            DispatchQueue.main.async {
                let center = GlobalHotkeyCenter.shared
                if kind == UInt32(kEventHotKeyPressed) {
                    center.onAction?(id)
                    if GlobalHotkeyCenter.isRepeatableBrightnessID(id) {
                        center.startRepeatTimer(for: id)
                    }
                } else if kind == UInt32(kEventHotKeyReleased) {
                    if center.activeHeldID == id {
                        center.stopRepeatTimer()
                    }
                }
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            2,
            &eventSpecs,
            nil,
            &eventHandlerRef
        )
    }

    private static func requiredModifierFlags(for id: UInt32) -> CGEventFlags? {
        switch id {
        case idComboBrightUp, idComboBrightDown:
            return [.maskCommand, .maskAlternate, .maskControl]
        case idF15BrightUpFine, idF14BrightDownFine:
            return [.maskShift, .maskAlternate]
        default:
            return nil
        }
    }

    private func startRepeatTimer(for id: UInt32) {
        stopRepeatTimer()
        activeHeldID = id
        activeHeldKeyCode = Self.cgKeyCode(for: id)
        holdStartTime = CFAbsoluteTimeGetCurrent()

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(300), repeating: .milliseconds(55))
        timer.setEventHandler { [weak self] in
            guard let self, self.activeHeldID == id else { return }
            // Hard safety ceiling (4.0s) + live physical key & modifier state verification prevents runaway repeat!
            if CFAbsoluteTimeGetCurrent() - self.holdStartTime > 4.0 {
                self.stopRepeatTimer()
                return
            }
            if let kc = self.activeHeldKeyCode,
               !CGEventSource.keyState(.combinedSessionState, key: kc) {
                self.stopRepeatTimer()
                return
            }
            if let reqMods = Self.requiredModifierFlags(for: id) {
                let liveFlags = CGEventSource.flagsState(.combinedSessionState)
                if !liveFlags.contains(reqMods) {
                    self.stopRepeatTimer()
                    return
                }
            }
            self.onAction?(id)
        }
        holdRepeatTimer = timer
        timer.resume()
    }

    func stopRepeatTimer() {
        holdRepeatTimer?.cancel()
        holdRepeatTimer = nil
        activeHeldID = nil
        activeHeldKeyCode = nil
    }

    private func registerKey(id: UInt32, keyCode: UInt32, modifiers: UInt32) {
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: OSType(0x4453_5052), id: id)
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hkID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRefs[id] = ref
        }
    }

    private func unregisterAll() {
        for ref in hotKeyRefs.values {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
    }
}

// MARK: - 2. Dual-Tier MediaKey EventTap (Zero-Crosstalk .defaultTap / .listenOnly + CoreAudio Volume Gate!)

final class MediaKeyEventTap {
    static let shared = MediaKeyEventTap()

    static let nxKeySoundUp: Int        = 0
    static let nxKeySoundDown: Int      = 1
    static let nxKeyBrightnessUp: Int   = 2
    static let nxKeyBrightnessDown: Int = 3
    static let nxKeyMute: Int           = 7

    fileprivate var eventTap: CFMachPort?
    private(set) var isSwallowingTap: Bool = false
    private var runLoopSource: CFRunLoopSource?
    private var fallbackGlobalMonitor: Any?
    private var permissionPollTimer: Timer?
    private var cachedAudioOutput: CoreAudioOutputMonitor.DefaultOutputInfo?
    private var audioListenerInstalled: Bool = false
    private var audioListenerBlock: AudioObjectPropertyListenerBlock?

    /// (delta, fromListenOnlyTap)
    var onBrightnessStep: ((Double, Bool) -> Void)?
    var onExternalVolumeStep: ((Double?, Bool) -> Void)?

    private init() {}

    /// Live key-capture diagnosis: which permissions the running app actually has and whether the tap is receiving events.
    var keyCaptureDiagnosis: (axTrusted: Bool, inputMonitoring: Bool, tapExists: Bool, tapEnabled: Bool, swallowing: Bool, usingFallbackMonitor: Bool) {
        let tapEnabled = eventTap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false
        return (
            axTrusted: AXIsProcessTrusted(),
            inputMonitoring: CGPreflightListenEventAccess(),
            tapExists: eventTap != nil,
            tapEnabled: tapEnabled,
            swallowing: isSwallowingTap,
            usingFallbackMonitor: fallbackGlobalMonitor != nil
        )
    }

    /// True when keyboard brightness/volume keys can reach the app while the panel is closed.
    var canCaptureMediaKeysInBackground: Bool {
        let d = keyCaptureDiagnosis
        return (d.tapExists && d.tapEnabled) || (d.usingFallbackMonitor && d.axTrusted)
    }

    func refreshTap() {
        stopTap(keepPermissionWatcher: true)
        let st = DisplayManager.shared.state
        let wantTap = (st.nativeBrightnessKeysEnabled ?? true) || (st.nativeVolumeKeysEnabled ?? true)
        guard wantTap else { return }

        installAudioOutputCacheIfNeeded()
        let trusted = AXIsProcessTrusted()
        startTap(allowSwallowing: trusted)
    }

    private func installAudioOutputCacheIfNeeded() {
        cachedAudioOutput = CoreAudioOutputMonitor.shared.currentDefaultOutput()
        guard !audioListenerInstalled else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.cachedAudioOutput = CoreAudioOutputMonitor.shared.currentDefaultOutput()
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            DispatchQueue.main,
            block
        ) == noErr {
            audioListenerBlock = block
            audioListenerInstalled = true
        }
    }

    private func removeAudioOutputListener() {
        guard audioListenerInstalled, let block = audioListenerBlock else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            DispatchQueue.main,
            block
        )
        audioListenerInstalled = false
        audioListenerBlock = nil
    }

    /// Zero-IPC fast lookup of active external displays whose audio matches the cached CoreAudio default output
    /// AND whose DDC VCP 0x62 volume is confirmed responsive (safe to call inside CGEventTapCallBack!).
    func volumeRoutingTargets() -> [ManagedDisplay] {
        let mgr = DisplayManager.shared
        let activeExts = mgr.displays.filter { $0.isActive && !$0.isBuiltin }
        guard !activeExts.isEmpty else { return [] }
        let output = cachedAudioOutput ?? CoreAudioOutputMonitor.shared.currentDefaultOutput()
        guard let output else { return [] }

        let isDisplayTransport = (output.transportType == kAudioDeviceTransportTypeHDMI
            || output.transportType == kAudioDeviceTransportTypeDisplayPort)
        let isUSBTB = (output.transportType == kAudioDeviceTransportTypeUSB
            || output.transportType == kAudioDeviceTransportTypeThunderbolt)

        let candidates = activeExts.filter { disp in
            let nameMatches = !output.name.isEmpty && (
                output.name.localizedCaseInsensitiveContains(disp.name)
                || disp.name.localizedCaseInsensitiveContains(output.name)
            )
            if isDisplayTransport {
                return activeExts.count <= 1 || nameMatches
            }
            return isUSBTB && nameMatches
        }
        guard candidates.count == 1, let disp = candidates.first,
              AppleSiliconDDC.shared.supportsAudioVolumeDDC(
                vendor: disp.vendor, model: disp.model, serial: disp.serial,
                routeID: disp.routeID
              ) else { return [] }
        return [disp]
    }

    func startAccessibilityWatcher(promptOnce: Bool) {
        if promptOnce && !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
        guard !AXIsProcessTrusted() else { return }
        schedulePermissionCheck(delay: 5)
    }

    private func schedulePermissionCheck(delay: TimeInterval) {
        let t = Timer(fire: Date(timeIntervalSinceNow: delay), interval: 0, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.permissionPollTimer = nil
            guard AXIsProcessTrusted() else {
                self.schedulePermissionCheck(delay: min(60, delay * 2))
                return
            }
            self.refreshTap()
            GlobalHotkeyCenter.shared.refreshRegistrations()
            DisplayManager.shared.notifyLightUIUpdate()
            ModernOSDHUD.shared.show(symbol: "checkmark.shield.fill", title: "键盘原生亮度与音量键接管已激活")
        }
        t.tolerance = delay * 0.15
        RunLoop.main.add(t, forMode: .common)
        permissionPollTimer = t
    }

    func requestAccessibilityPermissionPrompt() {
        startAccessibilityWatcher(promptOnce: true)
    }

    private func startTap(allowSwallowing: Bool) {
        let systemDefinedMask = CGEventMask(1 << 14) // NX_SYSDEFINED = 14

        let callback: CGEventTapCallBack = { _, type, cgEvent, _ in
            let tapCenter = MediaKeyEventTap.shared
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let port = tapCenter.eventTap {
                    CGEvent.tapEnable(tap: port, enable: true)
                }
                return Unmanaged.passUnretained(cgEvent)
            }

            guard type.rawValue == 14,
                  let nsEvent = NSEvent(cgEvent: cgEvent),
                  nsEvent.subtype.rawValue == 8 else {
                return Unmanaged.passUnretained(cgEvent)
            }

            let consumed = tapCenter.processMediaNSEvent(nsEvent)
            if consumed && tapCenter.isSwallowingTap {
                return nil
            }
            return Unmanaged.passUnretained(cgEvent)
        }

        // Try .defaultTap first when trusted; ALWAYS fall back to .listenOnly (which works WITHOUT Accessibility permission!)
        let primaryOptions: CGEventTapOptions = allowSwallowing ? .defaultTap : .listenOnly
        var createdTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: primaryOptions,
            eventsOfInterest: systemDefinedMask,
            callback: callback,
            userInfo: nil
        )
        var swallowing = allowSwallowing

        if createdTap == nil && allowSwallowing {
            createdTap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .listenOnly,
                eventsOfInterest: systemDefinedMask,
                callback: callback,
                userInfo: nil
            )
            swallowing = false
        }

        if let tap = createdTap {
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            self.eventTap = tap
            self.isSwallowingTap = swallowing
            self.runLoopSource = source
        } else {
            // Ultimate fallback: AppKit global systemDefined monitor (also requires zero permissions)
            self.fallbackGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .systemDefined) { [weak self] ev in
                guard ev.subtype.rawValue == 8 else { return }
                _ = self?.processMediaNSEvent(ev)
            }
        }
    }

    @discardableResult
    func processMediaNSEvent(_ nsEvent: NSEvent) -> Bool {
        let data1 = nsEvent.data1
        let keyCode = (data1 & 0xFFFF_0000) >> 16
        let keyFlags = data1 & 0x0000_FFFF
        let keyState = (keyFlags & 0xFF00) >> 8
        let isKeyDown = (keyState == 0x0A)
        let isRepeat = (keyFlags & 0x01) != 0
        let mods = nsEvent.modifierFlags
        let isFine = mods.contains(.shift) && mods.contains(.option)

        let st = DisplayManager.shared.state

        if (keyCode == Self.nxKeyBrightnessUp || keyCode == Self.nxKeyBrightnessDown),
           (st.nativeBrightnessKeysEnabled ?? true) {
            if isKeyDown {
                let unit = isFine ? (1.0 / 64.0) : (1.0 / 16.0)
                let delta = (keyCode == Self.nxKeyBrightnessUp) ? unit : -unit
                let listenOnly = !isSwallowingTap
                DispatchQueue.main.async { [weak self] in
                    self?.onBrightnessStep?(delta, listenOnly)
                }
            }
            return isSwallowingTap
        }

        if (keyCode == Self.nxKeySoundUp || keyCode == Self.nxKeySoundDown || keyCode == Self.nxKeyMute),
           (st.nativeVolumeKeysEnabled ?? true) {
            // Fast cached CoreAudio + DDC check (ZERO AX/CoreAudio IPC in CGEventTapCallBack!)
            // Routes to whichever external monitor owns macOS audio output regardless of mouse position.
            let eligible = volumeRoutingTargets()
            if !eligible.isEmpty {
                if isKeyDown && !(keyCode == Self.nxKeyMute && isRepeat) {
                    let step = isFine ? (100.0 / 64.0) : (100.0 / 16.0)
                    DispatchQueue.main.async { [weak self] in
                        if keyCode == Self.nxKeyMute {
                            self?.onExternalVolumeStep?(nil, true)
                        } else {
                            let d = (keyCode == Self.nxKeySoundUp) ? step : -step
                            self?.onExternalVolumeStep?(d, false)
                        }
                    }
                }
                return isSwallowingTap
            }
        }

        return false
    }

    func stopTap(keepPermissionWatcher: Bool = false) {
        if !keepPermissionWatcher {
            permissionPollTimer?.invalidate()
            permissionPollTimer = nil
            removeAudioOutputListener()
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        if let mon = fallbackGlobalMonitor {
            NSEvent.removeMonitor(mon)
            fallbackGlobalMonitor = nil
        }
        eventTap = nil
        runLoopSource = nil
        isSwallowingTap = false
    }
}

// MARK: - 3. Arrowless Floating Control Center Glass Panel + AppDelegate

final class FloatingControlCenterPanel: NSPanel {
    var onOpenSettings: (() -> Void)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "," {
            onOpenSettings?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onEscape?()
        } else {
            super.keyDown(with: event)
        }
    }
}

enum PowerWatchdogTier: Equatable {
    case idleOff
    case sleepPaused
    case armedBackstop
    case clamshellBackstop
}

enum PowerWatchdogPolicy {
    static func desiredTier(
        isAsleep: Bool,
        clamshellClosed: Bool,
        hasRealActiveDisplay: Bool,
        hasSoftDisabledOrCurtained: Bool,
        hasSoftDisabledExternal: Bool
    ) -> PowerWatchdogTier {
        if isAsleep {
            return .sleepPaused
        }
        if clamshellClosed && !hasRealActiveDisplay && !hasSoftDisabledExternal {
            return .clamshellBackstop
        }
        if hasSoftDisabledOrCurtained || !hasRealActiveDisplay {
            return .armedBackstop
        }
        return .idleOff
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let preferences = PreferencesPresenter()
    private func openSettings(_ page: PreferencesPage? = nil) {
        closePopover()
        preferences.show(page)
    }
    private var controlPanel: FloatingControlCenterPanel!
    private var hostingController: NSHostingController<ControlCenterPopoverView>!
    private var anchorTopY: CGFloat = 0
    private var anchorCenterX: CGFloat = 0
    private var isAdjustingFrame: Bool = false
    private let topology = TopologyCoordinator.shared
    private var outsideClickMonitor: Any?
    private var scrollWheelMonitor: Any?
    private var quickWatchdogPasses = 0
    private var previousSupply: String?
    private func powerSupply() -> String? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return nil }
        return IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
    }
    private var builtinBrightnessSyncTimer: Timer?
    private var currentWatchdogTier: PowerWatchdogTier = .idleOff
    private var powerSourceRunLoopSource: CFRunLoopSource?
    private var reconfigCallback: CGDisplayReconfigurationCallBack?
    private var reconfigUserInfo: UnsafeMutableRawPointer?
    private var distributedObservers: [NSObjectProtocol] = []
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?
    private let manager = DisplayManager.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        LaunchAgentManager.cleanupLegacySMAppService()
        LaunchAgentManager.clearStaleRestartMarker()
        installSignalSafetyHandlers()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "屏幕管家 Pro\n• 左键：打开全能屏幕控制面板\n• 右键：打开快捷上下文菜单（恢复/设置/退出）\n• 滚轮上下划图标：免点开面板 120fps 无级丝滑调光\n• 键盘亮度键 ☀️：自动调节鼠标所在显示器亮度"
        }

        // Continuous 120fps pixel-level analog dimming when scrolling / two-finger swiping over the menu bar icon!
        scrollWheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self,
                  let btnWin = self.statusItem.button?.window,
                  event.window == btnWin else {
                return event
            }
            // Never let trackpad momentum/inertia scrolling slam brightness to 0%/100%!
            guard event.momentumPhase.isEmpty else { return event }
            let delta: Double
            if event.hasPreciseScrollingDeltas {
                delta = Double(event.scrollingDeltaY) * 0.0035
            } else {
                delta = Double(event.scrollingDeltaY) * 0.025
            }
            if abs(delta) >= 0.001 {
                self.stepBrightnessOnTargetDisplays(delta: delta, fromListenOnlyTap: false)
            }
            return nil
        }

        let hosting = NSHostingController(rootView: ControlCenterPopoverView())
        hosting.sizingOptions = [.preferredContentSize]
        self.hostingController = hosting

        let panel = FloatingControlCenterPanel(
            contentRect: NSRect(x: 0, y: 0, width: 368, height: 320),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // Standalone .popUpMenu (101) — zero speech-bubble triangle AND zero attachment to NSStatusBarWindow (25)!
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .moveToActiveSpace, .ignoresCycle, .fullScreenAuxiliary]
        panel.contentViewController = hosting
        panel.onEscape = { [weak self] in
            self?.closePopover()
        }
        panel.onOpenSettings = { [weak self] in self?.openSettings() }
        PopoverUIModel.shared.openSettings = { [weak self] page in self?.openSettings(page) }
        PopoverUIModel.shared.onContentResize = { [weak self] in self?.syncPanelFrameKeepingTopAnchor() }
        self.controlPanel = panel
        NativeMenuPresenter.controlPanel = panel

        // Keep top edge anchored directly beneath the menu bar when drawers expand/collapse!
        NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: hosting.view,
            queue: .main
        ) { [weak self] _ in
            self?.syncPanelFrameKeepingTopAnchor()
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.closePopover()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.closePopover()
        }

        manager.onDisplaysUpdated = { [weak self] in
            self?.updateStatusIcon()
            self?.syncFailsafeWatchdog()
        }
        manager.onFailsafeRescued = { [weak self] in
            self?.updateStatusIcon()
            self?.syncFailsafeWatchdog()
            ModernOSDHUD.shared.show(symbol: "display", title: "仅剩单屏连接 · 已自动点亮屏幕")
        }

        topology.onCheck = { [weak self] rescued in
            self?.syncFailsafeWatchdog(reuseLastFailsafeSnapshot: true)
            self?.updateStatusIcon()
            if rescued {
                ModernOSDHUD.shared.show(symbol: "display", title: "仅剩单屏连接 · 已自动点亮屏幕")
            }
        }
        topology.onProfile = { [weak self] profile in
            self?.updateStatusIcon()
            self?.syncFailsafeWatchdog()
            ModernOSDHUD.shared.show(symbol: "mappin.and.ellipse", title: "已切换工位：\(profile.name)（⌃⌥⌘Z 撤销）")
        }
        restoreStartupStates()
        updateStatusIcon()
        syncFailsafeWatchdog()

        // Start MediaKeyEventTap FIRST so GlobalHotkeyCenter knows whether .defaultTap is swallowing NX_SYSDEFINED!
        MediaKeyEventTap.shared.onBrightnessStep = { [weak self] delta, fromListenOnly in
            self?.stepBrightnessOnTargetDisplays(delta: delta, fromListenOnlyTap: fromListenOnly)
        }
        MediaKeyEventTap.shared.onExternalVolumeStep = { [weak self] deltaPct, toggleMute in
            self?.stepExternalVolume(deltaPct: deltaPct, toggleMute: toggleMute)
        }
        MediaKeyEventTap.shared.refreshTap()

        GlobalHotkeyCenter.shared.onAction = { [weak self] id in
            self?.handleGlobalHotkey(id)
        }
        GlobalHotkeyCenter.shared.refreshRegistrations()

        if (manager.state.nativeBrightnessKeysEnabled ?? true) && !AXIsProcessTrusted() {
            // Silent watcher only — never pop up nagging system dialogs on launch
            MediaKeyEventTap.shared.startAccessibilityWatcher(promptOnce: false)
        }

        // Start local Unix Domain Socket IPC server so CLI commands execute cleanly through live GUI daemon
        // (slow blocking DDC `input` runs I2C off-main so the GUI & EventTap never freeze!)
        ControlIPCServer.shared.start { [weak self] args in
            let resp = CLIRunner.executeFromIPCQueue(args: args)
            if ["doctor", "power", "permissions", "perm"].contains(args.first?.lowercased() ?? "") { return resp }
            DispatchQueue.main.async {
                self?.updateStatusIcon()
                self?.syncFailsafeWatchdog()
            }
            return resp
        }

        let callback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
            guard let userInfo else { return }
            if flags.contains(.beginConfigurationFlag) { return }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(userInfo).takeUnretainedValue()
            let event: DisplayEvent = CLIRunner.isTopologyChangingReconfigFlags(flags) ? .configuration : .mode
            DispatchQueue.main.async {
                delegate.topology.receive(event)
            }
        }
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        self.reconfigCallback = callback
        self.reconfigUserInfo = userInfo
        CGDisplayRegisterReconfigurationCallback(callback, userInfo)

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.topology.receive(.screens)
        }

        let wsNC = NSWorkspace.shared.notificationCenter
        wsNC.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleSleepEntered(reason: "system-sleep")
        }
        wsNC.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleSleepEntered(reason: "screens-sleep")
        }
        wsNC.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleSleepExited(.systemWake)
        }
        wsNC.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleSleepExited(.screensWake)
        }

        // Zero-CPU kernel IOKit listeners: instant lid open/close + instant external cable unplug (<10ms, 0 polling!)
        HardwareKernelEventMonitor.shared.onClamshellChanged = { [weak self] isClosed in
            guard let self else { return }
            AmbientLightSyncEngine.shared.syncRuntimePowerState()
            if !isClosed {
                self.handleSleepExited(.lidOpen)
            } else {
                self.syncFailsafeWatchdog()
            }
        }
        HardwareKernelEventMonitor.shared.onExternalDisplayHardwareTerminated = { [weak self] in
            self?.topology.receive(.unplug)
        }
        HardwareKernelEventMonitor.shared.start()

        let dnc = DistributedNotificationCenter.default()
        let reopenObs = dnc.addObserver(
            forName: SingleInstanceGuard.reopenPanelNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, let btn = self.statusItem?.button else { return }
            if !self.controlPanel.isVisible {
                self.togglePopover(btn)
            }
        }
        let unlockObs = dnc.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.topology.receive(.unlock)
        }
        distributedObservers = [reopenObs, unlockObs]

        // Kernel Power-Source Change Interrupt (fires immediately when USB-C monitor PD cable is pulled!)
        previousSupply = powerSupply()
        let psCtx = Unmanaged.passUnretained(self).toOpaque()
        if let psSrc = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async {
                let supply = delegate.powerSupply()
                defer { delegate.previousSupply = supply }
                if let supply, supply == delegate.previousSupply,
                   !delegate.topology.sleeping, delegate.manager.confirmedLitExternal() {
                    PowerScheduleDriver.shared.stats.suppressedPowerEvents += 1
                    return
                }
                delegate.topology.receive(.power)
            }
        }, psCtx)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), psSrc, .commonModes)
            self.powerSourceRunLoopSource = psSrc
        }
    }

    private func handleSleepEntered(reason: String) {
        topology.setSleeping(true)
        stopBuiltinBrightnessSyncTimer()
        manager.noteWakeOrClamshellTransition(duration: 4.0)
        AmbientLightSyncEngine.shared.noteWakeOrTopologyTransition(duration: 4.0)
        AmbientLightSyncEngine.shared.setSystemOrDisplayAsleep(true)
        BrightnessAndColorEngine.shared.setCircadianSleepPaused(true)
        syncFailsafeWatchdog()
    }

    private func handleSleepExited(_ event: DisplayEvent) {
        topology.setSleeping(false)
        AmbientLightSyncEngine.shared.setSystemOrDisplayAsleep(false)
        BrightnessAndColorEngine.shared.setCircadianSleepPaused(false)
        if controlPanel.isVisible { startBuiltinBrightnessSyncTimerIfNeeded() }
        topology.receive(event)
    }

    private func desiredWatchdogTier(reuseLastFailsafeSnapshot: Bool = false) -> PowerWatchdogTier {
        if topology.sleeping {
            return .sleepPaused
        }
        if reuseLastFailsafeSnapshot, let summary = manager.lastWatchdogSnapshotSummary {
            return PowerWatchdogPolicy.desiredTier(
                isAsleep: false,
                clamshellClosed: summary.clamshellClosed,
                hasRealActiveDisplay: summary.hasRealActive,
                hasSoftDisabledOrCurtained: summary.hasSoftDisabledOrCurtained,
                hasSoftDisabledExternal: manager.hasSoftDisabledExternalInState
            )
        }
        let clamshellClosed = SkyLightBridge.shared.isClamshellClosed()
        let realActive = manager.fetchRealActiveDisplayIDs()
        let hasSoftDisabledOrCurtained = realActive.isEmpty
            || manager.hasAnySoftDisabledOrCurtainedDisplay
        return PowerWatchdogPolicy.desiredTier(
            isAsleep: false,
            clamshellClosed: clamshellClosed,
            hasRealActiveDisplay: !realActive.isEmpty,
            hasSoftDisabledOrCurtained: hasSoftDisabledOrCurtained,
            hasSoftDisabledExternal: manager.hasSoftDisabledExternalInState
        )
    }

    private func syncFailsafeWatchdog(reuseLastFailsafeSnapshot: Bool = false) {
        let targetTier = desiredWatchdogTier(reuseLastFailsafeSnapshot: reuseLastFailsafeSnapshot)
        guard currentWatchdogTier != targetTier else { return }
        currentWatchdogTier = targetTier
        quickWatchdogPasses = 0
        if targetTier == .idleOff || targetTier == .sleepPaused {
            PowerScheduleDriver.shared.setWatchdog(nil)
            return
        }
        let armed = targetTier == .armedBackstop
        let reasonTag = armed ? "watchdog-armed" : "watchdog-clamshell"
        PowerScheduleDriver.shared.setWatchdog(armed ? 8 : 30) { [weak self] in
            guard let self, !self.topology.sleeping else { return }
            if armed && self.quickWatchdogPasses < 7 && self.manager.confirmedLitExternal() {
                self.quickWatchdogPasses += 1
                PowerScheduleDriver.shared.stats.fastChecks += 1
                return
            }
            self.quickWatchdogPasses = 0
            if self.manager.enforceSingleOrZeroDisplayFailsafe(reason: reasonTag) {
                self.updateStatusIcon()
                self.syncFailsafeWatchdog(reuseLastFailsafeSnapshot: true)
                ModernOSDHUD.shared.show(
                    symbol: "display",
                    title: "仅剩单屏连接 · 已自动点亮屏幕"
                )
            } else {
                // Reuse the exact snapshot from `enforceSingleOrZeroDisplayFailsafe` above — ZERO redundant WindowServer/CGS scan!
                let nextTier = self.desiredWatchdogTier(reuseLastFailsafeSnapshot: true)
                if nextTier != self.currentWatchdogTier {
                    self.syncFailsafeWatchdog(reuseLastFailsafeSnapshot: true)
                }
            }
        }
    }

    private func installSignalSafetyHandlers() {
        atexit {
            restoreSystemBrightnessSymbolicHotKeys()
        }
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let gracefulShutdown: () -> Void = {
            // Route SIGTERM/SIGINT through NSApp.terminate so applicationWillTerminate ALWAYS saves state & resets LUTs!
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.5) {
                restoreSystemBrightnessSymbolicHotKeys()
                _exit(0)
            }
            NSApp.terminate(nil)
        }

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler(handler: gracefulShutdown)
        termSrc.resume()
        self.sigTermSource = termSrc

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler(handler: gracefulShutdown)
        intSrc.resume()
        self.sigIntSource = intSrc
    }

    func applicationWillTerminate(_ notification: Notification) {
        ControlIPCServer.shared.stop()
        topology.setSleeping(true)
        PowerScheduleDriver.shared.setWatchdog(nil)
        stopBuiltinBrightnessSyncTimer()
        HardwareKernelEventMonitor.shared.stop()
        AmbientLightSyncEngine.shared.configure(enabled: false)
        if let cb = reconfigCallback, let ptr = reconfigUserInfo {
            CGDisplayRemoveReconfigurationCallback(cb, ptr)
            reconfigCallback = nil
            reconfigUserInfo = nil
        }
        if let psSrc = powerSourceRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), psSrc, .commonModes)
            powerSourceRunLoopSource = nil
        }
        let dnc = DistributedNotificationCenter.default()
        for obs in distributedObservers { dnc.removeObserver(obs) }
        distributedObservers.removeAll()

        if let mon = outsideClickMonitor {
            NSEvent.removeMonitor(mon)
        }
        if let sMon = scrollWheelMonitor {
            NSEvent.removeMonitor(sMon)
        }
        closePopover()
        GlobalHotkeyCenter.shared.shutdownAndRestoreSystemKeys()
        MediaKeyEventTap.shared.stopTap()
        BlackOutController.shared.disableAll()
        manager.saveStateNow()

        // Skip `restoreOnQuit` ONLY during seamless `build.sh` upgrade restarts so soft-disconnected
        // displays & active LUTs survive upgrades untouched; explicit user Quit still obeys `restoreOnQuit`.
        let isUpgradeRestart = LaunchAgentManager.consumeRestartMarkerIfFresh()
        if manager.state.restoreOnQuit && !isUpgradeRestart {
            BrightnessAndColorEngine.shared.resetAllColorTables()
            _ = manager.restoreAllDisplays(resetVisualLUT: true, reason: "quit", allowBlockingWait: true)
        }
        // Release single-instance flock STRICTLY LAST so a newly launched daemon never races shutdown mutations!
        SingleInstanceGuard.shared.release()
    }

    private func restoreStartupStates() {
        _ = manager.enforceSingleOrZeroDisplayFailsafe(reason: "startup")
        let list = manager.refreshDisplays()
        for d in list where d.isActive {
            if let savedTuning = manager.state.knownDisplays[d.uuid]?.tuning {
                // On built-in Retina display, preserve macOS's current hardware brightness on launch (already synced in refreshDisplays);
                // only apply startup LUT if custom colorTemp / contrast / invert was configured!
                let isNonDefault = (!d.isBuiltin && abs(savedTuning.brightness - 1.0) > 0.02)
                    || abs(savedTuning.colorTempKelvin - 6500.0) > 50.0
                    || abs(savedTuning.contrast - 1.0) > 0.02
                    || savedTuning.inverted
                if isNonDefault {
                    BrightnessAndColorEngine.shared.applyTuning(
                        d.tuning,
                        to: d.displayID,
                        isBuiltin: d.isBuiltin,
                        vendor: d.vendor,
                        model: d.model,
                        serial: d.serial,
                        routeID: d.routeID,
                        lutOnly: true,
                        preferHDR: d.preferHDR
                    )
                }
            }
        }
        if manager.state.autoCircadianWarmth ?? false {
            BrightnessAndColorEngine.shared.configureCircadianTimer(enabled: true)
        }
        if manager.state.ambientLightFollowEnabled ?? true {
            AmbientLightSyncEngine.shared.configure(enabled: true)
        }
        // Zero-idle power design: built-in brightness sync timer ONLY runs while the menu-bar popover is open!
        stopBuiltinBrightnessSyncTimer()
        manager.seedInitialTopologyFingerprint()
        OffscreenWindowRescuer.shared.seedActiveDisplaySet()
        manager.reapplyExternalDitherPreferenceIfNeeded()
        manager.scheduleReapplyPreferredColorLinks(delayMs: 450, reason: "startup")
    }

    private func startBuiltinBrightnessSyncTimerIfNeeded() {
        guard builtinBrightnessSyncTimer == nil else { return }
        let syncTimer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.manager.syncBuiltinNativeBrightnessFromOS()
        }
        syncTimer.tolerance = 0.35
        RunLoop.main.add(syncTimer, forMode: .common)
        builtinBrightnessSyncTimer = syncTimer
    }

    private func stopBuiltinBrightnessSyncTimer() {
        builtinBrightnessSyncTimer?.invalidate()
        builtinBrightnessSyncTimer = nil
    }

    func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let list = manager.displays.isEmpty ? manager.refreshDisplays(reloadDisk: false) : manager.displays
        let hasDisabled = list.contains(where: { !$0.isActive })
        let symbolName = hasDisabled ? "display" : "display.2"
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "屏幕管家 Pro") {
            img.isTemplate = true
            button.image = img
            button.title = ""
        } else {
            button.title = hasDisabled ? "🖥×1" : "🖥×2"
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let button = statusItem?.button {
            togglePopover(button)
        }
        return false
    }

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover(sender)
            return
        }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            if controlPanel.isVisible {
                closePopover()
            }
            presentStatusBarContextMenu(from: sender)
        } else {
            togglePopover(sender)
        }
    }

    private func presentStatusBarContextMenu(from sender: NSStatusBarButton) {
        let list = manager.refreshDisplays(reloadDisk: false)
        let activeCount = list.filter(\.isActive).count
        var items: [NSMenuItem] = []

        items.append(ClosureMenuItem(title: "打开控制面板", symbolName: "slider.horizontal.below.rectangle") { [weak self] in
            self?.togglePopover(sender)
        })

        items.append(.separator())
        items.append(ClosureMenuItem(title: "显示器", isHeader: true))

        for d in list {
            if d.isActive {
                if d.isMain && activeCount > 1 {
                    let mainItem = ClosureMenuItem(
                        title: "\(d.panelName) · 主屏",
                        symbolName: d.isBuiltin ? "laptopcomputer" : "display",
                        isHeader: true
                    )
                    items.append(mainItem)
                } else if activeCount > 1 {
                    items.append(ClosureMenuItem(
                        title: "关闭 \(d.panelName)",
                        symbolName: "power"
                    ) { [weak self] in
                        do {
                            try self?.manager.setDisplay(d, enabled: false)
                            self?.manager.setQuickTarget(uuid: d.uuid)
                            self?.updateStatusIcon()
                        } catch {
                            ModernOSDHUD.shared.show(symbol: "exclamationmark.triangle.fill", title: error.localizedDescription)
                        }
                    })
                } else {
                    items.append(ClosureMenuItem(
                        title: "\(d.panelName) · 使用中",
                        isHeader: true
                    ))
                }
            } else {
                items.append(ClosureMenuItem(
                    title: "点亮 \(d.panelName)",
                    symbolName: "bolt.fill"
                ) { [weak self] in
                    do {
                        try self?.manager.setDisplay(d, enabled: true)
                        self?.manager.setQuickTarget(uuid: d.uuid)
                        self?.updateStatusIcon()
                    } catch {
                        ModernOSDHUD.shared.show(symbol: "exclamationmark.triangle.fill", title: error.localizedDescription)
                    }
                })
            }
        }

        if list.contains(where: { !$0.isActive }) {
            items.append(ClosureMenuItem(title: "点亮所有屏幕", symbolName: "arrow.counterclockwise") { [weak self] in
                _ = self?.manager.restoreAllDisplays(resetVisualLUT: false, reason: "menu-wake")
                self?.updateStatusIcon()
            })
        }

        items.append(.separator())

        items.append(ClosureMenuItem(title: "屏幕管家设置…", symbolName: "gearshape") { [weak self] in
            self?.openSettings()
        })
        items.append(ClosureMenuItem(title: "系统显示器设置…", symbolName: "display") {
            if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
        })

        items.append(.separator())
        items.append(ClosureMenuItem(title: "退出屏幕管家") {
            NSApp.terminate(nil)
        })

        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items { menu.addItem(item) }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 5), in: sender)
    }

    private func togglePopover(_ sender: NSStatusBarButton) {
        if controlPanel.isVisible {
            closePopover()
        } else {
            _ = manager.refreshDisplays(reloadDisk: false)

            guard let screen: NSScreen = sender.window?.screen
                ?? NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
                ?? NSScreen.main
                ?? NSScreen.screens.first else {
                return
            }
            let vf = screen.visibleFrame
            let w: CGFloat = 368

            if let btnWin = sender.window,
               btnWin.frame.width > 1,
               btnWin.frame.minX >= screen.frame.minX,
               btnWin.frame.minX < screen.frame.maxX {
                let btnRectInScreen = btnWin.convertToScreen(sender.convert(sender.bounds, to: nil))
                anchorCenterX = btnRectInScreen.midX
                anchorTopY = min(vf.maxY - 6, btnRectInScreen.minY - 6)
            } else {
                // Fallback when menu bar item is hidden by Bartender/Ice or invoked via reopen
                anchorCenterX = vf.maxX - w / 2 - 12
                anchorTopY = vf.maxY - 6
            }

            // Dynamically clamp scroll area & panel height using actual visible chrome height (never clips footer on 13"/14" screens!)
            let maxPanelH = max(240, anchorTopY - vf.minY - 12)
            let chromeH = PopoverUIModel.shared.estimatedNonScrollChromeHeight(for: manager.displays)
            PopoverUIModel.shared.maxScrollAreaHeight = max(160, maxPanelH - chromeH)
            hostingController.view.layoutSubtreeIfNeeded()
            let fitting = hostingController.view.fittingSize
            let h: CGFloat = min(maxPanelH, max(180, fitting.height))

            let clampedX = max(vf.minX + 8, min(vf.maxX - w - 8, anchorCenterX - w / 2))
            let originY = max(vf.minY + 8, anchorTopY - h)

            isAdjustingFrame = true
            controlPanel.setFrame(NSRect(x: clampedX, y: originY, width: w, height: h), display: true)
            isAdjustingFrame = false

            NSApp.activate(ignoringOtherApps: true)
            controlPanel.alphaValue = 0.0
            controlPanel.makeKeyAndOrderFront(nil)
            // Recompute the window shadow from the rounded, transparent-cornered content (not the rectangular frame)
            DispatchQueue.main.async { [weak self] in self?.controlPanel.invalidateShadow() }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                controlPanel.animator().alphaValue = 1.0
            }

            if outsideClickMonitor == nil {
                outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                    self?.closePopover()
                }
            }
            manager.syncBuiltinNativeBrightnessFromOS()
            startBuiltinBrightnessSyncTimerIfNeeded()
            // Pick up any brightness change made with the monitor's own OSD buttons
            manager.syncExternalBrightnessFromHardware()
        }
    }

    private func syncPanelFrameKeepingTopAnchor() {
        guard controlPanel?.isVisible == true, !isAdjustingFrame else { return }
        guard let screen = controlPanel.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let vf = screen.visibleFrame
        let maxPanelH = max(240, anchorTopY - vf.minY - 12)
        let chromeH = PopoverUIModel.shared.estimatedNonScrollChromeHeight(for: manager.displays)
        let desiredScrollMax = max(160, maxPanelH - chromeH)
        if abs(PopoverUIModel.shared.maxScrollAreaHeight - desiredScrollMax) > 1.0 {
            PopoverUIModel.shared.maxScrollAreaHeight = desiredScrollMax
        }

        let fitting = hostingController.view.fittingSize
        let w: CGFloat = 368
        let h: CGFloat = min(maxPanelH, max(180, fitting.height))
        let cur = controlPanel.frame
        guard abs(cur.height - h) > 0.5 else { return }

        let clampedX = max(vf.minX + 8, min(vf.maxX - w - 8, anchorCenterX - w / 2))
        let newY = max(vf.minY + 8, anchorTopY - h)

        isAdjustingFrame = true
        controlPanel.setFrame(NSRect(x: clampedX, y: newY, width: w, height: h), display: true, animate: false)
        isAdjustingFrame = false
        controlPanel.invalidateShadow()
    }

    private func closePopover() {
        stopBuiltinBrightnessSyncTimer()
        PopoverUIModel.shared.resetTransientInteractions()
        if controlPanel?.isVisible == true {
            controlPanel.orderOut(nil)
        }
        if let mon = outsideClickMonitor {
            NSEvent.removeMonitor(mon)
            outsideClickMonitor = nil
        }
    }

    private func handleGlobalHotkey(_ id: UInt32) {
        let coarse = 1.0 / 16.0
        let fine = 1.0 / 64.0

        switch id {
        case GlobalHotkeyCenter.idToggleDisplay:
            performQuickToggle()
        case GlobalHotkeyCenter.idComboBrightUp,
             GlobalHotkeyCenter.idF15BrightUp:
            stepBrightnessOnTargetDisplays(delta: +coarse, fromListenOnlyTap: false)
        case GlobalHotkeyCenter.idComboBrightDown,
             GlobalHotkeyCenter.idF14BrightDown:
            stepBrightnessOnTargetDisplays(delta: -coarse, fromListenOnlyTap: false)
        case GlobalHotkeyCenter.idF15BrightUpFine:
            stepBrightnessOnTargetDisplays(delta: +fine, fromListenOnlyTap: false)
        case GlobalHotkeyCenter.idF14BrightDownFine:
            stepBrightnessOnTargetDisplays(delta: -fine, fromListenOnlyTap: false)
        case GlobalHotkeyCenter.idPreset1:
            applyPresetAtIndex(0)
        case GlobalHotkeyCenter.idPreset2:
            applyPresetAtIndex(1)
        case GlobalHotkeyCenter.idUndoLocationProfile:
            if manager.undoLastLocationAutoProfile() {
                ModernOSDHUD.shared.show(symbol: "arrow.uturn.backward", title: "已撤销自动工位切换")
            }
        default:
            break
        }
    }

    private func performQuickToggle() {
        if manager.enforceSingleOrZeroDisplayFailsafe(reason: "hotkey-toggle") {
            updateStatusIcon()
            syncFailsafeWatchdog()
            ModernOSDHUD.shared.show(symbol: "display", title: "仅剩单屏连接 · 已自动点亮屏幕")
            return
        }
        let list = manager.refreshDisplays(reloadDisk: false)
        guard let target = manager.quickTargetDisplay(in: list) else { return }
        do {
            let nowEnabled = try manager.toggleDisplay(target)
            updateStatusIcon()
            syncFailsafeWatchdog()
            ModernOSDHUD.shared.show(
                symbol: nowEnabled ? "display" : "moon.zzz.fill",
                title: nowEnabled ? "已点亮：\(target.name)" : "已软断开：\(target.name)"
            )
        } catch {
            NSSound.beep()
            ModernOSDHUD.shared.show(symbol: "lock.shield.fill", title: error.localizedDescription)
        }
    }

    private func stepBrightnessOnTargetDisplays(delta: Double, fromListenOnlyTap: Bool = false) {
        if manager.enforceSingleOrZeroDisplayFailsafe(reason: "brightness-key") {
            updateStatusIcon()
            syncFailsafeWatchdog()
        }
        let targets = manager.targetDisplaysForHardwareKey()
        guard !targets.isEmpty else { return }

        let useNativeOSD = (manager.state.osdStyle == .appleSystem)
        var allHitBoundary = true

        for target in targets {
            if delta > 0 && BlackOutController.shared.isBlackedOut(target.displayID) {
                BlackOutController.shared.disableBlackOut(for: target.displayID)
                manager.notifyLightUIUpdate()
            }

            // In .listenOnly fallback (without Accessibility), macOS ALREADY stepped the built-in display & showed native OSD!
            // Sync slider state asynchronously instead of double-stepping and overlapping OSDs.
            if fromListenOnlyTap && target.isBuiltin {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(70)) { [weak self] in
                    guard let self,
                          let hwB = BrightnessAndColorEngine.shared.readNativeBrightness(for: target.displayID) else { return }
                    let sState = self.manager.sliderState(for: target)
                    if abs(sState.tuning.brightness - hwB) > 0.005 {
                        sState.tuning.brightness = hwB
                        self.manager.scheduleSaveState()
                    }
                }
                allHitBoundary = false
                continue
            }

            let prevB = manager.currentTuning(for: target.uuid, fallback: target.tuning).brightness
            var finalB = prevB
            manager.updateVisualTuning(for: target) { t in
                finalB = max(0.0, min(1.0, t.brightness + delta))
                t.brightness = finalB
            }
            if abs(finalB - prevB) > 0.0005 {
                allHitBoundary = false
            }

            let pct = Int((finalB * 100).rounded())
            if useNativeOSD, ModernOSDHUD.shared.showNativeSystemOSD(graphic: 1, progress: finalB, onDisplayID: target.displayID) {
                continue
            }
            let liveTuning = manager.currentTuning(for: target.uuid, fallback: target.tuning)
            let ddcReady = target.ddcCapabilities?.isResponsive ?? false
            let modeBadge = ModernOSDHUD.dimmingModeBadge(
                isBuiltin: target.isBuiltin,
                preferHDR: target.preferHDR,
                mode: liveTuning.brightnessMode,
                ddcResponsive: ddcReady
            )
            ModernOSDHUD.shared.show(
                symbol: finalB < 0.35 ? "sun.min.fill" : "sun.max.fill",
                title: target.name,
                progress: finalB,
                valueText: "\(pct)%",
                modeTag: modeBadge.label,
                onDisplayID: target.displayID
            )
        }

        if allHitBoundary {
            GlobalHotkeyCenter.shared.stopRepeatTimer()
        }
    }

    private func stepExternalVolume(deltaPct: Double?, toggleMute: Bool) {
        let targets = MediaKeyEventTap.shared.volumeRoutingTargets()
        guard !targets.isEmpty else { return }

        let useNativeOSD = (manager.state.osdStyle == .appleSystem)

        for target in targets {
            let live = manager.currentTuning(for: target.uuid, fallback: target.tuning)
            let curVol = live.ddcVolume
            let curMuted = live.ddcMuted
            let nextMuted: Bool
            let nextVol: Double

            if toggleMute {
                nextMuted = !curMuted
                nextVol = curVol
            } else if let d = deltaPct {
                nextVol = max(0, min(100, curVol + d))
                nextMuted = (nextVol <= 0.5)
            } else {
                continue
            }

            manager.setDDCVolume(nextVol, muted: nextMuted, for: target)
            if useNativeOSD,
               ModernOSDHUD.shared.showNativeSystemOSD(graphic: nextMuted ? 4 : 3, progress: nextMuted ? 0 : (nextVol / 100.0), onDisplayID: target.displayID) {
                continue
            }
            ModernOSDHUD.shared.show(
                symbol: nextMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                title: "\(target.name) 音量",
                progress: nextMuted ? 0 : (nextVol / 100.0),
                valueText: nextMuted ? "静音" : "\(Int(nextVol.rounded()))%",
                onDisplayID: target.displayID
            )
        }
    }

    private func applyPresetAtIndex(_ index: Int) {
        let presets = manager.savedPresets
        guard index < presets.count else { return }
        let p = presets[index]
        do {
            try manager.applyWorkspacePreset(p)
            ModernOSDHUD.shared.show(symbol: "sparkles.rectangle.stack", title: "已应用预设：\(p.name)")
        } catch {
            NSSound.beep()
        }
    }
}

// MARK: - 4. Full-Featured CLI Companion (`display-switch`) with Live GUI IPC & Offline Unit Tests

enum CLIRunner {
    static func parseDimensions(_ str: String) -> (Int, Int)? {
        let normalized = str.lowercased().replacingOccurrences(of: "×", with: "x")
        let parts = normalized.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 else {
            return nil
        }
        return (w, h)
    }

    static func parseRefreshHz(_ raw: String) -> Int? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "hz", with: "")
        guard !cleaned.isEmpty, let val = Double(cleaned), val.isFinite else { return nil }
        guard (23.0...500.0).contains(val.rounded()) else { return nil }
        let hz = Int(val.rounded())
        return hz
    }

    /// Parses `<width>x<height>[@<hz>]` strictly; rejects invalid `@<garbage>` suffixes instead of silently dropping Hz.
    static func parseResolutionSpec(_ rawSpec: String) -> (width: Int, height: Int, hz: Int?)? {
        let partsAt = rawSpec.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard let (w, h) = parseDimensions(String(partsAt[0])) else { return nil }
        if partsAt.count == 2 {
            guard let hz = parseRefreshHz(String(partsAt[1])) else { return nil }
            return (w, h, hz)
        }
        return (w, h, nil)
    }

    /// Parses absolute (`50`, `50%`) or relative (`+10`, `+10%`, `-10%`) brightness args into clamped `0.0...1.0`.
    static func parseBrightnessArg(_ valStr: String, current: Double) -> Double? {
        let stripped = valStr.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "%", with: "")
        guard !stripped.isEmpty else { return nil }
        if stripped.hasPrefix("+") || stripped.hasPrefix("-") {
            guard let deltaPct = Double(stripped), deltaPct.isFinite else { return nil }
            return max(0.0, min(1.0, current + deltaPct / 100.0))
        }
        guard let absPct = Double(stripped), absPct.isFinite else { return nil }
        return max(0.0, min(1.0, absPct / 100.0))
    }

    /// Matches a workspace preset preferring exact case-insensitive name before substring fallback.
    static func matchPreset(named query: String, in presets: [WorkspacePreset]) -> WorkspacePreset? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let exact = presets.first(where: { $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }) {
            return exact
        }
        return presets.first(where: { $0.name.localizedCaseInsensitiveContains(trimmed) })
    }

    private static let localOnlyCommands: Set<String> = [
        "--unit-test", "--self-test-all", "--self-test-ui", "--render-preview", "-h", "--help", "help"
    ]

    static func isTopologyChangingReconfigFlags(_ flags: CGDisplayChangeSummaryFlags) -> Bool {
        let topologyFlags: CGDisplayChangeSummaryFlags = [.addFlag, .removeFlag, .enabledFlag, .disabledFlag]
        return !flags.intersection(topologyFlags).isEmpty
    }

    static func formatDDCContrastPercent(_ contrast0To100: Double) -> String {
        "\(Int(max(0.0, min(100.0, contrast0To100)).rounded()))%"
    }

    static func parseInputSourceCode(_ raw: String) -> UInt16? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let map: [String: UInt16] = [
            "hdmi": 0x11, "hdmi1": 0x11, "hdmi2": 0x12, "hdmi3": 0x13,
            "dp": 0x0F, "dp1": 0x0F, "dp2": 0x10,
            "usbc": 0x1B, "typec": 0x1B, "usb-c": 0x1B
        ]
        if let named = map[trimmed] { return named }
        if trimmed.hasPrefix("0x") {
            let hexPart = String(trimmed.dropFirst(2))
            if !hexPart.isEmpty, let val = UInt16(hexPart, radix: 16), val > 0, val <= 0xFF {
                return val
            }
        }
        return nil
    }

    /// Executes an IPC request from `ControlIPCServer`'s background queue, keeping blocking DDC `input` I2C
    /// off the main thread so GUI responsiveness and `MediaKeyEventTap` never stall!
    static func executeFromIPCQueue(args: [String]) -> ControlIPCResponse {
        let cmd = args.first?.lowercased() ?? "status"
        if localOnlyCommands.contains(cmd) {
            return ControlIPCResponse(exitCode: 1, stdout: "", stderr: "该命令仅允许在独立进程运行。\n")
        }
        if let operation = TopologyCommand(args) { return operation.execute(standalone: false) }
        if cmd == "power" {
            guard args.count == 1 || args == ["power", "--json"] else {
                return ControlIPCResponse(exitCode: 1, stdout: "", stderr: "用法：display-switch power [--json]\n")
            }
            let stats = DispatchQueue.main.sync { PowerScheduleDriver.shared.snapshot() }
            if args.count == 1 { return ControlIPCResponse(exitCode: 0, stdout: stats.formatted(), stderr: "") }
            guard let data = try? JSONEncoder().encode(stats) else {
                return ControlIPCResponse(exitCode: 1, stdout: "", stderr: "节能统计编码失败。\n")
            }
            return ControlIPCResponse(exitCode: 0, stdout: String(decoding: data, as: UTF8.self) + "\n", stderr: "")
        }
        if cmd == "doctor" {
            guard args.count == 1 || args == ["doctor", "--json"] else {
                return ControlIPCResponse(exitCode: 1, stdout: "", stderr: "用法：display-switch doctor [--json]\n")
            }
            return RuntimeDiagnostics.run(json: args.count == 2)
        }
        if cmd == "rescue-windows" || cmd == "fix-windows" {
            guard let moved = OffscreenWindowRescuer.shared.rescueFromIPC() else {
                return ControlIPCResponse(exitCode: 1, stdout: "", stderr: "无法读取窗口或可用屏幕，请检查辅助功能授权。\n")
            }
            let refreshed = DispatchQueue.main.sync { OffscreenWindowRescuer.shared.refreshSpotlightHost(force: true) }
            let note = refreshed ? "已刷新聚焦搜索。" : "未刷新聚焦搜索。"
            return ControlIPCResponse(exitCode: 0, stdout: "已移回 \(moved) 个窗口。\(note)\n", stderr: "")
        }
        if cmd == "input" {
            let rest = Array(args.dropFirst())
            guard let last = rest.last, let code = parseInputSourceCode(last) else {
                let msg = rest.isEmpty
                    ? "用法：display-switch input [屏幕名] <hdmi1|hdmi2|hdmi3|dp1|dp2|usbc|0x12|0x1B>\n"
                    : "❌ 未知输入源：\(rest.last!)（可选：hdmi1, hdmi2, hdmi3, dp1, dp2, usbc 或 0x12/0x1B 等十六进制 VCP 码）\n"
                return ControlIPCResponse(exitCode: 1, stdout: "", stderr: msg)
            }
            let q = rest.dropLast().joined(separator: " ")
            let resolved: Result<ManagedDisplay, Error> = DispatchQueue.main.sync {
                let manager = DisplayManager.shared
                let externals = manager.refreshDisplays(reloadDisk: false).filter { !$0.isBuiltin && $0.isActive }
                if q.isEmpty {
                    if let firstExt = externals.first { return .success(firstExt) }
                    return .failure(DisplayActionError.displayNotFound("活跃外接显示器"))
                }
                do {
                    return .success(try manager.resolveDisplay(matching: q, in: externals))
                } catch {
                    return .failure(error)
                }
            }
            switch resolved {
            case .failure(let err):
                return ControlIPCResponse(exitCode: 1, stdout: "", stderr: "❌ \(err.localizedDescription)\n")
            case .success(let target):
                let sent = AppleSiliconDDC.shared.writeVCPSync(
                    vendor: target.vendor,
                    model: target.model,
                    serial: target.serial,
                    routeID: target.routeID,
                    code: AppleSiliconDDC.vcpInputSource,
                    value: code
                )
                let label = DDCInputSource.label(for: code)
                let hexTag = String(format: "0x%02X", code)
                return sent
                    ? ControlIPCResponse(exitCode: 0, stdout: "🔌 已向「\(target.name)」发送 DDC 切换输入源指令：\(label) (\(hexTag))\n", stderr: "")
                    : ControlIPCResponse(exitCode: 1, stdout: "", stderr: "❌ 未能向「\(target.name)」写入 DDC 输入源（请确认显示器已开启 DDC/CI）\n")
            }
        }
        return DispatchQueue.main.sync {
            executeInProcess(args: args, isDaemonContext: true)
        }
    }

    static func run(args: [String]) -> Int32 {
        let cmd = args.first?.lowercased() ?? "status"
        if !localOnlyCommands.contains(cmd) {
            switch ControlIPCClient.send(args: args) {
            case .delivered(let ipcResp):
                if !ipcResp.stdout.isEmpty {
                    fputs(ipcResp.stdout, stdout)
                }
                if !ipcResp.stderr.isEmpty {
                    fputs(ipcResp.stderr, stderr)
                }
                return ipcResp.exitCode
            case .transportError(let errMsg):
                // Request was already sent to the live daemon — NEVER double-execute locally!
                fputs(errMsg + "\n", stderr)
                return 1
            case .daemonUnavailable:
                if ["doctor", "power", "permissions", "perm", "rescue-windows", "fix-windows"].contains(cmd) {
                    fputs("该命令需要屏幕管家常驻进程。\n", stderr)
                    return 1
                }
                break
            }
        }
        // Never fall back to an independent writer while the GUI owns its lock but is starting/stopping.
        if !localOnlyCommands.contains(cmd) {
            guard SingleInstanceGuard.shared.acquireOrNotifyExisting(notify: false) else {
                fputs("屏幕管家正在切换实例，未重复执行指令。\n", stderr)
                return 1
            }
        }
        defer { if !localOnlyCommands.contains(cmd) { SingleInstanceGuard.shared.release() } }
        let resp = executeInProcess(args: args, isDaemonContext: false)
        if !localOnlyCommands.contains(cmd) {
            DisplayManager.shared.drainPendingBackgroundWorkForStandaloneCLI()
        }
        if !resp.stdout.isEmpty {
            fputs(resp.stdout, stdout)
        }
        if !resp.stderr.isEmpty {
            fputs(resp.stderr, stderr)
        }
        return resp.exitCode
    }

    static func executeInProcess(args: [String], isDaemonContext: Bool) -> ControlIPCResponse {
        let cmd = args.first?.lowercased() ?? "status"
        if cmd == "--unit-test" { return runUnitTests() }
        if !isDaemonContext, let operation = TopologyCommand(args) { return operation.execute(standalone: true) }
        let manager = DisplayManager.shared
        let rest = Array(args.dropFirst())
        let argJoined = rest.joined(separator: " ")
        let reloadDisk = !isDaemonContext
        let syncDDC = !isDaemonContext
        var outLines: [String] = []
        var errLines: [String] = []
        func ok(_ msg: String) -> ControlIPCResponse {
            outLines.append(msg)
            return ControlIPCResponse(exitCode: 0, stdout: outLines.joined(separator: "\n") + "\n", stderr: "")
        }
        func fail(_ msg: String) -> ControlIPCResponse {
            errLines.append(msg)
            return ControlIPCResponse(exitCode: 1, stdout: outLines.isEmpty ? "" : outLines.joined(separator: "\n") + "\n", stderr: errLines.joined(separator: "\n") + "\n")
        }

        switch cmd {
        case "--render-preview":
            let outDir = rest.first ?? NSTemporaryDirectory()
            do {
                try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
            } catch {
                return fail("❌ 无法创建预览输出目录 \(outDir)：\(error.localizedDescription)")
            }
            _ = NSApplication.shared
            let prevMaxScroll = PopoverUIModel.shared.maxScrollAreaHeight
            PopoverUIModel.shared.maxScrollAreaHeight = 1150
            defer {
                PopoverUIModel.shared.maxScrollAreaHeight = prevMaxScroll
                PopoverUIModel.shared.expandedUUID = nil
            }

            let initialLive = manager.refreshDisplays()
            for ext in initialLive where !ext.isBuiltin && ext.isActive {
                _ = AppleSiliconDDC.shared.probeDDCWithTimeout(
                    vendor: ext.vendor,
                    model: ext.model,
                    serial: ext.serial,
                    routeID: ext.routeID,
                    timeoutMs: 3500
                )
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            let liveList = manager.refreshDisplays(reloadDisk: false)
            var renderFailures = 0

            func renderCard<V: View>(_ view: V, dark: Bool, filename: String) {
                let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let wrapped = view
                    .padding(18)
                    .background(
                        LinearGradient(
                            colors: dark
                                ? [Color(red: 0.10, green: 0.14, blue: 0.24), Color(red: 0.16, green: 0.11, blue: 0.24)]
                                : [Color(red: 0.84, green: 0.90, blue: 0.97), Color(red: 0.92, green: 0.93, blue: 0.97)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .environment(\.controlActiveState, .key)

                let hosting = NSHostingView(rootView: wrapped)
                hosting.appearance = appearance
                let fit = hosting.fittingSize
                let rect = NSRect(x: 0, y: 0, width: max(404, fit.width), height: max(200, fit.height))
                let canvas = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
                canvas.appearance = appearance
                canvas.contentView = hosting
                defer { canvas.orderOut(nil) }
                hosting.frame = rect
                hosting.layoutSubtreeIfNeeded()
                guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
                    errLines.append("❌ 无法创建位图缓冲：\(filename)")
                    renderFailures += 1
                    return
                }
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                guard let data = rep.representation(using: .png, properties: [:]) else {
                    errLines.append("❌ PNG 编码失败：\(filename)")
                    renderFailures += 1
                    return
                }
                let url = URL(fileURLWithPath: outDir).appendingPathComponent(filename)
                do {
                    try data.write(to: url, options: .atomic)
                    outLines.append("Rendered \(url.path) (\(Int(hosting.bounds.width))x\(Int(hosting.bounds.height)))")
                } catch {
                    errLines.append("❌ 写入预览失败 \(url.path)：\(error.localizedDescription)")
                    renderFailures += 1
                }
            }

            for page in PreferencesPage.allCases {
                let index = PreferencesPage.allCases.firstIndex(of: page) ?? 0
                renderCard(PreferencesView(navigation: SettingsNavigation(page)), dark: false, filename: "settings_\(index).png")
                if page == .keyboard {
                    renderCard(PreferencesView(navigation: SettingsNavigation(page)), dark: true, filename: "settings_dark.png")
                }
            }
            PopoverUIModel.shared.expandedUUID = nil
            renderCard(ControlCenterPopoverView(previewDisplays: liveList), dark: false, filename: "preview_light_collapsed.png")
            renderCard(ControlCenterPopoverView(previewDisplays: liveList), dark: true, filename: "preview_dark_collapsed.png")

            if let first = liveList.first {
                PopoverUIModel.shared.expandedUUID = first.uuid
                for section in AdjustmentPage.allCases {
                    PopoverUIModel.shared.adjustmentPage = section
                    let filename = section == .picture ? "preview_light_expanded.png" : (section == .hardware ? "hardware.png" : "connection.png")
                    renderCard(ControlCenterPopoverView(previewDisplays: liveList), dark: false, filename: filename)
                }
                PopoverUIModel.shared.adjustmentPage = .picture
            }

            if let builtin = liveList.first(where: \.isBuiltin) ?? liveList.first {
                func makeMock4KHi(_ w: Int, _ h: Int, current: Bool = false) -> DisplayModeOption {
                    DisplayModeOption(
                        cgsModeNumber: 1, cgMode: nil, width: w, height: h,
                        pixelWidth: w * 2, pixelHeight: h * 2, refreshRate: 60, depth: 8,
                        isHiDPI: true, isNativeAspect: true, isCurrent: current
                    )
                }
                let mock4KHiModes: [DisplayModeOption] = [
                    makeMock4KHi(1504, 846),
                    makeMock4KHi(1920, 1080),
                    makeMock4KHi(2304, 1296),
                    makeMock4KHi(2560, 1440, current: true),
                    makeMock4KHi(3008, 1692),
                    makeMock4KHi(3200, 1800)
                ]
                let mock4KLoModes: [DisplayModeOption] = [
                    DisplayModeOption(
                        cgsModeNumber: 2, cgMode: nil, width: 3840, height: 2160,
                        pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60, depth: 8,
                        isHiDPI: false, isNativeAspect: true, isCurrent: false
                    )
                ]
                var mockCaps = DDCDisplayCapabilities()
                mockCaps.isResponsive = true
                mockCaps.supportsVolume = true
                mockCaps.lastReadBrightness = 0.75
                mockCaps.lastReadContrast = 50.0
                mockCaps.currentInputSource = 0x12
                mockCaps.supportedInputSources = [0x11, 0x12, 0x0F, 0x10]
                mockCaps.currentColorPreset = 0x08
                mockCaps.currentDisplayApplication = 0x00

                var mockExt = ManagedDisplay(
                    uuid: "MOCK-EXT-4K",
                    displayID: 99,
                    onlineDisplayID: 99,
                    name: "P272U PRO",
                    isBuiltin: false,
                    isMain: true,
                    isActive: true,
                    isOnline: true,
                    softDisabled: false,
                    isHiDPI: true,
                    mirroredMasterID: nil,
                    canRotate: true,
                    orientation: 0,
                    hasHDR: true,
                    preferHDR: false,
                    routeID: 0,
                    bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440),
                    vendor: 0x2163,
                    model: 0x2752,
                    serial: 0,
                    resolution: "2560×1440",
                    pixelResolution: "5120×2880",
                    currentWidth: 2560,
                    currentHeight: 1440,
                    refreshHz: 60,
                    availableRefreshRates: [60, 50],
                    hiDPIModes: mock4KHiModes,
                    loDPIModes: mock4KLoModes,
                    iccProfiles: builtin.iccProfiles,
                    activeICCURL: builtin.activeICCURL,
                    tuning: DisplayVisualTuning(brightness: 0.75, brightnessMode: .combined, colorTempKelvin: 5000, contrast: 1.0, inverted: false, ddcVolume: 65, ddcMuted: false, ddcContrast: 50)
                )
                mockExt.ddcCapabilities = mockCaps
                mockExt.ddcStatusHint = "物理背光 / 对比度 / 音量 / 输入源直控已就绪"
                mockExt.physicalDiagonalInches = 27.0
                mockExt.physicalWidthMm = 597.0
                mockExt.nativePPI = 163.3
                mockExt.nativePanelWidth = 3840
                mockExt.hardwareLinkSummary = "27.0\" 4K · 163 PPI · DP 4×HBR2 · HDR400"
                mockExt.isDitherDisabledLive = false

                let movedBuiltin = ManagedDisplay(
                    uuid: builtin.uuid,
                    displayID: builtin.displayID,
                    onlineDisplayID: builtin.onlineDisplayID,
                    name: builtin.isBuiltin ? builtin.name : "内建视网膜显示器",
                    isBuiltin: true,
                    isMain: false,
                    isActive: true,
                    isOnline: true,
                    softDisabled: false,
                    isHiDPI: builtin.isHiDPI,
                    mirroredMasterID: nil,
                    canRotate: false,
                    orientation: 0,
                    hasHDR: false,
                    preferHDR: false,
                    routeID: 0,
                    bounds: CGRect(x: -1470, y: 124, width: 1470, height: 956),
                    vendor: builtin.vendor,
                    model: builtin.model,
                    serial: builtin.serial,
                    resolution: builtin.resolution,
                    pixelResolution: builtin.pixelResolution,
                    currentWidth: builtin.currentWidth,
                    currentHeight: builtin.currentHeight,
                    refreshHz: builtin.refreshHz,
                    availableRefreshRates: builtin.availableRefreshRates,
                    hiDPIModes: builtin.hiDPIModes,
                    loDPIModes: builtin.loDPIModes,
                    iccProfiles: builtin.iccProfiles,
                    activeICCURL: builtin.activeICCURL,
                    tuning: builtin.tuning
                )
                PopoverUIModel.shared.expandedUUID = "MOCK-EXT-4K"
                renderCard(ControlCenterPopoverView(previewDisplays: [mockExt, movedBuiltin]), dark: false, filename: "preview_light_dual.png")
                renderCard(ControlCenterPopoverView(previewDisplays: [mockExt, movedBuiltin]), dark: true, filename: "preview_dark_dual.png")
            }
            return ControlIPCResponse(
                exitCode: renderFailures == 0 ? 0 : 1,
                stdout: outLines.isEmpty ? "" : outLines.joined(separator: "\n") + "\n",
                stderr: errLines.isEmpty ? "" : errLines.joined(separator: "\n") + "\n"
            )

        case "--self-test-all", "--self-test-ui":
            _ = NSApplication.shared
            let totalChecks = (cmd == "--self-test-all") ? 8 : 6
            var failures = 0

            // [1/N] Fast SkyLight Cold & Warm Refresh Latency
            let t0 = CFAbsoluteTimeGetCurrent()
            let displays = manager.refreshDisplays()
            let coldMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            let tWarm0 = CFAbsoluteTimeGetCurrent()
            _ = manager.refreshDisplays(reloadDisk: false)
            let warmMs = (CFAbsoluteTimeGetCurrent() - tWarm0) * 1000
            let activeDisplays = displays.filter(\.isActive)
            if !activeDisplays.isEmpty && coldMs < 350.0 && warmMs < 35.0 {
                outLines.append(String(format: "✅ [1/%d] 硬件枚举与极速刷新通过: 冷启动=%.1fms, 热刷新=%.2fms (识别屏幕=%d, 点亮=%d)", totalChecks, coldMs, warmMs, displays.count, activeDisplays.count))
            } else {
                outLines.append(String(format: "❌ [1/%d] 硬件枚举异常: 冷=%.1fms, 热=%.2fms, count=%d", totalChecks, coldMs, warmMs, displays.count))
                failures += 1
            }

            // [2/N] True EDID -> IOAVService Bus Match & Checksum-Verified DDC/CI Readback Probe
            if let ext = activeDisplays.first(where: { !$0.isBuiltin }) {
                let matched = AppleSiliconDDC.shared.readCachedRawEDID(vendor: ext.vendor, model: ext.model, serial: ext.serial, routeID: ext.routeID) != nil
                if matched {
                    outLines.append("✅ [2/\(totalChecks)] EDID 已匹配 \(ext.name) 的 IOAVService，实时背光由 display-switch doctor 独立核对")
                } else {
                    outLines.append("❌ [2/\(totalChecks)] 外接屏 EDID 未匹配到 IOAVService: \(ext.name)")
                    failures += 1
                }
            } else {
                outLines.append("ℹ️ [2/\(totalChecks)] 当前无活跃外接显示器，跳过外接总线实测")
            }

            // [3/N] Full-Range 0%..100% GPU LUT Linearity + 120fps Benchmark (Strictly Zero Mutation to state.json / ALS Offsets!)
            if let testD = activeDisplays.first(where: { !$0.isBuiltin }) ?? activeDisplays.first {
                func peak(_ level: Double) -> Double {
                    let gain = BrightnessAndColorEngine.effectiveSoftwareDimFactor(
                        brightness: level, isBuiltin: false, mode: .software, ddcConfirmed: false)
                    let table = BrightnessAndColorEngine.shared.renderGammaTable(
                        displayID: testD.displayID, brightnessGain: gain, kelvin: 6500, contrast: 1, inverted: false)
                    return Double(table.r.last ?? 0)
                }
                let start = ProcessInfo.processInfo.systemUptime
                let peaks = (0...100).map { peak(Double($0) / 100) }
                let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
                if peaks[100] > 0, zip(peaks, peaks.dropFirst()).allSatisfy({ $0 < $1 }) {
                    outLines.append(String(format: "✅ [3/%d] 内存中计算 101 档 LUT，亮度单调递增，耗时 %.2f ms（未写入显示器）", totalChecks, elapsed))
                } else {
                    failures += 1
                    outLines.append("❌ [3/\(totalChecks)] LUT 调光曲线异常")
                }
            }

            // [4/N] SkyLight HDR, HiDPI Mode Ladder & Built-in Rotation Capability Guard
            if let mainD = activeDisplays.first {
                let builtinRotOK = activeDisplays.filter(\.isBuiltin).allSatisfy { !$0.canRotate }
                if builtinRotOK {
                    outLines.append("✅ [4/\(totalChecks)] SkyLight HDR/HiDPI 与内建屏旋转保护通过: \(mainD.name) HiDPI档位=\(mainD.hiDPIModes.count), HDR支持=\(mainD.hasHDR)")
                } else {
                    outLines.append("❌ [4/\(totalChecks)] 内建屏 canRotate 未正确置为 false")
                    failures += 1
                }
            }

            // [5/N] ColorSync ICC Profile Verification
            if let mainD = activeDisplays.first {
                if !mainD.iccProfiles.isEmpty {
                    outLines.append("✅ [5/\(totalChecks)] ColorSync ICC 色彩配置解析通过: \(mainD.iccProfiles.count) 个 RGB 配置 (当前=\(mainD.activeICCURL?.lastPathComponent ?? "默认"))")
                } else {
                    outLines.append("❌ [5/\(totalChecks)] 未识别到任何 ICC 配置文件")
                    failures += 1
                }
            }

            // [6/N] SwiftUI Control Center Popover Render & Zero-Loop Check
            let tUI0 = CFAbsoluteTimeGetCurrent()
            let hosting = NSHostingView(rootView: ControlCenterPopoverView())
            hosting.frame = NSRect(x: 0, y: 0, width: 368, height: 500)
            let win = NSWindow(
                contentRect: NSRect(x: -5000, y: -5000, width: 368, height: 500),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            let layoutMs = (CFAbsoluteTimeGetCurrent() - tUI0) * 1000
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
            let (layoutOK, details) = checkPanelLayout(hosting, screens: displays)
            win.orderOut(nil)
            if layoutOK {
                outLines.append(String(format: "✅ [6/%d] SwiftUI 首次排版 %.1f ms，%@", totalChecks, layoutMs, details))
            } else {
                failures += 1
                outLines.append("❌ [6/\(totalChecks)] 设置或面板高度异常，\(details)")
            }

            // [7/8] Side-Effect-Free In-Process MediaKey Routing & CoreAudio Volume Gate Check (Zero Global Key Injection!)
            if cmd == "--self-test-all" {
                var capturedDeltas: [Double] = []
                MediaKeyEventTap.shared.onBrightnessStep = { d, _ in
                    capturedDeltas.append(d)
                }
                func syntheticMediaKey(_ kt: Int) -> NSEvent? {
                    let downData = (kt << 16) | (0x0A << 8)
                    return NSEvent.otherEvent(
                        with: .systemDefined,
                        location: .zero,
                        modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: 0,
                        context: nil,
                        subtype: 8,
                        data1: downData,
                        data2: -1
                    )
                }
                if let evDown = syntheticMediaKey(MediaKeyEventTap.nxKeyBrightnessDown) {
                    _ = MediaKeyEventTap.shared.processMediaNSEvent(evDown)
                }
                if let evUp = syntheticMediaKey(MediaKeyEventTap.nxKeyBrightnessUp) {
                    _ = MediaKeyEventTap.shared.processMediaNSEvent(evUp)
                }
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
                MediaKeyEventTap.shared.onBrightnessStep = nil

                let audioOut = CoreAudioOutputMonitor.shared.currentDefaultOutput()?.name ?? "Unknown"
                if capturedDeltas.count == 2 && abs(capturedDeltas[0] + 0.0625) < 0.001 && abs(capturedDeltas[1] - 0.0625) < 0.001 {
                    outLines.append(String(format: "✅ [7/8] 媒体键无副作用进程内路由校验通过: 步进=[%.4f, +%.4f] | 当前音频输出=%@", capturedDeltas[0], capturedDeltas[1], audioOut))
                } else {
                    outLines.append("❌ [7/8] 媒体键进程内路由校验异常: captured=\(capturedDeltas)")
                    failures += 1
                }

                // [8/8] Fullscreen Zero-Layer-24/25 Check + CGS Failsafe Topology + Offline Unit Tests
                let myPID = ProcessInfo.processInfo.processIdentifier
                var leakedStatusLayerWin = false
                if let winList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] {
                    for w in winList where (w[kCGWindowOwnerPID as String] as? pid_t) == myPID {
                        let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
                        if layer == 24 || layer == 25 {
                            leakedStatusLayerWin = true
                        }
                    }
                }
                let connectedPhys = manager.fetchPhysicallyConnectedCGSDisplayIDs()
                let realAct = manager.fetchRealActiveDisplayIDs()
                let cgsFilteringOK = !connectedPhys.isEmpty && connectedPhys.allSatisfy { !manager.isDummyHeadlessDisplay($0) }
                let unitResp = runUnitTests()
                let alsStr: String = {
                    if let lux = AppleSiliconALSReader.shared.readCurrentLux() {
                        return String(format: "%.1f lux", lux)
                    }
                    return SkyLightBridge.shared.isClamshellClosed() ? "合盖已冻结" : "不可用"
                }()
                if !leakedStatusLayerWin && cgsFilteringOK && !realAct.isEmpty && unitResp.exitCode == 0 {
                    outLines.append("✅ [8/8] 测试进程窗口层级、物理屏过滤、SPU ALS(\(alsStr))与离线单测全通过: 在位=\(connectedPhys), 点亮=\(realAct)")
                } else {
                    outLines.append("❌ [8/8] 综合自检异常: leakedLayer=\(leakedStatusLayerWin), cgsOK=\(cgsFilteringOK), unitExit=\(unitResp.exitCode)")
                    failures += 1
                }
            }

            return ControlIPCResponse(exitCode: failures == 0 ? 0 : 1, stdout: outLines.joined(separator: "\n") + "\n", stderr: "")

        case "list", "ls", "status":
            let list = manager.refreshDisplays(reloadDisk: reloadDisk)
            let quickUUID = manager.quickTargetDisplay(in: list)?.uuid
            let routeMode = (manager.state.keyRoutingMode ?? .mouseCursor).label
            let ipcTag = isDaemonContext ? "IPC直连常驻进程" : "独立CLI模式"
            outLines.append("当前识别到的显示器 (\(list.count))  [键盘☀️调光策略：\(routeMode) · \(ipcTag)]：")
            if isDaemonContext && !MediaKeyEventTap.shared.canCaptureMediaKeysInBackground {
                outLines.append("  ⚠️ 键盘亮度/音量键目前只在打开面板时生效：缺少「辅助功能」授权（运行 display-switch permissions 查看详情）")
            }
            for d in list {
                let live = manager.currentTuning(for: d.uuid, fallback: d.tuning)
                let stateStr = d.isActive ? "🟢 已点亮" : "⚪ 已软断开"
                let typeStr = d.isBuiltin ? "内置屏" : "外接屏"
                let dpiStr = d.isActive ? (d.isHiDPI ? " [HiDPI 渲染 \(d.pixelResolution) @\(d.refreshHz)Hz]" : " [LoDPI @\(d.refreshHz)Hz]") : ""
                let colorStr: String = (d.isActive && !d.isBuiltin) ? (d.activeColorLink.map { " [\($0.shortLabel)]" } ?? "") : ""
                let lockBadge: String = {
                    guard d.isActive && !d.isBuiltin && d.activeColorLink != nil else { return "" }
                    return (manager.preferredColorLink(for: d) != nil) ? " [🔒色彩已锁]" : " [未锁定]"
                }()
                let gamutStr: String = {
                    guard d.isActive && !d.isBuiltin, let ch = d.edidChromaticity, ch.isWideGamut else { return "" }
                    let p3 = Int((ch.gamutRatioVsP3 * 100.0).rounded())
                    return d.needsEDIDGamutFix ? " [⚠️色域降级:sRGB]" : " [EDID真色域:\(p3)%P3]"
                }()
                let hdrStr = (d.isActive && d.hasHDR) ? (d.preferHDR ? " [HDR:开]" : " [HDR:支持]") : ""
                let rotStr = (d.isActive && d.orientation != 0) ? " [旋转:\(d.orientation)°]" : ""
                let mainStr = (d.isMain && d.isActive) ? " [主屏]" : ""
                let quickStr = (d.uuid == quickUUID) ? " [默认瞬切目标]" : ""
                let resStr = d.resolution.isEmpty ? "" : " \(d.resolution)"
                let modeTag = d.isBuiltin ? "Apple原生背光" : live.brightnessMode.rawValue
                let iccName = d.activeICCURL?.lastPathComponent ?? "系统默认"
                outLines.append("  • ID=\(d.displayID) | \(stateStr) | \(d.name) (\(typeStr)\(resStr))\(dpiStr)\(colorStr)\(lockBadge)\(gamutStr)\(hdrStr)\(rotStr)\(mainStr)\(quickStr)")
                outLines.append("    UUID: \(d.uuid) | 亮度: \(Int((live.brightness * 100).rounded()))% (\(modeTag)) | 色温: \(Int(live.colorTempKelvin))K | ICC: \(iccName)")
                if d.isActive && !d.isBuiltin {
                    var details: [String] = []
                    if !d.hardwareLinkSummary.isEmpty {
                        details.append("规格链路: \(d.hardwareLinkSummary)")
                    }
                    let edidDepth = (d.edidChromaticity?.nativeBitDepth ?? .undefined).label
                    details.append("EDID位深: \(edidDepth)")
                    details.append("GPU抖动: \(d.isDitherDisabledLive ? "已关闭(防抖)" : "系统默认(开)")")
                    if let caps = d.ddcCapabilities, caps.isResponsive {
                        var ddcParts: [String] = ["就绪"]
                        if let br = caps.lastReadBrightness {
                            ddcParts.append("上次回读背光=\(Int((br * 100).rounded()))%")
                        }
                        if let ct = caps.lastReadContrast {
                            ddcParts.append("对比度=\(formatDDCContrastPercent(ct))")
                        }
                        if let inp = caps.currentInputSource {
                            ddcParts.append("输入=\(DDCInputSource.label(for: inp))(0x\(String(format: "%02X", inp)))")
                        }
                        if caps.supportsVolume {
                            ddcParts.append("音量=\(Int(live.ddcVolume.rounded()))%")
                        }
                        var ddcText = "DDC/CI: " + ddcParts.joined(separator: " ")
                        if let warn = caps.hardwareColorPresetWarning {
                            ddcText += " [⚠️\(warn)]"
                        }
                        details.append(ddcText)
                    } else {
                        let hint = d.ddcStatusHint.isEmpty ? "未探测/未响应" : d.ddcStatusHint
                        details.append("DDC/CI: \(hint)")
                    }
                    outLines.append("    " + details.joined(separator: " | "))
                }
            }
            return ControlIPCResponse(exitCode: 0, stdout: outLines.joined(separator: "\n") + "\n", stderr: "")

        case "modes":
            do {
                let activeList = manager.refreshDisplays(reloadDisk: reloadDisk).filter(\.isActive)
                let target: ManagedDisplay
                if argJoined.isEmpty {
                    if let ext = activeList.first(where: { !$0.isBuiltin }) ?? activeList.first {
                        target = ext
                    } else {
                        target = try manager.resolveDisplay(matching: nil, in: activeList)
                    }
                } else {
                    target = try manager.resolveDisplay(matching: argJoined, in: activeList)
                }
                let hiModes = target.hiDPIModes
                let loModes = target.loDPIModes
                let ratesStr = target.availableRefreshRates.map { "\($0)Hz" }.joined(separator: " / ")
                outLines.append("显示器「\(target.name)」当前：\(target.resolution) \(target.isHiDPI ? "HiDPI" : "标准") @\(target.refreshHz)Hz（当前分辨率可选刷新率：\(ratesStr)）")
                outLines.append("可用 HiDPI 清晰档位 (\(hiModes.count))：")
                for m in hiModes {
                    let cur = m.isCurrent ? "  <-- 当前使用" : ""
                    let badge = m.ergonomicBadge(nativePixelWidth: target.nativePanelWidth, physicalWidthMm: target.physicalWidthMm)
                        .map { " [\($0)]" } ?? ""
                    let ghost = m.isSupersampledGhost ? " [超采样]" : ""
                    outLines.append("  • \(m.menuTitle)\(badge)\(ghost)\(cur)")
                }
                if !loModes.isEmpty {
                    outLines.append("标准点对点档位 (LoDPI, \(loModes.count))：\(loModes.map { "\($0.width)×\($0.height)" }.joined(separator: ", "))")
                }
                return ControlIPCResponse(exitCode: 0, stdout: outLines.joined(separator: "\n") + "\n", stderr: "")
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "hidpi", "res", "resolution":
            do {
                let list = manager.refreshDisplays(reloadDisk: reloadDisk).filter(\.isActive)
                let target: ManagedDisplay
                let rawSpec: String
                if rest.count == 1 {
                    if let ext = list.first(where: { !$0.isBuiltin }) ?? list.first {
                        target = ext
                    } else {
                        target = try manager.resolveDisplay(matching: nil, in: list)
                    }
                    rawSpec = rest[0]
                } else if rest.count >= 2 {
                    rawSpec = rest.last!
                    target = try manager.resolveDisplay(matching: rest.dropLast().joined(separator: " "), in: list)
                } else {
                    return fail("用法：display-switch \(cmd) [屏幕名] <宽x高[@刷新率]>")
                }
                guard let parsed = parseResolutionSpec(rawSpec) else {
                    return fail("❌ 分辨率或刷新率格式无效：\(rawSpec)（示例：2048x1152 或 2048x1152@100Hz）")
                }
                let hiFilter: Bool? = (cmd == "hidpi") ? true : nil
                let desiredHz = parsed.hz ?? target.refreshHz
                try manager.selectResolution(
                    displayID: target.displayID,
                    width: parsed.width,
                    height: parsed.height,
                    hiDPIFilter: hiFilter,
                    preferredHz: desiredHz,
                    strictHz: parsed.hz != nil,
                    uuid: target.uuid
                )
                let hzSuffix = parsed.hz.map { " @\($0)Hz" } ?? "（优先保持 \(target.refreshHz)Hz）"
                return ok("✅ 已将「\(target.name)」切换至 \(parsed.width)×\(parsed.height)" + (hiFilter == true ? " HiDPI" : "") + hzSuffix)
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "refresh", "hz", "rate":
            do {
                let list = manager.refreshDisplays(reloadDisk: reloadDisk).filter(\.isActive)
                let target: ManagedDisplay
                let rawHz: String
                if rest.count == 1 {
                    if let ext = list.first(where: { !$0.isBuiltin }) ?? list.first {
                        target = ext
                    } else {
                        target = try manager.resolveDisplay(matching: nil, in: list)
                    }
                    rawHz = rest[0]
                } else if rest.count >= 2 {
                    rawHz = rest.last!
                    target = try manager.resolveDisplay(matching: rest.dropLast().joined(separator: " "), in: list)
                } else {
                    return fail("用法：display-switch hz [屏幕名] <刷新率，如 60 / 100Hz>")
                }
                guard let targetHz = parseRefreshHz(rawHz) else {
                    return fail("❌ 刷新率格式无效：\(rawHz)（有效范围 23~500 Hz）")
                }
                try manager.setRefreshRate(targetHz, for: target)
                return ok("⚡ 已将「\(target.name)」刷新率切换至 \(targetHz)Hz（保持 \(target.resolution) \(target.isHiDPI ? "HiDPI" : "标准")）")
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "rgb":
            do {
                let list = manager.refreshDisplays(reloadDisk: reloadDisk).filter(\.isActive)
                let target: ManagedDisplay
                if argJoined.isEmpty {
                    if let ext = list.first(where: { !$0.isBuiltin }) {
                        target = ext
                    } else {
                        target = try manager.resolveDisplay(matching: nil, in: list)
                    }
                } else {
                    target = try manager.resolveDisplay(matching: argJoined, in: list)
                }
                guard !target.isBuiltin else {
                    return ok("ℹ️ 内建视网膜屏原生直连 RGB，无需强制切换。")
                }
                let result = try manager.forceRGBFullRange(for: target)
                if result.alreadyActive {
                    return ok("🔒 显示器「\(target.name)」当前已是 \(result.option.menuTitle)，已开启跨拓扑自动锁定守护。")
                }
                return ok("🎨 已将「\(target.name)」切换并锁定至：\(result.option.menuTitle)（免重启即刻生效，开关内建屏/切分辨率自动保持）")
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "colormode", "color-mode", "signal":
            do {
                let list = manager.refreshDisplays(reloadDisk: reloadDisk).filter(\.isActive)
                var chosenIndex: Int? = nil
                var wantUnlock = false
                var queryParts = rest
                if let last = queryParts.last?.lowercased(), ["unlock", "auto", "reset", "clear"].contains(last) {
                    wantUnlock = true
                    queryParts.removeLast()
                } else if let last = queryParts.last, last.lowercased().hasPrefix("id:") {
                    queryParts[queryParts.count - 1] = String(last.dropFirst(3))
                } else if let last = queryParts.last, let numVal = Int(last) {
                    chosenIndex = numVal
                    queryParts.removeLast()
                }
                let q = queryParts.joined(separator: " ")
                let target: ManagedDisplay
                if q.isEmpty {
                    if let ext = list.first(where: { !$0.isBuiltin }) {
                        target = ext
                    } else {
                        target = try manager.resolveDisplay(matching: nil, in: list)
                    }
                } else {
                    target = try manager.resolveDisplay(matching: q, in: list)
                }
                guard !target.isBuiltin else {
                    return ok("ℹ️ 内建视网膜屏原生直连 RGB，无需底层色彩信号切换或锁定。")
                }
                if wantUnlock {
                    manager.setPreferredColorLink(nil, for: target)
                    return ok("🔓 已取消「\(target.name)」的色彩信号跨拓扑锁定（恢复 macOS 默认自动协商）。")
                }
                let nativeDepth = target.edidChromaticity?.nativeBitDepth ?? .undefined
                let modes = target.colorLinkModes.isEmpty
                    ? manager.enumerateColorLinkModes(for: target.displayID, nativeBitDepth: nativeDepth)
                    : target.colorLinkModes
                guard !modes.isEmpty else {
                    return fail("❌ 显示器「\(target.name)」未暴露底层色彩信号链路档位。")
                }
                if let idx = chosenIndex {
                    guard idx >= 1 && idx <= modes.count else {
                        return fail("❌ 序号超出范围（1..\(modes.count)）")
                    }
                    let opt = modes[idx - 1]
                    try manager.applyColorLinkMode(opt, to: target.displayID, lockForDisplay: target)
                    return ok("🔒 已将「\(target.name)」色彩信号切换并锁定至：\(opt.menuTitle)")
                }
                let lockTag = (manager.preferredColorLink(for: target) != nil) ? "  [🔒 跨拓扑自动锁定：已开启]" : "  [未锁定]"
                outLines.append("显示器「\(target.name)」底层硬件色彩信号档位 (\(modes.count))\(lockTag)：")
                outLines.append("  面板 EDID 色深：\(nativeDepth.label)")
                for (i, m) in modes.enumerated() {
                    let cur = m.isCurrent ? "  <-- 当前使用" : ""
                    outLines.append("  [\(i + 1)] \(m.menuTitle)\(cur)")
                }
                outLines.append("提示：运行 `display-switch rgb` 按面板 EDID 自动切换并锁定最佳 RGB 全范围，`display-switch colormode <序号>` 指定档位，或 `display-switch colormode unlock` 取消锁定。")
                return ControlIPCResponse(exitCode: 0, stdout: outLines.joined(separator: "\n") + "\n", stderr: "")
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "rescue-windows", "fix-windows":
            return fail("请在屏幕管家 Pro 常驻运行时执行。")

        case "permissions", "perm":
            guard isDaemonContext else {
                return fail("❌ 请在屏幕管家 Pro 常驻运行时执行（权限只能在常驻进程内检测）。")
            }
            let diag = MediaKeyEventTap.shared.keyCaptureDiagnosis
            let tapDesc: String
            if diag.tapExists {
                tapDesc = "\(diag.swallowing ? "拦截模式" : "只听模式")，\(diag.tapEnabled ? "正在接收按键" : "已被系统停用（收不到按键）")"
            } else if diag.usingFallbackMonitor {
                tapDesc = "未创建（改用备用监听）"
            } else {
                tapDesc = "未创建"
            }
            outLines.append("屏幕管家 Pro 权限状态：")
            outLines.append("  • 辅助功能：\(diag.axTrusted ? "✅ 已授权" : "❌ 未授权")")
            outLines.append("  • 输入监控：\(diag.inputMonitoring ? "✅ 已授权" : "❌ 未授权")")
            outLines.append("  • 键盘按键监听：\(tapDesc)")
            outLines.append("  • 关闭面板时键盘亮度键：\(MediaKeyEventTap.shared.canCaptureMediaKeysInBackground ? "✅ 可用" : "❌ 不可用")")
            if !diag.axTrusted {
                outLines.append("处理办法：系统设置 → 隐私与安全性 → 辅助功能，打开「屏幕管家 Pro / DisplaySwitch」。若已经是打开状态，先关掉再打开，或用「−」移除后重新添加 /Applications/DisplaySwitch.app。")
            }
            return ok(outLines.isEmpty ? "" : outLines.removeLast())

        case "dither":
            do {
                let actionKeywords: Set<String> = ["status", "off", "disable", "0", "false", "on", "enable", "1", "true", "toggle"]
                let sub: String
                let query: String
                if rest.isEmpty {
                    sub = "status"
                    query = ""
                } else if let last = rest.last?.lowercased(), actionKeywords.contains(last) {
                    sub = last
                    query = rest.dropLast().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    sub = "status"
                    query = argJoined.trimmingCharacters(in: .whitespacesAndNewlines)
                }

                let activeAll = manager.refreshDisplays(reloadDisk: reloadDisk).filter(\.isActive)
                let externals = activeAll.filter { !$0.isBuiltin }

                func formatDitherLine(for ext: ManagedDisplay) -> String {
                    let pref = manager.isDitherDisabledPreference(for: ext)
                    let prefStr = pref == nil ? "按 EDID 自动" : (pref! ? "已开启防抖(关抖动)" : "系统默认(开抖动)")
                    let liveStr = ext.isDitherDisabledLive ? "enableDither=No（已关闭）" : "enableDither=Yes（开启）"
                    let depthStr = (ext.edidChromaticity?.nativeBitDepth ?? .undefined).label
                    return "👁 「\(ext.name)」[\(ext.hardwareKey) · \(depthStr)] 防文字抖动：偏好=\(prefStr) | 硬件实态=\(liveStr)"
                }

                if sub == "status" {
                    if query.isEmpty {
                        if externals.isEmpty {
                            let liveOff = SkyLightBridge.shared.isExternalDitherDisabled()
                            return ok("ℹ️ 当前无活跃外接显示器（全局硬件实态：\(liveOff ? "enableDither=No" : "enableDither=Yes")）")
                        }
                        for ext in externals {
                            outLines.append(formatDitherLine(for: ext))
                        }
                        return ControlIPCResponse(exitCode: 0, stdout: outLines.joined(separator: "\n") + "\n", stderr: "")
                    } else {
                        let target = try manager.resolveDisplay(matching: query, in: activeAll)
                        guard !target.isBuiltin else {
                            return ok("ℹ️ 内建视网膜屏不参与外接屏 GPU 抖动控制。")
                        }
                        return ok(formatDitherLine(for: target))
                    }
                }

                let target: ManagedDisplay
                if query.isEmpty {
                    guard let firstExt = externals.first else {
                        return fail("❌ 未找到活跃外接显示器。")
                    }
                    target = firstExt
                } else {
                    target = try manager.resolveDisplay(matching: query, in: activeAll)
                }
                guard !target.isBuiltin else {
                    return ok("ℹ️ 内建视网膜屏不参与外接屏 GPU 抖动控制。")
                }

                let nextOff: Bool
                switch sub {
                case "off", "disable", "0", "false":
                    nextOff = true
                case "on", "enable", "1", "true":
                    nextOff = false
                case "toggle":
                    nextOff = !target.isDitherDisabledLive
                default:
                    return fail("用法：display-switch dither [屏幕名] <status|off|on|toggle>")
                }

                let okHW = manager.setDisableDither(nextOff, for: target)
                if !okHW {
                    return fail("⚠️ 已保存「\(target.name)」的抖动偏好，但当前未能写入其底层 dispext 通道（请确认外接屏连接就绪）。")
                }
                return ok(nextOff
                          ? "👁 已关闭「\(target.name)」底层 GPU 时域抖动（enableDither=No，按屏持久化守护，免重启实时生效）"
                          : "✨ 已恢复「\(target.name)」系统默认 GPU 时域抖动（enableDither=Yes）")
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "optimize":
            do {
                let list = manager.refreshDisplays(reloadDisk: reloadDisk).filter(\.isActive)
                var target: ManagedDisplay
                if argJoined.isEmpty {
                    if let ext = list.first(where: { !$0.isBuiltin }) {
                        target = ext
                    } else {
                        target = try manager.resolveDisplay(matching: nil, in: list)
                    }
                } else {
                    target = try manager.resolveDisplay(matching: argJoined, in: list)
                }
                guard !target.isBuiltin else {
                    return ok("ℹ️ 内建视网膜屏已由 Apple 出厂精校，无需外接优化。")
                }
                if syncDDC {
                    _ = AppleSiliconDDC.shared.probeDDCWithTimeout(
                        vendor: target.vendor,
                        model: target.model,
                        serial: target.serial,
                        routeID: target.routeID,
                        timeoutMs: 700
                    )
                    let refreshed = manager.refreshDisplays(reloadDisk: false)
                    if let updated = refreshed.first(where: { $0.uuid == target.uuid }) {
                        target = updated
                    }
                }
                let steps = try manager.optimizeExternalDisplay(target)
                if steps.isEmpty {
                    return ok("✨ 显示器「\(target.name)」各项显示与调光参数已是最佳状态。")
                }
                outLines.append("✨ 已完成「\(target.name)」一键满血优化（\(steps.count) 项）：")
                for (idx, step) in steps.enumerated() {
                    outLines.append("  \(idx + 1). \(step)")
                }
                return ControlIPCResponse(exitCode: 0, stdout: outLines.joined(separator: "\n") + "\n", stderr: "")
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "gamut", "icc-fix":
            do {
                let list = manager.refreshDisplays(reloadDisk: reloadDisk).filter(\.isActive)
                let target: ManagedDisplay
                if argJoined.isEmpty {
                    if let ext = list.first(where: { !$0.isBuiltin }) {
                        target = ext
                    } else {
                        target = try manager.resolveDisplay(matching: nil, in: list)
                    }
                } else {
                    target = try manager.resolveDisplay(matching: argJoined, in: list)
                }
                guard !target.isBuiltin else {
                    return ok("ℹ️ 内建视网膜屏已由 Apple 出厂精校，无需外接优化。")
                }
                let res = try manager.applyEDIDTrueGamutICC(for: target)
                let srgbPct = Int((res.chrom.gamutRatioVsSRGB * 100.0).rounded())
                let p3Pct = Int((res.chrom.gamutRatioVsP3 * 100.0).rounded())
                return ok("🎨 真色域 ICC：已按 EDID 真实面板原色（\(srgbPct)% sRGB / \(p3Pct)% DCI-P3）合成并启用 -> \(res.url.lastPathComponent)")
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "contrast":
            do {
                let activeAll = manager.refreshDisplays(reloadDisk: reloadDisk).filter(\.isActive)
                let externals = activeAll.filter { !$0.isBuiltin }
                let target: ManagedDisplay
                let valStr: String
                if rest.count == 1 {
                    guard let firstExt = externals.first else {
                        return fail("❌ 未找到活跃外接显示器。")
                    }
                    target = firstExt
                    valStr = rest[0]
                } else if rest.count >= 2 {
                    valStr = rest.last!
                    target = try manager.resolveDisplay(matching: rest.dropLast().joined(separator: " "), in: externals)
                } else {
                    return fail("用法：display-switch contrast [屏幕名] <0..100|+10|-10>")
                }
                let curTuning = manager.currentTuning(for: target.uuid, fallback: target.tuning)
                guard let normalized = parseBrightnessArg(valStr, current: curTuning.ddcContrast / 100.0) else {
                    return fail("❌ 无效对比度值：\(valStr)（范围 0..100）")
                }
                let pct = normalized * 100.0
                if syncDDC {
                    _ = AppleSiliconDDC.shared.probeDDCWithTimeout(
                        vendor: target.vendor,
                        model: target.model,
                        serial: target.serial,
                        routeID: target.routeID,
                        timeoutMs: 450
                    )
                }
                manager.setDDCContrast(pct, for: target, synchronous: syncDDC)
                return ok("🌗 已将「\(target.name)」硬件对比度 (DDC 0x12) 设为 \(Int(pct.rounded()))%")
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "brightness", "bright", "br":
            do {
                let list = manager.refreshDisplays(reloadDisk: reloadDisk).filter(\.isActive)
                let target: ManagedDisplay
                let valStr: String
                if rest.count == 1 {
                    if let underMouse = manager.displayUnderMouseOrMain() {
                        target = underMouse
                    } else {
                        target = try manager.resolveDisplay(matching: nil, in: list)
                    }
                    valStr = rest[0]
                } else if rest.count >= 2 {
                    valStr = rest.last!
                    target = try manager.resolveDisplay(matching: rest.dropLast().joined(separator: " "), in: list)
                } else {
                    return fail("用法：display-switch brightness [屏幕名] <0..100|+10|-10|+10%|-10%>")
                }
                let curTuning = manager.currentTuning(for: target.uuid, fallback: target.tuning)
                guard let applied = parseBrightnessArg(valStr, current: curTuning.brightness) else {
                    return fail("❌ 无效亮度值：\(valStr)")
                }
                // In standalone CLI mode, ensure DDC capabilities are probed before writing hardware/combined brightness!
                if syncDDC && !target.isBuiltin && curTuning.brightnessMode != .software {
                    _ = AppleSiliconDDC.shared.probeDDCWithTimeout(
                        vendor: target.vendor,
                        model: target.model,
                        serial: target.serial,
                        routeID: target.routeID,
                        timeoutMs: 450
                    )
                }
                if applied > 0.03 && BlackOutController.shared.isBlackedOut(target.displayID) {
                    BlackOutController.shared.disableBlackOut(for: target.displayID)
                    manager.notifyLightUIUpdate()
                }
                manager.updateVisualTuning(for: target, persistImmediately: true, synchronousDDC: syncDDC) {
                    $0.brightness = applied
                }
                return ok("☀️ 已将「\(target.name)」亮度设为 \(Int((applied * 100).rounded()))%")
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "temp", "kelvin":
            do {
                let list = manager.refreshDisplays(reloadDisk: reloadDisk).filter(\.isActive)
                let target: ManagedDisplay
                let valStr: String
                if rest.count == 1 {
                    if let underMouse = manager.displayUnderMouseOrMain() {
                        target = underMouse
                    } else {
                        target = try manager.resolveDisplay(matching: nil, in: list)
                    }
                    valStr = rest[0]
                } else if rest.count >= 2 {
                    valStr = rest.last!
                    target = try manager.resolveDisplay(matching: rest.dropLast().joined(separator: " "), in: list)
                } else {
                    return fail("用法：display-switch temp [屏幕名] <3200..8000>")
                }
                guard let k = Double(valStr.lowercased().replacingOccurrences(of: "k", with: "")), k >= 2500, k <= 9000 else {
                    return fail("❌ 色温范围应为 2500~9000K（标准为 6500）")
                }
                manager.updateVisualTuning(for: target, persistImmediately: true, synchronousDDC: syncDDC) {
                    $0.colorTempKelvin = k
                }
                return ok("🌡 已将「\(target.name)」色温设为 \(Int(k))K")
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "hdr":
            do {
                let list = manager.refreshDisplays(reloadDisk: reloadDisk).filter(\.isActive)
                let target: ManagedDisplay
                let modeStr: String
                if rest.isEmpty {
                    if let hdrDisp = list.first(where: \.hasHDR) {
                        target = hdrDisp
                    } else {
                        target = try manager.resolveDisplay(matching: nil, in: list)
                    }
                    modeStr = "toggle"
                } else if ["on", "off", "toggle"].contains(rest.last!.lowercased()) {
                    modeStr = rest.last!.lowercased()
                    let q = rest.dropLast().joined(separator: " ")
                    if q.isEmpty {
                        if let hdrDisp = list.first(where: \.hasHDR) {
                            target = hdrDisp
                        } else {
                            target = try manager.resolveDisplay(matching: nil, in: list)
                        }
                    } else {
                        target = try manager.resolveDisplay(matching: q, in: list)
                    }
                } else {
                    target = try manager.resolveDisplay(matching: argJoined, in: list)
                    modeStr = "toggle"
                }
                guard target.hasHDR else {
                    return fail("❌ 显示器「\(target.name)」当前不支持 HDR 模式。")
                }
                let next: Bool = (modeStr == "on") ? true : ((modeStr == "off") ? false : !target.preferHDR)
                manager.setHDR(next, for: target)
                return ok("✨ 已将「\(target.name)」HDR 模式设为：\(next ? "开启" : "关闭")")
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "rotate", "orientation":
            do {
                let list = manager.refreshDisplays(reloadDisk: reloadDisk).filter(\.isActive)
                guard !rest.isEmpty, let deg = Int(rest.last!.replacingOccurrences(of: "°", with: "")), [0, 90, 180, 270].contains(deg) else {
                    return fail("用法：display-switch rotate [屏幕名] <0|90|180|270>")
                }
                let q = rest.dropLast().joined(separator: " ")
                let target: ManagedDisplay
                if q.isEmpty, let rotatable = list.first(where: \.canRotate) {
                    target = rotatable
                } else {
                    target = try manager.resolveDisplay(matching: q.isEmpty ? nil : q, in: list)
                }
                guard target.canRotate else {
                    return fail("❌ 显示器「\(target.name)」不支持软件旋转。")
                }
                manager.setOrientation(deg, for: target)
                return ok("🔄 已将「\(target.name)」旋转方向设为 \(deg)°")
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "main":
            do {
                let list = manager.refreshDisplays(reloadDisk: reloadDisk).filter(\.isActive)
                let target = try manager.resolveDisplay(matching: argJoined.isEmpty ? nil : argJoined, in: list)
                try manager.setAsMainDisplay(target)
                return ok("👑 已将「\(target.name)」设为主显示器")
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "grayscale", "gray", "eink":
            let sub = rest.first?.lowercased() ?? "toggle"
            let next: Bool
            switch sub {
            case "status":
                let isOn = BrightnessAndColorEngine.shared.isGrayscaleEnabled
                return ok(isOn ? "📖 全局电纸书灰度护眼模式：已开启" : "🎨 全局电纸书灰度护眼模式：已关闭（彩色显示）")
            case "on", "1", "true":
                BrightnessAndColorEngine.shared.isGrayscaleEnabled = true
                next = true
            case "off", "0", "false":
                BrightnessAndColorEngine.shared.isGrayscaleEnabled = false
                next = false
            case "toggle":
                next = manager.toggleGrayscale()
            default:
                return fail("用法：display-switch grayscale [status|on|off|toggle]")
            }
            manager.notifyLightUIUpdate()
            return ok(next ? "📖 已开启全局电纸书灰度护眼模式" : "🎨 已恢复彩色显示模式")

        case "input":
            do {
                let externals = manager.refreshDisplays(reloadDisk: reloadDisk).filter { !$0.isBuiltin && $0.isActive }
                guard let last = rest.last else {
                    return fail("用法：display-switch input [屏幕名] <hdmi1|hdmi2|hdmi3|dp1|dp2|usbc|0x12|0x1B>")
                }
                guard let code = parseInputSourceCode(last) else {
                    return fail("❌ 未知输入源：\(last)（可选：hdmi1, hdmi2, hdmi3, dp1, dp2, usbc 或 0x12/0x1B 等十六进制 VCP 码）")
                }
                let q = rest.dropLast().joined(separator: " ")
                let target: ManagedDisplay
                if q.isEmpty {
                    guard let firstExt = externals.first else {
                        return fail("❌ 未找到活跃外接显示器。")
                    }
                    target = firstExt
                } else {
                    target = try manager.resolveDisplay(matching: q, in: externals)
                }
                let sent = manager.switchDDCInputRaw(code, for: target, synchronous: true)
                let label = DDCInputSource.label(for: code)
                let hexTag = String(format: "0x%02X", code)
                return sent
                    ? ok("🔌 已向「\(target.name)」发送 DDC 切换输入源指令：\(label) (\(hexTag))")
                    : fail("❌ 未能向「\(target.name)」写入 DDC 输入源（请确认显示器已开启 DDC/CI）")
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "preset", "presets":
            let sub = rest.first?.lowercased() ?? "list"
            let name = rest.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            switch sub {
            case "list", "ls":
                let presets = manager.savedPresets
                if presets.isEmpty {
                    return ok("暂无已保存的工作流预设（可用 `display-switch preset save <名称>` 保存当前布局）。")
                } else {
                    outLines.append("已保存的工作流预设 (\(presets.count))：")
                    for (i, p) in presets.enumerated() {
                        outLines.append("  [\(i + 1)] \(p.name) （包含 \(p.items.count) 块屏幕配置）")
                    }
                    return ControlIPCResponse(exitCode: 0, stdout: outLines.joined(separator: "\n") + "\n", stderr: "")
                }
            case "save":
                guard !name.isEmpty else {
                    return fail("用法：display-switch preset save <预设名称>")
                }
                _ = manager.saveCurrentWorkspacePreset(name: name)
                return ok("💾 已保存当前屏幕工作流预设：\(name)")
            case "delete", "rm":
                guard !name.isEmpty else {
                    return fail("用法：display-switch preset delete <预设名称>")
                }
                guard let matched = manager.savedPresets.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
                    return fail("❌ 未找到预设：\(name)")
                }
                manager.deletePreset(id: matched.id)
                return ok("🗑 已删除预设：\(matched.name)")
            default:
                return fail("用法：display-switch preset <list|save|apply|delete> [名称]")
            }

        case "target":
            do {
                let list = manager.refreshDisplays(reloadDisk: reloadDisk)
                if argJoined.isEmpty {
                    if let qt = manager.quickTargetDisplay(in: list) {
                        return ok("当前默认一键切换目标：\(qt.name) (ID=\(qt.displayID), UUID=\(qt.uuid))")
                    }
                    return ControlIPCResponse(exitCode: 0, stdout: "", stderr: "")
                }
                let target = try manager.resolveDisplay(matching: argJoined, in: list)
                manager.setQuickTarget(uuid: target.uuid)
                return ok("🎯 已将默认一键切换目标设为：\(target.name)")
            } catch {
                return fail("❌ \(error.localizedDescription)")
            }

        case "location", "loc", "profile":
            let sub = rest.first?.lowercased() ?? "status"
            let extra = rest.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            switch sub {
            case "status", "list", "ls":
                _ = manager.refreshDisplays(reloadDisk: reloadDisk)
                let fp = manager.currentTopologyFingerprint
                let enabled = manager.state.autoLocationProfilesEnabled ?? true
                outLines.append("📍 当前工位拓扑指纹：\(fp)  [自动切换：\(enabled ? "开" : "关")]")
                if let bound = manager.currentBoundLocationProfile {
                    outLines.append("   • 已绑定当前工位：「\(bound.name)」(\(bound.items.count) 块屏)")
                } else {
                    outLines.append("   • 当前工位尚未绑定自动画像（运行 `display-switch location bind [名称]` 即可一键绑定）")
                }
                let all = manager.savedLocationProfiles
                if !all.isEmpty {
                    outLines.append("全部已绑定工位画像 (\(all.count))：")
                    for p in all {
                        let cur = (p.id == fp) ? " <-- 当前" : ""
                        outLines.append("  • \(p.name)  [\(p.id)]\(cur)")
                    }
                }
                return ControlIPCResponse(exitCode: 0, stdout: outLines.joined(separator: "\n") + "\n", stderr: "")
            case "bind", "save":
                let saved = manager.saveCurrentLocationAutoProfile(customName: extra.isEmpty ? nil : extra)
                return ok("📍 已将当前屏幕布局绑定为工位自动画像：「\(saved.name)」[\(saved.id)]")
            case "unbind", "delete", "rm":
                _ = manager.refreshDisplays(reloadDisk: reloadDisk)
                let targetFP: String
                if extra.isEmpty {
                    targetFP = manager.currentTopologyFingerprint
                } else if manager.state.locationProfiles?[extra] != nil {
                    targetFP = extra
                } else if let byName = manager.savedLocationProfiles.first(where: { $0.name.localizedCaseInsensitiveCompare(extra) == .orderedSame }) {
                    targetFP = byName.id
                } else {
                    return fail("❌ 未找到工位画像：\(extra)")
                }
                guard manager.state.locationProfiles?[targetFP] != nil else {
                    return fail("❌ 当前工位 [\(targetFP)] 尚未绑定自动画像。")
                }
                manager.deleteLocationAutoProfile(fingerprint: targetFP)
                return ok("🗑 已取消绑定工位画像：\(targetFP)")
            case "undo":
                if manager.undoLastLocationAutoProfile() {
                    return ok("↩️ 已撤销最近一次自动工位切换")
                }
                return fail("❌ 当前没有可撤销的自动工位切换记录（15 秒内有效）")
            case "auto":
                switch extra.lowercased() {
                case "", "status":
                    let enabled = manager.state.autoLocationProfilesEnabled ?? true
                    return ok("📍 插拔自动切换工位画像：\(enabled ? "已开启" : "已暂停")")
                case "on", "1", "true":
                    manager.setAutoLocationProfilesEnabled(true)
                    return ok("✅ 已开启插拔自动切换工位画像")
                case "off", "0", "false":
                    manager.setAutoLocationProfilesEnabled(false)
                    return ok("⏸ 已暂停插拔自动切换工位画像")
                default:
                    return fail("用法：display-switch location auto <status|on|off>")
                }
            default:
                return fail("用法：display-switch location <status|bind [名称]|unbind [名称/指纹]|undo|auto [status|on|off]>")
            }

        case "ambient":
            let sub = rest.first?.lowercased() ?? "status"
            let cur = manager.state.ambientLightFollowEnabled ?? true
            switch sub {
            case "status":
                let list = manager.refreshDisplays(reloadDisk: reloadDisk)
                let clamshell = SkyLightBridge.shared.isClamshellClosed()
                let liveLux = AppleSiliconALSReader.shared.readCurrentLux()
                let luxDesc = liveLux.map { String(format: "%.1f lux (基准亮度 %d%%)", $0, Int((AmbientLightSyncEngine.luxToBaseBrightness($0) * 100).rounded())) }
                    ?? (clamshell ? "已合盖（自动冻结，避免误压暗）" : "未检测到硬件 ALS 传感器")
                outLines.append("☀️ 环境光传感器跨屏调光：\(cur ? "已开启" : "未开启") | SPU ALS 实时读数：\(luxDesc)")
                for ext in list where !ext.isBuiltin {
                    let off = manager.ambientOffset(forHardwareKey: ext.hardwareKey)
                    let offStr = off.map { String(format: "%+.0f%%", $0 * 100) } ?? "未校准（开启后自动学习）"
                    outLines.append("  • \(ext.name) [\(ext.hardwareKey)] | 个人亮度偏移：\(offStr)")
                }
                return ControlIPCResponse(exitCode: 0, stdout: outLines.joined(separator: "\n") + "\n", stderr: "")
            case "on", "1", "true":
                manager.setAmbientLightFollowEnabled(true)
                let luxTag = AppleSiliconALSReader.shared.readCurrentLux().map { String(format: "（当前 %.0f lux，内屏软断开也可用）", $0) } ?? ""
                return ok("☀️ 已开启硬件 ALS 环境光跨屏调光\(luxTag)")
            case "off", "0", "false":
                manager.setAmbientLightFollowEnabled(false)
                return ok("🌙 已关闭环境光跨屏调光")
            case "toggle":
                let next = !cur
                manager.setAmbientLightFollowEnabled(next)
                let luxTag = AppleSiliconALSReader.shared.readCurrentLux().map { String(format: "（当前 %.0f lux，内屏软断开也可用）", $0) } ?? ""
                return ok(next ? "☀️ 已开启硬件 ALS 环境光跨屏调光\(luxTag)" : "🌙 已关闭环境光跨屏调光")
            case "reset", "clear":
                let q = rest.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                if q.isEmpty {
                    manager.resetAllAmbientOffsets()
                    return ok("☀️ 已重置全部外接屏环境光亮度偏移为 0%")
                }
                do {
                    let externals = manager.refreshDisplays(reloadDisk: reloadDisk).filter { !$0.isBuiltin }
                    let target = try manager.resolveDisplay(matching: q, in: externals)
                    manager.resetAmbientOffset(for: target)
                    return ok("☀️ 已将「\(target.name)」的环境光亮度偏移重置为 0%")
                } catch {
                    return fail("❌ \(error.localizedDescription)")
                }
            default:
                return fail("用法：display-switch ambient <status|on|off|toggle|reset [屏幕名]>")
            }

        case "-h", "--help", "help":
            return ok("""
            屏幕管家 Pro (DisplaySwitch v\(DisplaySwitchEntry.version)) — 原生物理屏幕控制中心

            硬件按键与菜单栏交互：
              • 键盘原生亮度键 (☀️ / F1 / F2 / F14 / F15)  自动调节目标显示器亮度（支持 ⇧⌥ 1/4 格微调与调光模式徽标）
              • 滚轮上下划顶部图标                         免打开面板 120fps 像素级无级丝滑调光
              • 左键点击图标                               打开无箭头毛玻璃控制中心面板（实时磁吸拖拽排列）
              • 右键点击图标                               打开快捷上下文菜单（恢复/设置/退出）
              • 备用全局热键                               ⌃⌥⌘D 开关副屏 | ⌃⌥⌘↑↓ 调光 | ⌃⌥⌘1/2 秒切预设 | ⌃⌥⌘Z 撤销工位切换

            命令行用法（常驻 GUI 运行时自动经本地 Socket IPC 同步执行）：
              display-switch power [--json]                  查看本次运行的定时器与节能统计，不访问显示器
              display-switch doctor [--json]                 通过常驻进程只读核对背光、权限与屏幕事件统计
              display-switch permissions                     检查原生亮度键权限
              display-switch rescue-windows                  移回屏外窗口并尝试刷新聚焦搜索
              display-switch list|status                    查看所有屏幕状态、链路规格、DDC/CI、ICC、EDID位深、逐屏抖动与锁定态
              display-switch toggle [屏幕名|builtin|ext]     一键软断开 / 重新点亮指定屏幕
              display-switch modes [屏幕名]                  查看可用 2× HiDPI / LoDPI 档位与可选刷新率
              display-switch hidpi|res [屏幕名] <WxH[@Hz]>  切换分辨率（未指定 @Hz 时自动保持当前刷新率）
              display-switch hz [屏幕名] <刷新率>            独立切换刷新率（不改变当前分辨率与 HiDPI 状态）
              display-switch rgb / colormode [屏幕名]        按 EDID 原生位深自动切换并锁定 RGB 全范围（8/10-bit）
              display-switch dither [屏幕名] <status|off|on|toggle> 逐屏关闭/恢复外接屏底层 GPU 时域抖动（10-bit 屏默认开启）
              display-switch gamut / optimize [屏幕名]       按 EDID 真色域修复 ICC / 一键满血优化（RGB+色域+抖动+DDC+ALS）
              display-switch brightness [屏幕名] <0..100|+10%|-10%> 调节屏幕亮度（0-100% 全量程 / HDR 硬件背光保护）
              display-switch contrast [屏幕名] <0..100|+10|-10>     通过 DDC (VCP 0x12) 调节外接屏硬件对比度
              display-switch temp [屏幕名] <3200..8000>      调节屏幕冷暖色温
              display-switch hdr [屏幕名] [on|off|toggle]    开关硬件 HDR
              display-switch rotate [屏幕名] <0|90|180|270>  旋转外接显示器方向
              display-switch main [屏幕名]                   迁移主显示器
              display-switch grayscale [status|on|off|toggle] 全局电子墨水黑白灰度阅读模式
              display-switch input [屏幕名] <hdmi1|hdmi2|dp1|dp2|usbc|0x12> 通过 DDC 切换物理输入源（支持十六进制 VCP 码）
              display-switch preset <list|save|apply|delete> 管理一键多屏工作流预设
              display-switch location <status|bind|unbind|undo|auto> 管理多地工位拓扑自动画像
              display-switch ambient <status|on|off|toggle|reset [屏幕名]> 查看/开关/重置 SPU 硬件 ALS 环境光跨屏调光
              display-switch restore                         兜底恢复全部屏幕点亮与原始色彩
              display-switch --unit-test / --self-test-all   运行离线单元测试 / 硬件综合自检
            """)

        default:
            return fail("未知子命令：\(cmd)（运行 display-switch --help 查看完整帮助）")
        }
    }
}

// MARK: - Application Entry Point

@main
enum DisplaySwitchEntry {
    static var version: String {
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            return version
        }
        // When invoked via ~/.local/bin/display-switch Foundation may build a command-line bundle
        // without Info.plist. Resolve the actual executable and use its own Contents directory.
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let plist = executable.resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = dict["CFBundleShortVersionString"] as? String else { return "unknown" }
        return version
    }

    static func main() {
        // Ignore SIGPIPE globally so early IPC client disconnects NEVER terminate the GUI daemon or CLI!
        signal(SIGPIPE, SIG_IGN)
        let rawArgs = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn_") }
        if !rawArgs.isEmpty {
            exit(CLIRunner.run(args: rawArgs))
        } else {
            // Single-Instance Mutex: if another GUI instance is already running, ask it to pop open its panel and exit cleanly!
            guard SingleInstanceGuard.shared.acquireOrNotifyExisting() else {
                exit(0)
            }
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let delegate = AppDelegate()
            app.delegate = delegate
            withExtendedLifetime(delegate) {
                app.run()
            }
        }
    }
}
