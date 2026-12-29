// 100tab 百切：Mac 窗口切换工具
// 按住 Ctrl 连按 Tab 选窗口，松开 Ctrl 切过去。每个窗口单独一格（不是按应用切）。
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit
import ServiceManagement
import SwiftUI
import Combine
import UniformTypeIdentifiers

let debugLog = ProcessInfo.processInfo.environment["TAB100_DEBUG"] != nil || FileManager.default.fileExists(atPath: "/tmp/100tab.debug")
func dlog(_ m: @autoclosure () -> String) {
    guard debugLog else { return }
    let line = "\(Date()) \(m())\n"
    if let h = FileHandle(forWritingAtPath: "/tmp/100tab.log") { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile() }
    else { try? line.write(toFile: "/tmp/100tab.log", atomically: true, encoding: .utf8) }
}

let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"

// MARK: - 语言

let uiLang: String = {
    let p = Locale.preferredLanguages.first ?? "en"
    if p.hasPrefix("zh") { return "zh" }
    if p.hasPrefix("ja") { return "ja" }
    return "en"
}()

func tr(_ zh: String, _ en: String, _ ja: String) -> String {
    switch uiLang {
    case "zh": return zh
    case "ja": return ja
    default: return en
    }
}

// MARK: - 系统私有接口（运行时查找，找不到就退回公开接口）

private typealias AXGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
private typealias GetPSNFn = @convention(c) (pid_t, UnsafeMutableRawPointer) -> OSStatus
private typealias SetFrontFn = @convention(c) (UnsafeMutableRawPointer, CGWindowID, UInt32) -> Int32
private typealias PostEventFn = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>) -> Int32

private let skylight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
private func sym<T>(_ handle: UnsafeMutableRawPointer?, _ name: String, _: T.Type) -> T? {
    guard let p = dlsym(handle ?? UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil } // -2 = RTLD_DEFAULT
    return unsafeBitCast(p, to: T.self)
}
private let axGetWindow = sym(nil, "_AXUIElementGetWindow", AXGetWindowFn.self)
private typealias MainConnFn = @convention(c) () -> UInt32
private typealias HWCaptureFn = @convention(c) (UInt32, UnsafeMutablePointer<CGWindowID>, UInt32, UInt32) -> Unmanaged<CFArray>?
private let mainConn = sym(skylight, "CGSMainConnectionID", MainConnFn.self)
private let hwCapture = sym(skylight, "CGSHWCaptureWindowList", HWCaptureFn.self)

/// 截最小化、被藏起来、在别的桌面上的窗口（ScreenCaptureKit 截不到这些；AltTab 也用这个接口）。
/// 系统给的是原尺寸，缩到最宽 maxWidth 再存，省内存
func captureOffscreenWindow(_ wid: CGWindowID, maxWidth: CGFloat) -> CGImage? {
    guard let mainConn, let hwCapture else { return nil }
    var id = wid
    // 1<<11 只截窗口本身（不带阴影），1<<9 最佳分辨率
    guard let arr = hwCapture(mainConn(), &id, 1, (1 << 11) | (1 << 9))?.takeRetainedValue() as? [CGImage],
          let img = arr.first, img.width > 1, img.height > 1 else { return nil }
    let w = min(CGFloat(img.width), maxWidth), h = (w * CGFloat(img.height) / CGFloat(img.width)).rounded()
    if Int(w) >= img.width { return img }
    guard let ctx = CGContext(data: nil, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else { return img }
    ctx.interpolationQuality = .high
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return ctx.makeImage() ?? img
}
private typealias AXRemoteFn = @convention(c) (CFData) -> Unmanaged<AXUIElement>?
private let axRemote = sym(nil, "_AXUIElementCreateWithRemoteToken", AXRemoteFn.self)

/// 其他桌面上的窗口：系统辅助接口只返回当前桌面的，用窗口编号逐个试出来（常见做法，AltTab 也这样）
private var remoteCache: [CGWindowID: AXUIElement] = [:]
private var remoteRejected = Set<CGWindowID>()
private let remoteLock = NSLock()
private var scanning = false
private let scanQueue = DispatchQueue(label: "100tab.scan", qos: .utility)

func cacheWindow(_ wid: CGWindowID, _ el: AXUIElement) {
    remoteLock.lock(); remoteCache[wid] = el; remoteLock.unlock()
}
/// 只查已确认过的（不阻塞）。返回 nil 表示还没确认过
func cachedWindow(_ wid: CGWindowID) -> (AXUIElement?, known: Bool) {
    remoteLock.lock(); defer { remoteLock.unlock() }
    if let el = remoteCache[wid] { return (el, true) }
    return (nil, remoteRejected.contains(wid))
}
/// 后台确认还没见过的候选窗口，下次弹面板时就能用上
func scanInBackground(_ pending: [pid_t: Set<CGWindowID>]) {
    guard !pending.isEmpty else { return }
    remoteLock.lock()
    if scanning { remoteLock.unlock(); return }
    scanning = true
    remoteLock.unlock()
    scanQueue.async {
        for (pid, wids) in pending { findRemoteWindows(pid: pid, wanted: wids) }
        remoteLock.lock(); scanning = false; remoteLock.unlock()
    }
}

private func findRemoteWindows(pid: pid_t, wanted: Set<CGWindowID>) {
    var need = wanted
    guard !need.isEmpty, let axRemote else { return }
    var token = Data(count: 20)
    token.withUnsafeMutableBytes { b in
        b.storeBytes(of: Int32(pid), toByteOffset: 0, as: Int32.self)
        b.storeBytes(of: Int32(0), toByteOffset: 4, as: Int32.self)
        b.storeBytes(of: Int32(0x636f636f), toByteOffset: 8, as: Int32.self)
    }
    let deadline = Date().addingTimeInterval(2)
    for id in UInt64(0)..<1500 {
        if need.isEmpty || Date() > deadline { break }
        token.withUnsafeMutableBytes { $0.storeBytes(of: id, toByteOffset: 12, as: UInt64.self) }
        guard let el = axRemote(token as CFData)?.takeRetainedValue() else { continue }
        AXUIElementSetMessagingTimeout(el, 0.05)
        let wid = windowID(of: el)
        guard need.contains(wid) else { continue }
        var sub: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &sub)
        let sr = sub as? String ?? ""
        need.remove(wid)
        remoteLock.lock()
        if sr == (kAXStandardWindowSubrole as String) || sr == (kAXDialogSubrole as String) { remoteCache[wid] = el }
        else { remoteRejected.insert(wid) }
        remoteLock.unlock()
    }
    // 整轮都试过还没找到的，说明不是普通窗口（后台/隐藏窗口），以后不再试
    if Date() <= deadline { remoteLock.lock(); remoteRejected.formUnion(need); remoteLock.unlock() }
}
private let getPSN = sym(nil, "GetProcessForPID", GetPSNFn.self)
private let setFront = sym(skylight, "_SLPSSetFrontProcessWithOptions", SetFrontFn.self)
private let postEvent = sym(skylight, "SLPSPostEventRecordTo", PostEventFn.self)

func windowID(of el: AXUIElement) -> CGWindowID {
    var wid: CGWindowID = 0
    if let f = axGetWindow, f(el, &wid) == .success { return wid }
    return 0
}

// MARK: - 设置

enum HotkeyModifier: String, CaseIterable {
    case control, option, command
    var flag: CGEventFlags {
        switch self {
        case .control: return .maskControl
        case .option: return .maskAlternate
        case .command: return .maskCommand
        }
    }
    var key: String { "hk" + rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    var label: String {
        switch self {
        case .control: return "Ctrl + Tab"
        case .option: return "Option + Tab"
        case .command: return "Cmd + Tab"
        }
    }
}

enum Settings {
    static let d = UserDefaults.standard
    static func registerDefaults() {
        d.register(defaults: [
            "hkControl": true, "hkOption": true, "hkCommand": false, "appWindowsKey": true,
            "minimizedLast": true, "dockPreview": true, "dockClickMinimize": true, "excludedApps": "",
            "previewWidth": 250.0, "previewHeight": 156.0, "lockAspect": true, "appearanceMode": 2,
            "bgOpacity": 0.45, "spacing": 0.7, "unselectedOpacity": 0.75, "roundedCorners": true,
            "panelShadow": false, "showMenuBarIcon": true, "dockHoverDelay": 0.1, "dockSingleMode": 1,
        ])
    }
    static var modifiers: [HotkeyModifier] { HotkeyModifier.allCases.filter { d.bool(forKey: $0.key) } }
    static var label: String {
        let l = modifiers.map { $0.label }.joined(separator: tr(" 或 ", " or ", " または "))
        return l.isEmpty ? "Ctrl + Tab" : l
    }
    static var appWindowsKey: Bool { d.bool(forKey: "appWindowsKey") }
    static var previewSize: CGSize {
        CGSize(width: max(100, d.double(forKey: "previewWidth")), height: max(60, d.double(forKey: "previewHeight")))
    }
    /// 0 跟随系统 1 浅色 2 深色
    static var appearanceMode: Int { d.integer(forKey: "appearanceMode") }
    static var bgOpacity: CGFloat { d.double(forKey: "bgOpacity") }
    static var spacing: CGFloat { max(0.3, d.double(forKey: "spacing")) }
    static var unselectedOpacity: CGFloat { d.double(forKey: "unselectedOpacity") }
    static var roundedCorners: Bool { d.bool(forKey: "roundedCorners") }
    static var panelShadow: Bool { d.bool(forKey: "panelShadow") }
    static var showMenuBarIcon: Bool { d.bool(forKey: "showMenuBarIcon") }
    static var minimizedLast: Bool { d.bool(forKey: "minimizedLast") }
    static var dockPreview: Bool { d.bool(forKey: "dockPreview") }
    static var dockClickMinimize: Bool { d.bool(forKey: "dockClickMinimize") }
    /// 只有一个窗口的应用：0 不弹 1 小卡片 2 正常大小
    static var dockSingleMode: Int { d.integer(forKey: "dockSingleMode") }
    /// 鼠标在 Dock 图标上停多久才弹预览（秒）
    static var dockHoverDelay: Double { min(1, max(0.1, d.double(forKey: "dockHoverDelay"))) }
    static var excluded: Set<String> {
        Set((d.string(forKey: "excludedApps") ?? "").split(separator: "\n").map(String.init))
    }
}

// MARK: - 窗口

final class WindowItem {
    let wid: CGWindowID
    let app: NSRunningApplication
    let title: String
    let ax: AXUIElement?
    let minimized: Bool
    let hidden: Bool
    let otherSpace: Bool
    var rank: Int = 0
    init(wid: CGWindowID, app: NSRunningApplication, title: String, ax: AXUIElement?,
         minimized: Bool, hidden: Bool, otherSpace: Bool) {
        self.wid = wid; self.app = app; self.title = title; self.ax = ax
        self.minimized = minimized; self.hidden = hidden; self.otherSpace = otherSpace
    }
}

private func axAttr<T>(_ el: AXUIElement, _ name: String) -> T? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
    return v as? T
}

private func axSize(_ el: AXUIElement) -> CGSize? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &v) == .success, let v else { return nil }
    var s = CGSize.zero
    AXValueGetValue(v as! AXValue, .cgSize, &s)
    return s
}

/// 不列出的窗口：某些应用的临时窗口（如 QQ 每张图片单开一个「图片查看器」）
private let ignoredWindowTitles: [String: Set<String>] = [
    "com.tencent.qq": ["图片查看器", "Image Viewer"],
]
private func isIgnored(_ app: NSRunningApplication, _ title: String) -> Bool {
    guard let bid = app.bundleIdentifier, let titles = ignoredWindowTitles[bid] else { return false }
    return titles.contains(title)
}

enum WindowList {
    static func collect(onlyPid: pid_t? = nil) -> [WindowItem] {
        let myPid = getpid()
        let excluded = Settings.excluded
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != myPid
                && !excluded.contains($0.bundleIdentifier ?? "") && (onlyPid == nil || $0.processIdentifier == onlyPid)
        }
        var appByPid: [pid_t: NSRunningApplication] = [:]
        for a in apps { appByPid[a.processIdentifier] = a }

        // 当前桌面上的窗口，系统给的顺序就是前后层级（最近用过的在前）
        let onscreen = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        var zIndex: [CGWindowID: Int] = [:]
        for (i, w) in onscreen.enumerated() {
            guard (w[kCGWindowLayer as String] as? Int) == 0, let id = w[kCGWindowNumber as String] as? CGWindowID else { continue }
            zIndex[id] = i
        }

        var items: [WindowItem] = []
        var seen = Set<CGWindowID>()
        var axFailed = Set<pid_t>() // 窗口信息暂时读不到的应用（刚启动、卡住），用系统窗口列表兜底

        for app in apps {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(axApp, 0.2)
            guard let wins: [AXUIElement] = axAttr(axApp, kAXWindowsAttribute) else { axFailed.insert(app.processIdentifier); continue }
            for w in wins {
                let subrole: String = axAttr(w, kAXSubroleAttribute) ?? ""
                guard subrole == (kAXStandardWindowSubrole as String) || subrole == (kAXDialogSubrole as String) else { continue }
                if let s = axSize(w), s.width < 60 || s.height < 40 { continue }
                let wid = windowID(of: w)
                if wid != 0 { if seen.contains(wid) { continue }; seen.insert(wid); cacheWindow(wid, w) }
                let t: String = axAttr(w, kAXTitleAttribute) ?? ""
                if isIgnored(app, t) { continue }
                let minimized: Bool = axAttr(w, kAXMinimizedAttribute) ?? false
                let onCurrent = wid != 0 && zIndex[wid] != nil
                let item = WindowItem(wid: wid, app: app, title: t.isEmpty ? (app.localizedName ?? "") : t, ax: w,
                                      minimized: minimized, hidden: app.isHidden,
                                      otherSpace: !minimized && !app.isHidden && wid != 0 && !onCurrent)
                items.append(item)
            }
        }

        for w in onscreen {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let id = w[kCGWindowNumber as String] as? CGWindowID, !seen.contains(id),
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, axFailed.contains(pid), let app = appByPid[pid],
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let bw = b["Width"] as? Double, let bh = b["Height"] as? Double, bw >= 120, bh >= 80
            else { continue }
            seen.insert(id)
            let name = w[kCGWindowName as String] as? String ?? ""
            if isIgnored(app, name) { continue }
            items.append(WindowItem(wid: id, app: app, title: name.isEmpty ? (app.localizedName ?? "") : name, ax: nil,
                                    minimized: false, hidden: false, otherSpace: false))
        }

        // 其他桌面上的窗口：先从系统窗口列表找候选，再确认是不是真正的窗口
        let all = (CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        var candidates: [pid_t: [(CGWindowID, String)]] = [:]
        for w in all {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let id = w[kCGWindowNumber as String] as? CGWindowID, !seen.contains(id), zIndex[id] == nil,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, let app = appByPid[pid], !app.isHidden,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let bw = b["Width"] as? Double, let bh = b["Height"] as? Double, bw >= 120, bh >= 80
            else { continue }
            candidates[pid, default: []].append((id, w[kCGWindowName as String] as? String ?? ""))
        }
        var pending: [pid_t: Set<CGWindowID>] = [:]
        for (pid, list) in candidates {
            guard let app = appByPid[pid] else { continue }
            for (id, cgName) in list {
                let (cached, known) = cachedWindow(id)
                if !known { pending[pid, default: []].insert(id) }
                guard let el = cached, !seen.contains(id), windowID(of: el) == id else { continue }
                seen.insert(id)
                let t: String = axAttr(el, kAXTitleAttribute) ?? cgName
                if isIgnored(app, t) { continue }
                items.append(WindowItem(wid: id, app: app, title: t.isEmpty ? (app.localizedName ?? "") : t, ax: el,
                                        minimized: false, hidden: false, otherSpace: true))
            }
        }

        scanInBackground(pending)

        // 排序：当前桌面（按层级）→ 其他桌面 → 隐藏 → 最小化（「最小化排最后」关掉时，跟其他桌面的窗口排在一起）
        let last = Settings.minimizedLast
        for (i, it) in items.enumerated() {
            if it.minimized && last { it.rank = 3_000_000 + i }
            else if it.hidden && last { it.rank = 2_000_000 + i }
            else if let z = zIndex[it.wid] { it.rank = z }
            else { it.rank = 1_000_000 + i }
        }
        return items.sorted { $0.rank < $1.rank }
    }

    static func focus(_ item: WindowItem) {
        let app = item.app
        if app.isHidden { app.unhide() }
        if let ax = item.ax, item.minimized {
            AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        var usedPrivate = false
        if item.wid != 0, let getPSN, let setFront, let postEvent {
            var psn = [UInt32](repeating: 0, count: 2)
            let ok = psn.withUnsafeMutableBytes { buf -> Bool in
                guard getPSN(app.processIdentifier, buf.baseAddress!) == noErr else { return false }
                _ = setFront(buf.baseAddress!, item.wid, 0x200) // 0x200 = 用户操作
                // 让目标窗口成为键盘焦点窗口
                var bytes = [UInt8](repeating: 0, count: 0xf8)
                bytes[0x04] = 0xf8
                bytes[0x3a] = 0x10
                var wid = item.wid
                withUnsafeBytes(of: &wid) { for (i, b) in $0.enumerated() { bytes[0x3c + i] = b } }
                for i in 0x20..<0x30 { bytes[i] = 0xff }
                bytes[0x08] = 0x01
                _ = bytes.withUnsafeMutableBufferPointer { postEvent(buf.baseAddress!, $0.baseAddress!) }
                bytes[0x08] = 0x02
                _ = bytes.withUnsafeMutableBufferPointer { postEvent(buf.baseAddress!, $0.baseAddress!) }
                return true
            }
            usedPrivate = ok
        }
        if let ax = item.ax {
            AXUIElementSetAttributeValue(ax, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(ax, kAXRaiseAction as CFString)
        }
        if !usedPrivate { app.activate() }
    }
}

// MARK: - 缩略图

@MainActor
final class Thumbnails {
    static let shared = Thumbnails()
    private var cache: [CGWindowID: NSImage] = [:]

    func cached(_ wid: CGWindowID) -> NSImage? { cache[wid] }
    func put(_ wid: CGWindowID, _ img: NSImage) { cache[wid] = img }

    /// 面板关掉 30 秒内没再打开，就把缩略图全部释放（每张约 0.5–1 MB）
    private var releaseWork: DispatchWorkItem?
    func scheduleRelease() {
        releaseWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !Switcher.shared.active, !DockPreview.shared.isShowing else { return }
            dlog("thumbnails released: \(self.cache.count)")
            self.cache.removeAll()
        }
        releaseWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: w)
    }

    func load(_ items: [WindowItem], onUpdate: @escaping @MainActor () -> Void) {
        releaseWork?.cancel()
        releaseWork = nil
        guard CGPreflightScreenCaptureAccess() else { return }
        let all = items.filter { $0.wid != 0 }.map { $0.wid }
        guard !all.isEmpty else { return }
        let maxW = Settings.previewSize.width * 2
        // 先用系统窗口截图接口并行截（13 个窗口约 0.1 秒，最小化、藏起来、别的桌面上的也能截），
        // 截好一张就画一张；个别截不到的再用 ScreenCaptureKit 补
        let lock = NSLock()
        var failed: [CGWindowID] = []
        DispatchQueue.global(qos: .userInteractive).async {
            DispatchQueue.concurrentPerform(iterations: all.count) { i in
                let wid = all[i]
                if let img = captureOffscreenWindow(wid, maxWidth: maxW) {
                    let ns = NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height))
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.cache[wid] = ns; onUpdate() } }
                } else {
                    lock.lock(); failed.append(wid); lock.unlock()
                }
            }
            let rest = Set(failed)
            guard !rest.isEmpty else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self.loadWithSCK(rest, maxW: maxW, onUpdate: onUpdate) } }
        }
    }

    private func loadWithSCK(_ wanted: Set<CGWindowID>, maxW: CGFloat, onUpdate: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else { return }
            let targets = content.windows.filter { wanted.contains($0.windowID) }
            await withTaskGroup(of: (CGWindowID, CGImage?).self) { group in
                for w in targets {
                    group.addTask {
                        let filter = SCContentFilter(desktopIndependentWindow: w)
                        let cfg = SCStreamConfiguration()
                        let fw = max(w.frame.width, 1), fh = max(w.frame.height, 1)
                        let width = min(Double(maxW), fw * 2)
                        cfg.width = Int(width)
                        cfg.height = Int(width * fh / fw)
                        cfg.showsCursor = false
                        cfg.ignoreShadowsSingleWindow = true
                        let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                        return (w.windowID, img)
                    }
                }
                for await (wid, img) in group {
                    if let img {
                        self.cache[wid] = NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height))
                        onUpdate()
                    }
                }
            }
        }
    }
}

// MARK: - 切换面板

@MainActor
final class SwitcherView: NSView {
    var items: [WindowItem] = []
    var selected = 0 { didSet { needsDisplay = true } }
    var onClick: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    var hovered: Int? { didSet { if hovered != oldValue { needsDisplay = true } } }
    /// 设置后在面板顶部显示一次应用图标和名字，卡片上只写窗口标题（Dock 预览用）
    var header: NSRunningApplication?
    private var headerH: CGFloat { header == nil ? 0 : 24 * u }
    var closeHovered = false { didSet { if closeHovered != oldValue { needsDisplay = true } } }

    // 布局参数（layoutFor 里按设置和屏幕大小算）
    private(set) var cols = 1
    private var thumb = CGSize(width: 250, height: 156)
    private var k: CGFloat = 1          // 整体缩放（窗口太多放不下时缩小）
    /// 基础缩放：Dock 预览单个窗口用小卡片时小于 1
    var compact: CGFloat = 1
    private var u: CGFloat = 1          // 间距缩放（设置里的「间距」，0.7 为 1 倍）
    /// Dock 预览：各窗口的宽高比，面板按它贴合截图，不留多余的黑边
    var aspects: [CGFloat] = []
    /// 单窗口模式（Dock 预览只有一个窗口时）：不要卡片框和标题栏，面板里就是一张窗口截图，四周一圈等宽的窄边
    private var single: Bool { compact < 1 }
    private var gap: CGFloat { single ? 0 : header != nil ? 1 * u : 5 * u }
    private var inner: CGFloat { single ? 0 : header != nil ? 6 * u : 9 * u }
    private var barH: CGFloat { single ? -4 * u : header != nil ? 20 * k : 24 * k }
    private var pad: CGFloat { single ? Self.singlePad : header != nil ? 7 * u : 12 * u }
    static let singlePad: CGFloat = 6
    static let singleRadius: CGFloat = 8
    private var cellSize: CGSize {
        CGSize(width: thumb.width + 2 * (gap + inner), height: thumb.height + barH + 2 * (gap + inner) + 4 * u)
    }

    override var isFlipped: Bool { true }

    func layoutFor(screen: NSRect) -> NSSize {
        let n = max(items.count, 1)
        u = Settings.spacing / 0.7 * min(1, compact + 0.2) // 小卡片的边距也跟着收一点
        let base = Settings.previewSize
        var size = NSSize.zero
        k = compact
        for _ in 0..<10 {
            thumb = CGSize(width: base.width * k, height: base.height * k)
            if single, let a = aspects.first ?? items.first.flatMap({ Thumbnails.shared.cached($0.wid)?.size }).map({ $0.width / max($0.height, 1) }), a > 0 {
                // 特别窄长的窗口也留够最小尺寸
                thumb = CGSize(width: max(80, min(thumb.width, thumb.height * a)).rounded(), height: max(50, min(thumb.height, thumb.width / a)).rounded())
            } else if header != nil, let a = aspects.min(), a > 0 {
                // 多个窗口：宽度统一，高度按最高的那张收，缩略图上下不留空
                thumb.height = max(50, min(thumb.height, thumb.width / a)).rounded()
            }
            let cw = cellSize.width, ch = cellSize.height
            let maxCols = max(1, Int((screen.width * 0.92 - pad * 2) / cw))
            cols = min(n, maxCols)
            let rows = Int(ceil(Double(n) / Double(cols)))
            size = NSSize(width: CGFloat(cols) * cw + pad * 2, height: CGFloat(rows) * ch + pad * 2 + headerH)
            if size.height <= screen.height * 0.85 || k <= 0.5 { break }
            k -= 0.07
        }
        return size
    }

    func cellRect(_ i: Int) -> NSRect {
        let r = i / cols, c = i % cols
        return NSRect(x: pad + CGFloat(c) * cellSize.width, y: pad + headerH + CGFloat(r) * cellSize.height,
                      width: cellSize.width, height: cellSize.height)
    }

    func index(at p: NSPoint) -> Int? {
        for i in items.indices where cellRect(i).contains(p) { return i }
        return nil
    }

    /// 关闭按钮：标题栏最右边
    func closeRect(_ i: Int) -> NSRect {
        let cell = cellRect(i).insetBy(dx: gap, dy: gap)
        let side = 18 * k
        if single { return .zero } // 单窗口模式不放关闭按钮（右键菜单里还能关）
        return NSRect(x: cell.maxX - inner - side, y: cell.minY + inner + (barH - side) / 2, width: side, height: side)
    }

    override func draw(_ dirtyRect: NSRect) {
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        // 窗口标题放不下时截中间：「jeecgboot-framewo…port-git2025」，同前缀的项目也分得清
        let midPara = NSMutableParagraphStyle(); midPara.lineBreakMode = .byTruncatingMiddle
        // 同一个应用有多个窗口时卡片上不重复写应用名（图标已经说明是哪个应用），标题占满整行
        var perApp: [pid_t: Int] = [:]
        for it in items { perApp[it.app.processIdentifier, default: 0] += 1 }
        let radius: CGFloat = Settings.roundedCorners ? 12 : 3
        // 有选中或指着的窗口时才压暗其他窗口；Dock 预览刚弹出时谁都没选，全部正常显示，不然整块发灰
        let anyActive = items.indices.contains(selected) || hovered != nil
        let dimOthers = anyActive ? Settings.unselectedOpacity : 1
        // 按面板实际主题直接定颜色（系统动态色在面板里有时解析错，深色下标题会看不见）
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let fg = dark ? NSColor.white : NSColor.black
        if let app = header {
            let side: CGFloat = 18 * u
            let ir = NSRect(x: pad + gap + inner, y: pad + (headerH - side) / 2 + 1 * u, width: side, height: side)
            app.icon?.draw(in: ir, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: fg]
            let name = (app.localizedName ?? "") as NSString
            let h = name.size(withAttributes: attrs).height
            name.draw(at: NSPoint(x: ir.maxX + 6, y: ir.midY - h / 2), withAttributes: attrs)
        }
        for (i, it) in items.enumerated() {
            let cell = cellRect(i).insetBy(dx: gap, dy: gap)
            let active = i == selected || i == hovered
            let alpha: CGFloat = active ? 1 : dimOthers
            if (i == selected || i == hovered) && !single {
                let bg = NSBezierPath(roundedRect: cell.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
                let strong = i == selected
                NSColor.controlAccentColor.withAlphaComponent(strong ? 0.22 : 0.10).setFill()
                bg.fill()
                NSColor.controlAccentColor.withAlphaComponent(strong ? 0.85 : 0.35).setStroke()
                bg.lineWidth = strong ? 2 : 1
                bg.stroke()
            }
            // 标题栏：应用图标 + 应用名 + 窗口标题
            let nameAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.boldSystemFont(ofSize: max(10.5, 12 * k)),
                .foregroundColor: fg.withAlphaComponent(0.92 * alpha), .paragraphStyle: para,
            ]
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: max(10, 11.5 * k)),
                .foregroundColor: fg.withAlphaComponent(0.6 * alpha), .paragraphStyle: midPara,
            ]
            let iconSide = header == nil && !single ? 18 * k : 0
            let iconRect = NSRect(x: cell.minX + inner, y: cell.minY + inner + (barH - 18 * k) / 2, width: iconSide, height: 18 * k)
            if header == nil && !single {
                it.app.icon?.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: alpha, respectFlipped: true, hints: nil)
            }
            let soleWindow = perApp[it.app.processIdentifier, default: 0] <= 1
            let name = single ? "" : header == nil && (soleWindow || it.title.isEmpty) ? (it.app.localizedName ?? "") : ""
            var title = single || it.title == name ? "" : it.title
            let status: String? = it.minimized ? tr("最小化", "Minimized", "最小化") : it.hidden ? tr("隐藏", "Hidden", "非表示") : nil
            let pillAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: max(9.5, 10.5 * k), weight: .medium),
                                                             .foregroundColor: single ? NSColor.white.withAlphaComponent(0.9) : fg.withAlphaComponent(0.6)]
            let pillW = status.map { ($0 as NSString).size(withAttributes: pillAttrs).width + 14 * k } ?? 0
            let reserve = max(it.ax != nil ? 24 * k : 0, status != nil ? pillW + 6 : 0)
            let textX = iconRect.maxX + (header == nil ? 6 : 1), textW = cell.maxX - inner - textX - reserve
            let nameW = name.isEmpty ? -6 : min((name as NSString).size(withAttributes: nameAttrs).width + 2, title.isEmpty ? textW : textW * 0.5)
            if header != nil && title.isEmpty { title = it.title }
            let textY = iconRect.minY + (18 * k - 16 * k) / 2
            (name as NSString).draw(with: NSRect(x: textX, y: textY, width: nameW, height: 18 * k),
                                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: nameAttrs)
            if !title.isEmpty {
                // 没写应用名时（Dock 预览、同应用多窗口）标题就是主文字，用正文颜色
                let attrs = !name.isEmpty ? titleAttrs : nameAttrs.merging([.font: NSFont.systemFont(ofSize: max(10.5, 12 * k), weight: .medium), .paragraphStyle: midPara]) { $1 }
                (title as NSString).draw(with: NSRect(x: textX + nameW + 6, y: textY + 1, width: textW - nameW - 6, height: 18 * k),
                                         options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
            }
            // 缩略图：保持窗口原始比例，放进预览框
            let thumbArea = NSRect(x: cell.minX + inner, y: cell.minY + inner + barH + 4 * u, width: thumb.width, height: thumb.height)
            let dim: CGFloat = (it.minimized || it.hidden) ? 0.55 * alpha : alpha
            if let img = Thumbnails.shared.cached(it.wid) {
                let s = img.size
                let f = min(thumbArea.width / s.width, thumbArea.height / s.height)
                let r = NSRect(x: thumbArea.midX - s.width * f / 2, y: thumbArea.midY - s.height * f / 2,
                               width: s.width * f, height: s.height * f)
                let cr = !Settings.roundedCorners ? 0 : single ? Self.singleRadius : 7 * k
                let path = NSBezierPath(roundedRect: r, xRadius: cr, yRadius: cr)
                NSGraphicsContext.saveGraphicsState()
                let sh = NSShadow()
                sh.shadowColor = NSColor.black.withAlphaComponent(0.28 * alpha)
                sh.shadowBlurRadius = 8 * k
                sh.shadowOffset = NSSize(width: 0, height: -2)
                sh.set()
                NSColor.windowBackgroundColor.setFill()
                path.fill()
                NSGraphicsContext.restoreGraphicsState()
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                img.draw(in: r, from: .zero, operation: .sourceOver, fraction: dim, respectFlipped: true, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
                if single && i == hovered {
                    // 鼠标指着时描一圈强调色，看得出能点
                    NSColor.controlAccentColor.setStroke()
                    path.lineWidth = 2
                } else {
                    fg.withAlphaComponent(0.12 * alpha).setStroke()
                    path.lineWidth = 1
                }
                path.stroke()
            } else if let icon = it.app.icon {
                let side = min(thumbArea.width, thumbArea.height) * 0.6
                let r = NSRect(x: thumbArea.midX - side / 2, y: thumbArea.midY - side / 2, width: side, height: side)
                icon.draw(in: r, from: .zero, operation: .sourceOver, fraction: dim, respectFlipped: true, hints: nil)
            }
            // 状态标签（最小化 / 隐藏）：没显示关闭按钮时放在标题栏右边
            if let status, single || !(active && it.ax != nil) {
                let ph = 18 * k
                let pr = single ? NSRect(x: thumbArea.minX + 6 * u, y: thumbArea.minY + 6 * u, width: pillW, height: ph)
                    : NSRect(x: cell.maxX - inner - pillW, y: cell.minY + inner + (barH - ph) / 2, width: pillW, height: ph)
                (single ? NSColor.black.withAlphaComponent(0.55) : fg.withAlphaComponent(0.1)).setFill()
                NSBezierPath(roundedRect: pr, xRadius: ph / 2, yRadius: ph / 2).fill()
                let ts = (status as NSString).size(withAttributes: pillAttrs)
                (status as NSString).draw(at: NSPoint(x: pr.midX - ts.width / 2, y: pr.midY - ts.height / 2), withAttributes: pillAttrs)
            }
            // 关闭按钮：选中或鼠标指着时显示，平时灰色，鼠标放上去变红
            if active && it.ax != nil && !single {
                let cr = closeRect(i)
                let hot = closeHovered && i == hovered
                (hot ? NSColor(red: 1, green: 0.37, blue: 0.34, alpha: 1) : fg.withAlphaComponent(0.14)).setFill()
                NSBezierPath(ovalIn: cr).fill()
                let x = NSBezierPath()
                let inset = cr.width * 0.33
                x.move(to: NSPoint(x: cr.minX + inset, y: cr.minY + inset)); x.line(to: NSPoint(x: cr.maxX - inset, y: cr.maxY - inset))
                x.move(to: NSPoint(x: cr.maxX - inset, y: cr.minY + inset)); x.line(to: NSPoint(x: cr.minX + inset, y: cr.maxY - inset))
                (hot ? NSColor.white : fg.withAlphaComponent(0.7)).setStroke()
                x.lineWidth = 1.6
                x.lineCapStyle = .round
                x.stroke()
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        hovered = index(at: p)
        closeHovered = single ? false : hovered.map { closeRect($0).insetBy(dx: -3, dy: -3).contains(p) } ?? false
    }
    override func mouseExited(with event: NSEvent) { hovered = nil; closeHovered = false }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard let i = index(at: p) else { return }
        if items[i].ax != nil && !single && closeRect(i).insetBy(dx: -4, dy: -4).contains(p) { onClose?(i) } else { onClick?(i) }
    }
    var onRightClick: ((Int, NSEvent) -> Void)?
    override func rightMouseDown(with event: NSEvent) {
        if let i = index(at: convert(event.locationInWindow, from: nil)) { onRightClick?(i, event) }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 深色毛玻璃浮动面板（切换面板和 Dock 预览共用）
@MainActor
func makeHUDPanel(_ view: NSView) -> NSPanel {
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)))
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.hidesOnDeactivate = false
    panel.acceptsMouseMovedEvents = true
    let effect = NSVisualEffectView()
    effect.material = .hudWindow
    effect.blendingMode = .behindWindow
    effect.state = .active
    effect.wantsLayer = true
    effect.layer?.cornerRadius = 18
    effect.layer?.masksToBounds = true
    effect.autoresizingMask = [.width, .height]
    let tint = NSView()  // 背景不透明度：毛玻璃上叠一层底色
    tint.wantsLayer = true
    tint.autoresizingMask = [.width, .height]
    effect.addSubview(tint)
    view.autoresizingMask = [.width, .height]
    effect.addSubview(view)
    panel.contentView = effect
    applyAppearance(panel)
    return panel
}

/// 按设置刷新面板外观（跟随系统 / 浅色 / 深色、背景不透明度、圆角、阴影）
@MainActor
func applyAppearance(_ panel: NSPanel, radius: CGFloat = 18) {
    switch Settings.appearanceMode {
    case 1: panel.appearance = NSAppearance(named: .aqua)
    case 2: panel.appearance = NSAppearance(named: .darkAqua)
    default: panel.appearance = nil
    }
    panel.hasShadow = Settings.panelShadow
    guard let effect = panel.contentView as? NSVisualEffectView else { return }
    let dark = panel.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    effect.material = dark ? .hudWindow : .popover
    effect.layer?.cornerRadius = Settings.roundedCorners ? radius : 6
    // 深色面板描一圈细亮边，边缘更清楚
    effect.layer?.borderWidth = dark ? 1 : 0
    effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
    if let tint = effect.subviews.first, tint !== effect.subviews.last {
        tint.frame = effect.bounds
        // 深色：底色用偏冷的炭黑，并且盖得更实（默认 0.45 时约 83%），不然浅色背景透上来会变成脏灰色
        let o = Settings.bgOpacity
        let color = dark ? NSColor(srgbRed: 0.105, green: 0.11, blue: 0.125, alpha: 1 - pow(1 - o, 3)) : NSColor.white.withAlphaComponent(o)
        tint.layer?.backgroundColor = color.cgColor
    }
}

/// 按关闭按钮关掉一个窗口
func pressClose(_ ax: AXUIElement) {
    var btn: CFTypeRef?
    if AXUIElementCopyAttributeValue(ax, kAXCloseButtonAttribute as CFString, &btn) == .success, let btn {
        AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString)
    }
}

/// 带闭包的菜单项
final class ActionItem: NSMenuItem {
    private var handler: () -> Void = {}
    convenience init(_ title: String, _ handler: @escaping () -> Void) {
        self.init(title: title, action: #selector(run), keyEquivalent: "")
        self.handler = handler
        target = self
    }
    @objc private func run() { handler() }
}

@MainActor
enum WindowActions {
    /// 窗口卡片的右键菜单（只留常用的）；done 在执行操作前调用，用来收起面板
    static func menu(for item: WindowItem, done: @escaping () -> Void) -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        let app = item.app
        if let ax = item.ax {
            if item.minimized {
                m.addItem(ActionItem(tr("取消最小化", "Unminimize", "最小化を解除")) { done(); WindowList.focus(item) })
            } else {
                m.addItem(ActionItem(tr("最小化", "Minimize", "最小化")) {
                    done(); AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                })
            }
        }
        if app.isHidden {
            m.addItem(ActionItem(tr("显示应用", "Show App", "アプリを表示")) { done(); app.unhide() })
        } else {
            m.addItem(ActionItem(tr("隐藏应用", "Hide App", "アプリを隠す")) { done(); app.hide() })
        }
        m.addItem(.separator())
        if let ax = item.ax {
            m.addItem(ActionItem(tr("关闭窗口", "Close Window", "ウインドウを閉じる")) { done(); pressClose(ax) })
        }
        m.addItem(ActionItem(tr("退出应用", "Quit App", "アプリを終了")) { done(); app.terminate() })
        return m
    }
}

@MainActor
final class Switcher {
    static let shared = Switcher()

    private(set) var active = false
    /// 右键菜单打开过：松开修饰键不再自动切换，直到选菜单、点卡片、按 Esc 或点面板外
    private(set) var sticky = false
    private var items: [WindowItem] = []
    private let view = SwitcherView()
    private lazy var panel = makeHUDPanel(view)

    private init() {
        view.onClose = { [weak self] i in self?.closeWindow(at: i) }
        view.onRightClick = { [weak self] i, event in
            guard let self, self.active, self.items.indices.contains(i) else { return }
            self.sticky = true
            tapEngagedReset()
            self.view.selected = i
            let menu = WindowActions.menu(for: self.items[i]) { [weak self] in self?.close() }
            NSMenu.popUpContextMenu(menu, with: event, for: self.view)
        }
        view.onClick = { [weak self] i in
            self?.view.selected = i
            self?.commit()
        }
    }

    /// 按下快捷键：收集窗口，默认选中第二个（上一个窗口）
    func open(backward: Bool, onlyFrontApp: Bool = false) {
        dlog("open")
        DockPreview.shared.hide()
        active = true
        items = WindowList.collect(onlyPid: onlyFrontApp ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil)
        guard !items.isEmpty else { active = false; return }
        view.items = items
        if items.count == 1 { view.selected = 0 }
        else { view.selected = backward ? items.count - 1 : 1 }
        Thumbnails.shared.load(items) { [weak self] in self?.view.needsDisplay = true }

        show() // 即时弹出，不做动画
    }

    private func show() {
        guard active else { return }
        applyAppearance(panel)
        relayout()
        panel.orderFrontRegardless()
    }

    private func relayout() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
        let vf = screen.visibleFrame
        let size = view.layoutFor(screen: vf)
        let frame = NSRect(x: vf.midX - size.width / 2, y: vf.midY - size.height / 2, width: size.width, height: size.height)
        panel.setFrame(frame, display: false)
        view.frame = NSRect(origin: .zero, size: size)
        view.needsDisplay = true
    }

    func move(_ delta: Int) {
        guard active, !items.isEmpty else { return }
        view.selected = (view.selected + delta + items.count) % items.count
    }

    func moveVertical(_ dir: Int) {
        guard active, !items.isEmpty else { return }
        let n = view.selected + dir * view.cols
        if n >= 0 && n < items.count { view.selected = n }
    }

    func commit() {
        guard active else { return }
        let target = items.indices.contains(view.selected) ? items[view.selected] : nil
        close()
        if let target { WindowList.focus(target) }
    }

    func cancel() { close() }

    /// 关掉选中的窗口，面板保持打开（鼠标点关闭按钮，或按 W）
    func closeWindow(at index: Int? = nil) {
        let i = index ?? view.selected
        guard active, items.indices.contains(i), let ax = items[i].ax else { return }
        pressClose(ax)
        items.remove(at: i)
        view.items = items
        view.hovered = nil
        if items.isEmpty { tapEngagedReset(); close(); return }
        view.selected = min(view.selected, items.count - 1)
        relayout()
    }

    /// 退出选中窗口所在的应用（按 Q）
    func quitApp() {
        guard active, items.indices.contains(view.selected) else { return }
        let app = items[view.selected].app
        app.terminate()
        items.removeAll { $0.app == app }
        view.items = items
        view.hovered = nil
        if items.isEmpty { tapEngagedReset(); close(); return }
        view.selected = min(view.selected, items.count - 1)
        relayout()
    }

    /// 面板保持打开时点到面板外面：关掉
    func clickOutside() {
        if sticky && active && !panel.frame.contains(NSEvent.mouseLocation) { close() }
    }

    private func close() {
        active = false
        sticky = false
        panel.orderOut(nil)
        items = []
        view.items = []
        Thumbnails.shared.scheduleRelease()
    }
}

// MARK: - Dock 悬停预览

@MainActor
final class DockPreview {
    static let shared = DockPreview()

    private var observer: AXObserver?
    private var dockPid: pid_t = 0
    private var dockList: AXUIElement?
    private let view = SwitcherView()
    private lazy var panel = makeHUDPanel(view)
    private var items: [WindowItem] = []
    private var shownApp: NSRunningApplication?
    private var shownIconRect: NSRect = .zero
    private var hoveredApp: NSRunningApplication?
    private var hoveredRect: NSRect = .zero
    private var watchTimer: Timer?
    private var pendingShow: DispatchWorkItem?
    private var swallowMouseUp = false
    /// 在 Dock 图标上右键（或按住 Control 点）弹出了 Dock 菜单：这个图标先不弹预览，移到别的图标或离开它再恢复
    private var suppressedApp: NSRunningApplication?
    private var suppressedRect: NSRect = .zero
    private var suppressTimer: Timer?
    private var hoveredItem: AXUIElement?

    func start() {
        view.selected = -1
        view.onClick = { [weak self] i in self?.focus(i) }
        view.onClose = { [weak self] i in self?.closeWindow(i) }
        view.onRightClick = { [weak self] i, event in
            guard let self, self.items.indices.contains(i) else { return }
            let menu = WindowActions.menu(for: self.items[i]) { [weak self] in self?.hide() }
            NSMenu.popUpContextMenu(menu, with: event, for: self.view)
        }
        ensureObserver()
        // Dock 重启（改设置、系统更新）后要重新挂上
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { n in
            guard (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == "com.apple.dock" else { return }
            // Dock 刚起来时列表还没建好，稍等再挂
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { MainActor.assumeIsolated { DockPreview.shared.ensureObserver() } }
        }
        // 上面的通知不一定来（实测 killall Dock 后收不到），Dock 刚起来时也可能还没建好列表、挂不上；
        // 定时看一眼 Dock 进程号，变了或者上次没挂上就重挂，不然 Dock 重启后预览就一直不弹
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            MainActor.assumeIsolated { DockPreview.shared.ensureObserver() }
        }
    }

    func ensureObserver() {
        guard (Settings.dockPreview || Settings.dockClickMinimize), AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        else { teardown(); return }
        if dock.processIdentifier == dockPid && observer != nil { return }
        teardown()
        let axDock = AXUIElementCreateApplication(dock.processIdentifier)
        guard let children: [AXUIElement] = axAttr(axDock, kAXChildrenAttribute),
              let list = children.first(where: { (axAttr($0, kAXRoleAttribute) as String?) == (kAXListRole as String) })
        else { return }
        var obs: AXObserver?
        guard AXObserverCreate(dock.processIdentifier, { _, _, _, _ in
            MainActor.assumeIsolated { DockPreview.shared.selectionChanged() }
        }, &obs) == .success, let obs else { return }
        AXObserverAddNotification(obs, list, kAXSelectedChildrenChangedNotification as CFString, nil)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
        dockPid = dock.processIdentifier
        dockList = list
        dlog("dock observer installed")
    }

    private func teardown() {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode) }
        observer = nil
        dockList = nil
        dockPid = 0
        hide()
    }

    /// 鼠标移到 Dock 上另一个图标（或离开 Dock）
    func selectionChanged() {
        pendingShow?.cancel()
        pendingShow = nil
        guard let list = dockList else { return }
        let sel: [AXUIElement] = axAttr(list, kAXSelectedChildrenAttribute) ?? []
        dlog("dock selection changed, count=\(sel.count)")
        guard let item = sel.first,
              (axAttr(item, kAXSubroleAttribute) as String?) == "AXApplicationDockItem",
              let url = (axAttr(item, kAXURLAttribute) as NSURL?) as URL?,
              let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleURL?.standardizedFileURL == url.standardizedFileURL })
        else {
            hoveredApp = nil
            hoveredRect = .zero
            if !suppressedRect.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation) { suppressedApp = nil }
            return // 不立刻关，交给定时检查：鼠标可能正移向预览面板
        }
        hoveredApp = app
        hoveredItem = item
        hoveredRect = iconRect(item)
        dlog("dock hover \(app.localizedName ?? "") rect=\(hoveredRect)")
        if let s = suppressedApp {
            if s == app { suppressedRect = hoveredRect; return } // 点完 Dock 图标位置可能会挪
            suppressedApp = nil
        }
        guard Settings.dockPreview, !Switcher.shared.active else { return }
        if app == shownApp && panel.isVisible { shownIconRect = hoveredRect; return }
        scheduleShow(app)
    }

    /// 鼠标要在图标上停稳才弹：只是路过（比如从 Dock 往上去点别的程序的按钮）不弹。
    /// 已经弹出预览时，鼠标往面板移动可能斜着扫过旁边的图标：要在新图标上停稳才换，扫过去的不换
    private func scheduleShow(_ app: NSRunningApplication) {
        let switching = panel.isVisible
        // 有了停稳判定，斜着往面板走时扫过旁边图标不会误换，所以切换不用再额外多等
        let delay = Settings.dockHoverDelay
        let gap = 0.05 // 停稳判定：最后这段时间里鼠标移动不超过 10 像素（约每秒 200 像素，手放着微微抖不算动）
        after(max(0, delay - gap)) { [weak self] in
            self?.confirmShow(app, switching: switching, from: NSEvent.mouseLocation, gap: gap)
        }
    }

    /// 到点时鼠标还在动就接着等，直到停下来（移到别的图标或离开 Dock 会取消）
    private func confirmShow(_ app: NSRunningApplication, switching: Bool, from p: NSPoint, gap: Double) {
        after(gap) { [weak self] in
            guard let self else { return }
            guard self.hoveredApp == app, self.suppressedApp != app else { self.pendingShow = nil; return }
            let m = NSEvent.mouseLocation
            if hypot(m.x - p.x, m.y - p.y) > 10 { self.confirmShow(app, switching: switching, from: m, gap: gap); return }
            self.pendingShow = nil
            // 鼠标离开图标时 Dock 也会再报一次原来的图标：已经不在图标上就不弹（位置重新取，Dock 放大时会变）
            if let item = self.hoveredItem { self.hoveredRect = self.iconRect(item) }
            if self.distance(m, self.hoveredRect) > 20 { return }
            if switching && !self.mouseRestsOnHoveredIcon() { return } // checkMouse 会在鼠标回到图标上时再排
            self.show(app, iconRect: self.hoveredRect)
        }
    }

    private func after(_ t: Double, _ f: @escaping () -> Void) {
        let work = DispatchWorkItem(block: f)
        pendingShow = work
        DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: work)
    }

    private func mouseRestsOnHoveredIcon() -> Bool {
        let m = NSEvent.mouseLocation
        return !panel.frame.insetBy(dx: -4, dy: -4).contains(m) && hoveredRect.insetBy(dx: -2, dy: -2).contains(m)
    }

    private func iconRect(_ el: AXUIElement) -> NSRect {
        var pv: CFTypeRef?, sv: CFTypeRef?
        var p = CGPoint.zero, sz = CGSize.zero
        if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pv) == .success, let pv { AXValueGetValue(pv as! AXValue, .cgPoint, &p) }
        if AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sv) == .success, let sv { AXValueGetValue(sv as! AXValue, .cgSize, &sz) }
        let h = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: p.x, y: h - p.y - sz.height, width: sz.width, height: sz.height)
    }

    private func show(_ app: NSRunningApplication, iconRect: NSRect) {
        items = WindowList.collect(onlyPid: app.processIdentifier)
        dlog("dock show \(app.localizedName ?? "") windows=\(items.count)")
        guard !items.isEmpty else { hide(); return } // 没有窗口的应用不弹
        // 只有一个窗口：没得选，主要是瞄一眼内容，按设置不弹或者用小卡片（不要顶部应用名那行，缩略图小一圈）
        let single = items.count == 1
        if single && Settings.dockSingleMode == 0 { dlog("dock skip single window"); hide(); return }
        let small = single && Settings.dockSingleMode == 1
        shownApp = app
        shownIconRect = iconRect
        view.header = small ? nil : app
        view.compact = small ? 0.75 : 1
        view.aspects = items.compactMap { windowAspect($0.wid) }
        view.items = items
        view.selected = -1
        view.hovered = nil
        Thumbnails.shared.load(items) { [weak self] in self?.view.needsDisplay = true }
        // 单窗口：外圆角 = 截图圆角 + 边宽，两圈圆角同心
        applyAppearance(panel, radius: small ? SwitcherView.singleRadius + SwitcherView.singlePad : 16)
        relayout()
        panel.orderFrontRegardless()
        dlog("dock panel frame=\(panel.frame) visible=\(panel.isVisible) screens=\(NSScreen.screens.map { $0.frame })")
        if watchTimer == nil {
            watchTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated { DockPreview.shared.checkMouse() }
            }
        }
    }

    /// 窗口的宽高比（不用截图权限，最小化的窗口也能取到）
    private func windowAspect(_ wid: CGWindowID) -> CGFloat? {
        // 按窗口号直接查：CGWindowListCopyWindowInfo(.optionIncludingWindow) 查不到最小化和藏起来的窗口
        var id = UnsafeRawPointer(bitPattern: UInt(wid))
        guard wid != 0, let ids = CFArrayCreate(nil, &id, 1, nil),
              let info = (CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]])?.first,
              let b = info[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.width > 1, r.height > 1
        else { return nil }
        return r.width / r.height
    }

    private func relayout() {
        let center = NSPoint(x: shownIconRect.midX, y: shownIconRect.midY)
        let screen = NSScreen.screens.first { NSMouseInRect(center, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
        let size = view.layoutFor(screen: screen.visibleFrame)
        let f = screen.frame
        var o = NSPoint.zero
        switch UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation") ?? "bottom" {
        case "left": o = NSPoint(x: shownIconRect.maxX + 6, y: shownIconRect.midY - size.height / 2)
        case "right": o = NSPoint(x: shownIconRect.minX - 6 - size.width, y: shownIconRect.midY - size.height / 2)
        default: o = NSPoint(x: shownIconRect.midX - size.width / 2, y: shownIconRect.maxY + 6)
        }
        o.x = max(f.minX + 8, min(o.x, f.maxX - 8 - size.width))
        o.y = max(f.minY + 8, min(o.y, f.maxY - 8 - size.height))
        panel.setFrame(NSRect(origin: o, size: size), display: false)
        view.frame = NSRect(origin: .zero, size: size)
        view.needsDisplay = true
    }

    /// 鼠标离开图标和预览面板就关掉
    private func checkMouse() {
        guard panel.isVisible else { return }
        let m = NSEvent.mouseLocation
        if panel.frame.insetBy(dx: -4, dy: -4).contains(m) { leftAt = nil; return }
        if let h = hoveredApp, h != shownApp, mouseRestsOnHoveredIcon() {
            // 停在别的图标上：之前扫过时没换，鼠标回来停住了就补排一次
            if pendingShow == nil && suppressedApp != h && Settings.dockPreview && !Switcher.shared.active { scheduleShow(h) }
            return
        }
        let prev = lastMouse
        lastMouse = m
        if shownIconRect.insetBy(dx: -2, dy: -2).contains(m) { leftAt = nil; return }
        // 在面板下面这段 Dock 上、而且还在移动：是在斜着往面板远处的窗口走，不关；
        // 停下来了（比如停在文件夹、分隔线上）就按出界算，免得面板一直不关
        let moving = hypot(m.x - prev.x, m.y - prev.y) > 1.5
        if corridor().contains(m) && moving { leftAt = nil; return }
        // 已经走远了：是去点别的东西，马上关，别挡着
        if [panel.frame, shownIconRect, corridor()].allSatisfy({ distance(m, $0) > 30 }) { hide(); return }
        // 刚出界一点点给 0.2 秒宽限：斜着走可能短暂擦出边界
        if pendingShow == nil, let t = leftAt {
            if Date().timeIntervalSince(t) >= 0.2 { hide() }
        } else if leftAt == nil {
            leftAt = Date()
        }
    }
    /// 点到矩形的距离，在里面是 0
    private func distance(_ p: NSPoint, _ r: NSRect) -> CGFloat {
        hypot(max(r.minX - p.x, 0, p.x - r.maxX), max(r.minY - p.y, 0, p.y - r.maxY))
    }

    private var leftAt: Date?
    private var lastMouse = NSPoint.zero

    /// 图标和面板之间整条 Dock：面板比图标宽时，鼠标沿着 Dock 斜着走到面板远处的窗口也不关
    private func corridor() -> NSRect {
        let p = panel.frame, i = shownIconRect
        switch UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation") ?? "bottom" {
        case "left": return NSRect(x: i.minX, y: min(p.minY, i.minY), width: max(0, p.minX - i.minX), height: max(p.maxY, i.maxY) - min(p.minY, i.minY))
        case "right": return NSRect(x: p.maxX, y: min(p.minY, i.minY), width: max(0, i.maxX - p.maxX), height: max(p.maxY, i.maxY) - min(p.minY, i.minY))
        default: return NSRect(x: min(p.minX, i.minX), y: i.minY, width: max(p.maxX, i.maxX) - min(p.minX, i.minX), height: max(0, p.minY - i.minY))
        }
    }

    func hide() {
        if panel.isVisible { dlog("dock hide, mouse=\(NSEvent.mouseLocation) icon=\(shownIconRect) hovered=\(hoveredApp?.localizedName ?? "-")") }
        pendingShow?.cancel()
        pendingShow = nil
        watchTimer?.invalidate()
        watchTimer = nil
        let wasShowing = panel.isVisible
        leftAt = nil
        panel.orderOut(nil)
        items = []
        view.items = []
        shownApp = nil
        if wasShowing { Thumbnails.shared.scheduleRelease() }
    }
    var isShowing: Bool { panel.isVisible }

    private func focus(_ i: Int) {
        guard items.indices.contains(i) else { return }
        let it = items[i]
        hide()
        WindowList.focus(it)
    }

    private func closeWindow(_ i: Int) {
        guard items.indices.contains(i), let ax = items[i].ax else { return }
        pressClose(ax)
        items.remove(at: i)
        if items.isEmpty { hide(); return }
        view.items = items
        view.hovered = nil
        relayout()
    }

    /// 点击当前应用的 Dock 图标：最小化它的窗口（窗口都已最小化时交给 Dock 正常恢复）
    func handleDockClick() -> Bool {
        guard Settings.dockClickMinimize, let app = hoveredApp,
              hoveredRect.contains(NSEvent.mouseLocation),
              app == NSWorkspace.shared.frontmostApplication else { return false }
        let wins = WindowList.collect(onlyPid: app.processIdentifier).filter { !$0.minimized && !$0.hidden && !$0.otherSpace && $0.ax != nil }
        guard !wins.isEmpty else { return false }
        for w in wins { AXUIElementSetAttributeValue(w.ax!, kAXMinimizedAttribute as CFString, kCFBooleanTrue) }
        hide()
        swallowMouseUp = true
        return true
    }

    /// 在 Dock 图标上右键（或 Control+点击）：Dock 要弹菜单，预览收起来，别挡着菜单
    func handleDockRightClick() { dismissForIconClick() }

    /// 在 Dock 图标上点了一下：收起预览，鼠标离开这个图标之前不再弹
    func dismissForIconClick() {
        let m = NSEvent.mouseLocation
        guard let app = hoveredApp, hoveredRect.insetBy(dx: -2, dy: -2).contains(m) else { return }
        dlog("dock icon click \(app.localizedName ?? "")")
        suppressedApp = app
        suppressedRect = hoveredRect
        hide()
        // Dock 不一定通知鼠标离开了图标，自己盯着：离开后恢复，下次停上来照常弹
        suppressTimer?.invalidate()
        suppressTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated { DockPreview.shared.checkSuppressed() }
        }
    }

    private func checkSuppressed() {
        if suppressedApp != nil && distance(NSEvent.mouseLocation, suppressedRect) <= 20 { return }
        suppressedApp = nil
        suppressTimer?.invalidate()
        suppressTimer = nil
    }

    func consumeMouseUp() -> Bool {
        if swallowMouseUp { swallowMouseUp = false; return true }
        return false
    }
}

// MARK: - 设置窗口

enum SettingsPage: Int, CaseIterable {
    case shortcuts, previews, appearance, dock, excluded, general
    var title: String {
        switch self {
        case .shortcuts: return tr("快捷键", "Shortcuts", "ショートカット")
        case .previews: return tr("预览", "Previews", "プレビュー")
        case .appearance: return tr("外观", "Appearance", "外観")
        case .dock: return "Dock"
        case .excluded: return tr("排除", "Excluded", "除外")
        case .general: return tr("通用", "General", "一般")
        }
    }
    var icon: String {
        switch self {
        case .shortcuts: return "command"
        case .previews: return "rectangle.on.rectangle"
        case .appearance: return "paintbrush"
        case .dock: return "dock.rectangle"
        case .excluded: return "nosign"
        case .general: return "gearshape"
        }
    }
    var height: CGFloat {
        switch self {
        case .shortcuts: return 296
        case .previews: return 300
        case .appearance: return 380
        case .dock: return 170
        case .excluded: return 300
        case .general: return 330
        }
    }
}

struct SettingsView: View {
    let page: SettingsPage
    @AppStorage("hkControl") private var hkControl = true
    @AppStorage("hkOption") private var hkOption = true
    @AppStorage("hkCommand") private var hkCommand = false
    @AppStorage("appWindowsKey") private var appWindowsKey = true
    @AppStorage("previewWidth") private var previewWidth = 250.0
    @AppStorage("previewHeight") private var previewHeight = 156.0
    @AppStorage("lockAspect") private var lockAspect = true
    @AppStorage("appearanceMode") private var appearanceMode = 2
    @AppStorage("bgOpacity") private var bgOpacity = 0.45
    @AppStorage("spacing") private var spacing = 0.7
    @AppStorage("unselectedOpacity") private var unselectedOpacity = 0.75
    @AppStorage("roundedCorners") private var roundedCorners = true
    @AppStorage("panelShadow") private var panelShadow = false
    @AppStorage("showMenuBarIcon") private var showMenuBarIcon = true
    @AppStorage("minimizedLast") private var minimizedLast = true
    @AppStorage("dockPreview") private var dockPreview = true
    @AppStorage("dockClickMinimize") private var dockClickMinimize = true
    @AppStorage("dockHoverDelay") private var dockHoverDelay = 0.1
    @AppStorage("dockSingleMode") private var dockSingleMode = 1
    @AppStorage("excludedApps") private var excludedApps = ""
    @State private var loginOn = SMAppService.mainApp.status == .enabled
    @State private var axOn = AXIsProcessTrusted()
    @State private var scOn = CGPreflightScreenCaptureAccess()
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private var excludedList: [String] { excludedApps.split(separator: "\n").map(String.init) }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, step: Double, format: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Slider(value: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = ($0 / step).rounded() * step }), in: range)
                .frame(width: 200)
            Text(String(format: format, value.wrappedValue)).monospacedDigit().foregroundStyle(.secondary).frame(width: 56, alignment: .trailing)
        }
    }

    private func caption(_ t: String) -> some View { Text(t).font(.caption).foregroundStyle(.secondary) }

    private func toggle(_ title: String, _ note: String? = nil, _ on: Binding<Bool>) -> some View {
        Toggle(isOn: on) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let note { caption(note) }
            }
        }
    }

    var body: some View {
        Form {
            switch page {
            case .shortcuts:
            Section(tr("快捷键", "Shortcuts", "ショートカット")) {
                toggle("Ctrl + Tab", nil, $hkControl)
                toggle("Option + Tab", nil, $hkOption)
                toggle("Cmd + Tab", tr("会替换系统自带的应用切换", "Replaces the built-in app switcher", "標準のアプリ切り替えを置き換えます"), $hkCommand)
                toggle(tr("只看当前应用的窗口", "Current app's windows only", "現在のアプリのウインドウのみ"),
                       tr("把 Tab 换成 ` 键，例如 Ctrl + `", "Use ` instead of Tab, e.g. Ctrl + `", "Tab の代わりに ` キー（例：Ctrl + `）"), $appWindowsKey)
                caption(tr("按住修饰键连按 Tab 选择，松开切换；加 Shift 反向；Esc 取消；W 关闭窗口；Q 退出应用",
                           "Hold the modifier and press Tab to pick, release to switch. Shift reverses, Esc cancels, W closes the window, Q quits the app.",
                           "修飾キーを押したまま Tab で選択、離すと切り替え。Shift で逆順、Esc で取消、W でウインドウを閉じる、Q でアプリ終了"))
            }
            case .previews:
            Section {
                toggle(tr("锁定宽高比（16:10）", "Lock aspect ratio (16:10)", "縦横比を固定（16:10）"), nil, $lockAspect)
                slider(tr("预览宽度", "Preview width", "プレビュー幅"), Binding(get: { previewWidth }, set: { v in
                    previewWidth = v
                    if lockAspect { previewHeight = (v / 1.6).rounded() }
                }), 120...520, step: 1, format: "%.0f px")
                slider(tr("预览高度", "Preview height", "プレビュー高さ"), Binding(get: { previewHeight }, set: { v in
                    previewHeight = v
                    if lockAspect { previewWidth = (v * 1.6).rounded() }
                }), 75...325, step: 1, format: "%.0f px")
                toggle(tr("最小化和隐藏的窗口排到最后", "Put minimized and hidden windows last", "最小化・非表示のウインドウを最後に表示"), nil, $minimizedLast)
            } header: {
                Text(tr("预览窗口", "Previews", "プレビュー"))
            } footer: {
                caption(tr("切换面板和 Dock 预览共用。窗口画面会按原始比例缩放进这个大小；窗口太多放不下时自动缩小。",
                           "Used by both the switcher and Dock previews. Window images keep their aspect ratio; previews shrink automatically when there are too many.",
                           "スイッチャーと Dock プレビュー共通。ウインドウ画像は元の比率で収まり、多すぎる場合は自動で縮小します。"))
            }
            case .appearance:
            Section(tr("外观", "Appearance", "外観")) {
                Picker(tr("外观样式", "Theme", "テーマ"), selection: $appearanceMode) {
                    Text(tr("跟随系统", "System", "システム")).tag(0)
                    Text(tr("浅色", "Light", "ライト")).tag(1)
                    Text(tr("深色", "Dark", "ダーク")).tag(2)
                }
                slider(tr("背景不透明度", "Background opacity", "背景の不透明度"), $bgOpacity, 0...0.9, step: 0.05, format: "%.2f")
                slider(tr("间距缩放", "Spacing", "間隔"), $spacing, 0.4...1.5, step: 0.05, format: "%.2f×")
                slider(tr("未选中窗口不透明度", "Unselected opacity", "非選択の不透明度"), $unselectedOpacity, 0.3...1, step: 0.05, format: "%.2f")
                toggle(tr("圆角", "Rounded corners", "角丸"), nil, $roundedCorners)
                toggle(tr("面板阴影", "Panel shadow", "パネルの影"), tr("浅色背景上更容易看清面板边缘", "Makes the panel edge visible on light backgrounds", "明るい背景でパネルの縁が見やすくなります"), $panelShadow)
            }
            case .dock:
            Section("Dock") {
                toggle(tr("鼠标停在 Dock 图标上时显示窗口预览", "Show window previews when hovering Dock icons", "Dock アイコンにマウスを置くとプレビューを表示"), nil, $dockPreview)
                if dockPreview {
                    Picker(tr("只有一个窗口时", "Apps with one window", "ウインドウが 1 つだけのとき"), selection: $dockSingleMode) {
                        Text(tr("不弹", "Don't show", "表示しない")).tag(0)
                        Text(tr("小卡片", "Small card", "小さいカード")).tag(1)
                        Text(tr("正常大小", "Normal size", "通常サイズ")).tag(2)
                    }
                    slider(tr("悬停多久才弹出", "Hover delay", "表示までの時間"), $dockHoverDelay, 0.1...1, step: 0.05, format: tr("%.2f 秒", "%.2f s", "%.2f 秒"))
                    caption(tr("鼠标要在图标上停稳才弹，只是从 Dock 上划过不会弹", "Previews appear only when the mouse rests on an icon, not when it just passes over the Dock", "マウスがアイコン上で止まったときだけ表示し、Dock を通り過ぎただけでは表示しません"))
                }
                toggle(tr("点击当前应用的 Dock 图标时最小化它的窗口", "Click the active app's Dock icon to minimize its windows", "使用中のアプリの Dock アイコンをクリックで最小化"), nil, $dockClickMinimize)
            }
            case .excluded:
            Section {
                ForEach(excludedList, id: \.self) { bid in
                    HStack {
                        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 18, height: 18)
                            Text(FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
                        } else {
                            Text(bid)
                        }
                        Spacer()
                        Button(tr("移除", "Remove", "削除")) {
                            excludedApps = excludedList.filter { $0 != bid }.joined(separator: "\n")
                        }
                    }
                }
                Button(tr("添加应用…", "Add App…", "アプリを追加…")) { pickApp() }
            } header: {
                Text(tr("排除的应用", "Excluded apps", "除外するアプリ"))
            } footer: {
                caption(tr("这些应用的窗口不出现在切换面板和 Dock 预览里", "Windows of these apps won't appear in the switcher or Dock previews", "これらのアプリのウインドウはスイッチャーと Dock プレビューに表示されません"))
            }
            case .general:
            Section(tr("通用", "General", "一般")) {
                toggle(tr("显示菜单栏图标", "Show menu bar icon", "メニューバーにアイコンを表示"),
                       tr("关掉后，在「应用程序」里再打开一次 100tab 就会显示设置", "When hidden, open 100tab again from Applications to show Settings", "非表示時は「アプリケーション」から 100tab を再度開くと設定が表示されます"), $showMenuBarIcon)
                Toggle(tr("开机自动启动", "Launch at login", "ログイン時に起動"), isOn: Binding(get: { loginOn }, set: { v in
                    if v { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
                    loginOn = SMAppService.mainApp.status == .enabled
                }))
                HStack {
                    Text(axOn ? tr("辅助功能：已开启", "Accessibility: On", "アクセシビリティ：オン")
                              : tr("辅助功能：未开启（必须开启）", "Accessibility: Off (required)", "アクセシビリティ：オフ（必須）"))
                    Spacer()
                    if !axOn { Button(tr("去开启", "Open Settings", "設定を開く")) { openPrivacy("Privacy_Accessibility") } }
                }
                HStack {
                    Text(scOn ? tr("屏幕录制：已开启", "Screen Recording: On", "画面収録：オン")
                              : tr("屏幕录制：未开启（开了才有缩略图）", "Screen Recording: Off (needed for thumbnails)", "画面収録：オフ（サムネイルに必要）"))
                    Spacer()
                    if !scOn { Button(tr("去开启", "Open Settings", "設定を開く")) { CGRequestScreenCaptureAccess(); openPrivacy("Privacy_ScreenCapture") } }
                }
            }
            Section {
                HStack {
                    Text("100tab").bold()
                    Text("百切  \(appVersion)").foregroundStyle(.secondary)
                    Spacer()
                    Button(tr("反馈问题…", "Send Feedback…", "フィードバック…")) { P2AFeedback.open(app: "100tab", version: appVersion, lang: uiLang) }
                }
            }
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: page.height)
        .onReceive(tick) { _ in
            axOn = AXIsProcessTrusted()
            scOn = CGPreflightScreenCaptureAccess()
        }
    }

    private func pickApp() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.application]
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        p.allowsMultipleSelection = true
        guard p.runModal() == .OK else { return }
        var list = excludedList
        for url in p.urls {
            if let bid = Bundle(url: url)?.bundleIdentifier, !list.contains(bid) { list.append(bid) }
        }
        excludedApps = list.joined(separator: "\n")
    }
}

func openPrivacy(_ anchor: String) {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!)
}

@MainActor
enum SettingsWindow {
    private static var window: NSWindow?
    static func show() {
        if window == nil {
            let tabs = NSTabViewController()
            tabs.tabStyle = .toolbar
            tabs.canPropagateSelectedChildViewControllerTitle = false
            for page in SettingsPage.allCases {
                let hc = NSHostingController(rootView: SettingsView(page: page))
                hc.sizingOptions = .preferredContentSize
                let item = NSTabViewItem(viewController: hc)
                item.label = page.title
                item.image = NSImage(systemSymbolName: page.icon, accessibilityDescription: page.title)
                tabs.addTabViewItem(item)
            }
            let w = NSWindow(contentViewController: tabs)
            w.title = "100tab 百切"
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.toolbarStyle = .preference
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

// MARK: - 全局按键（底层事件监听，抢在前台软件之前拿到快捷键）

private var eventTap: CFMachPort?
var tapEngaged = false
var sessionFlag: CGEventFlags = .maskControl // 本轮是按哪个修饰键开始的，松开它就切换 // 本轮切换是否由我们接管（同步记录，避免排队的按键乱序）

private enum Key {
    static let w: Int64 = 13, q: Int64 = 12, grave: Int64 = 50
    static let tab: Int64 = 48, esc: Int64 = 53, ret: Int64 = 36, enter: Int64 = 76
    static let left: Int64 = 123, right: Int64 = 124, down: Int64 = 125, up: Int64 = 126
}

func tapEngagedReset() { tapEngaged = false }

private func handleEvent(_ type: CGEventType, _ event: CGEvent) -> Bool {
    let flags = event.flags
    let code = event.getIntegerValueField(.keyboardEventKeycode)
    let others: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
    // 当前按着的是哪个快捷键的修饰键（只按了这一个修饰键）
    let pressed = Settings.modifiers.first { flags.contains($0.flag) && flags.intersection(others).subtracting($0.flag).isEmpty }

    switch type {
    case .leftMouseDown:
        return MainActor.assumeIsolated {
            Switcher.shared.clickOutside()
            if flags.contains(.maskControl) { DockPreview.shared.handleDockRightClick(); return false }
            if DockPreview.shared.handleDockClick() { return true }
            DockPreview.shared.dismissForIconClick() // 点图标就是要用这个程序了，预览收起来，别挡着它的窗口
            return false
        }
    case .rightMouseDown:
        MainActor.assumeIsolated { DockPreview.shared.handleDockRightClick() }
        return false
    case .leftMouseUp:
        return MainActor.assumeIsolated { DockPreview.shared.consumeMouseUp() }
    case .keyDown:
        let isGrave = code == Key.grave && Settings.appWindowsKey
        if code == Key.tab || isGrave, let pressed, !tapEngaged || flags.contains(sessionFlag) {
            let back = flags.contains(.maskShift)
            if !tapEngaged {
                tapEngaged = true
                sessionFlag = pressed.flag
                DispatchQueue.main.async { Switcher.shared.open(backward: back, onlyFrontApp: isGrave) }
            } else {
                DispatchQueue.main.async { Switcher.shared.move(back ? -1 : 1) }
            }
            return true
        }
        if !tapEngaged && code == Key.esc && MainActor.assumeIsolated({ Switcher.shared.sticky }) {
            DispatchQueue.main.async { Switcher.shared.cancel() }
            return true
        }
        guard tapEngaged else { return false }
        switch code {
        case Key.esc: tapEngaged = false; DispatchQueue.main.async { Switcher.shared.cancel() }
        case Key.left: DispatchQueue.main.async { Switcher.shared.move(-1) }
        case Key.right: DispatchQueue.main.async { Switcher.shared.move(1) }
        case Key.up: DispatchQueue.main.async { Switcher.shared.moveVertical(-1) }
        case Key.down: DispatchQueue.main.async { Switcher.shared.moveVertical(1) }
        case Key.w: DispatchQueue.main.async { Switcher.shared.closeWindow() }
        case Key.q: DispatchQueue.main.async { Switcher.shared.quitApp() }
        case Key.ret, Key.enter: tapEngaged = false; DispatchQueue.main.async { Switcher.shared.commit() }
        default: break
        }
        return true // 面板打开期间其他按键都吞掉，避免误触前台软件
    case .keyUp:
        return tapEngaged || ((code == Key.tab || (code == Key.grave && Settings.appWindowsKey)) && pressed != nil)
    case .flagsChanged:
        if tapEngaged && !flags.contains(sessionFlag) {
            tapEngaged = false
            DispatchQueue.main.async { Switcher.shared.commit() }
        }
        return false
    default:
        return false
    }
}

private let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    return handleEvent(type, event) ? nil : Unmanaged.passUnretained(event)
}

func installEventTap() -> Bool {
    if eventTap != nil { return true }
    let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        | (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue) | (1 << CGEventType.rightMouseDown.rawValue)
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                      eventsOfInterest: CGEventMask(mask), callback: tapCallback, userInfo: nil) else { dlog("tapCreate failed"); return false }
    let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    eventTap = tap
    dlog("event tap installed")
    return true
}

// MARK: - 系统全局快捷键（安全输入开着时，底层按键监听收不到 Tab，这条路照样能用）

private var hotKeyRefs: [EventHotKeyRef] = []
private var hotKeyHandlerInstalled = false

func registerSystemHotKeys() {
    for r in hotKeyRefs { UnregisterEventHotKey(r) }
    hotKeyRefs = []
    if !hotKeyHandlerInstalled {
        hotKeyHandlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let back = hk.id % 2 == 0
            dlog("system hotkey \(hk.id)")
            if !tapEngaged {
                tapEngaged = true
                sessionFlag = [1, 2, 5, 6].contains(hk.id) ? .maskControl : .maskAlternate
                let onlyApp = hk.id >= 5
                DispatchQueue.main.async { Switcher.shared.open(backward: back, onlyFrontApp: onlyApp) }
            } else {
                DispatchQueue.main.async { Switcher.shared.move(back ? -1 : 1) }
            }
            return noErr
        }, 1, &spec, nil, nil)
    }
    var combos: [(UInt32, UInt32, Int)] = []
    let ctrl = UInt32(controlKey), opt = UInt32(optionKey), shift = UInt32(shiftKey)
    if Settings.modifiers.contains(.control) { combos += [(1, ctrl, kVK_Tab), (2, ctrl | shift, kVK_Tab)] }
    if Settings.modifiers.contains(.option) { combos += [(3, opt, kVK_Tab), (4, opt | shift, kVK_Tab)] }
    if Settings.appWindowsKey {
        if Settings.modifiers.contains(.control) { combos += [(5, ctrl, kVK_ANSI_Grave), (6, ctrl | shift, kVK_ANSI_Grave)] }
        if Settings.modifiers.contains(.option) { combos += [(7, opt, kVK_ANSI_Grave), (8, opt | shift, kVK_ANSI_Grave)] }
    }
    // Cmd+Tab 归系统所有，只能靠底层监听
    for (id, mods, key) in combos {
        var ref: EventHotKeyRef?
        let hid = EventHotKeyID(signature: OSType(0x31305442), id: id) // '10TB'
        if RegisterEventHotKey(UInt32(key), mods, hid, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
            hotKeyRefs.append(ref)
        } else { dlog("RegisterEventHotKey failed id=\(id)") }
    }
}

// MARK: - 应用

/// 菜单栏图标：后面一个窗口轮廓，前面一个实心窗口，中间镂空写「100」
func menuBarIcon() -> NSImage {
    let img = NSImage(size: NSSize(width: 25, height: 16), flipped: false) { _ in
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
        NSColor.black.set()
        // 后面的窗口（右上，只画露出来的边）
        let back = NSBezierPath(roundedRect: NSRect(x: 8.5, y: 4.5, width: 15.5, height: 10.5), xRadius: 2.5, yRadius: 2.5)
        back.lineWidth = 1.6
        back.stroke()
        // 前面的窗口：先清掉和后面窗口重叠的部分，再填实
        let frontRect = NSRect(x: 1, y: 1, width: 19.5, height: 11)
        ctx.setBlendMode(.clear)
        NSBezierPath(roundedRect: frontRect.insetBy(dx: -1.2, dy: -1.2), xRadius: 3.5, yRadius: 3.5).fill()
        ctx.setBlendMode(.normal)
        NSBezierPath(roundedRect: frontRect, xRadius: 2.5, yRadius: 2.5).fill()
        // 镂空的「100」
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 5.8, weight: .heavy), .foregroundColor: NSColor.black]
        let t = "100" as NSString
        let ts = t.size(withAttributes: attrs)
        ctx.setBlendMode(.destinationOut)
        t.draw(at: NSPoint(x: frontRect.midX - ts.width / 2, y: frontRect.midY - ts.height / 2 + 0.3), withAttributes: attrs)
        ctx.setBlendMode(.normal)
        return true
    }
    img.isTemplate = true
    return img
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var permTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let b = statusItem.button {
            b.image = menuBarIcon()
            b.image?.isTemplate = true
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        statusItem.isVisible = Settings.showMenuBarIcon

        _ = Switcher.shared
        registerSystemHotKeys()
        DockPreview.shared.start()
        // 设置改了：重新注册快捷键、开关 Dock 预览
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                registerSystemHotKeys()
                DockPreview.shared.ensureObserver()
                if self.statusItem.isVisible != Settings.showMenuBarIcon { self.statusItem.isVisible = Settings.showMenuBarIcon }
            }
        }
        if !UserDefaults.standard.bool(forKey: "launchedBefore") {
            UserDefaults.standard.set(true, forKey: "launchedBefore")
            SettingsWindow.show()
        }
        dlog("launch trusted=\(AXIsProcessTrusted())")
        let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        if !trusted || !installEventTap() {
            showAccessibilityGuide()
            permTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    if AXIsProcessTrusted() && installEventTap() {
                        self?.permTimer?.invalidate()
                        self?.permTimer = nil
                        self?.askScreenRecordingOnce()
                        DockPreview.shared.ensureObserver()
                    }
                }
            }
        } else {
            askScreenRecordingOnce()
        }
    }

    private func showAccessibilityGuide() {
        NSApp.activate()
        let a = NSAlert()
        a.messageText = tr("100tab 百切需要「辅助功能」权限", "100tab needs Accessibility permission", "100tab にはアクセシビリティ権限が必要です")
        a.informativeText = tr(
            "用来接收 \(Settings.label) 快捷键、切换窗口。\n请在「系统设置 › 隐私与安全性 › 辅助功能」里打开 100tab，打开后马上生效，不用重启。",
            "It is used to receive the \(Settings.label) shortcut and switch windows.\nTurn on 100tab in System Settings › Privacy & Security › Accessibility. It takes effect immediately.",
            "\(Settings.label) ショートカットの受信とウインドウ切り替えに使います。\n「システム設定 › プライバシーとセキュリティ › アクセシビリティ」で 100tab をオンにしてください。")
        a.addButton(withTitle: tr("打开系统设置", "Open System Settings", "システム設定を開く"))
        a.addButton(withTitle: tr("稍后", "Later", "後で"))
        if a.runModal() == .alertFirstButtonReturn { openPrivacy("Privacy_Accessibility") }
    }

    private func askScreenRecordingOnce() {
        guard !CGPreflightScreenCaptureAccess(), !UserDefaults.standard.bool(forKey: "askedScreen") else { return }
        UserDefaults.standard.set(true, forKey: "askedScreen")
        CGRequestScreenCaptureAccess() // 没有这个权限也能用，只是没有窗口缩略图
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindow.show() // 再次打开 App（双击图标）时显示设置
        return true
    }

    // 每次打开菜单时重建，权限状态等保持最新
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let head = NSMenuItem(title: "100tab 百切  \(appVersion)", action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        menu.addItem(.separator())

        let st = NSMenuItem(title: tr("设置…", "Settings…", "設定…"), action: #selector(openSettings), keyEquivalent: ",")
        st.target = self
        menu.addItem(st)
        menu.addItem(.separator())

        let ax = AXIsProcessTrusted()
        let axItem = NSMenuItem(title: ax ? tr("辅助功能：已开启", "Accessibility: On", "アクセシビリティ：オン")
                                          : tr("辅助功能：未开启（点这里去开）", "Accessibility: Off (click to enable)", "アクセシビリティ：オフ（クリックして設定）"),
                                action: #selector(openAX), keyEquivalent: "")
        axItem.target = self
        menu.addItem(axItem)
        let sc = CGPreflightScreenCaptureAccess()
        let scItem = NSMenuItem(title: sc ? tr("屏幕录制：已开启（显示缩略图）", "Screen Recording: On (thumbnails)", "画面収録：オン（サムネイル）")
                                          : tr("屏幕录制：未开启（开了才有缩略图）", "Screen Recording: Off (needed for thumbnails)", "画面収録：オフ（サムネイルに必要）"),
                                action: #selector(openScreen), keyEquivalent: "")
        scItem.target = self
        menu.addItem(scItem)
        menu.addItem(.separator())

        let fb = NSMenuItem(title: tr("反馈问题…", "Send Feedback…", "フィードバックを送る…"), action: #selector(sendFeedback), keyEquivalent: "")
        fb.target = self
        menu.addItem(fb)
        let quit = NSMenuItem(title: tr("退出 100tab 百切", "Quit 100tab", "100tab を終了"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    @objc private func openSettings() { SettingsWindow.show() }
    @objc private func openAX() { openPrivacy("Privacy_Accessibility") }
    @objc private func openScreen() {
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        openPrivacy("Privacy_ScreenCapture")
    }
    @objc private func sendFeedback() { P2AFeedback.open(app: "100tab", version: appVersion, lang: uiLang) }
}

// MARK: - 官网截图
// TAB100_DEMO=<spec.json> 100tab：按 spec 里的演示数据画切换面板和 Dock 预览存成 PNG，不读取真实窗口
// spec: {"out": 目录, "switcher": [条目], "dock": {"bundle": id, "items": [条目]}}
// 条目: {"bundle": 运行中应用的 bundle id, "title": 标题, "thumb": 图片路径, "min": bool, "hidden": bool}
@MainActor func renderDemoShots(_ specPath: String) {
    guard let data = FileManager.default.contents(atPath: specPath),
          let spec = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let out = spec["out"] as? String else { print("spec 读不到"); exit(1) }
    let running = NSWorkspace.shared.runningApplications
    func app(_ id: String) -> NSRunningApplication { running.first { $0.bundleIdentifier == id } ?? .current }
    var wid: CGWindowID = 0
    func items(_ arr: [[String: Any]]) -> [WindowItem] {
        arr.map { d in
            wid += 1
            let a = app(d["bundle"] as? String ?? "")
            if let t = d["thumb"] as? String, let img = NSImage(contentsOfFile: t) { Thumbnails.shared.put(wid, img) }
            return WindowItem(wid: wid, app: a, title: d["title"] as? String ?? "", ax: AXUIElementCreateApplication(a.processIdentifier),
                              minimized: d["min"] as? Bool ?? false, hidden: d["hidden"] as? Bool ?? false, otherSpace: false)
        }
    }
    func save(_ v: SwitcherView, _ name: String) {
        let size = v.layoutFor(screen: NSRect(x: 0, y: 0, width: 1440, height: 900))
        v.frame = NSRect(origin: .zero, size: size)
        v.appearance = NSAppearance(named: .darkAqua)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance { v.cacheDisplay(in: v.bounds, to: rep) }
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
        print("\(name).png \(Int(size.width))x\(Int(size.height))")
    }
    let sw = SwitcherView(); sw.items = items(spec["switcher"] as? [[String: Any]] ?? []); sw.selected = 1
    save(sw, "switcher")
    if let dock = spec["dock"] as? [String: Any] {
        let dv = SwitcherView(); dv.header = app(dock["bundle"] as? String ?? ""); dv.items = items(dock["items"] as? [[String: Any]] ?? [])
        if dock["compact"] as? Bool == true { dv.header = nil; dv.compact = 0.75 } // 单窗口小卡片
        dv.selected = 1
        save(dv, "dock")
    }
    for id in spec["icons"] as? [String] ?? [] {   // Dock 栏用的应用图标
        let img = app(id).icon ?? NSImage()
        img.size = NSSize(width: 128, height: 128)
        if let t = img.tiffRepresentation, let r = NSBitmapImageRep(data: t) {
            try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(out)/icon-\(id).png"))
        }
    }
    exit(0)
}

Settings.registerDefaults()
// 调试：100tab --list 打印当前抓到的窗口列表
if CommandLine.arguments.contains("--list") {
    print("辅助功能:", AXIsProcessTrusted(), " 屏幕录制:", CGPreflightScreenCaptureAccess())
    _ = WindowList.collect(); scanQueue.sync {}
    let t0 = Date()
    for it in WindowList.collect() {
        let tag = it.minimized ? "最小化" : it.hidden ? "隐藏" : it.otherSpace ? "其他桌面" : "当前"
        print("[\(tag)] \(it.app.localizedName ?? "") — \(it.title)  wid=\(it.wid) ax=\(it.ax != nil)")
    }
    print(String(format: "第二次收集耗时 %.0f ms", Date().timeIntervalSince(t0) * 1000))
    exit(0)
}

Settings.registerDefaults()
if let spec = ProcessInfo.processInfo.environment["TAB100_DEMO"] { MainActor.assumeIsolated { renderDemoShots(spec) } }

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
